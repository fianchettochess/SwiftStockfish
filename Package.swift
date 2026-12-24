// swift-tools-version: 6.0
//
// DEPLOYMENT FLOOR: iOS 13.0 / macOS 10.15 (Catalina). This is set purely by
// SWIFT-CONCURRENCY BACK-DEPLOYMENT — `async`/`await`, `AsyncStream`,
// `withCheckedThrowingContinuation` and friends back-deploy to exactly iOS 13 /
// macOS 10.15, no further. The Stockfish engine itself imposes no OS floor; the
// network download module was written to stay on iOS-13-era Foundation APIs
// (`URLSession.downloadTask(with:completionHandler:)` rather than the iOS-15
// async `download(from:)`, `appendingPathComponent(_:)` rather than the iOS-16
// `appending(path:)`). The prebuilt `Stockfish.xcframework` is compiled with
// matching OS minimums (iOS 13.0 / macOS 10.15) — see
// Tools/build-xcframework.sh; re-run that script (and keep its minimums in sync)
// when bumping Stockfish. The prebuilt Apple binary additionally has documented
// CPU-feature floors: FEAT_DotProd on ARM and AVX2/BMI2 on x86_64.
// From-source ARM builds default to baseline NEON.
//
// SwiftStockfish — a Swift Package Manager wrapper around the Stockfish chess
// engine (GPL-3.0). See README.md for the full story; the highlights:
//
//   * BINARYTARGET-BASED, MULTI-ARCH: the Stockfish engine ships as a prebuilt
//     `Stockfish.xcframework` (the `StockfishEngine` binaryTarget). The
//     xcframework carries ten slices (ios-arm64, ios-arm64_x86_64-simulator,
//     ios-arm64_x86_64-maccatalyst, macos-arm64_x86_64, tvos-arm64,
//     tvos-arm64_x86_64-simulator, watchos-arm64_arm64_32,
//     watchos-arm64_x86_64-simulator,
//     xros-arm64, xros-arm64_x86_64-simulator) — built from the same Stockfish 19
//     source, with the
//     per-arch SIMD flags (ARM dot-product, plus `-mavx2 -mbmi2` on x86_64)
//     baked in at build time. They require FEAT_DotProd-capable ARM hardware or
//     Haswell-class Intel hardware or newer. A prebuilt binary needs no
//     per-architecture compile flags, so
//     this package builds for every supported arch, not just arm64.
//
//   * The `CStockfish` target is now BRIDGE-ONLY: it compiles just the small
//     C++ bridge (`StockfishBridge.cpp`: engine threads, command queue, C API)
//     and links the engine binary for symbols. The bridge includes no engine
//     header: it reaches the engine-side searcher (`searcher/SearcherCore.cpp`,
//     built INTO the binary with the engine's SIMD flags) only through
//     `SearcherCore.h`. The Stockfish C++ source still lives under
//     `stockfish/`, and its `.cpp` (and the searcher's) are kept for GPL source-availability but EXCLUDED from
//     compilation (the engine binary already contains them). The
//     `SwiftStockfish` target is the Swift-facing API + NNUE loader.
//
//   * VERSION-PUBLISHABLE: the bridge target carries NO `.unsafeFlags`. The
//     SIMD/NNUE configuration that previously required a force-included prefix
//     header now lives inside the binary, and the bridge includes no engine
//     header, so it needs no SIMD configuration at all. With no `.unsafeFlags`, this package can be
//     consumed as a version-pinned remote dependency once the binaryTarget is
//     hosted remotely.
//
//   * PATH MODE on `main`, URL MODE at a release tag. The active binaryTarget
//     below references the xcframework by `path:` so a plain `swift build` works
//     against the committed binary. The release workflow
//     (.github/workflows/release.yml, run via Actions → "Release binary") builds
//     the xcframework, publishes it as a release asset, and rewrites THIS
//     binaryTarget to `url:` + `checksum:` in the tagged commit — so each release
//     tag is a clean url-based binary package while `main` stays path-buildable.
//     See the README's "Releasing" section.

import PackageDescription

// ENGINE SOURCING OVERRIDE — Apple hosts link the prebuilt
// `Stockfish.xcframework`; non-Apple hosts compile Stockfish from source.
// SwiftPM evaluates THIS manifest on the BUILD HOST, so `#if os(macOS)` reflects
// the host, not the build target. That is correct for native builds, but an
// Apple→Android/Linux CROSS-COMPILE (`swift build --swift-sdk <id>`) still runs
// the manifest on the Apple host and would wrongly pick the xcframework arm.
// Setting `SWIFTSTOCKFISH_FORCE_SOURCE_ENGINE=1` forces the from-source arm
// regardless of host — the Android (Skip) build sets it to compile the engine
// for the device. `useBinaryEngine` is the single switch every conditional below
// keys on (replacing the bare host-only `#if os()` gates).
#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
let hostIsApple = true
#else
let hostIsApple = false
#endif
let useBinaryEngine = hostIsApple
    && Context.environment["SWIFTSTOCKFISH_FORCE_SOURCE_ENGINE"] != "1"
