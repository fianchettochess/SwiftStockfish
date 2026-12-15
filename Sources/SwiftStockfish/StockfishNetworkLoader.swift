//
//  StockfishNetworkLoader.swift
//  SwiftStockfish
//
//  A version-aware NNUE network manager. Its one job: make a directory contain
//  EXACTLY the networks the current engine requires — keeping valid ones,
//  (re)downloading missing/corrupt ones, and pruning leftovers from a previous
//  Stockfish version. This is what makes a 18 → 18.1 upgrade a clean, automatic
//  swap rather than a manual file-juggling chore.
//
//  Run this BEFORE creating a `StockfishEngine`: Stockfish exits the host
//  process on a missing/invalid net, so the directory must be correct first.
//
//  INTENTIONAL MIRROR of SwiftReckless's RecklessNetworkLoader.swift: the two
//  packages must stay dependency-free of each other, so the download box, the
//  injected Transport seam (urlSessionTransport + the downloadToTemp staging
//  policy), and the pruning sweep are maintained as deliberate twins. CHANGE
//  THEM TOGETHER — a hardening fix landed in one loader must be ported to the
//  other in the same session (this rule exists because the two copies drifted
//  once already). Intentional differences: Stockfish manages a manifest of
//  several `nn-<12hex>.nnue` nets verified against pinned full SHA-256 values
//  (custom manifests may omit the full digest and use the filename prefix) with
//  a fishtest→GitHub source fallback; Reckless manages one
//  `v<NN>-<8hex>.nnue` net verified against a pinned *full* SHA-256 from a
//  single URL, so its
//  LoaderError carries download context Stockfish expresses via
//  allSourcesFailed, and its Progress has no `file` field (one net — nothing
//  to disambiguate).
//

import Foundation
// On Linux, URLSession lives in the FoundationNetworking module (split out of
// swift-corelibs-foundation); on Apple it is part of Foundation. The plain
// `import Foundation` above is enough on Apple — this only adds the networking
// half where it is a separate module.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
// SHA-256 for network verification. Apple ships CryptoKit; non-Apple platforms
// use the vendored streaming SHA256 (SHA256.swift, FIPS 180-4), which exposes
// the identical `SHA256()` / `update(data:)` / `finalize()` API, so the call
// sites below are source-identical on every platform and no external crypto
// dependency is needed.
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The SHA-256 implementation used to verify NNUE nets. Apple platforms get
/// CryptoKit's hardware-accelerated hasher; everywhere else falls back to the
/// vendored FIPS 180-4 implementation. This alias is deliberate and explicit:
/// naming the vendored type `SHA256` instead would shadow `CryptoKit.SHA256`
/// here without any diagnostic.
#if canImport(CryptoKit)
typealias NetworkHasher = CryptoKit.SHA256
#else
typealias NetworkHasher = VendoredSHA256
#endif

/// Cancellation bridge for the callback-based URLSession API. Parent-task
/// cancellation can race task creation, so the state and task reference share
/// one lock. Deliberate twin of SwiftReckless's RecklessDownloadTaskBox —
/// change them together (see the mirror note in the file header).
private final class StockfishDownloadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancellationRequested = false

    func installAndResume(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancellationRequested
        lock.unlock()

        task.resume()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }
}

/// Ensures a directory holds exactly the NNUE networks the engine requires.
///
/// ```swift
/// let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
/// let dir = support.appendingPathComponent("stockfish-nets")
/// try await StockfishNetworkLoader().ensure(in: dir) { p in
///     print("\(p.file): \(p.bytesDownloaded)/\(p.totalBytes)")
/// }
/// guard let engine = StockfishEngine(networkDirectory: dir) else { return }
/// ```
public struct StockfishNetworkLoader: Sendable {

