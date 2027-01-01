//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.CocoaError
import struct Foundation.URL
#endif

/// Schedules a download that keeps running even if the app is suspended or terminated, via
/// `URLSession`'s background transfer support.
///
/// Unlike ``DownloadTask``, ``result()`` does not wait for the download to finish. It can't:
/// the transfer may complete long after this call returns, in a different process launch
/// entirely.
///
/// Register ``BackgroundDownloads/onEvent`` to be told when it actually completes,
/// fails, or makes progress, and forward
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)` to
/// ``BackgroundDownloads/handleEvents(forBackgroundURLSession:completionHandler:)`` for the
/// system to be able to reconnect to it after a relaunch.
///
/// ```swift
/// try await BackgroundDownloadTask(
///     id: "episode-42",
///     destination: episodesDirectory.appendingPathComponent("episode-42.mp3")
/// ) {
///     BaseURL("api.example.com")
///     Path("episodes/42/audio")
/// }
/// .result()
/// ```
///
/// `content` can configure ``TrustRoots``/``AdditionalTrustRoots``/``SecureConnection/verification(_:)``
/// freely: none of them need anything beyond the certificate bytes to survive a relaunch, only the certificate
/// bytes themselves, which travel alongside `id`/`destination` in the scheduled task's own state.
///
/// ## Redirects
///
/// The system runs a background download and follows its redirects on its own, without asking the
/// app, which is how `URLSession` behaves for any background transfer. So the redirect handling
/// the other tasks apply does not exist here:
///
/// - Headers are not removed when a redirect leaves the host. `Authorization` is the exception,
///   because the system removes it on every redirect, to the same host as well. A `Cookie`, a
///   `Proxy-Authorization` or an API-key header set on the request is sent to whichever host the
///   redirect names, so only point a background download at a server you trust not to redirect
///   somewhere else, or authenticate with `Authorization` or a signed URL.
/// - `hiddenOnRedirect(_:)` can't be honored either, so ``result()`` refuses it with
///   ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/hiddenOnRedirectHeaders``)
///   instead of ignoring it. Authenticate with `Authorization` or a signed URL, or use
///   ``DownloadTask``.
/// - ``Session/disableRedirect()``, ``Session/enableRedirectFollow(max:allowCycles:)`` and
///   ``Session/redirectStrategy(_:)`` have no effect.
/// - ``URLOverride`` rewrites the request that starts the download, but not the hops of a redirect
///   the system follows: a `Location` naming the host an override stands in for reaches the real one.
///
/// ## Cookies and proxy
///
/// The download runs in the system's own process, which uses the cookie storage and the proxy
/// settings the system gives a background session. A ``CookieJar`` given with
/// ``Session/cookieJar(_:)`` and a ``Proxy`` can't be honored, so ``result()`` refuses them with
/// ``BackgroundDownloadUnsupportedConfigurationError``
/// (``BackgroundDownloadUnsupportedConfigurationError/Reason/cookieJar`` and
/// ``BackgroundDownloadUnsupportedConfigurationError/Reason/proxy``) instead of ignoring them.
///
/// Without them the system's own storage and settings apply, so a background download is not the
/// "no cookies" a foreground request is. A ``SystemProxy`` is not refused, whatever network the
/// device is on: it asks for the system's proxy settings, which are the ones a background download
/// uses, and it is not looked up (no PAC script is fetched for it).
///
/// ## DNS overrides and TLS settings
///
/// The same process resolves the host and negotiates TLS by its own rules. A ``DNSOverride``, a TLS
/// version range (`version(minimum:)`, `version(maximum:)`) or cipher suites of ``SecureConnection``
/// can't be honored, so ``result()`` refuses them with
/// ``BackgroundDownloadUnsupportedConfigurationError``
/// (``BackgroundDownloadUnsupportedConfigurationError/Reason/dnsOverride``,
/// ``BackgroundDownloadUnsupportedConfigurationError/Reason/tlsVersionRange`` and
/// ``BackgroundDownloadUnsupportedConfigurationError/Reason/cipherSuites``) instead of ignoring
/// them. Ignoring the override would send the request, with its headers, to the address DNS gives
/// and not to the one declared, and ignoring the range would let a download that asked for TLS 1.3
/// go out over TLS 1.2. App Transport Security still decides the floor of what is left.
///
/// An app that builds one session for its foreground and its background downloads has to take
/// these settings out of what the background download receives, and keep them on the foreground
/// tasks.
///
/// ## What is not read
///
/// ``result()`` reads the request, the redirect markers, the settings it refuses above, the trust
/// and client certificate settings, and the decompression settings. It reads nothing else from
/// `content`'s session, and does not say so when something else is there. These have no effect on a
/// background download:
///
/// - ``Session/httpVersion(_:)`` with `.http1Only`, and ``Session/requiredExecutor(_:)``,
///   ``Session/preferredExecutor(_:)`` and ``Session/enableNetworkFramework(_:)``. The system's own
///   process makes the connection, and it negotiates HTTP/2 or HTTP/3 as it sees fit.
/// - ``SecureConnection/trustDecisionObserver(_:)``, which is never called.
/// - The timeouts, ``Session/waitsForConnectivity(_:)``, ``Session/allowsCellularAccess(_:)``,
///   the other connectivity settings, ``Session/maximumConcurrentConnections(_:)``, the tracer and
///   the metrics factory. The system schedules a background transfer by its own rules.
///
/// ## Request body
///
/// The request body is not sent. A background download is handed to the system as a download
/// task, which has no body to send, so whatever `content` declares as one (``Payload`` and the
/// like) is dropped without an error or a warning. The rest of the request is built as usual,
/// and that includes what a ``Payload`` sets on it besides the body: the method becomes `POST`
/// when none was declared, and its `Content-Type` is sent. A request that needs a body, such as
/// a `POST` that answers with the file, cannot be a background download: use ``DownloadTask``
/// for it, in the foreground.
///
/// ## Response decompression
///
/// ``Session/decompressionAlgorithms(_:limit:)`` works here, custom ``Decompressor``s included. The
/// system decodes gzip, deflate and brotli by itself, so a list with only those leaves it to do
/// that, as it always did. Once the list has an algorithm of your own, the request carries an
/// `Accept-Encoding` naming yours, and the file is decoded when it has finished downloading.
///
/// Naming something else does not stop the system from decoding gzip, deflate and brotli when the
/// server sends them (it did so on macOS 27.2, `Content-Encoding` left as it was).
///
/// So a ``Decompressor`` of your own that declares one of those three names (or `x-gzip`,
/// `identity` or `*`) can't be listed here: ``result()`` refuses it with
/// ``BackgroundDownloadUnsupportedConfigurationError``
/// (``BackgroundDownloadUnsupportedConfigurationError/Reason/customAlgorithmNamedLikeSystemEncoding``),
/// as it would never run. Give a codec of your own a name of its own.
///
/// The file is read in pieces, decoded, and written beside `destination` before it takes its place,
/// so it is never held whole in memory. Nothing is at `destination` until that has worked, and
/// ``BackgroundDownloads/Event/completed(id:destination:)`` follows it.
///
/// A response encoded in something that was not asked for fails the download with
/// ``UnsupportedContentEncodingError`` (gzip, deflate or brotli included, though the system decoded
/// them already), and a corrupt or truncated body with whatever your decompressor throws.
///
/// The `limit` of that method bounds this decoding too: a file that expands past it fails with
/// ``BackgroundDownloadDecompressionLimitError``, and what had been written is removed. With
/// ``Session/DecompressionLimit/none``, the default, the bound is a ratio of 100: a file that
/// expands to more than a hundred times what was downloaded fails.
///
/// The decoding runs in a callback of the system's own queue and writes to the user's disk, which
/// is why nothing unbounded is the default here as it is for a foreground request. A response that
/// really is that compressible is a reason to set a limit of your own, and
/// ``Session/DecompressionLimit/size(_:)`` with `Int.max` asks for no bound at all.
///
/// A request that has an `Accept-Encoding` of its own, from `AcceptEncodingHeader` say, has it
/// replaced by the one naming your algorithms when the list holds one of your own. A foreground
/// `.urlSession` request keeps it. What a download continued from resume data decodes with is
/// read from that header, which is why it has to be the one this package wrote.
///
/// An app that sets its own `Accept-Encoding` for a coding the system does not decode (`zstd`, say)
/// and does not list a decompressor for it gets the file as the server sent it when the download
/// finishes in one go. Continued from resume data, the header decides: the file is decoded if a
/// decompressor for that name is registered, and the download fails with
/// ``BackgroundDownloadMissingDecompressorError`` if not. So the same download ends differently
/// interrupted or not; list the decompressor in ``Session/decompressionAlgorithms(_:limit:)`` to
/// have it decoded either way.
///
/// The system may finish the download in a launch of the app that has none of `content`. Register
/// your decompressors with ``BackgroundDownloads/registerDecompressors(_:)`` early in every launch,
/// or such a download fails with ``BackgroundDownloadMissingDecompressorError``. The progress is
/// in the encoded bytes, as that is what travels.
///
/// ``GzipAlgorithm``, ``DeflateAlgorithm`` and ``BrotliURLSessionOnlyAlgorithm`` can't be listed
/// next to an algorithm of your own: they only stand for the system's decoding, and the request
/// does not ask for them, so a response encoded with one of them is not one this download asked
/// for.
///
/// The system would decode it all the same, but which encodings it decodes next to a header it did
/// not write is not something this package builds on, so a background download is stricter here
/// than a foreground `.urlSession` request, which accepts such a list.
///
/// ``result()`` refuses such a list with ``BackgroundDownloadUnsupportedConfigurationError``, and
/// not later, when the download is done. Leave them out and the server is asked for yours alone.
///
/// ## Client certificates
///
/// A client certificate (mTLS) works too, as long as both ``Certificate`` and ``PrivateKey`` come
/// from a **file path**, not in-memory bytes. See ``BackgroundDownloadUnsupportedConfigurationError``
/// for the specific cases that still aren't supported.
///
/// What is saved with the download is the path of each file, never the key's bytes. The identity is
/// rebuilt from those files the first time the server asks for it in a process, and reused after
/// that, in a later launch too (a relaunch rebuilds it).
///
/// A path that stops pointing at the file makes that fail, and the download then goes on without a
/// client certificate, which a server that requires one refuses.
///
/// Do not count on an absolute path inside the app's own container staying valid: the system may
/// change it when the app is updated or restored, and the app bundle's path in particular is not
/// stable. A download that is still running across such a change is the one at risk, so schedule it
/// again afterwards if its certificate files are in the container.
public struct BackgroundDownloadTask<Content: Property> {

