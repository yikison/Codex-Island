// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IslandTerminalKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "IslandTerminalKit", type: .static, targets: ["IslandTerminalKit"])],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git",
                 revision: "222bb3b8dfeeb64ebc37873f5564e5fd241fcbb5"),
    ],
    targets: [.target(name: "IslandTerminalKit", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")])]
)