let sourceDotProdOptIn =
    Context.environment["SWIFTSTOCKFISH_ENABLE_DOTPROD"] == "1"

// CONDITIONAL ENGINE TARGETS — the manifest's `#if os(...)` evaluates against
// the BUILD HOST, which is exactly what we want for native builds: a Mac host
// links the prebuilt xcframework; a Linux/Windows host compiles Stockfish from
// source. The target NAME stays `CStockfish` in BOTH arms, so the product
// (`.library(name: "CStockfish", …)`) and the `SwiftStockfish` target's
// `dependencies: ["CStockfish"]` are identical on every platform — the `#if`
// is confined to the engine target body.
//
// NOTE: cross-compiling Apple→non-Apple evaluates this on the macOS host, so we
// gate on the runtime `useBinaryEngine` flag (host AND no FORCE_SOURCE override)
// rather than a bare `#if os()` — otherwise a `--swift-sdk` Android build would
// pick the xcframework arm. Native non-Apple builds have hostIsApple == false.
let engineTargets: [Target]
if useBinaryEngine {
// APPLE — link the prebuilt, multi-arch Stockfish.xcframework via a
// binaryTarget; the `CStockfish` bridge compiles ONLY itself (the engine's
// `.cpp` under `stockfish/` stay on disk for GPL source-availability but are
// excluded — the binary already contains them).
//
// PATH MODE on `main` (links the committed Frameworks/Stockfish.xcframework, so
// `swift build` just works). At release time CI rewrites the binaryTarget block
// — and only that block — to the url+checksum form:
//   .binaryTarget(
//       name: "StockfishEngine",
//       url: "https://.../releases/download/<version>/Stockfish.xcframework.zip",
//       checksum: "<sha256 from `swift package compute-checksum`>"
//   )
engineTargets = [
    .binaryTarget(
        name: "StockfishEngine",
        url: "https://github.com/fianchettochess/SwiftStockfish/releases/download/19.0.12/Stockfish.xcframework.zip",
        checksum: "661c69c0d472a3e062460dc5e4de44168a5bd8234edce747c755864c5d716fc1"
    ),
    .target(
        name: "CStockfish",
        dependencies: ["StockfishEngine"],
        path: "Sources/CStockfish",
        // Restrict the compiled sources to the bridge alone. This keeps every
        // `stockfish/**/*.cpp` out of the build while leaving the engine's
        // HEADERS in place on the header search path below, and the `.cpp`
        // on disk for GPL source availability.
        sources: ["StockfishBridge.cpp"],
        // The public umbrella header (`include/StockfishBridge.h`) is the
        // Swift module's C interface.
        publicHeadersPath: "include",
        cxxSettings: [
            // The target root, so the bridge's `#include "SearcherCore.h"`
            // resolves. Paths are relative to the target directory.
            .headerSearchPath("."),
            // The engine's kept headers. The bridge itself no longer includes
            // any (see SearcherCore.h); kept so the target's header search
            // matches the source arm's.
            .headerSearchPath("stockfish"),
            .define("NDEBUG", .when(configuration: .release)),
        ]
    ),
]
} else {
// NON-APPLE (Linux / Windows / Android / …) OR a forced source build — compile
// the engine FROM SOURCE plus the bridge in ONE target. No `sources:` is set, so
// SwiftPM compiles every `.cpp` it finds under the target directory: the bridge
// (`StockfishBridge.cpp`), the engine-side searcher (`searcher/`) AND the
// engine translation units under `stockfish/` (the exact set
// Tools/build-xcframework.sh enumerates). There is
// no binaryTarget on these platforms.
engineTargets = [
    .target(
        name: "CStockfish",
        path: "Sources/CStockfish",
        // The public umbrella header (`include/StockfishBridge.h`) is the
        // Swift module's C interface.
        publicHeadersPath: "include",
        cxxSettings: [
            .headerSearchPath("."),
            .headerSearchPath("stockfish"),
            .define("NDEBUG", .when(configuration: .release)),
            // Make the engine's own `NativeThread` use pthread (matching its
            // thread_win32_osx.h:30 condition) on Linux/Android; everywhere
            // else it falls back to std::thread. Optional — std::thread also
            // works — but it matches the upstream default on those hosts.
            .define("USE_PTHREADS", .when(platforms: [.linux, .android])),
        ] + (sourceDotProdOptIn ? [
            // ARM64 source builds intentionally target baseline NEON by
            // default. Consumers that control their hardware floor may opt
            // into Stockfish's SDOT kernel without adding unsafe flags.
            .define("SF_ENABLE_DOTPROD"),
        ] : []) + (hostIsApple ? [] : [
            // NON-APPLE x86_64 builds: enable AVX2/BMI2 SIMD for Windows and Linux.
            // The prebuilt Apple xcframework already has these baked in, but
            // from-source builds need the flags explicitly.
            // Note: These flags require Haswell-class Intel hardware or newer.
            // Users must pass -mavx2 -mbmi2 externally to enable AVX2 codegen.
            // Example: swift build -Xcxx -mavx2 -Xcxx -mbmi2 -Xcxx -DSF_ENABLE_AVX2
            .define("SF_ENABLE_AVX2", .when(platforms: [.windows, .linux])),
        ])
    ),
]
}

