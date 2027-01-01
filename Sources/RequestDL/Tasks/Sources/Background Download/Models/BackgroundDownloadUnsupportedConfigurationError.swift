//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import protocol Foundation.LocalizedError
#endif

/// An error thrown when a ``BackgroundDownloadTask``'s content configures a client certificate
/// (mTLS) or SPKI pinning in a shape that can't survive a relaunch, lists decompression
/// algorithms in a combination it can't decode (see
/// ``Reason/nativeAlgorithmNextToCustomAlgorithm`` and
/// ``Reason/customAlgorithmNamedLikeSystemEncoding``), asks for a header to be removed from a
/// redirect (see ``Reason/hiddenOnRedirectHeaders``), declares a cookie jar or a proxy that
/// the system's process would not use (see ``Reason/cookieJar`` and ``Reason/proxy``), or
/// declares a DNS override, a TLS version range or cipher suites that it would not apply either
/// (see ``Reason/dnsOverride``, ``Reason/tlsVersionRange`` and ``Reason/cipherSuites``).
///
/// A background download can outlive the process that started it: the delegate answering a
/// challenge after the app relaunches has no `Property` tree left to resolve
/// `certificateChain`/`privateKey`/``SPKIPinning`` from, only whatever was persisted alongside
/// `id`/`destination` on the scheduled task itself.
///
/// `Certificate`/`PrivateKey` backed by a **file path** work fine: the path is what's persisted,
/// and the identity is rebuilt in memory from that file the first time
/// a challenge for that descriptor arrives in a process, and reused after that (a relaunch
/// rebuilds it).
///
/// What doesn't survive is anything that isn't a stable path on disk, or an SPKI pin hashed with
/// something other than SHA-256/384/512. See ``Reason`` for the specific cases.
///
/// `TrustRoots`/`AdditionalTrustRoots`/``SecureConnection/verification(_:)`` are unaffected by any
/// of this: their certificate bytes are public, so they're persisted directly rather than by
/// path, and work regardless of how they were originally configured.
public struct BackgroundDownloadUnsupportedConfigurationError: Error, Sendable {

    /// The specific reason a client certificate or SPKI pinning configuration can't be used in a
    /// background download.
    public enum Reason: Sendable {
        /// Only one of `certificateChain`/`privateKey` was configured; mTLS needs both.
        case incompleteClientIdentity

        /// `certificateChain` or `privateKey` came from in-memory bytes or a pre-built
        /// certificate, not a file path. Only a file path is guaranteed to still be there to
        /// re-read after a relaunch; in-memory bytes are gone with the process that held them.
        case nonFileBackedSource

        /// The private key is password-protected. Decrypting it once and persisting the
        /// decrypted bytes would defeat the point of the password; persisting the password
        /// itself would mean storing a secret in the task's own state. Neither is done.
        case passwordProtectedPrivateKey

        /// ``SPKIPinning`` was configured with an ``SPKIHash`` whose hash algorithm isn't
        /// SHA-256, SHA-384, or SHA-512. Those three are the only algorithms a relaunched process
        /// can recompute against a peer's certificate on its own; anything else only ever existed
        /// as a `Crypto.HashFunction` closure in the process that configured it, which is gone
        /// once that process exits.
        case spkiPinningAlgorithmNotSupported

        /// ``Session/decompressionAlgorithms(_:limit:)`` lists ``GzipAlgorithm``,
        /// ``DeflateAlgorithm`` or ``BrotliURLSessionOnlyAlgorithm`` next to an algorithm of your
        /// own. Those three only stand for the system's own decoding, and the request does not ask for
        /// them, so a response encoded with one of them is an encoding nobody asked for: it would
        /// fail once the download had finished, possibly hours later and in another launch, even
        /// though the system decoded it. Which encodings the system decodes next to a header it
        /// did not write is not something this package builds on, so the list is refused when the
        /// download is scheduled instead. A foreground `.urlSession` request accepts it.
        case nativeAlgorithmNextToCustomAlgorithm

        /// A header was marked with `hiddenOnRedirect(_:)`. The system follows the redirects of a
        /// background download on its own, without asking the app, so there is no point where the
        /// header could be removed: it would be sent to whichever host the redirect names, the
        /// opposite of what the marker asks for. The download is refused when it is scheduled
        /// instead of ignoring the marker. A foreground task honors it.
        case hiddenOnRedirectHeaders

