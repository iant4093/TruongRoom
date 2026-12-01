// swift-tools-version: 6.2
// PhotoCore: the app's local package (document 25). Targets are added only when their
// first coherent task arrives: S01 created PhotoDomain and PhotoApplication; S02 adds
// PhotoContracts, PhotoFiles and PhotoCatalog (the only GRDB importer); S03 adds
// PhotoImaging (ImageIO metadata and embedded camera previews; S04 adds the RAW provider,
// graph v1 and rendering). S05 adds PhotoParsers (portable parsers of untrusted bytes:
// strict JSON, recipe schema 1, bounded zlib; Linux-fuzzable, document 26) and the CZlib
// system-library target it uses for zlib framing (S05 brief C5-4). S22a adds PhotoInterchange
// (XMP field mapping, preset compatibility, safe ZIP pack ingress and the shared preset
// registry; the only ZIPFoundation importer, document 25).
// Dependency and import rules are enforced by Scripts/verify-dependencies.sh.
//
// S21a (ADR-038 item 3): JPEG XL export uses the pinned static libjxl. Scripts/build-codecs.sh
// builds it with clang only into ThirdParty/libjxl.xcframework (Git-ignored) and clones it to
// Binaries/CJXL.xcframework inside this package, because a SwiftPM binary target must live in
// the package. The target `CJXL` exists **only when that folder exists**:
//   - with it, PhotoImaging depends on CJXL (module map `CJXL`, linked with libc++), and
//     `#if canImport(CJXL)` in PhotoImaging/Output/LibJXL*.swift compiles the real encoder;
//   - without it, the package and the app still build and run, the encoder registry has no
//     JPEG XL encoder, and the Export workspace shows the format as "encoder not installed in
//     this build" (never silently missing).
// The Xcode project needs no setting for this: the app links the PhotoImaging product, and the
// binary target comes with it. SwiftPM caches evaluated manifests by content and environment,
// so the scripts export TR_CODECS_STATE (the codec manifest's hash, or `absent`): a build that
// follows a change in ThirdParty/ re-evaluates this file (Scripts/lib/common.zsh).
import Foundation
import PackageDescription

let cjxlBinaryPath = "Binaries/CJXL.xcframework"
let hasCJXL = FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + cjxlBinaryPath + "/Info.plist")
var imagingDependencies: [Target.Dependency] = ["PhotoDomain", "PhotoContracts", "PhotoParsers"]
var imagingLinkerSettings: [LinkerSetting] = []
var codecTargets: [Target] = []
if hasCJXL {
    imagingDependencies.append("CJXL")
    imagingLinkerSettings.append(.linkedLibrary("c++"))
    codecTargets.append(.binaryTarget(name: "CJXL", path: cjxlBinaryPath))
}

