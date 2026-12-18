// swift-tools-version:6.0
import PackageDescription

// The app's wrapper around a verbatim snapshot of BrigliaLink (the phone
// link's crypto and wire protocol, shared with Briglia CLI). `Sources/`,
// `Vectors/` and `VECTORS.md` are the snapshot and are never edited here:
// see SNAPSHOT.md. This manifest and `Tests/` are the app's.
//
// The target is declared exactly as in the CLI's own Package.swift
// (Swift 6 language mode, the same dependency, the same exact pin).
let package = Package(
    name: "BrigliaLink",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "BrigliaLink", targets: ["BrigliaLink"]),
    ],
    dependencies: [
        // Pre-1.0 and not Apple's: pinned to one exact release, the one in
        // the CLI's Package.resolved (revision ba04e9db3567bf345af7334b8e9be5727a73cc42).
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1.git", exact: "0.25.1"),
    ],
    targets: [
        .target(
            name: "BrigliaLink",
            dependencies: [
                .product(name: "P256K", package: "swift-secp256k1"),
            ],
            path: "Sources/BrigliaLink"
        ),
        .testTarget(
            name: "BrigliaLinkTests",
            dependencies: ["BrigliaLink"],
            path: "Tests/BrigliaLinkTests",
            resources: [.copy("Vectors")]
        ),
    ]
)
