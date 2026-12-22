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

// These flags let `swift build`/`swift test` find Xcode's macro and Swift Testing plugins when
// the active developer directory is the Command Line Tools. When DEVELOPER_DIR already selects
// a full Xcode they are unnecessary, and on some toolchains (Swift 6.3 / Xcode 26.6) the extra
// `-plugin-path` reaches the link step and fails with "unexpected input file".
let developerDirIsExplicit = ProcessInfo.processInfo.environment["DEVELOPER_DIR"].map { !$0.isEmpty } ?? false

if !developerDirIsExplicit && FileManager.default.fileExists(atPath: xcodePluginsPath) {
    sharedSwiftSettings.append(.unsafeFlags(["-plugin-path", xcodePluginsPath]))
    testSwiftSettings.append(.unsafeFlags([
        "-plugin-path", xcodePluginsPath,
        "-plugin-path", xcodeTestingPluginsPath,
        "-F", xcodeFrameworksPath,
        "-I", xcodeLibPath
    ]))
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
