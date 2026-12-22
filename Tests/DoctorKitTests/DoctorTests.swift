import XCTest
@testable import DoctorKit

/// Runs the whole diagnosis against fixture files. Each scenario replaces only what it is about.
final class DoctorTests: XCTestCase {
    private struct Scenario {
        var developerDir = CommandResult(end: .exited(0), stdout: Data("/Applications/Xcode.app/Contents/Developer\n".utf8))
        var xcode: String? = "27.1"
        var sdk: String? = "27.1"
        var list = "list-connected"
        var listResult: CommandResult?
        var hostImage = "preferred-ddi"
        var usb: String?
        var lock: [CommandResult] = [fixture("lock-unlocked")]
        var image = fixture("ddi-mounted")
        var device: String?
    }

    private static func fixture(_ name: String, exit: Int32 = 0) -> CommandResult {
        CommandResult(end: .exited(exit), json: data(name + ".json"))
    }

    private static func data(_ file: String) -> Data {
        try! Data(contentsOf: Bundle.module.resourceURL!.appendingPathComponent("Fixtures/" + file))
    }

    private var commands: [[String]] = []

    private func diagnose(_ change: (inout Scenario) -> Void = { _ in }) -> Report {
        var scenario = Scenario()
        change(&scenario)
        let guardLock = NSLock()
        commands = []
        var locks = scenario.lock
        let host = Host(run: { tool, arguments, _, _ in
            guardLock.withLock {
                self.commands.append([tool] + arguments)
                if tool.hasSuffix("xcode-select") { return scenario.developerDir }
                if tool.hasSuffix("ioreg") {
                    return CommandResult(end: .exited(0), stdout: scenario.usb.map { Self.data($0 + ".plist") } ?? Data())
                }
                if arguments.contains("devices") { return scenario.listResult ?? Self.fixture(scenario.list) }
                if arguments.contains("preferredDDI") { return Self.fixture(scenario.hostImage) }
                if arguments.contains("lockState") { return locks.count > 1 ? locks.removeFirst() : locks[0] }
                return scenario.image
            }
        }, plist: { path in
            (path.contains("iPhoneOS.platform") ? scenario.sdk : scenario.xcode).map { ["CFBundleShortVersionString": $0] }
        })
        return Doctor(host: host, device: scenario.device).diagnose()
    }

    private func status(_ report: Report, _ id: Check.ID) -> Status? { report.checks.first { $0.id == id }?.status }

    private func expect(_ report: Report, _ id: Check.ID, _ expected: Status = .problem, exit: Int32 = 1,
                        line: UInt = #line) {
        XCTAssertEqual(report.primary?.id, id, line: line)
        XCTAssertEqual(report.primary?.status, expected, line: line)
        XCTAssertEqual(report.exitCode, exit, line: line)
        XCTAssertNotNil(report.primary?.next, line: line)
        XCTAssertNotNil(report.primary?.guide, line: line)
    }

    // MARK: Mac

    func testCommandLineToolsSelected() {
        let report = diagnose { $0.developerDir.stdout = Data("/Library/Developer/CommandLineTools\n".utf8) }
        expect(report, .xcode)
        XCTAssertEqual(commands.count, 1, "nothing else can work, so nothing else is run")
        XCTAssertEqual(status(report, .lock), .skipped)
    }

    func testNoXcodeSelected() { expect(diagnose { $0.developerDir = CommandResult(end: .exited(2)) }, .xcode) }
    func testSelectedFolderIsNotXcode() { expect(diagnose { $0.xcode = nil }, .xcode) }
    func testXcodeTooOld() { expect(diagnose { $0.xcode = "14.3.1" }, .xcode) }

    func testDevicectlHangs() { expect(diagnose { $0.listResult = CommandResult(end: .timedOut) }, .devicectl) }
    func testDevicectlFails() {
        let report = diagnose { $0.listResult = Self.fixture("error-generic", exit: 1) }
        expect(report, .devicectl)
        XCTAssertTrue(report.primary!.detail.contains("CoreDeviceError 1000"))
    }
    func testLicenseNotAccepted() {
        let report = diagnose { $0.listResult = CommandResult(end: .exited(69), stderr: "You have not agreed to the Xcode license agreements.") }
        expect(report, .devicectl)
        XCTAssertTrue(report.primary!.next!.contains("license"))
    }
    func testUnreadableListIsUnknownNotAGuess() {
        expect(diagnose { $0.listResult = CommandResult(end: .exited(0), json: Data("{}".utf8)) }, .devicectl, .unknown, exit: 2)
    }

