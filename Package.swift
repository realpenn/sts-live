// swift-tools-version: 6.2

import Foundation
import PackageDescription

let commandLineToolsLibraries = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
let usesCommandLineToolsTestingInterop = FileManager.default.fileExists(
    atPath: "\(commandLineToolsLibraries)/lib_TestingInterop.dylib"
)
let testLinkerSettings: [LinkerSetting] = usesCommandLineToolsTestingInterop
    ? [.unsafeFlags([
        "-L\(commandLineToolsLibraries)",
        "-Xlinker", "-rpath", "-Xlinker", commandLineToolsLibraries,
    ])]
    : []

let package = Package(
    name: "sts-live",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "STSProtocol", targets: ["STSProtocol"]),
        .library(name: "STSCore", targets: ["STSCore"]),
        .executable(name: "sts-live-sidecar", targets: ["STSLiveSidecar"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/swiftlang/swift-testing.git",
            exact: "6.3.2"
        ),
    ],
    targets: [
        .target(name: "STSProtocol"),
        .target(name: "STSCore", dependencies: ["STSProtocol"]),
        .executableTarget(
            name: "STSLiveSidecar",
            dependencies: ["STSCore", "STSProtocol"]
        ),
        .testTarget(
            name: "STSCoreTests",
            dependencies: [
                "STSCore",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSProtocolTests",
            dependencies: [
                "STSProtocol",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSServiceTests",
            dependencies: [
                "STSCore",
                "STSProtocol",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
    ]
)
