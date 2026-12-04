// swift-tools-version:6.0
// build.sh builds this and wraps the executable in an .app bundle.
import PackageDescription

let package = Package(
    name: "PRPro",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "PRPro",
            path: "Sources/PRPro",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
