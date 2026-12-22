import Foundation

public enum Status: String, Encodable { case ok, problem, warning, unknown, skipped }

public struct Check: Encodable {
    /// In causal order: when several fail, the first one is the most likely cause.
    public enum ID: String, Encodable, CaseIterable {
        case xcode, devicectl, device, pairing, connection, developerMode, lock, iosVersion, developerDiskImage
    }
    public var id: ID
    public var status: Status
    /// One sentence: what was found, and why it matters when it is not ok.
    public var detail: String
    public var next: String?
    public var guide: String?

    public var title: String {
        switch id {
        case .xcode: "Xcode"
        case .devicectl: "devicectl"
        case .device: "Device list"
        case .pairing: "Pairing and trust"
        case .connection: "Connection"
        case .developerMode: "Developer Mode"
        case .lock: "Lock"
        case .iosVersion: "iOS vs Xcode"
        case .developerDiskImage: "Developer disk image"
        }
    }
}

public struct Report {
    public enum Verdict: String, Encodable { case ready, problem, undetermined }

    public struct Subject: Encodable {
        /// The owner's name for the device. Deliberately left out of the JSON.
        public var name: String?
        public var kind: String
        public var model: String?
        public var osVersion: String?
        public var transport: String?
        private enum CodingKeys: String, CodingKey { case kind, model, osVersion, transport }
    }

    public var checks: [Check]
    public var device: Subject?
    /// Names (or kinds) of the other physical devices. The JSON carries only how many there are.
    public var others: [String] = []
    public var seconds = 0.0

    public var verdict: Verdict {
        if checks.contains(where: { $0.status == .problem }) { return .problem }
        return checks.contains { $0.status == .unknown } ? .undetermined : .ready
    }

    public var exitCode: Int32 {
        switch verdict {
        case .ready: 0
        case .problem: 1
        case .undetermined: 2
        }
    }

    public var primary: Check? {
        for status in [Status.problem, .unknown, .warning] {
            if let check = checks.first(where: { $0.status == status }) { return check }
        }
        return nil
    }

    // MARK: Output

    public func json() -> String {
        struct Document: Encodable {
            let schemaVersion = 1
            let version = doctorVersion
            let verdict: Verdict
            let exitCode: Int32
            let mostLikelyCause: Check.ID?
            let device: Subject?
            let otherDevices: Int
            let checks: [Check]
            let seconds: Double
        }
        let clean = checks.map { check in
            var check = check
            check.detail = withoutHome(check.detail)
            check.next = check.next.map(withoutHome)
            return check
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let document = Document(verdict: verdict, exitCode: exitCode, mostLikelyCause: verdict == .ready ? nil : primary?.id,
                                device: device, otherDevices: others.count, checks: clean, seconds: (seconds * 100).rounded() / 100)
        return String(decoding: try! encoder.encode(document), as: UTF8.self)
    }

    public func text(verbose: Bool = false, redact: Bool = false) -> String {
        var lines: [String] = []
        if let device {
            var facts = [device.model ?? device.kind]
            if let version = device.osVersion { facts.append("\(device.kind == "iPad" ? "iPadOS" : "iOS") \(version)") }
            if let transport = device.transport { facts.append(transport) }
            let name = redact ? nil : device.name.map(printable)
            lines += [(name.map { "\($0): " } ?? "") + facts.joined(separator: ", "), ""]
        }
        switch verdict {
        case .ready: lines.append(primary.map { "No blocking problem found. Warning: \($0.title)" } ?? "No problem found: devicectl can use this device.")
        case .problem: lines.append("Most likely cause: \(primary!.title)")
        case .undetermined: lines.append("No problem found, but not everything could be checked.")
        }
        if let primary { lines += describe(primary, indent: "  ") }
        let rest = checks.filter { $0.id != primary?.id }
        let loud = rest.filter { verbose || [.problem, .unknown, .warning].contains($0.status) }
        if !loud.isEmpty { lines += ["", verbose ? "All other checks:" : "Also:"] }
        for check in loud {
            lines.append("  [\(check.status.rawValue)] \(check.title)")
            lines += describe(check, indent: "    ")
        }
        if !verbose {
            lines.append("")
            for (label, status) in [("Passed", Status.ok), ("Not checked", .skipped)] {
                let titles = rest.filter { $0.status == status }.map(\.title)
                if !titles.isEmpty { lines.append("\(label): \(titles.joined(separator: ", ")).") }
            }
        }
        if !others.isEmpty {
            let names = redact ? "\(others.count)" : others.map(printable).joined(separator: ", ")
            lines.append("Other devices, not diagnosed: \(names). Pick one with --device <name>.")
        }
        lines.append(String(format: "Took %.1f s.", locale: Locale(identifier: "en_US_POSIX"), seconds))
        let text = lines.joined(separator: "\n")
        return redact ? withoutHome(text) : text
    }

    private func describe(_ check: Check, indent: String) -> [String] {
        [check.detail, check.next.map { "Next: \($0)" }, check.guide.map { "Guide: \($0)" }]
            .compactMap { $0 }.map { indent + $0 }
    }
}

/// An Xcode kept in a home folder would put the account name in something meant for a forum.
private func withoutHome(_ text: String) -> String {
    // macOS paths ignore case by default, and a home folder can live outside /Users.
    text.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~", options: .caseInsensitive)
        .replacingOccurrences(of: "/Users/[^/\\s,)]+", with: "~", options: [.regularExpression, .caseInsensitive])
}

/// A device name is free text: keep control characters out of the terminal.
private func printable(_ name: String) -> String {
    String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
}
