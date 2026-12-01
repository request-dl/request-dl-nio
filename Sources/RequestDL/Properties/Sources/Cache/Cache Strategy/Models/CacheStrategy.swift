//
// See LICENSE for this package's licensing information.
//

/// A cache strategy enumeration that represents different strategies for handling cached data.
///
/// A stored response is fresh for as long as the server said (`max-age`, or `Expires`), or, when it
/// said nothing, for a tenth of the time since the resource last changed (`Last-Modified` against
/// `Date`) and at most a day. One with neither is never fresh. An error response (`404`, `410`, ...)
/// is stored and reused only when it declares its own lifetime.
///
/// The names are not URLSession's: ``returnCachedDataElseLoad`` is not `.returnCacheDataElseLoad`
/// (which serves a response whatever its age), and what it does with a stale response is described
/// there.
public enum CacheStrategy: Sendable, Hashable {

    /// Ignores cached data and always performs a fresh load from the source.
    case ignoreCachedData

    /// Reloads and revalidates cached data.
    ///
    /// The stored response is confirmed with the origin first, with a `HEAD` request that carries
    /// its `ETag` and `Last-Modified` as `If-None-Match` and `If-Modified-Since`, and used if the
    /// origin says it did not change (`304`, or the same validators and `Content-Length`), whatever
    /// its freshness. One with no validator is loaded again, without the `HEAD`.
    ///
    /// A server that does not answer `HEAD`, or a URL signed for `GET` only, costs a `HEAD` and
    /// then the full load, and so does one whose `HEAD` states another `Content-Length` than its
    /// `GET` (some send none, or `0`, for `HEAD`): the stored response is not confirmed by a `HEAD`
    /// that disagrees on its size.
    case reloadAndValidateCachedData

    /// Returns cached data if it is fresh, otherwise performs a load from the source.
    ///
    /// A response that is not fresh is not used, but it is kept, for ``useCachedDataOnly`` to give
    /// if the load fails.
    ///
    /// A response that is not fresh and has an `ETag` or a `Last-Modified` is asked about by the
    /// request that loads it, with `If-None-Match` and `If-Modified-Since`: a `304` is answered
    /// with the stored response (with its stored status, a `200` for a stored `200`, its body and
    /// the headers the `304` carried), and any other answer is the response and replaces it.
    ///
    /// One with neither validator is loaded as it was. A response with an `ETag` and nothing that
    /// says how long it lasts is asked about every time.
    ///
    /// A request that has `If-None-Match`, `If-Modified-Since`, `If-Match`, `If-Unmodified-Since`,
    /// `If-Range` or `Range` of its own is not given a stored response, nor asked about it: what it
    /// is told is the origin's answer to those.
    ///
    /// This is URLSession's `.useProtocolCachePolicy`, not its `.returnCacheDataElseLoad`, which
    /// serves a stored response whatever its age: there is no strategy here that does, other than
    /// ``useCachedDataOnly``, which never loads.
    case returnCachedDataElseLoad

    /// Uses only cached data and doesn't make any network requests.
    ///
    /// Whatever is stored is given, however old: the freshness of the response is not looked at, and
    /// it is not removed for its age. The one exception is a stale response that must be
    /// validated before it is used (`must-revalidate`, or `no-cache`): it is not given, and is not
    /// removed either. When nothing usable is stored the request fails with ``EmptyCachedDataError``.
    case useCachedDataOnly
}