        /// A ``CookieJar`` was given to the session with ``Session/cookieJar(_:)``. A background
        /// download runs in the system's own process, which reads and writes its own cookie
        /// storage and never the jar, so the cookies of the jar would not be sent and the ones the
        /// server sets would not reach it. The download is refused when it is scheduled instead of
        /// ignoring the jar. A foreground task uses it.
        case cookieJar

        /// A ``Proxy`` was declared. A background download runs in the system's own process,
        /// which connects the way the system is configured to and does not take a proxy from the
        /// request, so the download would go through a different proxy than the one declared, or
        /// none. It is refused when it is scheduled instead of ignoring the proxy. A foreground
        /// task uses it. ``SystemProxy`` is not refused: the system's settings are what it asks
        /// for, and what a background download uses.
        case proxy

        /// A ``DNSOverride`` was declared. A background download runs in the system's own process,
        /// which asks the system's DNS for the host and does not take an address from the
        /// request, so the request, headers included, would go to the address DNS gives instead
        /// of the one the override names. It is refused when it is scheduled instead of ignoring
        /// the override. A foreground task uses it.
        case dnsOverride

        /// ``SecureConnection/version(minimum:)`` or ``SecureConnection/version(maximum:)`` (or
        /// one of the other `version` forms of ``SecureConnection``) was declared. The
        /// system's own process connects with its default range, so a download that asked for
        /// TLS 1.3 only could go out over TLS 1.2. It is refused when it is scheduled instead of
        /// ignoring the range. A foreground task uses it.
        case tlsVersionRange

        /// Cipher suites were declared with ``SecureConnection``. The system's own process
        /// negotiates with its default list, so the connection would not be restricted to the
        /// suites that were asked for. It is refused when it is scheduled instead of ignoring the
        /// list. A foreground task on a NIO executor uses it.
        case cipherSuites

        /// A ``Decompressor`` of your own declares `gzip`, `x-gzip`, `deflate`, `br`, `identity` or
        /// `*` as its encoding, in ``Session/decompressionAlgorithms(_:limit:)``. The system
        /// decodes `gzip`, `deflate` and `br` whoever's decompressor is configured under the name,
        /// so yours would never run in a background download and the file would be handed over as
        /// the system decoded it.
        ///
        /// Besides, once such a name is in `Accept-Encoding`, a download that is continued later
        /// from resume data can't tell a file that is still encoded from one the system decoded,
        /// and could hand over bytes that are still encoded as complete.
        ///
        /// The list is refused when the download is scheduled instead. Give the codec a name of its
        /// own. A foreground `.urlSession` request accepts it.
        case customAlgorithmNamedLikeSystemEncoding

        // MARK: - Inits

        init(_ reason: Internals.ClientIdentityDescriptor.ResolutionError) {
            switch reason {
            case .incompleteClientIdentity:
                self = .incompleteClientIdentity
            case .nonFileBackedSource:
                self = .nonFileBackedSource
            case .passwordProtectedPrivateKey:
                self = .passwordProtectedPrivateKey
            }
        }

        init(_ reason: Internals.ServerTrustPolicy.DescriptorError) {
            switch reason {
            case .unpersistableAlgorithm:
                self = .spkiPinningAlgorithmNotSupported
            }
        }
    }

    // MARK: - Public properties

    public let reason: Reason

    // MARK: - Inits

    init(_ reason: Internals.ClientIdentityDescriptor.ResolutionError) {
        self.reason = Reason(reason)
    }

    init(_ reason: Internals.ServerTrustPolicy.DescriptorError) {
        self.reason = Reason(reason)
    }

    init(reason: Reason) {
        self.reason = reason
    }
}

// MARK: - LocalizedError

extension BackgroundDownloadUnsupportedConfigurationError: LocalizedError {

    public var errorDescription: String? {
        description
    }
}

// MARK: - CustomStringConvertible

extension BackgroundDownloadUnsupportedConfigurationError: CustomStringConvertible {

    public var description: String {
        switch reason {
        case .incompleteClientIdentity, .nonFileBackedSource, .passwordProtectedPrivateKey:
            return "BackgroundDownloadTask can't use this client certificate configuration: \(reason.description)"
        case .spkiPinningAlgorithmNotSupported:
            return "BackgroundDownloadTask can't use this server trust configuration: \(reason.description)"
        case .nativeAlgorithmNextToCustomAlgorithm, .customAlgorithmNamedLikeSystemEncoding:
            return "BackgroundDownloadTask can't use this decompression configuration: \(reason.description)"
        case .hiddenOnRedirectHeaders:
            return "BackgroundDownloadTask can't use this redirect configuration: \(reason.description)"
        case .cookieJar:
            return "BackgroundDownloadTask can't use this cookie configuration: \(reason.description)"
        case .proxy:
            return "BackgroundDownloadTask can't use this proxy configuration: \(reason.description)"
        case .dnsOverride:
            return "BackgroundDownloadTask can't use this DNS configuration: \(reason.description)"
        case .tlsVersionRange, .cipherSuites:
            return "BackgroundDownloadTask can't use this TLS configuration: \(reason.description)"
        }
    }
}

