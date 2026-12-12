// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ModelServingClient",
    platforms: [.macOS(.v13)],
    products: [.library(name: "ModelServingClient", targets: ["ModelServingClient"])],
    targets: [.target(name: "ModelServingClient", exclude: ["Resources"])]
)
