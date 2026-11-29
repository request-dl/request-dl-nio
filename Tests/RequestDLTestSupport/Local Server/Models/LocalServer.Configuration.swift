//
// See LICENSE for this package's licensing information.
//

extension LocalServer {

    struct Configuration: Sendable, Hashable {

        static var standard: Configuration {
            .init(
                host: "localhost",
                port: 8888,
                option: .none
            )
        }

        // Own configuration (so its own server) for LocalServerConcurrencyTests, paired with `ServerManager.stress`
        // (see LocalServer.swift) so its 200-connection burst binds its own server/event loop
        // group instead of competing with every other LocalServer-backed suite for `.standard`.
        static var stress: Configuration {
            .init(
                host: "localhost",
                port: 8889,
                option: .none
            )
        }

        let host: String

        /// Tells servers apart: two configurations with the same host, `port` and `option` are one
        /// server, and different ones are different servers. It is not where the server listens
        /// (with `NIOCore` the system picks that: see ``LocalServer/port``), so build URLs from
        /// ``LocalServer/baseURL``, never from this number.
        let port: UInt
        let option: TLSOption
    }
}
