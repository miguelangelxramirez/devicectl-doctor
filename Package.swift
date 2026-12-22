// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "devicectl-doctor",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "DoctorKit"),
        .executableTarget(name: "devicectl-doctor", dependencies: ["DoctorKit"]),
        .testTarget(name: "DoctorKitTests", dependencies: ["DoctorKit"], resources: [.copy("Fixtures")]),
    ]
)
