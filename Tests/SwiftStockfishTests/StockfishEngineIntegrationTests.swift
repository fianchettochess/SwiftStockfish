//
//  StockfishEngineIntegrationTests.swift
//  SwiftStockfishTests
//
//  Real-engine UCI integration, GATED behind SWIFTSTOCKFISH_INTEGRATION so it
//  stays OUT of a plain `swift test` — its first live run downloads the real
//  ~94 MB net and spins up a live engine. Later runs reuse the versioned
//  cache after the loader verifies every net's full SHA-256 digest. Run it with:
//
//      SWIFTSTOCKFISH_INTEGRATION=1 swift test
//
//  This suite still COMPILES on every build (so it can't bit-rot), it just
//  doesn't EXECUTE unless the env var is set.
//
//  CRITICAL ordering: the shared net fixture must be prepared BEFORE
//  `StockfishEngine` is created. Stockfish loads its evaluation net during init
//  and calls `exit(EXIT_FAILURE)` on a missing/invalid net — that would kill the
//  whole test process, not fail one test. So `ensure(in:)` always runs first.
//

import Testing
import Foundation
// URLSession and friends are in FoundationNetworking on Linux and Windows,
// where swift-corelibs-foundation splits them out; on Apple they are part of
// Foundation. Same guard the loader itself carries.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftStockfish
import SwiftStockfishNetworkDownload

/// One persistent, hash-verified NNUE fixture for the entire live test process.
///
/// A manifest-derived directory keeps different Stockfish/network revisions
/// isolated. `ensure(in:)` still validates the full pinned SHA-256 of every
/// cached file before either test creates an engine.
enum SharedNNUEFixture {
    static let directory: Task<URL, any Error> = Task {
        let fileManager = FileManager.default
        // SWIFTSTOCKFISH_NNUE_CACHE lets a CI job put the cache where its
        // cache action can save and restore it (the Windows gate does), rather
        // than guessing where Foundation puts `.cachesDirectory` on each OS.
        let cacheRoot: URL
        if let override = ProcessInfo.processInfo.environment["SWIFTSTOCKFISH_NNUE_CACHE"],
           !override.isEmpty {
            cacheRoot = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            cacheRoot = fileManager.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? fileManager.temporaryDirectory
        }
        let manifestKey = StockfishNetworks.required
            .map(\.shaPrefix)
            .joined(separator: "-")
        let directory = cacheRoot
            .appendingPathComponent(
                "SwiftStockfishIntegrationTests",
                isDirectory: true
            )
            .appendingPathComponent(
                "Stockfish-\(StockfishNetworks.stockfishVersion)-\(manifestKey)",
                isDirectory: true
            )

        try await StockfishNetworkLoader().ensure(in: directory)
        return directory
    }
}

@Suite(
    "StockfishEngine UCI integration (gated)",
    .enabled(if: ProcessInfo.processInfo.environment["SWIFTSTOCKFISH_INTEGRATION"] == "1"),
    .serialized
)
struct StockfishEngineIntegrationTests {

    /// Read lines from the engine's `output` stream until `predicate` is met,
    /// giving up after `timeout` seconds. Returns the matching line.
    private func waitForLine(
        from engine: StockfishEngine,
        timeout: TimeInterval = 120,
        where predicate: @escaping @Sendable (String) -> Bool
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                for await line in engine.output where predicate(line) {
                    return line
                }
                return nil  // stream finished without a match
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil  // timed out
            }

