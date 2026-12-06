// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EPTLaunchKit",
    platforms: [.iOS(.v18), .macOS(.v15), .tvOS(.v18), .visionOS(.v2)],
    products: [
        .library(name: "EPTLaunchKit", targets: ["EPTLaunchKit"]),
    ],
    targets: [
        // The FlightScope Mevo+ binary protocol on TCP port 5100, a Swift port of ironsight
        // (MIT OR Apache-2.0, see NOTICE). Foundation, Network and os only.
        .target(name: "EPTLaunchKit"),
        .testTarget(name: "EPTLaunchKitTests", dependencies: ["EPTLaunchKit"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
