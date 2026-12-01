//
// See LICENSE for this package's licensing information.
//

import Foundation
import SwiftAsyncStream
import Testing

@_spi(Private) @testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit

@MainActor
struct NSImageViewRequestDLTests {

    @Test
    func setImageAppliesTheLoadedImage() async throws {
        // Given
        let imageView = NSImageView()
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(id: "one", task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }) { _ in
            signal.signal()
        }
        try await signal.wait()

        // Then
        #expect(imageView.image != nil)
    }

    @Test
    func placeholderIsAppliedImmediately() {
        // Given
        let imageView = NSImageView()
        let placeholder = NSImage()

        // When
        imageView.rdl.setImage(
            id: "slow",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            },
            placeholder: placeholder
        )

        // Then
        #expect(imageView.image === placeholder)
        imageView.rdl.cancel()
    }

    @Test
    func startingALoadClearsTheCurrentImageWhenThereIsNoPlaceholder() {
        // Given
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(
            id: "clears",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            }
        )

        // Then
        #expect(imageView.image == nil)
        imageView.rdl.cancel()
    }

    @Test
    func startingALoadByURLClearsTheCurrentImage() {
        // Given
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(with: URL(string: "https://invalid.invalid/image.png")!)

        // Then
        #expect(imageView.image == nil)
        imageView.rdl.cancel()
    }

    @Test
    func placeholderReplacesTheCurrentImage() {
        // Given
        let imageView = NSImageView()
        imageView.image = NSImage()
        let placeholder = NSImage()

        // When
        imageView.rdl.setImage(
            id: "replaces",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            },
            placeholder: placeholder
        )

        // Then
        #expect(imageView.image === placeholder)
        imageView.rdl.cancel()
    }

    @Test
    func keepingTheCurrentImageLeavesTheViewUntouchedWhileLoading() {
        // Given
        let imageView = NSImageView()
        let current = NSImage()
        imageView.image = current

        // When
        imageView.rdl.setImage(
            id: "keeps",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            },
            placeholder: NSImage(),
            keepsCurrentImageWhileLoading: true
        )

        // Then
        #expect(imageView.image === current)
        imageView.rdl.cancel()
    }

    @Test
    func keepingTheCurrentImageStillShowsThePlaceholderOnAnEmptyView() {
        // Given
        let imageView = NSImageView()
        let placeholder = NSImage()

        // When
        imageView.rdl.setImage(
            id: "keeps-empty",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            },
            placeholder: placeholder,
            keepsCurrentImageWhileLoading: true
        )

        // Then
        #expect(imageView.image === placeholder)
        imageView.rdl.cancel()
    }

    @Test
    func keepingTheCurrentImageStillAppliesTheLoadedImage() async throws {
        // Given
        let imageView = NSImageView()
        let current = NSImage()
        imageView.image = current
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "keeps-then-applies",
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) },
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }
        try await signal.wait()

        // Then
        #expect(imageView.image != nil)
        #expect(imageView.image !== current)
    }

    @Test
    func reusingTheImageViewCancelsThePreviousLoad() async throws {
        // Given
        let imageView = NSImageView()
        let firstCompleted = Flag()
        let secondSignal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "first",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 300_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            }
        ) { _ in
            Task { await firstCompleted.set() }
        }

        imageView.rdl.setImage(id: "second", task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }) { _ in
            secondSignal.signal()
        }

        try await secondSignal.wait()

        // Give the first task's sleep enough time to also finish, to prove its completion never
        // fires once superseded.
        try await Task.sleep(nanoseconds: 500_000_000)

        // Then
        #expect(await !firstCompleted.value)
        #expect(imageView.image != nil)
    }

    @Test
    func cancelStopsThePendingLoad() async throws {
        // Given
        let imageView = NSImageView()
        let completed = Flag()

        // When
        imageView.rdl.setImage(
            id: "cancel-me",
            task: StubImageTask {
                try await Task.sleep(nanoseconds: 200_000_000)
                return .init(head: .stub, payload: .onePixelPNG)
            }
        ) { _ in
            Task { await completed.set() }
        }
        imageView.rdl.cancel()

        try await Task.sleep(nanoseconds: 400_000_000)

        // Then
        #expect(await !completed.value)
    }

    /// The completion not firing is not the same as the request being stopped: a cell that is
    /// reused has to free the connection of the image it no longer shows.
    @Test
    func reusingTheImageViewInterruptsTheRequestOfThePreviousLoad() async throws {
        // Given
        let imageView = NSImageView()
        let started = Flag()
        let interrupted = Flag()

        imageView.rdl.setImage(
            id: "interrupted-by-reuse-\(UUID())",
            task: StubImageTask {
                await started.set()

                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    await interrupted.set()
                    throw error
                }

                return .init(head: .stub, payload: .onePixelPNG)
            }
        )

        try await eventually { await started.value }

        // When
        imageView.rdl.setImage(
            id: "replacement-\(UUID())",
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }
        )

        // Then
        try await eventually { await interrupted.value }
    }

    @Test
    func cancelInterruptsTheRequestOfThePendingLoad() async throws {
        // Given
        let imageView = NSImageView()
        let started = Flag()
        let interrupted = Flag()

        imageView.rdl.setImage(
            id: "interrupted-by-cancel-\(UUID())",
            task: StubImageTask {
                await started.set()

                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    await interrupted.set()
                    throw error
                }

                return .init(head: .stub, payload: .onePixelPNG)
            }
        )

        try await eventually { await started.value }

        // When
        imageView.rdl.cancel()

        // Then
        try await eventually { await interrupted.value }
    }
    // MARK: - Images already in memory

    private static func warmedLoader(id: String) async throws -> (loader: RDLImageLoader, image: NSImage) {
        let loader = RDLImageLoader()
        let image = try await loader.load(id: id, task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) })
        return (loader, image)
    }

    private static func failing() -> StubImageTask {
        StubImageTask { throw OfflineError() }
    }

    /// Fails after a while. A second call for the same `id` joins this download, so both calls
    /// see the same failure, which is what a test of two calls in a row needs.
    private static func slowFailing(_ nanoseconds: UInt64 = 200_000_000) -> StubImageTask {
        StubImageTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw OfflineError()
        }
    }

    private static func slow(_ nanoseconds: UInt64 = 300_000_000) -> StubImageTask {
        StubImageTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            return .init(head: .stub, payload: .onePixelPNG)
        }
    }

    /// The case the memory cache is for: a cell comes back to an image it already showed. The view
    /// has to hold that image in the same turn, not an empty frame first.
    @Test
    func anImageInMemoryIsShownAtOnceInsteadOfClearingTheView() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "warm")
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(id: "warm", task: Self.slow(), placeholder: NSImage(), loader: loader)

        // Then
        #expect(imageView.image === cached)
        imageView.rdl.cancel()
    }

    @Test
    func anImageInMemoryIsShownAtOnceForALoadByURL() async throws {
        // Given
        let url = URL(string: "https://invalid.invalid/warm.png")!
        let loader = RDLImageLoader()
        let cached = try await loader.load(
            origin: .url,
            id: url.absoluteString,
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }
        )
        let imageView = NSImageView()

        // When
        imageView.rdl.setImage(with: url, loader: loader)

        // Then
        #expect(loader.cachedImage(url: url) === cached)
        #expect(imageView.image === cached)
        imageView.rdl.cancel()
    }

    @Test
    func anImageInMemoryIsShownEvenWhenKeepingTheCurrentImageOfAnotherView() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "warm-keeps")
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(id: "warm-keeps", task: Self.slow(), loader: loader, keepsCurrentImageWhileLoading: true)

        // Then
        #expect(imageView.image === cached)
        imageView.rdl.cancel()
    }

    /// The copy in memory only shows something sooner: the request still runs, with whatever it
    /// says, and its result replaces the copy.
    @Test
    func anImageInMemoryDoesNotStandInForTheRequest() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "warm-runs")
        let imageView = NSImageView()
        let signal = AsyncSignal()
        let ran = Flag()

        // When
        imageView.rdl.setImage(
            id: "warm-runs",
            task: StubImageTask {
                await ran.set()
                return .init(head: .stub, payload: .onePixelPNG)
            },
            loader: loader
        ) { _ in
            signal.signal()
        }

        #expect(imageView.image === cached)
        try await signal.wait()

        // Then
        #expect(await ran.value)
        #expect(imageView.image != nil)
        #expect(imageView.image !== cached)
        #expect(loader.cachedImage(id: "warm-runs") !== cached)
    }

    @Test
    func anImageInMemoryForAnotherIDDoesNotShowUp() async throws {
        // Given
        let (loader, _) = try await Self.warmedLoader(id: "warm-other")
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(id: "not-warm", task: Self.slow(), loader: loader)

        // Then
        #expect(imageView.image == nil)
        imageView.rdl.cancel()
    }

    @Test
    func removingTheImageInMemoryBringsBackClearingTheView() async throws {
        // Given
        let (loader, _) = try await Self.warmedLoader(id: "warm-removed")
        loader.removeCachedImage(id: "warm-removed")
        let imageView = NSImageView()
        imageView.image = NSImage()
        let placeholder = NSImage()

        // When
        imageView.rdl.setImage(id: "warm-removed", task: Self.slow(), placeholder: placeholder, loader: loader)

        // Then
        #expect(imageView.image === placeholder)
        imageView.rdl.cancel()
    }

    @Test
    func aLoaderWithoutAMemoryCacheKeepsClearingTheView() async throws {
        // Given
        let loader = RDLImageLoader(dataCache: DataCache(suiteName: UUID().uuidString), memoryCacheLimit: 0)
        _ = try await loader.load(id: "off", task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) })
        let imageView = NSImageView()
        imageView.image = NSImage()

        // When
        imageView.rdl.setImage(id: "off", task: Self.slow(), loader: loader)

        // Then
        #expect(loader.cachedImage(id: "off") == nil)
        #expect(imageView.image == nil)
        imageView.rdl.cancel()
    }

    /// Reusing the view for another image cancels the load of the one it showed, and the image of
    /// that load, which was put on screen at once, does not come back when its request ends late.
    @Test
    func reusingAViewShowingAnImageInMemoryNeverBringsItBack() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "warm-first")
        let imageView = NSImageView()
        let firstCompleted = Flag()
        let secondSignal = AsyncSignal()

        imageView.rdl.setImage(id: "warm-first", task: Self.slow(), loader: loader) { _ in
            Task { await firstCompleted.set() }
        }
        #expect(imageView.image === cached)

        // When
        imageView.rdl.setImage(
            id: "second",
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) },
            loader: loader
        ) { _ in
            secondSignal.signal()
        }

        // Then
        #expect(imageView.image == nil)
        try await secondSignal.wait()
        try await Task.sleep(nanoseconds: 500_000_000)

        #expect(await !firstCompleted.value)
        #expect(imageView.image != nil)
        #expect(imageView.image !== cached)
    }

    /// Two loads race for one view, and the one started last is the one that arrives first.
    @Test
    func theLastLoadStartedWinsWhenTheEarlierOneArrivesAfterIt() async throws {
        // Given
        let loader = RDLImageLoader()
        let imageView = NSImageView()
        let firstCompleted = Flag()
        let secondSignal = AsyncSignal()

        // When
        imageView.rdl.setImage(id: "race-first", task: Self.slow(400_000_000), loader: loader) { _ in
            Task { await firstCompleted.set() }
        }
        imageView.rdl.setImage(
            id: "race-second",
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) },
            loader: loader
        ) { _ in
            secondSignal.signal()
        }

        try await secondSignal.wait()
        let shown = imageView.image
        try await Task.sleep(nanoseconds: 600_000_000)

        // Then
        #expect(shown != nil)
        #expect(imageView.image === shown)
        #expect(await !firstCompleted.value)
        #expect(loader.cachedImage(id: "race-second") != nil)
        #expect(loader.cachedImage(id: "race-first") == nil)
    }
    // MARK: - A URL in memory is not requested

    /// Nothing listens there, so a request would end in a refused connection and say so to the
    /// completion: that nothing arrives is how these tests know there was none.
    private static let unreachable = URL(string: "http://127.0.0.1:1/avatar.png")!

    private static func warmedLoader(
        url: URL,
        timeToLive: TimeInterval? = 300
    ) async throws -> (loader: RDLImageLoader, image: NSImage) {
        let loader = RDLImageLoader(
            dataCache: DataCache(suiteName: UUID().uuidString),
            memoryCacheLimit: 1_024 * 1_024,
            memoryCacheTimeToLive: timeToLive
        )

        let image = try await loader.load(
            origin: .url,
            id: url.absoluteString,
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }
        )

        return (loader, image)
    }

    @Test
    func aURLInMemoryIsShownAndCompletedAtOnceWithoutARequest() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(url: Self.unreachable)
        let imageView = NSImageView()
        imageView.image = NSImage()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader) { result in
            results.withLockedValue { $0.append(result) }
        }

        // Then: before the method's caller has run again
        #expect(imageView.image === cached)
        #expect(results.withLockedValue { $0 }.count == 1)
        #expect(try results.withLockedValue { $0 }[0].get() === cached)
        #expect(await loader.waiterCountForTesting(id: Self.unreachable.absoluteString) == 0)

        // A request would have failed by now, and said so.
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(results.withLockedValue { $0 }.count == 1)
        #expect(imageView.image === cached)
    }

    @Test
    func refreshingShowsTheURLInMemoryAndMakesTheRequestAnyway() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(url: Self.unreachable)
        let imageView = NSImageView()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader, refreshing: true) { result in
            results.withLockedValue { $0.append(result) }
        }

        // Then
        #expect(imageView.image === cached)
        #expect(results.withLockedValue { $0 }.isEmpty)

        try await eventually { results.withLockedValue { $0 }.count == 1 }

        // The request failed, and what was on screen stays.
        if case .success = results.withLockedValue({ $0 })[0] {
            Issue.record("The request was expected to fail")
        }
        #expect(imageView.image === cached)
        #expect(loader.cachedImage(url: Self.unreachable) === cached)
    }

    @Test
    func anExpiredURLInMemoryIsAMissAndRunsTheRequest() async throws {
        // Given
        let (loader, _) = try await Self.warmedLoader(url: Self.unreachable, timeToLive: 0.05)
        try await Task.sleep(nanoseconds: 150_000_000)
        let imageView = NSImageView()
        imageView.image = NSImage()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader) { result in
            results.withLockedValue { $0.append(result) }
        }

        // Then
        #expect(imageView.image == nil)
        #expect(loader.cachedImage(url: Self.unreachable) == nil)

        try await eventually { results.withLockedValue { $0 }.count == 1 }
    }

    @Test
    func withoutATimeToLiveAURLInMemoryDoesNotExpire() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(url: Self.unreachable, timeToLive: nil)
        try await Task.sleep(nanoseconds: 150_000_000)
        let imageView = NSImageView()

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader)

        // Then
        #expect(imageView.image === cached)
    }

    @Test
    func removingTheURLFromMemoryMakesTheNextCallRunTheRequest() async throws {
        // Given
        let (loader, _) = try await Self.warmedLoader(url: Self.unreachable)
        loader.removeCachedImage(url: Self.unreachable)
        let imageView = NSImageView()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader) { result in
            results.withLockedValue { $0.append(result) }
        }

        // Then
        #expect(imageView.image == nil)
        try await eventually { results.withLockedValue { $0 }.count == 1 }
    }

    /// The variant with a task is the caller's: its policy, headers and credentials, and its own
    /// key. A copy in memory is shown first and the request runs, whatever the copy's age.
    @Test
    func aTaskAlwaysRunsItsRequestEvenWithAValidImageInMemory() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(url: URL(string: "https://example.com/account-a.png")!)
        let imageView = NSImageView()
        let ran = Flag()
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "https://example.com/account-a.png",
            task: StubImageTask {
                await ran.set()
                return .init(head: .stub, payload: .onePixelPNG)
            },
            loader: loader
        ) { _ in
            signal.signal()
        }

        #expect(imageView.image === cached)
        try await signal.wait()

        // Then
        #expect(await ran.value)
    }

    // MARK: - A copy the request did not confirm

    /// Account A's avatar is in memory under the id account B uses too. B's request fails (offline,
    /// 401, 5xx): the view must not stay showing A's picture.
    @Test
    func aFailedRequestTakesTheImageInMemoryOffTheView() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let signal = AsyncSignal()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(id: "avatar", task: Self.failing(), loader: loader) { result in
            results.withLockedValue { $0.append(result) }
            signal.signal()
        }

        // Then: shown first, and gone once the request is known to have failed.
        #expect(imageView.image === cached)
        try await signal.wait()

        #expect(imageView.image == nil)
        #expect(results.withLockedValue { $0 }.count == 1)
        if case .success = results.withLockedValue({ $0 })[0] {
            Issue.record("The request was expected to fail")
        }
    }

    @Test
    func aFailedRequestPutsThePlaceholderBackInsteadOfTheImageInMemory() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let placeholder = NSImage()
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(id: "avatar", task: Self.failing(), placeholder: placeholder, loader: loader) { _ in
            signal.signal()
        }

        #expect(imageView.image === cached)
        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    /// Keeping the current image is what the view would show without the copy, so it is what it
    /// goes back to.
    @Test
    func aFailedRequestPutsBackTheImageTheViewKeptInsteadOfTheImageInMemory() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let before = NSImage()
        imageView.image = before
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "avatar",
            task: Self.failing(),
            placeholder: NSImage(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        #expect(imageView.image === cached)
        try await signal.wait()

        // Then
        #expect(imageView.image === before)
    }

    /// A second call while the first one's copy is still on the view (a `updateNSView` that runs
    /// twice) must not take that copy for what the view was showing: it was not confirmed, and it
    /// may be the image of another account.
    @Test
    func aSecondCallWhileTheFirstShowsAnImageInMemoryStillPutsThePlaceholderBackOnFailure() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let placeholder = NSImage()
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "avatar",
            task: Self.slowFailing(),
            placeholder: placeholder,
            loader: loader,
            keepsCurrentImageWhileLoading: true
        )
        #expect(imageView.image === cached)

        imageView.rdl.setImage(
            id: "avatar",
            task: Self.failing(),
            placeholder: placeholder,
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        #expect(imageView.image === cached)
        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    @Test
    func aSecondCallWhileTheFirstShowsAnImageInMemoryStillPutsBackWhatTheViewKeptOnFailure() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let before = NSImage()
        imageView.image = before
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "avatar",
            task: Self.slowFailing(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        )
        #expect(imageView.image === cached)

        imageView.rdl.setImage(
            id: "avatar",
            task: Self.failing(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        try await signal.wait()

        // Then
        #expect(imageView.image === before)
    }

    /// Once the first request has been confirmed or has failed, the image on the view is the
    /// view's own, and a later call keeps it.
    @Test
    func aLaterCallKeepsTheImageAnEarlierRequestConfirmed() async throws {
        // Given
        let (loader, _) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let first = AsyncSignal()
        let second = AsyncSignal()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(10_000_000), loader: loader) { _ in
            first.signal()
        }
        try await first.wait()
        let confirmed = try #require(imageView.image)

        // When
        imageView.rdl.setImage(
            id: "avatar",
            task: Self.failing(),
            placeholder: NSImage(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            second.signal()
        }

        try await second.wait()

        // Then: the copy shown while the second request ran was the confirmed image itself.
        #expect(imageView.image === confirmed)
    }

    /// A view that leaves the screen while its image loads is not kept alive by the load.
    @Test
    func aLoadInFlightDoesNotKeepTheImageViewAlive() async throws {
        // Given
        weak var weakView: NSImageView?

        // When
        autoreleasepool {
            let imageView = NSImageView()
            weakView = imageView
            imageView.rdl.setImage(id: "weak", task: Self.slow(5_000_000_000), loader: RDLImageLoader())
        }

        // Then
        #expect(weakView == nil)
    }

    /// The same stale copy through the other call: `setImage(with:)` that keeps the current image
    /// must keep what the view showed before the copy, not the copy, and a failed load by URL has
    /// no copy to take off afterwards.
    @Test
    func aURLCallAfterACopyNobodyConfirmedKeepsWhatTheViewShowedBeforeIt() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let before = NSImage()
        imageView.image = before
        let signal = AsyncSignal()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(), loader: loader, keepsCurrentImageWhileLoading: true)
        #expect(imageView.image === cached)

        // When
        imageView.rdl.setImage(
            with: Self.unreachable,
            placeholder: NSImage(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        #expect(imageView.image === before)
        try await signal.wait()

        // Then
        #expect(imageView.image === before)
    }

    @Test
    func aURLCallAfterACopyNobodyConfirmedOnAnEmptyViewShowsThePlaceholder() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let placeholder = NSImage()
        let signal = AsyncSignal()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(), loader: loader, keepsCurrentImageWhileLoading: true)
        #expect(imageView.image === cached)

        // When
        imageView.rdl.setImage(
            with: Self.unreachable,
            placeholder: placeholder,
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    /// A reused cell shows the image of its previous owner. A call that does not keep it shows a
    /// copy in its place, and a later call that does keep the current image must not bring the
    /// previous owner's image back: what to keep is what the first call would have shown without
    /// the copy, its placeholder.
    @Test
    func aURLCallThatKeepsAfterACopyThatReplacedAnotherOwnersImageEndsOnThePlaceholder() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let previousOwner = NSImage()
        let placeholder = NSImage()
        imageView.image = previousOwner
        let signal = AsyncSignal()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(), placeholder: placeholder, loader: loader)
        #expect(imageView.image === cached)

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader, keepsCurrentImageWhileLoading: true) { _ in
            signal.signal()
        }

        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    @Test
    func aSecondCallThatKeepsAfterACopyThatReplacedAnotherOwnersImageEndsOnThePlaceholder() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let previousOwner = NSImage()
        let placeholder = NSImage()
        imageView.image = previousOwner
        let signal = AsyncSignal()

        imageView.rdl.setImage(
            id: "avatar",
            task: Self.slowFailing(),
            placeholder: placeholder,
            loader: loader
        )
        #expect(imageView.image === cached)

        // When
        imageView.rdl.setImage(
            id: "avatar",
            task: Self.failing(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        ) { _ in
            signal.signal()
        }

        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    /// `cancel()` ends the load that was going to confirm the copy, so the copy goes too.
    @Test
    func cancelTakesAnImageFromMemoryThatNobodyConfirmedOffTheView() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let placeholder = NSImage()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(), placeholder: placeholder, loader: loader)
        #expect(imageView.image === cached)

        // When
        imageView.rdl.cancel()

        // Then
        #expect(imageView.image === placeholder)
    }

    @Test
    func cancelPutsBackWhatTheViewKeptInsteadOfTheImageInMemory() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let before = NSImage()
        imageView.image = before

        imageView.rdl.setImage(
            id: "avatar",
            task: Self.slow(),
            placeholder: NSImage(),
            loader: loader,
            keepsCurrentImageWhileLoading: true
        )
        #expect(imageView.image === cached)

        // When
        imageView.rdl.cancel()

        // Then
        #expect(imageView.image === before)
    }

    /// An image the view has for another reason, such as the one a load by URL put there, is not a
    /// copy awaiting confirmation: `cancel()` leaves it alone.
    @Test
    func cancelLeavesAnImageThatIsNotAnUnconfirmedCopyAlone() async throws {
        // Given
        let (loader, cached) = try await Self.warmedLoader(id: "avatar")
        let imageView = NSImageView()
        let shown = NSImage()

        imageView.rdl.setImage(id: "avatar", task: Self.slow(), loader: loader)
        #expect(imageView.image === cached)
        imageView.image = shown

        // When
        imageView.rdl.cancel()

        // Then
        #expect(imageView.image === shown)
    }

    /// A view that did not get an image from memory is left as it was by a failure.
    @Test
    func aFailedRequestLeavesAViewWithoutAnImageInMemoryAsItWas() async throws {
        // Given
        let imageView = NSImageView()
        let placeholder = NSImage()
        let signal = AsyncSignal()

        // When
        imageView.rdl.setImage(
            id: "nothing-in-memory",
            task: Self.failing(),
            placeholder: placeholder,
            loader: RDLImageLoader()
        ) { _ in
            signal.signal()
        }

        try await signal.wait()

        // Then
        #expect(imageView.image === placeholder)
    }

    /// The task path writes under the `id` it was given: that image was loaded with the task's
    /// headers and credentials, not with the URL alone, so for `setImage(with:)` it is a miss and
    /// the request is made.
    @Test
    func anImageLoadedByATaskWithTheURLAsItsIDIsNotTheAnswerForTheURL() async throws {
        // Given
        let loader = RDLImageLoader()
        _ = try await loader.load(
            id: Self.unreachable.absoluteString,
            task: StubImageTask { .init(head: .stub, payload: .onePixelPNG) }
        )

        let imageView = NSImageView()
        imageView.image = NSImage()
        let results = LockedValueBox<[Result<NSImage, Error>]>([])

        // When
        imageView.rdl.setImage(with: Self.unreachable, loader: loader) { result in
            results.withLockedValue { $0.append(result) }
        }

        // Then: not completed before the method returned, and the request is the one that ends it.
        #expect(loader.cachedImage(url: Self.unreachable) == nil)
        #expect(imageView.image == nil)
        #expect(results.withLockedValue { $0 }.isEmpty)

        try await eventually { results.withLockedValue { $0 }.count == 1 }

        if case .success = results.withLockedValue({ $0 })[0] {
            Issue.record("The request was expected to fail")
        }
    }

    // MARK: - A view that goes away

    @Test
    func deallocatingTheView_cancelsItsLoad() async throws {
        // Given: a load that waits for as long as it is let, as a slow server does.
        let started = Flag()
        let cancelled = Flag()
        let loader = RDLImageLoader()
        var imageView: NSImageView? = NSImageView()

        imageView?.rdl.setImage(
            id: "view-is-gone-\(UUID().uuidString)",
            task: StubImageTask {
                await started.set()

                do {
                    try await Task.sleep(nanoseconds: 120_000_000_000)
                } catch {
                    await cancelled.set()
                    throw error
                }

                return .init(head: .stub, payload: .onePixelPNG)
            },
            loader: loader
        )

        try await eventually { await started.value }

        // When
        imageView = nil

        // Then
        try await eventually { await cancelled.value }
    }
}

// MARK: - Test helpers

private struct StubImageTask: RequestTask {

    let onResult: @Sendable () async throws -> TaskResult<Data>

    func result() async throws -> TaskResult<Data> {
        try await onResult()
    }
}

private struct OfflineError: Error {}

private actor Flag {

    private(set) var value = false

    func set() {
        value = true
    }
}

extension ResponseHead {

    fileprivate static let stub = ResponseHead(
        url: nil,
        status: .init(code: 200, reason: "OK"),
        version: .init(minor: 1, major: 1),
        headers: HTTPHeaders(),
        isKeepAlive: false
    )
}

extension Data {

    fileprivate static let onePixelPNG = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!
}
#endif
