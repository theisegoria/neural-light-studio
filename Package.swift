// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeuralLightStudio",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .executable(name: "neural-light", targets: ["CommandLineTool"])
    ],
    targets: [
        .target(name: "LightRuntime", path: "Runtime", exclude: ["nlight_decode.metal"], publicHeadersPath: "."),
        .target(name: "Baker", dependencies: ["LightRuntime"], path: "Sources/Baker"),
        .target(name: "StudioKit", dependencies: ["Baker","LightRuntime"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["StudioKit"], path: "Tests/KitTests")
    ]
)
