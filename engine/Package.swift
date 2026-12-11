// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AsciiEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AsciiCore", targets: ["AsciiCore"]),
        .executable(name: "ascii-cli", targets: ["ascii-cli"]),
    ],
    targets: [
        // Numerical loops must meet the live-preview timing contract in development builds too.
        .target(name: "AsciiCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "ascii-cli", dependencies: ["AsciiCore"]),
        .testTarget(name: "AsciiCoreTests", dependencies: ["AsciiCore"]),
    ]
)
