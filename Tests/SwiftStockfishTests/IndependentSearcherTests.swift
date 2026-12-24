//
//  IndependentSearcherTests.swift
//  SwiftStockfishTests
//
//  Several searchers in one process (Fianchetto-k4pk). These live in the gated
//  UCI integration suite (an extension of it, so `.serialized` keeps them from
//  overlapping the suite's other engines and disturbing the network counters).
//  Run with:
//
//      SWIFTSTOCKFISH_INTEGRATION=1 swift test
//

import Testing
import Foundation
@testable import SwiftStockfish

/// Collects an engine's output so a test can wait for a line and then read
/// everything the engine said before it.
final class EngineTranscript: @unchecked Sendable {
    private let box: LineBox
    private let pump: Task<Void, Never>

    init(_ engine: StockfishEngine) {
        let box = LineBox()
        self.box = box
        pump = Task { for await line in engine.output { box.append(line) } }
    }

    var count: Int { box.count }

    /// Waits until a line after index `from` satisfies `predicate`; returns
    /// every line after `from`, through the matching one. Polls with
    /// `Task.sleep`, never `Thread.sleep`: the pumps that fill the transcript
    /// run on the same cooperative pool, which has as few threads as the host
    /// has cores, so a blocking wait there can starve them.
    func lines(after from: Int, until predicate: (String) -> Bool,
               timeout: TimeInterval = 120) async throws -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = box.slice(after: from, through: predicate) { return found }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw TranscriptError.timedOut
    }

    deinit { pump.cancel() }

    enum TranscriptError: Error { case timedOut }

    private final class LineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return lines.count }
        func slice(after from: Int, through predicate: (String) -> Bool) -> [String]? {
            lock.lock(); defer { lock.unlock() }
            guard from < lines.count else { return nil }
            for i in from..<lines.count where predicate(lines[i]) {
                return Array(lines[from...i])
            }
            return nil
        }
    }
}

/// The result of one `go`: the bestmove line and the last `info ... pv` line,
/// with the two wall-clock fields (`nps`, `time`) blanked. Everything else in
/// the line (depth, seldepth, score, nodes, hashfull, pv) is deterministic for
/// a fixed-node, one-thread search.
struct SearchOutcome: Equatable, CustomStringConvertible {
    let bestmove: String
    let finalInfo: String
    var description: String { "\(finalInfo) | \(bestmove)" }

    init(_ lines: [String]) throws {
        bestmove = try #require(lines.last(where: { $0.hasPrefix("bestmove") }))
        let info = try #require(lines.last(where: { $0.hasPrefix("info depth") && $0.contains(" pv ") }))
        finalInfo = info
            .replacingOccurrences(of: #" nps \d+"#, with: " nps _", options: .regularExpression)
            .replacingOccurrences(of: #" time \d+"#, with: " time _", options: .regularExpression)
    }
}

private enum Positions {
    static let all = [
        "position startpos moves e2e4 c7c5 g1f3 d7d6",
        "position fen r1bq1rk1/pp2bppp/2n1pn2/3p4/2PP4/2N1PN2/PP1B1PPP/R2QKB1R w KQ - 4 9",
        "position fen 8/5pk1/6p1/3R4/1r5P/6P1/5PK1/8 b - - 3 41",
    ]
    static let nodes = 40_000
}

extension StockfishEngineIntegrationTests {

    private func makeSearcher(_ dir: URL) throws -> (StockfishEngine, EngineTranscript) {
        let engine = try #require(StockfishEngine(networkDirectory: dir, concurrency: .independent))
        return (engine, EngineTranscript(engine))
    }

    /// Runs one fixed-node search on a fresh-state engine, from `isready` on.
    private func search(_ engine: StockfishEngine, _ transcript: EngineTranscript,
                        _ position: String, nodes: Int = Positions.nodes) async throws -> SearchOutcome {
        let start = transcript.count
        for command in ["setoption name Threads value 1", "setoption name Hash value 16",
                        "ucinewgame", position, "go nodes \(nodes)"] {
            engine.send(command)
        }
        return try SearchOutcome(await transcript.lines(after: start) { $0.hasPrefix("bestmove") })
    }

    /// GATES: searchers running at the same time give exactly the answer each
    /// gives alone, and never write to the network they share.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: any engine state that is process-wide
    /// rather than per searcher (a static table written during search, a
    /// shared TT or history, output routed to the wrong callback, a lazily
    /// replicated network) makes concurrent results drift from solo ones, or
    /// changes the network's contents.
    ///
    /// WHAT THE USER WOULD LOSE: parallel game annotation (Fianchetto-bp7w) must
    /// be byte-identical to serial; a drift gives the same game different
    /// accuracy depending on how it was annotated.
    @Test("concurrent independent searchers match their solo results, sharing one unchanged network")
    func concurrentSearchersMatchSoloResults() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        try #require(StockfishEngine.networkDiagnostics.live == 0)

        var solo: [SearchOutcome] = []
        for position in Positions.all {
            let (engine, transcript) = try makeSearcher(dir)
            solo.append(try await search(engine, transcript, position))
            engine.shutdown()
        }

        let loadsBefore = StockfishEngine.networkDiagnostics.loadsTotal
        let searchers = try Positions.all.map { _ in try makeSearcher(dir) }
        defer { searchers.forEach { $0.0.shutdown() } }

        // Wait until every searcher is built before hashing the network.
        for (engine, transcript) in searchers {
            let start = transcript.count
            engine.send("isready")
            _ = try await transcript.lines(after: start) { $0 == "readyok" }
        }
        let before = StockfishEngine.networkDiagnostics
        #expect(before.live == 1, "three searchers on one directory must share one network")
        #expect(before.loadsTotal == loadsBefore + 1, "the shared network must be read once")

        let concurrent = try await withThrowingTaskGroup(of: (Int, SearchOutcome).self) { group in
            for (index, (engine, transcript)) in searchers.enumerated() {
                let position = Positions.all[index]
                group.addTask { (index, try await self.search(engine, transcript, position)) }
            }
            var results = [SearchOutcome?](repeating: nil, count: searchers.count)
            for try await (index, outcome) in group { results[index] = outcome }
            return results.compactMap { $0 }
        }

        #expect(concurrent == solo)
        #expect(StockfishEngine.networkDiagnostics.contentHash == before.contentHash,
                "a search wrote into the shared network")
    }

