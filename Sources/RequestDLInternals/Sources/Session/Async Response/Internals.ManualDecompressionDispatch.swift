//
// See LICENSE for this package's licensing information.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

extension Internals {

    /// Whether `Internals.AsyncResponse` needs to decode the response body itself, resolved once
    /// per request by whichever `RequestExecutingClient` conformance built it: each transport
    /// has its own reason to land on `.skip` or `.dispatch`, but what happens with the answer
    /// (matching `Content-Encoding`, wrapping the byte stream) is the same either way, so it
    /// lives here, once, rather than duplicated per executor.
    ///
    /// - Important: `.skip` covers two different reasons that both resolve to "leave the bytes
    /// alone": decompression is `.disabled`, or every configured algorithm is one the transport
    /// already decoded natively.
    ///
    /// The second case matters specifically for `.urlSession`: CFNetwork decodes gzip/deflate/br
    /// transparently but does *not* strip `Content-Encoding` from the headers it hands back
    /// (confirmed empirically), so this can never be reduced to "dispatch whenever the header is
    /// present" without risking a second, corrupting decode pass over already-decoded bytes.
    ///
    /// For the same reason `.urlSession` never dispatches a list that has a native algorithm in
    /// it: it dispatches only the custom ones (`Internals.Decompression.urlSessionManualAlgorithms`),
    /// and announces only those, so a native encoding that arrives anyway is an unsolicited one
    /// that fails as unsupported, whether or not CFNetwork already decoded it.
    ///
    /// A custom algorithm that declares a name CFNetwork decodes (`br`, from an app that wants
    /// it under `.nio`) is announced, so it is the one case of a native encoding that is asked
    /// for. CFNetwork decodes it all the same and keeps the header, so it goes in
    /// `nativelyDecoded` (`Internals.Decompression.urlSessionAnnouncedNativeEncodings`) and is
    /// passed through, instead of being decoded a second time.
    package enum ManualDecompressionDispatch: Sendable {
        case skip

        /// The list names only algorithms the transport decodes by itself, so there is nothing of
        /// this package's own to run, and the body is handed over as the transport left it.
        ///
        /// What is still checked is that nothing is left encoded without saying so: a response
        /// that names more layers than the transport takes off (`gzip, gzip`), or a `gzip` behind
        /// an `identity`, would reach the caller as a success that is still compressed, and
        /// fails as ``Internals/UnsupportedContentEncodingError`` instead. A single encoding that
        /// no transport decodes (`br` on `.nio`, `zstd`) is passed through as it is: the header
        /// says what the bytes are, which is what a caller that set its own `Accept-Encoding`
        /// relies on.
        ///
        /// - Parameter nativelyDecoded: As in ``dispatch(algorithms:nativelyDecoded:)``.
        case nativeOnly(nativelyDecoded: Set<String>)

        /// - Parameter nativelyDecoded: Lowercased `Content-Encoding` values the transport has
        ///   *already* decoded before handing these bytes over, and which must therefore be
        ///   passed straight through rather than matched against `algorithms`.
        ///
        ///   Neither transport strips `Content-Encoding` after decoding natively, so the header
        ///   alone can't tell the two apart; this is the only thing that can. For `.nio`, the
        ///   mixed case, where `NIOHTTPResponseDecompressor` handles the gzip/deflate half of a
        ///   list while manual dispatch handles the rest. For `.urlSession`, which dispatches
        ///   only what it announces, the announced names CFNetwork decodes anyway (an app's own
        ///   `Decompressor` for `br`): empty for every other list.
        case dispatch(
            algorithms: [any Internals.DecompressionAlgorithm],
            nativelyDecoded: Set<String>
        )

        /// The common case: nothing was decoded on the way in, so every configured algorithm is
        /// this package's to apply.
        package static func dispatch(
            algorithms: [any Internals.DecompressionAlgorithm]
        ) -> Self {
            .dispatch(algorithms: algorithms, nativelyDecoded: [])
        }
    }

    /// Internals-layer counterpart to `RequestDL.UnsupportedContentEncodingError`, caught where
    /// the public `AsyncResponse` wrapper turns an `Internals.AsyncResponse` into its own public
    /// types, and rewrapped there, following the same split `ExecutorRequirementError` uses for
    /// `Internals.IncompatibleExecutorConfigurationError`.
    package struct UnsupportedContentEncodingError: Error, Sendable {
        package let value: String

        package init(value: String) {
            self.value = value
        }
    }
}

