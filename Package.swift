// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SheafCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "SheafCore", targets: ["SheafCore"])],
    targets: [
        .target(name: "SheafCore"),
        .testTarget(name: "SheafCoreTests", dependencies: ["SheafCore"])
    ],
    swiftLanguageModes: [.v6]
)
