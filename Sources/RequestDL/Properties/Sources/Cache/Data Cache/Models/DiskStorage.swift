//
// See LICENSE for this package's licensing information.
//

import Crypto
import Dispatch
import RequestDLInternals
import SwiftAsyncStream
import SystemPackage

#if canImport(NIOCore)
import NIOCore
import NIOFileSystem
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#if canImport(NIOCore)
import NIOFoundationEssentialsCompat
#endif
#else
import struct Foundation.URL
import struct Foundation.Date
import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
#endif

#if canImport(Darwin)
import class Foundation.FileManager
import struct Foundation.FileAttributeKey
import struct Foundation.FileProtectionType
#endif

struct DiskStorage: Sendable {

    struct Record: Sendable {

        // MARK: - Internal static properties
        static let pathExtension = "cached"
        static let responsePath = "response.record"
        static let dataPath = "data.record"

        /// An empty file that is in the directory from the moment a write starts until the write
        /// has been closed, so that a write which never got there (the process was killed) is told
        /// apart from one that did.
        ///
        /// A body in the clear has no end of its own to look for, unlike an encrypted one with its
        /// final chunk, and its `response.record` is written before the body starts. Without this a
        /// directory looked whole the moment its two files existed.
        ///
        /// A directory that never had one (every one written before this existed) is finished.
        static let unfinishedPath = "unfinished"

        // MARK: - Internal properties
        var size: Int64 {
            get async {
                let responsePath = responseURL.filePath
                let dataPath = dataURL.filePath

                let responseInfo = try? await Internals.fileSystem.info(forFileAt: responsePath)
                let dataInfo = try? await Internals.fileSystem.info(forFileAt: dataPath)

                return (responseInfo?.size ?? 0) + (dataInfo?.size ?? 0)
            }
        }

        let key: String
        let url: URL
        let date: Date
        let responseURL: URL
        let dataURL: URL

        var unfinishedURL: URL {
            url.appendingPathComponent(Self.unfinishedPath)
        }

        /// Whether the write that made this record was closed. See ``unfinishedPath``.
        var isFinished: Bool {
            get async {
                let hasMarker = await unfinishedURL.isReachable
                return !hasMarker
            }
        }

        // MARK: - Inits

        /// - Parameter retryOnMiss: Whether a missing `response.record`/`data.record` gets the
        /// full retry budget (see `isReachableWithRetry`'s doc comment) before being treated as a
        /// genuine absence.
        ///
        /// `record(forKey:)`'s by-key lookup passes `true` (the default): the record it's
        /// checking was just written and closed right before, so a miss there is the transient
        /// stat flake the retry exists for.
        ///
        /// A directory-wide scan passes `true` for at most the one entry whose key is actually
        /// being looked up, and `false` for every other. A miss on one of those others is just
        /// as likely to mean that entry's write is still in progress, and it is not what the
        /// caller asked about: retrying each of them for up to 15s, serially, would turn
        /// `freeSpace`/`removeAll(since:)`/a single cold lookup into a multi-second stall per
        /// unrelated in-flight write.
        init?(_ url: URL, retryOnMiss: Bool = true) async {
            guard url.pathExtension == Self.pathExtension,
                let (key, date) = Self.getKeyAndDate(url)
            else { return nil }

            let responseURL = url.appendingPathComponent(Self.responsePath)
            let dataURL = url.appendingPathComponent(Self.dataPath)

            // Both files have to be on disk for the record to be usable. Short circuits on the
            // first miss instead of awaiting both: `isReachableWithRetry` can spend its full retry
            // budget (300 attempts, 15s) telling a transient flake from a genuine absence, so
            // awaiting a second one after the first already came back negative would double that
            // worst case.
            func isReachable(_ url: URL) async -> Bool {
                retryOnMiss ? await Self.isReachableWithRetry(url) : await url.isReachable
            }

            guard await isReachable(responseURL) else { return nil }
            guard await isReachable(dataURL) else { return nil }

            self.date = date
            self.key = key
            self.url = url
            self.responseURL = responseURL
            self.dataURL = dataURL
        }

        init(directory: URL, key: String, at date: Date) async {
            // The raw bit pattern of the interval, not a nanosecond count. `updateCached`
            // creates a fresh record for the same key while revalidating an existing one, and
            // two records for the same key landing in the same directory name would otherwise
            // collide; `moveItem` then throws, and the recovery path removes both the old and
            // the new record, losing the entry outright.
            //
            // Scaling `timeIntervalSinceReferenceDate` by 1e9 does not avoid that: the interval
            // is already well past `Double`'s 2^53 exact-integer range by the time this runs in
            // 2026, so the scaled product is itself rounded during the multiply, and
            // reconstructing a `Date` from that rounded value can land a hair off from the
            // original, enough for `record.date <= date` to disagree with the `Date` it was
            // built from. The bit pattern round-trips exactly, with no arithmetic to lose
            // precision on either side.
            let bitPattern = date.timeIntervalSinceReferenceDate.bitPattern
            var directoryPathComponent = String(bitPattern, radix: 36)
            directoryPathComponent += ".\(key).\(DiskStorage.Record.pathExtension)"

            let url = directory.appendingPathComponent(directoryPathComponent, isDirectory: true)
            let responseURL = url.appendingPathComponent(DiskStorage.Record.responsePath)
            let dataURL = url.appendingPathComponent(DiskStorage.Record.dataPath)

            self.url = url
            self.key = key
            self.date = date
            self.responseURL = responseURL
            self.dataURL = dataURL

            do {
                // Owner only, the cache root and the directories above it included: their names
                // are derived from the URL they cache, and the default (readable by everyone)
                // would list those to every other user of the machine.
                try await Internals.fileSystem.createDirectory(
                    at: url.filePath,
                    withIntermediateDirectories: true,
                    permissions: .ownerReadWriteExecute
                )
            } catch {
                // Silent. Whoever writes through this record reports the failure with context.
            }
        }

        // MARK: - Private static methods

        /// Whether `url` exists, retrying past the transient miss `Internals.fileSystem.info`
        /// is already known to produce.
        ///
        /// This is the same flake `Internals.Buffer.Storage._isResourceAvailable()` retries
        /// around: a stat can intermittently come back negative for a file that was just
        /// written and closed, with nothing thrown and no descriptor left open. A record's own
        /// `response.record`/`data.record` are written and closed synchronously right before
        /// this runs, so a miss here is that stat flake, not a genuine absence. Skip the retry
        /// and it turns a rare stat flake into a lost cache entry.
        private static func isReachableWithRetry(_ url: URL) async -> Bool {
            await DiskStorage.retryingUntilSuccess { await url.isReachable ? true : nil } ?? false
        }

        /// The cache key `url`'s directory name encodes, or `nil` if it doesn't name a record
        /// directory at all.
        ///
        /// Purely a string parse with no file system access, so a scan can tell which entry it is
        /// standing on *before* deciding how hard to stat it.
        static func key(at url: URL) -> String? {
            guard url.pathExtension == Self.pathExtension else { return nil }
            return getKeyAndDate(url)?.0
        }

        static func getKeyAndDate(_ url: URL) -> (String, Date)? {
            getKeyAndDate(named: url.lastPathComponent)
        }

        /// The key and the date a record directory's `name` encodes, or `nil` if it is not the name
        /// of one.
        ///
        /// A string parse: no `URL` is built, so a listing of the whole directory can be read
        /// without paying for one per entry, and nothing is asked of the file system.
        static func getKeyAndDate(named name: String) -> (String, Date)? {
            let suffix = ".\(pathExtension)"

            guard name.hasSuffix(suffix) else { return nil }

            var components = name.dropLast(suffix.count).split(separator: ".")
            guard let bitPattern = components.first.flatMap({ UInt64($0, radix: 36) }) else { return nil }
            components.removeFirst()
            return (
                components.joined(separator: "."),
                Date(timeIntervalSinceReferenceDate: Double(bitPattern: bitPattern))
            )
        }
    }

    /// Runs one piece of work for however many callers ask for it while it is going on.
    ///
    /// A caller that arrives while the work is running waits for that run and gets its result;
    /// one that arrives after it finished starts a new run. The run does not belong to the
    /// caller that started it, so that caller being cancelled does not cancel the others.
    final class SingleFlight<Value: Sendable>: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()
        private var task: Task<Value, Never>?
        private var _runCount = 0

        // MARK: - Internal properties

        /// Runs started so far, exposed for tests.
        var runCount: Int {
            lock.withLock { _runCount }
        }

