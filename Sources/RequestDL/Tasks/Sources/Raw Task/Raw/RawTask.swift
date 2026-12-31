//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import SwiftAsyncStream
import Tracing

#if canImport(FoundationEssentials)
import struct FoundationEssentials.URL
import struct FoundationEssentials.URLComponents
#else
import struct Foundation.URL
import struct Foundation.URLComponents
#endif

struct RawTask<Content: Property>: RequestTask {

    // MARK: - Internal properties

    let content: Content

    /// What the body is chunked by when the request has no ``ReadingMode`` property of its own.
    /// `nil` keeps `RequestConfiguration`'s default.
    ///
    /// A task that reads the whole body into one value passes `.passthrough` here: cutting it into
    /// fixed chunks first, only to join them again, was most of what that read cost.
    let defaultReadingMode: Internals.DownloadStep.ReadingMode?

    // MARK: - Inits

    init(content: Content, defaultReadingMode: Internals.DownloadStep.ReadingMode? = nil) {
        self.content = content
        self.defaultReadingMode = defaultReadingMode
    }

    // MARK: - Internal methods

    func _result(environment: RequestEnvironmentValues) async throws -> AsyncResponse {
        // Resolution hands back its own deadline rather than one built from the result: system
        // proxy/PAC resolution happens inside it, and a deadline created afterwards could not
        // cover it. See `Resolve.buildBoundedByResourceDeadline()`.
        let (resolvedFromProperties, resourceDeadline) = try await surfacingResourceTimeout {
            try await Resolve(
                root: content,
                environment: environment,
                defaultReadingMode: defaultReadingMode
            ).buildBoundedByResourceDeadline()
        }

        // From here on there is a request to describe, so a monitor hears about it, and hears how it
        // ends, whatever stops it: a hook that throws, a pinned executor that cannot run it, a
        // budget that runs out while the client is being made. Only what happens before there is a
        // request at all (resolving the properties) is nobody's execution.
        //
        // How long it may go without a byte moving is counted from the moment the request is handed
        // to an executor, and ends it the same way on every one of them.
        let idle = Internals.IdleDeadline.make(
            nanoseconds: resolvedFromProperties.session.configuration.timeout.idle
        )

        let deadline = resourceDeadline.watching(idle)
        let observer = makeObserver(resolved: resolvedFromProperties, environment: environment, idle: idle)
        let transferControl = makeTransferControl(environment: environment, observer: observer)

        do {
            return try await execute(
                resolvedFromProperties: resolvedFromProperties,
                deadline: deadline,
                observer: observer,
                transferControl: transferControl,
                environment: environment
            )
        } catch {
            observer?.didChange(.failed(error))
            throw error
        }
    }

