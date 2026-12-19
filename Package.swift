// swift-tools-version: 5.9
import Foundation
import PackageDescription

let frameworkLibraryType: Product.Library.LibraryType? =
    ProcessInfo.processInfo.environment["MAPCONDUCTOR_BUILD_XCFRAMEWORK"] == "1" ? .dynamic : nil
let usingLocalCore = FileManager.default.fileExists(atPath: "../ios-sdk-core/Package.swift")
let coreDependency: Package.Dependency = usingLocalCore
    ? .package(path: "../ios-sdk-core")
    : .package(url: "https://github.com/MapConductor/ios-sdk-core", from: "1.5.0")
// `VectorStyleRasteriser` はあちらが宣言し、こちらが実装する
// （`VectorTileRasteriser`）。依存の向きはこの一方向だけ。
// `atPath:` の相対パスは**マニフェストの場所ではなくプロセスの CWD** から解決される。
// サンプルアプリのように外から path 参照されるとそこが別の場所になり、兄弟ディレクトリ
// を見つけられずリモートを取りに行って失敗する。`#filePath` から絶対パスで引く。
let vectorTileRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

/// SwiftPM と Xcode は GitHub から取ったパッケージを `checkouts/` に兄弟として並べる
/// （`.build/checkouts/` / `SourcePackages/checkouts/`）。そこで見つかる兄弟はローカル clone
/// ではなく**別のリモート依存**なので、path 依存へ切り替えると解決の途中で依存の形が変わり
/// `exhausted attempts to resolve the dependencies graph` で落ちる。
let isRemoteCheckout = vectorTileRoot.deletingLastPathComponent().lastPathComponent == "checkouts"
let localStyleRoot = vectorTileRoot.deletingLastPathComponent().appendingPathComponent("ios-vectorstyle")
let usingLocalStyle = !isRemoteCheckout && FileManager.default.fileExists(
    atPath: localStyleRoot.appendingPathComponent("Package.swift").path
)
let styleDependency: Package.Dependency = usingLocalStyle
    ? .package(path: localStyleRoot.path)
    : .package(url: "https://github.com/MapConductor/ios-vectorstyle", from: "1.0.0")
// `pmtiles://` sources in a style are read through the PMTiles reader, found
// the same way as the style compiler above.
let localPMTilesRoot = vectorTileRoot.deletingLastPathComponent().appendingPathComponent("ios-pmtiles")
let usingLocalPMTiles = !isRemoteCheckout && FileManager.default.fileExists(
    atPath: localPMTilesRoot.appendingPathComponent("Package.swift").path
)
let pmtilesDependency: Package.Dependency = usingLocalPMTiles
    ? .package(path: localPMTilesRoot.path)
    : .package(url: "https://github.com/MapConductor/ios-pmtiles", from: "1.5.0")

// `geopackage://` sources: feature tables cut into vector tiles.
let localGeoPackageRoot = vectorTileRoot.deletingLastPathComponent().appendingPathComponent("ios-geopackage")
let usingLocalGeoPackage = !isRemoteCheckout && FileManager.default.fileExists(
    atPath: localGeoPackageRoot.appendingPathComponent("Package.swift").path
)
let geoPackageDependency: Package.Dependency = usingLocalGeoPackage
    ? .package(path: localGeoPackageRoot.path)
    : .package(url: "https://github.com/MapConductor/ios-geopackage", from: "1.5.0")

let package = Package(
    name: "mapconductor-vectortile",
    platforms: [
        // See ios-sdk-core/Package.swift's comment: "15.0" must not be used here.
        .iOS("15.1"),
    ],
    products: [
        .library(
            name: "MapConductorVectorTile",
            type: frameworkLibraryType,
            targets: ["MapConductorVectorTile"]
        ),
    ],
    dependencies: [
        coreDependency,
        styleDependency,
        pmtilesDependency,
        geoPackageDependency,
    ],
    targets: [
        // The Rust renderer. Built and packaged by the mapconductor-vectortile
        // repo (scripts/build-ios.sh, then xcodebuild -create-xcframework) and
        // copied here by its scripts/sync-sdk.sh.
        .binaryTarget(name: "MvtRender", path: "MvtRender.xcframework"),
        .target(
            name: "MapConductorVectorTile",
            dependencies: [
                .product(name: "MapConductorCore", package: "ios-sdk-core"),
                .product(name: "MapConductorVectorStyle", package: "ios-vectorstyle"),
                .product(name: "MapConductorPMTiles", package: "ios-pmtiles"),
                .product(name: "MapConductorGeoPackage", package: "ios-geopackage"),
                "MvtRender",
            ],
        ),
        .testTarget(
            name: "MapConductorVectorTileTests",
            dependencies: ["MapConductorVectorTile"],
            resources: [.process("Resources")],
            // GeoPackageSourcesTests writes its GeoPackages with the platform's SQLite.
            linkerSettings: [.linkedLibrary("sqlite3")],
        ),
    ]
)
