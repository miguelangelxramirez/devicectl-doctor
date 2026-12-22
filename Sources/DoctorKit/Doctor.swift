import Foundation

public let doctorVersion = "0.1.0"

/// Runs the checks. Read-only: every command it can run is in this file.
public struct Doctor {
    let host: Host
    /// Seconds each devicectl call may take. devicectl itself refuses less than 5.
    let timeout: Int
    let wanted: String?

    public init(host: Host = .live, timeout: Int = 10, device: String? = nil) {
        self.host = host
        self.timeout = max(5, timeout)
        wanted = device
    }

    public func diagnose() -> Report {
        let start = Date()
        var report = examine()
        // Whatever an early failure kept us from reaching is reported as not checked, never assumed.
        let done = Set(report.checks.map(\.id))
        report.checks += Check.ID.allCases.filter { !done.contains($0) }
            .map { Check(id: $0, status: .skipped, detail: "Not checked: an earlier check has to pass first.") }
        let order = Check.ID.allCases
        report.checks.sort { order.firstIndex(of: $0.id)! < order.firstIndex(of: $1.id)! }
        report.seconds = Date().timeIntervalSince(start)
        return report
    }

    // MARK: Commands

    private func devicectl(_ arguments: [String]) -> CommandResult {
        // One second more than devicectl's own limit, so that it normally gets to report the timeout itself.
        host.run("/usr/bin/xcrun", ["devicectl"] + arguments + ["--timeout", "\(timeout)"], Double(timeout) + 1, true)
    }

    /// The one call that proves the device answers: devicectl can serve the others from what the Mac already knows.
    /// A sleeping device on Wi-Fi often drops the first attempt, so an early failure gets a second one.
    private func lockState(_ udid: String) -> CommandResult {
        let ask = { devicectl(["device", "info", "lockState", "--device", udid]) }
        let start = Date()
        let first = ask()
        let early = Date().timeIntervalSince(start) < Double(timeout) / 2
        return first.succeeded || first.refusal || first.end == .exited(64) || !early ? first : ask()
    }

    private func together(_ work: [() -> CommandResult]) -> [CommandResult] {
        var results = [CommandResult?](repeating: nil, count: work.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: work.count) { index in
            let result = work[index]()
            lock.withLock { results[index] = result }
        }
        return results.map { $0! }
    }

    // MARK: Checks

    private func examine() -> Report {
        let selected = host.run("/usr/bin/xcode-select", ["-p"], 3, false)
        let (xcode, sdk) = xcodeCheck(selected)
        guard xcode.status != .problem else { return Report(checks: [xcode]) }

        let first = together([
            { devicectl(["list", "devices"]) },
            { devicectl(["list", "preferredDDI"]) },
            { host.run("/usr/sbin/ioreg", ["-a", "-r", "-c", "IOUSBHostDevice", "-d", "1"], 3, false) },
        ])
        let (list, hostImage) = (first[0], first[1])
        let usb = first[2].succeeded ? USBDevice.parse(first[2].stdout) : nil
        let tool = devicectlCheck(list)
        var report = Report(checks: [xcode, tool])
        guard tool.status == .ok else { return report }

        let devices = (JSON(data: list.json)["result"]["devices"].array ?? []).compactMap(Device.init)
        let (presence, chosen) = deviceCheck(devices, usb: usb)
        report.checks.append(presence)
        guard let device = chosen else {
            report.others = devices.map { $0.name ?? $0.kind }
            return report
        }
        let onCable = usb?.contains { $0.matches(device) }
        report.device = .init(name: device.name, kind: device.kind, model: device.model, osVersion: device.osVersion,
                              transport: device.transport.map(transportName) ?? (onCable == true ? "USB cable" : nil))
        report.others = devices.filter { $0.udid != device.udid || $0.name != device.name }.map { $0.name ?? $0.kind }

        let pairing = pairingCheck(device)
        report.checks.append(pairing)
        let version = versionCheck(device, sdk: sdk)
        report.checks.append(version)
        // devicectl cannot reach iOS 16 at all, so asking further would blame the connection.
        guard pairing.status != .problem, version.status != .problem else { return report }
        guard device.reachable else {
            report.checks.append(unreachable(device, onCable: onCable))
            return report
        }
        guard let identifier = device.udid ?? device.identifier else {
            report.checks.append(Check(id: .connection, status: .unknown,
                                       detail: "devicectl lists the \(device.kind) without an identifier, so it cannot be asked anything."))
            return report
        }

        let answers = together([
            { lockState(identifier) },
            // Without this flag devicectl would mount an image, and this tool must not change the device.
            { devicectl(["device", "info", "ddiServices", "--no-auto-mount-ddis", "--device", identifier]) },
        ])
        let connection = connectionCheck(device, answers[0])
        report.checks.append(connection)
        // What devicectl remembers about a device that does not answer is not a current result.
        guard connection.status != .problem else { return report }
        let developerMode = developerModeCheck(device, answers)
        report.checks.append(developerMode)
        let lock = lockCheck(answers)
        if let lock { report.checks.append(lock) }
        // The refusal is already explained by one of the two checks above.
        let explained = answers[1].refusal && (developerMode.status == .problem || lock?.status == .problem || lock?.status == .warning)
        if !explained { report.checks.append(imageCheck(device, onDevice: answers[1], onHost: hostImage)) }
        return report
    }

