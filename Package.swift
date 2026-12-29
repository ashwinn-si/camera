// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Camera",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Camera", path: "Sources/Camera"),
        .testTarget(name: "CameraTests", dependencies: ["Camera"], path: "Tests/CameraTests"),
    ]
)
