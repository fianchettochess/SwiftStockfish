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
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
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
    /// every line after `from`, through the matching one.
    func lines(after from: Int, until predicate: (String) -> Bool,
               timeout: TimeInterval = 120) throws -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = box.slice(after: from, through: predicate) { return found }
            Thread.sleep(forTimeInterval: 0.002)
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
                        _ position: String, nodes: Int = Positions.nodes) throws -> SearchOutcome {
        let start = transcript.count
        for command in ["setoption name Threads value 1", "setoption name Hash value 16",
                        "ucinewgame", position, "go nodes \(nodes)"] {
            engine.send(command)
        }
        return try SearchOutcome(transcript.lines(after: start) { $0.hasPrefix("bestmove") })
    }

    private func currentResidentBytes() -> Int {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.resident_size) : 0
        #else
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
              let pages = statm.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
        else { return 0 }
        return pages * Int(sysconf(Int32(_SC_PAGESIZE)))
        #endif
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
            solo.append(try search(engine, transcript, position))
            engine.shutdown()
        }

        let loadsBefore = StockfishEngine.networkDiagnostics.loadsTotal
        let searchers = try Positions.all.map { _ in try makeSearcher(dir) }
        defer { searchers.forEach { $0.0.shutdown() } }

        // Wait until every searcher is built before hashing the network.
        for (engine, transcript) in searchers {
            let start = transcript.count
            engine.send("isready")
            _ = try transcript.lines(after: start) { $0 == "readyok" }
        }
        let before = StockfishEngine.networkDiagnostics
        #expect(before.live == 1, "three searchers on one directory must share one network")
        #expect(before.loadsTotal == loadsBefore + 1, "the shared network must be read once")

        let concurrent = try await withThrowingTaskGroup(of: (Int, SearchOutcome).self) { group in
            for (index, (engine, transcript)) in searchers.enumerated() {
                let position = Positions.all[index]
                group.addTask { (index, try self.search(engine, transcript, position)) }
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
    /// freed with the last one, and searcher teardown returns its memory.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: a reference-count slip either reloads
    /// the ~100 MB net per searcher, keeps it forever, or frees it under a live
    /// searcher; a teardown that forgets the hash table or threads leaks
    /// ~16 MB per annotated position.
    ///
    /// WHAT THE USER WOULD LOSE: memory on phones, where a pool of searchers is
    /// only affordable if they share the net and give everything back.
    @Test("create/destroy cycles share the network while held, free it after, and leak nothing")
    func createDestroyCyclesShareAndFree() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        try #require(StockfishEngine.networkDiagnostics.live == 0)

        // With an anchor alive, cycling others never reloads the net.
        let loads0 = StockfishEngine.networkDiagnostics.loadsTotal
        let (anchor, anchorTranscript) = try makeSearcher(dir)
        _ = try search(anchor, anchorTranscript, Positions.all[0])

        func cycle() throws {
            let (engine, transcript) = try makeSearcher(dir)
            _ = try search(engine, transcript, Positions.all[1], nodes: 3_000)
            engine.shutdown()
        }
        for _ in 0..<3 { try cycle() }  // Warm allocator pools before measuring.
        let residentBefore = currentResidentBytes()
        for _ in 0..<30 { try cycle() }
        let residentAfter = currentResidentBytes()

        #expect(StockfishEngine.networkDiagnostics.loadsTotal == loads0 + 1)
        #expect(StockfishEngine.networkDiagnostics.live == 1)
        // A leaked searcher keeps its 16 MB hash table: 30 of them are ~480 MB.
        #expect(residentAfter - residentBefore < 64 * 1024 * 1024,
                "resident grew \((residentAfter - residentBefore) / 1_048_576) MB over 30 cycles")

        anchor.shutdown()
        #expect(StockfishEngine.networkDiagnostics.live == 0, "the last searcher must free the net")

        // Nobody holds it now, so the next searcher loads it again.
        try cycle()
        #expect(StockfishEngine.networkDiagnostics.loadsTotal == loads0 + 2)
        #expect(StockfishEngine.networkDiagnostics.live == 0)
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
        _ = try transcript.lines(after: 0, until: { $0 == "readyok" }, timeout: 30)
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
                            _ = try transcript.lines(after: 0) { $0.hasPrefix("bestmove") }
                        }
                        engine.shutdown()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(StockfishEngine.networkDiagnostics.live == 0)
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
