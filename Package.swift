// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CommishKit",
    // The package is for iPhone and iPad apps. macOS is listed so its own tests run on a Mac.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "CommishKit", targets: ["CommishKit"])
    ],
    targets: [
        .target(
            name: "CommishKit",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "CommishKitTests",
            dependencies: ["CommishKit"],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
    ]
)
