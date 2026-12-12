// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ModelServing",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "ModelServingClient", targets: ["ModelServingClient"]),
        .library(name: "ModelServingSpeech", targets: ["ModelServingSpeech"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.29.1"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        .package(url: "https://github.com/mlalma/kokoro-ios", exact: "1.0.10"),
        .package(url: "https://github.com/mlalma/MLXUtilsLibrary.git", exact: "0.0.6"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21"),
    ],
    targets: [
        .target(
            name: "ModelServingClient",
            dependencies: [
                .target(name: "InferenceEngine", condition: .when(platforms: [.iOS])),
                .target(name: "ModelServingSpeech", condition: .when(platforms: [.iOS])),
            ],
            path: "Client/Sources/ModelServingClient",
            resources: [.process("Resources")]
        ),
        .testTarget(name: "ModelServingClientTests", dependencies: ["ModelServingClient"], path: "Tests/ModelServingTests", resources: [.copy("Fixtures")]),
        .target(
            name: "InferenceEngine",
            dependencies: [
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                "ModelServingSpeech",
            ],
            path: "Worker/Sources/InferenceEngine",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ModelServingSpeech",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "KokoroSwift", package: "kokoro-ios"),
                .product(name: "MLXUtilsLibrary", package: "MLXUtilsLibrary"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            path: "Worker/Sources/ModelServingSpeech"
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
