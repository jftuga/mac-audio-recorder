// swift-tools-version: 6.3
// Package manifest for the mac-audio-recorder project, producing the audiorec
// executable. The linker settings embed Resources/Info.plist into the binary's
// __TEXT,__info_plist section so TCC can attribute permission grants to this
// binary rather than to the invoking terminal. Build from the package root.

import PackageDescription

let package = Package(
    name: "mac-audio-recorder",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "audiorec", targets: ["audiorec"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2")
    ],
    targets: [
        .executableTarget(
            name: "audiorec",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Resources/Info.plist"])
            ]
        ),
        .testTarget(
            name: "audiorecTests",
            dependencies: ["audiorec"]
        )
    ]
)