    private func execute(
        resolvedFromProperties: Resolved,
        deadline: Internals.ResourceDeadline,
        observer: Internals.ExecutionObserver?,
        transferControl: Internals.TransferControl?,
        environment: RequestEnvironmentValues
    ) async throws -> AsyncResponse {
        // Asking for the rest of a download from a saved point changes the request itself, so it is
        // done before anything downstream looks at the configuration, the cache included.
        let (resumed, validateHead) = try Self.applyResumption(
            environment.downloadResumptionStart,
            to: resolvedFromProperties
        )

        // Applying the jar changes the headers, never the URL, so the logger is the same either way
        // and is made first for the jar to say what it left out.
        let logger = Internals.TaskLogger(
            baseURL: resumed.requestConfiguration.baseURL,
            pathComponents: resumed.requestConfiguration.pathComponents,
            logger: environment.logger
        )

        let resolved = Self.applyingCookies(to: resumed, logger: logger)

        // Every step from here to the request itself is raced against the same budget. Each one can
        // block for an unbounded stretch on something the caller can't see (a descriptor hook doing
        // its own I/O, a client cache entry whose `AsyncLock` is held by a slow neighbour, a TLS
        // identity read off disk), and a `.resource` timeout that only started counting once all of
        // that was done would have promised a bound it never had.
        let (resolvedClient, isURLSessionExecutor) = try await surfacingResourceTimeout {
            try await deadline.race {
                try await notifyDescriptorHooks(resolved: resolved, environment: environment)
            }

            // Checked before anything else touches `resolved`: a hard-pinned executor this
            // configuration can't actually run on must fail loudly, not after paying for a
            // logger/client/cache setup nobody will get to use.
            try validateRequiredExecutor(resolved: resolved)

            try await deadline.race {
                try await waitForNetworkPath(resolved: resolved)
            }

            // - Note: `Internals.ClientManager`'s `AsyncLock` is not cancellation aware, so the
            // lock acquisition inside this cannot itself be interrupted. Racing it from out here
            // is still what the caller was promised: the deadline fires and they get their
            // timeout on schedule, rather than waiting on the lock indefinitely.
            return try await deadline.race {
                try await resolveClient(resolved: resolved)
            }
        }

        // An upload that asked to be resumable is sent by a client that does that on top of the
        // one picked for the executor, so every executor gets it the same way.
        let client: any RequestExecutingClient =
            environment.resumableUploadSetup.map {
                ResumableUploadClient(
                    base: resolvedClient,
                    setup: $0,
                    redirectHiddenHeaders: resolved.session.configuration.redirectHiddenHeaders
                )
            }
            ?? resolvedClient

        warnIfConnectTimeoutIsIgnored(
            resolved: resolved,
            isURLSessionExecutor: isURLSessionExecutor,
            logger: logger
        )

        var cacheControl = Internals.CacheControl(
            requestConfiguration: resolved.requestConfiguration,
            dataCache: resolved.dataCache,
            logger: logger
        )

        cacheControl.isURLSessionExecutor = isURLSessionExecutor
        cacheControl.announcedAcceptEncoding = Self.announcedAcceptEncoding(
            of: resolved.session.configuration.decompression,
            isURLSessionExecutor: isURLSessionExecutor
        )
        cacheControl.completenessProbeClient = resolved.requestConfiguration.probesCacheCompleteness ? client : nil

        let idle = transferControl?.observer?.idle
        idle?.start()

        // The wait in line for a connection (`maximumConcurrentConnections`) is the application
        // holding the request back, not the server staying silent, so the executors pause the
        // idle deadline for it: they find it through this task local.
        let (sessionTask, onResponseHead) = try await Internals.IdleDeadline.$queueing.withValue(idle) {
            try await runSession(
                resolved: resolved,
                client: client,
                isURLSessionExecutor: isURLSessionExecutor,
                cacheControl: cacheControl,
                logger: logger,
                deadline: deadline,
                transferControl: transferControl
            )
        }

        idle?.attach(sessionTask.seed)

        // A response served from the cache never reaches an executor, which is where an
        // execution otherwise ends, so it ends here: nothing crossed the network.
        if onResponseHead == nil {
            observer?.didChange(.finished)
        }

        return AsyncResponse(
            seed: sessionTask.seed,
            response: sessionTask.response,
            onResponseHead: onResponseHead,
            validateHead: validateHead,
            deadline: deadline,
            metrics: sessionTask.metrics
        )
    }

    // MARK: - Private static methods, cookies

    /// `resolved` with the `Cookie` header its session's jar owes it, when the session has a jar.
    ///
    /// Done before the cache looks at the request: `Internals.CacheControl` treats a `Cookie` as a
    /// credential, and a response fetched with one must not be found by a request without it.
    ///
    /// A request that already carries a `Cookie` header keeps it as it is (the explicit header
    /// wins over the automatic one, as it does for `User-Agent`). The jar still stores what its
    /// responses set, but it neither adds to that header nor recomputes it on redirects.
    static func applyingCookies(to resolved: Resolved, logger: Internals.TaskLogger? = nil) -> Resolved {
        guard let storage = resolved.session.configuration.cookieStorage else {
            return resolved
        }

        var configuration = resolved.requestConfiguration
        let hasExplicitCookie = configuration.headers.contains(name: "Cookie")

        if !hasExplicitCookie, let url = URL(string: configuration.url) {
            let (value, omission) = storage.cookieHeaderReportingOmission(for: url)

            if let value {
                configuration.headers.add(name: "Cookie", value: value)
            }

            if let omission {
                Self.warnCookiesWereLeftOut(omission, logger: logger)
            }
        }

        configuration.cookies = .init(
            storage: storage,
            managesHeader: !hasExplicitCookie,
            initialCookieHeader: configuration.headers["Cookie"]?.first
        )

        return Resolved(
            session: resolved.session,
            requestConfiguration: configuration,
            dataCache: resolved.dataCache
        )
    }

    /// Cookies the jar holds for the host were not sent: they did not fit in the `Cookie` header.
    /// That is silent to the server, which sees a session that was never set, so it is said here.
    /// Only how many, the limit and the host: never a cookie, name or value.
    private static func warnCookiesWereLeftOut(
        _ omission: Internals.CookieStorage.HeaderOmission,
        logger: Internals.TaskLogger?
    ) {
        logger?.log(
            level: .warning,
            """
            \(omission.count) cookie(s) of the jar for \(omission.host) were not sent: they do not fit \
            in the \(omission.limit) bytes of a `Cookie` header, and the ones with the shortest paths, \
            then the oldest, are left out first. Said once for each set of cookies left out; remove \
            cookies from the jar, or shorten them, to send them.
            """,
            additionalMetadata: [
                "cookies_left_out": .string(String(omission.count)),
                "host": .string(omission.host),
                "header_limit": .string(String(omission.limit)),
            ]
        )
    }

    // MARK: - Private methods, timeouts