    // MARK: Device list

    func testNoDevice() {
        let report = diagnose { $0.list = "list-simulators-only" }
        expect(report, .device)
        XCTAssertTrue(report.primary!.detail.contains("none on USB"))
    }
    func testPluggedInButNotListed() {
        for list in ["list-simulators-only", "list-unavailable"] {
            let report = diagnose { $0.list = list; $0.usb = "usb-stranger" }
            expect(report, .device)
            XCTAssertTrue(report.primary!.detail.contains("does not trust"))
        }
    }
    func testRequestedDeviceIsMissing() { expect(diagnose { $0.device = "Nobody" }, .device) }
    func testRequestedDeviceIsDiagnosedInsteadOfTheConnectedOne() {
        expect(diagnose { $0.list = "list-two"; $0.device = "test iphone b" }, .connection)
        XCTAssertEqual(diagnose { $0.list = "list-two" }.exitCode, 0)
    }

    // MARK: Device

    func testReady() {
        let report = diagnose()
        XCTAssertEqual(report.verdict, .ready)
        XCTAssertTrue(report.checks.allSatisfy { $0.status == .ok })
        XCTAssertEqual(report.device?.transport, "local network")
    }
    func testOlderDevicectlFormat() {
        let report = diagnose { $0.list = "list-legacy-wired" }
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertEqual(report.device?.transport, "USB cable")
    }
    func testUnpaired() {
        let report = diagnose { $0.list = "list-unpaired" }
        expect(report, .pairing)
        XCTAssertFalse(commands.contains { $0.contains("--device") }, "an unpaired device is not contacted")
        XCTAssertEqual(status(report, .developerMode), .skipped)
    }
    func testUnavailable() {
        let report = diagnose { $0.list = "list-unavailable" }
        expect(report, .connection)
        XCTAssertTrue(report.primary!.detail.contains("cable or network"))
        XCTAssertEqual(status(report, .developerMode), .skipped, "a remembered value is not a current one")
    }
    func testUnavailableButOnTheCable() {
        let report = diagnose { $0.list = "list-unavailable"; $0.usb = "usb-known" }
        expect(report, .connection)
        XCTAssertTrue(report.primary!.detail.contains("on the cable"))
    }
    func testListedButDoesNotAnswer() {
        let report = diagnose { $0.lock = [Self.fixture("error-network", exit: 1)] }
        expect(report, .connection)
        XCTAssertTrue(report.primary!.detail.contains("NWError 60"))
        XCTAssertEqual(commands.filter { $0.contains("lockState") }.count, 2)
        XCTAssertEqual(status(report, .lock), .skipped)
    }
    func testFirstAttemptDropped() {
        XCTAssertEqual(diagnose { $0.lock = [Self.fixture("error-network", exit: 1), Self.fixture("lock-unlocked")] }.exitCode, 0)
    }
    func testDeveloperModeOff() {
        expect(diagnose { $0.list = "list-developer-mode-off" }, .developerMode)
        expect(diagnose { $0.lock = [Self.fixture("error-developer-mode", exit: 1)] }, .developerMode)
    }
    func testLocked() {
        expect(diagnose { $0.lock = [Self.fixture("lock-locked")] }, .lock, .warning, exit: 0)
        expect(diagnose { $0.lock = [Self.fixture("lock-since-boot")] }, .lock)
        expect(diagnose { $0.image = Self.fixture("error-locked", exit: 1) }, .lock)
    }
    func testVersions() {
        expect(diagnose { $0.list = "list-ios16" }, .iosVersion)
        let old = diagnose { $0.list = "list-ios16"; $0.lock = [Self.fixture("error-generic", exit: 1)] }
        expect(old, .iosVersion)
        XCTAssertEqual(status(old, .connection), .skipped, "iOS 16 is the cause, not the connection")
        expect(diagnose { $0.sdk = "26.2" }, .iosVersion, .warning, exit: 0)
        expect(diagnose { $0.sdk = nil }, .iosVersion, .unknown, exit: 2)
        XCTAssertEqual(diagnose { $0.sdk = "27.0" }.exitCode, 0, "a newer minor version is not a mismatch")
    }
    func testDeveloperDiskImage() {
        expect(diagnose { $0.image = Self.fixture("ddi-incompatible") }, .developerDiskImage, .warning, exit: 0)
        expect(diagnose { $0.image = Self.fixture("ddi-none") }, .developerDiskImage, .warning, exit: 0)
        expect(diagnose { $0.image = Self.fixture("ddi-none"); $0.hostImage = "preferred-ddi-none" }, .developerDiskImage)
        expect(diagnose { $0.image = Self.fixture("error-generic", exit: 1) }, .developerDiskImage, .unknown, exit: 2)
    }

