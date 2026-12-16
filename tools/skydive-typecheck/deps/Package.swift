// swift-tools-version:6.0
import PackageDescription
let package = Package(name: "Deps", platforms: [.macOS(.v14)],
  dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    .package(url: "https://github.com/apple/swift-certificates", exact: "1.21.1"),
    .package(url: "https://github.com/apple/swift-asn1", exact: "1.7.3"),
    .package(url: "https://github.com/apple/swift-crypto", exact: "5.0.3"),
  ],
  targets: [.target(name: "Deps", dependencies: [
    .product(name: "Sparkle", package: "Sparkle"),
    .product(name: "X509", package: "swift-certificates"),
    .product(name: "SwiftASN1", package: "swift-asn1"),
    .product(name: "Crypto", package: "swift-crypto")])])
