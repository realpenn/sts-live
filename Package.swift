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
        .library(name: "STSMedia", targets: ["STSMedia"]),
        .library(name: "STSModels", targets: ["STSModels"]),
        .library(name: "STSAudio", targets: ["STSAudio"]),
        .library(name: "STSSecurity", targets: ["STSSecurity"]),
        .library(name: "STSService", targets: ["STSService"]),
        .library(name: "STSTranslation", targets: ["STSTranslation"]),
        .executable(name: "sts-live-sidecar", targets: ["STSLiveSidecar"]),
        .executable(name: "sts-fake-sidecar", targets: ["STSFakeSidecar"]),
        .executable(name: "sts-model-bench", targets: ["STSModelBench"]),
        .executable(name: "sts-real-api-acceptance", targets: ["STSRealAPIAcceptance"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/swiftlang/swift-testing.git",
            exact: "6.3.2"
        ),
        .package(
            url: "https://github.com/apple/swift-nio.git",
            exact: "2.101.3"
        ),
        .package(
            url: "https://github.com/kylehowells/demucs-mlx-swift",
            revision: "ed90a439e17be1859ce3831e27d1a1ae3f101270"
        ),
    ],
    targets: [
        .systemLibrary(
            name: "COnnxRuntime",
            pkgConfig: "libonnxruntime",
            providers: [.brew(["onnxruntime"])]
        ),
        .target(
            name: "ONNXRuntimeBridge",
            dependencies: ["COnnxRuntime"],
            path: "Sources/STSModels/ONNXRuntimeBridge",
            publicHeadersPath: "include"
        ),
        .target(name: "STSProtocol"),
        .target(name: "STSCore", dependencies: ["STSProtocol"]),
        .target(name: "STSMedia"),
        .target(name: "STSAudio", dependencies: ["STSMedia", "STSModels"]),
        .target(
            name: "STSModels",
            dependencies: [
                "STSMedia",
                "ONNXRuntimeBridge",
                .product(name: "DemucsMLX", package: "demucs-mlx-swift"),
            ],
            exclude: ["ONNXRuntimeBridge"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "STSSecurity",
            linkerSettings: [
                .linkedFramework("AppKit"),
            ]
        ),
        .target(
            name: "STSService",
            dependencies: [
                "STSAudio",
                "STSCore",
                "STSMedia",
                "STSModels",
                "STSProtocol",
                "STSSecurity",
                "STSTranslation",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .target(
            name: "STSTranslation",
            dependencies: ["STSAudio", "STSCore", "STSSecurity"]
        ),
        .target(
            name: "STSFakeGemini",
            dependencies: [
                "STSSecurity",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ]
        ),
        .executableTarget(
            name: "STSLiveSidecar",
            dependencies: ["STSCore", "STSProtocol", "STSSecurity", "STSService"]
        ),
        .executableTarget(
            name: "STSFakeSidecar",
            dependencies: ["STSProtocol", "STSService"]
        ),
        .executableTarget(
            name: "STSModelBench",
            dependencies: ["STSModels"]
        ),
        .executableTarget(
            name: "STSRealAPIAcceptance",
            dependencies: ["STSSecurity", "STSTranslation"]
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
            name: "STSMediaTests",
            dependencies: [
                "STSMedia",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSModelsTests",
            dependencies: [
                "STSMedia",
                "STSModels",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSAudioTests",
            dependencies: [
                "STSAudio",
                "STSMedia",
                "STSModels",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSServiceTests",
            dependencies: [
                "STSAudio",
                "STSCore",
                "STSMedia",
                "STSProtocol",
                "STSService",
                "STSTranslation",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSSecurityTests",
            dependencies: [
                "STSSecurity",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSTranslationTests",
            dependencies: [
                "STSAudio",
                "STSCore",
                "STSFakeGemini",
                "STSSecurity",
                "STSTranslation",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSRealAPIAcceptanceTests",
            dependencies: [
                "STSRealAPIAcceptance",
                "STSTranslation",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "STSLiveSidecarTests",
            dependencies: [
                "STSLiveSidecar",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "AcceptanceTests",
            dependencies: [
                "STSAudio",
                "STSCore",
                "STSMedia",
                "STSProtocol",
                "STSSecurity",
                "STSService",
                "STSTranslation",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
    ]
)
