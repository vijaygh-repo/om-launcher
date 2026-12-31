// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPlugin = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
var testSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v5)
]
if FileManager.default.fileExists(atPath: cltTestingPlugin) {
    testSwiftSettings.append(
        .unsafeFlags([
            "-Xfrontend", "-load-plugin-library",
            "-Xfrontend", cltTestingPlugin
        ])
    )
}

let package = Package(
    name: "OMLauncher",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "OMLauncherCore",
            targets: ["OMLauncherCore"]
        ),
        .executable(
            name: "OMLauncherApp",
            targets: ["OMLauncherApp"]
        )
    ],
    targets: [
        .target(
            name: "OMLauncherCore",
            path: "Sources/OMLauncherCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "OMLauncherApp",
            dependencies: ["OMLauncherCore"],
            path: "Sources/OMLauncherApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "OMLauncherTests",
            dependencies: ["OMLauncherCore"],
            path: "Sources/OMLauncherTests",
            swiftSettings: testSwiftSettings
        )
    ]
)