    /// `URLSession` has no phase for connecting to limit, so a `Timeout` for
    /// ``Timeout/Source/connect`` does nothing under it, and a request that asked for one should
    /// not find that out by it never firing.
    ///
    /// Not said when `connect` equals `read`: that is what `Timeout(_:for: .all)` sets, and whoever
    /// wrote it did get the part that applies.
    private func warnIfConnectTimeoutIsIgnored(
        resolved: Resolved,
        isURLSessionExecutor: Bool,
        logger: Internals.TaskLogger?
    ) {
        let timeout = resolved.session.configuration.timeout

        guard isURLSessionExecutor, let connect = timeout.connect, connect != timeout.read else {
            return
        }

        logger?.log(
            level: .warning,
            """
            Timeout(_:for: .connect) has no effect on the URLSession executor, which has no phase \
            for connecting to limit. Timeout(_:for: .read) is how long a request may stay silent, \
            on every executor.
            """
        )
    }

    // MARK: - Private static methods, resumption

    /// Turns the request into the one that asks for the rest of a download from `point`, and
    /// returns what checks the answer.
    ///
    /// - Returns: `resolved` untouched and no check when there is no `point`. Otherwise `resolved`
    /// with the request that asks for the rest, and the check the head of the response has to pass
    /// before anything of it is handed on: exactly the rest of the same representation.
    /// - Throws: ``DownloadResumptionError`` with ``DownloadResumptionError/Reason/requestNotResumable``
    /// when the request can't be continued at all: it isn't a `GET`, or it has a `Range` of its own.
    private static func applyResumption(
        _ point: DownloadResumptionPoint?,
        to resolved: Resolved
    ) throws -> (Resolved, (@Sendable (Internals.ResponseHead) throws -> Void)?) {
        guard let point else {
            return (resolved, nil)
        }

        var configuration = resolved.requestConfiguration

        guard
            (configuration.method ?? "GET").uppercased() == "GET",
            !configuration.headers.contains(name: "Range")
        else {
            throw DownloadResumptionError(.requestNotResumable)
        }

        for header in point.plan.requestHeaders(resumingAt: point.offset) {
            configuration.headers.set(name: header.name, value: header.value)
        }

        // A cached copy of the whole resource is not the rest of it.
        configuration.cacheStrategy = .ignoreCachedData

        let plan = point.plan
        let offset = point.offset

        return (
            Resolved(
                session: resolved.session,
                requestConfiguration: configuration,
                dataCache: resolved.dataCache
            ),
            { head in
                do {
                    switch try plan.validate(head, resumingAt: offset) {
                    case .resume:
                        return
                    case .alreadyComplete:
                        throw DownloadResumptionError(.alreadyComplete)
                    }
                } catch let error as Internals.DownloadResumptionMismatchError {
                    throw DownloadResumptionError(error)
                }
            }
        )
    }

    // MARK: - Private methods, setup

