import DoctorKit
import Foundation

let usage = """
Usage: devicectl-doctor [--device <name>] [--json | --verbose] [--redact] [--timeout <seconds>]

Says why an iPhone does not connect to Xcode or devicectl, and what to do next.
It only reads: it never pairs, mounts, changes settings or asks for sudo.

  --device <name>      Diagnose this device (name, UDID, CoreDevice identifier, serial number or ECID).
  --json               Machine-readable report, without names or identifiers.
  --redact             Leave device names and your home folder out of the text report.
  --verbose            Show every check, also the ones that passed.
  --timeout <seconds>  Limit for each devicectl call: 5 to 120, 10 by default.
  --version, --help

Exit codes: 0 no blocking problem, 1 problem found, 2 something could not be checked, 64 wrong usage.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("devicectl-doctor: \(message)\n\n\(usage)\n".utf8))
    exit(64)
}

var device: String?, json = false, verbose = false, redact = false, timeout = 10
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--json": json = true
    case "--verbose": verbose = true
    case "--redact": redact = true
    case "--version": print(doctorVersion); exit(0)
    case "--help", "-h": print(usage); exit(0)
    case "--device":
        guard let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { fail("--device needs a name") }
        device = value
    case "--timeout":
        guard let value = arguments.popFirst().flatMap({ Int($0) }), (5...120).contains(value) else { fail("--timeout needs a number from 5 to 120") }
        timeout = value
    default: fail("unknown option \(argument)")
    }
}

// Ctrl-C must not leave device identifiers in the temporary folder.
let interruptions = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler { cleanUp(); exit(128 + number) }
    source.resume()
    return source
}

let report = Doctor(timeout: timeout, device: device).diagnose()
cleanUp()
print(json ? report.json() : report.text(verbose: verbose, redact: redact))
exit(report.exitCode)