    // MARK: - Private properties

    private let id: String
    private let destination: URL
    private let content: Content
    private let resumeData: BackgroundDownloadResumeData?

    // MARK: - Inits

    /// - Parameters:
    ///   - id: Identifies this download in every ``BackgroundDownloads/Event`` it produces.
    ///     Not the `URLSession` background session identifier, which RequestDL manages
    ///     internally; this is only ever your own correlation key.
    ///   - destination: Where the downloaded file ends up. Overwrites anything already there
    ///     once the download completes.
    ///   - content: The request to make, exactly as with any other task.
    public init(
        id: String,
        destination: URL,
        @PropertyBuilder content: () -> Content
    ) {
        self.id = id
        self.destination = destination
        self.content = content()
        self.resumeData = nil
    }

    /// Continues a download that stopped early, from where it got to, instead of starting it over.
    ///
    /// `content` is the request of the download that stopped, written again: what is asked for
    /// comes from `resumeData`, and `content` is what the download needs besides that, which is
    /// its trust and client certificate configuration and the host the latter is bound to.
    /// Whether the server still has the same resource is checked as it continues, and a
    /// download whose resource changed fails again, with no resume data: start it over with
    /// ``init(id:destination:content:)``.
    ///
    /// - Parameters:
    ///   - id: Identifies this download in every ``BackgroundDownloads/Event`` it produces. The
    ///     one it had before is the natural choice.
    ///   - destination: Where the downloaded file ends up, as in ``init(id:destination:content:)``.
    ///   - resumeData: What `URLSession` produced for the download that stopped, from
    ///     ``BackgroundDownloads/resumeData(from:)`` or
    ///     ``BackgroundDownloads/cancelProducingResumeData(id:)``.
    ///   - content: The request of the download that stopped.
    public init(
        id: String,
        destination: URL,
        resumingFrom resumeData: BackgroundDownloadResumeData,
        @PropertyBuilder content: () -> Content
    ) {
        self.id = id
        self.destination = destination
        self.content = content()
        self.resumeData = resumeData
    }

