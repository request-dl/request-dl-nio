//
// See LICENSE for this package's licensing information.
//

#if canImport(SwiftUI) && (canImport(UIKit) || canImport(AppKit))
import SwiftUI

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.URL
import struct Foundation.Data
#endif

/// A view that asynchronously loads and displays an image, using RequestDL's request pipeline
/// and cache.
///
/// `RDLImage` mirrors `AsyncImage`, with the same phase-driven and content/placeholder-driven
/// initializers built on a `URL`:
///
/// ```swift
/// RDLImage(url: url) { image in
///     image.resizable()
/// } placeholder: {
///     ProgressView()
/// }
///
/// RDLImage(url: url) { phase in
///     switch phase {
///     case .empty:
///         ProgressView()
///     case .success(let image):
///         image.resizable()
///     case .failure:
///         Image(systemName: "photo")
///     }
/// }
/// ```
///
/// Use the ``init(id:scale:transaction:loader:task:content:)`` initializer when the request needs
/// more than a URL (custom headers, authentication, a specific ``Property/cachePolicy(_:)``,
/// and so on) by building it the same way a ``DataTask`` is built:
///
/// ```swift
/// RDLImage(
///     id: "avatar",
///     task: DataTask {
///         BaseURL("cdn.example.com")
///         Path("avatar.png")
///         CustomHeader(name: "Authorization", value: token)
///     }
/// ) { phase in
///     ...
/// }
/// ```
///
/// Any ``RequestTask`` producing a ``TaskResult`` of `Data` works, so a ``MockedTask`` also drops
/// in directly, which is handy for previews and tests that shouldn't hit the network.
///
/// An image the `loader` already has in memory and that has not expired (see
/// ``RDLImageLoader/memoryCacheTimeToLive``) is the first phase of the view, in the same frame it
/// is created, instead of ``RDLImagePhase/empty``.
///
/// What happens next depends on how the image is asked for: with a `url` that is the whole answer
/// and no request is made, and with a `task` the request still runs and its result replaces the
/// copy (the caller controls the cache policy, headers and credentials, and the key is their own
/// `id`).
///
/// If that request fails, the view goes to ``RDLImagePhase/failure(_:)``: a copy the request did
/// not confirm, which may have been made for another account, is not left on screen.
///
/// Only an image that was loaded by a `url` is the answer for a `url`. One loaded with an `id`
/// and a `task` is not, even when its `id` is that URL's `absoluteString`: the task may have sent
/// credentials the URL path does not. When the account changes, call
/// ``RDLImageLoader/removeAllCachedImages()``.
///
/// Pass `refreshing: true` with a `url` to make the request anyway: the copy is still the first
/// phase, the request's result replaces it, and a failed request leaves it on screen, since it is
/// an answer for that same URL. ``RDLImageLoader/removeCachedImage(url:)`` forgets the copy for
/// every view instead, and the view then starts empty.
///
/// - Important: `id` identifies the request for both restarting the load (when it changes, the
/// current load is cancelled and a new one begins, same as `AsyncImage` reacting to a new `url`)
/// and deduplicating concurrent loads in ``RDLImageLoader``. It can't be derived automatically
/// from an arbitrary ``RequestTask``, so callers supply it explicitly. Use a name that tells the
/// request apart, such as the endpoint plus whatever changes the answer (the user, the size); it
/// does not have to be a URL, and one that equals a URL does not make the image visible to
/// `RDLImage(url:)`.
public struct RDLImage<Content: View>: View {

    // MARK: - Private properties

    @State private var shown: ShownPhase

    private let loadID: LoadID
    private let key: CacheKey?
    private let loader: RDLImageLoader
    private let scale: CGFloat
    private let refreshing: Bool
    private let transaction: Transaction
    private let load: (@Sendable () async throws -> PlatformImage)?
    private let content: (RDLImagePhase) -> Content

    // MARK: - Public properties

    public var body: some View {
        content(phase)
            .task(id: loadID) {
                await runLoad()
            }
    }

    /// What the view shows now. A phase belongs to the request that produced it: when the URL, the
    /// loader or what else decides the request changed, the old phase is the old image, and the
    /// view shows what its copy in memory gives for the new request (or nothing) until the load
    /// that follows has its own.
    private var phase: RDLImagePhase {
        guard shown.loadID == loadID else {
            return Self.plan(for: key, loader: loader, scale: scale, refreshing: refreshing).phase
        }

        return shown.phase
    }

