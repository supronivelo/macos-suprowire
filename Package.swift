// swift-tools-version:6.0
import PackageDescription

var products: [Product] = [
    .library(name: "SuproWireKit", targets: ["SuproWireKit"]),
]

var targets: [Target] = [
    .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
    .target(
        name: "SuproWireKit",
        dependencies: ["CSQLite"],
        resources: [.copy("Resources/i18n")]
    ),
    .testTarget(
        name: "SuproWireKitTests",
        dependencies: ["SuproWireKit", "CSQLite"],
        resources: [.copy("Fixtures")]
    ),
]

// The menu bar app needs AppKit. Keep the Kit and its tests buildable on Linux.
#if os(macOS)
products.append(.executable(name: "SuproWireMenu", targets: ["SuproWireMenu"]))
targets.append(.executableTarget(
    name: "SuproWireMenu",
    dependencies: ["SuproWireKit"],
    resources: [.copy("Resources/suprowire.png"), .copy("Resources/icons")],
    linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("ServiceManagement")]
))
targets.append(.testTarget(name: "SuproWireMenuTests", dependencies: ["SuproWireMenu", "SuproWireKit"]))
#endif

let package = Package(
    name: "SuproWire",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
