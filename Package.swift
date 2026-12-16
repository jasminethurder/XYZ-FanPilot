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
        // 检查更新和一键更新的核心逻辑：版本比较、update.json、Ed25519 签名、验证并替换应用（不依赖界面，便于测试）
        .target(name: "UpdateKit"),
        .executableTarget(name: "smctool", dependencies: ["SMCKit"]),
        .executableTarget(name: "FanHelper", dependencies: ["SMCKit"]),
        .executableTarget(
            name: "FanPilot",
            dependencies: ["SMCKit", "UpdateKit"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        // 发布新版本用：生成签名密钥、给更新包签名、生成 update.json（见 scripts/release.sh）
        .executableTarget(name: "FanPilotRelease", dependencies: ["UpdateKit"]),
        .testTarget(name: "UpdateKitTests", dependencies: ["UpdateKit"]),
    ]
)
