//
//  StockfishEngine.swift
//  SwiftStockfish
//
//  A clean Swift wrapper over the C bridge in CStockfish. The bridge runs a
//  Stockfish searcher on a background thread and delivers each UCI output line
//  via a C callback; this class turns that into an `AsyncStream<String>` and
//  exposes a `send(_:)` for UCI commands.
//

import Foundation
import Dispatch
import CStockfish

/// A live Stockfish engine instance.
///
/// You talk to it in UCI: send commands with ``send(_:)`` and read replies from
/// the ``output`` stream. The convenience methods ``uci()``, ``isReady()`` and
/// ``quit()`` send the obvious commands.
///
/// - Important: The caller MUST ensure the required NNUE networks already exist
///   in `networkDirectory` BEFORE creating the engine. Stockfish verifies its
///   nets on the first `go`/`ucinewgame` and calls `exit(EXIT_FAILURE)` if a
///   net is missing or invalid — which would terminate the entire host process,
///   not just throw. This initializer pre-flights the nets and returns `nil`
///   instead, but the pre-flight only passes if the directory is already
///   correct. Bundle the nets, or run `StockfishNetworkLoader.ensure(in:progress:)`
///   from the opt-in `SwiftStockfishNetworkDownload` module first.
///
/// - Important: Choose the ``Concurrency`` at creation. An ``Concurrency/exclusive``
///   engine (the default, and the only kind before 2026-12) is one of at most
///   one per process: creating a second BLOCKS the calling thread until the
///   first is fully destroyed — so never create one on the main thread/actor,
///   and always tear engines down (a leaked exclusive engine hangs the next
///   exclusive create forever). A ``Concurrency/independent`` engine never
///   waits: any number can search at once, each with its own options, hash
///   table and threads, sharing one read-only NNUE network (loaded once, freed
///   with the last engine). ``shutdown()`` joins the engine threads; call it
///   off-main too.
public final class StockfishEngine: @unchecked Sendable {

    /// Whether this engine shares the process with other engines.
    public enum Concurrency: Sendable {
        /// At most one exclusive engine is live per process; creating another
        /// waits until the previous one is destroyed. Independent engines do
        /// not count against it.
        case exclusive
        /// Never waits for, and never blocks, any other engine. Use one per
        /// position for parallel analysis (with `Threads 1` each).
        case independent
    }

    /// Network sharing counters for this process, for tests and diagnostics.
    public struct NetworkDiagnostics: Sendable, Equatable {
        /// Networks read from disk since the process started.
        public let loadsTotal: Int
        /// Networks in memory now (one per net directory in use).
        public let live: Int
        /// Hash of the contents of every live network; 0 when none is live.
        public let contentHash: UInt64
        /// Engines whose searcher (hash table, threads) exists now. Drops
        /// when ``shutdown()`` returns.
        public let searchersLive: Int
    }

    /// Current ``NetworkDiagnostics``. Computing `contentHash` reads every
    /// live network once, so this is not free.
    public static var networkDiagnostics: NetworkDiagnostics {
        NetworkDiagnostics(
            loadsTotal: Int(sf_network_loads_total()),
            live: Int(sf_networks_live()),
            contentHash: sf_networks_content_hash(),
            searchersLive: Int(sf_sessions_live())
        )
    }

    /// Monotonic elapsed times for the work completed by the initializer.
    /// These exclude the subsequent UCI handshake and search.
    public struct StartupTimings: Sendable {
        /// Reading and validating the required network files, including cache lookup.
        public let networkVerificationSeconds: TimeInterval
        /// Creating the native bridge, including the exclusive-engine gate
        /// when the engine is ``Concurrency/exclusive``.
        public let bridgeCreationSeconds: TimeInterval
    }

    /// Timings for this successful engine creation. Recording these does not
    /// change network verification, caching, or the native startup protocol.
    public let startupTimings: StartupTimings

    // `SFEngineRef` is `const void *`; in Swift it surfaces as an opaque
    // pointer. Treated as immutable after init, so the class is safe to share.
    private let engine: SFEngineRef

    /// Guards `isShutdown` and orders every `sf_send_command` strictly
    /// before `sf_destroy` — without it a `send(_:)` racing ``shutdown()``
    /// could hand a freed ref to the bridge (the same TOCTOU class as the
    /// 2026-07-01 double-destroy crash in the old app-side wrapper).
    private let teardownLock = NSLock()
    private var isShutdown = false

    private let _output: AsyncStream<String>

    /// What the C callback feeds on the engine's threads, in place of the
    /// engine itself: a callback that held the last reference to the engine
    /// would run `deinit` there, and the engine's thread would join itself.
    /// `AsyncStream.Continuation` is itself Sendable / thread safe.
    private final class OutputSink: Sendable {
        let continuation: AsyncStream<String>.Continuation
        init(_ continuation: AsyncStream<String>.Continuation) { self.continuation = continuation }
    }
    private let sink: OutputSink

    /// An async stream of UCI output lines from the engine, in order.
    ///
    /// Lines are delivered without their trailing newline. The stream is
    /// unbounded-buffered; iterate it promptly if you care about back-pressure.
    /// It finishes when the engine is destroyed (`deinit` / ``quit()`` →
    /// teardown).
    public var output: AsyncStream<String> { _output }

