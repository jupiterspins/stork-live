// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "StorkLive",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "StorkLive", targets: ["StorkLive"]),
        .executable(name: "storklive-render", targets: ["storklive-render"]),
    ],
    targets: [
        .target(name: "CStorkLiveAtomics"),
        .target(name: "StorkLive", dependencies: ["CStorkLiveAtomics"], resources: [.copy("Resources/idle.json"), .copy("Resources/idle.bin"), .copy("Resources/motion.json"), .copy("Resources/motion.bin")]),
        .executableTarget(name: "storklive-render", dependencies: ["StorkLive"]),
        .testTarget(name: "StorkLiveTests", dependencies: ["StorkLive"]),
    ]
)
