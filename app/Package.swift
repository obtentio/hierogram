// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Hierogram",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../engine"),
    ],
    targets: [
        .executableTarget(name: "Hierogram", dependencies: [
            .product(name: "AsciiCore", package: "engine"),
        ], resources: [.process("Resources")]),
        .executableTarget(name: "hierogram-cutout", dependencies: [.product(name: "AsciiCore", package: "engine")], path: "Sources/CutoutCommand"),
        .testTarget(name: "HierogramTests", dependencies: ["Hierogram"]),
    ]
)
