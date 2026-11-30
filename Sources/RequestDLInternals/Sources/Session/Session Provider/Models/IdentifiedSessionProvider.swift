//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)
import NIOCore
import NIOPosix

#if canImport(Darwin)
import NIOTransportServices
#endif
#endif

extension Internals {

    package struct IdentifiedSessionProvider: SessionProvider {

        // MARK: - Internal properties

        package var id: String {
            "\(storedID).\(numberOfThreads)"
        }

        package let numberOfThreads: Int

        // MARK: - Private properties

        private let storedID: String

        // MARK: - Inits

        package init(id: String, numberOfThreads: Int) {
            self.storedID = id
            self.numberOfThreads = numberOfThreads
        }

        // MARK: - Internal methods

        /// What names this provider's group and clients apart from every other one's, per executor.
        ///
        /// The Network.framework one is `NTW.` and the id, and the `.urlSession` client table adds
        /// `URLSession.` in front of the plain one. The id is whatever the user wrote, so one that
        /// starts with either prefix would name the same entry as another session on the other
        /// executor: `Session("NTW.api")` on `.nio` and `Session("api")` on
        /// `.nioTransportServices` both gave `NTW.api.1`, and the second got the first one's event
        /// loop group, of the wrong kind. The plain identifier of an id that starts like that gets
        /// `id:` in front, and so does one that starts with `id:`, which keeps the mapping
        /// one-to-one.
        package func uniqueIdentifier(with options: SessionProviderOptions) -> String {
            #if canImport(Darwin)
            if options.isCompatibleWithNetworkFramework {
                return "NTW." + id
            }
            #endif
            return Self.reservedPrefixes.contains(where: id.hasPrefix) ? "id:" + id : id
        }

        private static let reservedPrefixes = ["NTW.", "URLSession.", "id:"]

        #if canImport(NIOCore)
        /// The one provider that constructs a group of its own rather than borrowing one, and so
        /// the one whose groups `Internals.EventLoopGroupManager` may shut down when it evicts
        /// them. Every distinct `Session(_:numberOfThreads:)` identifier produces another set of
        /// OS threads here; without that, nothing in the process ever reclaims them.
        package var createsGroup: Bool { true }

        package func group(with options: SessionProviderOptions) -> any EventLoopGroup {
            #if canImport(Darwin)
            if options.isCompatibleWithNetworkFramework {
                return NIOTSEventLoopGroup(loopCount: numberOfThreads, defaultQoS: .default)
            }
            #endif
            return MultiThreadedEventLoopGroup(numberOfThreads: numberOfThreads)
        }
        #endif
    }
}

// MARK: - SessionProvider extension

extension SessionProvider where Self == Internals.IdentifiedSessionProvider {

    package static func identified(_ id: String, numberOfThreads: Int) -> Internals.IdentifiedSessionProvider {
        Internals.IdentifiedSessionProvider(
            id: id,
            numberOfThreads: numberOfThreads
        )
    }
}
