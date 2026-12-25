// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "swift-dandelion-mesh",
    platforms: [.iOS(.v17), .macCatalyst(.v17), .macOS(.v14)],
    products: [
        .library(name: "DandelionMesh", targets: ["DandelionMesh"]),
    ],
    targets: [
        .target(name: "DandelionMesh"),
        .testTarget(name: "DandelionMeshTests", dependencies: ["DandelionMesh"]),
    ]
)

// Apple platforms have CryptoKit. Elsewhere swift-crypto offers the same API, which is enough to
// develop and test the package on Linux.
#if os(Linux)
package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"))
for target in package.targets where target.name == "DandelionMesh" {
    target.dependencies.append(.product(name: "Crypto", package: "swift-crypto"))
}
#endif
