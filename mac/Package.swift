// swift-tools-version:5.9
import PackageDescription

// FluxCord P2P for macOS (Apple Silicon). libopus is linked statically from Homebrew in CI
// (see .github/workflows/mac.yml), so the .app has no external dylib dependencies.
let package = Package(
    name: "FluxP2PMac",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(name: "COpus", path: "Sources/COpus"),
        .executableTarget(
            name: "FluxP2PMac",
            dependencies: ["COpus"],
            path: "Sources/FluxP2PMac",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I/opt/homebrew/include"])],
            linkerSettings: [.unsafeFlags(["/opt/homebrew/opt/opus/lib/libopus.a"])]
        ),
    ]
)