extension Internals.ManualDecompressionDispatch {

    /// The stream to actually read the response body from: `source` itself for `.skip`, or
    /// whenever `Content-Encoding` is absent or `identity`; otherwise a stream that decodes
    /// through whichever configured algorithm matches it.
    ///
    /// - Throws: `Internals.UnsupportedContentEncodingError` when `Content-Encoding` matches none
    /// of the dispatch algorithms. This is only reachable in `.dispatch`, meaning this package has
    /// already taken over decoding for this request, so a server sending something it wasn't
    /// asked for is a real, reportable mismatch rather than something to silently pass through.
    ///
    /// - Parameter readingMode: How the *decoded* body is cut. Wherever this decodes, `source` is
    /// expected to carry the wire bytes in whatever sizes they arrived (see
    /// `Internals.DownloadBuffer.passThrough()`), so this is where the body is chunked, once.
    /// Where it returns `source` itself, `source` has been cut by the reading mode already.
    package func resolvedStream(
        for head: Internals.ResponseHead,
        source: Internals.AsyncStream<Internals.Chunk>,
        readingMode: Internals.DownloadStep.ReadingMode
    ) throws -> Internals.AsyncStream<Internals.Chunk> {
        // Nothing to decode: a `HEAD` answered like its `GET`, a `204` or `304`, and an empty
        // body all name a `Content-Encoding` and carry nothing under it.
        guard !Self.isBodyless(head) else {
            return source
        }

        if case .nativeOnly = self {
            if let value = leftEncoded(for: head) {
                throw Internals.UnsupportedContentEncodingError(value: value)
            }

            return source
        }

        guard case .dispatch(let algorithms, _) = self else {
            return source
        }

        let encodings = remainingContentEncodings(for: head)

        guard let normalized = encodings.first else {
            return source
        }

        // Stacked encodings have to be undone in reverse order, and the second layer's algorithm
        // can't be known to match anything configured. Decoding only the outermost would return
        // bytes that are still compressed while claiming they aren't, so this reports the
        // mismatch instead, the same way an unrecognised single encoding already does.
        guard encodings.count == 1 else {
            throw Internals.UnsupportedContentEncodingError(value: encodings.joined(separator: ", "))
        }

        guard
            let algorithm = algorithms.first(where: {
                $0.contentEncodingValue.lowercased() == normalized
            })
        else {
            throw Internals.UnsupportedContentEncodingError(value: normalized)
        }

        return Internals.AsyncStream.decompressing(source, using: algorithm, readingMode: readingMode)
    }

    /// Whether reading this specific response's body will actually run this package's own
    /// decompression over the wire bytes, rather than passing them through unchanged.
    ///
    /// `.skip` never does (either decompression is disabled, or a transport already decoded the
    /// body natively before these bytes were observed). `.dispatch` only does when the response's
    /// own `Content-Encoding` names something beyond what's already natively decoded: an absent
    /// or `identity` header, or one `resolvedStream(for:source:)` will itself pass straight
    /// through, answers `false` here too, for the same reason.
    ///
    /// `Internals.CacheControl`'s write-side tee attaches at the wire-byte level, upstream of
    /// `resolvedStream(for:source:)`, so wherever this answers `true`, whatever the tee would
    /// capture is still compressed, not the plain bytes a cache replay (which never re-runs
    /// decompression) would need. Callers use this to skip caching such a response outright
    /// rather than silently persisting the still-compressed body as if it were already decoded.
    package func requiresManualDecoding(for head: Internals.ResponseHead) -> Bool {
        switch self {
        case .skip:
            return false

        case .nativeOnly:
            // Not decoded here, but not to be stored as a response that was: `resolvedStream`
            // fails it.
            return leftEncoded(for: head) != nil

        case .dispatch:
            return !remainingContentEncodings(for: head).isEmpty
        }
    }