    // MARK: - Private types

    /// What a request is made of: when any of it changes the image is loaded again, not only when
    /// the URL does.
    struct LoadID: Hashable {
        let id: String?
        let loader: ObjectIdentifier
        let scale: CGFloat
        let refreshing: Bool
    }

    /// A phase and the request it is for.
    private struct ShownPhase {
        let phase: RDLImagePhase
        let loadID: LoadID
    }

    /// What a copy in memory is looked up by, and what that copy means for the request.
    enum CacheKey: Equatable {
        /// A URL: a valid copy is the answer, and there is no request.
        case url(URL)

        /// A task's `id`: a valid copy is shown first, and the request still runs.
        case id(String)
    }

    /// What a view starts a load with, given what the loader has in memory.
    struct LoadPlan {

        /// The phase to show first: the copy in memory when there is one, empty otherwise.
        let phase: RDLImagePhase

        /// Whether `phase` is a copy in memory.
        let isCached: Bool

        /// Whether a failed request leaves `phase` on screen. Only a URL's copy, which is an answer
        /// for that URL: a task's copy was not confirmed by its request.
        let keepsCopyOnFailure: Bool

        /// Whether the request is made. `false` only for a URL with a valid copy.
        let runsRequest: Bool
    }

    /// The plan for `key`, looked up in `loader` at this moment, synchronously.
    ///
    /// `refreshing` only changes a URL with a valid copy: its request runs, as a task's does.
    static func plan(
        for key: CacheKey?,
        loader: RDLImageLoader,
        scale: CGFloat,
        refreshing: Bool = false
    ) -> LoadPlan {
        let cached: PlatformImage?
        let hasAnswer: Bool

        switch key {
        case .url(let url):
            cached = loader.cachedImage(url: url)
            hasAnswer = true

        case .id(let id):
            cached = loader.cachedImage(id: id)
            hasAnswer = false

        case nil:
            return LoadPlan(phase: .empty, isCached: false, keepsCopyOnFailure: false, runsRequest: false)
        }

        guard let cached else {
            return LoadPlan(phase: .empty, isCached: false, keepsCopyOnFailure: false, runsRequest: true)
        }

        return LoadPlan(
            phase: .success(Image(platformImage: cached, scale: scale)),
            isCached: true,
            keepsCopyOnFailure: hasAnswer,
            runsRequest: !hasAnswer || refreshing
        )
    }

    // MARK: - Inits

    ///
    /// Creates an image that loads `url` and renders through `content`, driven by the current
    /// ``RDLImagePhase``.
    ///
    /// - Parameters:
    ///    - url: The URL of the image to load. Passing `nil` keeps the view in the ``RDLImagePhase/empty``
    ///    phase without starting a request.
    ///    - scale: The scale to interpret the loaded image at. Only meaningful on platforms
    ///    backed by `UIImage`; ignored on macOS.
    ///    - transaction: The transaction used when the phase changes.
    ///    - loader: The ``RDLImageLoader`` performing the request. Defaults to ``RDLImageLoader/shared``.
    ///    - refreshing: Pass `true` to make the request even when the image is in memory. The copy
    ///    is still the first phase, the request's result replaces it, and a failed request leaves
    ///    it. Defaults to `false`: a copy in memory is the answer and there is no request.
    ///    - content: A closure producing the view to render for the current phase.
    ///
    public init(
        url: URL?,
        scale: CGFloat = 1,
        transaction: Transaction = Transaction(),
        loader: RDLImageLoader = .shared,
        refreshing: Bool = false,
        @ViewBuilder content: @escaping (RDLImagePhase) -> Content
    ) {
        let key = url.map(CacheKey.url)

        let loadID = LoadID(
            id: url.map(RDLImageLoader.key(for:)),
            loader: ObjectIdentifier(loader),
            scale: scale,
            refreshing: refreshing
        )

        self.loadID = loadID
        self.key = key
        self.loader = loader
        self.scale = scale
        self.refreshing = refreshing
        self.transaction = transaction
        self.content = content
        self._shown = State(
            initialValue: ShownPhase(
                phase: Self.plan(for: key, loader: loader, scale: scale, refreshing: refreshing).phase,
                loadID: loadID
            )
        )

        if let url {
            self.load = { try await loader.load(url: url) }
        } else {
            self.load = nil
        }
    }

