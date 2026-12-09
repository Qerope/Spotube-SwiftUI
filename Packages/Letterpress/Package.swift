// swift-tools-version: 5.9
import PackageDescription
// Vendored copy of the Letterpress kit (see hamed-uikit, version in Sources/Letterpress/Letterpress.swift).
let package = Package(
    name: "Letterpress",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "Letterpress", targets: ["Letterpress"])],
    targets: [.target(name: "Letterpress")]
)
