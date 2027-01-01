// swift-tools-version:6.2
import CompilerPluginSupport
import PackageDescription

let modernSwift: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "wasm-split",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "WasmSplit", targets: ["WasmSplit"]),
        .executable(name: "wasm-split", targets: ["wasm-split"]),
        .plugin(name: "WasmSplitPlugin", targets: ["WasmSplitPlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax", "600.0.0"..<"605.0.0"),
        // For the splitter and its CLI only; nothing here is linked into apps.
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.3.0"),
        .package(url: "https://github.com/swiftwasm/WasmKit", from: "0.5.1"),
    ],
    targets: [
        // Runtime + macro declaration. Compiles for Embedded Swift (the embedded SDK adds `-enable-experimental-feature Embedded`).
        .target(
            name: "WasmSplit",
            dependencies: ["WasmSplitMacros"],
            // The loader: PackageToJS adds it to the app's package (see `instantiateHooks` in bridge-js.config.json).
            exclude: ["JavaScript", "bridge-js.config.json"],
            swiftSettings: [.enableExperimentalFeature("Extern")]
        ),
        .macro(
            name: "WasmSplitMacros",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftDiagnostics", package: "swift-syntax"),
            ],
            swiftSettings: modernSwift
        ),
        .target(
            name: "WasmSplitCore",
            dependencies: [
                .product(name: "WasmParser", package: "WasmKit"),
                .product(name: "BitCollections", package: "swift-collections"),
                .product(name: "DequeModule", package: "swift-collections"),
            ],
            swiftSettings: modernSwift
        ),
        .executableTarget(
            name: "wasm-split",
            dependencies: ["WasmSplitCore", .product(name: "ArgumentParser", package: "swift-argument-parser")],
            swiftSettings: modernSwift
        ),
        // `swift package wasm-split`: runs `wasm-split` on PackageToJS's output.
        .plugin(
            name: "WasmSplitPlugin",
            capability: .command(
                intent: .custom(verb: "wasm-split", description: "Split the package built by `swift package js`")
            ),
            dependencies: ["wasm-split"]
        ),
        .testTarget(
            name: "WasmSplitCoreTests",
            dependencies: ["WasmSplitCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: modernSwift
        ),
        .testTarget(
            name: "WasmSplitMacrosTests",
            dependencies: [
                "WasmSplitMacros",
                .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ],
            swiftSettings: modernSwift
        ),
    ]
)
