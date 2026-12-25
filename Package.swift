// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoBrowser",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "PhotoBrowser", targets: ["PhotoBrowser"])],
    targets: [
        .target(name: "PhotoBrowserCore"),
        .executableTarget(name: "PhotoBrowser", dependencies: ["PhotoBrowserCore"])
    ],
    swiftLanguageModes: [.v5]
)
