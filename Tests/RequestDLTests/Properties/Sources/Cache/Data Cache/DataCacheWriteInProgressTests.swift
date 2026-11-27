//
// See LICENSE for this package's licensing information.
//

import Crypto
import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.JSONEncoder
import struct Foundation.Data
import struct Foundation.UUID
import struct Foundation.URL
import struct Foundation.Date
#endif

/// An entry is installed in both tiers the moment its write is allocated, so a request that
/// arrives while the first one is still writing must not be given the bytes written so far, as
/// if they were the whole response.
struct DataCacheWriteInProgressTests {

    private func makeCache(policy: DataCache.Policy.Set) -> (DataCache, String) {
        let dataCache = DataCache(
            memoryCapacity: policy.contains(.memory) ? 8 * 1_024 * 1_024 : .zero,
            diskCapacity: policy.contains(.disk) ? 8 * 1_024 * 1_024 : .zero,
            suiteName: UUID().uuidString
        )

        return (dataCache, "https://example.com/" + UUID().uuidString)
    }

    private func response(_ key: String, policy: DataCache.Policy.Set, date: Date = Date()) -> CachedResponse {
        .init(
            response: .init(
                url: key,
                status: .init(code: 200, reason: "OK"),
                version: .init(minor: 1, major: 1),
                headers: [],
                isKeepAlive: true
            ),
            policy: policy,
            date: date
        )
    }

    private func bytes(_ count: Int) async -> Internals.AnyBuffer {
        await Internals.DataBuffer(Data(repeating: 0x61, count: count))
    }

    // MARK: - Reading while a write is going on

