//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.ProcessInfo
#endif

#if canImport(NIOCore)

/// `.nio` and `.nioTransportServices` write no `User-Agent` of their own, and a server that wants
/// one (the GitHub API answers `403`) refuses the request. A request with none is sent with
/// RequestDL's default; one that has its own keeps it; `.urlSession` is not touched, it sends the
/// system's.
struct RawTaskDefaultUserAgentTests {

    private func receivedUserAgent(
        executor: TransferTestExecutor,
        userAgent: UserAgentHeader?
    ) async throws -> String? {
        let server = try await ScriptedServer { _ in .ok() }

        _ = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/ua")

            executor.pinnedSession

            if let userAgent {
                userAgent
            }
        }
        .result()

        let received = server.requests.first?.header("User-Agent")
        await server.shutdown()

        return received
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func dataTask_whenTheRequestHasNoUserAgent_nioSendsTheDefault(executor: TransferTestExecutor) async throws {
        let received = try await receivedUserAgent(executor: executor, userAgent: nil)

        #expect(received == ProcessInfo.processInfo.userAgent)
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func dataTask_whenTheCallerSetsAUserAgent_nioKeepsIt(executor: TransferTestExecutor) async throws {
        let received = try await receivedUserAgent(executor: executor, userAgent: UserAgentHeader("MyApp/3.2"))

        #expect(received == "MyApp/3.2")
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func dataTask_whenTheCallerAsksForTheDefault_nioSendsItOnce(executor: TransferTestExecutor) async throws {
        let received = try await receivedUserAgent(executor: executor, userAgent: UserAgentHeader())

        #expect(received == ProcessInfo.processInfo.userAgent)
    }

    #if canImport(Darwin)
    /// Nothing changes under `.urlSession`: with none, the system's own report, which is not
    /// RequestDL's.
    @Test
    func dataTask_whenTheRequestHasNoUserAgent_urlSessionSendsTheSystemsOwn() async throws {
        let received = try await receivedUserAgent(executor: .urlSession, userAgent: nil)

        #expect(received != nil)
        #expect(received != ProcessInfo.processInfo.userAgent)
        #expect(received?.contains("CFNetwork") == true)
    }

    @Test
    func dataTask_whenTheCallerSetsAUserAgent_urlSessionKeepsIt() async throws {
        let received = try await receivedUserAgent(executor: .urlSession, userAgent: UserAgentHeader("MyApp/3.2"))

        #expect(received == "MyApp/3.2")
    }
    #endif

    // MARK: - What the default says

    /// A version that is not there is not made up: `app Linux/6.8.0`, not `app/1.0.0 Linux/6.8.0`.
    @Test
    func userAgent_whenTheApplicationHasNoVersion_doesNotMakeOneUp() {
        let processInfo = ProcessInfo.processInfo
        let identifier = processInfo.applicationIdentifier

        if let version = processInfo.applicationVersion {
            #expect(processInfo.userAgent.hasPrefix("\(identifier)/\(version) "))
        } else {
            #expect(processInfo.userAgent.hasPrefix("\(identifier) "))
            #expect(!processInfo.userAgent.contains("\(identifier)/"))
            #expect(!processInfo.userAgent.contains("1.0.0"))
        }
    }

    @Test
    func addDefaultUserAgentIfMissing_whenOneIsThereInAnotherCase_leavesItAlone() {
        var configuration = RequestConfiguration()
        configuration.headers.set(name: "user-agent", value: "lower/1")

        configuration.addDefaultUserAgentIfMissing()

        #expect(configuration.headers["User-Agent"] == ["lower/1"])
    }

    @Test
    func addDefaultUserAgentIfMissing_whenNoneIsThere_addsTheDefault() {
        var configuration = RequestConfiguration()

        configuration.addDefaultUserAgentIfMissing()

        #expect(configuration.headers["User-Agent"] == [ProcessInfo.processInfo.userAgent])
    }
}

#endif
