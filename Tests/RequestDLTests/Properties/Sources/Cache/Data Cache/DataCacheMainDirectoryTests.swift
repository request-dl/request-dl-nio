//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.ProcessInfo
import struct Foundation.Data
import struct Foundation.URL
import struct Foundation.UUID
#endif

/// A request builds the cache it may use before it knows whether it uses it. The directory of the
/// application's own cache is the same every time, so it is worked out once.
struct DataCacheMainDirectoryTests {

    @Test
    func mainTemporaryURL_isWhatTheSuiteNameOfTheApplicationResolvesTo() {
        // Given: the old body of `mainTemporaryURL()`, as the oracle.
        let oracle = DataCache.temporaryURL(suiteName: ProcessInfo.processInfo.applicationIdentifier)

        // Then
        #expect(DataCache.mainTemporaryURL() == oracle)
        #expect(DataCache.mainTemporaryURL() == DataCache.mainTemporaryURL())
    }

    @Test
    func main_isTheCacheOfTheMainDirectory() {
        // Given
        let oracle = DataCache(url: DataCache.temporaryURL(suiteName: ProcessInfo.processInfo.applicationIdentifier))

        // Then
        #expect(DataCache.main().storage === oracle.storage)
        #expect(DataCache.main() == oracle)
        #expect(DataCache.main() == DataCache.shared)
        #expect(DataCache.main().directoryURL == oracle.directoryURL)
        #expect(DataCache.main().storage === DataCache().storage)
    }

    @Test
    func configuration_withoutDirectory_buildsTheMainCache() {
        #expect(Internals.CacheConfiguration().build(logger: nil).storage === DataCache.shared.storage)

        var configuration = Internals.CacheConfiguration()
        configuration.directory = .main

        #expect(configuration.build(logger: nil).storage === DataCache.shared.storage)
    }

    /// The old `build(logger:)`, kept as the oracle: the same cache, capacities and key as before.
    private func oldBuild(_ configuration: Internals.CacheConfiguration) -> DataCache {
        let directoryURL: URL

        switch configuration.directory ?? .main {
        case .main:
            directoryURL = DataCache.mainTemporaryURL()
        case .custom(let suiteName):
            directoryURL = DataCache.temporaryURL(suiteName: suiteName)
        case .url(let url):
            directoryURL = url
        }

        let dataCache = DataCache(url: directoryURL, logger: nil)
        let floor: Int64 = 1_024 * 1_024 * 2

        func resolve(_ requested: Int64?, _ defaultValue: Int64) -> Int64 {
            guard let requested, requested > .zero else {
                return max(defaultValue, floor)
            }

            return requested
        }

        dataCache.memoryCapacity = resolve(configuration.memoryCapacity, dataCache.memoryCapacity)
        dataCache.diskCapacity = resolve(configuration.diskCapacity, dataCache.diskCapacity)

        if let encryptionKey = configuration.encryptionKey {
            dataCache.encryptionKey = encryptionKey
        }

        return dataCache
    }

    private static let capacities: [Int64?] = [nil, 0, -5, 1, 4_096, 3 * 1_024 * 1_024, 90 * 1_024 * 1_024]

    /// Not for the main directory: it is the one `DataCache.shared` uses, and a capacity of a few
    /// bytes or a key set on it would be felt by every other test.
    @Test(arguments: [0, 1])
    func configuration_withCapacitiesAndDirectories_buildsWhatItBuiltBefore(_ kind: Int) throws {
        for memory in Self.capacities {
            for disk in Self.capacities {
                // Given: two directories that are the same shape and nothing else, one for each.
                let id = UUID().uuidString

                func make(_ name: String) -> Internals.CacheConfiguration {
                    var configuration = Internals.CacheConfiguration()
                    configuration.memoryCapacity = memory
                    configuration.diskCapacity = disk
                    configuration.encryptionKey = DataCache.EncryptionKey(Data(repeating: 7, count: 32))

                    switch kind {
                    case 0:
                        configuration.directory = .custom("\(name)-\(id)")
                    default:
                        configuration.directory = .url(
                            DataCache.temporaryURL(suiteName: "\(name)-url-\(id)")
                        )
                    }

                    return configuration
                }

                // When
                let before = oldBuild(make("old"))
                let after = make("new").build(logger: nil)

                // Then
                #expect(after.memoryCapacity == before.memoryCapacity)
                #expect(after.diskCapacity == before.diskCapacity)
                #expect(after.encryptionKey == before.encryptionKey)
                #expect(after.directoryURL.lastPathComponent.hasPrefix("new"))
            }
        }
    }
}
