// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SSHCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "SSHCore", targets: ["SSHCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1"),
        // Citadel 用的就是这个 NIOSSH 分支，这里写同一个地址，保证只解析出一份
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.12.3" ..< "4.0.0"),
    ],
    targets: [
        // OpenSSH 的 bcrypt_pbkdf（解密带密码的私钥），来自 OpenBSD，经 Citadel（MIT）改编
        .target(name: "CSSHBcrypt"),
        .target(
            name: "SSHCore",
            dependencies: [
                "CSSHBcrypt",
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ]
        ),
        // 端到端测试：在 GitHub 的 Linux 机器上连真正的 OpenSSH 服务器
        .executableTarget(
            name: "sshcore-e2e",
            dependencies: [
                "SSHCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
    ]
)