    private func xcodeCheck(_ selected: CommandResult) -> (Check, sdk: String?) {
        func problem(_ detail: String, _ next: String) -> (Check, String?) {
            (Check(id: .xcode, status: .problem, detail: detail, next: next, guide: Guide.tools), nil)
        }
        let select = "Point it at Xcode: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer (use your own path if Xcode is elsewhere)."
        let path = String(decoding: selected.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if selected.end == .timedOut || selected.end == .notLaunched {
            return (Check(id: .xcode, status: .unknown, detail: "xcode-select did not answer, so the selected Xcode is not known.",
                          next: "Run xcode-select -p yourself.", guide: Guide.tools), nil)
        }
        guard selected.succeeded, !path.isEmpty else {
            return problem("No developer tools are selected on this Mac.", "Install Xcode, open it once, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer")
        }
        if path.contains("CommandLineTools") {
            return problem("Command Line Tools are selected, and they do not include devicectl.", select)
        }
        guard let version = host.plist(path + "/../version.plist")?["CFBundleShortVersionString"] as? String else {
            return problem("The selected developer folder, \(path), is not a usable Xcode.",
                           select + " If DEVELOPER_DIR is set in this shell, it overrides xcode-select.")
        }
        guard (major(version) ?? 0) >= 15 else {
            return problem("Xcode \(version) is selected, and devicectl needs Xcode 15 or later.", "Install a newer Xcode, then select it with sudo xcode-select -s.")
        }
        let sdk = host.plist(path + "/Platforms/iPhoneOS.platform/version.plist")?["CFBundleShortVersionString"] as? String
        return (Check(id: .xcode, status: .ok, detail: "Xcode \(version) is selected (\(path))."), sdk)
    }

    private func devicectlCheck(_ list: CommandResult) -> Check {
        func problem(_ detail: String, _ next: String, _ guide: String = Guide.devicectl) -> Check {
            Check(id: .devicectl, status: .problem, detail: detail, next: next, guide: guide)
        }
        if !list.succeeded, list.mentions("unable to find utility") {
            return problem("The selected Xcode has no devicectl.", "Run xcrun -f devicectl; if it fails, reinstall Xcode or select another one with xcode-select.", Guide.tools)
        }
        if !list.succeeded, list.mentions("license") {
            return problem("The Xcode license has not been accepted, so Xcode's tools refuse to run.", "Open Xcode and accept it, or run: sudo xcodebuild -license accept")
        }
        if list.end == .timedOut || (!list.succeeded && list.mentions("timed out")) {
            return problem("devicectl did not list devices within \(timeout) s.", "Quit Xcode, run this again and, if it still hangs, restart the Mac.")
        }
        guard list.succeeded else {
            return problem("devicectl failed\(list.errorCode.map { " (\($0))" } ?? "").", "Open Xcode once so it can finish installing its components, then run: xcrun devicectl list devices")
        }
        let document = JSON(data: list.json)
        guard document["result"]["devices"].array != nil else {
            return Check(id: .devicectl, status: .unknown, detail: "devicectl answered in a format this version does not understand.",
                         next: "Run xcrun devicectl list devices to read it yourself.", guide: Guide.devicectl)
        }
        return Check(id: .devicectl, status: .ok, detail: "devicectl\(document["info"]["version"].string.map { " \($0)" } ?? "") answers.")
    }

    /// Picks the device to diagnose: `--device`, else one on the cable, else reachable, else the last one connected.
    private func deviceCheck(_ devices: [Device], usb: [USBDevice]?) -> (Check, Device?) {
        func problem(_ detail: String, _ next: String) -> (Check, Device?) {
            (Check(id: .device, status: .problem, detail: detail, next: next, guide: Guide.notShowing), nil)
        }
        if let wanted {
            let matches = devices.filter { $0.aliases.contains { $0.caseInsensitiveCompare(wanted) == .orderedSame } }
            guard matches.count <= 1 else {
                return problem("More than one device matches --device.", "Pass the identifier shown by xcrun devicectl list devices instead of the name.")
            }
            guard let match = matches.first else {
                return problem("devicectl does not list the device given with --device.", "Check the name with xcrun devicectl list devices, then unlock the device and connect it with a cable.")
            }
            return (Check(id: .device, status: .ok, detail: "devicectl lists the requested \(match.kind)."), match)
        }
        // Only claim a plugged-in phone is unlisted when every listed device can be told apart from it,
        // and when none of them is the one on the cable: the unlisted one may just be charging.
        let comparable = devices.allSatisfy { $0.udid != nil }
            && !devices.contains { device in usb?.contains { $0.matches(device) } == true }
        if let stranger = usb?.first(where: { plugged in
            devices.isEmpty || (comparable && plugged.serial != nil && !devices.contains(where: plugged.matches))
        }) {
            return problem("The Mac sees an \(stranger.kind) on USB, but devicectl does not list it: it is probably locked or does not trust this Mac yet.",
                           "Unlock it, replug the cable and tap Trust. If it runs iOS 16 or earlier, devicectl does not support it.")
        }
        func rank(_ device: Device) -> (Int, Int, Int, Int, Double) {
            let plugged = usb?.contains { $0.matches(device) } == true || device.transport == "wired"
            return (plugged ? 1 : 0, device.kind == "iPhone" ? 1 : 0, device.reachable ? 1 : 0,
                    device.state == "connected" ? 1 : 0, device.lastConnection)
        }
        guard let best = devices.max(by: { rank($0) < rank($1) }) else {
            guard usb != nil else {
                return problem("devicectl lists no iPhone or iPad, and the USB devices could not be read.", "Unlock the iPhone, connect it with a data cable and tap Trust.")
            }
            return problem("No iPhone or iPad: devicectl lists none and the Mac sees none on USB.",
                           "Connect it with a cable that carries data, straight to the Mac, unlock it and tap Trust. If the Mac asks to allow the accessory, allow it.")
        }
        return (Check(id: .device, status: .ok, detail: "devicectl lists \(devices.count) physical device\(devices.count == 1 ? "" : "s")."), best)
    }

    private func pairingCheck(_ device: Device) -> Check {
        switch device.pairing {
        case "paired":
            return Check(id: .pairing, status: .ok, detail: "The \(device.kind) is paired with this Mac.")
        case "unpaired":
            return Check(id: .pairing, status: .problem, detail: "The \(device.kind) is not paired with this Mac.",
                         next: "Unlock it, connect it by cable, tap Trust, then pair it in Xcode > Open Developer Tool > Device Hub (Window > Devices and Simulators before Xcode 27).",
                         guide: Guide.unpaired)
        case "pairingInProgress":
            return Check(id: .pairing, status: .problem, detail: "Pairing has started but is not finished.",
                         next: "Unlock the \(device.kind), tap Trust and enter its passcode.", guide: Guide.unpaired)
        default:
            return Check(id: .pairing, status: .unknown, detail: "devicectl does not say whether the \(device.kind) is paired.",
                         next: "Look for a Pair button in Xcode's device window.", guide: Guide.unpaired)
        }
    }

    private func unreachable(_ device: Device, onCable: Bool?) -> Check {
        if onCable == true {
            return Check(id: .connection, status: .problem,
                         detail: "The Mac sees the \(device.kind) on the cable, but devicectl cannot reach it.",
                         next: "Unlock it, replug the cable and tap Trust if asked. If nothing changes, restart it, then unpair and pair it again.",
                         guide: Guide.unpaired)
        }
        return Check(id: .connection, status: .problem,
                     detail: "The \(device.kind) is paired, but devicectl cannot reach it by cable or network: it may be off, asleep, or on another Wi-Fi.",
                     next: "Unlock it and connect it with a data cable. For wireless use, put it on the same Wi-Fi as the Mac.",
                     guide: Guide.notShowing)
    }

    /// Listed is not the same as working, so this needs an answer from the device.
    private func connectionCheck(_ device: Device, _ answer: CommandResult) -> Check {
        let how = device.transport.map { " over \(transportName($0))" } ?? ""
        if answer.succeeded || answer.refusal {
            return Check(id: .connection, status: .ok, detail: "The \(device.kind) answers\(how).")
        }
        // 64 is devicectl rejecting the command itself: this Xcode does not have it.
        if answer.end == .exited(64) {
            return Check(id: .connection, status: .unknown, detail: "This devicectl version cannot ask the device anything this tool understands.",
                         next: "Run xcrun devicectl device info details --device <name>.", guide: Guide.devicectl)
        }
        let code = answer.errorCode.map { " (\($0))" } ?? ""
        return Check(id: .connection, status: .problem,
                     detail: "devicectl lists the \(device.kind) as available\(how), but it did not answer\(code): it is probably asleep or the link dropped.",
                     next: device.transport == "wired" ? "Unlock it and replug the cable. If nothing changes, restart it."
                         : "Unlock it and run this again. If it still does not answer, connect it with a cable, which rules out the network.",
                     guide: Guide.notShowing)
    }

    private func developerModeCheck(_ device: Device, _ answers: [CommandResult]) -> Check {
        if device.developerMode == false || answers.contains(where: { !$0.succeeded && $0.mentions(refusedDeveloperMode) }) {
            return Check(id: .developerMode, status: .problem, detail: "Developer Mode is off, so apps from Xcode cannot run.",
                         next: "On the \(device.kind): Settings > Privacy & Security > Developer Mode, turn it on, restart, unlock and tap Enable.",
                         guide: Guide.unpaired)
        }
        if device.developerMode == true { return Check(id: .developerMode, status: .ok, detail: "Developer Mode is on.") }
        return Check(id: .developerMode, status: .unknown, detail: "devicectl does not say whether Developer Mode is on.",
                     next: "Look in Settings > Privacy & Security > Developer Mode on the \(device.kind).", guide: Guide.unpaired)
    }

    /// Nil when the device did not answer: the connection check already says so.
    private func lockCheck(_ answers: [CommandResult]) -> Check? {
        let result = JSON(data: answers[0].json)["result"]
        let saysLocked = answers[0].succeeded && result["passcodeRequired"].bool == true
        if !saysLocked, answers.contains(where: { !$0.succeeded && $0.mentions(refusedLocked) }) {
            return Check(id: .lock, status: .problem, detail: "The device refused because it is locked.", next: "Unlock it and run this again.", guide: Guide.notShowing)
        }
        guard answers[0].succeeded else { return nil }
        guard let locked = result["passcodeRequired"].bool else {
            return Check(id: .lock, status: .unknown, detail: "devicectl does not say whether the device is locked.", next: "Unlock it to be sure.", guide: Guide.notShowing)
        }
        if !locked { return Check(id: .lock, status: .ok, detail: "The device is unlocked.") }
        if result["unlockedSinceBoot"].bool == false {
            return Check(id: .lock, status: .problem, detail: "The device has not been unlocked since it was turned on, so Xcode cannot use it yet.",
                         next: "Unlock it once with its passcode.", guide: Guide.notShowing)
        }
        return Check(id: .lock, status: .warning, detail: "The device is locked. It stays connected, but apps cannot be launched on it.",
                     next: "Unlock it before you press Run.", guide: Guide.notShowing)
    }

    /// Version numbers alone never prove a mismatch (Xcode can support newer iOS versions than its SDK), so at most this warns.
    private func versionCheck(_ device: Device, sdk: String?) -> Check {
        guard let ios = device.osVersion, let number = major(ios) else {
            return Check(id: .iosVersion, status: .unknown, detail: "devicectl does not give the iOS version.", next: "See Settings > General > About.", guide: Guide.notShowing)
        }
        if number < 17 {
            return Check(id: .iosVersion, status: .problem, detail: "The device runs iOS \(ios), and devicectl works with iOS 17 or later.",
                         next: "Update iOS, or run on this device from Xcode instead of devicectl.", guide: Guide.tools)
        }
        guard let sdk, let newest = major(sdk) else {
            return Check(id: .iosVersion, status: .unknown, detail: "The iOS version is \(ios), but the selected Xcode's iOS SDK could not be read.",
                         next: "Check that iOS is installed in Xcode > Settings > Components.", guide: Guide.notShowing)
        }
        if number > newest {
            return Check(id: .iosVersion, status: .warning, detail: "The device runs iOS \(ios), newer than this Xcode's iOS \(sdk) SDK, so Xcode may not support it.",
                         next: "Look up both versions at https://developer.apple.com/support/xcode/ and update Xcode if needed.", guide: Guide.notShowing)
        }
        return Check(id: .iosVersion, status: .ok, detail: "iOS \(ios) on the device, iOS \(sdk) SDK in Xcode.")
    }

    private func imageCheck(_ device: Device, onDevice: CommandResult, onHost: CommandResult) -> Check {
        func usable(_ metadata: JSON) -> Bool? {
            let flags = [metadata["isUsable"].bool, metadata["contentIsCompatible"].bool].compactMap { $0 }
            return flags.isEmpty ? nil : flags.allSatisfy { $0 }
        }
        let document = JSON(data: onDevice.json)["result"]
        if onDevice.succeeded, let good = usable(document["ddiMetadata"]) {
            if good { return Check(id: .developerDiskImage, status: .ok, detail: "devicectl reports a compatible developer disk image on the device.") }
            return Check(id: .developerDiskImage, status: .warning, detail: "The developer disk image on the device does not match this Xcode.",
                         next: "Unlock the device and run any app from Xcode, which replaces the image.", guide: Guide.notShowing)
        }
        // Nothing usable on the device: is there one on the Mac to mount?
        if onHost.succeeded, let images = JSON(data: onHost.json)["result"]["platforms"]["iOS"].array,
           !images.contains(where: { usable($0["ddiMetadata"]) != false }) {
            return Check(id: .developerDiskImage, status: .problem, detail: "This Mac has no usable iOS developer disk image, so Xcode has nothing to mount on the device.",
                         next: "Open Xcode, let it finish installing components, and check iOS in Settings > Components.", guide: Guide.notShowing)
        }
        if onDevice.succeeded, document.value != nil, document["ddiMetadata"].value == nil {
            return Check(id: .developerDiskImage, status: .warning, detail: "No developer disk image is mounted on the device right now.",
                         next: "Unlock it and run any app from Xcode, which mounts the image.", guide: Guide.notShowing)
        }
        return Check(id: .developerDiskImage, status: .unknown,
                     detail: "The device did not say which developer disk image it has\(onDevice.errorCode.map { " (\($0))" } ?? "").",
                     next: "Unlock it and run this again.", guide: Guide.notShowing)
    }

    private func transportName(_ raw: String) -> String {
        switch raw {
        case "wired": "USB cable"
        case "localNetwork": "local network"
        default: raw
        }
    }
}

/// CoreDevice's own wording. Matched as text because its numeric codes are undocumented.
private let refusedLocked = "failed since the device is locked"
private let refusedDeveloperMode = "Developer Mode is turned off on the device"

private extension CommandResult {
    /// The device was reached and said no.
    var refusal: Bool { !succeeded && (mentions(refusedLocked) || mentions(refusedDeveloperMode)) }
}

enum Guide {
    static let tools = page("devicectl-not-found")
    static let devicectl = page("devicectl")
    static let notShowing = page("device-not-showing-in-xcode")
    static let unpaired = page("device-unpaired")
    private static func page(_ slug: String) -> String { "https://getquare.com/guides/devices/\(slug)/?utm_source=devicectl-doctor" }
}