    // MARK: - Public methods

    /// Resolves `content` and schedules the download (or continues it, for one made with
    /// ``init(id:destination:resumingFrom:content:)``). Returns as soon as it's scheduled;
    /// use ``BackgroundDownloads/onEvent`` to observe how it turns out.
    ///
    /// - Throws: `CocoaError.fileWriteUnsupportedScheme` if `destination` is not a file URL.
    ///   ``BackgroundDownloadUnsupportedConfigurationError`` if `content` configures a
    ///   client certificate or SPKI pin this executor can't rebuild after a relaunch, lists a
    ///   system-decoded algorithm next to one of your own, marks a header with
    ///   `hiddenOnRedirect(_:)`, declares a ``CookieJar``, a ``Proxy``, a ``DNSOverride``, a TLS
    ///   version range or cipher suites (see its own documentation for the specific cases). Any
    ///   error `content` itself throws while being resolved into a request (an invalid URL, a
    ///   certificate file that can't be read, etc.), the same errors any other task can throw at
    ///   this stage.
    public func result() async throws {
        // The downloaded file is moved here from the delegate, possibly in a later launch, and
        // only a file URL says where. Refused now, since by then the download would be done and
        // the file already deleted by the system.
        guard destination.isFileURL else {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }

        // Without the system's proxy: a `SystemProxy` asks for the settings the system applies to a
        // background download anyway, so it is neither refused nor looked up (a PAC script is
        // fetched and run for that). What is refused below is a `Proxy`, which the system's own
        // process would not know about.
        let resolved = try await Resolve(
            root: content,
            environment: RequestEnvironmentValues(),
            resolvesSystemProxy: false
        ).build()

        // The system follows the redirects of a background download by itself, so a header marked
        // with `hiddenOnRedirect(_:)` would reach whichever host the redirect names. Refused
        // rather than ignored.
        guard resolved.session.configuration.redirectHiddenHeaders.isEmpty else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .hiddenOnRedirectHeaders)
        }

        // The download runs in the system's own process, with the cookie storage and the proxy
        // settings the system has, neither of which is the jar nor the proxy of `content`. A
        // download that went out without them would send or keep cookies the app never gave it, or
        // go through the wrong proxy. Refused rather than ignored.
        guard resolved.session.configuration.cookieStorage == nil else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .cookieJar)
        }

        guard resolved.session.configuration.proxy == nil else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .proxy)
        }

        // The same process makes the connection, resolves the name and negotiates TLS by its own
        // rules. A DNS override, a TLS version range or cipher suites would be ignored, and the
        // request would go to another address or over a connection less restricted than declared.
        // Refused rather than ignored.
        guard resolved.session.configuration.dnsOverride.isEmpty else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .dnsOverride)
        }

        let secureConnection = resolved.session.configuration.secureConnection

        guard secureConnection?.minimumTLSVersion == nil, secureConnection?.maximumTLSVersion == nil else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .tlsVersionRange)
        }

        guard secureConnection?.cipherSuites == nil, secureConnection?.cipherSuiteValues == nil else {
            throw BackgroundDownloadUnsupportedConfigurationError(reason: .cipherSuites)
        }

        let serverTrust: Internals.ServerTrustPolicy.Descriptor?
        do {
            serverTrust = try resolved.session.configuration.secureConnection.map {
                try Internals.ServerTrustPolicy.resolve(from: $0).descriptor()
            }
        } catch let error as Internals.ServerTrustPolicy.DescriptorError {
            throw BackgroundDownloadUnsupportedConfigurationError(error)
        }

        let clientIdentity: Internals.ClientIdentityDescriptor?
        do {
            clientIdentity = try resolved.session.configuration.secureConnection.flatMap {
                try Internals.ClientIdentityDescriptor.resolve(from: $0)
            }
        } catch let error as Internals.ClientIdentityDescriptor.ResolutionError {
            throw BackgroundDownloadUnsupportedConfigurationError(error)
        }

        var request = try resolved.requestConfiguration.buildURLRequestWithoutBody()

        // See `BackgroundDownloads.Session.takingOverAcceptEncoding`. What then comes back is decoded
        // when the download finishes, see `BackgroundDownloads.Session.decodedFile`.
        let decompression = try BackgroundDownloads.Session.takingOverAcceptEncoding(
            of: &request,
            for: resolved.session.configuration.decompression
        )

        let decompressionLimit = BackgroundDownloads.Session.limit(of: resolved.session.configuration.decompression)

        if let resumeData {
            BackgroundDownloads.Session.shared.schedule(
                resumeData: resumeData,
                id: id,
                destination: destination,
                serverTrust: serverTrust,
                clientIdentity: clientIdentity,
                host: request.url?.host,
                decompression: decompression,
                decompressionLimit: decompressionLimit
            )
            return
        }

        BackgroundDownloads.Session.shared.schedule(
            request: request,
            id: id,
            destination: destination,
            serverTrust: serverTrust,
            clientIdentity: clientIdentity,
            decompression: decompression,
            decompressionLimit: decompressionLimit
        )
    }
}

#endif
