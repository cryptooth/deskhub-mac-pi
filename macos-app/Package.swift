// swift-tools-version:5.9
// DeskHub.app: a menu-bar app that runs and watches the Python companion.
// Build the .app with scripts/build-app.sh (swift build alone gives a bare binary).
import PackageDescription

let package = Package(
    name: "DeskHub",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DeskHub",
            path: "Sources/DeskHub"
        )
    ]
)