        // MARK: - Internal methods

        func run(_ work: @escaping @Sendable () async -> Value) async -> Value {
            let running = lock.withLock { () -> Task<Value, Never> in
                if let current = self.task {
                    return current
                }

                _runCount += 1

                let started = Task {
                    let value = await work()
                    self.lock.withLock { self.task = nil }
                    return value
                }

                self.task = started
                return started
            }

            return await running.value
        }
    }

    /// What `freeSpace` needs of the directory: every whole entry with its size, and the
    /// incomplete ones.
    private struct Measurement: Sendable {
        var entries: [(record: Record, size: Int64)]
        var incomplete: [URL]
    }

    /// A directory-wide, in-process index from cache key to the record directory that holds
    /// it, the fast path `record(forKey:)` uses instead of listing every entry in
    /// `directory` on every lookup.
    ///
    /// A HIT is trusted immediately, with no disk access at all: once a write records a
    /// location for a key, only an explicit, guarded removal ever clears it. A MISS never is.
    ///
    /// Listing the directory while a burst of very recent creates is going on can come back incomplete, the
    /// same class of transient filesystem flake `Record.init?`'s own retry loop already
    /// tolerates for a single file, just one layer up, at the directory-listing level, where
    /// there is nothing to retry against within one scan. Trusting a first scan's absence
    /// forever would turn that transient gap into a permanent false miss, silently.
    ///
    /// So a miss here re-scans before answering: it shares that scan across concurrent
    /// callers who miss at the same time (e.g. a list of images loading at once, before any of
    /// them is cached yet) rather than each starting their own, and always merges forward
    /// rather than caching a negative result for a key.
    ///
    /// What a miss does not do is scan again while the last scan is still recent. Every scan reads
    /// the names of the whole directory, so a miss per scan makes `M` lookups of keys that are not
    /// cached over `N` entries cost `N * M`, which a screenful of new images over a full cache
    /// turns into thousands of directory reads.
    ///
    /// A miss inside `minimumRescanInterval` of the last scan answers `nil` straight away. This is
    /// safe for what this instance wrote, since a write publishes its location into the index and
    /// never depends on a scan. The one thing it can miss is an entry another instance or process
    /// wrote after that scan, which becomes visible within the interval, and a cache miss on a
    /// shared directory is a cost, not a wrong answer.
    ///
    /// - Important: This index only tracks writes and removals made through *this* value's
    /// own methods. A location written by a different `DiskStorage`/process sharing the same
    /// directory (e.g. via `suiteName`) is invisible to it until the next scan. That's the same
    /// staleness `Storage._diskUsageEstimate` already tolerates for eviction accounting. A
    /// lookup that misses falls through to a live scan rather than a wrong answer; it never
    /// serves stale *content*, only an occasional avoidable one.
    private final class Index: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()

        private let minimumRescanInterval: UInt64
        private let now: @Sendable () -> UInt64

        private var locationsByKey: [String: URL] = [:]

        /// Keys whose location a scan found and nothing here has looked into: whether the record
        /// there is finished is not known. A location this value wrote itself is never in it.
        private var unverifiedKeys: Set<String> = []
        private var lastUsedByKey: [String: Date] = [:]
        private var refreshTask: Task<Void, Never>?
        private var lastScanEnd: UInt64?
        private var _scanCount = 0

        // MARK: - Inits

        /// - Parameters:
        ///   - minimumRescanInterval: Seconds a miss waits after the last scan before it may
        ///   start another. Zero scans on every miss.
        ///   - now: A monotonic clock, in nanoseconds. Only a test replaces it.
        init(minimumRescanInterval: Double, now: @escaping @Sendable () -> UInt64 = Index.uptime) {
            self.minimumRescanInterval = UInt64(max(0, minimumRescanInterval) * 1_000_000_000)
            self.now = now
        }

        // MARK: - Internal properties

        /// Directory scans started so far, exposed for tests.
        var scanCount: Int {
            lock.withLock { _scanCount }
        }

        // MARK: - Internal methods

        /// Looks up `key`, kicking off or joining a rescan first if it isn't already known.
        func location(
            for key: String,
            scan: @escaping @Sendable () async -> [(key: String, url: URL, isVerified: Bool)]
        ) async -> URL? {
            if let hit = lock.withLock({ locationsByKey[key] }) {
                return hit
            }

            let task: Task<Void, Never>? = lock.withLock {
                if let refreshTask {
                    return refreshTask
                }

                // The last scan was a moment ago and did not find `key`: nothing this instance
                // wrote since is missing from the index, so another scan would only repeat it.
                if let lastScanEnd, now() - lastScanEnd < minimumRescanInterval {
                    return nil
                }

                _scanCount += 1

                let newTask = Task {
                    let scanned = await scan()

                    lock.withLock {
                        // Only fills gaps. A write or removal that landed after this scan
                        // started already knows more than a snapshot taken before it did; this
                        // must not overwrite that with stale information.
                        for location in scanned where locationsByKey[location.key] == nil {
                            locationsByKey[location.key] = location.url

                            if !location.isVerified {
                                unverifiedKeys.insert(location.key)
                            }
                        }

                        refreshTask = nil
                        lastScanEnd = now()
                    }
                }

                refreshTask = newTask
                return newTask
            }

            await task?.value

            return lock.withLock { locationsByKey[key] }
        }

        func set(_ key: String, location url: URL) {
            lock.withLock {
                locationsByKey[key] = url
                unverifiedKeys.remove(key)
            }
        }

        /// Whether the record `key` points at, found by a scan, still has to be checked for being
        /// finished.
        func isUnverified(_ key: String) -> Bool {
            lock.withLock { unverifiedKeys.contains(key) }
        }

        /// Records that the record at `url` was checked, if `key` still points at it.
        func markVerified(_ key: String, ifLocation url: URL) {
            lock.withLock {
                if locationsByKey[key] == url {
                    unverifiedKeys.remove(key)
                }
            }
        }

        /// Points `key` at `url` only if it still points at `old`: a write that landed in between
        /// owns the key, and a revalidation of what it replaced must not take it back.
        ///
        /// - Returns: Whether `key` was repointed.
        func replace(_ key: String, ifLocation old: URL, with url: URL) -> Bool {
            lock.withLock {
                guard locationsByKey[key] == old else {
                    return false
                }

                locationsByKey[key] = url
                unverifiedKeys.remove(key)
                return true
            }
        }

        /// Monotonic, so a clock that moves backwards cannot freeze or skip the window.
        @Sendable
        static func uptime() -> UInt64 {
            DispatchTime.now().uptimeNanoseconds
        }

        /// Records that `key` was just served, for `freeSpace` to evict it after entries that
        /// were not. Kept for the life of the process only: the order on disk is the creation
        /// order, which is what a freshly launched process starts from.
        func markUsed(_ key: String) {
            lock.withLock {
                if locationsByKey[key] != nil {
                    lastUsedByKey[key] = Date()
                }
            }
        }

        func lastUsed(_ key: String) -> Date? {
            lock.withLock { lastUsedByKey[key] }
        }

        /// Removes the mapping for `key` only if it still points at `url`.
        ///
        /// Guards against a slower removal of a stale or superseded directory clobbering a
        /// newer write that already replaced it in the index. The two can race whenever a
        /// duplicate directory for the same key gets cleaned up after a fresher write already
        /// pointed the index elsewhere.
        func remove(_ key: String, ifLocation url: URL) {
            lock.withLock {
                if locationsByKey[key] == url {
                    locationsByKey[key] = nil
                    lastUsedByKey[key] = nil
                    unverifiedKeys.remove(key)
                }
            }
        }

        func removeAll() {
            lock.withLock {
                locationsByKey = [:]
                lastUsedByKey = [:]
                unverifiedKeys = []

                // What is left on disk is not known any more: a write that is going on keeps its
                // directory, and the next listing finds it.
                directoriesByKey = [:]
                lastListingStart = nil
            }
        }

        // MARK: - Record directories

        /// A record directory that is on disk, by name.
        struct KnownDirectory: Sendable {
            let name: String
            let date: Date
        }

        /// Every record directory of this cache directory that is known to exist, by key, the one
        /// `locationsByKey` points at included.
        ///
        /// It is what finishing a write reads to find the directories the write replaces, so that
        /// the cache directory is not listed for it. It is filled by the directories this value
        /// creates, at the moment it creates them, and by a listing of the directory (see
        /// ``listingIsDue()``) for the ones that were already there or that another process wrote.
        /// A directory that is removed is dropped from it by whoever removed it.
        ///
        /// An entry that is not on disk any more (something else removed it) costs a removal that
        /// finds nothing, once, and is dropped then.
        private var directoriesByKey: [String: [KnownDirectory]] = [:]

        /// When the last listing of the directory started.
        private var lastListingStart: UInt64?
        private var lastListingDuration: UInt64 = 0

        /// Records that the directory called `name` exists for `key`.
        func noteDirectory(_ key: String, named name: String, date: Date) {
            lock.withLock {
                insert(KnownDirectory(name: name, date: date), for: key)
            }
        }

        /// Records that the directory called `name` is gone.
        func forgetDirectory(_ key: String, named name: String) {
            lock.withLock {
                guard var known = directoriesByKey[key] else {
                    return
                }

                known.removeAll { $0.name == name }
                directoriesByKey[key] = known.isEmpty ? nil : known
            }
        }

        /// Records that the directory at `url` is gone.
        func forgetDirectory(_ key: String, _ url: URL) {
            forgetDirectory(key, named: url.lastPathComponent)
        }

        /// The directories known for `key` that are dated before `date`.
        func directories(of key: String, olderThan date: Date) -> [KnownDirectory] {
            lock.withLock {
                (directoriesByKey[key] ?? []).filter { $0.date < date }
            }
        }

        /// Whether the directory has to be listed to see what is in it.
        ///
        /// It does when it never was, and again when the last listing is older than the interval a
        /// miss waits for a rescan (see `init(minimumRescanInterval:now:)`), so that a directory
        /// another process wrote into is looked at again. That interval is stretched to ten times
        /// what the last listing took, so that a cache with very many entries, which takes long to
        /// list, spends a tenth of the time at most on it.
        func listingIsDue() -> Bool {
            lock.withLock {
                guard let lastListingStart else {
                    return true
                }

                let wait = max(minimumRescanInterval, lastListingDuration &* 10)
                return now() &- lastListingStart >= wait
            }
        }

        /// The moment to give ``merge(_:startedAt:)`` for a listing that starts now.
        func beginListing() -> UInt64 {
            now()
        }

        /// Adds what a listing that started at `start` found. Nothing is dropped from what is
        /// known: a directory this value created after the listing started is not in it, and one
        /// it removed after may still be.
        func merge(_ listed: [(key: String, directory: KnownDirectory)], startedAt start: UInt64) {
            lock.withLock {
                for (key, directory) in listed {
                    insert(directory, for: key)
                }

                lastListingStart = start
                lastListingDuration = now() &- start
            }
        }

        private func insert(_ directory: KnownDirectory, for key: String) {
            if directoriesByKey[key]?.contains(where: { $0.name == directory.name }) == true {
                return
            }

            directoriesByKey[key, default: []].append(directory)
        }
    }

    // MARK: - Private properties
    private let directory: URL
    private let index: Index
    private let orphanAge: Double
    private let measuring = SingleFlight<Measurement>()
    private let listing = SingleFlight<Void>()

    /// Reads of an encrypted body that came out empty after waiting for content that might have
    /// been a stat that missed, exposed for tests. An entry known to be empty is not waited on.
    let emptyContentWaits = RetryCounter()

    // MARK: - Internal properties

    /// The Data Protection class newly written cache files are given, on platforms that support
    /// it. `nil` (the default) leaves the system default in place, matching this type's
    /// behavior before this property existed.
    #if canImport(Darwin)
    var fileProtection: FileProtectionType?
    #endif

    /// The key `response.record` and `data.record` are encrypted with, on platforms and disk
    /// tiers this type controls. `nil` (the default) leaves both files in plaintext, matching
    /// this type's behavior before this property existed. Cross-platform, unlike
    /// `fileProtection`: `swift-crypto` needs no OS-specific support.
    var encryptionKey: DataCache.EncryptionKey?

    /// Whether this storage can write an entry: with no key, or with a usable one.
    private var isWritable: Bool {
        encryptionKey?.isUsable ?? true
    }

    /// What starts the name of every entry written under an encryption key, and nothing else
    /// does: a `.` cannot be in the base64url of a URL, and the long form (`sha256.`) is not this.
    /// It is what tells an entry of this kind from one written before names were hidden.
    private static let hiddenNamePrefix = "hmac."

    // MARK: - Inits
    /// - Parameter missRescanInterval: Seconds a cache miss waits after the last directory
    /// scan before it may scan again; see `Index`. Zero scans on every miss.
    /// - Parameter orphanAge: Seconds an incomplete record directory has to sit untouched before
    /// it is taken for what a killed process left behind and removed. A write that is still
    /// going on finishes creating its two files within moments, so the default is far above
    /// that. Zero takes any incomplete directory for an orphan.
    init(
        directory: URL,
        missRescanInterval: Double = 1,
        orphanAge: Double = 600,
        now: @escaping @Sendable () -> UInt64 = Index.uptime
    ) {
        self.directory = directory
        self.orphanAge = orphanAge
        self.index = Index(minimumRescanInterval: missRescanInterval, now: now)
    }

    /// Times the directory was measured for eviction, exposed for tests.
    var measureCount: Int {
        measuring.runCount
    }

    /// Directory scans the lookup index has started, exposed for tests.
    var scanCount: Int {
        index.scanCount
    }

    /// Times the names of the cache directory were read, for any purpose, exposed for tests. A read
    /// is as long as the cache is big, which is why a write must not make one of its own.
    var directoryReadCount: Int {
        directoryReads.value
    }

    private let directoryReads = RetryCounter()

    /// The names in the cache directory.
    private func directoryEntryNames() async throws -> [String] {
        directoryReads.increment()
        return try await Internals.directoryEntryNames(atPath: directory.filePath.string)
    }

    // MARK: - Internal methods

    /// What the directory of `key` is called after its date: `key` itself, or, under an
    /// encryption key, an HMAC of it that the URL cannot be read from.
    ///
    /// The index, the scans and the directory names all go by this, and only the encryption
    /// (`associatedData(forResponseOf:)` and `associatedData(forBodyOf:)`) by `key` itself, which a
    /// lookup always has. A name of this kind is not an entry of any other key, so one that was
    /// written under a key that is no longer in use is only ever a miss.
    func entryName(for key: String) -> String {
        guard let encryptionKey else {
            return key
        }

        let mac = HMAC<SHA256>.authenticationCode(for: Data(key.utf8), using: encryptionKey.nameKey)

        let base64 = Data(mac).base64EncodedString()

        let encoded = String(
            base64.compactMap { character -> Character? in
                switch character {
                case "+": return "-"
                case "/": return "_"
                case "=": return nil
                default: return character
                }
            }
        )

        return Self.hiddenNamePrefix + encoded
    }

    subscript(_ key: String) -> CachedData? {
        get async {
            let name = entryName(for: key)

            guard let record = await record(name) else { return nil }

            guard let responseData = await readResponseData(at: record.responseURL, key: key) else {
                return nil
            }

            guard
                let cachedResponse = try? JSONDecoder().decode(
                    CachedResponse.self,
                    from: responseData
                )
            else { return nil }

            let body = await readableBody(of: record, response: cachedResponse)

            guard body != .unreadable else {
                return nil
            }

            index.markUsed(name)

            return await .init(
                cachedResponse: cachedResponse,
                // An empty body is not waited on: `readableBody(of:response:)` has just seen the file say so,
                // and there is no content coming that a retry could catch.
                buffer: dataBuffer(for: record, key: key, retryingEmptyContent: body != .empty)
            )
        }
    }

    /// What can be said of the body of an encrypted `record`, which is whether it can be told apart
    /// from one that was never finished, the one thing nothing above this type can do for it.
    ///
    /// A `data.record` with no final chunk (a writer killed before `close()`, with the rest of
    /// the body only ever in memory) opens with nothing readable, exactly like an empty body, and
    /// is then served as a `200` with no content. `Content-Length` would catch it, but a chunked,
    /// HTTP/2 or compressed response has none to compare against. So the file is checked here, by
    /// its size alone, and an entry that fails is a miss.
    ///
    /// A file with no bytes at all is what a body that was never written through leaves too (the
    /// output stream opens on the first write, so there is no header and no final chunk), and it
    /// is also what a writer killed before its first chunk leaves. It is only believed when the
    /// response says it has no body.
    ///
    /// - Note: Not retried past the first answer when the size is acceptable. A size that is not
    /// is stat'd again for as long as `Internals.Buffer.init(addressing:)` would, since the same
    /// stat can report a file smaller than what was written under heavy disk contention, and a
    /// healthy entry should not be lost to it.
    private func readableBody(of record: Record, response: CachedResponse) async -> ReadableBody {
        guard encryptionKey != nil else {
            return .content
        }

        let url = Internals.FileBufferURL(record.dataURL)
        let attempts = 30

        for attempt in 0..<attempts {
            let size = await url.writtenBytes

            if Internals.EncryptedFileStreamBuffer.hasFinalChunk(rawSize: size) {
                return Internals.EncryptedFileStreamBuffer.plaintextSize(fromRawSize: size) == .zero
                    ? .empty
                    : .content
            }

            if size == .zero, Self.declaresNoBody(response) {
                return .empty
            }

            if attempt + 1 < attempts {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        return .unreadable
    }

    /// What `readableBody(of:response:)` found.
    private enum ReadableBody {

        /// Not finished, or not told apart from a body that never was.
        case unreadable

        /// A body, which is read as it is found.
        case content

        /// A body that was seen to be empty: its file holds the final chunk and nothing before it,
        /// or nothing at all in a response that says it has no body.
        case empty
    }

    private static func declaresNoBody(_ response: CachedResponse) -> Bool {
        if response.response.status.code == 204 || response.response.status.code == 205 {
            return true
        }

        return response.response.headers.contains {
            $0.name.lowercased() == "content-length" && Int($0.value.filter { !$0.isWhitespace }) == 0
        }
    }

    /// Reads a whole file into memory, closing the handle before returning on every path.
    ///
    /// - Note: `NIOFileSystem`'s handles are not closed by `deinit`. Dropping the last
    /// reference to one that is still open is a fatal error, on purpose: a leaked descriptor is
    /// a resource leak that would otherwise stay silent until the process runs out of them.
    ///
    /// `defer` cannot carry the fix here: its body cannot `await`, and the close is a NIO call
    /// that has to be. So the read result is captured first, closed unconditionally right after,
    /// and only then is the outcome inspected. That keeps a single `await handle.close()` on
    /// the path regardless of whether the read succeeded, and closes before the function
    /// returns rather than racing a detached task against it.
    ///
    /// - Important: Must close on every path, not only when `readToEnd` succeeds. A miss on
    /// `openFile` is harmless, since nothing has opened yet. A miss on `readToEnd` is not: if
    /// `try?` swallows the throw and the `guard` chain fails without closing first, the function
    /// returns `nil` with the handle still open and now unreachable. That's exactly the trap NIO
    /// traps on, for a cache entry whose response record simply failed to read.
    ///
    /// - Note: `openFile` is retried (`retryingUntilSuccess`) rather than attempted once: `url`
    /// only gets here after `Record.init?` already confirmed it reachable, so an `openFile` miss
    /// right after is the same transient stat/open flake `isReachableWithRetry` retries around,
    /// not a genuine absence. Skipping the retry would surface that flake all the way up
    /// through this method, and therefore `subscript(_:)`, as `nil` for an entry that was just
    /// written.
    private func readResponseData(at url: URL, key: String) async -> Data? {
        guard
            let handle = await Self.retryingUntilSuccess({
                try? await Internals.fileSystem.openFile(forReadingAt: url.filePath)
            })
        else {
            return nil
        }

        let buffer = try? await handle.readToEnd(maximumSizeAllowed: .unlimited)
        try? await Internals.uncancellable { try await handle.close() }

        guard let buffer else {
            return nil
        }

        #if canImport(NIOCore)
        let raw =
            buffer.getData(
                at: buffer.readerIndex,
                length: buffer.readableBytes
            ) ?? Data()
        #else
        let raw = buffer
        #endif

        guard let encryptionKey else {
            return raw
        }

        // Wrong/rotated key, and a corrupted or tampered file, both fail here; `try?` turns
        // either into a miss, matching every other fault-tolerance path in this type.
        guard
            let sealedBox = try? AES.GCM.SealedBox(combined: raw),
            let opened = try? AES.GCM.open(
                sealedBox,
                using: encryptionKey.symmetricKey,
                authenticating: Self.associatedData(forResponseOf: key)
            )
        else {
            return nil
        }

        return opened
    }

    /// The buffer `data.record` is read through or written into, plain when no key is
    /// configured, chunk-encrypted otherwise. Both satisfy `Internals.AnyBuffer`, so nothing
    /// above this call site needs to know which one it got.
    ///
    /// - Parameter retryingEmptyContent: Forwarded to `Internals.Buffer.init(addressing:...)`.
    /// A read passes the default `true`, since a zero-byte answer there may be the transient
    /// stat flake that retry exists for. `allocateBuffer` passes `false`: it has just created
    /// the file and knows nothing was written yet, so the retry could only exhaust its whole
    /// budget (~290ms of sleeping before every encrypted cache write).
    private func dataBuffer(
        for record: Record,
        key: String,
        retryingEmptyContent: Bool = true
    ) async -> Internals.AnyBuffer {
        guard let encryptionKey else {
            return await Internals.FileBuffer(record.dataURL)
        }

        let url = Internals.EncryptedFileBufferURL(
            inner: .init(record.dataURL),
            key: encryptionKey.symmetricKey,
            associatedData: Self.associatedData(forBodyOf: key)
        )

        let buffer = await Internals.Buffer<Internals.EncryptedFileStreamBuffer>(
            addressing: url,
            retryingEmptyContent: retryingEmptyContent
        )

        if retryingEmptyContent, buffer.readableBytes == .zero {
            emptyContentWaits.increment()
        }

        return buffer
    }

    // MARK: - Private static methods

    /// Retries `operation` past the transient stat/open miss `Internals.fileSystem` is already
    /// known to produce under heavy concurrent disk access on sandboxed Apple simulators: a
    /// check or open can intermittently fail for a file that was just written/confirmed, with
    /// nothing thrown and no descriptor left open. Shared by `Record.isReachableWithRetry` and
    /// `readResponseData`, the two places here that read a `.cached` entry right after its own
    /// existence was (or is about to be) confirmed, where a fresh miss is that flake, not a
    /// genuine absence.
    ///
    /// - Note: 300 attempts, 50ms apart: a 15s budget. CI's Apple simulator runners have been
    /// observed stalling the entire test process for 15-27s under scheduler contention (see the
    /// request-dl-nio CI-flakiness investigation into `AsyncLock.Watchdog` false positives, the
    /// same underlying contention, just surfacing here as a missed stat instead of a held
    /// lock). 15s matches `AsyncLock.Watchdog`'s own threshold for the same reason. The happy
    /// path still returns on the first attempt; this only changes how long a genuinely slow
    /// stat gets before being treated as a real miss.
    private static func retryingUntilSuccess<T>(
        attempts: Int = 300,
        retryDelay: UInt64 = 50_000_000,
        _ operation: () async -> T?
    ) async -> T? {
        for attempt in 0..<attempts {
            if let result = await operation() {
                return result
            }

            if attempt + 1 < attempts {
                retryCounter.increment()
                try? await Task.sleep(nanoseconds: retryDelay)
            }
        }

        return nil
    }

    /// How many times an operation was tried again, over the life of the process. What a test reads
    /// to tell that a lookup spent its retry budget without having to time it, which a runner
    /// that stalls for seconds at a time makes unreliable in either direction.
    static var retryCount: Int {
        retryCounter.value
    }

    private static let retryCounter = RetryCounter()

    final class RetryCounter: @unchecked Sendable {

        var value: Int {
            lock.withLock { _value }
        }

        func increment() {
            lock.withLock { _value += 1 }
        }

        private let lock = Lock()
        private var _value = 0
    }

    /// Counts a serve from another tier as a use here too, so an entry the memory tier keeps
    /// answering for is not the first one the disk tier drops.
    func markUsed(_ key: String) {
        index.markUsed(entryName(for: key))
    }

    /// Removes everything stored for `key`: every directory of it, not only the one `index`
    /// points at.
    ///
    /// A key written again leaves the earlier directories until the new write is finished (see
    /// ``finishRecord(at:)``), and one that a write killed halfway left, or another process wrote,
    /// is not in the index at all. Taking away only the newest let the one before it come back at
    /// the next scan.
    func remove(_ key: String) async {
        let name = entryName(for: key)

        for directory in await directories(forKey: name) {
            await removeDirectory(at: directory.url, key: name)
            index.remove(name, ifLocation: directory.url)
        }
    }

    /// Removes the finished directories of `key` that are dated `date` or before, and only those.
    ///
    /// A directory whose write is not closed is never taken, whatever its date: it is not what
    /// was found and not what it replaced, and removing it in the middle of its write loses the
    /// entry the write was making. A write with a date at or before the one found can start
    /// after the caller looked, if the clock stepped back or the date came from the caller.
    ///
    /// For whoever found the entry of that date unusable or out of date, some time ago: the entry
    /// and what it replaced go, as when a write is finished (see ``finishRecord(at:)``), and
    /// another write of the key, finished or not, that is newer is not what was found.
    /// ``remove(_:)`` takes every directory of the key, a newer write that is still going on
    /// included.
    func remove(_ key: String, dated date: Date) async {
        let name = entryName(for: key)

        for directory in await directories(forKey: name) where directory.date <= date {
            // Whole, with both files and no marker. A directory that is still being made does
            // not pass the first check, and one that is being written does not pass the second.
            guard let record = await Record(directory.url, retryOnMiss: false), await record.isFinished else {
                continue
            }

            await removeDirectory(at: directory.url, key: name)
            index.remove(name, ifLocation: directory.url)
        }
    }

    /// Marks the write that made the record at `url` as closed, and drops what it replaced.
    ///
    /// Until this runs the record is not a response: another process that opens the directory, or
    /// this one after a restart, does not serve it, and takes it for an orphan if it stays
    /// untouched. The directories of the same key that are older than this one are removed here
    /// and not when the write starts, so a write that fails leaves the entry it was going to
    /// replace in place.
    ///
    /// Which directories those are comes from what `index` knows of the key, not from a listing
    /// of the cache directory: a listing is the size of the cache, and it was made for every write.
    /// The directory is listed when it never was, and again once the rescan interval has passed
    /// (see ``refreshDirectoryListing()``), which is how a directory that was there before this
    /// value, or that another process wrote, is found.
    func finishRecord(at url: URL) async {
        guard let (key, date) = Record.getKeyAndDate(url) else {
            return
        }

        await Self.removeItem(at: url.appendingPathComponent(Record.unfinishedPath).filePath)

        await refreshDirectoryListing()

        for directory in index.directories(of: key, olderThan: date) {
            let older = recordURL(named: directory.name)
            await removeDirectory(at: older, key: key)
            index.remove(key, ifLocation: older)
        }
    }

    /// Reads the names of the cache directory into what `index` knows of the record directories,
    /// when it has not done so, or not within the rescan interval.
    ///
    /// Only the names are read, and parsed as strings, so what this costs is the size of the
    /// directory and nothing is asked of the file system for any of its entries. Callers that
    /// arrive while a listing is running share it.
    private func refreshDirectoryListing() async {
        guard index.listingIsDue() else {
            return
        }

        await listing.run { [self] in
            // Another caller may have listed while this one was waiting for its turn.
            guard index.listingIsDue() else {
                return
            }

            let start = index.beginListing()

            guard let names = try? await directoryEntryNames() else {
                return
            }

            var found: [(key: String, directory: Index.KnownDirectory)] = []

            for name in names {
                guard let (key, date) = Record.getKeyAndDate(named: name) else {
                    continue
                }

                found.append((key, .init(name: name, date: date)))
            }

            index.merge(found, startedAt: start)
        }
    }

    func removeAll() async {
        await freeSpace(.zero)
    }

    func removeAll(since date: Date) async {
        let recordsToCheck = await records()
        for record in recordsToCheck where record.date <= date {
            await removeDirectory(at: record.url, key: record.key)
            index.remove(record.key, ifLocation: record.url)
        }
    }

    /// Replaces the response of `key`'s record with `cachedResponse`, keeping its body, but only
    /// while that record is still the one `expected` describes.
    ///
    /// A revalidation spans a round trip to the server. If the key is written again meanwhile (a
    /// request for another account, say), the record at `key` is no longer the one that was
    /// revalidated, and giving it the old response would label the new body with the old
    /// credential digests.
    ///
    /// - Parameter knownUsage: A caller-tracked estimate of the disk usage, which lets the room
    /// that the new response needs be made without measuring the directory when there is already
    /// enough: see ``freeSpace(_:knownUsage:)``. Without it every renewal reads and stats every
    /// entry of the cache.
    /// - Returns: How much the entry grew by (the size of its response record is all that can
    /// change), `0` when it was not rewritten.
    @discardableResult
    func updateCached(
        key: String,
        cachedResponse: CachedResponse,
        expecting expected: CachedResponse,
        maximumCapacity: Int64,
        knownUsage: Int64? = nil
    ) async -> Int64 {
        let name = entryName(for: key)

        guard let record = await record(name),
            let response = try? JSONEncoder().encode(cachedResponse),
            let storedData = await readResponseData(at: record.responseURL, key: key),
            let stored = try? JSONDecoder().decode(CachedResponse.self, from: storedData),
            stored.isSameEntry(as: expected),
            // Not rewritten when it was already renewed after `expected` was read: by a revalidation
            // that ran alongside this one, and just as good. Rewriting it moves the body to a new
            // directory, under whoever was about to read it from the one that renewal left.
            stored.date <= expected.date
        else { return .zero }

        let responseInfo = try? await Internals.fileSystem.info(forFileAt: record.responseURL.filePath)
        let responseLength = responseInfo?.size ?? 0
        let spaceChange = Int64(response.count) - Int64(responseLength)
        let spaceNeeded = Int64(spaceChange < 0 ? 0 : spaceChange)

        guard spaceNeeded <= maximumCapacity else { return .zero }

        // The entry being renewed is in use as of now, which keeps it from being the one that is
        // evicted to make room for its own renewal.
        index.markUsed(name)

        await freeSpace(maximumCapacity - spaceNeeded, knownUsage: knownUsage)

        guard await record.dataURL.isReachable,
            let newRecord = await self.record(name, createdAt: cachedResponse.date)
        else { return .zero }

        // Whether the body is in `newRecord` yet. Until it is, `record` is untouched, or its body
        // was taken by another update of the same entry, which is the one that removes it.
        var moved = false

        do {
            let oldDataPath = record.dataURL.filePath
            let newDataPath = newRecord.dataURL.filePath
            try await Internals.fileSystem.moveItem(at: oldDataPath, to: newDataPath)
            moved = true

            try await writeAndClose(response, to: newRecord.responseURL, key: key)

            // `newDataPath` carries whatever protection class it already had across the move
            // above: renaming within the same volume does not touch a file's contents or its
            // extended attributes. Only the freshly (re)written response record needs it applied
            // again here.
            #if canImport(Darwin)
            await applyFileProtection(toResponseRecordAt: newRecord.responseURL)
            #endif

            // Only if `key` still points at the record that was revalidated. A write that
            // landed during the awaits above owns the key now, and what was moved here is the
            // body of a record it replaced.
            if index.replace(name, ifLocation: record.url, with: newRecord.url) {
                await removeDirectory(at: record.url, key: name)
                return spaceChange
            }
        } catch {}

        await removeDirectory(at: newRecord.url, key: name)
        index.remove(name, ifLocation: newRecord.url)

        // The body never left `record`, or something else took it: either way there is nothing of
        // this update to undo there. Removing it, and the index entry that points at it, ahead of
        // the update that did move the body made that update's `replace` fail and take the entry
        // down with it.
        guard moved else {
            return .zero
        }

        // The body was moved and the entry could not be completed, so there is nothing left on
        // disk for this key. See the comment on `Record.init(directory:key:at:)` for why a failed
        // revalidation loses the entry outright rather than leaving `record`'s directory in place.
        await removeDirectory(at: record.url, key: name)
        index.remove(name, ifLocation: record.url)

        return .zero
    }

    /// - Parameter knownUsage: A caller-tracked estimate of current disk usage, used only to
    /// decide whether `freeSpace` can skip its directory rescan below. See that method's doc
    /// for the safety argument: passing a stale or absent estimate never risks correctness,
    /// only an avoidable rescan.
    /// - Returns: The buffer to write through, disk usage immediately after this write (`nil`
    /// when the write didn't happen, e.g. the entry doesn't fit at all) for the caller to keep
    /// as its next `knownUsage`, and the exact directory this call created on disk (`nil`
    /// exactly when `buffer` is), for the caller to hand back to ``removeRecord(at:)`` if the
    /// write it's about to do through `buffer` ends up never finishing.
    func allocateBuffer(
        key: String,
        cachedResponse: CachedResponse,
        contentLength: Int64,
        maximumCapacity: Int64,
        knownUsage: Int64? = nil
    ) async -> (buffer: Internals.AnyBuffer?, usage: Int64?, recordURL: URL?) {
        // A key that is too short writes nothing (see ``DataCache/EncryptionKey``). Without this the
        // write would fail only when the first chunk is sealed, after it had already evicted
        // entries to make room for itself, and, being the first to measure the directory, swept
        // the ones of the key that is usually in the Keychain.
        guard isWritable else { return (nil, nil, nil) }

        guard let response = try? JSONEncoder().encode(cachedResponse) else { return (nil, nil, nil) }

        // `contentLength` comes from a response's `Content-Length`, which a server controls, so
        // it can be as large as `Int64.max`. A plain `+` would trap and take the process down;
        // an overflowing (or negative) hint simply cannot fit, so the entry is turned down.
        guard
            contentLength >= 0,
            case let (writableBytes, overflow) = Int64(response.count).addingReportingOverflow(contentLength),
            !overflow,
            writableBytes <= maximumCapacity
        else { return (nil, nil, nil) }

        let usageAfterEviction = await freeSpace(
            maximumCapacity - writableBytes,
            knownUsage: knownUsage
        )

        let name = entryName(for: key)

        guard let record = await record(name, createdAt: cachedResponse.date) else { return (nil, nil, nil) }

        do {
            // Before anything else is in the directory, so that there is no moment at which it
            // looks like a whole entry while it is not. Without it the entry could not be told
            // from a finished one, so there is no entry.
            try await record.unfinishedURL.createPathIfNeeded()
            try await writeAndClose(response, to: record.responseURL, key: key)
        } catch {
            // The directory itself was already created above (`Record.init(directory:key:at:)`
            // creates it unconditionally). Left behind, it would be indistinguishable from the
            // orphan `removeRecord(at:)` exists to clean up elsewhere, except nobody has a
            // reason to call that for a write that never even got a buffer back. Deleting it
            // here, while its exact URL is still in hand, is cheaper and more certain than
            // hoping a later cleanup pass finds it by name.
            await removeRecord(at: record.url)
            return (nil, nil, nil)
        }

        // `data.record` is otherwise created lazily, by the first byte written through the
        // buffer below. A response with an empty body never writes that byte, so the file never
        // appears, and `Record.init?`'s both-files-present gate makes the directory permanently
        // unfindable: invisible to every read and to `remove(_:)`, yet still on disk and still
        // walked by every future directory scan. Creating it up front keeps a legitimately empty
        // response a normal, discoverable, evictable cache entry instead of an orphan.
        try? await record.dataURL.createPathIfNeeded()

        #if canImport(Darwin)
        await applyFileProtection(to: record)
        #endif

        let buffer = await dataBuffer(for: record, key: key, retryingEmptyContent: false)
        index.set(name, location: record.url)
        return (buffer, usageAfterEviction + writableBytes, record.url)
    }

    /// Deletes exactly the record directory at `url`, bypassing `record(_:)`'s completeness
    /// gate entirely.
    ///
    /// That gate (both `response.record` and `data.record` present) is correct for every
    /// read path (`subscript`, `updateCached`, eviction), which must never serve or reason
    /// about a write that never finished. But it also means those lookups can never be used to
    /// find and delete such a write's own leftover directory: an entry missing `data.record` is
    /// invisible to them by design.
    ///
    /// This exists for the one caller that already knows exactly which directory to remove
    /// without needing to look it up: the `URL` `allocateBuffer` itself just handed back. So
    /// cleaning up a cancelled or errored cache write never has to go searching for what it
    /// already knows.
    func removeRecord(at url: URL) async {
        await Self.removeItem(at: url.filePath)

        // `allocateBuffer` pointed the index at this directory. Left there, the next read of the
        // key would go to a directory that is gone and spend its whole retry budget (up to 15s)
        // on an answer that is simply "no entry".
        if let (key, _) = Record.getKeyAndDate(url) {
            index.forgetDirectory(key, url)
            index.remove(key, ifLocation: url)
        }
    }

    /// Evicts the oldest entries, if any, until usage is at or under `maximumCapacity`.
    ///
    /// - Parameter knownUsage: A caller-tracked usage estimate. When it already fits under
    /// `maximumCapacity`, the directory rescan below (a full `listContents()` plus a
    /// reachability check and a size stat *per existing entry*) is skipped outright, since
    /// nothing would be evicted anyway. That is the difference between a single cache write
    /// costing O(1) versus O(current entry count): the latter turns writing `n` entries into
    /// O(n²) total filesystem operations, cheap enough to hide on a fast local disk but not on
    /// a simulator's slower, host-bridged filesystem, where it has been the underlying cause of
    /// `AsyncLock.Watchdog` firing on otherwise-healthy cache writes.
    ///
    /// Skipping is safe regardless of how accurate `knownUsage` is:
    /// - If it undercounts (e.g. another process sharing this directory, via `suiteName`, wrote
    ///   since it was last reconciled here), the result is a transient, bounded overshoot of
    ///   `maximumCapacity` (never data loss or corruption) that self-corrects the next time
    ///   this runs without a `knownUsage` that still fits, which forces the real rescan below
    ///   and hands back a freshly reconciled total.
    /// - If it overcounts, this just skips straight to an unnecessary-but-harmless rescan.
    ///
    /// A missing `knownUsage` always takes the rescan path.
    ///
    /// - Returns: Usage immediately after this call: either the untouched `knownUsage` when
    /// skipped, or the freshly measured total otherwise, for the caller to reuse as its next
    /// `knownUsage`.
    @discardableResult
    func freeSpace(_ maximumCapacity: Int64, knownUsage: Int64? = nil) async -> Int64 {
        if let knownUsage, knownUsage <= maximumCapacity {
            return knownUsage
        }

        if maximumCapacity == .zero {
            let scanned = await scan()

            await removeOrphans(among: scanned.incomplete)

            for entry in scanned.whole {
                await Self.removeItem(at: entry.url.filePath)
            }

            // Forgets the record directories along with the locations, and has the next write
            // finished list what is left.
            index.removeAll()
            return .zero
        }

        // Nothing is evicted, and nothing swept, for a key that cannot write: what is on disk
        // belongs to the key that is not this one, which is the one that comes back when the
        // Keychain answers again.
        guard isWritable else {
            return knownUsage ?? .zero
        }

        let measured = await measure()

        await removeOrphans(among: measured.incomplete)

        var entries = measured.entries

        // With a key set, an entry whose name is not one of the key's can never be read again: it
        // was written before names were hidden (its name is the URL, or a hash of it) or with no
        // key at all, and does not open under this one. It is not left for the eviction below,
        // which could take long to get to it, because its name is what keeps the URL readable on
        // disk. Entries under the names of another key are not touched: they are only a miss, and
        // are evicted with the rest. With no key nothing is swept, whatever the names.
        if encryptionKey != nil {
            for entry in entries where !entry.record.key.hasPrefix(Self.hiddenNamePrefix) {
                await removeDirectory(at: entry.record.url, key: entry.record.key)
                index.remove(entry.record.key, ifLocation: entry.record.url)
            }

            entries.removeAll { !$0.record.key.hasPrefix(Self.hiddenNamePrefix) }
        }

        // Least recently used first. An entry nobody read since this process started is ordered
        // by when it was created.
        entries.sort { lastUsed(of: $0.record) < lastUsed(of: $1.record) }

        var totalSize = entries.reduce(Int64.zero) { $0 + $1.size }

        for (entry, size) in entries {
            if totalSize <= maximumCapacity {
                break
            }
            await removeDirectory(at: entry.url, key: entry.key)
            index.remove(entry.key, ifLocation: entry.url)
            totalSize -= size
        }

        return totalSize
    }

    // MARK: - Private methods

    /// Removes `path` from a cancelled Task too. `NIOFileSystem` refuses work there, and a cache
    /// write that is cancelled cleans up from exactly that Task: the entry would stay on disk
    /// while the index and the size already counted it as gone.
    private static func removeItem(at path: FilePath) async {
        _ = try? await Internals.uncancellable { try await Internals.fileSystem.removeItem(at: path) }
    }

    /// Removes the record directory at `url` of `key`, and drops it from what `index` knows of the
    /// directories on disk.
    private func removeDirectory(at url: URL, key: String) async {
        await Self.removeItem(at: url.filePath)
        index.forgetDirectory(key, url)
    }

    /// The URL of the record directory called `name` in the cache directory.
    ///
    /// Said to be a directory, which is what `appendingPathComponent(_:)` otherwise finds out by
    /// asking the file system, once for every name it is given. A listing of the cache directory
    /// made one such call per entry.
    func recordURL(named name: String) -> URL {
        directory.appendingPathComponent(name, isDirectory: true)
    }

    private func lastUsed(of record: Record) -> Date {
        max(index.lastUsed(record.key) ?? record.date, record.date)
    }

    /// Writes `data` to `url`, replacing whatever was there, and closes the handle on every
    /// path, including the one where the write itself throws.
    ///
    /// ## The bug this avoids
    ///
    /// `NIOFileSystem` handles are not closed by `deinit`. Dropping the last reference to one
    /// that is still open is a fatal error, on purpose: a leaked descriptor is a resource leak
    /// that would otherwise stay silent until the process runs out of them.
    ///
    ///   `SystemFileHandle.swift:131: Fatal error: Leaking file descriptor ...`
    ///
    /// - Important: Must not open, write, and close as three statements inside one `do` block:
    ///
    /// ```swift
    /// let handle = try await Internals.fileSystem.openFile(...)
    /// try await handle.write(contentsOf: response, toAbsoluteOffset: .zero)
    /// try await handle.close()
    /// ```
    ///
    /// A throw from `write` (a full disk, a permission error, anything) jumps straight to
    /// `catch`, and `close()` never runs. The handle is still open, and it is also now
    /// unreachable, which is exactly what NIO traps on. `readResponseData(at:)` a few lines up
    /// closes on every path for the read side; this method gives the write side the same
    /// discipline.
    ///
    /// - Throws: Whatever the open or the write threw. The close error is deliberately not
    /// propagated: reporting a failure to close over a failure to write would point at the
    /// wrong half of the problem, and the two call sites already have their own recovery for a
    /// write that failed.
    /// Guards the `combined` unwrap in `writeAndClose` below, reachable only if a future change
    /// starts passing an explicit non-default nonce to `AES.GCM.seal`, which `.combined` cannot
    /// represent. Never expected to actually throw today.
    private struct SealFailureError: Error {}

    /// What an encrypted `response.record` is authenticated against besides its contents: the key
    /// it was stored under.
    ///
    /// Without it a record is valid wherever it is found, and anyone who can write the cache
    /// directory can copy the record of one URL under another's name and have the second URL
    /// answered with the first one's response, authentic as far as the check goes. A record
    /// written before this was bound to anything does not open under it, which makes it a miss
    /// that the next request for the key writes over.
    private static func associatedData(forResponseOf key: String) -> Data {
        Data("request-dl.cache.response.v1\n\(key)".utf8)
    }

    /// What every chunk of an encrypted `data.record` is authenticated against besides its
    /// contents and position: the key it was stored under, so it is not the body of another's.
    ///
    /// Without it a body is valid wherever it is found, and anyone who can write the cache
    /// directory can move the `data.record` of one URL under another's name and have the second
    /// answered with the first one's body behind its own head, every part authentic as far as
    /// the checks go. A body written before this was bound to anything is also a different file
    /// format (see `EncryptedFileStreamBuffer`), so it does not open: it is a miss that the next
    /// request for the key writes over.
    ///
    /// - Note: Binding the body to its key, not to the particular `response.record` next to it,
    /// leaves a body replaced by an older one for the same key. That is a rollback of the whole
    /// entry, which nothing stored beside the entry can detect anyway: whoever can write one of
    /// its files can write both back to an older, consistent state.
    static func associatedData(forBodyOf key: String) -> Data {
        Data("request-dl.cache.body.v1\n\(key)".utf8)
    }

    private func writeAndClose(_ data: Data, to url: URL, key: String) async throws {
        let payload: Data

        if let encryptionKey {
            // `.combined` bundles a fresh random nonce with the ciphertext and tag in one blob,
            // self-describing, no extra framing needed for a file this small (`response.record`
            // is metadata/headers, never the response body). `nil` only when a non-default
            // nonce size was used, which never happens here (no explicit nonce is passed). It's
            // guarded rather than force-unwrapped so a future change can't silently start
            // writing plaintext under this branch; it throws instead, same as any other write
            // failure.
            guard
                let combined = try AES.GCM.seal(
                    data,
                    using: encryptionKey.symmetricKey,
                    authenticating: Self.associatedData(forResponseOf: key)
                ).combined
            else {
                throw SealFailureError()
            }
            payload = combined
        } else {
            payload = data
        }

        let handle = try await Internals.fileSystem.openFile(
            forWritingAt: url.filePath,
            options: .newFile(replaceExisting: true, permissions: .ownerReadWrite)
        )

        do {
            try await handle.write(contentsOf: payload, toAbsoluteOffset: .zero)
            try await Internals.uncancellable { try await handle.close() }
        } catch {
            try? await Internals.uncancellable { try await handle.close() }
            throw error
        }
    }

    #if canImport(Darwin)
    /// Applies `fileProtection` to a freshly written record's `response.record` and its
    /// still-empty `data.record`.
    ///
    /// - Note: `data.record` holds no bytes yet at this point: `allocateBuffer` creates it empty
    /// and `Internals.FileBuffer` streams into it afterwards, at a moment this type doesn't
    /// control, so the class can't be applied retroactively. Setting it on the empty file here
    /// means the later open (`.modifyFile(createIfNecessary: true, ...)`) finds it already there,
    /// with the same outcome as creating the whole file with the class.
    private func applyFileProtection(to record: Record) async {
        guard let fileProtection else { return }

        #if targetEnvironment(simulator)
        // Every Apple Simulator backs its file system with the host Mac's plain APFS volume,
        // not the per-class, hardware-derived encryption real devices use. A protection class
        // set here has no effect and does not even round-trip back through
        // `FileManager.attributesOfItem`. Skipping outright avoids paying for syscalls that can
        // never do anything, on the same shared thread pool every other blocking file op in
        // `Internals` already contends for. `data.record` keeps whatever class the volume gives
        // it by default, exactly as it would with `fileProtection` unset.
        return
        #else
        let responsePath = record.responseURL.path
        let dataPath = record.dataURL.path

        try? await Internals.FileSystemManager.run {
            let attributes: [FileAttributeKey: Any] = [.protectionKey: fileProtection]

            try? FileManager.default.setAttributes(attributes, ofItemAtPath: responsePath)
            try? FileManager.default.setAttributes(attributes, ofItemAtPath: dataPath)
        }
        #endif
    }

    /// Applies `fileProtection` to a `response.record` that already exists on disk: the
    /// revalidation rewrite in `updateCached`, where (unlike `allocateBuffer`) there is no
    /// `data.record` left to pre-create, since it was moved forward from the old record as-is,
    /// class and all.
    private func applyFileProtection(toResponseRecordAt url: URL) async {
        guard let fileProtection else { return }

        #if targetEnvironment(simulator)
        // See the identical guard in `applyFileProtection(to:)` above: a protection class has
        // no effect, and does not even round-trip back through `FileManager.attributesOfItem`,
        // in any Apple Simulator.
        return
        #else
        let path = url.path

        try? await Internals.FileSystemManager.run {
            try? FileManager.default.setAttributes([.protectionKey: fileProtection], ofItemAtPath: path)
        }
        #endif
    }
    #endif

    private func record(_ key: String, createdAt date: Date? = nil) async -> Record? {
        switch date {
        case .none:
            return await record(forKey: key)
        case .some(let date):
            let record = await Record(directory: directory, key: key, at: date)

            // From the moment it exists, so that a write of the same key that finishes before
            // this one is found does not leave it behind.
            index.noteDirectory(key, named: record.url.lastPathComponent, date: date)
            return record
        }
    }

    /// Finds the existing record for `key` through `index`, one targeted stat pair instead
    /// of a full directory scan. See `Index`'s doc for what keeps this in sync with writes and
    /// removals, and what it deliberately doesn't cover.
    private func record(forKey key: String) async -> Record? {
        // The scan only decides *which directory* holds `key`, from the names alone, and the
        // record it finds is re-opened with the full retry budget right below. A write made
        // through this same instance never needs the scan: `allocateBuffer`/`updateCached`
        // publish their location into `index` directly, so that entry is already a hit above.
        guard let url = await index.location(for: key, scan: { await self.scannedLocations(for: key) })
        else {
            return nil
        }

        guard let record = await Record(url) else {
            // The directory the index pointed to turned out to be gone or unreadable: stale, so
            // drop it. Guarded so a newer write that already replaced this mapping isn't
            // clobbered by a check that started against the old one.
            index.remove(key, ifLocation: url)
            return nil
        }

        // A location the scan found was not looked into past its name. One this value wrote is
        // trusted as it is: its write is in this process, and ``DataCache`` does not read a key
        // while it is being written.
        guard index.isUnverified(key) else {
            return record
        }

        if await record.isFinished {
            index.markVerified(key, ifLocation: url)
            return record
        }

        // Not closed: another process is still writing it, or it is what a killed one left. Its
        // body is not a response. What the scan says about this key, looking at it, is the entry
        // before it (or nothing), and the leftover is removed once it is old enough.
        index.remove(key, ifLocation: url)

        guard
            let found = await scannedLocations(for: key).first(where: { $0.key == key }),
            let verified = await Record(found.url)
        else {
            return nil
        }

        index.set(key, location: found.url)
        return verified
    }

    /// Where the entries of the directory are, read from their names alone.
    ///
    /// A record directory is named after its creation date and its key, so finding out where a
    /// key lives needs no `stat` of any entry: that is what keeps the first lookup after a
    /// launch from costing a read of every entry in the cache.
    ///
    /// Only the entry of `targetKey`, the one the caller is about to read, is looked into. The
    /// newest directory of that key that is whole wins, checked without the retry budget. An
    /// incomplete one next to it is looked at too: when it has sat untouched for `orphanAge` it is
    /// what a write cut short by the process being killed leaves, and it is removed.
    ///
    /// When none is whole, the newest of the incomplete ones that remain is given the full budget,
    /// which covers a file another process wrote a moment ago that a stat has not seen yet. A key
    /// whose directories are all orphans costs no retry at all.
    ///
    /// Every other key is recorded as found, unchecked: it is checked when it is looked up, and an
    /// entry that turns out to be gone is dropped from the index then.
    ///
    /// Several directories for one key (a write that lost a race, a revalidation) are not
    /// ambiguous: the newest wins.
    private func scannedLocations(for targetKey: String) async -> [(key: String, url: URL, isVerified: Bool)] {
        guard let names = try? await directoryEntryNames() else {
            return []
        }

        var newest: [String: (url: URL, date: Date)] = [:]
        var candidates: [(url: URL, date: Date)] = []

        for name in names {
            guard let (key, date) = Record.getKeyAndDate(named: name) else {
                continue
            }

            let url = recordURL(named: name)

            if key == targetKey {
                candidates.append((url, date))
            } else if date > (newest[key]?.date ?? .distantPast) {
                newest[key] = (url, date)
            }
        }

        var locations = newest.map { (key: $0.key, url: $0.value.url, isVerified: false) }

        candidates.sort { $0.date > $1.date }

        var chosen: URL?
        var incomplete: [URL] = []

        // The ones whose files are all there, but whose write was never closed.
        var unfinished: Set<URL> = []

        for candidate in candidates {
            if let record = await Record(candidate.url, retryOnMiss: false) {
                if await record.isFinished {
                    chosen = candidate.url
                    break
                }

                unfinished.insert(candidate.url)
            }

            incomplete.append(candidate.url)
        }

        let orphans = await removeOrphans(among: incomplete)
        incomplete.removeAll { orphans.contains($0) }

        if chosen == nil,
            let newestIncomplete = incomplete.first,
            !unfinished.contains(newestIncomplete),
            await Record(newestIncomplete) != nil
        {
            chosen = newestIncomplete
        }

        if let chosen {
            locations.append((key: targetKey, url: chosen, isVerified: true))
        }

        return locations
    }

    /// Every directory of `key`, by name alone, whatever its state.
    func directories(forKey key: String) async -> [(url: URL, date: Date)] {
        guard let names = try? await directoryEntryNames() else {
            return []
        }

        return names.compactMap { name -> (url: URL, date: Date)? in
            guard let (found, date) = Record.getKeyAndDate(named: name), found == key else {
                return nil
            }

            return (recordURL(named: name), date)
        }
    }

    /// Every entry of the directory that is whole, checked with no retry.
    ///
    /// The source of truth for anything that has to see every entry regardless of what `index`
    /// knows: `freeSpace`'s eviction accounting and `removeAll(since:)` call this directly, so a
    /// duplicate directory from a lost write race (two concurrent writers for the same key)
    /// stays visible and gets swept up like any other entry. A miss on an entry is as likely a
    /// write still in progress as a missing one, so none is given the retry budget.
    private func records() async -> [Record] {
        await scan().whole
    }

    /// Every whole entry with its size, and the incomplete ones, measured once for all the
    /// callers that ask while it is going on.
    ///
    /// A launch starts many writes at once, and until the first of them finishes none has a
    /// usage estimate, so each one used to read and stat the whole directory on its own. The
    /// answer is the same for all of them, and a stat a moment stale only makes the estimate
    /// off by the writes of that moment, which the next unskipped `freeSpace` corrects.
    private func measure() async -> Measurement {
        await measuring.run { [self] in
            let scanned = await scan()
            let sizes = await Self.mapConcurrently(scanned.whole) { await $0.size }

            return Measurement(
                entries: Array(zip(scanned.whole, sizes)).map { (record: $0, size: $1) },
                incomplete: scanned.incomplete
            )
        }
    }

    /// The entries of the directory, whole ones as records and the others, the incomplete ones,
    /// as their URLs. Names that are not a record directory's are left out of both.
    private func scan() async -> (whole: [Record], incomplete: [URL]) {
        guard let names = try? await directoryEntryNames() else {
            return ([], [])
        }

        let urls =
            names
            .filter { $0.hasSuffix(".\(Record.pathExtension)") }
            .map { recordURL(named: $0) }

        let checked = await Self.mapConcurrently(urls) { (url: $0, record: await Record($0, retryOnMiss: false)) }

        return (
            checked.compactMap(\.record),
            checked.filter { $0.record == nil && Record.getKeyAndDate($0.url) != nil }.map(\.url)
        )
    }

    /// Removes each of `urls` that has gone untouched for `orphanAge` and returns the ones it
    /// removed.
    ///
    /// Only for directories already found incomplete or unfinished. A write creates the files of
    /// its record directory moments after the directory itself, and a body keeps being written
    /// to its file until the write is closed, so one that stays untouched for this long (see
    /// ``lastActivity(of:)``) belongs to a process that is gone. The directory name's own date is
    /// no help here: it is the date of the response, not of the write. A directory whose date
    /// cannot be read is left alone.
    @discardableResult
    private func removeOrphans(among urls: [URL]) async -> Set<URL> {
        guard !urls.isEmpty else {
            return []
        }

        let limit = Date().addingTimeInterval(-orphanAge)

        let ages = await Self.mapConcurrently(urls) { await Self.lastActivity(of: $0) }

        var removed: Set<URL> = []

        for (url, modified) in zip(urls, ages) {
            if let modified, modified <= limit {
                await removeRecord(at: url)
                removed.insert(url)
            }
        }

        return removed
    }

    /// When something last happened in the record directory at `url`: the newest modification date
    /// of the directory and of the two files in it.
    ///
    /// The directory's own date moves when a file is created or removed in it, which a write does
    /// at its start and no more. The body file is what a download that is still going on keeps
    /// touching, so a download that takes longer than the orphan age is not taken for the leftover
    /// of one that was killed.
    private static func lastActivity(of url: URL) async -> Date? {
        var newest: Date?

        for path in [
            url.filePath.string,
            url.appendingPathComponent(Record.dataPath).filePath.string,
            url.appendingPathComponent(Record.responsePath).filePath.string,
        ] {
            if let date = await Internals.modificationDate(atPath: path), date > (newest ?? .distantPast) {
                newest = date
            }
        }

        return newest
    }

    /// `transform` applied to every input, a few at a time, in the order of the inputs.
    ///
    /// For file system calls that each wait for a turn on the file pool: one after another they
    /// add their latencies up, a few at once they overlap.
    private static func mapConcurrently<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        width: Int = 16,
        _ transform: @escaping @Sendable (Input) async -> Output
    ) async -> [Output] {
        await withTaskGroup(of: (Int, Output).self) { group in
            var results: [(Int, Output)] = []
            var next = 0

            func addNext() {
                guard next < inputs.count else {
                    return
                }

                let index = next
                next += 1

                group.addTask { (index, await transform(inputs[index])) }
            }

            for _ in 0..<min(width, inputs.count) {
                addNext()
            }

            for await result in group {
                results.append(result)
                addNext()
            }

            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
