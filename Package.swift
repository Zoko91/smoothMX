// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SmoothMX",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SmoothMX", targets: ["SmoothMX"])
    ],
    targets: [
        .executableTarget(
            name: "SmoothMX",
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
