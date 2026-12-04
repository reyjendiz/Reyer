// swift-tools-version:5.10
// Reyer for macOS: a native SwiftUI app (Liquid Glass on macOS 26) playing through libmpv.
import PackageDescription

let package = Package(
    name: "Reyer",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "Cmpv", path: "Sources/Cmpv", pkgConfig: "mpv", providers: [.brew(["mpv"])]),
        .executableTarget(name: "Reyer", dependencies: ["Cmpv"], path: "Sources/Reyer"),
    ]
)