    /// A download endpoint for a network file.
    public enum Source: Sendable, CaseIterable {
        /// The Stockfish fishtest API: `https://tests.stockfishchess.org/api/nn/<filename>`.
        case fishtest
        /// The official networks repo:
        /// `https://media.githubusercontent.com/media/official-stockfish/networks/master/<filename>`.
        ///
        /// MEDIA, NOT RAW. That repository stores its nets in Git LFS, and
        /// `raw.githubusercontent.com` serves an LFS *pointer* for them — 133
        /// bytes of `version https://git-lfs.github.com/spec/v1` text, with
        /// HTTP 200. Measured against both the sf_19 net and sf_18's big net;
        /// only sf_18's 3.5 MB small net was under the LFS threshold and came
        /// through whole, which is why this went unnoticed. The SHA-256 pin
        /// rejected the pointer, so the failure was safe — but it meant the
        /// fallback could not actually deliver the net that matters, and a
        /// fallback that cannot fire is not a fallback. `media.…/media/`
        /// resolves the LFS object and serves the real bytes.
        case githubNetworks

        /// The default try-order: fishtest first, GitHub as fallback.
        static let preferenceOrder: [Source] = [.fishtest, .githubNetworks]

        func url(for filename: String) -> URL {
            switch self {
            case .fishtest:
                return URL(string: "https://tests.stockfishchess.org/api/nn/\(filename)")!
            case .githubNetworks:
                return URL(string: "https://media.githubusercontent.com/media/official-stockfish/networks/master/\(filename)")!
            }
        }
    }

    /// Progress for a single in-flight download.
    ///
    /// `totalBytes` is `-1` (`unknownTotalBytes`) when the server does not send
    /// a `Content-Length` (or `Content-Length` is unavailable for the redirect).
    public struct Progress: Sendable {
        public let file: String
        public let bytesDownloaded: Int64
        public let totalBytes: Int64

        /// Sentinel for an unknown total size.
        public static let unknownTotalBytes: Int64 = -1

        /// Fraction in `0...1`, or `nil` when the total is unknown.
        public var fractionCompleted: Double? {
            guard totalBytes > 0 else { return nil }
            return min(1.0, Double(bytesDownloaded) / Double(totalBytes))
        }
    }

    public enum LoaderError: Error, Sendable {
        /// A network's SHA-256 metadata or downloaded bytes did not match the
        /// digest encoded by its filename, or the manifest repeats a filename.
        /// Associated value: the filename.
        case checksumMismatch(String)
        /// Every source failed for a file. Associated value: the filename.
        case allSourcesFailed(String)
        /// A network's filename does not follow Stockfish's `nn-<hex>.nnue`
        /// scheme, so it cannot be verified. Associated value: the filename.
        case invalidNetworkName(String)
        /// A filesystem operation failed. Associated value: a description.
        case fileSystem(String)
    }

    /// How bytes get from a source URL into the staging file. The transport
    /// must write the full payload to `stagingURL` and return the transfer's
    /// `URLResponse`; the caller owns the HTTP-status policy, verification,
    /// and install. On task cancellation it must throw `CancellationError`
    /// (the production URLSession transport maps NSURLErrorCancelled through
    /// its task box; see `urlSessionTransport`).
    ///
    /// This is the loader's testability seam: tests inject an in-process
    /// transport so download/cancellation paths run hermetically on EVERY
    /// platform. The previous seam injected a `URLSession` whose configuration
    /// routed through a stub `URLProtocol`, but swift-corelibs-foundation does
    /// not reliably honor custom `URLProtocol` subclasses for download tasks
    /// (the stub's served bytes never materialize as a downloaded file), so
    /// those tests could not run hermetically on Linux.
    typealias Transport = @Sendable (_ url: URL, _ stagingURL: URL) async throws -> URLResponse

    /// The networks this loader will ensure are present. Defaults to the
    /// engine's manifest, ``StockfishNetworks/required``.
    public let networks: [StockfishNetworks.Network]

    private let transport: Transport

    public init(networks: [StockfishNetworks.Network] = StockfishNetworks.required) {
        self.init(
            networks: networks,
            transport: Self.urlSessionTransport(URLSession(configuration: .ephemeral))
        )
    }

    /// Testability seam: inject the transport that stages downloaded bytes so
    /// the download/cancellation paths can be exercised hermetically (see
    /// ``Transport``). Production callers use the public initializer, which
    /// installs the real URLSession transport.
    init(networks: [StockfishNetworks.Network], transport: @escaping Transport) {
        self.networks = networks
        self.transport = transport
    }

