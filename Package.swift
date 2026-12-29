// swift-tools-version: 6.0
import PackageDescription

let package: Package = Package(
    name: "NivreluneUI",
    platforms: [.macOS(.v15)],
    products: [.library(name: "NivreluneUI", type: .static, targets: ["NivreluneUI"])],
    dependencies: [
        .package(url: "https://github.com/ymuichiro/notelligent-ui.git", exact: "1.1.0"),
    ],
    targets: [
        .target(name: "NivreluneUI",
                dependencies: [.product(name: "NotelligentUI", package: "notelligent-ui")],
                path: "UIComponents"),
        .testTarget(name: "NivreluneUITests", dependencies: ["NivreluneUI"], path: "Tests/UI"),
    ]
)
