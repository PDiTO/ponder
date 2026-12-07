// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PonderApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PonderApp", targets: ["PonderApp"])
    ],
    targets: [
        .executableTarget(
            name: "PonderApp",
            path: "Sources/PonderApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        // Pure logic only. Never construct HistoryStore here: it reads and prunes the real
        // ~/Library/Application Support/Ponder of whoever runs the tests.
        .testTarget(
            name: "PonderAppTests",
            dependencies: ["PonderApp"],
            path: "Tests/PonderAppTests"
        )
    ]
)
