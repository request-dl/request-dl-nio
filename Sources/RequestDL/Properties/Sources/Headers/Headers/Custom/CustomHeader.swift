//
// See LICENSE for this package's licensing information.
//

/// A header property that accepts custom value for the given key.
///
/// > Note: HTTP/2 has no connection-specific headers (RFC 9113, section 8.2.2), and what a request
/// > that sets one does depends on the executor. Over HTTP/2, `.nio` and `.nioTransportServices`
/// > drop `Connection`, `Keep-Alive`, `Proxy-Connection`, `Transfer-Encoding` and `Upgrade`
/// > without an error, and fail the request when `TE` is anything but `trailers`. `.urlSession`
/// > does not drop `Upgrade`: a request that asks for a protocol switch (`Connection: Upgrade`
/// > with `Upgrade: websocket`) to a server that negotiated HTTP/2 is not answered, and ends with
/// > a ``ReadTimeoutError``. These headers belong to HTTP/1.1 connections, so keep them off a
/// > session that can talk to an HTTP/2 server, or use ``Session/httpVersion(_:)`` with
/// > `.http1Only` and an executor that honors it.
public struct CustomHeader: Property {

    // MARK: - Public properties

    /// Returns an exception since `Never` is a type that can never be constructed.
    public var body: Never {
        bodyException()
    }

    // MARK: - Internal properties

    let key: String
    let value: String

    // MARK: - Inits

    ///
    /// Initializes a new instance of `CustomHeader` for the given value and name.
    ///
    /// - Parameters:
    ///    - name: The name to reference the header property.
    ///    - value: The value for the header property.
    ///
    public init<Name: StringProtocol, Value: StringProtocol>(
        name: Name,
        value: Value
    ) {
        self.key = String(name)
        self.value = String(value)
    }

    ///
    /// Initializes a new instance of `CustomHeader` for the given value and name.
    ///
    /// - Parameters:
    ///    - name: The name to reference the header property.
    ///    - value: The value for the header property.
    ///
    public init<Name: StringProtocol, Value: LosslessStringConvertible>(
        name: Name,
        value: Value
    ) {
        self.key = String(name)
        self.value = String(value)
    }

    // MARK: - Public static methods

    public static func _makeProperty(
        property: _GraphValue<CustomHeader>,
        inputs: _PropertyInputs
    ) async throws -> _PropertyOutputs {
        property.assertPathway()
        return .leaf(
            HeaderNode(
                key: property.key,
                value: property.value,
                strategy: inputs.environment.headerStrategy,
                separator: inputs.environment.headerSeparator,
                hiddenOnRedirect: inputs.environment.hiddenOnRedirect
            )
        )
    }
}