    /// Replaces the internal timeout markers with this package's public errors.
    ///
    /// Every phase raced against the `.resource` budget funnels through here, so a blown budget
    /// reads the same to a caller regardless of which phase blew it. So does a request that went
    /// idle before there was a response to read: a revalidation, say, whose server stays silent.
    ///
    /// Not private: unit-tested directly, since reaching the second case through a live request
    /// takes a revalidation that goes quiet.
    func surfacingResourceTimeout<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch is Internals.ResourceTimeoutError {
            throw ResourceTimeoutError()
        } catch is Internals.ReadTimeoutError {
            throw ReadTimeoutError()
        } catch let error as Internals.RedirectError {
            throw RedirectError(error)
        } catch let error as Internals.SOCKSAuthenticationRejectedError {
            throw ProxyAuthorizationError(error)
        } catch let error as Internals.RequestBodyPartUnreadableError {
            throw RequestBodyUnreadableError(error)
        } catch let error as Internals.InvalidHeaderError {
            throw InvalidHeaderError(error)
        } catch let error as Internals.InvalidMethodError {
            throw InvalidMethodError(error)
        }
    }

    /// Hands the exact configuration this request is about to send to every
    /// `description(_:enabled:onDescribe:)` hook queued on `environment`, before anything
    /// downstream gets a chance to fail, so a hook still sees the resolved request even if the
    /// executor check or the request itself doesn't go through.
    private func notifyDescriptorHooks(
        resolved: Resolved,
        environment: RequestEnvironmentValues
    ) async throws {
        for hook in environment.taskDescriptorContextHooks {
            try await hook(
                TaskDescriptorContext(
                    requestConfiguration: resolved.requestConfiguration,
                    formFields: environment.descriptorFormFields?.fields ?? []
                )
            )
        }
    }

    /// A control for this one execution, attached to every `RequestController` queued on
    /// `environment` and carrying its download resumption policy; `nil` when it has neither, which
    /// keeps an execution nobody controls exactly as it was: no control to create, and no change
    /// to how a `.urlSession` upload sends its body.
    ///
    /// An execution that only reconnects a lost download (no controller) is created unable to be
    /// suspended, so asking for resumption alone never changes how a request body is sent.
    private func makeTransferControl(
        environment: RequestEnvironmentValues,
        observer: Internals.ExecutionObserver?
    ) -> Internals.TransferControl? {
        let controllers = environment.requestControllers
        let resumption = environment.downloadResumptionPolicy.resumption

        guard !controllers.isEmpty || resumption != nil || observer != nil else {
            return nil
        }

        let control = Internals.TransferControl(
            resumption: resumption,
            allowsSuspension: !controllers.isEmpty,
            observer: observer,
            resumptionStart: environment.downloadResumptionStart.map {
                Internals.DownloadResumptionStart(plan: $0.plan, offset: $0.offset)
            }
        )

        // Before the controllers are attached: attaching to one that is already suspended
        // suspends the execution, and a monitor must hear it started first.
        observer?.didChange(.started)
        for controller in controllers {
            controller.attach(control)
        }

        return control
    }

    /// Observes this one execution for every `RequestMonitor` queued on `environment`; `nil` when
    /// there is none and no idle deadline to feed, which leaves the execution with nothing to count.
    private func makeObserver(
        resolved: Resolved,
        environment: RequestEnvironmentValues,
        idle: Internals.IdleDeadline?
    ) -> Internals.ExecutionObserver? {
        let monitors = environment.requestMonitors
        let configuration = resolved.requestConfiguration
        let execution = RequestExecution(url: configuration.url, method: configuration.method ?? "GET")

        // A session that was given a metrics factory has its requests observed too, with or
        // without a monitor.
        let reporter = resolved.session.configuration.metricsFactory.map {
            RequestMetricsReporter(factory: $0, execution: execution)
        }

        // Without anything to tell, it is still what feeds the idle deadline.
        guard !monitors.isEmpty || reporter != nil else {
            return idle.map { Internals.ExecutionObserver(idle: $0) }
        }

        let observer = Internals.ExecutionObserver(idle: idle) { event in
            reporter?.receive(event)

            switch event {
            case .progress(let upload, let download):
                for monitor in monitors {
                    if let upload {
                        monitor.request(
                            execution,
                            didUpload: upload.bytes,
                            total: upload.total,
                            of: upload.expected
                        )
                    }

                    if let download {
                        monitor.request(
                            execution,
                            didDownload: download.bytes,
                            total: download.total,
                            of: download.expected
                        )
                    }
                }

            case .state(let state):
                let state = RequestState(state)

                for monitor in monitors {
                    monitor.request(execution, didChange: state)
                }

            case .head:
                // What a monitor hears of the head is in the progress it sets the expectation of.
                break

            case .metrics(let transaction):
                let transaction = RequestMetrics.Transaction(transaction)

                for monitor in monitors {
                    monitor.request(execution, didCollect: transaction)
                }
            }
        }

        observer.expectUpload(configuration.body?.totalSize)
        return observer
    }

    private func validateRequiredExecutor(resolved: Resolved) throws {
        #if canImport(NIOCore)
        guard let requiredExecutor = resolved.session.configuration.requiredExecutor else {
            return
        }
        #else
        // Without the `NIOTransport` trait `.urlSession` is the only executor, whether or not one
        // was pinned: automatic resolution has nothing else to choose. So a field that only NIO
        // honors (a `DNSOverride`, an HTTP/1-only version, ...) would be dropped without a word, and
        // the request would go to the address DNS gives. The pin is what makes that an error, so it
        // is the pin's check that runs.
        let requiredExecutor = Internals.Executor.urlSession
        #endif

        do {
            try resolved.session.configuration.requireExecutor(requiredExecutor)
        } catch let error as Internals.IncompatibleExecutorConfigurationError {
            throw ExecutorRequirementError(error)
        }
    }

    private func waitForNetworkPath(resolved: Resolved) async throws {
        guard let constraints = resolved.session.configuration.networkPathConstraints else {
            return
        }

        do {
            try await Internals.NetworkPathGate.wait(for: constraints)
        } catch let error as Internals.NetworkPathUnsatisfiedError {
            throw NetworkAvailabilityError(error)
        }
    }

    /// `resolvedClient()`, not `client()`, is what makes `preferredExecutor`/
    /// `requiredExecutor` (validated by `validateRequiredExecutor(resolved:)`, for the hard-pin
    /// case) actually decide which backend this request runs over, instead of always the NIO
    /// one.
    ///
    /// `resolvedClient()` returns `Internals.ClientManager.Client` (an enum), not
    /// `any RequestExecutingClient` directly (see that method's own doc comment for why), so
    /// this is the one place that unwraps it into the existential everything below expects.
    ///
    /// Also the one place that knows, concretely, which case was picked, surfaced as
    /// `isURLSessionExecutor` so `executeTraced` can decide whether to drop RequestDL's default
    /// `User-Agent` in favor of URLSession's own native one (see
    /// `RequestConfiguration.dropDefaultUserAgentForNativeReporting()`).
    ///
    /// `.nioTransportServices` never reaches its own case here: `Internals.ClientManager.Client`
    /// only distinguishes `.nio`/`.urlSession`, folding NIOTransportServices into `.nio` since
    /// both share the same `RequestExecutingClient` conformance and differ only in which
    /// `EventLoopGroup` backs them.
    private func resolveClient(
        resolved: Resolved
    ) async throws -> (client: any RequestExecutingClient, isURLSessionExecutor: Bool) {
        do {
            switch try await resolved.session.resolvedClient() {
            #if canImport(NIOCore)
            case .nio(let nioClient):
                return (nioClient, false)
            #endif
            #if canImport(Darwin)
            case .urlSession(let urlSessionClient):
                return (urlSessionClient, true)
            #endif
            }
        } catch let error as Internals.SecureFileLoadError {
            throw SecureFileError(error)
        } catch {
            #if canImport(Darwin)
            if let error = error as? Internals.URLSessionIdentityPolicy.ConfigurationError {
                throw ClientIdentityError(error)
            }
            if let error = error as? Internals.RawBytesIdentityBuilder.Error {
                throw ClientIdentityError(error)
            }
            #endif
            throw error
        }
    }

    /// The `Accept-Encoding` the executor adds on its own for `decompression`, see
    /// `Internals.CacheControl.announcedAcceptEncoding`.
    private static func announcedAcceptEncoding(
        of decompression: Internals.Decompression,
        isURLSessionExecutor: Bool
    ) -> String? {
        #if canImport(Darwin)
        if isURLSessionExecutor {
            return Internals.URLSessionClient.announcedAcceptEncoding(for: decompression)
        }
        #endif

        return decompression.nioAcceptEncoding
    }

    // MARK: - Private methods, session execution

    private typealias OnResponseHead = @Sendable (Result<Internals.ResponseHead, Error>) -> Void

    /// Runs the resolved request to completion, racing it against `deadline` and, only when
    /// `RequestServiceContext` was actually declared, binding `ServiceContext.current` for its
    /// duration.
    ///
    /// Only rebinds the task-local when `RequestServiceContext` was actually declared; leaving
    /// it untouched otherwise preserves whatever `ServiceContext.current` the caller's own task
    /// already carries. `executeTraced(resolved:client:isURLSessionExecutor:cache:logger:transferControl:)` starts
    /// its span reading this same task-local, so both the explicit and the ambient case are picked
    /// up correctly here: there's no `EventLoop` hop between the bind and the read.
    private func runSession(
        resolved: Resolved,
        client: any RequestExecutingClient,
        isURLSessionExecutor: Bool,
        cacheControl: Internals.CacheControl,
        logger: Internals.TaskLogger?,
        deadline: Internals.ResourceDeadline,
        transferControl: Internals.TransferControl?
    ) async throws -> (task: SessionTask, onResponseHead: OnResponseHead?) {
        // A cache hit (the `.task` case below) never reaches the network, so it isn't traced.
        //
        // `@Sendable` because `Internals.ResourceDeadline.race(seed:_:)` below runs it as a real
        // task-group child task when `Timeout(.resource)` is configured, not just called inline
        // in this task; otherwise the race is a plain `await` with no isolation change at all.
        @Sendable
        func executeSessionTask() async throws -> (task: SessionTask, onResponseHead: OnResponseHead?) {
            // The conditional request of a revalidation goes out before there is a request for the
            // idle deadline to cancel, so that request is bounded by it: a server that takes it and
            // never answers ends the execution like one that goes quiet later. Only that request,
            // and not the cache's own reads and writes around it.
            let output: Internals.CacheControl.Output

            if let idle = transferControl?.observer?.idle {
                output = await cacheControl(IdleBoundedClient(client, idle: idle))

                if idle.isExpired {
                    throw Internals.ReadTimeoutError()
                }
            } else {
                output = await cacheControl(client)
            }

            switch output {
            case .task(let task):
                // Served from the cache, so no executor is there to say what was measured: the
                // revalidation that confirmed it, when there was one, and the cache's own.
                for transaction in task.metrics?.transactions() ?? [] {
                    transferControl?.observer?.didCollect(transaction)
                }

                return (task, nil)
            case .cache(let cache, let revalidation, let conditional):
                // The revalidation happened before the request that follows it, and no executor
                // reports it: it is a request the caller did not make.
                for transaction in revalidation {
                    transferControl?.observer?.didCollect(transaction)
                }

                let result = try await Self.executeTraced(
                    resolved: resolved,
                    client: client,
                    isURLSessionExecutor: isURLSessionExecutor,
                    cache: cache,
                    conditional: conditional,
                    logger: logger,
                    transferControl: transferControl
                )

                // The conditional request that asked whether the cache still held, and said it did
                // not, came before this one.
                result.task.metrics?.prepend(revalidation)

                return result
            }
        }

        return try await surfacingResourceTimeout {
            if let serviceContext = resolved.requestConfiguration.serviceContext {
                return try await deadline.race {
                    try await ServiceContext.$current.withValue(serviceContext) {
                        try await executeSessionTask()
                    }
                }
            } else {
                return try await deadline.race(executeSessionTask)
            }
        }
    }

    /// Owns the whole span lifecycle itself (start, header injection, attributes, and end)
    /// rather than handing `tracer` to `async-http-client`'s own `tracing.tracer`. That built-in
    /// instrumentation only starts its span after hopping onto a SwiftNIO `EventLoop`, which loses
    /// Swift's task-locals and makes it structurally impossible for it to see whatever
    /// `ServiceContext` the caller bound. Running the whole thing here, one layer up and entirely
    /// within the caller's own task, sidesteps that.
    ///
    /// A `RequestConfiguration` copy, not a NIO-specific `HTTPClient.Request`: the span context
    /// has to reach the wire for both `.nio` and `.urlSession`, and
    /// `client.execute(configuration:cache:logger:)` (`RequestExecutingClient`, not
    /// `Internals.Session.execute`) is what stays transport-agnostic. Every conformance builds its
    /// own transport request straight from `configuration.headers`, so injecting the span context
    /// here reaches whichever backend `resolvedClient()` picked.
    private static func executeTraced(
        resolved: Resolved,
        client: any RequestExecutingClient,
        isURLSessionExecutor: Bool,
        cache: (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)?,
        conditional: Internals.CacheControl.Conditional? = nil,
        logger: Internals.TaskLogger?,
        transferControl: Internals.TransferControl?
    ) async throws -> (task: SessionTask, onResponseHead: OnResponseHead?) {
        var configuration = resolved.requestConfiguration

        // `.urlSession` reports the system's own `User-Agent` in place of RequestDL's untouched
        // default; see `dropDefaultUserAgentForNativeReporting()`. `.nio` and
        // `.nioTransportServices` write none of their own, so they are given RequestDL's default
        // when the request has no `User-Agent`.
        configuration.applyDefaultUserAgent(isURLSessionExecutor: isURLSessionExecutor)

        try configuration.applyCompression()

        let tracer = resolved.session.configuration.tracer
        let span = startRequestSpan(tracer: tracer, configuration: &configuration)

        do {
            // What goes out again, as it is, when the stored response turns out not to be the
            // answer to the `304`.
            let unconditional = configuration

            // A stored response that is not fresh is asked about with this request: what the
            // origin answers `304` to is the stored response, which `conditional` gives in its
            // place.
            for header in conditional?.headers ?? [] {
                configuration.headers.add(name: header.name, value: header.value)
            }

            // The end of a `304` is kept back until what stands in for it is decided: if it has to be
            // made again, it is the same execution going on, with its deadline and its observer.
            let observer = conditional == nil ? nil : transferControl?.observer
            observer?.holdEndOfNotModified()

            var task = try await client.execute(
                configuration: configuration,
                decompression: resolved.session.configuration.decompression,
                cache: cache,
                logger: logger,
                transferControl: transferControl
            )

            // A write that succeeded makes what is stored for its URL out of date. It is removed
            // before the caller has the head, so a request made after this one returned never
            // finds it. An error leaves the resource as it was.
            if configuration.invalidatesStoredResponse {
                let dataCache = resolved.dataCache
                let url = configuration.url

                task = SessionTask(
                    seed: task.seed,
                    response: task.response.observingHead { head in
                        if (200..<400).contains(head.status.code) {
                            await dataCache.remove(forKey: url)
                        }
                    },
                    metrics: task.metrics
                )
            }

            if let conditional {
                let metrics = task.metrics
                let replays = ReplaySeeds()
                let network = task.seed

                // One seed for what the caller holds: ending it ends the request, and whatever
                // stood in for its `304`, for as long as the caller reads. Held by the closure
                // below alone, a replay ended with the response that was handed out and not
                // with the bytes taken from it.
                //
                // A response that goes away before its `304` was read ends what was held back: as
                // served when it is let go, as the failure it is when it is cancelled (a resource
                // timeout included). The read timeout cannot end it: it does not run while the end
                // of the `304` is held, and before the head nothing is held.
                let seed = Internals.TaskSeed(
                    cancel: {
                        network()
                        replays.cancel()

                        observer?.resolveNotModified(.failed(Internals.TaskCancelledError()))
                    },
                    release: {
                        replays.drop()
                        observer?.resolveNotModified(.served)
                    }
                )

                task = SessionTask(
                    seed: seed,
                    response: task.response.replacingNotModified { head in
                        do {
                            // Nothing is served or made again for a response that was cancelled.
                            try replays.throwIfCancelled(timedOut: observer?.idle)

                            let (response, seed) = try await conditional.notModified(head, metrics)
                            replays.hold(seed)
                            observer?.resolveNotModified(.served)
                            return response
                        } catch is CachedResponseUnavailableError {
                            // The `304` is not about anything that can be given (it came from
                            // where the request was sent on to, or from another entity, or the
                            // stored response is gone): the request is made again, as the caller
                            // made it, and goes on where this one was. It goes out with the headers
                            // the first one had, a `Cookie` included as it was worked out before the
                            // `304` could change what the jar holds.
                            do {
                                try replays.throwIfCancelled(timedOut: observer?.idle)

                                // Whoever reads the response being cancelled is cancelling this.
                                try _Concurrency.Task.checkCancellation()
                                observer?.resolveNotModified(.resend)

                                // The wait for a connection is not idle time, as it is not for the
                                // first request.
                                let retry = try await Internals.IdleDeadline.$queueing.withValue(observer?.idle) {
                                    try await client.execute(
                                        configuration: unconditional,
                                        decompression: resolved.session.configuration.decompression,
                                        cache: cache,
                                        logger: logger,
                                        transferControl: transferControl
                                    )
                                }

                                if let metrics, let retried = retry.metrics {
                                    metrics.follow(retried)
                                }

                                replays.hold(retry.seed)
                                return retry.response
                            } catch {
                                // Nothing reports the end of a request that never got to exist.
                                observer?.didChange(.failed(error))
                                throw error
                            }
                        } catch {
                            observer?.resolveNotModified(.failed(error))
                            throw error
                        }
                    },
                    metrics: metrics
                )
            }

            return (task, { result in endRequestSpan(span, with: result) })
        } catch {
            span.recordError(error)
            span.setStatus(.init(code: .error))
            span.end()
            throw error
        }
    }

    /// Holds the seeds of what stood in for a `304`: the stored response, or the request made
    /// again.
    private final class ReplaySeeds: @unchecked Sendable {

        private let lock = SwiftAsyncStream.Lock()
        private var seeds: [Internals.TaskSeed] = []
        private var wasCancelled = false

        /// A seed that comes after the cancellation is ended at once: nothing is left to read it.
        func hold(_ seed: Internals.TaskSeed) {
            let isCancelled = lock.withLock { () -> Bool in
                guard !wasCancelled else {
                    return true
                }

                seeds.append(seed)
                return false
            }

            if isCancelled {
                seed()
            }
        }

        /// - Throws: What a response that was cancelled ends with, so that nothing is served or
        /// made again for it: the read timeout when that is what cancelled it.
        func throwIfCancelled(timedOut idle: Internals.IdleDeadline?) throws {
            guard lock.withLock({ wasCancelled }) else {
                return
            }

            throw idle?.isExpired == true ? Internals.ReadTimeoutError() : Internals.TaskCancelledError()
        }

        /// Lets go of what is held, which ends it the way letting go of a response does.
        func drop() {
            lock.withLock { seeds = [] }
        }

        func cancel() {
            let held = lock.withLock { () -> [Internals.TaskSeed] in
                wasCancelled = true
                defer { seeds = [] }
                return seeds
            }

            for seed in held {
                seed()
            }
        }
    }

    // MARK: - Private static methods, tracing

    /// Starts the request span, sets its request-side attributes, and injects it into
    /// `configuration.headers` as W3C trace headers: everything the span needs before the
    /// request actually goes out on the wire.
    ///
    /// Not `private`: unit-tested directly against a recording tracer, since the only other way
    /// to reach it is a live request with a real tracer configured.
    static func startRequestSpan(
        tracer: any Tracer,
        configuration: inout RequestConfiguration
    ) -> any Span {
        let method = configuration.method ?? "GET"
        let span = tracer.startSpan(method, ofKind: .client)

        span.attributes["http.request.method"] = SpanAttribute.string(method)

        let url = configuration.url

        if let redactedURL = redactedURL(url) {
            span.attributes["url.full"] = SpanAttribute.string(redactedURL)
        }

        setURLAttributes(on: span, url: url)

        if let body = configuration.body {
            span.attributes["http.request.body.size"] = SpanAttribute.int64(Int64(body.totalSize))
        }

        tracer.inject(span.context, into: &configuration.headers, using: HTTPHeadersInjector())
        return span
    }

    /// The value `url.full` carries on the span: the request URL with its query string and any
    /// userinfo removed.
    ///
    /// Same reasoning as `setURLAttributes` leaving `url.query` out: query strings routinely
    /// carry tokens and PII, and `user`/`password` always do. Emitting the whole URL verbatim
    /// under a different attribute name would make that omission meaningless, since the span
    /// would still carry the query string in full.
    ///
    /// A URL `URLComponents` can't parse gets no `url.full` at all rather than an unredacted one:
    /// what can't be taken apart can't be redacted, and a span attribute is worth less than the
    /// secret it would otherwise leak.
    private static func redactedURL(_ url: String) -> String? {
        guard var components = URLComponents(string: url) else {
            return nil
        }

        components.query = nil
        components.user = nil
        components.password = nil

        return components.string
    }

    /// Mirrors what async-http-client's own built-in tracing sets on the request span as of
    /// https://github.com/swift-server/async-http-client/pull/906. `url.query` is deliberately
    /// left out, since query strings can carry tokens/PII that shouldn't end up on a span by
    /// default.
    private static func setURLAttributes(on span: any Span, url: String) {
        guard let components = URLComponents(string: url) else {
            return
        }

        if let scheme = components.scheme {
            span.attributes["url.scheme"] = SpanAttribute.string(scheme)

            if let host = components.host {
                span.attributes["server.address"] = SpanAttribute.string(host)
            }

            if let port = components.port ?? defaultPort(forScheme: scheme) {
                span.attributes["server.port"] = SpanAttribute.int64(Int64(port))
            }
        }

        if !components.path.isEmpty {
            span.attributes["url.path"] = SpanAttribute.string(components.path)
        }
    }

    /// The port implied by `scheme` when the URL itself doesn't specify one; mirrors
    /// `async-http-client`'s own `DeconstructedURL`/`Scheme.defaultPort`, so `server.port` on the
    /// span still gets a value for the common `http://example.com` (no explicit port) case.
    private static func defaultPort(forScheme scheme: String) -> Int? {
        switch scheme.lowercased() {
        case "http": 80
        case "https": 443
        default: nil
        }
    }

    private static func endRequestSpan(_ span: any Span, with result: Result<Internals.ResponseHead, Error>) {
        switch result {
        case .success(let head):
            span.attributes["http.response.status_code"] = SpanAttribute.int64(
                Int64(head.status.code)
            )
            span.attributes["network.protocol.version"] = SpanAttribute.string(
                "\(head.version.major).\(head.version.minor)"
            )

            if head.status.code >= 400 {
                span.setStatus(.init(code: .error))
            }
        case .failure(let error):
            span.recordError(error)
            span.setStatus(.init(code: .error))
        }

        span.end()
    }
}

