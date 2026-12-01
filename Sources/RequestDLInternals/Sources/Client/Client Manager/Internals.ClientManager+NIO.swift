//
// See LICENSE for this package's licensing information.
//

// This whole extension is the `.nio`/`.nioTransportServices` half of `Internals.ClientManager`
// (see its own doc comment below), so none of it exists at all without NIO.
#if canImport(NIOCore)

import NIOCore
import SwiftAsyncStream

/// The `.nio`/`.nioTransportServices` half of `Internals.ClientManager`, split out from the main
/// declaration (which stays in `Internals.ClientManager.swift`, alongside the shared table/lock
/// bookkeeping and the `.urlSession` half) because this half, and only this half, needs
/// `NIOCore.EventLoopGroup`/`Internals.Client`.
///
/// Reaches into the main declaration's `lock`/`tableLock`/`_table`/`_reusableItem(id:sessionConfiguration:)`,
/// none of which are `private` for exactly this reason: Swift has no "private to this type across
/// files" access level, so `internal` (the default) is as narrow as they can be while still being
/// reachable here.
extension Internals.ClientManager {

    package func client(
        provider: SessionProvider,
        sessionConfiguration: Internals.Session.Configuration
    ) async throws -> Internals.Client {
        try await _nioClient(
            provider: provider,
            sessionConfiguration: sessionConfiguration,
            isCompatibleWithNetworkFramework: sessionConfiguration.isCompatibleWithNetworkFramework
        )
    }

    /// Shared body for `client(provider:sessionConfiguration:)` and
    /// `resolvedClient(provider:sessionConfiguration:)`'s `.nio`/`.nioTransportServices` branch:
    /// the two differ only in *how* they decide `isCompatibleWithNetworkFramework` (the
    /// `enableNetworkFramework` flag directly, vs. `resolveExecutor()`'s own answer), never in
    /// what happens once that's decided.
    ///
    /// Not `fileprivate`: `resolvedClient(provider:sessionConfiguration:)`, in the main
    /// declaration's file, calls this too.
    func _nioClient(
        provider: SessionProvider,
        sessionConfiguration: Internals.Session.Configuration,
        isCompatibleWithNetworkFramework: Bool
    ) async throws -> Internals.Client {
        let options = SessionProviderOptions(
            isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework
        )

        let sessionProviderID = provider.uniqueIdentifier(with: options)

        // A configuration that can never be pooled has nothing to look up in the table and nothing
        // to add to it, so there is nothing for ``lock`` to order. It is skipped, so that building
        // one such client (an event loop group that may have to be created, a TLS configuration)
        // does not make every other session's resolution wait behind it.
        guard sessionConfiguration.isPoolable else {
            try Task.checkCancellation()

            return try await _newNIOClient(
                id: sessionProviderID,
                provider: provider,
                options: options,
                sessionConfiguration: sessionConfiguration,
                isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework
            )
        }

        return try await lock.withLock {
            // `AsyncLock` never aborts acquisition, so a task cancelled while queued behind
            // a cleanup sweep would otherwise still pay for (or trigger) client creation and
            // go on to fire a request nobody wants anymore. Checked first, before touching
            // the table, so a cancelled caller does no work at all here.
            try Task.checkCancellation()

            // `withLock` rather than a manual lock and unlock pair with a return in the
            // middle of it, which balances today and stops balancing on the next edit.
            if case .nio(let client) = tableLock.withLock({
                _reusableItem(id: sessionProviderID, sessionConfiguration: sessionConfiguration)
            }) {
                return client
            }

            return try await _newNIOClient(
                id: sessionProviderID,
                provider: provider,
                options: options,
                sessionConfiguration: sessionConfiguration,
                isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework
            )
        }
    }

    private func _newNIOClient(
        id: String,
        provider: SessionProvider,
        options: SessionProviderOptions,
        sessionConfiguration: Internals.Session.Configuration,
        isCompatibleWithNetworkFramework: Bool
    ) async throws -> Internals.Client {
        let eventLoopGroupToken = await Internals.EventLoopGroupManager.shared.provider(
            provider,
            with: options
        )

        return try _createNewClient(
            id: id,
            provider: provider,
            eventLoopGroupToken: eventLoopGroupToken,
            sessionConfiguration: sessionConfiguration,
            isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework
        )
    }

    /// - Warning: Lockless with respect to `tableLock`, which it takes itself.
    fileprivate func _createNewClient(
        id: String,
        provider: SessionProvider,
        eventLoopGroupToken: Internals.EventLoopGroupToken,
        sessionConfiguration: Internals.Session.Configuration,
        isCompatibleWithNetworkFramework: Bool
    ) throws -> Internals.Client {
        let output = try sessionConfiguration.build(
            isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework
        )
        let throttledExecutor = self.throttledExecutor(
            provider: provider,
            maximumConcurrentConnections: sessionConfiguration.maximumConcurrentConnections
        )

        // The token, not just the group: `.shared(_:)` means the client doesn't own the group,
        // and `Internals.EventLoopGroupManager`'s table can drop its own reference at any point.
        // Holding the token is what keeps the loops alive for as long as this client needs them.
        #if canImport(Darwin)
        let client = Internals.Client(
            eventLoopGroupProvider: .shared(eventLoopGroupToken.group),
            configuration: output.httpClientConfiguration,
            localIdentityHandle: output.localIdentityHandle,
            identityOrigins: output.identityOrigins,
            throttledExecutor: throttledExecutor,
            eventLoopGroupToken: eventLoopGroupToken,
            acceptEncoding: sessionConfiguration.decompression.nioAcceptEncoding
        )
        #else
        let client = Internals.Client(
            eventLoopGroupProvider: .shared(eventLoopGroupToken.group),
            configuration: output.httpClientConfiguration,
            identityOrigins: output.identityOrigins,
            throttledExecutor: throttledExecutor,
            eventLoopGroupToken: eventLoopGroupToken,
            acceptEncoding: sessionConfiguration.decompression.nioAcceptEncoding
        )
        #endif

        // A configuration that can never be pooled (`isPoolable == false`) is not tracked: nothing
        // could ever be handed this entry again, so it would only sit in the table, with its whole
        // connection pool and TLS context, until the idle sweep or the `maximumCount` ceiling got
        // to it. The caller owns that client instead, and `Internals.Client` is what keeps it alive
        // for as long as a request is using it (see `Internals.Client.execute(request:delegate:logger:)`)
        // and shuts it down in `deinit` once nothing is, whether the request completed, failed or
        // was cancelled, or never got as far as being sent.
        guard sessionConfiguration.isPoolable else {
            return client
        }

        // Pooled clients are also owned by the table, which is what keeps one alive between requests.
        let evicted = tableLock.withLock {
            var items = _table[id] ?? []

            items.append(
                .createNew(
                    sessionConfiguration: sessionConfiguration,
                    client: .nio(client)
                )
            )

            _table[id] = items

            return _evictIfNeeded(protecting: .nio(client))
        }

        // Dropped off `tableLock`, see `_evictIfNeeded(protecting:)`.
        withExtendedLifetime(evicted) {}

        return client
    }
}

#endif
