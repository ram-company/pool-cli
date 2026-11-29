// swift-tools-version: 6.2

import Foundation
import PackageDescription

/// In the monorepo PoolKit (`../ios`) and its undocumented macOS interfaces (`../spi`) build from source. The public
/// repository holds this folder alone and gets their modules as prebuilt binaries; set `POOL_KIT_BINARIES` to a
/// folder holding that package to build against a copy that is not published.
let localBinaries = Context.environment["POOL_KIT_BINARIES"]
let fromSource = localBinaries == nil
    && FileManager.default.fileExists(atPath: Context.packageDirectory + "/../ios/Engine/SearchEngineKit/Sources")
let binariesVersion: Version = "0.1.1"

let poolKit: [Package.Dependency] = if fromSource {
    [.package(path: "../ios"), .package(path: "../spi")]
} else if let localBinaries {
    [.package(path: localBinaries)]
} else {
    [.package(url: "https://github.com/ram-company/pool-kit-binaries", exact: binariesVersion)]
}

/// A path dependency is named after its folder.
let binaries = localBinaries.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() } ?? "pool-kit-binaries"

func kit(_ product: String) -> Target.Dependency {
    .product(name: product, package: fromSource ? "ios" : binaries)
}

/// The interfaces macOS does not document, apart so a host that must not link them never does.
func spi(_ product: String) -> Target.Dependency {
    .product(name: product, package: fromSource ? "spi" : binaries)
}

/// Set when Pool builds the modules it ships as binaries: stable interfaces, so a newer compiler still reads them.
let binaryInterfaces: [SwiftSetting] = Context.environment["POOL_BINARY_INTERFACES"] == nil
    ? [] : [.unsafeFlags(["-enable-library-evolution", "-emit-module-interface"])]

let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .treatWarning("ExplicitSendable", as: .error),
]

let package = Package(
    name: "pool",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .executable(name: "pool", targets: ["pool"]),
    ],
    dependencies: poolKit + [
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.5"),
        // The command-line parser. Kept out of sdk/ios so apps that embed PoolKit never resolve it.
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.6.0"),
        // Same cap as sdk/ios: Collections 1.7 does not build with the Swift 6.4 toolchain.
        .package(url: "https://github.com/apple/swift-collections", .upToNextMinor(from: "1.6.0")),
        // Reads the Hugging Face tokenizer.json of optional models (`pool models install`).
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
    ],
    targets: [
        .target(
            name: "PoolCLICore",
            dependencies: [
                kit("SearchEngineKit"),
                kit("PoolKit"),
                kit("PoolSources"),
                kit("PoolFolderSource"),
                kit("PoolPhotoLibrary"),
                kit("PoolPhotoLibraryInternals"),
                kit("PoolFaces"),
                kit("PoolFacesVision"),
                kit("PoolFacesCoreML"),
                kit("PoolFaceGrouping"),
                kit("PoolPeople"),
                kit("PoolPeopleFile"),
                kit("PoolSearch"),
                kit("PoolSearchScan"),
                kit("PoolIndex"),
                kit("PoolIndexSQLite"),
                kit("PoolIndexPipeline"),
                kit("PoolTextVision"),
                kit("PoolDownloads"),
                kit("PoolDownloadsURLSession"),
                kit("PoolModels"),
                kit("PoolModelsSigLIP"),
                kit("PoolModelsCoreML"),
                kit("PoolCategories"),
                kit("PoolCategoriesHead"),
                kit("PoolPlaces"),
                kit("PoolPlacesGeoNames"),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: strict + binaryInterfaces
        ),
        // The full-screen review: keys in, lines of text out. Kept apart so a host without a terminal never links it.
        .target(
            name: "PoolTerminalUI",
            dependencies: ["PoolCLICore"],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "pool",
            dependencies: [
                "PoolCLICore",
                "PoolTerminalUI",
                spi("PoolPhotosSPI"),
                spi("PoolVisionSPI"),
                spi("PoolProcessSPI"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            ],
            exclude: ["Info.plist"],
            resources: [.copy("Resources/SKILL.md"), .copy("Resources/Converters")],
            swiftSettings: strict,
            linkerSettings: [
                // Run from a build folder the tool has no bundle, so the Photos usage text and bundle id also
                // live in an Info.plist section of the binary. macOS reads it for the Photos prompt.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/pool/Info.plist",
                ]),
            ]
        ),
        // One test target for every library: the review's tests use the people fixtures the core's tests own.
        .testTarget(
            name: "PoolCLICoreTests",
            dependencies: [
                "PoolCLICore",
                "PoolTerminalUI",
                kit("PoolSourcesTesting"),
                kit("PoolFacesTesting"),
                kit("PoolPeopleTesting"),
                kit("PoolDownloadsTesting"),
                kit("PoolModelsTesting"),
                kit("PoolCategoriesTesting"),
                kit("PoolPlacesTesting"),
                kit("PoolIndexTesting"),
            ],
            swiftSettings: strict
        ),
    ]
)
