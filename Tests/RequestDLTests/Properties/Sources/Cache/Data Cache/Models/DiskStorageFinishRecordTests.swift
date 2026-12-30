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
import struct Foundation.Data
import struct Foundation.Date
import struct Foundation.URL
#endif

/// What finishing a write costs, and what it still has to do: it used to read the names of the
/// whole cache directory, and ask the file system about each one, for every write.
struct DiskStorageFinishRecordTests {

    private func response(key: String, date: Date) -> CachedResponse {
        CachedResponse(
            response: .init(
                url: "https://example.com/\(key)",
                status: .init(code: 200, reason: "OK"),
                version: .init(minor: 1, major: 1),
                headers: [],
                isKeepAlive: true
            ),
            policy: .disk,
            date: date
        )
    }

    /// Writes `key` through `storage` as the cache does: allocate, write, close, finish. Returns
    /// the directory it was written to.
    @discardableResult
    private func write(
        _ key: String,
        date: Date = Date(),
        finishing: Bool = true,
        through storage: DiskStorage
    ) async throws -> URL {
        var (buffer, _, written) = await storage.allocateBuffer(
            key: key,
            cachedResponse: response(key: key, date: date),
            contentLength: 0,
            maximumCapacity: .max,
            // What the cache hands over from its own count, so that the write does not measure the
            // directory to make room, which is not what these tests are about.
            knownUsage: 0
        )

        await buffer?.writeData(Data([0x1]))
        try? await buffer?.close()

        let url = try #require(written)

        if finishing {
            await storage.finishRecord(at: url)
        }

        return url
    }

    private func recordDirectories(in directoryURL: URL) async throws -> [String] {
        try await Internals.directoryEntryNames(atPath: directoryURL.filePath.string)
            .filter { $0.hasSuffix(".cached") }
    }

    // MARK: - What a write costs

