// swift-tools-version: 6.2
import PackageDescription

// Swift 5 language mode: the engine guards its shared state with actors and
// locks, and the UI is main-actor isolated by annotation.
let settings: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "InboxReaper",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "InboxReaper", targets: ["InboxReaper"]),
        .executable(name: "reaper-check", targets: ["reaper-check"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/ml-explore/mlx-swift-lm", .upToNextMinor(from: "3.33.0"),
            traits: []),
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "1.0.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
    ],
    targets: [
        // Everything except the local model and the UI; Foundation-only
        .target(name: "ReaperCore", swiftSettings: settings),
        // The on-device yes/no classifier (mlx-swift)
        .target(
            name: "ReaperMLX",
            dependencies: [
                "ReaperCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: settings),
        .executableTarget(
            name: "InboxReaper", dependencies: ["ReaperCore", "ReaperMLX"],
            swiftSettings: settings),
        // Developer tool: compares the Swift engine with the Python one
        .executableTarget(
            name: "reaper-check", dependencies: ["ReaperCore", "ReaperMLX"],
            swiftSettings: settings),
        .testTarget(
            name: "ReaperCoreTests", dependencies: ["ReaperCore"], swiftSettings: settings),
    ]
)
