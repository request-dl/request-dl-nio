//
// See LICENSE for this package's licensing information.
//

#if canImport(FoundationEssentials)
import struct FoundationEssentials.Data
#else
import struct Foundation.Data
#endif

/// The tus resumable upload protocol, version 1.0.0, with its creation extension.
///
/// - The upload is created by a `POST` to the URL of the request that was written, declaring the
///   length of the body, and the server answers with the URL of the upload.
/// - The body goes in a `PATCH` of `application/offset+octet-stream` that states the offset it
///   starts from.
/// - A `HEAD` of the upload says how much of it the server has.
///
/// What differs from the IETF draft is what the request that was written means. Here it only says
/// where the endpoint is and what to authenticate with: the method is replaced by the `POST` that
/// tus defines, and the response to the whole upload is the one to the last `PATCH`, which tus
/// leaves without a body, not a response of the application. A `Content-Type` is carried over as
/// the `filetype` of the upload's metadata, since tus has no other place for it.
///
/// The length is always declared when the upload is created. The extension that defers it is not
/// used.
///
/// A body that is sent with a `Content-Encoding` (compressed, say) is refused: the upload is created
/// by a request of its own, which declares how long the bytes are, and tus has no field of its
/// own to say how they are encoded (its metadata keys are the application's to define, and none
/// of them means this). Carrying the bytes without saying so would leave the server holding an
/// encoded stream that nothing identifies as one.
struct TUSResumableUploadDialect: ResumableUploadDialect {

    // MARK: - Private static properties

    private static let version = "1.0.0"

    // MARK: - Internal properties

    var requiresKnownLength: Bool {
        true
    }

    // MARK: - Internal methods

    func validate(_ request: RequestConfiguration) throws {
        let encodings = (request.headers["Content-Encoding"] ?? [])
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimming(where: \.isWhitespace).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }

        guard encodings.isEmpty else {
            throw UploadResumptionError(.contentEncodingNotSupported)
        }
    }

    func creation(for request: RequestConfiguration, length: Int64?) -> RequestConfiguration {
        precondition(length != nil, "tus declares the length of the upload when it is created")

        var configuration = request.derived(method: "POST", url: request.url)

        configuration.headers.set(name: "Tus-Resumable", value: Self.version)
        configuration.headers.set(name: "Upload-Length", value: String(length ?? .zero))

        if let contentType = request.headers.first(name: "Content-Type") {
            let encoded = Data(contentType.utf8).base64EncodedString()
            configuration.headers.set(name: "Upload-Metadata", value: "filetype \(encoded)")
        }

        return configuration
    }

    func resource(from head: ResponseHead, createdFor request: RequestConfiguration) throws -> UploadResource {
        guard (200..<300).contains(head.status.code) else {
            throw ResumableUploadDialectError(reason: .creationRejected(status: head.status.code))
        }

        guard
            let location = head.headers.first(name: "Location"),
            let url = request.resolving(location: location, answeredFrom: head.url?.absoluteString)
        else {
            throw ResumableUploadDialectError(reason: .missingLocation)
        }

        return UploadResource(url: url)
    }

    func offsetQuery(for resource: UploadResource, like request: RequestConfiguration) -> RequestConfiguration {
        var configuration = request.derived(method: "HEAD", url: resource.url)
        configuration.headers.set(name: "Tus-Resumable", value: Self.version)
        return configuration
    }

    func report(from head: ResponseHead) throws -> UploadOffsetReport {
        guard (200..<300).contains(head.status.code) else {
            throw ResumableUploadDialectError(reason: .offsetRejected(status: head.status.code))
        }

        guard let offset = head.headers.integer(for: "Upload-Offset") else {
            throw ResumableUploadDialectError(reason: .missingOffset)
        }

        let length = head.headers.integer(for: "Upload-Length")

        return UploadOffsetReport(
            offset: offset,
            length: length,
            isComplete: length.map { offset >= $0 } ?? false
        )
    }

    func append(
        to resource: UploadResource,
        from offset: Int64,
        like request: RequestConfiguration
    ) -> RequestConfiguration {
        var configuration = request.derived(method: "PATCH", url: resource.url)

        configuration.headers.set(name: "Tus-Resumable", value: Self.version)
        configuration.headers.set(name: "Content-Type", value: "application/offset+octet-stream")
        configuration.headers.set(name: "Upload-Offset", value: String(offset))

        return configuration
    }

    func outcome(of head: ResponseHead, offset: Int64, length: Int64?) -> UploadAppendOutcome {
        switch head.status.code {
        case 409:
            // tus does not say which offset the server holds in the answer: it is asked for.
            return .conflict(offset: nil)
        case _ where isUploadGone(status: head.status.code):
            return .gone
        case 200..<300:
            // A success that does not say what the server holds is not an answer of a tus server
            // (the protocol requires the offset in it): a proxy or a gateway that answered in its
            // place, say. What the server holds is asked for, which is what tus clients do.
            guard let held = head.headers.integer(for: "Upload-Offset") else {
                return .transient
            }

            // Not the whole body: more is to be sent. An offset past it is `.partial` as well, so
            // that whoever drives the upload refuses it, instead of finishing an upload on the
            // word of a server that holds more than the body has.
            if let length, held != length {
                return .partial(offset: held)
            }

            return .finished
        case let status where isTransient(status: status):
            return .transient
        default:
            return .other
        }
    }

    /// Adds the `423` that a server that locks an upload while another request holds it answers
    /// (tusd before 2.0): the lock goes away when that request ends, which is "not now".
    func isTransient(status: UInt) -> Bool {
        status == 423 || ResumableUploadTransientResponse.isTransient(status: status)
    }

    /// The statuses that the protocol allows a server to answer with when it does not have the
    /// upload (`HEAD`: "404, 410 or 403"). A `403` is final, as the answer to the `PATCH` already was.
    func isUploadGone(status: UInt) -> Bool {
        status == 403 || status == 404 || status == 410
    }

    func isFromUploadServer(_ head: ResponseHead) -> Bool {
        // A tus server puts `Tus-Resumable` on every response. A page of a gateway does not.
        head.headers.first(name: "Tus-Resumable") != nil
    }

    func completionResponse(from head: ResponseHead) -> ResponseHead? {
        // What tus answers to the `PATCH` that completes an upload carries nothing but the offset,
        // which is also what the answer to asking for it says.
        head
    }

    func cancellation(of resource: UploadResource, like request: RequestConfiguration) -> RequestConfiguration? {
        var configuration = request.derived(method: "DELETE", url: resource.url)
        configuration.headers.set(name: "Tus-Resumable", value: Self.version)
        return configuration
    }
}
