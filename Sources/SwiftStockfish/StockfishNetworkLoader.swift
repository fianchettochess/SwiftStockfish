//
//  StockfishNetworkLoader.swift
//  SwiftStockfish
//
//  The Stockfish NNUE manifest check: does a directory hold every net the
//  engine requires, each with its pinned digest (or, for a signed bundle, its
//  pinned size)? `StockfishEngine` runs this before it creates the engine,
//  because Stockfish exits the host process on a missing or invalid net.
//
//  This module never touches the network. Downloading lives in the opt-in
//  `SwiftStockfishNetworkDownload` product, which adds
//  `StockfishNetworkLoader.ensure(in:progress:)`. Apps that bundle their nets,
//  or supply them some other way, link only this module.
//
//  What is Stockfish-specific, as data, against the engine-neutral twins
//  (StockfishNetworkVerification.swift here, StockfishNetworkDownload.swift in
//  the download module; see Tools/check-engine-twins.py):
//    * a MANIFEST of several `nn-<12hex>.nnue` nets (``StockfishNetworks``),
//      each pinned by full SHA-256 and byte size; a custom manifest may omit
//      the full digest and fall back to the filename's 12-hex prefix;
//    * TWO download sources per net, fishtest then GitHub (``Source``);
//    * a public error enum that reports a source failure as
//      ``LoaderError/allSourcesFailed(_:)`` and a bad manifest entry as
//      ``LoaderError/invalidNetworkName(_:)``;
//    * ``Progress`` names the file it reports on (there are several).
//

import Foundation

/// Checks that a directory holds exactly the NNUE networks the engine requires.
///
/// ```swift
/// let nets = Bundle.main.resourceURL!.appendingPathComponent("nets")
/// guard StockfishNetworkLoader().requiredNetworksSatisfied(in: nets),
///       let engine = StockfishEngine(networkDirectory: nets) else { return }
/// ```
///
/// To download the nets at runtime instead of bundling them, add the
/// `SwiftStockfishNetworkDownload` product and call
/// `StockfishNetworkLoader.ensure(in:progress:)`.
public struct StockfishNetworkLoader: Sendable {

    /// A download endpoint for a network file. Used by the
    /// `SwiftStockfishNetworkDownload` module; listed here so the manifest
    /// and its sources are pinned in one place.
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
        package static let preferenceOrder: [Source] = [.fishtest, .githubNetworks]

        package func url(for filename: String) -> URL {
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

        package init(file: String, bytesDownloaded: Int64, totalBytes: Int64) {
            self.file = file
            self.bytesDownloaded = bytesDownloaded
            self.totalBytes = totalBytes
        }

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
        /// Every source failed for a file. Associated value: the filename and
        /// the last source's failure.
        case allSourcesFailed(String)
        /// A network's filename does not follow Stockfish's `nn-<hex>.nnue`
        /// scheme, so it cannot be verified. Associated value: the filename.
        case invalidNetworkName(String)
        /// A filesystem operation failed. Associated value: a description.
        case fileSystem(String)
    }

    /// The networks this loader checks (and the download module ensures).
    /// Defaults to the engine's manifest, ``StockfishNetworks/required``.
    public let networks: [StockfishNetworks.Network]

    /// Which files have already matched, so a preflight need not rehash them.
    /// Always the process-wide memo in production; tests inject their own to
    /// count hashes without seeing other tests' work.
    package let memo: StockfishVerifiedNetworkMemo

    public init(networks: [StockfishNetworks.Network] = StockfishNetworks.required) {
        self.init(networks: networks, memo: .shared)
    }

    /// Testability seam: check against an injected memo.
    package init(networks: [StockfishNetworks.Network], memo: StockfishVerifiedNetworkMemo) {
        self.networks = networks
        self.memo = memo
    }

    // MARK: - Manifest validation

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
    package func validateManifest() throws {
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

    // MARK: - Preflight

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
        return networks.allSatisfy { network in
            memo.satisfied(
                directory.appendingPathComponent(network.filename),
                digest: network.digest,
                byteCount: network.byteCount,
                verification: verification
            )
        }
    }
}

extension StockfishNetworks.Network {
    /// What this net's bytes must hash to: the pinned full SHA-256, or the
    /// filename's 12-hex prefix when a custom manifest pins none.
    package var digest: StockfishNetworkDigest {
        StockfishNetworkDigest(full: sha256, prefix: shaPrefix)
    }
}