    @Test(arguments: [DataCache.Policy.Set.memory, .disk])
    func getCachedData_whileTheEntryIsStillBeingWritten_isAMiss(_ policy: DataCache.Policy.Set) async throws {
        // Given: a write that has put part of its body in.
        let (dataCache, key) = makeCache(policy: policy)

        var buffer = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: policy),
                contentLength: 0
            )
        )

        await buffer.writeBuffer(await bytes(3))

        // Then: the bytes so far are not the response.
        #expect(await dataCache.getCachedData(forKey: key, policy: policy) == nil)

        // When: the rest arrives and the write is finished.
        await buffer.writeBuffer(await bytes(4))
        await dataCache.finalizeWrite(buffer, contentLengthHint: 0)

        // Then: now it is, whole.
        let cached = try #require(await dataCache.getCachedData(forKey: key, policy: policy))
        #expect(await cached.data == Data(repeating: 0x61, count: 7))
    }

    // MARK: - Clearing the cache while a write is going on

    /// A logout clears the cache while the last authenticated response is still being stored. What
    /// was being written is not in the cache it emptied once the write finishes.
    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func removeAll_whileAWriteIsInProgress_leavesNothingOfThatWrite(_ policy: DataCache.Policy.Set) async throws {
        // Given: a write that has begun and put part of its body in.
        let (dataCache, key) = makeCache(policy: policy)

        var buffer = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: policy),
                contentLength: 0
            )
        )

        await buffer.writeBuffer(await bytes(3))

        // When: everything is removed, and the write then finishes.
        await dataCache.removeAll()

        await buffer.writeBuffer(await bytes(4))
        await dataCache.finalizeWrite(buffer, contentLengthHint: 0)

        // Then
        #expect(await dataCache.getCachedData(forKey: key, policy: policy) == nil)

        if policy.contains(.disk) {
            let name = dataCache.storage.diskStorage.entryName(for: dataCache.base64EncodedKey(key))
            #expect(await dataCache.storage.diskStorage.directories(forKey: name).isEmpty)
        }

        // And a write that begins afterwards is an entry like any other.
        var later = try #require(
            await dataCache.allocateBuffer(key: key, cachedResponse: response(key, policy: policy), contentLength: 0)
        )

        await later.writeBuffer(await bytes(2))
        await dataCache.finalizeWrite(later, contentLengthHint: 0)

        let cached = try #require(await dataCache.getCachedData(forKey: key, policy: policy))
        #expect(await cached.data == Data(repeating: 0x61, count: 2))
    }

    /// The state a write is in for a moment of its allocation: the directory of its record is made,
    /// and nothing is in it yet. The removal leaves it, as it leaves any that is younger than the
    /// time a killed write is given.
    private func finish(
        _ dataCache: DataCache,
        key: String,
        date: Date,
        removing removal: () async -> Void
    ) async throws -> Int {
        let encoded = dataCache.base64EncodedKey(key)
        let name = dataCache.storage.diskStorage.entryName(for: encoded)

        // As `allocateBuffer(key:cachedResponse:contentLength:)` begins.
        let token = dataCache.storage.beginWrite(key: encoded, date: date)
        let record = await DiskStorage.Record(directory: dataCache.directoryURL, key: name, at: date)

        await removal()

        // And as it goes on from there: the files of the record, and the end of the write.
        let cachedResponse = response(key, policy: .disk, date: date)
        try JSONEncoder().encode(cachedResponse).write(to: record.responseURL)
        try Data(repeating: 0x61, count: 3).write(to: record.dataURL)

        let buffer = DataCache.Buffer(
            memoryBuffer: nil,
            diskBuffer: nil,
            key: encoded,
            diskRecordURL: record.url,
            writeToken: token
        )

        await dataCache.finalizeWrite(buffer, contentLengthHint: 0)

        return try await Internals.directoryEntryNames(atPath: dataCache.directoryURL.filePath.string)
            .filter { $0.hasSuffix(".cached") }
            .count
    }

    /// The record that a removal left because its write was starting is not an entry once the
    /// write is over: the caller asked for everything to go.
    @Test
    func removeAll_whenItComesBetweenTheStartOfAWriteAndItsFiles_leavesNoEntryOfThatWrite() async throws {
        // Given
        let (dataCache, key) = makeCache(policy: .disk)

        // When
        let entries = try await finish(dataCache, key: key, date: Date()) {
            await dataCache.removeAll()
        }

        // Then
        #expect(entries == 0)
    }

    /// A removal by date covers the writes of responses up to that date, as it does the entries.
    @Test(arguments: [(-10.0, 0), (10.0, 1)])
    func removeAllSince_whenItComesBetweenTheStartOfAWriteAndItsFiles_coversOnlyWhatItWouldHaveRemoved(
        offset: Double,
        remaining: Int
    ) async throws {
        // Given: a write of a response dated before or after the cut-off.
        let (dataCache, key) = makeCache(policy: .disk)
        let cutoff = Date()

        // When
        let entries = try await finish(dataCache, key: key, date: cutoff.addingTimeInterval(offset)) {
            await dataCache.removeAll(since: cutoff)
        }

        // Then
        #expect(entries == remaining)
    }

    /// With an encryption key the final chunk is sealed only when the buffer is closed, so the
    /// write closes it before the entry can be read, or an entry read right after its write
    /// reads back as empty.
    @Test
    func getCachedData_afterAnEncryptedWriteIsFinished_returnsTheWholeBody() async throws {
        // Given
        let (dataCache, key) = makeCache(policy: .disk)
        dataCache.encryptionKey = DataCache.EncryptionKey(SymmetricKey(size: .bits256))

        var buffer = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: .disk),
                contentLength: 1_000
            )
        )

        // When
        await buffer.writeBuffer(bytes(1_000))
        await dataCache.finalizeWrite(buffer, contentLengthHint: 1_000)

        // Then
        let cached = try #require(await dataCache.getCachedData(forKey: key, policy: .disk))
        #expect(await cached.data.count == 1_000)
    }

    /// With an encryption key a body that fits in a chunk is written by `close()`, so a close
    /// that fails (a full disk, a cancelled write) leaves a record with a header and nothing else.
    /// That is not a response, and finishing it removed the generation before it, which was.
    @Test
    func finalizeWrite_whenTheEncryptedDiskBufferCannotBeClosed_keepsThePreviousGeneration() async throws {
        // Given: an entry that is whole, and a newer write of the key with its body not yet sealed.
        let (dataCache, key) = makeCache(policy: .disk)
        dataCache.encryptionKey = DataCache.EncryptionKey(SymmetricKey(size: .bits256))

        var first = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: .disk, date: Date().addingTimeInterval(-10)),
                contentLength: 100
            )
        )

        await first.writeBuffer(bytes(100))
        await dataCache.finalizeWrite(first, contentLengthHint: 100)

        var second = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: .disk),
                contentLength: 50
            )
        )

        await second.writeBuffer(bytes(50))

        // When: it is finished by a task that was cancelled, where the file system refuses work.
        let written = second

        let task = _Concurrency.Task {
            while !_Concurrency.Task.isCancelled {
                await _Concurrency.Task.yield()
            }

            await dataCache.finalizeWrite(written, contentLengthHint: 50)
        }

        task.cancel()
        await task.value

        // Then: the record that could not be sealed is gone, and the previous generation answers.
        let cached = try #require(await dataCache.getCachedData(forKey: key, policy: .disk))
        #expect(await cached.data == Data(repeating: 0x61, count: 100))
        #expect(
            try await dataCache.storage.diskStorage.directories(
                forKey: dataCache.storage.diskStorage.entryName(for: dataCache.base64EncodedKey(key))
            ).count == 1
        )
    }

    /// A response with an empty body and no `Content-Length: 0` (chunked, or HTTP/2) writes no
    /// chunk, and the output stream opens on the first write. It has to read back as the empty body
    /// it is, at once, not as a miss after the retries made for a half written file.
    @Test
    func getCachedData_afterAnEncryptedWriteOfAnEmptyBody_isASealedHit() async throws {
        // Given
        let (dataCache, key) = makeCache(policy: .disk)
        dataCache.encryptionKey = DataCache.EncryptionKey(SymmetricKey(size: .bits256))

        let buffer = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: .disk),
                contentLength: 0
            )
        )

        // When: nothing is ever written.
        await dataCache.finalizeWrite(buffer, contentLengthHint: 0)

        let cached = await dataCache.getCachedData(forKey: key, policy: .disk)

        // Then: sealed, not left as a file with no bytes: a header (13) and the tag of an empty
        // final chunk (16). A file with no bytes is a miss after the retries made for a half
        // written one, about 290 ms on every read.
        let recordURL = try #require(buffer.diskRecordURL)
        let raw = try Data(contentsOf: recordURL.appendingPathComponent("data.record"))
        #expect(raw.count == 13 + 16)

        let entry = try #require(cached)
        #expect(entry.buffer.readableBytes == 0)
    }

    // MARK: - A write that does not finish

    @Test(arguments: [DataCache.Policy.Set.memory, .disk])
    func discardFailedWrite_liftsTheMissAndLeavesNothingBehind(_ policy: DataCache.Policy.Set) async throws {
        // Given
        let (dataCache, key) = makeCache(policy: policy)

        var failed = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: policy),
                contentLength: 0
            )
        )

        await failed.writeBuffer(await bytes(3))

        // When
        await dataCache.discardFailedWrite(failed, forKey: key)

        // Then: nothing to serve, and a later write to the same key is served once finished.
        #expect(await dataCache.getCachedData(forKey: key, policy: policy) == nil)

        var next = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: policy),
                contentLength: 0
            )
        )

        await next.writeBuffer(await bytes(5))
        await dataCache.finalizeWrite(next, contentLengthHint: 0)

        let cached = try #require(await dataCache.getCachedData(forKey: key, policy: policy))
        #expect(await cached.data == Data(repeating: 0x61, count: 5))
    }

    /// A discarded disk write removes its directory and the index entry pointing at it, or the
    /// next read of that key goes to a directory that is gone and spends the whole retry budget
    /// (up to 15s) on it.
    @Test
    func getCachedData_afterADiscardedDiskWrite_missesWithoutWaiting() async throws {
        // Given
        let (dataCache, key) = makeCache(policy: .disk)

        let failed = try #require(
            await dataCache.allocateBuffer(
                key: key,
                cachedResponse: response(key, policy: .disk),
                contentLength: 0
            )
        )

        await dataCache.discardFailedWrite(failed, forKey: key)

        // When
        let retriesBefore = DiskStorage.retryCount
        let cached = await dataCache.getCachedData(forKey: key, policy: .disk)
        let retries = DiskStorage.retryCount - retriesBefore

        // Then: counted, not timed. A read that goes to the directory that is gone spends 299
        // retries of 50 ms, while a clock bound has to sit below the 15 s that costs and a
        // runner that stalls the whole process for seconds can already take most of that.
        #expect(cached == nil)
        #expect(retries < 100)
    }

    /// Another key is not held back by a write to this one.
    @Test
    func getCachedData_forAnotherKey_isNotAffectedByAWriteInProgress() async throws {
        // Given: a finished entry, and a write going on for a different key.
        let (dataCache, finishedKey) = makeCache(policy: .memory)
        let busyKey = finishedKey + "-busy"

        await dataCache.setCachedData(
            await CachedData(
                response: ResponseHead(
                    url: URL(string: finishedKey),
                    status: .init(code: 200, reason: "OK"),
                    version: .init(minor: 1, major: 1),
                    headers: HTTPHeaders([]),
                    isKeepAlive: true
                ),
                policy: .memory,
                data: Data("done".utf8)
            ),
            forKey: finishedKey
        )

        var busy = try #require(
            await dataCache.allocateBuffer(
                key: busyKey,
                cachedResponse: response(busyKey, policy: .memory),
                contentLength: 0
            )
        )
        await busy.writeBuffer(await bytes(2))

        // Then
        let cached = try #require(await dataCache.getCachedData(forKey: finishedKey, policy: .memory))
        #expect(await cached.data == Data("done".utf8))

        await dataCache.discardFailedWrite(busy, forKey: busyKey)
    }
}
