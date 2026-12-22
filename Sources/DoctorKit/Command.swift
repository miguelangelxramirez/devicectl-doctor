import Foundation

/// What a child process left behind. Raw output stays in memory and is never printed: it can carry identifiers.
public struct CommandResult {
    public enum End: Equatable { case exited(Int32), timedOut, notLaunched }
    public var end: End
    public var stdout: Data
    public var stderr: String
    /// Contents of the file devicectl wrote for `--json-output`.
    public var json: Data?

    public init(end: End, stdout: Data = Data(), stderr: String = "", json: Data? = nil) {
        self.end = end
        self.stdout = stdout
        self.stderr = stderr
        self.json = json
    }

    var succeeded: Bool { end == .exited(0) }
}

/// The only two ways the doctor touches the Mac. Tests replace both.
public struct Host {
    /// Runs a tool with a hard deadline in seconds. When `wantsJSON`, appends `--json-output <private file>`.
    public var run: (_ tool: String, _ arguments: [String], _ deadline: Double, _ wantsJSON: Bool) -> CommandResult
    /// Reads a property list; nil when it is missing or unreadable.
    public var plist: (_ path: String) -> [String: Any]?

    public init(run: @escaping (String, [String], Double, Bool) -> CommandResult,
                plist: @escaping (String) -> [String: Any]?) {
        self.run = run
        self.plist = plist
    }

    public static let live = Host(run: runProcess, plist: { path in
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    })
}

/// Output goes to files, not pipes: a grandchild that keeps a pipe open cannot hang us.
private func runProcess(tool: String, arguments: [String], deadline: Double, wantsJSON: Bool) -> CommandResult {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent("devicectl-doctor-" + UUID().uuidString)
    let out = folder.appendingPathComponent("out"), err = folder.appendingPathComponent("err")
    let json = folder.appendingPathComponent("result.json")
    defer { try? files.removeItem(at: folder) }
    do {
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data().write(to: out)
        try Data().write(to: err)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments + (wantsJSON ? ["--json-output", json.path] : [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        var end: CommandResult.End
        if finished.wait(timeout: .now() + deadline) == .success {
            end = .exited(process.terminationStatus)
        } else {
            end = .timedOut
            process.terminate()
            if finished.wait(timeout: .now() + 0.5) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
        return CommandResult(end: end, stdout: (try? Data(contentsOf: out)) ?? Data(),
                             stderr: (try? String(contentsOf: err, encoding: .utf8)) ?? "",
                             json: try? Data(contentsOf: json))
    } catch {
        return CommandResult(end: .notLaunched)
    }
}
