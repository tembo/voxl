// swift-tools-version:6.0
import PackageDescription

// The app. Everything without a window lives in VoxlKit/. `./build.sh` makes voxl.app.
let package = Package(
    name: "Voxl",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "VoxlKit")],
    targets: [
        .executableTarget(
            name: "Voxl",
            dependencies: [
                .product(name: "VoxlKit", package: "VoxlKit"),
                .product(name: "VoxlProtocol", package: "VoxlKit"),
            ],
            path: "App/Sources/Voxl"
        ),
        .testTarget(name: "VoxlTests", dependencies: ["Voxl"], path: "App/Tests/VoxlTests"),
    ]
)
