// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "LazyDemo",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../.."),
        // ElementaryRouter is experimental, behind a trait.
        .package(url: "https://github.com/elementary-swift/elementary-ui", .upToNextMinor(from: "0.10.0"), traits: ["ExperimentalRouter"]),
        .package(url: "https://github.com/swiftwasm/JavaScriptKit", .upToNextMinor(from: "0.65.0")),
    ],
    targets: [
        .executableTarget(
            name: "App",
            dependencies: [
                .product(name: "WasmSplit", package: "swift-wasm-split"),
                .product(name: "ElementaryUI", package: "elementary-ui"),
                .product(name: "ElementaryRouter", package: "elementary-ui"),
                .product(name: "JavaScriptKit", package: "JavaScriptKit"),
                .product(name: "JavaScriptEventLoop", package: "JavaScriptKit"),
            ],
            swiftSettings: [.enableExperimentalFeature("Extern")],
            linkerSettings: [
                // Keep the symbol table and relocations: wasm-split needs them.
                .unsafeFlags(["-Xlinker", "--emit-relocs"]),
                // String comparison and Character iteration need the Unicode tables in Embedded Swift.
                .unsafeFlags(["-Xlinker", "-lswiftUnicodeDataTables"]),
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
