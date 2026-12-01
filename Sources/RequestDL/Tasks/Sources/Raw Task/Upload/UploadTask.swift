//
// See LICENSE for this package's licensing information.
//

/// Performs a async request containing the upload and download steps.
///
/// You can use ``UploadTask/result()`` function to receive the async response of the request.
///
/// In the example below, a request is made to the Apple's website:
///
/// ```swift
/// func makeRequest() async throws {
///     let response = try await DownloadTask {
///         BaseURL("apple.com")
///     }
///     .result()
///
///     for try await step in response {
///         switch step {
///         case .upload(let step):
///             print("Uploaded \(step.chunkSize) bytes")
///         case .download(let step):
///             print("Received \(step.head) with async \(step.bytes)")
///         }
///     }
/// }
/// ```
///
/// It's possible to control the length of bytes read by using the ``ReadingMode`` property to has the same
/// behavior of ``DownloadTask``.
///
/// > Note: The ``Property`` instance used by ``UploadTask`` contains information about the request
/// such as its URL, headers, body and etc.
///
/// ## A server that answers before the body is all sent
///
/// A server may answer while the body is still being sent (`413`, `408`, `401`, even a `2xx`) and
/// close the connection. Under `.nio` and `.nioTransportServices` that answer is what the task
/// returns, with the status the server gave, and the task does not throw: the connection closing
/// after a complete response is not an error.
///
/// Nothing in the result says the body did not go out whole, so a `2xx` is not a confirmation that
/// the server received all of it. When that matters (a large upload that the server may cut short),
/// compare what the upload reported (``RequestMonitor``, or the ``UploadStep`` of ``UploadTask``)
/// with the size of the body: the upload reached its total only if the whole body was sent.
///
/// The same goes for a server that answers early with a `2xx` and does *not* close the connection,
/// which goes on waiting for the rest of the body. The task can then complete successfully with
/// only part of the body sent: a 16 MiB upload returned `200` after the upload had reported 32768
/// of 16777216 bytes.
///
/// Whether that happens or the whole body is sent depends on how the answer reaches the client, so
/// the same answer from the same server can follow a whole upload or a cut one. A `2xx` never
/// confirms that the whole body was sent: compare the upload progress with the size of the body.
///
/// Once the answer is complete, with a body or without one (a `204`, or `Content-Length: 0`), the
/// request is ended: the connection is closed, or the stream of an HTTP/2 connection is reset, so
/// the answer does not hold a connection of
/// ``Session/maximumConnectionsPerHost(_:)`` until the server gives up on the body. That is what
/// the `async-http-client` fork 1.42.5 does, which this package requires. Before it, an answer with
/// no body left the connection held, and before 1.42.4 so did one with a body.
///
/// A `307` or `308` sends the body again from its start. A ``RequestMonitor`` counts it again from
/// zero. The ``UploadStep`` values never go back: they report the furthest point any hop reached,
/// so when the whole body went out before the redirect came, they stay at the total while it is
/// sent again. To check the last hop under `.nio` and `.nioTransportServices`, use the monitor.
public struct UploadTask<Content: Property>: RequestTask {

    // MARK: - Private properties

    private let task: RawTask<Content>

    // MARK: - Inits

    ///
    /// Initializes with a ``Property`` as its content.
    ///
    /// - Parameter content: The content of the request.
    ///
    public init(@PropertyBuilder content: () -> Content) {
        self.task = RawTask(content: content())
    }

    // MARK: - Public methods

    /// This method is used internally and should not be called directly.
    @_spi(Private)
    public func _result(environment: RequestEnvironmentValues) async throws -> AsyncResponse {
        try await task._result(environment: environment)
    }

    ///
    /// Resolves this task's request and hands it to `descriptor`, without performing it.
    ///
    /// - Parameter descriptor: The ``TaskDescriptor`` that produces the description.
    /// - Returns: The descriptor's output, a curl command line for ``CURLTaskDescriptor/cURL``.
    /// - Throws: An error thrown while resolving the request, or by the descriptor itself.
    ///
    public func description<Descriptor: TaskDescriptor>(_ descriptor: Descriptor) async throws -> Descriptor.Output {
        try await task.description(descriptor)
    }
}