    func testRefusalsAreExplainedOnce() {
        let locked = diagnose { $0.lock = [Self.fixture("lock-locked")]; $0.image = Self.fixture("error-locked", exit: 1) }
        expect(locked, .lock, .warning, exit: 0)
        XCTAssertEqual(status(locked, .developerDiskImage), .skipped)
        let off = diagnose { $0.image = Self.fixture("error-developer-mode", exit: 1) }
        expect(off, .developerMode)
        XCTAssertEqual(status(off, .developerDiskImage), .skipped)
        let silent = diagnose { $0.lock = [Self.fixture("error-network", exit: 1)]; $0.image = Self.fixture("error-network", exit: 1) }
        expect(silent, .connection)
        XCTAssertEqual(status(silent, .developerMode), .skipped, "a remembered value is not a current one")
    }

    func testDeviceNamedLikeAnError() {
        let text = String(decoding: Self.data("list-connected.json"), as: UTF8.self)
        let named = text.replacingOccurrences(of: #""name"\s*:\s*"[^"]*""#, with: #""name" : "timed out, unable to find utility""#, options: .regularExpression)
        XCTAssertNotEqual(text, named)
        XCTAssertEqual(status(diagnose { $0.listResult = CommandResult(end: .exited(0), json: Data(named.utf8)) }, .devicectl), .ok)
    }

    func testHomeFolderNeverLeaks() {
        for folder in ["/Users/someone/Xcode.app", "/users/someone/Xcode.app", "/Users/someone"] {
            let report = diagnose { $0.developerDir.stdout = Data((folder + "/Contents/Developer\n").utf8) }
            XCTAssertFalse(report.json().contains("someone"), folder)
            XCTAssertFalse(report.text(verbose: true, redact: true).contains("someone"), folder)
        }
    }

    // MARK: Promises

    func testOnlyReadOnlyCommands() {
        _ = diagnose()
        let allowed = [["-p"], ["list", "devices"], ["list", "preferredDDI"], ["-a"], ["info", "lockState"], ["info", "ddiServices"]]
        for command in commands {
            XCTAssertTrue(allowed.contains { Set($0).isSubset(of: command) }, "\(command)")
            if command.contains("ddiServices") { XCTAssertTrue(command.contains("--no-auto-mount-ddis")) }
        }
    }

    func testNoIdentifiersInShareableOutput() {
        let home = "/Users/someone/Xcode.app/Contents/Developer"
        for list in ["list-two", "list-unavailable", "list-unpaired"] {
            let report = diagnose { $0.list = list; $0.developerDir.stdout = Data(home.utf8) }
            for text in [report.json(), report.text(verbose: true, redact: true)] {
                for secret in ["Test iPhone", "00008150", "TESTSERIAL", "123456789", "AAAAAAAA", "someone"] {
                    XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
                }
            }
            XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(report.json().utf8)))
        }
        XCTAssertTrue(diagnose().text().contains("Test iPhone A"))
    }

    func testDeadlineStopsAHungCommand() {
        let start = Date()
        XCTAssertEqual(Host.live.run("/bin/sleep", ["20"], 0.3, false).end, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
