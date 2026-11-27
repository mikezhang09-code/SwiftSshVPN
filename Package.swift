// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "SwiftSshVPN",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SwiftSshVPN", targets: ["SwiftSshVPN"])
    ],
    dependencies: [
        .package(url: "https://github.com/DimaRU/Libssh2Prebuild", exact: "1.11.0-OpenSSL-1-1-1w")
    ],
    targets: [
        .executableTarget(
            name: "SwiftSshVPN",
            dependencies: [
                .product(name: "CSSH", package: "Libssh2Prebuild")
            ],
            resources: [
                .copy("Resources/hev-socks5-tunnel"),
                .copy("Resources/vpn-helper.sh")
            ]
        )
    ]
)
