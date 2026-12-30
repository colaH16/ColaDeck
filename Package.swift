// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ColaDeck",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ColaDeck", targets: ["ColaDeck"]),
        .executable(name: "DeckGuard", targets: ["DeckGuard"])
    ],
    targets: [
        .target(name: "DeckCore"),
        .target(name: "DeckHID", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "DeckGuardShared", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Security")]),
        .executableTarget(name: "DeckGuard", dependencies: ["DeckGuardShared"],
                          linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("SystemConfiguration")]),
        .executableTarget(name: "ColaDeck", dependencies: ["DeckCore", "DeckHID", "DeckGuardShared"]),
        .testTarget(name: "DeckCoreTests", dependencies: ["DeckCore"]),
        .testTarget(name: "DeckGuardTests", dependencies: ["DeckGuardShared"]),
        .testTarget(name: "EditorTests", dependencies: ["ColaDeck", "DeckCore", "DeckGuardShared"])
    ]
)
