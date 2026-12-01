//
// See LICENSE for this package's licensing information.
//

#if canImport(UIKit) || canImport(AppKit)

import Foundation
import SwiftAsyncStream

/// The decoded images an ``RDLImageLoader`` has loaded, kept in memory so a view can show one in
/// the same turn it is asked to, instead of after a read from the disk and a decode.
///
/// An `NSCache`: thread safe, so it is read from the main actor without waiting for the loader,
/// and emptied by the system when memory runs low. It is bounded by the cost of the images,
/// their size in memory in bytes, and, as a second bound, by how many there are
/// (``maximumCount``): an image that costs next to nothing is still an object, and an entry is
/// only dropped for its age when it is looked up.
///
/// A limit of `0` turns it off: nothing is kept, and what was kept is dropped.
///
/// An entry also has a time to live, counted from the moment it was written (not from the last
/// time it was read): once it is over, the entry is a miss and is removed. `nil` keeps entries
/// until the limit or the system evicts them.
final class RDLImageMemoryCache: @unchecked Sendable {

    /// What a loader keeps when it is not told otherwise: room for a few dozen thumbnails or a few
    /// full-screen images.
    static let defaultLimit = 64 * 1_024 * 1_024

    /// What entries live for when a loader is not told otherwise: 5 minutes.
    static let defaultTimeToLive: TimeInterval = 300

    /// The most entries kept, whatever they cost. An `NSCache` with only a cost limit holds as many
    /// small entries as are given to it.
    static let maximumCount = 1_024

    private final class Entry {
        let image: PlatformImage
        let origin: RDLImageLoader.Origin
        let storedAt: Date

        init(_ image: PlatformImage, origin: RDLImageLoader.Origin, storedAt: Date) {
            self.image = image
            self.origin = origin
            self.storedAt = storedAt
        }
    }

    private let cache = NSCache<NSString, Entry>()
    private let lock = Lock()
    private var _limit = 0
    private var _timeToLive: TimeInterval?
    private var _removals = 0
    private let now: @Sendable () -> Date

    init(
        limit: Int,
        timeToLive: TimeInterval? = RDLImageMemoryCache.defaultTimeToLive,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        cache.countLimit = Self.maximumCount
        self.limit = limit
        self.timeToLive = timeToLive
    }

    /// How long an entry is good for, in seconds, from when it was written. `nil` (or
    /// `.infinity`) for as long as it stays in memory. Applies to the entries already there.
    ///
    /// A negative value is the same as `0`: every entry is a miss. So is `nan`, which compares as
    /// neither older nor younger than anything and would otherwise never expire.
    var timeToLive: TimeInterval? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _timeToLive
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _timeToLive = newValue.map { $0.isNaN ? 0 : $0 }
        }
    }

    /// How many times an image was removed, or the cache was emptied, since it was created.
    ///
    /// A load notes it before it starts and hands it back to ``insert(_:for:ifRemovalsAre:)``,
    /// which keeps the image only when it has not changed: a removal that happened while the load
    /// was running is not undone by the load finishing. It counts every removal, not just the
    /// one of the same `id`, so an unrelated removal can cost a running load its write; that is
    /// a miss later, never a stale image.
    var removals: Int {
        lock.lock()
        defer { lock.unlock() }
        return _removals
    }

    var limit: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _limit
        }
        set {
            lock.lock()
            defer { lock.unlock() }

            _limit = max(0, newValue)

            // `totalCostLimit == 0` means no limit to an `NSCache`, the opposite of off.
            cache.totalCostLimit = max(1, _limit)

            if _limit == 0 {
                _removals += 1
                cache.removeAllObjects()
            }
        }
    }

    /// The image kept for `id`, unless its time is over: that entry is removed and counts as a miss.
    ///
    /// - Parameter origin: When not `nil`, only an entry written by that kind of load is a hit. An
    /// entry of the other kind is left where it is: it is a miss for this look-up, not an expired
    /// one.
    func image(for id: String, origin: RDLImageLoader.Origin? = nil) -> PlatformImage? {
        guard let entry = cache.object(forKey: id as NSString) else {
            return nil
        }

        if let origin, entry.origin != origin {
            return nil
        }

        if let timeToLive, now().timeIntervalSince(entry.storedAt) >= timeToLive {
            cache.removeObject(forKey: id as NSString)
            return nil
        }

        return entry.image
    }

    /// Keeps `image` for `id`, remembering which kind of load produced it. A later write for the
    /// same `id` replaces it, whatever its origin.
    ///
    /// - Parameter removals: The value of ``removals`` when the load that produced `image` began.
    /// When it is not the current one, something was removed since, so the image is dropped
    /// instead of kept. `nil` keeps it whatever happened.
    func insert(
        _ image: PlatformImage,
        encodedLength: Int = 0,
        for id: String,
        origin: RDLImageLoader.Origin,
        ifRemovalsAre removals: Int? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard _limit > 0, removals == nil || removals == _removals else {
            return
        }

        cache.setObject(
            Entry(image, origin: origin, storedAt: now()),
            forKey: id as NSString,
            cost: Self.cost(of: image, encodedLength: encodedLength)
        )
    }

    func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }

        _removals += 1
        cache.removeObject(forKey: id as NSString)
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }

        _removals += 1
        cache.removeAllObjects()
    }

    /// What the image takes in memory: its pixels, four bytes each, and never less than the bytes
    /// it was decoded from, which it holds on to until it is drawn. Never `0`, so an image always
    /// counts for something.
    ///
    /// On AppKit an image may have several representations (a multi-page TIFF, an icon with many
    /// sizes) and every one of them counts.
    static func cost(of image: PlatformImage, encodedLength: Int = 0) -> Int {
        #if canImport(UIKit)
        let pixels = Double(image.size.width * image.scale) * Double(image.size.height * image.scale)
        #else
        var pixels = 0.0

        for representation in image.representations {
            pixels += Double(representation.pixelsWide) * Double(representation.pixelsHigh)
        }

        if image.representations.isEmpty {
            pixels = Double(image.size.width) * Double(image.size.height)
        }
        #endif

        let decoded = pixels.isFinite && pixels > 0 ? Int(min(pixels * 4, Double(Int.max / 2))) : 0

        return max(1, decoded, encodedLength)
    }
}

#endif
