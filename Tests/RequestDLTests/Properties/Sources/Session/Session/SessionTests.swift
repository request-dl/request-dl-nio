//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing
import Tracing

@testable import RequestDL

#if canImport(NIOCore)
import NIOPosix
#endif

struct SessionTests {

    @Test
    func session_whenInitAsDefault_shouldBeValid() async throws {
        // Given
        let property = Session()
        let configuration = Internals.Session.Configuration()

        // When
        let resolved = try await resolve(TestProperty { property })
        let sut = resolved.session.configuration

        // Then
        #expect(sut.connectionPool == configuration.connectionPool)
        #expect(sut.redirectConfiguration == nil)
        #expect(sut.timeout.connect == configuration.timeout.connect)
        #expect(sut.timeout.read == configuration.timeout.read)
        #expect(sut.proxy == configuration.proxy)
        #expect(
            String(describing: sut.decompression) == String(describing: configuration.decompression)
        )
        #expect(sut.connectionPool == configuration.connectionPool)
        #expect(sut.allowsCellularAccess == nil)
        #expect(sut.allowsExpensiveNetworkAccess == nil)
        #expect(sut.allowsConstrainedNetworkAccess == nil)
        #expect(sut.waitsForConnectivity == nil)
        #expect(sut.multipathServiceType == .none)
        #expect(sut.networkPathConstraints == nil)
    }

    @Test
    func session_whenInitWithIdentifier_shouldBeValid() async throws {
        // Given
        let property = Session("other", numberOfThreads: 10)
        let options = SessionProviderOptions(
            isCompatibleWithNetworkFramework: true
        )

        // When
        let sut = property.provider

        // Then
        #if canImport(Darwin)
        #expect(sut.uniqueIdentifier(with: options) == "NTW.other.10")
        #else
        #expect(sut.uniqueIdentifier(with: options) == "other.10")
        #endif
        #expect(sut is Internals.IdentifiedSessionProvider)
    }

    /// The client table is shared by every executor, and the event loop group table by the two NIO
    /// ones, and the prefix of an executor's entry is part of the key. An identifier that starts
    /// like a prefix (`Session("NTW.api")`) must not name the entry of another session on another
    /// executor (`Session("api")` on `.nioTransportServices`).
    @Test
    func session_whenTheIdentifierStartsLikeAnExecutorPrefix_neverNamesAnotherEntry() throws {
        let identifiers = [
            "api", "NTW.api", "URLSession.api", "id:api", "id:NTW.api", "id:URLSession.api", "id:id:api",
            "NTW.NTW.api", "URLSession.NTW.api", "NTW.URLSession.api",
        ]

        var owners: [String: String] = [:]

        for identifier in identifiers {
            let provider = Session(identifier, numberOfThreads: 1).provider

            var keys = [
                ("nio", provider.uniqueIdentifier(with: .init(isCompatibleWithNetworkFramework: false)))
            ]

            #if canImport(Darwin)
            let transport = provider.uniqueIdentifier(with: .init(isCompatibleWithNetworkFramework: true))
            keys.append(("nioTransportServices", transport))
            keys.append(("urlSession", "URLSession." + keys[0].1))
            #endif

            for (executor, key) in keys {
                let owner = "\(identifier) on \(executor)"

                #expect(owners[key] == nil, "\(owner) and \(owners[key] ?? "") share the key \(key)")
                owners[key] = owner
            }
        }
    }

    @Test
    func session_whenTheIdentifierStartsNormally_keepsItsIdentifier() throws {
        let provider = Session("api", numberOfThreads: 3).provider

        #expect(provider.uniqueIdentifier(with: .init(isCompatibleWithNetworkFramework: false)) == "api.3")
    }

    // `Session.init(_ eventLoopGroup:)` only exists under `canImport(NIOCore)`: there is no
    // caller-supplied-`EventLoopGroup` notion at all without NIOCore.
    #if canImport(NIOCore)
    @Test
    func session_whenInitWithEventLoopGroup_shouldBeValid() async throws {
        // Given
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let property = Session(eventLoopGroup)
        let options = SessionProviderOptions(
            isCompatibleWithNetworkFramework: true
        )

        // When
        let sut = property.provider

        // Then
        #expect(sut.uniqueIdentifier(with: options) == String(describing: ObjectIdentifier(eventLoopGroup)))
        #expect(sut.group(with: .init(isCompatibleWithNetworkFramework: true)) === eventLoopGroup)
    }
    #endif

    @Test
    func session_whenWaitsForConnectivity_shouldBeValid() async throws {
        // Given
        let waitsForConnectivity = true

        let property = Session()
            .waitsForConnectivity(waitsForConnectivity)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.waitsForConnectivity == waitsForConnectivity)
    }

    @Test
    func session_whenAllowsCellularAccess_shouldBeValid() async throws {
        // Given
        let allowsCellularAccess = false

        let property = Session()
            .allowsCellularAccess(allowsCellularAccess)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.allowsCellularAccess == allowsCellularAccess)
    }

    @Test
    func session_whenAllowsExpensiveNetworkAccess_shouldBeValid() async throws {
        // Given
        let allowsExpensiveNetworkAccess = false

        let property = Session()
            .allowsExpensiveNetworkAccess(allowsExpensiveNetworkAccess)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.allowsExpensiveNetworkAccess == allowsExpensiveNetworkAccess)
    }

    @Test
    func session_whenAllowsConstrainedNetworkAccess_shouldBeValid() async throws {
        // Given
        let allowsConstrainedNetworkAccess = false

        let property = Session()
            .allowsConstrainedNetworkAccess(allowsConstrainedNetworkAccess)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.allowsConstrainedNetworkAccess == allowsConstrainedNetworkAccess)
    }

    @Test
    func session_whenMultipathServiceType_shouldBeValid() async throws {
        // Given
        let multipathServiceType = Session.MultipathServiceType.handover

        let property = Session()
            .multipathServiceType(multipathServiceType)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.multipathServiceType == multipathServiceType.build())
    }

    @Test
    func session_whenCollectDNSMetrics_shouldBeValid() async throws {
        // Given
        let property = Session()
            .collectDNSMetrics()

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.collectDNSMetrics == true)
    }

    @Test
    func session_whenCollectDNSMetricsDisabledAfterEnabled_shouldBeOff() async throws {
        // Given
        let property = Session()
            .collectDNSMetrics()
            .collectDNSMetrics(false)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.collectDNSMetrics == false)
    }

    @Test
    func session_whenCollectDNSMetricsNotSet_shouldBeOffByDefault() async throws {
        // When
        let resolved = try await resolve(TestProperty { Session() })

        // Then: reporting it changes how names are resolved, so it is opt-in.
        #expect(resolved.session.configuration.collectDNSMetrics == false)
    }

    @Test
    func session_whenMaxConnectionsPerHost_shouldBeValid() async throws {
        // Given
        let maximumConnections = 10

        let property = Session()
            .maximumConnectionsPerHost(maximumConnections)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            resolved.session.configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit
                == maximumConnections
        )
    }

    @Test
    func session_whenMaxConcurrentConnections_shouldBeValid() async throws {
        // Given
        let maximumConcurrentConnections = 4

        let property = Session()
            .maximumConcurrentConnections(maximumConcurrentConnections)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            resolved.session.configuration.maximumConcurrentConnections == maximumConcurrentConnections
        )
    }

    @Test
    func session_whenDisableRedirect_shouldBeValid() async throws {
        // Given
        let property = Session()
            .disableRedirect()

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        guard let redirectConfiguration = resolved.session.configuration.redirectConfiguration else {
            Issue.record("Redirect Configuration is nil")
            return
        }

        #expect(
            redirectConfiguration == .disallow
        )
    }

    @Test
    func session_whenEnableRedirect_shouldBeValid() async throws {
        // Given
        let max = 1_000
        let cycles = true

        let property = Session()
            .enableRedirectFollow(max: max, allowCycles: cycles)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        guard let redirectConfiguration = resolved.session.configuration.redirectConfiguration else {
            Issue.record("Redirect Configuration is nil")
            return
        }

        #expect(
            redirectConfiguration
                == .follow(
                    max: max,
                    allowCycles: cycles
                )
        )
    }

    @Test
    func session_whenRedirectStrategy_shouldBeValid() async throws {
        // Given
        struct DummyStrategy: RedirectStrategy {
            func redirectDecision(for context: RedirectContext) throws -> RedirectDecision {
                .doNotFollow
            }
        }

        let property = Session()
            .redirectStrategy(DummyStrategy())

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        guard let redirectConfiguration = resolved.session.configuration.redirectConfiguration else {
            Issue.record("Redirect Configuration is nil")
            return
        }

        guard case .strategy = redirectConfiguration else {
            Issue.record("Expected .strategy, got \(redirectConfiguration)")
            return
        }
    }

    @Test
    func session_whenOnRedirect_shouldBeValid() async throws {
        // Given
        let property = Session()
            .onRedirect { _ in .doNotFollow }

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        guard let redirectConfiguration = resolved.session.configuration.redirectConfiguration else {
            Issue.record("Redirect Configuration is nil")
            return
        }

        guard case .strategy = redirectConfiguration else {
            Issue.record("Expected .strategy, got \(redirectConfiguration)")
            return
        }
    }

    @Test
    func session_whenDecompressionDisabled_shouldBeValid() async throws {
        // Given
        let property = Session()
            .disableDecompression()

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.decompression == .disabled)
    }

    @Test
    func session_whenDecompressionAlgorithms_shouldBeValid() async throws {
        // Given
        let decompressionLimit = Session.DecompressionLimit.ratio(5_000)
        let property = Session()
            .decompressionAlgorithms([.gzip, .deflate], limit: decompressionLimit)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            resolved.session.configuration.decompression
                == .enabled(
                    algorithms: [
                        InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm()),
                        InternalsDecompressionAlgorithmAdapter(algorithm: DeflateAlgorithm()),
                    ],
                    limit: decompressionLimit.build()
                )
        )
    }

    @Test
    func session_whenDecompressionAlgorithmsLimitNone_shouldBeValid() async throws {
        // Given
        let decompressionLimit = Session.DecompressionLimit.none
        let property = Session()
            .decompressionAlgorithms([.gzip], limit: decompressionLimit)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            resolved.session.configuration.decompression
                == .enabled(
                    algorithms: [InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm())],
                    limit: decompressionLimit.build()
                )
        )
    }

    @Test
    func session_whenDecompressionAlgorithmsLimitSize_shouldBeValid() async throws {
        // Given
        let decompressionLimit = Session.DecompressionLimit.size(1_024)
        let property = Session()
            .decompressionAlgorithms([.gzip], limit: decompressionLimit)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            resolved.session.configuration.decompression
                == .enabled(
                    algorithms: [InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm())],
                    limit: decompressionLimit.build()
                )
        )
    }

    @Test
    func session_whenDecompressionAlgorithmsEmpty_isDisabled() async throws {
        // Given
        let property = Session()
            .decompressionAlgorithms([])

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.decompression == .disabled)
    }

    // Compression moved off `Session` entirely. See `CompressionEnvironmentTests` for its
    // coverage now that it's environment/`Payload`-driven instead.

    // `.nioTransportServices` only exists under `canImport(NIOCore)`.
    #if canImport(NIOCore)
    @Test
    func session_whenPreferredExecutor_shouldBeValid() async throws {
        // Given
        let property = Session()
            .preferredExecutor(.nioTransportServices)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.preferredExecutor == .nioTransportServices)
        #expect(resolved.session.configuration.requiredExecutor == nil)
    }

    // `httpVersion(_:)` only exists under `canImport(NIOCore)`: `.http1Only` has no `URLSession`
    // equivalent, so no executor could honor it in a build without NIO.
    @Test
    func session_whenHTTPVersionNotSet_shouldBeNil() async throws {
        // When
        let resolved = try await resolve(TestProperty { Session() })

        // Then
        #expect(resolved.session.configuration.httpVersion == nil)
    }

    @Test(arguments: [Session.HTTPVersion.http1Only, .automatic])
    func session_whenHTTPVersion_shouldBeValid(version: Session.HTTPVersion) async throws {
        // Given
        let property = Session()
            .httpVersion(version)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.httpVersion == version.build())
    }

    @Test
    func session_whenHTTPVersionSetTwice_shouldKeepLast() async throws {
        // Given
        let property = Session()
            .httpVersion(.http1Only)
            .httpVersion(.automatic)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.httpVersion == .automatic)
    }

    @Test
    func session_whenHTTP1Only_shouldBeIncompatibleWithURLSession() async throws {
        // Given
        let property = Session()
            .httpVersion(.http1Only)
            .requiredExecutor(.urlSession)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(throws: Internals.IncompatibleExecutorConfigurationError.self) {
            try resolved.session.configuration.requireExecutor(.urlSession)
        }
    }

    @Test
    func session_whenHTTPVersionAutomatic_shouldNotContainURLSessionReason() async throws {
        // Given
        let property = Session()
            .httpVersion(.automatic)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(
            !resolved.session.configuration.urlSessionIncompatibilityReasons()
                .contains(.http1OnlyUnderURLSession)
        )
    }
    #endif

    @Test
    func session_whenRequiredExecutor_shouldBeValid() async throws {
        // Given
        let property = Session()
            .requiredExecutor(.urlSession)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect(resolved.session.configuration.requiredExecutor == .urlSession)
        #expect(resolved.session.configuration.preferredExecutor == nil)
    }

    @Test
    func session_whenTracerDefault_shouldBeNoOp() async throws {
        // Given
        let property = Session()

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect((resolved.session.configuration.tracer as? NoOpTracer) != nil)
    }

    @Test
    func session_whenTracerSet_shouldBeValid() async throws {
        // Given
        let tracer = RecordingTracer()

        let property = Session()
            .tracer(tracer)

        // When
        let resolved = try await resolve(TestProperty { property })

        // Then
        #expect((resolved.session.configuration.tracer as? RecordingTracer) != nil)

        // `async-http-client`'s own built-in tracing is always suppressed; RequestDL owns the
        // span lifecycle itself, in `RawTask.result()`, using `resolved.session.configuration
        // .tracer` directly. `Internals.Session.Configuration.build()`, which actually builds
        // the `HTTPClient.Configuration` this checks, only exists under `canImport(NIOCore)`.
        #if canImport(NIOCore)
        let builtTracer = try resolved.session.configuration.build().httpClientConfiguration.tracing.tracer
        #expect((builtTracer as? NoOpTracer) != nil)
        #endif
    }

    @Test
    func session_whenNeverBody_shouldBeNever() async throws {
        // Given
        let property = Session()

        // Then
        try await assertNever(property.body)
    }

    @Test
    func session_whenCollidesPrefersLastDeclared() async throws {
        // Given
        let property = TestProperty {
            Session()
                .decompressionAlgorithms([.gzip], limit: .size(200))
            Session()
                .waitsForConnectivity(true)
        }

        // When
        let resolved = try await resolve(property)

        // Then
        #expect(
            resolved.session.configuration.decompression
                == .enabled(
                    algorithms: [InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm())],
                    limit: .size(200)
                )
        )
        #expect(resolved.session.configuration.waitsForConnectivity == true)
    }
}

private struct RecordingTracer: Tracer, Sendable {

    func startSpan<Instant: TracerInstant>(
        _ operationName: String,
        context: @autoclosure () -> ServiceContext,
        ofKind kind: SpanKind,
        at instant: @autoclosure () -> Instant,
        function: String,
        file fileID: String,
        line: UInt
    ) -> NoOpTracer.NoOpSpan {
        NoOpTracer.NoOpSpan(context: context())
    }

    func forceFlush() {}

    func inject<Carrier, Inject>(_ context: ServiceContext, into carrier: inout Carrier, using injector: Inject)
    where Inject: Injector, Carrier == Inject.Carrier {}

    func extract<Carrier, Extract>(_ carrier: Carrier, into context: inout ServiceContext, using extractor: Extract)
    where Extract: Extractor, Carrier == Extract.Carrier {}
}
