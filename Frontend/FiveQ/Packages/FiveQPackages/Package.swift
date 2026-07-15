// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FiveQPackages",
    platforms: [
        .iOS("26.0"),
        .macOS("15.0"),
    ],
    products: [
        .library(name: "FiveQDomain", targets: ["FiveQDomain"]),
        .library(name: "FiveQData", targets: ["FiveQData"]),
        .library(name: "FiveQMedia", targets: ["FiveQMedia"]),
        .library(name: "FiveQDesign", targets: ["FiveQDesign"]),
    ],
    targets: [
        .target(name: "FiveQDomain"),
        .target(
            name: "FiveQData",
            dependencies: ["FiveQDomain"]
        ),
        .target(
            name: "FiveQMedia",
            dependencies: ["FiveQDomain"]
        ),
        .target(name: "FiveQDesign"),
        .testTarget(
            name: "FiveQPackagesTests",
            dependencies: [
                "FiveQDomain",
                "FiveQData",
                "FiveQMedia",
                "FiveQDesign",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