    /// GATES: the shared network is loaded once while any searcher holds it,
    /// freed with the last one, and every searcher is destroyed on shutdown.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: a reference-count slip either reloads
    /// the ~100 MB net per searcher, keeps it forever, or frees it under a live
    /// searcher; a teardown that skips destroying the searcher keeps its hash
    /// table and threads (~50 MB) per annotated position. Counts, not RSS: the
    /// allocator keeps freed pages, so resident size is not a leak signal
    /// (LeakSanitizer on Linux is the byte-level check).
    ///
    /// WHAT THE USER WOULD LOSE: memory on phones, where a pool of searchers is
    /// only affordable if they share the net and give everything back.
    @Test("create/destroy cycles share the network while held, free it after, and leak nothing")
    func createDestroyCyclesShareAndFree() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        try #require(StockfishEngine.networkDiagnostics.live == 0)
        try #require(StockfishEngine.networkDiagnostics.searchersLive == 0)

        // With an anchor alive, cycling others never reloads the net.
        let loads0 = StockfishEngine.networkDiagnostics.loadsTotal
        let (anchor, anchorTranscript) = try makeSearcher(dir)
        _ = try await search(anchor, anchorTranscript, Positions.all[0])

        func cycle() async throws {
            let (engine, transcript) = try makeSearcher(dir)
            _ = try await search(engine, transcript, Positions.all[1], nodes: 3_000)
            engine.shutdown()
        }
        for _ in 0..<30 { try await cycle() }

        #expect(StockfishEngine.networkDiagnostics.loadsTotal == loads0 + 1)
        #expect(StockfishEngine.networkDiagnostics.live == 1)
        #expect(StockfishEngine.networkDiagnostics.searchersLive == 1, "a cycled searcher outlived its shutdown")

        anchor.shutdown()
        #expect(StockfishEngine.networkDiagnostics.live == 0, "the last searcher must free the net")

