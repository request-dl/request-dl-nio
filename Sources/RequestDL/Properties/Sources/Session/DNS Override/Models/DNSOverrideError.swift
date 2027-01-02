//
// See LICENSE for this package's licensing information.
//

/// An error thrown when the `destination` of a ``DNSOverride`` is not a host name or an address.
///
/// A destination that is empty, or that carries a port (`127.0.0.1:8080`, `[::1]:8080`), would
/// otherwise be taken for a host name that does not exist, and the request would fail later with
/// an error about resolving it, far from the line that wrote it. The error is thrown while the
/// request is being built, before anything is sent, the same moment ``ProxyAuthorizationError``
/// and ``URLOverrideError`` are thrown.
///
/// An override applies to every port of the host, and the port of a request is the one of its URL,
/// so there is no place for a port in the destination. An IPv6 address is not mistaken for one,
/// with or without brackets: `::1`, `[::1]` and `2001:db8::1` are accepted.
///
/// ```swift
/// do {
///     try await DataTask {
///         BaseURL("api.example.com")
///         DNSOverride("127.0.0.1:8080", from: "api.example.com")
///     }.result()
/// } catch let error as DNSOverrideError where error.reason == .destinationHasPort {
///     // Write "127.0.0.1", and put the port in the URL of the request.
/// }
/// ```
public struct DNSOverrideError: Error, Sendable, Hashable {

    /// What is wrong with the destination.
    public enum Reason: Sendable, Hashable {

        /// The destination is empty, or only white space or an empty pair of brackets.
        case emptyDestination

        /// The destination ends in a port (`127.0.0.1:8080`, `backend.test:443`,
        /// `[::1]:8080`). The override applies to every port of the host, and the request keeps
        /// the port of its URL.
        case destinationHasPort
    }

    // MARK: - Public properties

    /// What is wrong with the destination.
    public let reason: Reason

    /// The destination, as it was written.
    public let destination: String

    // MARK: - Inits

    init(_ reason: Reason, destination: String) {
        self.reason = reason
        self.destination = destination
    }
}

// MARK: - CustomStringConvertible

extension DNSOverrideError: CustomStringConvertible {

    public var description: String {
        switch reason {
        case .emptyDestination:
            return """
                RequestDL could not use this DNS override: its destination is empty. Give a host \
                name or an address, such as "127.0.0.1". The request was not sent.
                """

        case .destinationHasPort:
            return """
                RequestDL could not use this DNS override: its destination "\(destination)" \
                carries a port. The override applies to every port of the host, so give only the \
                host name or the address, and keep the port in the URL of the request. The request \
                was not sent.
                """
        }
    }
}
