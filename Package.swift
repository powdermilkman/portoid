// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "PhoneWindows",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PhoneWindows",
            path: "Sources/PhoneWindows",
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
            name: "PhoneWindowsViewer",
            path: "Sources/PhoneWindowsViewer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
