//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.URL
import struct Foundation.URLComponents
#endif

struct FlexibleURLNode: PropertyNode {

    let url: String

    func make(_ make: inout Make) async throws {
        // `Character.isWhitespace` already covers newlines, so this is the whole of
        // `.whitespacesAndNewlines` without needing `Foundation.CharacterSet`.
        let normalized = url.trimming(where: \.isWhitespace)

        // Only the part before any query/fragment can carry a `scheme://authority`: RFC 3986's
        // grammar puts `"?"`/`"#"` after the authority, never inside it. Searching the *whole*
        // string for `"://"` would misclassify an ordinary relative path whose query value happens
        // to contain it, e.g. `"/search?redirect=http://evil.example.com"`, as a full URL. That
        // would take the `processFullURL` branch below, which, since this string has no `host` once
        // parsed, leaves `baseURL` untouched but appends with `fromStart: true` instead of
        // `fromStart: false`, prepending this node's path ahead of whatever the tree already
        // contributed.
        let structuralEnd = normalized.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? normalized.endIndex
        let isFullURL = normalized[..<structuralEnd].contains("://")

        if isFullURL, URLUserInfo.isPresent(in: normalized) {
            throw FlexibleURLError(context: .userInfoNotAllowed, url: redactedURL)
        }

        if isFullURL {
            guard let url = URL(string: normalized) else {
                throw FlexibleURLError(context: .invalidURL, url: redactedURL)
            }

            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw FlexibleURLError(context: .invalidURL, url: redactedURL)
            }

            try processFullURL(components: components, into: &make.requestConfiguration)
        } else {
            let needsSeparator = !["/", "?"].contains(where: normalized.starts(with:))
            let placeholderURLString = "https://placeholder.com\(needsSeparator ? "/": "")\(normalized)"

            guard let components = URLComponents(string: placeholderURLString) else {
                throw FlexibleURLError(context: .invalidURL, url: redactedURL)
            }

            try appendPathAndQueries(components: components, into: &make.requestConfiguration, fromStart: false)
        }
    }

    // MARK: - Private Methods

    /// `url` for an error: its user name and password are not for a log.
    private var redactedURL: String {
        URLUserInfo.redacting(url: url)
    }

    private func processFullURL(components: URLComponents, into request: inout RequestConfiguration) throws {
        if let host = components.host {
            request.baseURL = try constructBaseURLString(from: components, host: host)
        }

        try appendPathAndQueries(components: components, into: &request, fromStart: true)
    }

    private func appendPathAndQueries(
        components: URLComponents,
        into request: inout RequestConfiguration,
        fromStart: Bool
    ) throws {
        let newPathComponents = pathComponents(from: components)

        if !newPathComponents.isEmpty {
            if fromStart {
                request.pathComponents = newPathComponents + request.pathComponents
            } else {
                request.pathComponents += newPathComponents
            }
        }

        if fromStart {
            request.queries = queries(from: components) + request.queries
        } else {
            request.queries += queries(from: components)
        }
    }
}

extension FlexibleURLNode {

    fileprivate func constructBaseURLString(from components: URLComponents, host: String) throws -> String {
        // `components.host` is percent-decoded: `"attacker.com%23.good.com"` is
        // `"attacker.com#.good.com"` in it. Put as is in the base URL, which is parsed again when
        // the request is built, that `#` (or `/`, `?`, `@` from `%2F`, `%3F`, `%40`) would end the
        // host and send the request to `attacker.com`, whatever a caller that validated the host
        // of `URL(string:)` saw. Same check as `BaseURL`.
        guard !URLHost.hasUserInfo(decoded: host) else {
            throw FlexibleURLError(context: .userInfoNotAllowed, url: redactedURL)
        }

        guard URLHost.isWellFormed(decoded: host) else {
            throw FlexibleURLError(context: .invalidHost, url: redactedURL)
        }

        var fullHost = host
        if let port = components.port {
            // See `Internals.URLPortValidation`: the number that does not fit in 16 bits is the
            // one that ends the process on `.nio`.
            guard Internals.URLPortValidation.isValid(port: port) else {
                throw FlexibleURLError(context: .invalidURL, url: redactedURL)
            }

            fullHost += ":\(port)"
        }

        let scheme = components.scheme ?? "https"
        return "\(scheme)://\(fullHost)"
    }

    /// - Important: `percentEncodedPath`, not `path`. The decoded path turned `%2F` into a
    /// separator (another resource), `%25` into a bare `%` that was then trimmed away and `%2e%2e`
    /// into `..`. `RequestConfiguration.url` takes a component as the text of the path, with the
    /// escapes it already carries.
    fileprivate func pathComponents(from components: URLComponents) -> [String] {
        let path = components.percentEncodedPath

        var splitComponents = Array(
            path
                .split(separator: "/")
                .lazy
                .filter { !$0.isEmpty }
                .map(String.init)
        )

        if path.hasSuffix("/") {
            if !splitComponents.isEmpty {
                splitComponents[splitComponents.count - 1] += "/"
            } else if path == "/" {
                splitComponents.append("/")
            }
        }

        return splitComponents
    }

    /// - Important: `percentEncodedQueryItems`, not `queryItems`. `RequestConfiguration.url`
    /// joins query items as-is, expecting them already percent encoded, so the decoded form
    /// turned `q=a%26b` into `q=a&b` (two parameters), `%3D` into a live `=`, and `%2B` into a
    /// `+` a server reads as a space.
    ///
    /// A bare `name` (`?uploads`) has a `nil` value and stays bare, while `name=` has an empty one
    /// and keeps its `=`: they are different queries, and a presigned URL signs the exact bytes.
    fileprivate func queries(from components: URLComponents) -> [QueryItem] {
        components.percentEncodedQueryItems?.map { item in
            item.value.map { QueryItem(name: item.name, value: $0) } ?? QueryItem(name: item.name)
        } ?? []
    }
}
