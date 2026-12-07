// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Clip",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "Clip", targets: ["Clip"])],
    targets: [.executableTarget(name: "Clip")],
    swiftLanguageModes: [.v5]
)
