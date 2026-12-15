import Testing
import Foundation
import SwiftStockfish

/// C1 regression: a missing/invalid net must make `StockfishEngine.init?` fail
/// cleanly, NOT create an engine that later calls `exit(EXIT_FAILURE)` inside the
/// engine's `verify_networks()` and terminates the host process uncatchably.
/// These are offline (no engine is created — init? returns before `sf_create`).
@Suite("Engine net pre-flight (C1)")
struct StockfishEnginePreflightTests {

    private func makeEmptyDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-preflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("init? returns nil when the required nets are absent")
    func initNilOnMissingNets() throws {
        let dir = try makeEmptyDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(StockfishEngine(networkDirectory: dir) == nil)
    }

    @Test("The loader pre-flight rejects a directory missing the required nets")
    func loaderPreflightRejectsMissing() throws {
        let dir = try makeEmptyDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!StockfishNetworkLoader().requiredNetworksSatisfied(in: dir))
    }
}

/// GATES: `.trustedSignedBundle` skips the SHA-256 (presence + byte size only)
/// while `.full` still rejects a same-size file with the wrong contents.
/// HOW IT COULD BREAK: the mode hashes anyway (launch pays ~0.5 s again), or
/// `.full` / downloaded nets stop being hashed (a corrupt net is accepted).
/// WHAT THE USER LOSES: first-analysis latency on every launch, or a corrupt
/// downloaded net passing the pre-flight and killing the host in `exit()`.
/// The mode table itself, the missing net and the symlink are gated by the
/// engine-twin StockfishNetworkVerificationTests; this suite gates only that
/// the Stockfish loader threads the mode through to every manifest entry.
@Suite("Network verification modes through the loader")
struct StockfishLoaderVerificationModeTests {
    private let filename = "nn-000000000abc.nnue"

    private func directory(withContent content: Data?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-verify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let content { try content.write(to: dir.appendingPathComponent(filename)) }
        return dir
    }

    @Test("trusted mode checks size only; full mode still hashes")
    func trustedChecksSizeOnly() throws {
        let content = Data(repeating: 7, count: 64)   // SHA-256 cannot match the prefix
        let dir = try directory(withContent: content)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sized = StockfishNetworks.Network(filename: filename, byteCount: 64)
        let wrongSize = StockfishNetworks.Network(filename: filename, byteCount: 65)
        let unsized = StockfishNetworks.Network(filename: filename)

        #expect(StockfishNetworkLoader(networks: [sized])
            .requiredNetworksSatisfied(in: dir, verification: .trustedSignedBundle))
        #expect(!StockfishNetworkLoader(networks: [sized])
            .requiredNetworksSatisfied(in: dir, verification: .full))
        #expect(!StockfishNetworkLoader(networks: [wrongSize])
            .requiredNetworksSatisfied(in: dir, verification: .trustedSignedBundle))
        // No known size: trusted mode falls back to hashing.
        #expect(!StockfishNetworkLoader(networks: [unsized])
            .requiredNetworksSatisfied(in: dir, verification: .trustedSignedBundle))
    }

    @Test("the pinned required net carries its byte count")
    func requiredNetHasByteCount() {
        #expect(StockfishNetworks.required.allSatisfy { ($0.byteCount ?? 0) > 0 })
    }
}