            defer { group.cancelAll() }
            for try await result in group {
                if let line = result { return line }
                // A nil from either task means "no match yet"; the first task to
                // finish wins. If the matcher returned nil the stream ended; if
                // the timer fired we timed out. Either way, no line.
                break
            }
            throw IntegrationError.timedOut
        }
    }

    private enum IntegrationError: Error { case timedOut, engineCreationFailed }

    /// Every mirror must serve the NET, not a stand-in for it.
    ///
    /// The GitHub fallback pointed at `raw.githubusercontent.com` until
    /// 2026-09-07. That repository keeps its nets in Git LFS, so the raw host
    /// answered 200 with a 133-byte LFS *pointer* instead of the net. The
    /// SHA-256 pin rejected it, so nothing was ever corrupted — but the
    /// fallback could not deliver, and no test noticed, because the offline
    /// suite never dials out and the live suite is satisfied by the primary.
    ///
    /// This costs one ranged request per source, not a 94 MB download: an LFS
    /// pointer is identifiable from its first bytes.
    @Test("every download source serves net bytes, not a Git LFS pointer")
    func everySourceServesRealNetBytes() async throws {
        let filename = try #require(StockfishNetworks.required.first).filename

        for source in StockfishNetworkLoader.Source.allCases {
            var request = URLRequest(url: source.url(for: filename))
            request.setValue("bytes=0-127", forHTTPHeaderField: "Range")

            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            #expect(code == 200 || code == 206, "\(source) answered HTTP \(code)")

            let head = String(decoding: data.prefix(64), as: UTF8.self)
            #expect(
                !head.hasPrefix("version https://git-lfs.github.com/spec/v1"),
                "\(source) served a Git LFS pointer for \(filename), not the net"
            )
        }
    }

    @Test("drives a real engine through uci → isready → go depth 1 → bestmove")
    func drivesRealEngineOverUCI() async throws {
        // 1. Prepare/reuse the REAL nets before creating the engine.
        let dir = try await SharedNNUEFixture.directory.value

        // 2. Create the live engine.
        guard let engine = StockfishEngine(networkDirectory: dir) else {
            throw IntegrationError.engineCreationFailed
        }
        defer { engine.quit() }

        #expect(engine.startupTimings.networkVerificationSeconds.isFinite)
        #expect(engine.startupTimings.networkVerificationSeconds >= 0)
        #expect(engine.startupTimings.bridgeCreationSeconds.isFinite)
        #expect(engine.startupTimings.bridgeCreationSeconds >= 0)

        // 3. uci → uciok.
        engine.uci()
        let uciok = try await waitForLine(from: engine) { $0 == "uciok" }
        #expect(uciok == "uciok")

        // 4. isready → readyok.
        engine.isReady()
        let readyok = try await waitForLine(from: engine) { $0 == "readyok" }
        #expect(readyok == "readyok")

        // 5. position startpos + go depth 1 → a bestmove line.
        engine.send("position startpos")
        engine.send("go depth 1")
        let bestmove = try await waitForLine(from: engine) { $0.hasPrefix("bestmove") }
        #expect(bestmove.hasPrefix("bestmove"))
    }

    /// GATES: a net directory whose path is not ASCII still reaches the engine.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: the directory travels to Stockfish as a
    /// UTF-8 `argv[0]` and nowhere else. On Windows it stays intact only because
    /// four things agree: the 0006 patch keeps the embedder's argv, upstream's
    /// `UCIEngine` decodes it with `path_from_utf8` into a wide `fs::path`, the
    /// 0003 patch stops `get_binary_directory` replacing that path with the host
    /// executable's (`GetModuleFileNameW`, which discards the net directory),
    /// and `load_external` opens the result with the wide `std::ifstream`
    /// overload.
    /// A re-vendor or a bridge edit that narrows any link hands Windows an ANSI
    /// path, the net is not found, and the FIRST `go` calls `exit(EXIT_FAILURE)`.
    ///
    /// WHAT THE USER WOULD LOSE: the whole application, at the first analysis,
    /// for anyone whose install path contains a character like the `é` in
    /// `C:\Users\José` (Fianchetto-b32.167). The Windows gate runs this test on
    /// the platform where the failure lives; on macOS and Linux it pins that the
    /// directory reaches the engine at all.
    @Test("a net directory with non-ASCII characters loads and searches")
    func nonASCIINetworkDirectoryLoadsAndSearches() async throws {
        let shared = try await SharedNNUEFixture.directory.value
        let fileManager = FileManager.default
        // Latin-1 range (é, Ü, ï: representable in CP-1252) AND characters no
        // single-byte code page holds (ネット), so an ANSI fallback cannot pass
        // by luck on a Western-locale runner.
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("SwiftStockfish-\(UUID().uuidString)", isDirectory: true)
        let dir = root
            .appendingPathComponent("José", isDirectory: true)
            .appendingPathComponent("Ünïcode ネット", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }
        for network in StockfishNetworks.required {
            try fileManager.copyItem(
                at: shared.appendingPathComponent(network.filename),
                to: dir.appendingPathComponent(network.filename)
            )
        }

        // Stockfish looks for the net in the working directory BEFORE the net
        // directory, so a net lying there would let this pass with `dir` never
        // read. Refuse to run rather than pass for the wrong reason.
        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        for network in StockfishNetworks.required {
            try #require(
                !fileManager.fileExists(atPath: cwd.appendingPathComponent(network.filename).path),
                "\(network.filename) is in the working directory \(cwd.path); the engine would load it from there"
            )
        }

        guard let engine = StockfishEngine(networkDirectory: dir) else {
            throw IntegrationError.engineCreationFailed
        }
        defer { engine.quit() }

        engine.uci()
        _ = try await waitForLine(from: engine) { $0 == "uciok" }
        engine.isReady()
        _ = try await waitForLine(from: engine) { $0 == "readyok" }

        // `go` is where an unloaded net is detected, by exiting the process;
        // reaching `bestmove` is the proof the net came from `dir`.
        engine.send("position startpos")
        engine.send("go depth 1")
        let bestmove = try await waitForLine(from: engine) { $0.hasPrefix("bestmove") }
        #expect(bestmove.hasPrefix("bestmove"))
    }

    /// GATES: Chess960 through the wrapper (Fianchetto-27ge6, full 960 support).
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: a re-vendor or a bridge change stops
    /// forwarding `setoption`, the option is renamed, or castling-rights
    /// parsing regresses to KQkq-only, so a 960 position loses its castling or
    /// castling is spoken in standard notation (`f1g1`, which in this position
    /// is also a plain king move).
    ///
    /// WHAT THE USER WOULD LOSE: Chess960 games analysed with the wrong rules,
    /// silently: a missed or invented castle changes every evaluation after it.
    ///
    /// Three checks: the engine offers `UCI_Chess960`; it analyses a real 960
    /// start position given as a Shredder-FEN (`HFhf`) to a legal move; and in
    /// a position given as an X-FEN (`K`) where castling is the only mate in
    /// one, it plays the castle as king-takes-rook (`f1h1`), and after that
    /// castle is applied from the move list the side to move has no move.
    @Test("Chess960: UCI_Chess960 is offered, a Shredder-FEN start is analysed, castling is king-takes-rook")
    func chess960() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        guard let engine = StockfishEngine(networkDirectory: dir) else {
            throw IntegrationError.engineCreationFailed
        }
        defer { engine.quit() }

        engine.uci()
        let option = try await waitForLine(from: engine) {
            $0.hasPrefix("option name UCI_Chess960 ") || $0 == "uciok"
        }
        #expect(option == "option name UCI_Chess960 type check default false")
        if option != "uciok" { _ = try await waitForLine(from: engine) { $0 == "uciok" } }

        engine.send("setoption name UCI_Chess960 value true")
        engine.send("ucinewgame")
        engine.isReady()
        _ = try await waitForLine(from: engine) { $0 == "readyok" }

        // Chess960 start position 0 (BBQNNRKR), Shredder-FEN castling rights.
        engine.send("position fen bbqnnrkr/pppppppp/8/8/8/8/PPPPPPPP/BBQNNRKR w HFhf - 0 1")
        engine.send("go depth 10")
        let opening = try await waitForLine(from: engine) { $0.hasPrefix("bestmove ") }
        let move = opening.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        #expect(
            move.range(of: "^[a-h][1-8][a-h][1-8][nbrq]?$", options: .regularExpression) != nil,
            "\(opening) is not a move"
        )

        // King f1, rook h1 (X-FEN `K`): O-O puts the rook on f1, mating the
        // boxed-in king on f8. No other white move mates.
        let castleMate = "4rkr1/4p1p1/8/8/8/8/8/5K1R w K - 0 1"
        engine.send("position fen \(castleMate)")
        engine.send("go depth 6")
        #expect(try await waitForLine(from: engine) { $0.hasPrefix("bestmove ") }.hasPrefix("bestmove f1h1"))

        engine.send("position fen \(castleMate) moves f1h1")
        engine.send("go depth 1")
        #expect(try await waitForLine(from: engine) { $0.hasPrefix("bestmove ") } == "bestmove (none)",
                "f1h1 was not applied as a castle: black still has a move")
    }

    @Test("shutdown is idempotent; send after shutdown is a safe no-op")
    func shutdownIsIdempotentAndGuardsSend() async throws {
        let dir = try await SharedNNUEFixture.directory.value

        guard let engine = StockfishEngine(networkDirectory: dir) else {
            throw IntegrationError.engineCreationFailed
        }
        engine.uci()
        _ = try await waitForLine(from: engine) { $0 == "uciok" }

        engine.shutdown()
        engine.shutdown()           // second call must be a no-op, not a double sf_destroy
        engine.send("isready")      // must not touch the freed bridge

        // The output stream finishes on shutdown — iterating it must reach the
        // stream's END (buffered pre-shutdown lines may drain first) rather
        // than hanging or delivering lines indefinitely. Race a full drain
        // against a timeout: a shutdown regression that leaves the stream open
        // makes the timer win and the assertion fail.
        let streamEnded = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in engine.output {}
                return true   // reached the stream's end
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return false  // 10 s and the stream still hadn't finished
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(streamEnded, "engine.output must finish after shutdown()")
    }
}