    /// What `.nativeOnly` refuses: the encodings still named after the transport took off the
    /// first, joined as they were named, or `nil` when the response can go through.
    ///
    /// Several layers, or one the transport decodes by that name (a `gzip` it did not take off
    /// because it came second, `x-gzip` on `.nio`), cannot be passed on as plain bytes. One
    /// encoding no transport knows can.
    private func leftEncoded(for head: Internals.ResponseHead) -> String? {
        let remaining = remainingContentEncodings(for: head)

        guard let first = remaining.first else {
            return nil
        }

        guard remaining.count > 1 || Self.encodingsATransportDecodes.contains(first) else {
            return nil
        }

        return remaining.joined(separator: ", ")
    }

    /// The names under which a transport decodes a body when it is the first encoding.
    private static let encodingsATransportDecodes: Set<String> = ["gzip", "x-gzip", "deflate"]

    /// Whether `head` is the head of a response that has no body to decode, by the status (RFC 9110
    /// §6.4.1) or by a `Content-Length` of zero. A `HEAD` is the request's to say, and is not known
    /// here.
    private static func isBodyless(_ head: Internals.ResponseHead) -> Bool {
        switch head.status.code {
        case 100..<200, 204, 304:
            return true

        default:
            let lengths = head.headerValues(named: "Content-Length")
                .flatMap { $0.split(separator: ",") }
                .map { $0.trimming(where: \.isWhitespace) }

            return !lengths.isEmpty && lengths.allSatisfy { $0 == "0" }
        }
    }

    /// What is left to undo once the transport has done what it does: `Content-Encoding`, less
    /// `identity`, and less the first encoding when the transport decodes that one.
    ///
    /// The first, and only the first: the decompressor of `.nio` decides from the first token and
    /// decodes that one alone, so `identity, gzip` is not decoded at all, and the `gzip` there is
    /// still to be undone (by an algorithm that can, which there is none for it to be: it is
    /// reported as unsupported, and not handed over as if it were plain).
    private func remainingContentEncodings(for head: Internals.ResponseHead) -> [String] {
        var encodings = Self.contentEncodings(for: head)

        let nativelyDecoded: Set<String>

        switch self {
        case .skip:
            nativelyDecoded = []
        case .nativeOnly(let names), .dispatch(_, let names):
            nativelyDecoded = names
        }

        if let first = encodings.first, nativelyDecoded.contains(first) {
            encodings.removeFirst()
        }

        return encodings.filter { $0 != "identity" }
    }

    /// Every `Content-Encoding` field line, comma-split and joined into one list. RFC 9110 §5.2
    /// makes several field lines of the same name exactly equivalent to one comma-joined line, so
    /// a server is free to send either, and taking only `.first` of either shape means a body
    /// compressed twice is decoded once and handed back still compressed, with
    /// `Internals.CacheControl` storing those wrong bytes on the way past.
    ///
    /// `identity` is kept here, so the first of them is the one the transport saw first; it never
    /// changes what has to be undone, and is dropped where that is worked out.
    ///
    /// Trimming goes through the package's own `trimming(where:)`, not
    /// `trimmingCharacters(in: .whitespaces)`: that needs `Foundation.CharacterSet`, which this
    /// file has no import for. Same as `Internals.CacheControl.directives(_:)`.
    private static func contentEncodings(for head: Internals.ResponseHead) -> [String] {
        head
            .headerValues(named: "Content-Encoding")
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimming(where: \.isWhitespace).lowercased() }
            .filter { !$0.isEmpty }
    }
}

extension Internals.AsyncStream where Element == Internals.Chunk {

