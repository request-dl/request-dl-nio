//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Testing

@testable import RequestDL

/// The executors a test against a local TLS server runs on, pinned with `requiredExecutor`.
enum TLSTestExecutor: CaseIterable, CustomTestStringConvertible, Sendable {
    case nio
    #if canImport(Darwin)
    case nioTransportServices
    case urlSession
    #endif

    /// The executors built on SwiftNIO.
    static var nioCases: [Self] {
        #if canImport(Darwin)
        [.nio, .nioTransportServices]
        #else
        [.nio]
        #endif
    }

    var value: Session.Executor {
        switch self {
        case .nio: .nio
        #if canImport(Darwin)
        case .nioTransportServices: .nioTransportServices
        case .urlSession: .urlSession
        #endif
        }
    }

    var testDescription: String {
        switch self {
        case .nio: "nio"
        #if canImport(Darwin)
        case .nioTransportServices: "nioTransportServices"
        case .urlSession: "urlSession"
        #endif
        }
    }
}

#endif
