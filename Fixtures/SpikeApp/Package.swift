// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Spike",
    dependencies: [.package(name: "wasm-split", path: "../..")],
    targets: [
        .executableTarget(
            name: "App",
            dependencies: ["TestHooks", .product(name: "WasmSplit", package: "wasm-split")],
            swiftSettings: [
                .enableExperimentalFeature("Extern"),
                .enableExperimentalFeature("Embedded"),
                .unsafeFlags(["-wmo"]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "--emit-relocs", "-Xlinker", "--export=ws_exported_table", "-Xclang-linker", "-mexec-model=reactor",
                ])
            ]
        ),
        .target(name: "TestHooks"),
    ]
)
