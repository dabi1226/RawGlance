// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoBrowser",
    defaultLocalization: "en",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "PhotoBrowser", targets: ["PhotoBrowser"])],
    targets: [
        .target(name: "PhotoBrowserCore", resources: [.process("Resources")]),
        .executableTarget(name: "PhotoBrowser", dependencies: ["PhotoBrowserCore"])
    ],
    swiftLanguageModes: [.v5]
)
