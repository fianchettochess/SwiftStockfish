//
//  EngineThreadQoSTests.swift
//  SwiftStockfishTests
//
//  Part of the gated UCI integration suite (an extension of it, so
//  `.serialized` keeps it from overlapping the suite's other engines). Run with:
//
//      SWIFTSTOCKFISH_INTEGRATION=1 swift test
//

#if canImport(Darwin)
import Testing
import Foundation
import Darwin
import CStockfish
@testable import SwiftStockfish

/// Records, for each output line, the QoS class of the thread that delivered it.
private final class QoSRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(line: String, qos: qos_class_t)] = []

    func record(_ line: String) {
        let qos = qos_class_self()
        lock.lock(); entries.append((line, qos)); lock.unlock()
    }

    var snapshot: [(line: String, qos: qos_class_t)] {
        lock.lock(); defer { lock.unlock() }; return entries
    }
}

extension StockfishEngineIntegrationTests {

    /// GATES: every engine thread runs at `QOS_CLASS_UTILITY` on Apple: the
    /// session thread the bridge creates, AND the search threads Stockfish
    /// creates (`Tools/patches/0012`). `info`/`bestmove` lines come from the
    /// pool's main search thread, which Stockfish builds with the same
    /// `create_native_thread` as its helpers, so its QoS is theirs.
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: Darwin does NOT propagate a creator's
    /// QoS to a `pthread_create`d thread (a new thread starts at
    /// `QOS_CLASS_DEFAULT`), so pinning only the bridge's thread leaves every
    /// search thread above utility. A Stockfish bump that drops the patch, or
    /// a bridge change that stops pinning, does the same silently.
    ///
    /// WHAT THE USER WOULD LOSE: search threads saturating the cores at a QoS
    /// above utility starve the main thread; the 2026-05-29 trace showed
    /// 300-380 ms Microhangs from exactly that.
    @Test("session and multi-threaded search threads run at utility QoS")
    func engineThreadsRunAtUtilityQoS() async throws {
        let dir = try await SharedNNUEFixture.directory.value
        let engine = try #require(dir.withUnsafeFileSystemRepresentation { sf_create_searcher($0) })
        let recorder = QoSRecorder()
        sf_set_output_callback(engine, { linePtr, ctx in
            guard let linePtr, let ctx else { return }
            Unmanaged<QoSRecorder>.fromOpaque(ctx).takeUnretainedValue()
                .record(String(cString: linePtr))
        }, Unmanaged.passUnretained(recorder).toOpaque())
        defer { sf_destroy(engine) }

        for command in ["setoption name Threads value 4", "setoption name Hash value 16",
                        "isready", "position startpos", "go nodes 200000"] {
            sf_send_command(engine, command)
        }
        let deadline = Date().addingTimeInterval(120)
        while !recorder.snapshot.contains(where: { $0.line.hasPrefix("bestmove") }) {
            guard Date() < deadline else { Issue.record("no bestmove"); return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let lines = recorder.snapshot
        let readyok = try #require(lines.first { $0.line == "readyok" })
        #expect(readyok.qos == QOS_CLASS_UTILITY,
                "session thread QoS 0x\(String(readyok.qos.rawValue, radix: 16))")
        let search = lines.filter { $0.line.hasPrefix("info depth") || $0.line.hasPrefix("bestmove") }
        #expect(!search.isEmpty)
        let searchQoS = Set(search.map { String($0.qos.rawValue, radix: 16) })
        #expect(searchQoS == [String(QOS_CLASS_UTILITY.rawValue, radix: 16)],
                "search thread QoS classes seen: \(searchQoS.sorted())")
    }
}
#endif
