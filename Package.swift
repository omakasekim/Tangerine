// swift-tools-version: 6.0
import Foundation
import PackageDescription

let xcodePlatformDev = "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer"
let xcodePluginsPath = "\(xcodePlatformDev)/usr/lib/swift/host/plugins"
let xcodeTestingPluginsPath = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
let xcodeFrameworksPath = "\(xcodePlatformDev)/Library/Frameworks"
let xcodeLibPath = "\(xcodePlatformDev)/usr/lib"

var sharedSwiftSettings: [SwiftSetting] = []
var testSwiftSettings: [SwiftSetting] = []
var testLinkerSettings: [LinkerSetting] = []

if FileManager.default.fileExists(atPath: xcodePluginsPath) {
    sharedSwiftSettings.append(.unsafeFlags(["-plugin-path", xcodePluginsPath]))
    var testFlags = ["-plugin-path", xcodePluginsPath]
    // Not every Xcode ships a separate testing plugin directory (Xcode 26.6 does not);
    // passing a missing path makes the driver treat it as an input file and fail.
    if FileManager.default.fileExists(atPath: xcodeTestingPluginsPath) {
        testFlags += ["-plugin-path", xcodeTestingPluginsPath]
    }
    testFlags += ["-F", xcodeFrameworksPath, "-I", xcodeLibPath]
    testSwiftSettings.append(.unsafeFlags(testFlags))
    testLinkerSettings.append(.unsafeFlags([
        "-F", xcodeFrameworksPath,
        "-L", xcodeLibPath,
        "-Xlinker", "-rpath", "-Xlinker", xcodeFrameworksPath,
        "-Xlinker", "-rpath", "-Xlinker", xcodeLibPath
    ]))
}

let package = Package(
    name: "Tangerine",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Tangerine", targets: ["TangerineApp"]),
        .executable(name: "tangerine-cli", targets: ["TangerineCLI"]),
        .library(name: "TangerineKit", targets: ["TangerineKit"]),
        .executable(name: "ShowcaseGenerator", targets: ["ShowcaseGenerator"])
    ],
    targets: [
        .target(
            name: "TangerineKit",
            path: "Sources",
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "TangerineApp",
            dependencies: ["TangerineKit"],
            path: "App",
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "TangerineCLI",
            dependencies: ["TangerineKit"],
            path: "Cli",
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "ShowcaseGenerator",
            dependencies: ["TangerineKit"],
            path: "Showcase",
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "TangerineTests",
            dependencies: ["TangerineKit"],
            path: "Tests",
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        )
    ]
)
