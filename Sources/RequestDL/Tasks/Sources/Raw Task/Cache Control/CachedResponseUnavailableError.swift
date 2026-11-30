//
// See LICENSE for this package's licensing information.
//

/// The origin answered `304 Not Modified` to a request that asked about a stored response, and
/// that response can no longer be given: it was removed, replaced or made unreadable while the
/// request was out.
///
/// A request that goes out again does not meet it.
struct CachedResponseUnavailableError: Error {}