    ///
    /// Creates an image that loads `task` and renders through `content`, driven by the current
    /// ``RDLImagePhase``.
    ///
    /// - Parameters:
    ///    - id: A stable identifier for the request. See the type-level discussion above.
    ///    - scale: The scale to interpret the loaded image at. Only meaningful on platforms
    ///    backed by `UIImage`; ignored on macOS.
    ///    - transaction: The transaction used when the phase changes.
    ///    - loader: The ``RDLImageLoader`` performing the request. Defaults to ``RDLImageLoader/shared``.
    ///    - task: The task that performs the request, e.g. a ``DataTask``.
    ///    - content: A closure producing the view to render for the current phase.
    ///
    public init<ImageTask: RequestTask<TaskResult<Data>>>(
        id: String,
        scale: CGFloat = 1,
        transaction: Transaction = Transaction(),
        loader: RDLImageLoader = .shared,
        task: ImageTask,
        @ViewBuilder content: @escaping (RDLImagePhase) -> Content
    ) {
        let key = CacheKey.id(id)

        let loadID = LoadID(id: id, loader: ObjectIdentifier(loader), scale: scale, refreshing: false)

        self.loadID = loadID
        self.key = key
        self.loader = loader
        self.scale = scale
        self.refreshing = false
        self.transaction = transaction
        self.content = content
        self._shown = State(
            initialValue: ShownPhase(
                phase: Self.plan(for: key, loader: loader, scale: scale).phase,
                loadID: loadID
            )
        )
        self.load = { try await loader.load(id: id, task: task) }
    }

    // MARK: - Private methods

    private func setPhase(_ phase: RDLImagePhase) {
        withTransaction(transaction) {
            shown = ShownPhase(phase: phase, loadID: loadID)
        }
    }

    private func runLoad() async {
        guard let load else {
            setPhase(.empty)
            return
        }

        // The view that was just created already shows the copy in memory, and this does not take
        // it away: it is looked up again, and what was there is only cleared when there is none.
        let plan = Self.plan(for: key, loader: loader, scale: scale, refreshing: refreshing)

        setPhase(plan.phase)

        guard plan.runsRequest else {
            return
        }

        do {
            let image = try await load()
            try Task.checkCancellation()

            setPhase(.success(Image(platformImage: image, scale: scale)))
        } catch is CancellationError {
            // The view's identity changed, or it disappeared, before the load finished. Leaving
            // `phase` untouched matches SwiftUI's own `.task(id:)` semantics: a cancelled task
            // shouldn't commit a result.
        } catch {
            guard !Task.isCancelled else {
                return
            }

            // A URL's copy that is on screen stays when its request fails. A task's does not: the
            // request did not confirm it, and it may have been made for another account.
            guard !plan.keepsCopyOnFailure else {
                return
            }

            setPhase(.failure(error))
        }
    }
}

// MARK: - Content/placeholder convenience inits

extension RDLImage {

    ///
    /// Creates an image that loads `url`, rendering `content` on success and `placeholder`
    /// otherwise.
    ///
    /// - Parameters:
    ///    - url: The URL of the image to load. Passing `nil` keeps `placeholder` on screen
    ///    without starting a request.
    ///    - scale: The scale to interpret the loaded image at. Only meaningful on platforms
    ///    backed by `UIImage`; ignored on macOS.
    ///    - loader: The ``RDLImageLoader`` performing the request. Defaults to ``RDLImageLoader/shared``.
    ///    - refreshing: Pass `true` to make the request even when the image is in memory. See
    ///    ``init(url:scale:transaction:loader:refreshing:content:)``.
    ///    - content: A closure producing the view to render once the image has loaded.
    ///    - placeholder: A closure producing the view to render while loading or on failure.
    ///
    public init<I: View, P: View>(
        url: URL?,
        scale: CGFloat = 1,
        loader: RDLImageLoader = .shared,
        refreshing: Bool = false,
        @ViewBuilder content: @escaping (Image) -> I,
        @ViewBuilder placeholder: @escaping () -> P
    ) where Content == _ConditionalContent<I, P> {
        self.init(url: url, scale: scale, loader: loader, refreshing: refreshing) { phase in
            if let image = phase.image {
                content(image)
            } else {
                placeholder()
            }
        }
    }
}

#endif
