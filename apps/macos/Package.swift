// swift-tools-version: 6.2
import PackageDescription
import Foundation

let coreLibrary = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("target/native").path

let package = Package(
    name: "TavuMac",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "Tavu", targets: ["TavuMac"])],
    dependencies: [
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.31.3"),
    ],
    targets: [
        .executableTarget(
            name: "TavuMac",
            dependencies: [
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ],
            path: "Sources/TavuMac",
            linkerSettings: [.linkedLibrary("z"), .unsafeFlags(["-L", coreLibrary, "-ltavu_core"])]
        ),
        .testTarget(
            name: "TavuMacTests",
            dependencies: ["TavuMac"],
            path: "Tests/TavuMacTests",
            resources: [.process("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
