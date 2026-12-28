// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PacketImport",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "PacketImport", targets: ["PacketImport"]),
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(name: "PacketImport", dependencies: ["CZlib"]),
        .executableTarget(name: "packetimport-check", dependencies: ["PacketImport"]),
    ]
)