    /// Make `directory` contain EXACTLY the required networks.
    ///
    /// Steps, in order:
    ///   1. Ensure `directory` exists.
    ///   2. PRUNE: delete any `nn-*.nnue` in `directory` that is not in the
    ///      required set (leftovers from a previous Stockfish version), and
    ///      any orphaned `.nn-*.nnue.<UUID>.part` download staging file left
    ///      by a crashed/killed earlier run.
    ///   3. For each required net: keep it if present AND it passes SHA
    ///      verification; otherwise download it (trying fishtest, then GitHub),
    ///      verify it, and move it atomically into place.
    ///
    /// A present, valid net is never re-downloaded (idempotent). Downloads go
    /// to a temp file that is verified before replacing the destination, so a
    /// failed/aborted download never leaves a corrupt net behind.
    /// Cancelling the calling task cancels the active URLSession transfer and
    /// throws `CancellationError`; cancellation never advances to a fallback
    /// source.
    ///
    /// - Parameters:
    ///   - directory: Where the nets should live.
    ///   - progress: Optional per-byte progress callback, invoked on downloads
    ///     only. May be called from a background task.
    public func ensure(
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default

        // Validate the ENTIRE caller-supplied manifest before creating,
        // pruning, hashing, or downloading anything. In particular, an invalid
        // later entry must not allow earlier entries to mutate the directory
        // before the configuration error is reported.
        try Task.checkCancellation()
        try validateManifest()

        // 1. Ensure the directory exists.
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LoaderError.fileSystem("could not create \(directory.path): \(error.localizedDescription)")
        }
        try Task.checkCancellation()

        let requiredNames = Set(networks.map(\.filename))

        // 2. Prune any nn-*.nnue that isn't required.
        try pruneStaleNetworks(in: directory, keeping: requiredNames, fm: fm)
        try Task.checkCancellation()

        // 3. Ensure each required net.
        for network in networks {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(network.filename)

            // Keep it if present and valid.
            if fm.fileExists(atPath: destination.path),
               (try? verify(fileAt: destination, matches: network)) == true {
                try Task.checkCancellation()
                continue
            }
            // Remove an invalid/partial existing file before re-fetching.
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }

            try await download(network, to: destination, in: directory, progress: progress, fm: fm)
        }
    }

    // MARK: - Pruning

    /// Deliberate twin of RecklessNetworkLoader.pruneStaleFiles — change them
    /// together (see the mirror note in the file header).
    private func pruneStaleNetworks(
        in directory: URL,
        keeping requiredNames: Set<String>,
        fm: FileManager
    ) throws {
        let contents: [URL]
        do {
            // No `.skipsHiddenFiles`: the download staging files this pruner
            // must reclaim are dot-prefixed (hidden) by design — see below.
            contents = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
        } catch {
            // A directory we just created should be enumerable; treat a failure
            // here as fatal so we don't silently skip pruning.
            throw LoaderError.fileSystem("could not enumerate \(directory.path): \(error.localizedDescription)")
        }

        for url in contents {
            let name = url.lastPathComponent

            // Orphaned download staging files: downloadToTemp stages in-flight
            // bytes at `.nn-<hex>.nnue.<UUID>.part`; in-process cleanup is a
            // `defer` in download(), so a crash/kill during the verify/install
            // window (which includes SHA-256 hashing the ~100 MB big net)
            // orphans the file forever — ~100 MB leaked per crash. Any `.part`
            // present NOW is from a dead run: live staging files exist only
            // during a download, and downloads start strictly after this prune
            // within the same `ensure` call (concurrent `ensure` calls on one
            // directory are not supported). The three-piece match is exact to
            // the staging scheme so no unrelated hidden file is ever touched.
            if name.hasPrefix(".nn-"), name.contains(".nnue."), name.hasSuffix(".part") {
                try? fm.removeItem(at: url)
                continue
            }

            guard name.hasPrefix("nn-"), name.hasSuffix(".nnue") else { continue }
            if !requiredNames.contains(name) {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Downloading

    private func download(
        _ network: StockfishNetworks.Network,
        to destination: URL,
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)?,
        fm: FileManager
    ) async throws {
        var lastError: Error?

        for source in Source.preferenceOrder {
            do {
                let tempURL = try await downloadToTemp(
                    network, from: source, in: directory, progress: progress
                )
                defer { try? fm.removeItem(at: tempURL) }
                try Task.checkCancellation()

                // Verify before moving into place.
                guard try verify(fileAt: tempURL, matches: network) else {
                    lastError = LoaderError.checksumMismatch(network.filename)
                    continue  // try the next source
                }
                try Task.checkCancellation()

                // Atomic-ish move into place (replace if a stale file lingers).
                if fm.fileExists(atPath: destination.path) {
                    try? fm.removeItem(at: destination)
                }
                do {
                    try fm.moveItem(at: tempURL, to: destination)
                } catch {
                    throw LoaderError.fileSystem(
                        "could not install \(network.filename): \(error.localizedDescription)"
                    )
                }
                return  // success
            } catch is CancellationError {
                // Cancellation is a caller decision, not a source failure. Do
                // not silently start the fallback URL after the task is gone.
                throw CancellationError()
            } catch let error as LoaderError {
                // Filesystem errors during install are not source-specific; bail.
                throw error
            } catch {
                lastError = error
                continue  // network error — try the next source
            }
        }

        throw LoaderError.allSourcesFailed(
            "\(network.filename): \(lastError.map { String(describing: $0) } ?? "unknown")"
        )
    }

    /// Download `network` from `source` straight to a temp file in `directory`,
    /// then return its URL (caller verifies + installs). The transport stages
    /// the raw bytes; THIS layer owns the shared policy — staging-file naming,
    /// cancellation checks, the HTTP-status gate, cleanup on failure, and the
    /// coarse progress callback — so every transport (production URLSession or
    /// an injected test stub) gets identical semantics.
    private func downloadToTemp(
        _ network: StockfishNetworks.Network,
        from source: Source,
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)?
    ) async throws -> URL {
        let url = source.url(for: network.filename)

        // Our stable destination for the bytes: a hidden `.part` alongside the
        // final file so the later install move stays on one volume.
        let tempURL = directory.appendingPathComponent(
            ".\(network.filename).\(UUID().uuidString).part"
        )

        try Task.checkCancellation()

        let response: URLResponse
        do {
            response = try await transport(url, tempURL)
        } catch {
            // A failed transfer must never leak a staging file, whatever the
            // transport did before throwing.
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }

        // HTTP status gate: non-2xx is a source failure (same throw as before
        // the transport seam); drop any staged error body.
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(.badServerResponse)
        }

        // Coarse progress: without a URLSessionDownloadDelegate we can't
        // surface byte-by-byte counts, so report completion only.
        if let progress {
            let total = response.expectedContentLength > 0
                ? response.expectedContentLength
                : Progress.unknownTotalBytes
            progress(Progress(file: network.filename,
                              bytesDownloaded: max(total, 0),
                              totalBytes: total))
        }

        return tempURL
    }

    /// The production ``Transport``: URLSession's download-to-disk path — NOT
    /// the `bytes(from:)` async byte stream, which would iterate ~100M times
    /// for the 100 MB big net.
    ///
    /// Implemented with `URLSession.downloadTask(with:completionHandler:)`
    /// bridged through `withCheckedThrowingContinuation` so the floor stays at
    /// iOS 13 / macOS 10.15 (the async `download(from:)` is iOS 15 / macOS 12).
    ///
    /// CRITICAL temp-file lifetime: `downloadTask`'s completion handler is
    /// handed a URL in the system temp dir that the OS DELETES the instant the
    /// handler returns. So the handler must SYNCHRONOUSLY relocate that file to
    /// the caller's stable `stagingURL` BEFORE resuming the continuation —
    /// never hand back the OS temp URL, which would already be gone by the
    /// time the caller touches it.
    static func urlSessionTransport(_ session: URLSession) -> Transport {
        { url, stagingURL in
            let taskBox = StockfishDownloadTaskBox()
            return try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                    let task = session.downloadTask(with: url) { downloadedURL, response, error in
                        // Transport-level failure (no file produced). A cancel
                        // surfaces here as NSURLErrorCancelled; report it as
                        // CancellationError so the caller can tell a caller
                        // decision apart from a source failure.
                        if let error {
                            if taskBox.wasCancelled {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(throwing: error)
                            }
                            return
                        }
                        guard let downloadedURL, let response else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                            return
                        }

                        // RELOCATE NOW, synchronously, before this handler
                        // returns — the OS deletes `downloadedURL` as soon as
                        // we return. Move first (fast, same-volume); fall back
                        // to copy if the system temp dir is on a different
                        // volume than the staging directory.
                        let fm = FileManager.default
                        try? fm.removeItem(at: stagingURL)
                        do {
                            do {
                                try fm.moveItem(at: downloadedURL, to: stagingURL)
                            } catch {
                                try fm.copyItem(at: downloadedURL, to: stagingURL)
                            }
                        } catch {
                            continuation.resume(throwing: LoaderError.fileSystem(
                                "could not stage download for \(url.lastPathComponent): \(error.localizedDescription)"
                            ))
                            return
                        }

                        continuation.resume(returning: response)
                    }
                    taskBox.installAndResume(task)
                }
            }, onCancel: {
                taskBox.cancel()
            })
        }
    }