    /// Feeds every chunk `source` produces through a fresh decoder, cutting what comes back to
    /// `readingMode` (see `Internals.DownloadBuffer`), no further ahead of the returned stream's
    /// reader than `source`'s own flow control window allows (when it has one). `[UInt8]` decoding
    /// chunks may be empty, and empty chunks are simply not forwarded, since a `DecompressorStream`
    /// is explicitly allowed to buffer internally and emit nothing for a given call.
    ///
    /// `finish()` runs once `source` ends, flushing whatever the decoder is still holding before
    /// this stream itself closes, unless `source` had no bytes at all: there is nothing held.
    ///
    /// The reading mode applies to the decoded bytes, the ones the reader gets. Cutting the input
    /// as well, as happened when the wire bytes went through `Internals.DownloadBuffer` first, cost
    /// a read and a buffer per chunk of a few hundred bytes, and left the output with whatever
    /// sizes the decoder happened to emit, so a `.separator` never split a decoded body at all.
    ///
    /// - Important: The background task this spawns is otherwise unstructured and its handle
    /// discarded, so nothing would ever stop it if the caller inspected only the response head
    /// and discarded the returned stream unread, or abandoned it mid-read: the task would run to
    /// completion regardless, decoding and, under `.untilFirstIteration`'s "buffer until the
    /// first read" contract, buffering without bound a body nobody asked for. The returned stream
    /// carries a termination token for exactly this reason (see `Internals.AsyncStream
    /// .withTerminationToken(_:)`'s own doc comment), so releasing it unread (or abandoning it
    /// partway through) cancels this task instead.
    fileprivate static func decompressing(
        _ source: Internals.AsyncStream<Internals.Chunk>,
        using algorithm: any Internals.DecompressionAlgorithm,
        readingMode: Internals.DownloadStep.ReadingMode
    ) -> Internals.AsyncStream<Internals.Chunk> {
        // A `DownloadBuffer` rather than a bare stream: `output` is read exactly once, by the
        // single downstream consumer this decompressed stream is built for, which is what its
        // `.untilFirstIteration` stream is for (`.unbounded` retained every decoded chunk for the
        // life of the stream, so for a large compressed download, the `.brotli` fallback under
        // `.nio` or any custom `Decompressor`, the entire decompressed body stayed resident even
        // after being read), and it is the one place that already knows how to cut a body.
        //
        // Metered by a window of its own whenever `source` is. This task is `source`'s reader,
        // so it is what credits `source`'s window, and it reads as fast as it can decode: left
        // unmetered, it would drain a source that is holding the network back into an output
        // nobody is holding back at all, and the body would pile up here instead, decoded and
        // so larger. A window of its own, with the same watermarks, lets it stop pulling from
        // `source` until the real reader catches up, which is what lets that reader's pace
        // reach all the way back to the network.
        //
        // Counted in decoded bytes, not in `source`'s: a decoder can expand its input by orders
        // of magnitude, so a bound on the compressed backlog alone would bound very little.
        let flowControl = source.flowControlWindow.map {
            Internals.FlowControlWindow(highWatermark: $0.highWatermark, lowWatermark: $0.lowWatermark)
        }

        let output = Internals.DownloadBuffer(immediate: readingMode, flowControl: flowControl)

        // Captures this untouched `output`, not the token-carrying copy returned below, so this
        // task's own reference never keeps that token alive by itself. See
        // `Internals.AsyncStream.withTerminationToken(_:)`'s own "Important" note.
        let task = _Concurrency.Task {
            do {
                var stream = try algorithm()
                var hasInput = false

                // `source`'s own iterator (`SubjectAsyncIterator.next()`) already ends the
                // sequence once this task is cancelled, so no separate `Task.isCancelled` check
                // is needed here for the loop to actually stop.
                for try await chunk in source {
                    let data = chunk.data
                    hasInput = hasInput || !data.isEmpty
                    let decoded = try stream(decompressing: data)

                    if !decoded.isEmpty {
                        output.append(Internals.Chunk(decoded))
                    }

                    // Before pulling the next chunk, not before appending this one: what's
                    // already decoded has nowhere to go but `output`, and holding it here instead
                    // would only move the same bytes somewhere the window can't see them.
                    //
                    // Cancellation is this task's only way to learn nobody will ever read
                    // `output` (see the termination token below), and nothing else would credit
                    // the window then, so it releases the window rather than leaving this wait
                    // suspended for good. `output`'s own reader going away releases it too.
                    if let flowControl {
                        await withTaskCancellationHandler {
                            await flowControl.waitUntilWritable()
                        } onCancel: {
                            flowControl.release()
                        }
                    }
                }

                // A body that never had a byte is no stream to finish: it is what a `HEAD`, a `304`
                // or a `204` says `Content-Encoding` over, and a decoder that is asked for the end
                // of something it never began reports it as truncated.
                if hasInput {
                    let tail = try stream.finish()

                    if !tail.isEmpty {
                        output.append(Internals.Chunk(tail))
                    }
                }

                output.close()
            } catch {
                output.failed(error)
            }
        }

        return output.stream.withTerminationToken { task.cancel() }
    }
}
