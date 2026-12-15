# ``SwiftStockfish``

A Swift Package Manager wrapper around the Stockfish chess engine: a clean
`StockfishEngine` UCI API, an NNUE network check, and an opt-in NNUE download
module.

## Overview

`SwiftStockfish` drives the [Stockfish](https://stockfishchess.org) engine from
Swift. On **Apple** platforms the engine links a prebuilt, multi-arch
`Stockfish.xcframework`; on **Linux** and **Android** the same Stockfish source is
compiled from source. Either way a small C++ bridge runs Stockfish searchers
that speak UCI over an in-process queue, and the Swift surface is identical on every platform.

This package wraps **Stockfish source version 19** and ships under **GPL-3.0**
(because it links Stockfish). It exposes two pieces:

- ``StockfishEngine`` — a live engine you talk to in UCI: send commands with
  ``StockfishEngine/send(_:)`` and read replies from the
  ``StockfishEngine/output`` `AsyncStream`.
- ``StockfishNetworkLoader`` — verifies (SHA-256, or size for a signed bundle) the NNUE
  evaluation networks listed in ``StockfishNetworks/required``.

### Requirements

> Warning: **Provide the nets before creating the engine.** Stockfish verifies its
> NNUE nets on the first `go`/`ucinewgame` and calls `exit(EXIT_FAILURE)` if one
> is missing or invalid — terminating the *entire host process*, not a catchable
> Swift error. ``StockfishEngine/init(networkDirectory:)`` preflights the nets
> and returns `nil` instead of letting that happen, but the preflight can only
> pass if the directory is already correct — so bundle the nets, or `await`
> `StockfishNetworkLoader.ensure(in:progress:)` (from the opt-in
> `SwiftStockfishNetworkDownload` module) into the engine's network directory
> first. Raw `CStockfish` consumers get no preflight.

> Warning: **One exclusive engine per process.** A ``StockfishEngine`` created
> with the default ``StockfishEngine/Concurrency/exclusive`` blocks the calling
> thread until any previous exclusive engine is fully torn down. Create and tear
> down engines off the main thread/actor, and always shut an exclusive engine
> down before creating another — a leaked one hangs the next create forever.
> Engines created with ``StockfishEngine/Concurrency/independent`` never wait:
> any number can search at once, sharing one read-only NNUE network.

### Example

```swift
import Foundation
import SwiftStockfish
import SwiftStockfishNetworkDownload   // opt-in product; skip it if you bundle the nets

// 1. Ensure the NNUE nets exist BEFORE the engine is created.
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

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:DrivingTheEngine>
- <doc:NetworkSetup>
- <doc:UsageExamples>
- <doc:PlatformSupport>

### The engine

- ``StockfishEngine``

### NNUE networks

- ``StockfishNetworkLoader``
- ``StockfishNetworks``
- ``StockfishNetworkVerification``