// MARK: - Reason.CustomStringConvertible

extension BackgroundDownloadUnsupportedConfigurationError.Reason: CustomStringConvertible {

    public var description: String {
        switch self {
        case .incompleteClientIdentity:
            return "mTLS needs both a certificateChain and a privateKey configured on SecureConnection; only one was."
        case .nonFileBackedSource:
            return
                """
                certificateChain and privateKey must both come from a file path -- use \
                Certificate(_:format:)/PrivateKey(_:format:) with a path, not in-memory bytes or a \
                pre-built certificate. Only a path is guaranteed to still exist to rebuild the \
                identity from after a relaunch.
                """
        case .passwordProtectedPrivateKey:
            return
                """
                a password-protected private key can't be used here -- rebuilding the identity \
                after a relaunch would need the password again, and neither the decrypted key nor \
                the password itself is persisted. Use an unencrypted private key file instead.
                """
        case .nativeAlgorithmNextToCustomAlgorithm:
            return
                """
                GzipAlgorithm, DeflateAlgorithm and BrotliURLSessionOnlyAlgorithm can't be listed next \
                to an algorithm of your own -- they only stand for the system's decoding, which \
                this request does not ask for. Leave them out of .decompressionAlgorithms(_:limit:) and \
                the server is asked for yours alone.
                """
        case .hiddenOnRedirectHeaders:
            return
                """
                hiddenOnRedirect(_:) can't be used here -- the system follows the redirects of a \
                background download on its own, without asking the app, so the header would still \
                be sent to whichever host a redirect names. Remove hiddenOnRedirect(_:), or use \
                DownloadTask in the foreground, which removes the header from the redirect.
                """
        case .cookieJar:
            return
                """
                Session.cookieJar(_:) can't be used here -- a background download runs in the \
                system's own process, which uses its own cookie storage and never the jar, so the \
                cookies of the jar would not be sent and the ones the server sets would not be \
                stored in it. Remove cookieJar(_:), or use DownloadTask in the foreground.
                """
        case .proxy:
            return
                """
                Proxy can't be used here -- a background download runs in the \
                system's own process, which connects the way the system is configured to and does \
                not take a proxy from the request, so the download would not go through the one \
                declared. Remove the proxy, or use DownloadTask in the foreground.
                """
        case .dnsOverride:
            return
                """
                DNSOverride can't be used here -- a background download runs in the system's own \
                process, which asks the system's DNS for the host and does not take an address \
                from the request, so the request would go to the address DNS gives and not to the \
                one declared. Remove the DNSOverride, or use DownloadTask in the foreground.
                """
        case .tlsVersionRange:
            return
                """
                a TLS version range can't be used here -- a background download runs in the \
                system's own process, which connects with its default range and does not take one \
                from the request, so the download would not be held to the versions declared. \
                Remove version(minimum:) and version(maximum:) from SecureConnection, or use \
                DownloadTask in the foreground.
                """
        case .cipherSuites:
            return
                """
                cipher suites can't be used here -- a background download runs in the system's own \
                process, which negotiates with its default list and does not take one from the \
                request, so the download would not be held to the suites declared. Remove \
                cipherSuites(_:) from SecureConnection, or use DownloadTask in the foreground.
                """
        case .customAlgorithmNamedLikeSystemEncoding:
            return
                """
                a Decompressor can't be named gzip, x-gzip, deflate, br, identity or * here -- the \
                system decodes gzip, deflate and br by itself whoever's decompressor is configured \
                under the name, so yours would never run, and a download continued from resume \
                data could not tell a file that is still encoded from one the system decoded. Give \
                the Decompressor a contentEncodingValue of its own.
                """
        case .spkiPinningAlgorithmNotSupported:
            return
                """
                SPKIPinning here only supports SHA-256, SHA-384, or SHA-512 -- use \
                SPKIHash(_:)/SPKIHash(_:algorithm:) with one of those instead of a custom \
                Crypto.HashFunction.
                """
        }
    }
}

#endif