let package = Package(
    name: "PhotoCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "PhotoDomain", targets: ["PhotoDomain"]),
        .library(name: "PhotoContracts", targets: ["PhotoContracts"]),
        .library(name: "PhotoParsers", targets: ["PhotoParsers"]),
        .library(name: "PhotoFiles", targets: ["PhotoFiles"]),
        .library(name: "PhotoCatalog", targets: ["PhotoCatalog"]),
        .library(name: "PhotoImaging", targets: ["PhotoImaging"]),
        .library(name: "PhotoInterchange", targets: ["PhotoInterchange"]),
        .library(name: "PhotoApplication", targets: ["PhotoApplication"]),
    ],
    dependencies: [
        // Exact pin (documents 25/26; EXP-002/003): revision b83108d10f42680d78f23fe4d4d80fc88dab3212.
        // Package.resolved here and the Xcode workspace resolver file must record the same revision.
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.11.1"),
        // Exact pin (documents 25/26; EXP-002/003): revision 22787ffb59de99e5dc1fbfe80b19c97a904ad48d.
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20"),
    ],
    targets: [
        // Foundation value types only (document 25).
        .target(name: "PhotoDomain"),
        // The system zlib (macOS SDK libz; Ubuntu zlib1g-dev). Only PhotoParsers imports it.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib", providers: [.apt(["zlib1g-dev"])]),
        // Portable parsers of untrusted bytes (Foundation and CZlib only; no other project
        // module), so the same sources build on Linux for the libFuzzer job (document 26).
        .target(name: "PhotoParsers", dependencies: ["CZlib"]),
        // Service protocols and immutable boundary descriptors; depends on Domain only.
        .target(name: "PhotoContracts", dependencies: ["PhotoDomain"]),
        // Catalog package layout, writer lock, location policy, bookmarks, read-only
        // source access and hashing.
        .target(name: "PhotoFiles", dependencies: ["PhotoDomain", "PhotoContracts"]),
        // ADR-057: a tiny C shim for `sqlite3_db_config` (variadic) and `sqlite3_limit` on
        // connections to untrusted SQLite files (Lightroom catalogs; backups being restored).
        // Only PhotoCatalog depends on it, and only its LightroomSource and Backup folders import it.
        .target(name: "CSQLiteHardening", linkerSettings: [.linkedLibrary("sqlite3")]),
        // SQLite catalog through GRDB. The only target that may import GRDB.
        .target(
            name: "PhotoCatalog",
            dependencies: [
                "PhotoDomain", "PhotoContracts", "PhotoParsers", "CSQLiteHardening", .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // ImageIO metadata and embedded camera previews (S03); the experimental CIRAWFilter
        // provider, graph v1, preview caches and rendering (S04). The only ImageIO importer.
        // Shaders/*.metal are built only by Scripts/compile-metal.sh (document 25), never by
        // SwiftPM, so the folder is excluded from source discovery.
        // S06: PhotoParsers' SHA-256 hashes the embedded ICC of an export's in-process reopen
        // (document 25 allows PhotoImaging → PhotoParsers; Scripts/verify-dependencies.sh).
        // S17a: PhotoImaging/Optics reads the bundled lens database and user LCPs through the
        // PhotoParsers readers (the same edge). S19d-1: the JPEG color-tag scanner (the rendered
        // provider's untagged label). S21a: bounded readers of the outputs it verifies and, when the
        // pinned libjxl is built, the CJXL binary target (the only importer is Output/LibJXL*.swift).
        .target(name: "PhotoImaging", dependencies: imagingDependencies, exclude: ["Shaders"], linkerSettings: imagingLinkerSettings),
        // XMP presets: field map, compatibility, safe ZIP ingress and the shared preset registry
        // (S22a). The only target that may import ZIPFoundation.
        .target(
            name: "PhotoInterchange",
            dependencies: [
                "PhotoDomain", "PhotoContracts", "PhotoParsers", .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        // Use cases and state machines; depends only on Domain and Contracts.
        .target(name: "PhotoApplication", dependencies: ["PhotoDomain", "PhotoContracts"]),
        .testTarget(name: "PhotoDomainTests", dependencies: ["PhotoDomain"]),
        .testTarget(name: "PhotoParsersTests", dependencies: ["PhotoParsers"]),
        .testTarget(name: "PhotoImagingTests", dependencies: ["PhotoImaging", "PhotoDomain", "PhotoContracts", "PhotoParsers"]),
        .testTarget(name: "PhotoFilesTests", dependencies: ["PhotoFiles", "PhotoDomain", "PhotoContracts"]),
        .testTarget(
            name: "PhotoCatalogTests",
            dependencies: [
                "PhotoCatalog", "PhotoDomain", "PhotoContracts", "PhotoParsers",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "PhotoApplicationTests",
            dependencies: ["PhotoApplication", "PhotoDomain", "PhotoContracts"]
        ),
        .testTarget(
            name: "PhotoInterchangeTests",
            dependencies: [
                "PhotoInterchange", "PhotoDomain", "PhotoContracts", "PhotoParsers",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
    ] + codecTargets,
    swiftLanguageModes: [.v6]
)
