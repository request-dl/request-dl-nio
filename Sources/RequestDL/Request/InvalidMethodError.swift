//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// The method of the request is not one that can be sent.
///
/// A method has to be a token (RFC 9110 §5.6.2): the request line carries it as it is, so a method
/// with a line break in it would start a request of the caller's own. The same on every executor,
/// and checked before the request is sent, and again for each redirect that a ``RedirectStrategy``
/// asks to follow.
///
/// The error does not say what the method was, since an error's description tends to end up in logs.
public struct InvalidMethodError: Error, Sendable, Hashable, CustomStringConvertible {

    public var description: String {
        "The request method is not a valid token."
    }

    init() {}

    init(_ error: Internals.InvalidMethodError) {
        self.init()
    }
}