        // Nobody holds it now, so the next searcher loads it again.
        try await cycle()
        #expect(StockfishEngine.networkDiagnostics.loadsTotal == loads0 + 2)
        #expect(StockfishEngine.networkDiagnostics.live == 0)
        #expect(StockfishEngine.networkDiagnostics.searchersLive == 0)
    }

    /// GATES: the exclusive (default) engine keeps its one-per-process
    /// contract, and independent searchers neither wait for it nor block it.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: folding both kinds onto one gate either
    /// re-serializes the searcher pool (parallel annotation silently becomes
    /// serial) or lets two exclusive engines overlap, which callers written
    /// against the old contract (restart overlap, back-to-back tests) assume
    /// cannot happen.
    ///
    /// WHAT THE USER WOULD LOSE: either the annotation speed-up, or an
    /// existing engine restart path that relies on the wait.
    @Test("exclusive engines still serialize; independent searchers do not wait")
    func exclusiveEnginesStillSerialize() async throws {
        let dir = try await SharedNNUEFixture.directory.value

        let first = try #require(StockfishEngine(networkDirectory: dir))
        let secondCreated = ManagedFlag()
        let second = Task.detached { () -> StockfishEngine? in
            let engine = StockfishEngine(networkDirectory: dir)
            secondCreated.set()
            return engine
        }

        // An independent searcher starts and answers while `first` is live.
        let (independent, transcript) = try makeSearcher(dir)
        independent.send("isready")
        _ = try await transcript.lines(after: 0, until: { $0 == "readyok" }, timeout: 30)
        independent.shutdown()

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!secondCreated.isSet, "a second exclusive engine was created while the first was live")

        first.shutdown()
        let secondEngine = await second.value
        #expect(secondCreated.isSet)
        secondEngine?.shutdown()
    }

    /// GATES: creating, searching with and destroying many searchers from many
    /// threads at once is safe.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: the network registry, the one-time
    /// table initialisation and teardown ordering are all shared between
    /// threads; a race there is a crash under load (the kind of failure the
    /// 2026-07-01 stdio crash was), not a wrong answer.
    ///
    /// WHAT THE USER WOULD LOSE: the app, while a pool of annotation workers
    /// spins up or cancels.
    @Test("concurrent create/search/destroy under stress completes without a crash")
    func concurrentCreateDestroyStress() async throws {
        let dir = try await SharedNNUEFixture.directory.value

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for round in 0..<6 {
                        let engine = try #require(StockfishEngine(networkDirectory: dir, concurrency: .independent))
                        let transcript = EngineTranscript(engine)
                        // Some engines are destroyed mid-search, some after it.
                        engine.send("position startpos")
                        engine.send("go nodes 2000")
                        if (worker + round) % 2 == 0 {
                            _ = try await transcript.lines(after: 0) { $0.hasPrefix("bestmove") }
                        }
                        engine.shutdown()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(StockfishEngine.networkDiagnostics.live == 0)
        #expect(StockfishEngine.networkDiagnostics.searchersLive == 0)
    }

    /// GATES: an engine whose last reference goes while it prints still ends,
    /// and gives back its threads and its network.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: the output callback runs on the engine's
    /// own threads. If it holds the engine, even for one line, it can end up
    /// with the last reference; `deinit` then runs there and the thread waits
    /// for itself. Each round releases the engine at another line of a search
    /// that prints without pause.
    ///
    /// WHAT THE USER WOULD LOSE: the app crashes, or no engine starts again
    /// until it is relaunched.
    @Test("dropping the last reference while output arrives ends the engine", .timeLimit(.minutes(2)))
    func droppingTheLastReferenceDuringOutput() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        for round in 0..<40 {
            var engine = StockfishEngine(networkDirectory: dir, concurrency: .independent)
            weak var released = engine
            let output = try #require(engine?.output, "no engine in round \(round)")
            for command in ["setoption name Hash value 1", "setoption name MultiPV value 20",
                            "position startpos", "go infinite"] {
                engine?.send(command)
            }
            var seen = 0
            for await line in output where line.hasPrefix("info depth") {
                seen += 1
                if seen > round { break }
            }
            engine = nil

            let deadline = Date().addingTimeInterval(10)
            while released != nil || StockfishEngine.networkDiagnostics.live != 0, Date() < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            try #require(released == nil && StockfishEngine.networkDiagnostics.live == 0,
                         "the engine did not end in round \(round)")
        }
    }

    /// GATES: a searcher reused across games with `ucinewgame` answers exactly
    /// as a fresh one does.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: the searcher's own `ucinewgame` (it
    /// departs from upstream by not re-initialising tablebases) could stop
    /// clearing the hash table or a history table, so one position's search
    /// leaks into the next. Options are set once here, so nothing else
    /// rebuilds the threads or the table between games.
    ///
    /// WHAT THE USER WOULD LOSE: annotations that depend on which game a pooled
    /// worker happened to analyse before, so a re-run disagrees with itself.
    @Test("a searcher reused with ucinewgame matches a fresh searcher on every position")
    func reusedSearcherMatchesFresh() async throws {
        let dir = try await SharedNNUEFixture.directory.value

        var fresh: [SearchOutcome] = []
        for position in Positions.all {
            let (engine, transcript) = try makeSearcher(dir)
            fresh.append(try await search(engine, transcript, position))
            engine.shutdown()
        }

        let (engine, transcript) = try makeSearcher(dir)
        defer { engine.shutdown() }
        engine.send("setoption name Threads value 1")
        engine.send("setoption name Hash value 16")
        var reused: [SearchOutcome] = []
        // Twice through, so every position also follows a different one.
        for position in Positions.all + Positions.all {
            let start = transcript.count
            for command in ["ucinewgame", position, "go nodes \(Positions.nodes)"] {
                engine.send(command)
            }
            reused.append(try SearchOutcome(
                await transcript.lines(after: start) { $0.hasPrefix("bestmove") }))
        }

        #expect(reused == fresh + fresh)
    }

    /// GATES: one `send` holding several newline-separated commands runs each
    /// of them, as the bridge's original line-buffered input did.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: the session executes one line per
    /// queue entry; without the split, the whole string reaches the UCI
    /// parser as one command and the `go` is silently lost (or the text is
    /// rejected as a bad `position`, which ends the process).
    ///
    /// WHAT THE USER WOULD LOSE: callers that batch commands in one string
    /// wait forever for a bestmove, or the app exits.
    @Test("several newline-separated commands in one send all run")
    func multiLineCommandRunsEveryLine() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        let (engine, transcript) = try makeSearcher(dir)
        defer { engine.shutdown() }

        engine.send("position startpos\ngo depth 5")
        let lines = try await transcript.lines(after: 0, until: { $0.hasPrefix("bestmove") }, timeout: 30)
        #expect(lines.contains { $0.hasPrefix("info depth 5 ") })

        // Still alive and answering afterwards.
        let start = transcript.count
        engine.send("isready\n")
        _ = try await transcript.lines(after: start, until: { $0 == "readyok" }, timeout: 30)
    }

    /// GATES: independent searchers refuse `SyzygyPath`; exclusive engines
    /// still accept it.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: loading tablebases is process-wide and
    /// waits for every searcher to go idle, so a pool worker that set it would
    /// stall (or, mid-search, deadlock) the rest of the pool. The refusal hangs
    /// on one flag passed at creation; passing the wrong one either lets
    /// workers set it or takes it away from the single engine.
    ///
    /// WHAT THE USER WOULD LOSE: parallel annotation that hangs, or endgame
    /// tablebases in single-engine analysis.
    @Test("independent searchers refuse SyzygyPath; exclusive engines accept it")
    func syzygyPathOnlyOnExclusiveEngines() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        let refusal = "info string SyzygyPath is not available on independent searchers; option unchanged"
        let emptyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftstockfish-syzygy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        let (independent, transcript) = try makeSearcher(dir)
        // Option names are case-insensitive in UCI.
        for name in ["SyzygyPath", "syzygypath"] {
            let start = transcript.count
            independent.send("setoption name \(name) value \(emptyDir.path)")
            independent.send("isready")
            let lines = try await transcript.lines(after: start, until: { $0 == "readyok" }, timeout: 30)
            #expect(lines.contains(refusal), "\(name) was not refused")
        }
        independent.shutdown()

        let exclusive = try #require(StockfishEngine(networkDirectory: dir))
        defer { exclusive.shutdown() }
        let exclusiveTranscript = EngineTranscript(exclusive)
        exclusive.send("setoption name SyzygyPath value \(emptyDir.path)")
        exclusive.send("isready")
        let lines = try await exclusiveTranscript.lines(after: 0, until: { $0 == "readyok" }, timeout: 30)
        #expect(!lines.contains(refusal))
    }

    /// GATES Fianchetto-a4jxp: malformed UCI (`position` with illegal move or
    /// invalid `go` argument) must emit `info string ERROR:` and keep the host
    /// process and searcher alive so a following `isready` returns `readyok`.
    @Test("malformed position and go commands emit info string ERROR without exiting process")
    func malformedCommandsEmitErrorAndKeepProcessAlive() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        let (engine, transcript) = try makeSearcher(dir)
        defer { engine.shutdown() }

        let start = transcript.count
        engine.send("position startpos moves e2e5")
        engine.send("go depth notanumber")
        engine.send("isready")
        let lines = try await transcript.lines(after: start, until: { $0 == "readyok" }, timeout: 30)
        let errors = lines.filter { $0.hasPrefix("info string ERROR:") }
        #expect(errors.count >= 2, "Expected error lines for illegal position and bad go, got: \(lines)")
        #expect(lines.last == "readyok")
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
