// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Spike",
    dependencies: [.package(path: "../..")],
    targets: [
        .executableTarget(
            name: "App",
            dependencies: ["TestHooks", .product(name: "WasmSplit", package: "swift-wasm-split")],
            swiftSettings: [
                .enableExperimentalFeature("Extern"),
                .enableExperimentalFeature("Embedded"),
                .unsafeFlags(["-wmo"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "--emit-relocs", "-Xclang-linker", "-mexec-model=reactor"]),
            ]
        ),
        .target(name: "TestHooks"),
    ]
)
