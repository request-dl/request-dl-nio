//
// See LICENSE for this package's licensing information.
//

import Logging
import RequestDLInternals

protocol SecureConnectionCollectorPropertyNode: Sendable {

    func make(_ collector: inout SecureConnectionNode.Collector) throws
}

protocol SecureConnectionPropertyNode: Sendable {

    func make(_ secureConnection: inout Internals.SecureConnection) throws
}

struct SecureConnectionNode: PropertyNode {

    struct Collector: Sendable {

        // MARK: - Internal properties

        var certificateChain: [Internals.Certificate]?

        var trustRoots: [Internals.Certificate]?

        var additionalTrustRoots: [Internals.Certificate]?

        // MARK: - Private properties

        fileprivate var secureConnection: Internals.SecureConnection

        // MARK: - Inits

        fileprivate init(_ secureConnection: Internals.SecureConnection) {
            self.secureConnection = secureConnection
        }

        // MARK: - Internal methods

        func callAsFunction<Value>(_ keyPath: KeyPath<Self, Value>) -> Internals.SecureConnection {
            var secureConnection = secureConnection

            switch keyPath {
            case \.certificateChain:
                setCertificateChain(&secureConnection)
            case \.trustRoots:
                setTrustRoots(&secureConnection)
            case \.additionalTrustRoots:
                setAdditionalTrustRoots(&secureConnection)
            default:
                setCertificateChain(&secureConnection)
                setTrustRoots(&secureConnection)
                setAdditionalTrustRoots(&secureConnection)
            }

            return secureConnection
        }

        // MARK: - Private methods

        private func setCertificateChain(_ secureConnection: inout Internals.SecureConnection) {
            if let certificateChain {
                secureConnection.certificateChain = .certificates(certificateChain)
            }
        }

        private func setTrustRoots(_ secureConnection: inout Internals.SecureConnection) {
            if let trustRoots {
                secureConnection.trustRoots = .certificates(trustRoots)
            }
        }

        private func setAdditionalTrustRoots(_ secureConnection: inout Internals.SecureConnection) {
            if let additionalTrustRoots {
                var sc_additionalTrustRoots = secureConnection.additionalTrustRoots ?? []
                sc_additionalTrustRoots.append(.certificates(additionalTrustRoots))
                secureConnection.additionalTrustRoots = sc_additionalTrustRoots
            }
        }
    }

    struct Contains: Sendable {

        // MARK: - Private properties

        fileprivate let source: Source

        // MARK: - Internal methods

        func callAsFunction<Property>(_ type: Property.Type) -> Bool {
            switch source {
            case .collectorNode(let property):
                return property is Property
            case .node(let property):
                return property is Property
            }
        }
    }

    struct Passthrough: Sendable {

        // MARK: - Private properties

        fileprivate let source: Source

        // MARK: - Internal methods

        func callAsFunction(_ collector: inout Collector) throws {
            switch source {
            case .node(let node):
                try node.make(&collector.secureConnection)
            case .collectorNode(let node):
                try node.make(&collector)
            }
        }
    }

    fileprivate enum Source: Sendable {
        case collectorNode(SecureConnectionCollectorPropertyNode)
        case node(SecureConnectionPropertyNode)
    }

    // MARK: - Internal properties

    var contains: Contains {
        .init(source: source)
    }

    var passthrough: Passthrough {
        .init(source: source)
    }

    // MARK: - Private properties

    private let source: Source
    private let logger: Logger?

    // MARK: - Inits

    init(_ node: SecureConnectionCollectorPropertyNode, logger: Logger?) {
        self.source = .collectorNode(node)
        self.logger = logger
    }

    init(_ node: SecureConnectionPropertyNode, logger: Logger?) {
        self.source = .node(node)
        self.logger = logger
    }

    // MARK: - Internal methods

    func make(_ make: inout Make) async throws {
        // Certificates, trust roots, TLS settings, and so on don't require an enclosing
        // `SecureConnection` to attach to: the base is created lazily, right here, the first
        // time any of them is actually resolved. `SecureConnection` itself is just one more way
        // to reach this same point (its own `Node` conforms to `SecureConnectionPropertyNode`
        // too), not the only one.
        let secureConnection = make.sessionConfiguration.secureConnection ?? .init()

        var collector = secureConnection.collector()
        try passthrough(&collector)
        make.sessionConfiguration.secureConnection = collector(\.self)
    }
}

// MARK: - Internals.SecureConnection extension

extension Internals.SecureConnection {

    func collector() -> SecureConnectionNode.Collector {
        .init(self)
    }

    /// `.verification(.none)` opts out of trust evaluation altogether. NIOSSL and URLSession never
    /// run the pin check then (`build()` installs no NIOSSL verification callback under `.none`,
    /// and `ServerTrustPolicy` returns before evaluating), while Network.framework still runs the
    /// whole evaluation: chain, host name and pins.
    var pinsAreIgnoredWithoutCertificateVerification: Bool {
        // Spelled out: a bare `.none` here would match the optional's own `nil` (no verification
        // configured at all) instead of `CertificateVerification.none`.
        guard certificateVerification == Internals.CertificateVerification.none else {
            return false
        }

        return !(tlsPins ?? []).isEmpty
    }
}
