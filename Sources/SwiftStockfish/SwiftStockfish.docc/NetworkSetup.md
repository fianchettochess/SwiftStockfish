# Network Setup

Bundle the NNUE evaluation networks with your app, or download them at runtime
with the opt-in `SwiftStockfishNetworkDownload` module, so a directory holds
exactly the nets the engine needs — before the engine starts.

## Overview

The NNUE networks are large binaries the engine loads from disk at startup; they
are *not* embedded in the engine. There are two ways to provide them:

- **Bundle or supply them** (recommended for apps). Ship the nets listed in
  ``StockfishNetworks/required`` in your app bundle, or put them in place by any
  other means, and point ``StockfishEngine/init(networkDirectory:)`` at that
  directory. The `SwiftStockfish` module only *checks* the nets
  (``StockfishNetworkLoader/requiredNetworksSatisfied(in:verification:)``); it
  contains no networking code at all.
- **Download them at runtime** with the opt-in `SwiftStockfishNetworkDownload`
  product. Its `StockfishNetworkLoader.ensure(in:progress:)` makes a directory
  hold **exactly** the right nets — keeping valid ones, (re)downloading
  missing/corrupt ones, and pruning leftovers from a previous Stockfish
  version — and it must finish before the engine is created.

> Important: Stockfish verifies its nets on the first `go`/`ucinewgame` and exits
> the host process (`exit(EXIT_FAILURE)`) on a missing or invalid net — a
> process-fatal abort, not a catchable Swift error.
> ``StockfishEngine/init(networkDirectory:)`` preflights the nets and returns
> `nil` instead of letting that happen, but the preflight can only pass if the
> directory is already correct — so always point the engine at a known-good
> bundled directory, or `await` `StockfishNetworkLoader.ensure(in:progress:)`,
> **before**
> ``StockfishEngine/init(networkDirectory:)``. Raw `CStockfish` consumers get no
> preflight.

## The manifest

``StockfishNetworks`` is the single source of truth for which nets the bundled
engine needs. ``StockfishNetworks/stockfishVersion`` records the wrapped engine
version, and ``StockfishNetworks/required`` lists the exact nets.

Stockfish 19 uses **one** net (through Stockfish 18 there were two, a "big" and
a "small" net). Each net is
described by a ``StockfishNetworks/Network``, whose
``StockfishNetworks/Network/filename`` follows Stockfish's own scheme,
`nn-<first 12 hex of the file's SHA-256>.nnue`. Each ``StockfishNetworks/Network``
also pins the net's full SHA-256 (``StockfishNetworks/Network/sha256``); the
loader verifies the WHOLE digest, on every check and after a download. The filename's 12-hex prefix
(``StockfishNetworks/Network/shaPrefix``) is a fallback used only when no full
hash is pinned.

## Bundled nets

Copy the files named by ``StockfishNetworks/required`` into your app's
resources. For nets inside a code-signed bundle, pass
``StockfishNetworkVerification/trustedSignedBundle`` to skip hashing ~100 MB on
every launch; it checks only that each net is a regular file of its pinned
``StockfishNetworks/Network/byteCount``:

```swift
let nets = Bundle.main.resourceURL!.appendingPathComponent("nets")
let engine = StockfishEngine(networkDirectory: nets,
                             networkVerification: .trustedSignedBundle)
```

## Downloading at runtime (opt-in)

Add the `SwiftStockfishNetworkDownload` product to your target:

```swift
.product(name: "SwiftStockfishNetworkDownload", package: "SwiftStockfish"),
```

It is a separate product so that apps that bundle their nets link no networking
code (on Linux, Windows and Android, URLSession lives in `FoundationNetworking`).
Create a ``StockfishNetworkLoader`` (its ``StockfishNetworkLoader/init(networks:)``
defaults to ``StockfishNetworks/required``, available afterward as
``StockfishNetworkLoader/networks``) and call `ensure(in:progress:)`:

```swift
import Foundation
import SwiftStockfish
import SwiftStockfishNetworkDownload

let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("stockfish-nets")
try await StockfishNetworkLoader().ensure(in: dir)
```

`ensure(in:progress:)` does four things, in order:

1. validates the whole manifest, before touching the filesystem;
2. ensures the directory exists;
3. **prunes** any `nn-*.nnue` not in the required set (so upgrading from one
   Stockfish version's nets to another's leaves no leftovers);
4. for each required net, keeps it if present and SHA-valid, otherwise downloads
   it (fishtest first, then the official GitHub networks repo), verifies the
   checksum, and atomically moves it into place.

It is **idempotent** — a present, valid net is never re-downloaded, so a warm
launch is a fast checksum-only no-op. Downloads go to a temp file that is
verified before replacing the destination, so a failed or aborted download never
leaves a corrupt net behind. A net it installs is remembered as verified, so
the engine created next does not hash it again. The URLSession is created on
the first download, once per process.

## Reporting progress

The optional `progress` closure receives one ``StockfishNetworkLoader/Progress``
value per in-flight download. Read ``StockfishNetworkLoader/Progress/file`` for
the filename, and ``StockfishNetworkLoader/Progress/fractionCompleted`` for a
`0...1` fraction — which is `nil` when the server sends no `Content-Length`. In
that case ``StockfishNetworkLoader/Progress/totalBytes`` is
``StockfishNetworkLoader/Progress/unknownTotalBytes`` (`-1`) and you can fall
back to ``StockfishNetworkLoader/Progress/bytesDownloaded``.

```swift
try await StockfishNetworkLoader().ensure(in: dir) { p in
    if let fraction = p.fractionCompleted {
        print(p.file, Int(fraction * 100), "%")
    } else {
        print(p.file, p.bytesDownloaded, "bytes")   // unknown total
    }
}
```

## Sources

The loader tries two endpoints, in order, per file — see
``StockfishNetworkLoader/Source``:

- ``StockfishNetworkLoader/Source/fishtest`` — the Stockfish fishtest API,
  `https://tests.stockfishchess.org/api/nn/<filename>`.
- ``StockfishNetworkLoader/Source/githubNetworks`` — the official networks repo
  raw files,
  `https://media.githubusercontent.com/media/official-stockfish/networks/master/<filename>`.

fishtest is tried first, GitHub as a fallback.

## Errors

A failed `ensure` throws a ``StockfishNetworkLoader/LoaderError``:

- ``StockfishNetworkLoader/LoaderError/checksumMismatch(_:)`` — manifest
  metadata or downloaded bytes did not match the pinned digest.
- ``StockfishNetworkLoader/LoaderError/allSourcesFailed(_:)`` — every source
  failed for a file.
- ``StockfishNetworkLoader/LoaderError/invalidNetworkName(_:)`` — a filename is
  not exactly `nn-<12 lowercase hex>.nnue`, so it cannot be verified.
- ``StockfishNetworkLoader/LoaderError/fileSystem(_:)`` — a filesystem operation
  failed.

## Upgrading Stockfish

When the engine binary is bumped, update the manifest and the loader handles the
rest:

1. Bump ``StockfishNetworks/stockfishVersion``.
2. Update ``StockfishNetworks/required`` with the new version's net filenames
   (copy them verbatim from the engine's `evaluate.h` — `EvalFileDefaultName`).
3. Pin each new net's full SHA-256 in ``StockfishNetworks/required``.

On the next `ensure(in:progress:)`, the download module fetches
the new nets and **prunes the old ones**, so a directory that held the old nets
becomes a directory holding exactly the new ones with no manual cleanup. Apps
that bundle their nets ship the new files instead.

## Cross-platform crypto

The checksum verification uses CryptoKit on Apple and the package's own
FIPS 180-4 SHA-256 (an internal C kernel) on other hosts. Neither is a package dependency, so every
host resolves the same empty dependency graph.

## See Also

- <doc:UsageExamples> — examples that wire the loader to the engine.
- <doc:GettingStarted> — add the package and start an engine.
