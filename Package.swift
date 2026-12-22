// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Portoid",
    platforms: [.macOS(.v14)],
    targets: [
        // The encrypted connection to the phone's helper, used by the launcher and the windows.
        .target(
            name: "PortoidTunnel",
            path: "Sources/PortoidTunnel",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Portoid",
            dependencies: ["PortoidTunnel"],
            path: "Sources/Portoid",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // File Provider extension (Finder sidebar). Built as an executable whose entry point
        // is NSExtensionMain; build.sh wraps it into PhoneFiles.appex inside the app.
        .executableTarget(
            name: "PhoneFiles",
            path: "Sources/PhoneFiles",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"]),
                             .linkedFramework("FileProvider")]
        ),
        // Share menu extension ("Send to Phone"). Like PhoneFiles: an NSExtensionMain executable
        // that build.sh wraps into PhoneShare.appex inside the app.
        .executableTarget(
            name: "PhoneShare",
            path: "Sources/PhoneShare",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]
        ),
        // Background helper that holds the Finder extension (see FinderSidebar.swift).
        .executableTarget(
            name: "PortoidPlace",
            path: "Sources/PortoidPlace",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("FileProvider")]
        ),
        .executableTarget(
            name: "PortoidViewer",
            dependencies: ["PortoidTunnel"],
            path: "Sources/PortoidViewer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
