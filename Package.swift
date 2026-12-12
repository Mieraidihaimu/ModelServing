// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ModelServing",
    platforms: [.macOS(.v26), .iOS("27.0")],
    products: [.library(name: "ModelServingClient", targets: ["ModelServingClient"])],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.29.1"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        .package(url: "https://github.com/mlalma/kokoro-ios", exact: "1.0.10"),
        .package(url: "https://github.com/mlalma/MLXUtilsLibrary.git", exact: "0.0.6"),
    ],
    targets: [
        .target(
            name: "ModelServingClient",
            dependencies: [.target(name: "InferenceEngine", condition: .when(platforms: [.iOS]))],
            path: "Client/Sources/ModelServingClient",
            resources: [.process("Resources")]
        ),
        .testTarget(name: "ModelServingClientTests", dependencies: ["ModelServingClient"], path: "Tests/ModelServingTests", resources: [.copy("Fixtures")]),
        .target(
            name: "InferenceEngine",
            dependencies: [
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "KokoroSwift", package: "kokoro-ios"),
                .product(name: "MLXUtilsLibrary", package: "MLXUtilsLibrary"),
            ],
            path: "Worker/Sources/InferenceEngine",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "InferenceWorker",
            dependencies: ["InferenceEngine"],
            path: "Worker/Sources/InferenceWorker",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/PackageFrameworks"])]
        )
    ]
)