/// Process-wide memo of nets that have already passed full-digest verification.
///
/// `StockfishEngine.init` pre-flights the required nets on EVERY creation, and
/// the big net is ~109 MB. Without this memo each engine creation re-reads and
/// re-hashes ~112 MB: ~0.5 s with CryptoKit, and 14 s (release) to 153 s
/// (debug) with the vendored hasher on platforms that have no CryptoKit.
///
/// The key includes size and modification date, so changes to either cause a
/// fresh verification. Only successful verifications are recorded -- a mismatch
/// is cheap to re-detect and must never be sticky.
final class VerifiedNetworkCache: @unchecked Sendable {
    static let shared = VerifiedNetworkCache()

    private let lock = NSLock()
    private var verified = Set<String>()
    private let hash: @Sendable (URL, String, String) -> Bool

    init(hash: @escaping @Sendable (URL, String, String) -> Bool = VerifiedNetworkCache.fileMatches) {
        self.hash = hash
    }

    func fileMatches(_ url: URL, expectedFull: String, expectedPrefix: String) -> Bool {
        let expected = expectedFull.isEmpty ? expectedPrefix : expectedFull
        let identity = Self.identity(for: url, expecting: expected)
        if let identity, isVerified(identity) { return true }
        let matched = hash(url, expectedFull, expectedPrefix)
        // Do not attach a match to an identity that changed during the read.
        if matched, let identity, Self.identity(for: url, expecting: expected) == identity {
            record(identity)
        }
        return matched
    }

    static func fileMatches(_ url: URL, _ expectedFull: String, _ expectedPrefix: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        // `closeFile()` / `readData(ofLength:)` are the classic (non-throwing)
        // FileHandle APIs available since iOS 13.0 / macOS 10.15.0. Their
        // throwing replacements `close()` / `read(upToCount:)` are 10.15.4-only,
        // which is above this package's 10.15.0 floor.
        defer { handle.closeFile() }

        var hasher = NetworkHasher()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return expectedFull.isEmpty ? hex.hasPrefix(expectedPrefix) : hex == expectedFull
    }

    /// Metadata identity and expected digest. Same-size rewrites with a restored
    /// modification date cannot be detected by this key. A failed stat forces
    /// the slow path.
    static func identity(for url: URL, expecting digest: String) -> String? {
        guard let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value
        else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?
            .timeIntervalSinceReferenceDate ?? .nan
        return "\(url.path)|\(size)|\(modified)|\(digest)"
    }

    func isVerified(_ identity: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return verified.contains(identity)
    }

