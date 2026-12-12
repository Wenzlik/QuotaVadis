// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaVadis",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "QuotaCore", targets: ["QuotaCore"]),
        .library(name: "QuotaUI", targets: ["QuotaUI"]),
        .executable(name: "quotavadis", targets: ["quotavadis"]),
    ],
    targets: [
        .target(
            name: "QuotaCore",
            linkerSettings: [.linkedLibrary("sqlite3", .when(platforms: [.macOS])), .linkedFramework("CloudKit")]),
        .target(name: "QuotaUI", dependencies: ["QuotaCore"]),
        .executableTarget(name: "quotavadis", dependencies: ["QuotaCore"]),
        // macOS only: renders the popover's provider sections from fixtures to PNG (`swift run qv-render-preview <dir>`).
        .executableTarget(name: "qv-render-preview", dependencies: ["QuotaCore", "QuotaUI"]),
        .testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"], resources: [.copy("Fixtures")]),
    ])
