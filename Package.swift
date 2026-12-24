// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Flickrino",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FlickrKit", targets: ["FlickrKit"]),
        .executable(name: "Flickrino", targets: ["Flickrino"]),
    ],
    targets: [
        .target(
            name: "FlickrKit"
        ),
        .executableTarget(
            name: "Flickrino",
            dependencies: ["FlickrKit"]
        ),
        .testTarget(
            name: "FlickrKitTests",
            dependencies: ["FlickrKit"]
        ),
        .testTarget(
            name: "FlickrinoTests",
            dependencies: ["Flickrino", "FlickrKit"]
        ),
    ]
)