// SHA-256 BACKEND for NNUE verification. Apple uses the OS-provided CryptoKit
// (no dependency). NON-APPLE hosts (Android/Linux) use a portable C SHA-256 kernel behind the Swift value API in Sources/SwiftStockfish/SHA256.swift (FIPS 180-4, vector-tested) —
// no external crypto dependency at all. This also avoids SwiftPM's 6.3.3
// Android cross-build pruning of the `Crypto` module name, which dropped
// swift-crypto from the plan ("no such module 'Crypto'"). Both branches now
// agree: nothing to declare.
let cryptoPackageDeps: [Package.Dependency] = []
let cryptoTargetDeps: [Target.Dependency] = []

let package = Package(
    name: "SwiftStockfish",
    platforms: [
        .macOS(.v10_15),
        .iOS(.v13),
        .tvOS(.v13),
        .watchOS(.v6),
        .visionOS(.v1),
        .macCatalyst(.v13),
    ],
    products: [
        // Both products are `.static`. This package wraps a static-library
        // xcframework plus a thin bridge, so a dynamic framework buys nothing —
        // and static linkage lets a (coverage-)instrumented bridge resolve the
        // LLVM profile runtime from the consuming target, instead of failing a
        // standalone package-framework link with an undefined
        // `___llvm_profile_runtime`.
        //
        // The high-level Swift API (engine wrapper + NNUE net check) — the
        // primary interface for most consumers.
        .library(
            name: "SwiftStockfish",
            type: .static,
            targets: ["SwiftStockfish"]
        ),
        // OPT-IN runtime download of the NNUE nets:
        // `StockfishNetworkLoader.ensure(in:progress:)`. A separate product so
        // the engine module never imports URLSession (FoundationNetworking on
        // Linux, Windows and Android): apps that bundle or supply their nets
        // link no networking code at all. Fianchetto bundles its nets.
        .library(
            name: "SwiftStockfishNetworkDownload",
            type: .static,
            targets: ["SwiftStockfishNetworkDownload"]
        ),
        // The low-level C/C++ bridge (sf_create / sf_send_command / …),
        // for community consumers that want to drive UCI engines with their
        // own engine lifecycle rather than the Swift wrapper. Fianchetto does
        // not need it: it uses `StockfishEngine`, including
        // `StockfishEngine.waitUntilIdle(timeout:)` for the one bridge call its
        // tests used (`sf_wait_idle`). The product is kept as documented
        // public API (see docs-site "Driving the engine").
        .library(
            name: "CStockfish",
            type: .static,
            targets: ["CStockfish"]
        ),
    ],
    // swift-crypto is never a dependency of this package (cryptoPackageDeps
    // is empty on every platform; see the SHA-256 backend note above). The
    // swift-docc-plugin was removed outright: it is only a dev-time command
    // plugin, yet every consumer resolve (including the Android bridge, which
    // forces the source-engine arm) inherited its swift-docc -> swift-crypto
    // chain and dragged crypto into locks the 6.3.3 planner cannot build.
    dependencies: cryptoPackageDeps,
    targets: engineTargets + [
        .target(name: "CStockfishNetworkHash"),
        // The Swift-facing API: the engine wrapper + the NNUE net check
        // (verification only; no networking).
        .target(
            name: "SwiftStockfish",
            // `cryptoTargetDeps` is empty on Apple (CryptoKit comes from the OS)
            // and would add swift-crypto's `Crypto` product on non-Apple hosts
            // if it were non-empty; it is empty everywhere (see above).
            dependencies: ["CStockfish", "CStockfishNetworkHash"] + cryptoTargetDeps,
            path: "Sources/SwiftStockfish"
        ),
        // The opt-in download product (see `products`). Depends on the engine
        // module for the manifest, the digest check and the verified-net memo.
        .target(
            name: "SwiftStockfishNetworkDownload",
            dependencies: ["SwiftStockfish"]
        ),
        // The test suite. Suites 1 & 2 are pure-logic / offline filesystem
        // tests that run on a plain `swift test` (they NEVER touch the
        // network). Suite 3 is a real-engine UCI integration suite, gated
        // behind the SWIFTSTOCKFISH_INTEGRATION env var so it stays out of the
        // default run (it needs a ~94 MB net download + a live engine).
        .testTarget(
            name: "SwiftStockfishTests",
            // `cryptoTargetDeps` is empty everywhere; the loader test hashes a
            // synthetic net with the package's own `SHA256` off Apple.
            dependencies: ["SwiftStockfish", "SwiftStockfishNetworkDownload"] + cryptoTargetDeps
        ),
    ],
    cxxLanguageStandard: .gnucxx20
)
