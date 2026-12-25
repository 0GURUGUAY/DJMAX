// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DJMax",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "DJMax", targets: ["DJMax"])],
    targets: [.executableTarget(name: "DJMax", path: "Sources")]
)
