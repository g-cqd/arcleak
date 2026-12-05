// swift-tools-version: 6.1
import PackageDescription

// Isolated benchmark package: a beta-toolchain incompatibility here can never block the main build. It measures the tree it
// sits in (`path: ".."`), not a published revision, so a change is benchmarked before it is pushed.
let package = Package(
    name: "benchmarks",
    // Tracks the main package's macOS 15 floor (IndexStoreDB in ArcLeakCore).
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: ".."),
        // The facts cache's location type (CorpusScan); the revision arcleak pins.
        .package(url: "https://github.com/g-cqd/AnalyzerKit.git", revision: "6125563e1a2556bfcc5123434190910a64c9530f"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.0"),
    ],
    targets: [
        .executableTarget(
            name: "ArcLeakBenchmarks",
            dependencies: [
                .product(name: "Benchmark", package: "benchmark"),
                .product(name: "ArcLeakCore", package: "arcleak"),
                .product(name: "ObligationCore", package: "arcleak"),
                .product(name: "CorpusScan", package: "AnalyzerKit"),
            ],
            path: "Benchmarks/ArcLeakBenchmarks",
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        ),
        .testTarget(
            name: "BenchmarksSmokeTests",
            dependencies: [.product(name: "ArcLeakCore", package: "arcleak")]
        ),
    ]
)
