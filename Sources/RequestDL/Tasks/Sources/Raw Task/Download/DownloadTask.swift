//
// See LICENSE for this package's licensing information.
//

/// Performs a download request.
///
/// You can use ``DownloadTask/result()`` function to receive the async bytes result of the request.
///
/// In the example below, a request is made to the Apple's website:
///
/// ```swift
/// func makeRequest() async throws {
///     let result = try await DownloadTask {
///         BaseURL("apple.com")
///     }
///     .result()
///
///     var data = Data()
///
///     for try await bytes in result.payload {
///         data.append(bytes)
///     }
///
///     print("Received data: \(data)")
/// }
/// ```
///
/// ## Size of the pieces
///
/// Without a ``ReadingMode``, the payload yields the body in the pieces the client received it
/// in, as soon as they arrive. A piece is whatever the connection delivered, usually a few
/// kilobytes up to 64 KiB, and its size is not the same from one request or one executor to the
/// next. A server that sends a few bytes and then waits gives you those bytes right away.
///
/// Up to 4.6 the default was pieces of exactly 1 KiB, held back until each one was full. Reading
/// a large body that way cost several times the CPU of reading it in the pieces it arrives in.
/// Code that needs exact sizes, or that relied on 1 KiB, should set `ReadingMode(length:)`.
///
/// It's possible to control the length of bytes read by using the ``ReadingMode`` property. With
/// `ReadingMode(length: 4_096)` every piece but the last is exactly 4,096 bytes, and a piece
/// waits until it is full.
///
/// ```swift
/// func makeRequest() async throws {
///     let result = try await DownloadTask {
///         BaseURL("apple.com")
///         ReadingMode(separator: "\n")
///     }
///     .result()
///
///     var table = [Data]()
///
///     for try await line in result.payload {
///         table.append(line)
///     }
///
///     print("Received table of contents: \(table)")
/// }
/// ```
///
/// > Note: The ``Property`` instance used by ``DownloadTask`` contains information about the request
/// such as its URL, headers, body and etc.
public struct DownloadTask<Content: Property>: RequestTask {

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
    public func _result(environment: RequestEnvironmentValues) async throws -> TaskResult<AsyncBytes> {
        try await task
            .collectBytes()
            ._result(environment: environment)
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
