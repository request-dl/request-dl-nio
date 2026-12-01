# Roadmap after 4.6.0

This file lists what may come after 4.6.0. Nothing here is promised, and no item has a date.

An item under "4.6.x" is a small change that a minor line can take without a design. An item under "4.7" changes the API or needs a design first. Each line says what the user sees.

The items were checked against the code of 4.6.0 and its release notes. What 4.6.0 already did is not repeated here.

## 4.6.x

Cache

- **A POST, PUT or DELETE removes the stored response of the same URL.** Today a `GET` after a `POST` can still return the old body from the cache.
- **A redirected response is stored under its final URL.** Today a `GET` that went through a redirect never produces a cache hit, so the chain is followed again every time.

Redirects

- **`.urlSession` returns the 3xx when `Location` is not a URL**, as `.nio` does. Today `.urlSession` fails with a system error that depends on the text.

Resumable uploads

- **A tus `423 Locked` is retried.** Today it ends the upload. tusd 2.x never sends it, so this matters little.
- **`Retry-After` is read, with a cap.** Today the wait between attempts is fixed.
- **A creation request is retried** on a 5xx or a network error. Today one failed creation ends the upload.
- **`Upload-Offset: +10` is refused.** Today it is read as 10.
- **A `HEAD` 403 and a `PATCH` 403 are treated the same way.** Today the two give different results.
- **An IETF upload that is given up is deleted on the server.** Today the server keeps it until it expires.

Proxy

- **`ALL_PROXY` is read**, and an empty variable no longer hides the other spelling of the same variable.
- **`no_proxy` matches the way curl does** for the cases 4.6.0 did not cover.
- **`.nio` forwards a plain `http://` request through an HTTP proxy**, instead of sending `CONNECT :80`. Some proxies refuse that.
- **`.urlSession` sends the proxy credentials for `http://` targets.**

Network

- **A request that fails on a dead pooled connection is tried again for safe methods.** Today the caller sees the error.

Connection cap

- **A later `Session()` or `Configured` no longer resets the cap of a named provider.**

## 4.7

- **A package split, so that a `.urlSession`-only consumer does not download NIO.** Traits do not shrink SwiftPM resolution: with `traits: []` the checkouts still hold about 1.0 GB, because the dependencies are declared whatever the trait. A separate package or product set would keep NIO, the forks and their dependencies out of an Apple-only app.
- **The fork identity fix.** Two new repositories, `request-dl/rdl-async-http-client` and `request-dl/rdl-swift-nio-extras`, with renamed modules. A graph that also holds the upstream packages would then resolve both, with no silent swap. The code is ready and the work is suspended; the README warning stays until it lands.
- **A sync of the forks with upstream.** The forks carry changes upstream does not have. Merging upstream releases on a schedule would bring their fixes and keep the diff small.
- **A connection cap object.** One object names a cap, so two sessions share a cap on purpose and never by accident. The draft is `design-4.7/CAP-SCOPE_PROPOSAL.md`. The cap counts requests, not connections, and the name should say so.
- **Revalidation with a conditional `GET`.** 4.6.0 does this for a stale `returnCachedDataElseLoad` entry. `reloadAndValidateCachedData` still sends a `HEAD`, which costs two round trips when the resource changed.
- **A rework of `DataCache` removal by date.** A read that took an entry from disk can put it back after the removal (V-CR-1). The cost is one more request, or a stale entry served offline with `.useCachedDataOnly`. The rework should also keep a dated removal from deleting an older write.
- **A configurable retry schedule.** For resumable uploads and for `RetryPolicy`: delays, a cap, `Retry-After`, and which errors and methods may be retried. Today the upload delay is fixed at 1 s, and `RetryPolicy` retries every error for every method, with no jitter.
- **An early `2xx` on an upload can be told apart from a finished one.** The connection is released since 4.6.0. A "body fully sent" signal would let the caller choose what an early answer means.
- **Resumable uploads follow the current IETF draft version.** 4.6.0 sends version 9 as written in the code. Servers that take other versions still need `.tus`.
- **Decompression on by default, with a size limit.** Today it is off, and `.urlSession` sends `Accept-Encoding: identity`.
- **A TLS proxy.** An `https://` proxy is refused in 4.6.0. AsyncHTTPClient has no TLS-to-proxy path, so this needs work in the fork.
- **A `Content-Encoding` header is dropped when a redirect turns a POST into a GET.** Today it is kept.

## Decided to keep

These were compared with the market and kept on purpose. They stay documented.

- A `304` and a `305` are not followed. curl follows any 3xx that has a `Location`.
- A header marked `hiddenOnRedirect` is refused in background downloads. A real background session forwards `X-Api-Key` across origins, which is the leak the refusal prevents.
- The set of statuses that a resumable upload retries.
- A request with credentials receives the anonymous cache entry unless a `CacheIdentity` separates them. The documentation says so.
- Heuristic freshness and the cache directives that are not implemented.
- The package identity of `swift-async-stream`.
- No option to leave out the default `User-Agent` on `.nio` and `.nioTransportServices`.
- The default proxy port differs between the environment (8080) and `curl -x` (1080). Both are kept and the difference is documented.
