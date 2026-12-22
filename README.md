<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/banner-dark.svg">
    <img src="docs/brand/banner-light.svg" alt="SwiftStockfish" width="100%">
  </picture>
</p>

[![Swift Package Index — Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Ffianchettochess%2FSwiftStockfish%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/fianchettochess/SwiftStockfish)
[![Swift Package Index — Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Ffianchettochess%2FSwiftStockfish%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/fianchettochess/SwiftStockfish)
[![Release](https://img.shields.io/github/v/release/fianchettochess/SwiftStockfish?sort=semver&label=release&color=blue)](https://github.com/fianchettochess/SwiftStockfish/releases)
[![CI](https://github.com/fianchettochess/SwiftStockfish/actions/workflows/ci.yml/badge.svg)](https://github.com/fianchettochess/SwiftStockfish/actions/workflows/ci.yml)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE)

A Swift package that wraps the [Stockfish](https://stockfishchess.org) chess
engine. On **Apple** platforms, the engine links the prebuilt, multi-architecture
`Stockfish.xcframework`; on **Linux**, **Windows** and **Android**, the bundled Stockfish
source is compiled directly.
In both cases, a small C++ bridge in the `CStockfish` target runs Stockfish
searchers that speak UCI over an in-process queue, without touching process
stdio. The `SwiftStockfish` target provides a Swift
API (`StockfishEngine`) and an NNUE network check (`StockfishNetworkLoader`).
Runtime download of the nets is the opt-in `SwiftStockfishNetworkDownload`
product (`StockfishNetworkLoader.ensure(in:progress:)`), so apps that bundle
their nets link no networking code.

The package is distributed under **GPL-3.0** because it ships Stockfish. See
[License](#license).

- Wraps Stockfish source version **19** (`StockfishNetworks.stockfishVersion`).
- Platforms — **Apple:** macOS 10.15+, iOS 13+, tvOS 13+, watchOS 6+, visionOS 1+,
  and Mac Catalyst 13+. **Non-Apple:** Linux (x86_64 and arm64), **Windows** (x86_64), and
  **Android** (API 28+; arm64, x86_64, and armv7). WASM is not yet supported. See
  [Platform support](#platform-support) for the full matrix and
  [Cross-compiling for Android](#cross-compiling-for-android) for Android setup.
- The prebuilt Apple **x86_64** slices intentionally retain AVX2/BMI2 performance
  and require a Haswell-class Intel CPU or newer; there is no runtime baseline
  fallback in that binary.
- The prebuilt Apple **arm64/arm64_32** slices intentionally retain the
  **FEAT_DotProd** kernel. They emit dot-product instructions directly and have
  no runtime fallback; the watchOS device archive does not include legacy
  `armv7k`. From-source ARM64 builds use baseline NEON by default.
- **Conditional engine delivery (selected by the build host in `Package.swift`).**
  On **Apple**, the engine links a **prebuilt, multi-arch `Stockfish.xcframework`**
  (10 slices covering device and simulator variants of iOS, macOS, Mac Catalyst,
  tvOS, watchOS, and visionOS). On **non-Apple**, the same Stockfish source is
  **compiled from source** in the
  `CStockfish` target. The public API and the `CStockfish` product are identical
  either way, and the bridge carries **no `.unsafeFlags`**, so the package stays
  version-publishable. On `main`, the binary target uses `path:`; each release
  tag changes it to a checksum-protected `url:`. See [Releasing](#releasing).

## Requirements

| Requirement | Version / Support |
|---|---|
| Swift | 6.0+ (`swift-tools-version: 6.0`) |
| Platforms | macOS 10.15+, iOS 13+, tvOS 13+, watchOS 6+, visionOS 1+, Mac Catalyst 13+, Linux, Windows (`x86_64`), Android (API 28+) |
| Dependencies | None (Apple links prebuilt `Stockfish.xcframework`; non-Apple compiles Stockfish C++ source) |

## Installation

Add SwiftStockfish to your package dependencies:

```swift
.package(url: "https://github.com/fianchettochess/SwiftStockfish.git", from: "19.0.11")
```

19.0.11 is the first release with the download module split: the
`SwiftStockfishNetworkDownload` product exists from that version, so earlier
19.0.x tags cannot satisfy the products used below.

Package versions track the wrapped Stockfish version. Stockfish 19 maps to the
`19.0.x` series; patch releases contain wrapper, binary, documentation, or test
changes without changing the engine version. A future Stockfish 19.1 wrapper
would begin at `19.1.0`.

Stockfish 18 remains available on the `18.0.x` line, up to `18.0.18`. Those tags
are maintained releases, not history — pin `"18.0.18"` (or `from: "18.0.11"`) to
stay on the two-net engine.

## Quick start

```swift
import Foundation
import SwiftStockfish
import SwiftStockfishNetworkDownload   // the opt-in download product

// 1. Create a directory for exactly the NNUE nets the engine needs. This must
//    happen before the engine is created (see the warning below).
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("stockfish-nets")
try await StockfishNetworkLoader().ensure(in: dir) { p in
    print("\(p.file): \(p.bytesDownloaded)/\(p.totalBytes)")
}

// 2. Create the engine, pointed at that directory.
guard let engine = StockfishEngine(networkDirectory: dir) else {
    fatalError("engine failed to start")
}

// 3. Read UCI output as an AsyncStream, send UCI commands.
Task {
    for await line in engine.output {
        print("sf>", line)
        if line == "uciok" { engine.isReady() }
    }
}
engine.uci()
engine.send("position startpos")
engine.send("go depth 20")
```

For startup diagnostics, `engine.startupTimings` reports monotonic elapsed
seconds for `networkVerificationSeconds` and `bridgeCreationSeconds`. The
first includes the full network integrity check (or a successful in-process
cache lookup), or under `.trustedSignedBundle` only the size check; the second includes the native bridge's exclusive-engine gate
(exclusive engines only). UCI handshake and search time are measured
separately by the caller. These values
are available after successful creation and do not alter verification or caching.
Pass `networkVerification: .trustedSignedBundle` to `StockfishEngine(networkDirectory:)`
to skip the SHA-256 hash and check only each net's presence and byte size; use it
ONLY for nets inside a code-signed app bundle. A net that is a symlink or not a
regular file fails closed (`init` returns `nil`). The default, `.full`, hashes.

> [!WARNING]
> **Run the loader before creating the engine.** Stockfish verifies its NNUE
> nets on the first `go`/`ucinewgame` and calls `exit(EXIT_FAILURE)` if one is
> missing or invalid, terminating the entire host process rather than throwing
> a catchable Swift error. `StockfishEngine.init?` preflights the nets and
> returns `nil` instead, but the preflight can pass only when the directory is
> already correct. Bundle the nets, or run
> `StockfishNetworkLoader.ensure(in:)` from the opt-in
> `SwiftStockfishNetworkDownload` product (and `await` it), before
> `StockfishEngine(networkDirectory:)`. Raw `CStockfish` consumers get no
> preflight.

> [!WARNING]
> **Exclusive or independent.** `StockfishEngine(networkDirectory:)` creates an
> *exclusive* engine: at most one is live per process, and creating a second
> blocks the calling thread until the first is fully torn down (a leaked one
> blocks the next creation indefinitely). Pass `concurrency: .independent` for a
> searcher that never waits: any number can search at once, each with its own
> options, hash table and threads, all sharing one read-only NNUE network that
> is loaded once and freed with the last engine using it. Never create or tear
> down an engine on the main actor.

### Several searchers at once

```swift
let workers = (0..<3).compactMap { _ in
    StockfishEngine(networkDirectory: netsDir, concurrency: .independent)
}
for (engine, fen) in zip(workers, fens) {
    engine.send("setoption name Threads value 1")
    engine.send("setoption name Hash value 16")
    engine.send("position fen \(fen)")
    engine.send("go nodes 400000")
}
```

A fixed-node, one-thread search gives the same answer whether it runs alone or
beside others. Each extra searcher costs its hash table, search-thread stack
and per-thread tables (about 50 MB resident at `Hash 16` on a Mac), not
another copy of the network.

Syzygy tables are process-wide, and loading them waits until no engine in the
process is searching. So only `.exclusive` engines may set `SyzygyPath`; an
`.independent` searcher answers `info string SyzygyPath is not available on
independent searchers; option unchanged` and keeps the option's value. Tables
an exclusive engine loaded are used by every engine in the process.

## NNUE weight provisioning

The NNUE networks are large binaries that are **not** embedded in the compiled
engine (`StockfishConfig.h` sets `NNUE_EMBEDDING_OFF`); the engine loads them
from disk at startup. You choose when the loader runs:

### Bundle at build time

Run `StockfishNetworkLoader().ensure(in:)` once on your machine (a build step, a
script, a first-run developer task), then ship the resulting `nn-*.nnue` files
as bundled app resources. At runtime point the engine at the bundle directory.
No network access is needed on the user's device. (The package `.gitignore`
deliberately ignores `*.nnue`, so the nets are fetched, not committed.)

### Download at runtime

Add the opt-in `SwiftStockfishNetworkDownload` product and call `ensure(in:)`
at app startup into a writable directory (Application
Support / Caches), show its `Progress` to the user, then create the engine.
Subsequent launches find the nets already present and valid, so `ensure` is a
fast no-op (it verifies checksums, downloads nothing).

In both models, the loader must complete before the engine is created. A missing
or invalid net makes `StockfishEngine.init?` fail; raw `CStockfish` consumers
risk the process-terminating `exit`.

## Testing

The default suite is offline and does not download NNUE networks:

```sh
swift test
```

Run the live UCI integration suite with the exact opt-in value `1`:

```sh
SWIFTSTOCKFISH_INTEGRATION=1 swift test
```

Any other value leaves the live suite disabled. The live tests run serially and
share one persistent, versioned NNUE fixture. Before either test creates an
engine, the loader verifies the full pinned SHA-256 digest of the cached
network. The first run downloads about 94 MB; later runs reuse valid files.

**Release verification runs the live suite, never the default one alone.** The
pre-release checks on macOS and in Docker Linux both set `SWIFTSTOCKFISH_INTEGRATION=1`
and point `SWIFTSTOCKFISH_NNUE_CACHE` at a directory holding the verified net
(the loader re-checks its pinned SHA-256 and downloads nothing when it matches).
Without them the multi-searcher, parity and lifecycle tests are skipped and
the run proves only the offline suite:

```sh
docker run --rm -v "$PWD":/src:ro -v "$NNUE_CACHE":/nnue -w /src \
  -e SWIFTSTOCKFISH_INTEGRATION=1 -e SWIFTSTOCKFISH_NNUE_CACHE=/nnue \
  swift:6.2 bash -c 'swift test --scratch-path /tmp/b'
```

CI builds the Linux source arm in a digest-pinned snapshot of Swift's
`nightly-6.4.x-jammy` release-branch image. Pull requests run only on that
GitHub-hosted job. A separate trusted workflow, triggered by pushes to `main`
and manual dispatches but never by pull requests, runs on GitHub's hosted Intel
macOS image (`macos-26-intel`). It selects the newest installed Xcode 26.x and
verifies its Apple Swift 6.x toolchain and the CPU's AVX2/BMI2 support.
Patch-level Xcode and Swift updates are accepted because the release contract
is capability-based. The workflow then links the Apple
binary target and runs the full live suite. The release workflow also rebuilds
and tests the exact XCFramework before publishing it.

## Upgrade workflow: Stockfish 19 to 19.1

A Stockfish upgrade is a clean, mostly-automatic swap. The daily
[`Upstream watch`](.github/workflows/upstream-watch.yml) workflow opens a
tracking issue when a new stable `sf_*` release is available (it compares
upstream against [`.upstream-version`](.upstream-version)).

1. Re-vendor the engine source and re-apply our local patches in one step:

   ```sh
   Tools/update-stockfish.sh sf_19.1
   ```

   This fetches upstream `official-stockfish/Stockfish` at the tag, syncs it into
   `Sources/CStockfish/stockfish/` (dropping `Makefile`/`main.cpp`), re-applies
   the patches under [`Tools/patches/`](Tools/patches/), and updates
   `.upstream-version`. **The source is committed, not fetched at build time** —
   the non-Apple SwiftPM arm compiles it directly and GPL-3.0 requires shipping
   it, and SwiftPM cannot fetch/compile external source during a build. If a
   patch no longer applies (upstream moved the code it touches), the script fails
   loudly — rebase that `.patch` and re-run.

   Then **rebuild `Frameworks/Stockfish.xcframework`** with
   [`Tools/build-xcframework.sh`](Tools/build-xcframework.sh) (the
   [`Release binary`](#releasing) workflow runs the same script in CI). The
   binary is what actually links on Apple platforms — those `.cpp` files are
   not compiled there.
2. Bump `StockfishNetworks.stockfishVersion`.
3. Update `StockfishNetworks.required` with the new version's net filenames.
   The real filenames live in the engine's `evaluate.h`. Through sf_18 there
   were two, `EvalFileDefaultNameBig` and `EvalFileDefaultNameSmall`; sf_19
   collapsed them into a single `EvalFileDefaultName`, so read whichever
   symbols that header actually defines and copy them verbatim —
   then compute each new net's full SHA-256 (`shasum -a 256 nn-*.nnue`) and pin
   it as the `sha256:` of the corresponding entry in
   `StockfishNetworks.required`. The loader verifies the full pinned digest
   after every download (the filename's 12-hex prefix is only a fallback for
   test fixtures without a pinned hash), so a net that merely matches the
   filename prefix cannot pass.

On the next `ensure(in:)`, the loader **downloads the new nets and prunes the
old ones** (it deletes any `nn-*.nnue` in the directory that isn't in the
required set), so a directory that held the 19 nets becomes a directory holding
exactly the 19.1 nets with no manual cleanup. That is also what carried existing
installs across the 18-to-19 upgrade: the two sf_18 nets were pruned and the one
sf_19 net downloaded, with no migration step.

## Build model

How the engine is delivered depends on the build host — `Package.swift` selects
the targets with a host check (`#if os(...)`), which a cross-compile can override
with `SWIFTSTOCKFISH_FORCE_SOURCE_ENGINE=1` (see
[Cross-compiling for Android](#cross-compiling-for-android)):

- **Apple — prebuilt `Stockfish.xcframework`** (a `binaryTarget`). The
  XCFramework carries **10 slices** across iOS, macOS, Mac Catalyst, tvOS,
  watchOS, and visionOS device and simulator destinations. Every slice is built
  from the same Stockfish 19 source by
  `Tools/build-xcframework.sh`. Apple ARM slices preserve the NEON+DOTPROD path
  and require FEAT_DotProd-capable hardware; x86_64 preserves the optimized
  AVX2/BMI2 (PEXT) build and requires Haswell-class hardware. A
  prebuilt binary carries no compile flags, so SwiftPM's inability to pass C++
  flags per architecture does not apply.
- **Non-Apple (Linux / Windows / Android) — compiled from source.** The `#else` arm compiles
  the bundled Stockfish source and the bridge in the `CStockfish` target (no
  `sources:`, so SwiftPM builds every `.cpp`). The package config selects
  baseline **NEON** on arm64 and the **SSE2 baseline** on x86_64. DOTPROD on
  ARM and SSSE3/SSE4.1/AVX2 on x86_64 are explicit opt-ins — see
  [Platform support](#platform-support). No `.unsafeFlags`, so the source arm
  is version-pinnable too. The bridge is plain C++ (`StockfishBridge.cpp`), so
  it compiles under non-Apple clang with no Objective-C++ runtime.

- **Version-publishable (no `.unsafeFlags`).** The `CStockfish` target carries
  **no `.unsafeFlags`** in either delivery arm. On Apple it compiles only the
  C++ bridge and links the prebuilt engine; on non-Apple hosts it compiles the
  bridge and Stockfish together from source. The bridge receives the shared
  SIMD/NNUE configuration through a plain `#include "StockfishConfig.h"`, not a
  compiler flag. This keeps version-pinned remote dependencies publishable.

- **GPL source availability.** The Stockfish sources remain under
  `Sources/CStockfish/stockfish/`. The Apple binary arm excludes their `.cpp`
  files because the XCFramework already contains the engine; the non-Apple
  source arm compiles them directly.

## Platform support

| Platform | Minimum | Engine | SIMD |
|---|---|---|---|
| macOS | 10.15 | prebuilt XCFramework | arm64 NEON+DOTPROD · x86_64 AVX2/BMI2 (PEXT, Haswell+) |
| iOS | 13 | prebuilt XCFramework | arm64 NEON+DOTPROD |
| tvOS | 13 | prebuilt XCFramework | arm64 NEON+DOTPROD |
| watchOS | 6 | prebuilt XCFramework | arm64_32 (watchOS 6+) and arm64 (watchOS 26+), NEON+DOTPROD; no armv7k |
| visionOS | 1 | prebuilt XCFramework | arm64 NEON+DOTPROD |
| Mac Catalyst | 13 | prebuilt XCFramework | arm64 NEON+DOTPROD · x86_64 AVX2/BMI2 (PEXT, Haswell+) |
| Linux arm64 | — | source build | NEON baseline; DOTPROD opt-in |
| Linux x86_64 | — | source build | SSE2/generic default; SSSE3/AVX2 opt-in |
| Windows x86_64 | — | source build | SSE2/generic default; SSSE3/AVX2 opt-in |
| Android arm64 | API 28 | source build | NEON baseline; DOTPROD opt-in |
| Android x86_64 | API 28 | source build | SSE2/generic default (emulator) |
| Android armv7 | API 28 | source build | generic |
| WASM | — | **unsupported** | — (blocked on WASI threading) |

Apple x86_64 slices intentionally require AVX2/BMI2 (Haswell-class or newer);
there is no runtime baseline fallback. Prebuilt Apple ARM64/arm64_32 slices
similarly emit integer dot-product instructions directly and require
FEAT_DotProd-capable hardware. The watch device slice starts at arm64_32 and
therefore does not cover legacy armv7k watches.

**Linux and Windows x86_64 SIMD.** AVX2/BMI2 — and even SSSE3/SSE4.1 — need code-generation flags that
are `.unsafeFlags` in SwiftPM, which would break remote version-pinning. So the
publishable default is the **SSE2 baseline** (Stockfish's generic NNUE — correct,
builds everywhere, version-pinnable, but slower). For full x86_64 speed a consumer
opts in by passing `-mssse3 -msse4.1 -mpopcnt` (and `-mavx2 -mbmi2 -DSF_ENABLE_AVX2`
for AVX2) in their own build settings, accepting **revision-pinning** on that
platform.

**Linux/Android arm64 SIMD.** ARM64 source builds default to the architecture's
baseline NEON instructions. This avoids illegal-instruction failures on valid
ARM64 devices that do not implement FEAT_DotProd, including devices within the
Android API 28 support floor. If every deployment target is known to implement
FEAT_DotProd, opt into Stockfish's faster SDOT kernel explicitly:

```bash
SWIFTSTOCKFISH_ENABLE_DOTPROD=1 swift build
```

The opt-in has no effect on non-ARM targets. It does not add `.unsafeFlags`;
`Package.swift` translates it to the `SF_ENABLE_DOTPROD` C++ define. There is
no runtime dispatch, so an opted-in binary must not run on a CPU without
FEAT_DotProd.

**WASM** is deferred: the source arm and the in-memory queue bridge are already
WASI-compatible, but today's Swift WASM SDK lacks a working multithreading
runtime (and defaults to `-fno-exceptions`, while Stockfish uses exceptions).
Revisit once WASI shared-everything-threads has a shipping runtime — the
remaining work is the toolchain, not the bridge.

### Cross-compiling for Android

Android uses the **same `#else` source arm as Linux**, compiled with the
[Swift Android SDK](https://github.com/swiftlang/swift-android) (install it with
`skip android sdk install` or swiftly). Verified building
`aarch64-unknown-linux-android28` against `swift-6.3.2-RELEASE_android` on a macOS
host — the engine, the bridge, the Swift API, and the NNUE loader all compile and
archive. Three things are specific to cross-compiling from a macOS host, all
handled by [`Tools/android/build-android.sh`](Tools/android/build-android.sh):

1. **Force the source arm.** SwiftPM evaluates `Package.swift` on the *build
   host*, so on macOS `#if os(macOS)` is true and the manifest would pick the
   Apple XCFramework arm even for an Android build. Set
   **`SWIFTSTOCKFISH_FORCE_SOURCE_ENGINE=1`** to select the from-source arm
   regardless of host.
2. **Match the toolchain to the SDK.** Swift modules are not forward-compatible —
   a 6.3.2 Android SDK must be driven by a 6.3.2 *host* compiler, or the build
   fails with `module compiled with Swift 6.3.2 cannot be imported by the Swift
   6.2.4 compiler`. Install the matching toolchain and invoke it explicitly
   (`swiftly run swift build …`); the system `/usr/bin/swift` is Xcode's and may
   not match.
3. **Archive with the NDK's `llvm-ar`.** Apple's cctools `ar` can't read the
   `@responsefile` SwiftPM passes when archiving, so the default librarian fails
   with `ar: @…/Objects.LinkFileList: No such file or directory`. Point the
   librarian at the NDK's `llvm-ar` with a `--toolset`.

```bash
# Defaults to aarch64 / API 28; override with ANDROID_ARCH / ANDROID_API_LEVEL.
Tools/android/build-android.sh                       # debug
Tools/android/build-android.sh -c release            # release
```

The minimum Android API level is **28** (the lowest the Swift Android SDK
provides). arm64 builds use baseline NEON by default, which is compatible with
the full ARM64 device range; set `SWIFTSTOCKFISH_ENABLE_DOTPROD=1` only when the
deployment fleet guarantees FEAT_DotProd. The x86_64 emulator slice uses the
SSE2 baseline. The public C API and Swift surface are the same source-level API
as on every other platform.

## Releasing

Releases are produced by the manual **Release binary** GitHub Actions workflow
([`.github/workflows/release.yml`](.github/workflows/release.yml)), not by pushing
a tag. In **Actions → Release binary → Run workflow**, choose the current default
branch and enter a new stable `N.N.N` version. Existing tags and releases are
rejected; published versions are never re-cut or force-moved. The workflow
derives the allowed `19.0.x` wrapper line from `.upstream-version` and rejects a
version from another engine line.

The workflow runs on GitHub's hosted Intel macOS image (`macos-26-intel`).
[`Tools/verify-macos-build-host.sh`](Tools/verify-macos-build-host.sh) selects
the newest `/Applications/Xcode_26.x.app` the image provides (falling back to
`/Applications/Xcode.app` on a single-Xcode Mac), requires a full Xcode 26.x
installation with an Apple Swift 6.x toolchain, and verifies x86_64 with
AVX2/BMI2 before building. Patch-level Xcode build and Swift versions may
advance within those major lines. The job keeps no state between runs. If
GitHub retires hosted Intel macOS, moving the release back to a self-hosted
Intel Mac is a one-line `runs-on` change. In one pass, it:

1. Verifies that it is running from the current default-branch head and that the
   requested version, tag, and release are unused.
2. Verifies the baseline and dot-product source-engine SIMD configuration, then
   runs every declared package test—including the live UCI integration
   suite—against the forced source delivery path.
3. Rebuilds all ten XCFramework slices, asserts every slice's architecture
   inventory plus the watch per-architecture deployment metadata, and confirms
   that the x86_64 archive still contains AVX2 and BMI2 instructions.
4. Runs every declared package test, including the live UCI suite, against the
   freshly rebuilt macOS x86_64 binary slice on the Intel runner. ARM
   slices are cross-built and architecture/deployment-validated; Xcode Cloud
   will provide arm64 runtime coverage once enabled.
5. Archives the exact framework, extracts and byte-compares it, and computes its
   SwiftPM checksum.
6. On a detached HEAD, rewrites `Package.swift` to the release URL and checksum,
   removes the locally built framework if the run produced one (a no-op since it
   stopped being committed — the `git rm` is `--ignore-unmatch`), validates the
   manifest, and commits only those intended release-tree changes.
7. Pushes that final commit through a temporary preparation branch, creates a
   **draft** release targeting it, uploads the asset, verifies the target,
   downloads and compares the uploaded bytes, and only then publishes. On an
   ordinary failure, cleanup deletes a draft only after confirming that run owns
   it; preparation-branch cleanup is likewise best-effort.

The semver tag is therefore created once at the final URL-based manifest commit,
and the exact attached asset was built and tested before publication. **`main`
is never pushed by the workflow**: it remains path-based for ordinary
development.

After each release, consumers pin a version tag and SwiftPM fetches the
XCFramework from the release using the manifest's `url:` and `checksum:`. The
release tag contains no XCFramework.

**`main` no longer carries one either.** The framework was committed until
2026-09-07 for one reason: SwiftPM cannot fetch a binaryTarget's release asset
from a *private* repository, so URL mode worked for nobody and the committed
binary was the only delivery that functioned. Publishing this package made URL
mode real, and 126.6 MB of accumulated framework blobs — 56 of them, one per
rebuild, in a 41 MiB repository — were removed from history, leaving 707 KiB.

So a fresh clone has no engine binary. Build one before a local `swift build`:

```sh
Tools/build-xcframework.sh          # writes the gitignored Frameworks/Stockfish.xcframework
```

Consumers do not need this — pin a version and SwiftPM fetches the asset.
It is only for working on the package itself. Because every release starts from
a path-based `main`, the workflow remains rerunnable.

**NNUE nets** are orthogonal to all of this: keep using `StockfishNetworkLoader`
at runtime, or bundle the nets as a package resource — the loader's logic is
identical regardless of how the engine binary is hosted.

## Package layout

```
SwiftStockfish/
  Package.swift
  .upstream-version              # pinned upstream sf_* tag
  .github/
    workflows/ci.yml             # build+test both arms (push to main / PRs / manual dispatch)
    workflows/release.yml        # exact-artifact tests, draft publish, and one-time release tag
    workflows/upstream-watch.yml # daily notify-only upstream release watcher
    upstream-watch-issue.md      # body template for the watcher's tracking issue
    scripts/rewrite_binary_target.py  # changes the active binaryTarget from path: to URL and checksum
  Frameworks/
    Stockfish.xcframework        # Prebuilt multi-arch engine — GITIGNORED, built locally by
                                 #   Tools/build-xcframework.sh; a release tag serves it as an asset
  Tools/
    update-stockfish.sh          # re-vendor upstream at a tag and re-apply local patches
    patches/                     # the local patches update-stockfish.sh re-applies
    build-xcframework.sh         # builds the multi-arch Stockfish.xcframework
    android/build-android.sh     # cross-compiles the source arm for Android
  Sources/
    CStockfish/                  # bridge plus vendored engine source
      include/StockfishBridge.h  # Public umbrella header (publicHeadersPath)
      StockfishConfig.h          # engine SIMD/NNUE config (types.h includes it; no force-include)
      StockfishBridge.cpp        # the bridge: engine threads, command queue, C API (no engine headers)
      SearcherCore.h             # the seam between the bridge and the engine-side searcher
      searcher/SearcherCore.cpp  # engine-side searcher + UCI session; ships inside the engine binary
      StockfishIO.h              # in-memory command queue and output callback (portable bridge I/O)
      stockfish/                 # copied Stockfish source: .cpp files compile in the
                                 #   source arm and are excluded in the Apple binary arm
    SwiftStockfish/              # Swift API
      StockfishEngine.swift      # the engine wrapper (AsyncStream of UCI output)
      StockfishNetworks.swift    # the net manifest: version, required filenames, and pinned SHA-256s
      StockfishNetworkLoader.swift  # the net check (manifest validation, preflight)
      StockfishNetworkVerification.swift  # ENGINE TWIN: digest, verified-net memo, verification modes
    SwiftStockfishNetworkDownload/  # OPT-IN product: runtime download (the only URLSession user)
      StockfishNetworkDownload.swift      # ENGINE TWIN: prune / stage / verify / install provisioner
      StockfishNetworkLoader+Download.swift  # ensure(in:progress:): Stockfish's nets, sources and errors
  Tests/
    SwiftStockfishTests/         # logic and filesystem suites; gated live-engine integration suite
  docs-site/                     # MkDocs documentation site
  README.md
  LICENSE                        # GPL-3.0
  .gitignore
```

## Implementation notes

- **The Swift tools version is 6.0.** The Apple deployment floor is iOS 13 and
  macOS 10.15, matching Swift concurrency's back-deployment floor and the
  minimum versions embedded in the XCFramework.
- **An extra `.headerSearchPath(".")`** is on the `CStockfish` cxx settings
  (alongside the engine-dir `.headerSearchPath`) so the bridge's
  `#include "StockfishConfig.h"` resolves from the target root. The force-include
  `.unsafeFlags` setting that previously also relied on this path was **removed** as part
  of the binaryTarget migration — the bridge now `#include`s the config as its
  first line, so the target carries no `.unsafeFlags` and is version-publishable.
- **The bridge's `#include "src/…"` paths were changed to bare includes** (for example,
  `#include "bitboard.h"`) to match the new `stockfish/` layout, resolved via the
  `.headerSearchPath("stockfish")`. Noted inline in `StockfishBridge.cpp`.
- **`LICENSE` contains the unmodified GPL-3.0 text.** Stockfish attribution and
  GPL §5(a) modification notices remain in the source and
  [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
- **Build environment note:** some SMB network mounts do not provide the atomic
  `rename()` semantics Swift's index store and module cache require. If a build
  fails there, use a local filesystem with atomic rename support.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) for test, binary-reproduction, licensing,
and repository-hygiene requirements. Report security issues using the private
process in [SECURITY.md](SECURITY.md), not a public issue containing sensitive
details.

## License

Stockfish is licensed under the **GNU General Public License, version 3**. This
package ships Stockfish (as the prebuilt `Stockfish.xcframework`, built from the
Stockfish source kept under `Sources/CStockfish/stockfish/`) and links it into
its output, so the entire SwiftStockfish package is a GPL-3.0 work and is
distributed under GPL-3.0. See
[`LICENSE`](LICENSE). If you consume this package in an application, that
linkage carries GPL-3.0 obligations — treat SwiftStockfish as the separately
distributable GPL component.

### Portable network integrity hashing

On platforms without CryptoKit, the existing `VendoredSHA256` streaming API
uses the private `CStockfishNetworkHash` target. It implements FIPS 180-4 with
fixed-size state and byte loads, without external crypto dependencies, SIMD
requirements or compiler optimization overrides. Apple loader verification
continues to use CryptoKit. The full pinned digest checks and cache behavior
are unchanged. Binary padding/streaming vectors and independent copied-state
checks run alongside the existing NIST vectors.