    func record(_ identity: String) {
        lock.lock()
        defer { lock.unlock() }
        verified.insert(identity)
    }
}

    // MARK: - Verification


    /// Validate caller-supplied manifest data before using its filename to
    /// construct a filesystem path or source URL.
    private func validateManifestEntry(_ network: StockfishNetworks.Network) throws {
        guard !network.shaPrefix.isEmpty else {
            throw LoaderError.invalidNetworkName(network.filename)
        }
        guard network.hasValidSHA256 else {
            // Keep the established public error surface: adding a new enum
            // case would break downstream exhaustive switches in a patch
            // release. This is a checksum-manifest mismatch, detected before
            // any filesystem mutation.
            throw LoaderError.checksumMismatch(network.filename)
        }
    }

    /// Validate the manifest as a whole. A filename can name only one required
    /// file, so duplicates are configuration errors even when their digests are
    /// identical. Reject them before any filesystem mutation; otherwise two
    /// conflicting entries can overwrite one another and leave `ensure` claiming
    /// success for a manifest that cannot be satisfied simultaneously.
    private func validateManifest() throws {
        var filenames = Set<String>()
        for network in networks {
            try validateManifestEntry(network)
            guard filenames.insert(network.filename).inserted else {
                // Preserve the established public error enum: duplicate
                // requirements are inconsistent checksum metadata for one path.
                throw LoaderError.checksumMismatch(network.filename)
            }
        }
    }

    /// Compute the file's SHA-256, hex-encode it, take the first 12 chars, and
    /// compare against the filename's encoded prefix. This is the same check
    /// Stockfish itself performs on its nets.
    private func verify(fileAt url: URL, matches network: StockfishNetworks.Network) throws -> Bool {
        try validateManifestEntry(network)

        return VerifiedNetworkCache.shared.fileMatches(
            url, expectedFull: network.sha256, expectedPrefix: network.shaPrefix
        )
    }

    /// A non-downloading pre-flight: `true` iff every required network is present
    /// in `directory` AND passes SHA verification.
    ///
    /// `StockfishEngine.init?` calls this before creating the engine. Without it,
    /// a missing or corrupt net lets `sf_create` succeed and `uci`/`isready` both
    /// report success, then the engine calls `exit(EXIT_FAILURE)` inside
    /// `verify_networks()` on the first `go` / `ucinewgame` — terminating the host
    /// process with no Swift error to catch. This converts that into a clean nil.
    ///
    /// - Parameter verification: ``StockfishNetworkVerification/full`` (the
    ///   default) hashes every net. ``StockfishNetworkVerification/trustedSignedBundle``
    ///   checks only presence and expected byte size; use it ONLY for nets
    ///   inside a code-signed app bundle. A symlinked or non-regular net fails
    ///   closed.
    public func requiredNetworksSatisfied(
        in directory: URL,
        verification: StockfishNetworkVerification = .full
    ) -> Bool {
        do {
            try validateManifest()
        } catch {
            return false
        }
        for network in networks {
            let url = directory.appendingPathComponent(network.filename)
            if verification == .trustedSignedBundle, let expected = network.byteCount {
                guard Self.fileSize(at: url) == expected else { return false }
                continue
            }
            guard (try? verify(fileAt: url, matches: network)) == true else {
                return false
            }
        }
        return true
    }

    /// Size in bytes of a regular file, or `nil` when absent, unreadable, a
    /// symlink (not followed) or any other non-regular file.
    private static func fileSize(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue
        else { return nil }
        return size
    }
}

/// How strictly ``StockfishEngine`` checks the NNUE nets before creating the engine.
public enum StockfishNetworkVerification: Sendable, Equatable {
    /// Hash every required net (SHA-256) against its pinned digest, using the
    /// in-process memo for nets already verified. The right choice for nets
    /// that were downloaded or live anywhere writable.
    case full
    /// Check only that each required net is present and has its expected byte
    /// size (``StockfishNetworks/Network/byteCount``); no SHA-256. Use this
    /// ONLY for nets inside a code-signed app bundle, where the code signature
    /// already guarantees the contents. A net without a known byte count is
    /// still fully verified. A net that is a symlink (never followed) or not a
    /// regular file fails closed: the check reports it unsatisfied.
    case trustedSignedBundle
}
