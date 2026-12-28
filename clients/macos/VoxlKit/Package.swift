// swift-tools-version:6.0
import PackageDescription

// VoxlProtocol is pure Swift and also builds and tests on Linux. VoxlKit needs Apple's
// Network, VideoToolbox and Security frameworks, so it only exists on macOS.
let package = Package(
    name: "VoxlKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "VoxlProtocol", targets: ["VoxlProtocol"])],
    targets: [
        .target(name: "VoxlProtocol"),
        .testTarget(name: "VoxlProtocolTests", dependencies: ["VoxlProtocol"]),
    ]
)

#if os(macOS)
package.products.append(.library(name: "VoxlKit", targets: ["VoxlKit"]))
package.targets += [
    .target(name: "VoxlKit", dependencies: ["VoxlProtocol"]),
    .testTarget(name: "VoxlKitTests", dependencies: ["VoxlKit"], resources: [.copy("Fixtures")]),
]
#endif
