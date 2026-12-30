// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "LinkaHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LinkaProtocol", targets: ["LinkaProtocol"]),
        .library(name: "LinkaHost", targets: ["LinkaHost"]),
        .executable(name: "linka-host", targets: ["linka-host"]),
        .executable(name: "linka-check", targets: ["LinkaCheck"]),
        .executable(name: "LinkaApp", targets: ["LinkaApp"]),
        .executable(name: "vdprobe", targets: ["vdprobe"]),
    ],
    targets: [
        .target(
            name: "LinkaProtocol",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Declarations for CoreGraphics' CGVirtualDisplay classes (no public headers).
        .target(
            name: "CVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        .target(
            name: "LinkaHost",
            dependencies: ["LinkaProtocol", "CVirtualDisplay"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "linka-host",
            dependencies: ["LinkaHost", "LinkaProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The Mac app (Linka 1.0-style window: icon + QR pairing + SAS confirm).
        // Bundled into Linka.app by scripts/build-mac-app.sh.
        .executableTarget(
            name: "LinkaApp",
            dependencies: ["LinkaHost", "LinkaProtocol"],
            resources: [.copy("Resources/LinkaLogo.png"), .copy("Resources/linka.icns")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "vdprobe",
            dependencies: ["LinkaHost"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // `swift run linka-check` — assertions harness (XCTest/Testing macros are
        // unavailable under CommandLineTools-only toolchains).
        .executableTarget(
            name: "LinkaCheck",
            dependencies: ["LinkaHost", "LinkaProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
