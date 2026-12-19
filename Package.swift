// swift-tools-version:5.9
// Stork Live for Swift (iOS and macOS): the native client, as a Swift package you can add by this repository's URL.
//
//   .package(url: "https://github.com/jupiterspins/stork-live.git", from: "…")   ->   .product(name: "StorkLive", package: "stork-live")
//
// This manifest offers the library only. Its sources live in sdk/swift, which has its own manifest for the command-line tool,
// the tests and the parity tools (cd sdk/swift && swift test). See sdk/swift/README.md.
import PackageDescription

let package = Package(
    name: "StorkLive",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "StorkLive", targets: ["StorkLive"]),
    ],
    targets: [
        .target(name: "CStorkLiveAtomics", path: "sdk/swift/Sources/CStorkLiveAtomics"),
        .target(
            name: "StorkLive",
            dependencies: ["CStorkLiveAtomics"],
            path: "sdk/swift/Sources/StorkLive",
            resources: [.copy("Resources/idle.json"), .copy("Resources/idle.bin"), .copy("Resources/motion.json"), .copy("Resources/motion.bin")]
        ),
    ]
)
