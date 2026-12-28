// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ExtensionImport",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "ExtensionImport", targets: ["ExtensionImport"])],
    targets: [
        .systemLibrary(name: "CEZlib", path: "Sources/CEZlib"),
        .target(name: "ExtensionImport", dependencies: ["CEZlib"]),
        .executableTarget(name: "extimport-check", dependencies: ["ExtensionImport"]),
    ]
)
