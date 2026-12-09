// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "SwiftSshVPN",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SwiftSshVPN", targets: ["SwiftSshVPN"]),
        .executable(name: "SwiftSshVPNHelper", targets: ["SwiftSshVPNHelper"]),
        .executable(name: "swiftsshvpnctl", targets: ["swiftsshvpnctl"])
    ],
    dependencies: [
        .package(url: "https://github.com/DimaRU/Libssh2Prebuild", exact: "1.11.0-OpenSSL-1-1-1w"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.20.0")
    ],
    targets: [
        .executableTarget(
            name: "SwiftSshVPN",
            dependencies: [
                .product(name: "CSSH", package: "Libssh2Prebuild"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "HelperAuthorization",
                "FileTransfer",
                "CommandLineControl"
            ],
            resources: [
                .copy("Resources/hev-socks5-tunnel"),
                .copy("Resources/vpn-helper.sh"),
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/china_ipv4.txt")
            ]
        ),
        .executableTarget(
            name: "SwiftSshVPNHelper",
            dependencies: ["HelperAuthorization"],
            path: "Sources/SwiftSshVPNHelper"
        ),
        .target(
            name: "HelperAuthorization"
        ),
        .target(
            name: "FileTransfer"
        ),
        .target(
            name: "CommandLineControl"
        ),
        .executableTarget(
            name: "swiftsshvpnctl",
            dependencies: ["CommandLineControl"],
            path: "Sources/swiftsshvpnctl"
        ),
        .testTarget(
            name: "SwiftSshVPNTests",
            dependencies: ["SwiftSshVPN", "HelperAuthorization", "FileTransfer", "CommandLineControl"]
        ),
        .testTarget(
            name: "FileTransferTests",
            dependencies: ["FileTransfer"]
        ),
        .testTarget(
            name: "CommandLineControlTests",
            dependencies: ["CommandLineControl"]
        )
    ]
)
