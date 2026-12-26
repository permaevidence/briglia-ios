// swift-tools-version:6.0
import PackageDescription

// A test peer for the app (macOS, command line): the assistant's end of
// the phone link (BrigliaLink's `AssistantLink`, from the same snapshot the
// app uses) and a fake relay on the loopback interface. TEST ONLY: it is
// not Briglia, runs no model and keeps everything in memory. See README.md.
let package = Package(
    name: "briglia-testpeer",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PeerCore", targets: ["PeerCore"]),
    ],
    dependencies: [
        .package(path: "../../Packages/BrigliaLink"),
    ],
    targets: [
        .target(
            name: "PeerCore",
            dependencies: [.product(name: "BrigliaLink", package: "BrigliaLink")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "briglia-testpeer",
            dependencies: ["PeerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
