// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "caretaker",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "caretaker", targets: ["caretaker"]),
    ],
    targets: [
        .target(name: "CNative"),
        .target(name: "CaretakerCore", dependencies: ["CNative"]),
        .executableTarget(name: "caretaker", dependencies: ["CaretakerCore"]),
        .testTarget(name: "CaretakerCoreTests", dependencies: ["CaretakerCore"]),
    ]
)
