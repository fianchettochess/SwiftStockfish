//
//  StockfishNetworkLoader+Download.swift
//  SwiftStockfishNetworkDownload
//
//  The opt-in runtime download of Stockfish's NNUE nets. Add the
//  `SwiftStockfishNetworkDownload` product and import this module to get
//  `StockfishNetworkLoader.ensure(in:progress:)`; the engine module itself
//  never touches the network.
//
//  The Stockfish data handed to the engine-neutral provisioner
//  (StockfishNetworkDownload.swift, an engine twin): the manifest's nets with
//  their pinned digests, both sources in preference order, the `nn-` name
//  shape for pruning, and the mapping onto ``StockfishNetworkLoader/LoaderError``.
//

import Foundation
import SwiftStockfish

extension StockfishNetworkLoader {

    /// Make `directory` contain EXACTLY the required networks.
    ///
    /// Steps, in order:
    ///   1. Validate the whole manifest, before touching the filesystem.
    ///   2. Ensure `directory` exists.
    ///   3. PRUNE: delete any `nn-*.nnue` in `directory` that is not in the
    ///      required set (leftovers from a previous Stockfish version), and
    ///      any orphaned `.nn-*.nnue.<UUID>.part` download staging file left
    ///      by a crashed or killed earlier run.
    ///   4. For each required net: keep it if present AND it passes SHA
    ///      verification; otherwise download it (trying fishtest, then GitHub),
    ///      verify it, and move it atomically into place.
    ///
    /// A present, valid net is never re-downloaded (idempotent). Downloads go
    /// to a staging file that is verified before replacing the destination, so
    /// a failed or aborted download never leaves a corrupt net behind. A net
    /// this call installs is remembered as verified, so the `StockfishEngine`
    /// created next does not hash it again. Cancelling the calling task
    /// cancels the active transfer and throws `CancellationError`;
    /// cancellation never advances to a fallback source.
    ///
    /// Run this BEFORE creating a `StockfishEngine`: Stockfish exits the host
    /// process on a missing or invalid net.
    ///
    /// - Parameters:
    ///   - directory: Where the nets should live.
    ///   - progress: Optional progress callback, invoked once per completed
    ///     download. May be called from a background task.
    public func ensure(
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws {
        try await ensure(in: directory, progress: progress, transport: StockfishURLSessionTransport.shared)
    }

    /// Testability seam: the same, over an injected transport.
    func ensure(
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)?,
        transport: @escaping StockfishNetworkTransport
    ) async throws {
        // Validate the ENTIRE caller-supplied manifest before creating,
        // pruning, hashing, or downloading anything: an invalid later entry
        // must not let earlier entries mutate the directory first.
        try Task.checkCancellation()
        try validateManifest()

        let provisioner = StockfishNetworkProvisioner(
            netPrefix: "nn-",
            items: networks.map { network in
                StockfishNetworkDownloadItem(
                    filename: network.filename,
                    digest: network.digest,
                    sources: Source.preferenceOrder.map { $0.url(for: network.filename) }
                )
            },
            transport: transport,
            memo: memo
        )
        var report: (@Sendable (String, Int64, Int64) -> Void)?
        if let progress {
            report = { file, bytes, total in
                progress(Progress(file: file, bytesDownloaded: bytes, totalBytes: total))
            }
        }
        do {
            try await provisioner.ensure(in: directory, progress: report)
        } catch let error as StockfishNetworkDownloadError {
            switch error {
            case .fileSystem(let message):
                throw LoaderError.fileSystem(message)
            case .allSourcesFailed(let filename, let last):
                throw LoaderError.allSourcesFailed("\(filename): \(last)")
            }
        }
    }
}