extension RawTask {

    /// Resolves `content` and hands the result to `descriptor`, without executing a request.
    ///
    /// Not part of the `_result(environment:)` chain: like `RequestTask.result()`'s own default
    /// (`_result(environment: RequestEnvironmentValues())`), this is an entry point, not
    /// something nested inside another task's `.environment()`.
    ///
    /// `descriptorFormFields` is set on that fresh environment and threaded through
    /// `Resolve.init(root:environment:)` into `_PropertyInputs.environment`, which is how
    /// `FormNode` (the only node that needs to know a description pass is running, since it's
    /// the only place per-field structure would otherwise be lost to multipart flattening)
    /// receives it: captured by `Form`/`FormGroup`'s own `_makeProperty` at construction time,
    /// not read from inside `make()` itself (nodes have no `environment` of their own to read
    /// there).
    ///
    /// `partiallyBuild()`, unlike `build()`, never constructs an `Internals.Session` or resolves
    /// a client, which is exactly right here: nothing about producing a description touches the
    /// network.
    func description<Descriptor: TaskDescriptor>(_ descriptor: Descriptor) async throws -> Descriptor.Output {
        let formFieldBox = DescriptorFormFieldBox()

        var environment = RequestEnvironmentValues()
        environment.descriptorFormFields = formFieldBox

        let (_, make) = try await Resolve(root: content, environment: environment).partiallyBuild()

        return try await descriptor.describe(
            TaskDescriptorContext(
                requestConfiguration: make.requestConfiguration,
                formFields: formFieldBox.fields
            )
        )
    }
}

/// Carries the started span into the outgoing request's headers.
///
/// `set`, not `add`: a caller forwarding an upstream request's own `traceparent` through
/// ``HeaderGroup``/``CustomHeader`` would otherwise leave two `traceparent` field lines on the
/// wire, and the W3C Trace Context spec requires a receiver to treat that as invalid and
/// discard it, losing the trace entirely. The span this injector was handed is the one that
/// describes *this* request, so it replaces whatever was declared rather than joining it.
private struct HTTPHeadersInjector: Injector {

    func inject(_ value: String, forKey key: String, into headers: inout HTTPHeaders) {
        headers.set(name: key, value: value)
    }
}