    /// The brief of this test: the reads of the directory that a write makes do not grow with the
    /// number of entries in it. Counted, not timed: a time depends on the runner.
    ///
    /// Before, every write read the names of the whole directory (one read per write, and a
    /// `lstat` per entry in it), so this counts 1,000 reads for 1,000 writes.
    @Test
    func finishRecord_whenTheCacheGrows_readsTheDirectoryNoMoreOftenThanItDidWithFewEntries() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            // An interval nothing reaches, so that only what the writes need is counted.
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)

            for index in 0..<100 {
                try await write("key-\(index)", through: storage)
            }

            let readsWithFewEntries = storage.directoryReadCount

            for index in 100..<1_000 {
                try await write("key-\(index)", through: storage)
            }

            // Then: nine times the writes, and the same number of reads: the one that found what
            // was in the directory to begin with.
            #expect(readsWithFewEntries == 1)
            #expect(storage.directoryReadCount == readsWithFewEntries)

            let directories = try await recordDirectories(in: directoryURL)
            #expect(directories.count == 1_000)
        }
    }

    @Test
    func finishRecord_whenAKeyIsWrittenAgain_removesWhatItReplacedWithoutReadingTheDirectory() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let now = Date()

            // Given: the directory was read once, by the first write.
            for age in [30.0, 20.0, 10.0, 0.0] {
                try await write("key", date: now.addingTimeInterval(-age), through: storage)
            }

            // Then: one directory is left, the newest, and the directory was read once.
            let directories = try await recordDirectories(in: directoryURL)
            #expect(directories.count == 1)
            #expect(storage.directoryReadCount == 1)
            #expect(await storage["key"]?.cachedResponse.date == now)
        }
    }

    // MARK: - What it still does

    /// A write that is still going on, older than the one that finishes, is replaced like any
    /// other directory of the key: it is not finished, and it is not the one the key holds.
    @Test
    func finishRecord_whenAnOlderWriteOfTheKeyIsStillGoingOn_removesItToo() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let now = Date()

            let older = try await write("key", date: now.addingTimeInterval(-10), finishing: false, through: storage)
            let newer = try await write("key", date: now, finishing: false, through: storage)

            await storage.finishRecord(at: newer)

            #expect(!(await older.isReachable))
            #expect(await newer.isReachable)
        }
    }

    /// A directory that is newer than the one that finishes belongs to a write that will replace
    /// it, or that did and was finished first. It is not taken.
    @Test
    func finishRecord_whenANewerWriteOfTheKeyExists_keepsIt() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let now = Date()

            let newer = try await write("key", date: now, through: storage)
            let older = try await write("key", date: now.addingTimeInterval(-10), through: storage)

            #expect(await newer.isReachable)
            #expect(await older.isReachable)
        }
    }

    @Test
    func finishRecord_doesNotTakeTheDirectoriesOfOtherKeys() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let now = Date()

            // A key that ends the way another begins, and one that contains the other.
            let others = [
                try await write("key", date: now.addingTimeInterval(-10), through: storage),
                try await write("a.key", date: now.addingTimeInterval(-10), through: storage),
                try await write("key.a", date: now.addingTimeInterval(-10), through: storage),
                try await write("my-key", date: now.addingTimeInterval(-10), through: storage),
            ]

            try await write("key", date: now, through: storage)

            #expect(await others[0].isReachable == false)

            for other in others.dropFirst() {
                #expect(await other.isReachable)
            }
        }
    }

    /// A directory this value did not write, that was there before it was made: what a cache
    /// reopened by a new process holds.
    @Test
    func finishRecord_whenTheDirectoryHoldsAnOlderWriteFromBeforeThisStorage_removesIt() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let now = Date()
            let previous = try await write(
                "key",
                date: now.addingTimeInterval(-10),
                through: DiskStorage(directory: directoryURL)
            )

            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            try await write("key", date: now, through: storage)

            #expect(!(await previous.isReachable))
            #expect(storage.directoryReadCount == 1)
        }
    }

    /// What another process wrote after the directory was read is found when it is read again,
    /// which it is once the rescan interval has passed, and not before.
    @Test
    func finishRecord_whenAnotherWriterAddedADirectoryAfterTheListing_findsItOnceTheIntervalPassed() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let clock = LockedValueBox<UInt64>(0)

            let storage = DiskStorage(
                directory: directoryURL,
                missRescanInterval: 1,
                now: { clock.withLockedValue { $0 } }
            )

            let now = Date()
            try await write("first", date: now, through: storage)
            #expect(storage.directoryReadCount == 1)

            // Another process writes an older generation of a key this one is about to write.
            let other = DiskStorage(directory: directoryURL)
            let foreign = try await write("key", date: now.addingTimeInterval(-10), through: other)

            // Within the interval the directory is not read again.
            clock.withLockedValue { $0 += 999_999_999 }
            let missed = try await write("key", date: now.addingTimeInterval(-5), through: storage)
            #expect(storage.directoryReadCount == 1)
            #expect(await foreign.isReachable)

            // After it, it is, and the older generations go.
            clock.withLockedValue { $0 += 2 }
            try await write("key", date: now, through: storage)
            #expect(storage.directoryReadCount == 2)
            #expect(!(await foreign.isReachable))
            #expect(!(await missed.isReachable))
        }
    }

    /// The interval stretches to ten times what the last listing took, so that a cache with so many
    /// entries that listing it takes long does not spend more than a tenth of its time on it.
    @Test
    func finishRecord_whenTheLastListingTookLong_waitsTenTimesAsLongBeforeListingAgain() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            // A clock that moves by `step` every time it is read, so that the listing, which reads
            // it when it starts and when it ends, takes half a second. The test then sets it by hand.
            let clock = LockedValueBox<(value: UInt64, step: UInt64)>((0, 500_000_000))

            let storage = DiskStorage(
                directory: directoryURL,
                missRescanInterval: 1,
                now: {
                    clock.withLockedValue { state in
                        let reading = state.value
                        state.value += state.step
                        return reading
                    }
                }
            )

            try await write("a", through: storage)
            #expect(storage.directoryReadCount == 1)

            // A second after the listing started is past the interval, but not past ten times what it took.
            clock.withLockedValue { $0 = (4_900_000_000, 0) }
            try await write("b", through: storage)
            #expect(storage.directoryReadCount == 1)

            clock.withLockedValue { $0 = (5_000_000_000, 0) }
            try await write("c", through: storage)
            #expect(storage.directoryReadCount == 2)
        }
    }

    /// What is on disk is not known after the cache was emptied: a write that was going on keeps its
    /// directory, so the next write that finishes reads the directory again.
    @Test
    func finishRecord_afterTheCacheWasEmptied_readsTheDirectoryAgainAndKeepsOnlyTheNewWrite() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let now = Date()

            let evicted = try await write("key", date: now.addingTimeInterval(-10), through: storage)
            await storage.freeSpace(.zero)
            #expect(!(await evicted.isReachable))

            // The directory is read again, since what is on disk is not known after that, and the
            // key written afresh is what the directory holds.
            let readsBefore = storage.directoryReadCount
            try await write("key", date: now, through: storage)
            #expect(storage.directoryReadCount == readsBefore + 1)

            let directories = try await recordDirectories(in: directoryURL)
            #expect(directories.count == 1)
        }
    }

    // MARK: - The names

    /// What the directory name parser answered before it read strings: the whole `URL` of the
    /// entry, taken apart. It is kept here to say that the two answer alike.
    private func keyAndDateThroughTheURL(_ name: String, in directory: URL) -> (String, Date)? {
        let url = directory.appendingPathComponent(name, isDirectory: true)

        guard url.pathExtension == "cached" else {
            return nil
        }

        var components = url.deletingPathExtension().lastPathComponent.split(separator: ".")
        guard let bitPattern = components.first.flatMap({ UInt64($0, radix: 36) }) else { return nil }
        components.removeFirst()
        return (
            components.joined(separator: "."),
            Date(timeIntervalSinceReferenceDate: Double(bitPattern: bitPattern))
        )
    }

    @Test
    func getKeyAndDate_readingTheNameGivesWhatReadingTheURLGave() async throws {
        let directory = URL(fileURLWithPath: "/tmp/request-dl-names/cache", isDirectory: true)
        let now = Date()

        func name(_ date: Date, _ key: String) -> String {
            String(date.timeIntervalSinceReferenceDate.bitPattern, radix: 36) + ".\(key).cached"
        }

        let names = [
            name(now, "key"),
            name(now, "k1"),
            name(now.addingTimeInterval(-3_600), "https%3A%2F%2Fexample.com%2Fa"),
            name(now, "hmac.AbC-_9"),
            name(now, "a.b.c"),
            name(now, ""),
            name(.distantPast, "key"),
            name(.distantFuture, "key"),
            name(Date(timeIntervalSinceReferenceDate: 0), "key"),
            name(Date(timeIntervalSinceReferenceDate: -0.0), "key"),
            "ZZZ.UpperCase.cached",
            "0.k.cached",
            "00001.k.cached",
            "1..k.cached",
            "1.k..cached",
            "1.k.cached.cached",
            "1.k.cached ",
            "1.k.CACHED",
            "1.k.cache",
            "1.k",
            "k.cached",
            "-1.k.cached",
            "1.a b.cached",
            "1.%41.cached",
            "1.é.cached",
            "1.日本.cached",
            "notbase36!.k.cached",
            "cached",
            "x.cached.k",
            "unfinished",
            "response.record",
            "",
        ]

        for name in names {
            let before = keyAndDateThroughTheURL(name, in: directory)
            let after = DiskStorage.Record.getKeyAndDate(named: name)

            #expect(before?.0 == after?.0, "key of \(name)")
            #expect(before?.1 == after?.1, "date of \(name)")
            #expect((before == nil) == (after == nil), "whether \(name) is a record")

            // The URL form of the parser, which the callers that hold a URL use, answers alike.
            let url = directory.appendingPathComponent(name, isDirectory: true)

            if before != nil {
                #expect(DiskStorage.Record.getKeyAndDate(url)?.0 == before?.0, "key of the URL of \(name)")
            }
        }
    }

    @Test
    func getKeyAndDate_ofTheNameARecordIsCreatedUnder_givesTheKeyAndDateItWasCreatedWith() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let date = Date(timeIntervalSinceReferenceDate: 801_234_567.123_456_7)
            let record = await DiskStorage.Record(directory: directoryURL, key: "some.key", at: date)

            let parsed = try #require(DiskStorage.Record.getKeyAndDate(named: record.url.lastPathComponent))

            #expect(parsed.0 == "some.key")
            #expect(parsed.1 == date)
        }
    }

    /// The URL of a record directory says it is one without asking the file system, which is what a
    /// listing of a thousand names cannot afford. A path that is not there answers the same way as
    /// one that is; `appendingPathComponent(_:)` with no hint asks, and says it is not.
    @Test
    func recordURL_forANameInADirectoryThatIsNotThere_isADirectory() async throws {
        let missing = URL(fileURLWithPath: "/request-dl-missing-\(Int.random(in: 0..<Int.max))", isDirectory: true)
        let storage = DiskStorage(directory: missing)

        let url = storage.recordURL(named: "1.key.cached")

        #expect(url.hasDirectoryPath)
        #expect(url.lastPathComponent == "1.key.cached")
    }

    @Test
    func directoriesForKey_givesTheURLsTheWritesGotBack() async throws {
        try await withTemporaryFileURL(createPath: false) { directoryURL in
            let storage = DiskStorage(directory: directoryURL, missRescanInterval: 3_600)
            let written = try await write("key", through: storage)

            let directories = await storage.directories(forKey: "key")

            #expect(directories.map(\.url) == [written])
        }
    }
}
