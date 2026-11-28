// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ClaudeDeck",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The terminal under each session: a VT emulator and a PTY with a shell in it.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.2"),
    ],
    targets: [
        .executableTarget(name: "ClaudeDeck", dependencies: ["SwiftTerm"], path: "Sources/ClaudeDeck")
    ]
)
