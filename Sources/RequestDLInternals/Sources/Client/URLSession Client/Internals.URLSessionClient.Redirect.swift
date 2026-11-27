//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

import Foundation

extension Internals.RedirectRequest {

    init(_ request: URLRequest) {
        var headers = Internals.HTTPHeaders()

        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            headers.add(name: name, value: value)
        }

        self.init(
            url: request.url?.absoluteString ?? "",
            method: request.httpMethod ?? "GET",
            headers: headers,
            hasBody: request.httpBody != nil || request.httpBodyStream != nil
        )
    }
}

extension URLRequest {

    /// Applies a ``Internals/RedirectStrategy``'s decision on top of `self`: everything besides
    /// `url`/`httpMethod`/headers (in particular, whatever body-related fields URLSession itself
    /// already set on the candidate request this is called on) is left untouched, mirroring how
    /// `Internals.NIORedirectStrategyAdapter` only overwrites those same three on the NIO side.
    ///
    /// - Throws: ``Internals/RedirectError`` (``Internals/RedirectError/Reason/invalidURL(_:)``) if the decision's URL
    ///   doesn't parse. Keeping the request's own URL instead would follow the `Location` the
    ///   server sent, a destination the strategy had just decided against. The error
    ///   ``Internals/HeaderValidation/validate(_:)`` throws if one of the decision's headers is not a
    ///   valid HTTP header, and ``Internals/MethodValidation/validate(_:)`` if its method is not a token.
    func applyingRedirectDecision(_ redirectRequest: Internals.RedirectRequest) throws -> URLRequest {
        var request = self

        guard let url = URL(string: redirectRequest.url) else {
            throw Internals.RedirectError(.invalidURL(redirectRequest.url))
        }

        // The NIO executor validates the headers of every request it sends, a redirect's
        // included, and these come from a strategy: no more trusted than the caller's own.
        try Internals.HeaderValidation.validate(redirectRequest.headers)

        // The method is written on the request line as it is, and it too comes from a strategy.
        try Internals.MethodValidation.validate(redirectRequest.method)

        request.url = url

        request.httpMethod = redirectRequest.method

        // One by one: `allHTTPHeaderFields = nil` leaves the existing fields where they are, and
        // `addValue` below would then append to them instead of replacing them.
        for name in (request.allHTTPHeaderFields ?? [:]).keys {
            request.setValue(nil, forHTTPHeaderField: name)
        }

        // `addValue`, not `setValue`: a field the strategy answered with twice (two `Accept`
        // lines, say) keeps both, as `HTTPHeaders.build()` does on the NIO side. `URLRequest` has
        // one value per name, so the lines are joined with a comma, which is what the same field
        // lines mean on the wire.
        for (name, value) in redirectRequest.headers {
            request.addValue(value, forHTTPHeaderField: name)
        }

        return request
    }
}

#endif
