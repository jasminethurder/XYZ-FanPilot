// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FanPilot",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FanPilot", targets: ["FanPilot"]),
        .executable(name: "fanpilot-helper", targets: ["FanHelper"]),
        .executable(name: "smctool", targets: ["smctool"]),
    ],
    targets: [
        .target(name: "CSMC", linkerSettings: [.linkedFramework("IOKit")]),
        .target(name: "SMCKit", dependencies: ["CSMC"]),
        .executableTarget(name: "smctool", dependencies: ["SMCKit"]),
        .executableTarget(name: "FanHelper", dependencies: ["SMCKit"]),
        .executableTarget(
            name: "FanPilot",
            dependencies: ["SMCKit"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
    ]
)