    /// Create and start an engine.
    ///
    /// - Parameter networkDirectory: A directory that already contains the
    ///   required `nn-*.nnue` networks (see ``StockfishNetworks/required``).
    ///   The bridge passes this to Stockfish as its binary directory so the
    ///   engine resolves the nets from here.
    /// - Parameter concurrency: ``Concurrency/exclusive`` (the default) keeps
    ///   the one-engine-per-process contract; ``Concurrency/independent``
    ///   creates a searcher that runs alongside any others.
    /// - Parameter networkVerification: ``StockfishNetworkVerification/full``
    ///   (the default) hashes the nets; ``StockfishNetworkVerification/trustedSignedBundle``
    ///   checks only presence and byte size and is ONLY for nets inside a
    ///   code-signed app bundle. ``startupTimings`` reflects the skipped hash.
    ///
    /// - Returns: `nil` if the bridge could not start the engine (e.g. its
    ///   engine thread could not be created under resource exhaustion).
    public init?(
        networkDirectory: URL,
        concurrency: Concurrency = .exclusive,
        networkVerification: StockfishNetworkVerification = .full
    ) {
        var continuation: AsyncStream<String>.Continuation!
        self._output = AsyncStream(bufferingPolicy: .unbounded) { cont in
            continuation = cont
        }
        self.sink = OutputSink(continuation)

        // C1 — pre-flight the NNUE nets before creating the engine. A missing or
        // corrupt net would let `sf_create` succeed and `uci`/`isready` both
        // report success, then the engine would call `exit(EXIT_FAILURE)` inside
        // `verify_networks()` on the first `go`/`ucinewgame` — an UNCATCHABLE host
        // process kill. Fail the initializer instead so the caller gets a nil it
        // can handle (e.g. re-provision the net via StockfishNetworkLoader).
        let verificationStart = DispatchTime.now().uptimeNanoseconds
        guard StockfishNetworkLoader().requiredNetworksSatisfied(
            in: networkDirectory, verification: networkVerification
        ) else {
            continuation.finish()
            return nil
        }

        let bridgeStart = DispatchTime.now().uptimeNanoseconds
        let created = networkDirectory.path.withCString { path in
            switch concurrency {
            case .exclusive: sf_create(path)
            case .independent: sf_create_searcher(path)
            }
        }
        guard let ref = created else {
            // No engine was created, so finish the (empty) stream.
            continuation.finish()
            return nil
        }
        let bridgeEnd = DispatchTime.now().uptimeNanoseconds
        self.startupTimings = StartupTimings(
            networkVerificationSeconds: Double(bridgeStart - verificationStart) / 1_000_000_000,
            bridgeCreationSeconds: Double(bridgeEnd - bridgeStart) / 1_000_000_000
        )
        self.engine = ref

        // The callback gets the sink, never `self`: see `OutputSink`. The sink
        // outlives the callbacks, because this engine owns it and `deinit`
        // joins the engine's threads before the engine's properties go.
        let context = Unmanaged.passUnretained(sink).toOpaque()
        sf_set_output_callback(engine, { linePtr, ctx in
            guard let linePtr, let ctx else { return }
            let line = String(cString: linePtr)
            Unmanaged<OutputSink>.fromOpaque(ctx).takeUnretainedValue().continuation.yield(line)
        }, context)
    }

    deinit {
        shutdown()
    }

    /// Explicitly destroy the engine: sends the bridge teardown (`quit`),
    /// joins the engine thread, frees the bridge, and finishes
    /// ``output``. Idempotent — safe to call more than once, and `deinit`
    /// falls through to it. Prefer calling this yourself from a background
    /// context: it JOINS threads (can take a moment while a search winds
    /// down), and relying on `deinit` means the join runs on whichever
    /// thread drops the last reference — often the main actor.
    public func shutdown() {
        teardownLock.lock()
        defer { teardownLock.unlock() }
        guard !isShutdown else { return }
        isShutdown = true
        // sf_destroy sends "quit", joins the engine thread, frees the
        // bridge, and (for an exclusive engine) releases the process-wide
        // gate. After it returns no further callbacks can fire.
        sf_destroy(engine)
        sink.continuation.finish()
    }

    /// Wait until no exclusive engine is live in this process (the gate
    /// ``Concurrency/exclusive`` creation blocks on is free). Independent
    /// engines do not hold it. Returns `true` if the gate freed within
    /// `timeout` seconds, `false` on timeout, and immediately when nothing is
    /// live. For tests that run engine lifecycles back to back, so one
    /// engine's teardown latency does not eat the next test's ready timeout.
    /// Blocks the calling thread; call it off the main actor.
    public static func waitUntilIdle(timeout: TimeInterval) -> Bool {
        let milliseconds = max(0, min(timeout * 1000, Double(Int32.max)))
        return sf_wait_idle(Int32(milliseconds))
    }

    /// Send a raw UCI command (no trailing newline needed).
    /// A no-op after ``shutdown()`` — the C call happens under the teardown
    /// lock so it can never target a freed engine.
    public func send(_ command: String) {
        teardownLock.lock()
        defer { teardownLock.unlock() }
        guard !isShutdown else { return }
        command.withCString { sf_send_command(engine, $0) }
    }

    // MARK: - Convenience

    /// Send `uci`. The engine replies with its `id`/`option` lines and `uciok`.
    public func uci() { send("uci") }

    /// Send `isready`. The engine replies `readyok` once it has finished any
    /// pending initialization.
    public func isReady() { send("isready") }

    /// Send `quit`, asking the engine's UCI loop to exit. Teardown also happens
    /// automatically in `deinit`; call this if you want to wind the engine
    /// down before the object is released.
    public func quit() { send("quit") }
}
