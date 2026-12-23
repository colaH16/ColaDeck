// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ColaDeck",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ColaDeck", targets: ["ColaDeck"])],
    targets: [
        .target(name: "DeckCore"),
        .executableTarget(name: "ColaDeck", dependencies: ["DeckCore"]),
        .testTarget(name: "DeckCoreTests", dependencies: ["DeckCore"]),
        .testTarget(name: "EditorTests", dependencies: ["ColaDeck", "DeckCore"])
    ]
)
