// swift-tools-version: 5.9
import Foundation
import PackageDescription

func selectedDeveloperDir() -> String {
    if let value = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !value.isEmpty {
        return value
    }
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    process.arguments = ["-p"]
    process.standardOutput = pipe
    try? process.run()
    process.waitUntilExit()
    let selected = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return selected?.isEmpty == false ? selected! : "/Applications/Xcode.app/Contents/Developer"
}

let developerDir = selectedDeveloperDir()
let privateFrameworks = "\(developerDir)/Library/PrivateFrameworks"
// Xcode 27 relocated SimulatorKit.framework here, outside the developer dir.
let sharedFrameworks = "\(developerDir)/../SharedFrameworks"
// Only feed search/rpath dirs that exist on this machine so `ld` does not warn
// about the layout the active Xcode happens not to use.
let frameworkSearchDirs = [
    "/Library/Developer/PrivateFrameworks",
    privateFrameworks,
    sharedFrameworks,
].filter { FileManager.default.fileExists(atPath: $0) }
let frameworkSearchFlags = frameworkSearchDirs.map { "-F\($0)" }
let frameworkRpathFlags = frameworkSearchDirs.flatMap { ["-Xlinker", "-rpath", "-Xlinker", $0] }

// The simtool binary (`mcp` and `serve`). Kept in a subdirectory package so the embeddable logger
// products at the repo root stay dependency-light for host apps; this package pulls the
// heavier dependencies (argument-parser, swifter, Yams) and consumes the
// loggers from the root package via a path dependency.
let package = Package(
    name: "SimToolTool",
    // Not `.v15`: that needs tools version 6.0, which turns Swift 6 mode on in
    // every target.
    platforms: [.macOS("15.0"), .iOS(.v17)],
    products: [
        .executable(name: "simtool", targets: ["SimToolCLI"]),
        .library(name: "SimToolClient", targets: ["SimToolClient"]),
    ],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/apple/swift-argument-parser", .upToNextMajor(from: "1.8.1")),
        .package(url: "https://github.com/httpswift/swifter.git", from: "1.5.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.4.1"),
        // The proxy's MITM: TLS on bytes that arrived through a CONNECT, HTTP/2
        // ended on both sides, HTTP/1.1 and WebSocket frames.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.33.0"),
        // The protocol `simtool mcp` speaks: both kinds of client, and skills.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        // The SDK's logger, for `--verbose`.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "SimToolCore",
            dependencies: [
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .target(
            name: "SimToolStream",
            dependencies: ["SimToolCore"],
            swiftSettings: [
                .unsafeFlags(frameworkSearchFlags),
            ],
            linkerSettings: [
                .unsafeFlags(frameworkSearchFlags + frameworkRpathFlags + [
                    // SimulatorKit/CoreSimulator are located and dlopen'd at runtime
                    // from the active Xcode (SimulatorKit's location moved in Xcode 27),
                    // so link them weakly: a framework missing at the baked rpaths must
                    // not crash the process at launch before the runtime resolver runs.
                    "-Xlinker", "-weak_framework", "-Xlinker", "CoreSimulator",
                    "-Xlinker", "-weak_framework", "-Xlinker", "SimulatorKit",
                ]),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .target(
            name: "SimToolWeb",
            dependencies: []
        ),
        .target(
            name: "SimToolProxy",
            dependencies: [
                "SimToolCore",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
            ]
        ),
        .target(
            name: "SimToolServer",
            dependencies: [
                "SimToolCore",
                "SimToolClient",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "SimToolStateLogger", package: "SimTool"),
                "SimToolStream",
                "SimToolWeb",
                "SimToolProxy",
                .product(name: "Swifter", package: "swifter"),
            ]
        ),
        .target(
            name: "SimToolClient",
            dependencies: [
                "SimToolCore",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "SimToolStateLogger", package: "SimTool"),
            ]
        ),
        // What a command does, as functions of a project and a request: no argv,
        // no terminal, no process-wide state. Both the MCP tools and the viewer's
        // routes build on it; the compiler keeps ArgumentParser, the
        // server and the stream out of it.
        .target(
            name: "SimToolOperations",
            dependencies: [
                "SimToolCore",
                "SimToolClient",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
            ]
        ),
        // `simtool mcp`'s tools: declared with a small DSL, run in-process as jobs.
        .target(
            name: "SimToolMCP",
            dependencies: [
                "SimToolCore",
                "SimToolClient",
                "SimToolOperations",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(
            name: "SimToolCLI",
            dependencies: [
                "SimToolCore",
                "SimToolClient",
                "SimToolOperations",
                "SimToolMCP",
                "SimToolStream",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                "SimToolServer",
                "SimToolProxy",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "SimToolWebTests",
            dependencies: ["SimToolWeb"]
        ),
        .testTarget(
            name: "SimToolStreamTests",
            dependencies: ["SimToolStream"]
        ),
        .testTarget(
            name: "SimToolCoreTests",
            dependencies: ["SimToolCore", .product(name: "SimToolNetworkLogger", package: "SimTool")]
        ),
        .testTarget(
            name: "SimToolClientTests",
            dependencies: ["SimToolClient"]
        ),
        .testTarget(
            name: "SimToolServerTests",
            dependencies: [
                "SimToolClient",
                "SimToolCore",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "SimToolStateLogger", package: "SimTool"),
                "SimToolServer",
            ]
        ),
        .testTarget(
            name: "SimToolProxyTests",
            dependencies: [
                "SimToolProxy",
                "SimToolCore",
                .product(name: "SimToolNetworkLogger", package: "SimTool"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
            ],
            exclude: ["Protobuf/Fixtures"]
        ),
        .testTarget(
            name: "SimToolOperationsTests",
            dependencies: ["SimToolOperations", "SimToolCore", "SimToolClient"]
        ),
        .testTarget(
            name: "SimToolMCPTests",
            dependencies: ["SimToolMCP", "SimToolOperations", "SimToolCore", "SimToolClient"]
        ),
        .testTarget(
            name: "SimToolCLITests",
            dependencies: ["SimToolCLI", "SimToolOperations", "SimToolMCP"]
        ),
    ]
)
