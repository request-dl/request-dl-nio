//
// See LICENSE for this package's licensing information.
//

#if canImport(WatchKit)
import WatchKit

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.URL
import struct Foundation.Data
#endif

/// Backs the in-flight load tracked on each `WKInterfaceImage`, via the standard Swift
/// associated-object pattern: only this variable's stable address is ever used, its value is
/// never read or written, so `nonisolated(unsafe)` is safe.
private nonisolated(unsafe) var rdlLoadTaskKey: UInt8 = 0

/// Same pattern, for the image from memory that `setImage(id:task:)` put on the interface image
/// and its request has not confirmed yet.
private nonisolated(unsafe) var rdlUnconfirmedImageKey: UInt8 = 0

/// What an image from memory shown while its request runs is replaced with if the request fails or
/// is cancelled. What the interface image showed cannot be read, so it is the `placeholder`.
private final class RDLUnconfirmedImage {

    let placeholder: UIImage?

    init(placeholder: UIImage?) {
        self.placeholder = placeholder
    }
}

extension WKInterfaceImage: RDLCompatible {}

/// `@MainActor`-isolated because, unlike `UIImageView`/`NSImageView`, `WKInterfaceImage` isn't
/// annotated `@MainActor` in the WatchKit overlay. Capturing `base` into the `Task` below
/// would otherwise be flagged as sending a non-`Sendable`, non-isolated value across
/// isolation domains. It also matches how `WKInterfaceObject` is meant to be driven.
@MainActor
extension RDLWrapper where Base: WKInterfaceImage {

    /// The in-flight load started by `setImage`, if any.
    ///
    /// Reading and writing this is what makes reuse of rows in a `WKInterfaceTable` safe: every
    /// `setImage` call cancels whatever load is already in flight on this interface image before
    /// starting its own, so a row that gets recycled mid-load never has a stale image land on it
    /// afterwards.
    private var loadTask: Task<Void, Never>? {
        get { (objc_getAssociatedObject(base, &rdlLoadTaskKey) as? RDLLoadHandle)?.task }
        nonmutating set {
            objc_setAssociatedObject(base, &rdlLoadTaskKey, newValue.map(RDLLoadHandle.init), .OBJC_ASSOCIATION_RETAIN)
        }
    }

    /// The image from memory that the in-flight `setImage(id:task:)` has put on the interface image
    /// and not confirmed yet.
    private var unconfirmedImage: RDLUnconfirmedImage? {
        get { objc_getAssociatedObject(base, &rdlUnconfirmedImageKey) as? RDLUnconfirmedImage }
        nonmutating set { objc_setAssociatedObject(base, &rdlUnconfirmedImageKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }

    ///
    /// Cancels the in-flight load, if any, started by `setImage` on this interface image.
    ///
    /// A cancelled load has nothing to confirm the image from memory that
    /// ``setImage(id:task:placeholder:loader:keepsCurrentImageWhileLoading:completion:)`` showed
    /// while it ran, and that image may be another account's, so the interface image gets the
    /// `placeholder` of that call, as it does when the request fails. The `completion` of the load
    /// is not called.
    ///
    public func cancel() {
        cancelLoad()

        if let unconfirmed = unconfirmedImage {
            base.setImage(unconfirmed.placeholder)
            unconfirmedImage = nil
        }
    }

    /// Stops the load and nothing else: the calls that start another one decide what is shown next.
    private func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    ///
    /// Loads the image at `url` and sets it on this interface image once it arrives.
    ///
    /// The current image is replaced with `placeholder` right away, or cleared when it is
    /// `nil`, unless `keepsCurrentImageWhileLoading` is `true`.
    ///
    /// When `loader` already has this URL's image in memory and it has not expired (see
    /// ``RDLImageLoader/cachedImage(url:)`` and ``RDLImageLoader/memoryCacheTimeToLive``), that
    /// image is set in the same turn and **no request is made**: no disk read, no decode, no
    /// network. `completion` is called at once, with that image, before this method returns. Pass
    /// `refreshing: true` to make the request anyway: the image in memory is still shown first,
    /// and the load replaces it when it finishes.
    ///
    /// Cancels any load already in flight on this interface image before starting, so it is safe
    /// to call from a `WKInterfaceTable` row controller even when rows are reused faster than
    /// their previous image finishes loading.
    ///
    /// - Parameters:
    ///    - url: The URL of the image.
    ///    - placeholder: The image to set immediately, shown until the load finishes. Passing
    ///    `nil` (the default) clears the interface image instead, so a reused view never keeps
    ///    showing the image of its previous owner while the new one loads. Ignored when
    ///    `keepsCurrentImageWhileLoading` is `true`: a `WKInterfaceImage` cannot be read, so
    ///    there is no telling whether it is empty.
    ///    - loader: The ``RDLImageLoader`` performing the request. Defaults to ``RDLImageLoader/shared``.
    ///    - keepsCurrentImageWhileLoading: Pass `true` to leave whatever the interface image is
    ///    showing untouched until the new image arrives, instead of replacing it with
    ///    `placeholder` (or clearing it). Defaults to `false`. Only useful when the same view reloads the *same*
    ///    content, e.g. refreshing an avatar, since otherwise the old image is wrong for a moment.
    ///    An image from memory that an earlier ``setImage(id:task:placeholder:loader:keepsCurrentImageWhileLoading:completion:)``
    ///    showed and its request has not confirmed does not count as what the interface image is showing:
    ///    it is replaced by the `placeholder` of that call, since it may be the image of another account.
    ///    - refreshing: Pass `true` to make the request even when the image is in memory. Use it
    ///    for an explicit refresh (pull to refresh, say); ``RDLImageLoader/removeCachedImage(url:)``
    ///    forgets the image for every view instead. Defaults to `false`.
    ///    - completion: Called once the load finishes, on the main actor, or at once when the image
    ///    was in memory and there is no load. Not called if the load
    ///    is cancelled by a later `setImage`/`cancel()` call on this interface image.
    ///
    public func setImage(
        with url: URL,
        placeholder: UIImage? = nil,
        loader: RDLImageLoader = .shared,
        keepsCurrentImageWhileLoading: Bool = false,
        refreshing: Bool = false,
        completion: (@Sendable (Result<UIImage, Error>) -> Void)? = nil
    ) {
        cancelLoad()

        // An image from memory that `setImage(id:task:)` showed and nobody confirmed is not what the
        // interface image was showing, so it is taken off before the keep-or-replace decision below.
        if let unconfirmed = unconfirmedImage {
            base.setImage(unconfirmed.placeholder)
        }

        unconfirmedImage = nil

        // An image this loader already loaded is shown at once, whatever `keepsCurrentImageWhileLoading`
        // is: that needs no reading of what the interface image shows, which is not possible. For a
        // URL that is the whole answer, with no request. Asking to refresh keeps the image on
        // screen and makes the request anyway.
        if let cached = loader.cachedImage(url: url) {
            base.setImage(cached)

            if !refreshing {
                completion?(.success(cached))
                return
            }
        } else if !keepsCurrentImageWhileLoading {
            base.setImage(placeholder)
        }

        run({ try await loader.load(url: url) }, restoringOnFailure: nil, completion: completion)
    }

    ///
    /// Loads `task` and sets its image on this interface image once it arrives.
    ///
    /// Use this when the request needs more than a URL (custom headers, authentication, a
    /// specific ``Property/cachePolicy(_:)``, and so on) by building `task` the same way a
    /// ``DataTask`` is built. Any ``RequestTask`` producing a ``TaskResult`` of `Data` works, so a
    /// ``MockedTask`` also drops in directly.
    ///
    /// The current image is replaced with `placeholder` right away, or cleared when it is
    /// `nil`, unless `keepsCurrentImageWhileLoading` is `true`. When `loader` already has this
    /// image in memory (see ``RDLImageLoader/cachedImage(id:)``), that image is set instead, in
    /// the same turn, whatever `keepsCurrentImageWhileLoading` is; the load still runs and sets its
    /// own result when it finishes.
    ///
    /// Unlike ``setImage(with:placeholder:loader:keepsCurrentImageWhileLoading:refreshing:completion:)``,
    /// the request is always made: the caller controls its cache policy, headers and credentials,
    /// and the key is the `id` they chose, so a copy in memory made for another account or another
    /// policy must never be the final answer: when the request fails, the copy is taken off, and
    /// the interface image gets `placeholder` (what it showed before cannot be read back). Only
    /// an image loaded by URL is the answer for a URL, so one loaded here with an `id` equal to a
    /// URL's `absoluteString` is not what ``setImage(with:placeholder:loader:keepsCurrentImageWhileLoading:refreshing:completion:)``
    /// shows for it. When the account changes, call ``RDLImageLoader/removeAllCachedImages()``.
    ///
    /// Cancels any load already in flight on this interface image before starting, so it is safe
    /// to call from a `WKInterfaceTable` row controller even when rows are reused faster than
    /// their previous image finishes loading.
    ///
    /// - Parameters:
    ///    - id: A stable identifier for the request, used to deduplicate concurrent loads. It
    ///    can't be derived automatically from an arbitrary ``RequestTask``, so callers supply it
    ///    explicitly. Use a name that tells the request apart, such as the endpoint plus whatever
    ///    changes the answer (the user, the size); it does not have to be a URL.
    ///    - task: The task that performs the request, e.g. a ``DataTask``.
    ///    - placeholder: The image to set immediately, shown until the load finishes. Passing
    ///    `nil` (the default) clears the interface image instead, so a reused view never keeps
    ///    showing the image of its previous owner while the new one loads. Ignored when
    ///    `keepsCurrentImageWhileLoading` is `true`: a `WKInterfaceImage` cannot be read, so
    ///    there is no telling whether it is empty.
    ///    - loader: The ``RDLImageLoader`` performing the request. Defaults to ``RDLImageLoader/shared``.
    ///    - keepsCurrentImageWhileLoading: Pass `true` to leave whatever the interface image is
    ///    showing untouched until the new image arrives, instead of replacing it with
    ///    `placeholder` (or clearing it). Defaults to `false`. Only useful when the same view reloads the *same*
    ///    content, e.g. refreshing an avatar, since otherwise the old image is wrong for a moment.
    ///    An image from memory that an earlier ``setImage(id:task:placeholder:loader:keepsCurrentImageWhileLoading:completion:)``
    ///    showed and its request has not confirmed does not count as what the interface image is showing:
    ///    it is replaced by the `placeholder` of that call, since it may be the image of another account.
    ///    - completion: Called once the load finishes, on the main actor. Not called if the load
    ///    is cancelled by a later `setImage`/`cancel()` call on this interface image.
    ///
    public func setImage<ImageTask: RequestTask<TaskResult<Data>>>(
        id: String,
        task: ImageTask,
        placeholder: UIImage? = nil,
        loader: RDLImageLoader = .shared,
        keepsCurrentImageWhileLoading: Bool = false,
        completion: (@Sendable (Result<UIImage, Error>) -> Void)? = nil
    ) {
        cancelLoad()

        // An image from memory that an earlier call showed and nobody confirmed is taken off first:
        // this call may keep the current image and leave the interface image alone, and the copy
        // would then stay on it if this request failed.
        if let unconfirmed = unconfirmedImage {
            base.setImage(unconfirmed.placeholder)
        }

        unconfirmedImage = nil

        // An image this loader already loaded is shown at once. This needs no reading of what the
        // interface image shows, which is not possible, so it works whatever `keepsCurrentImageWhileLoading` is.
        // It was not made by this request, so when the request fails it is taken off: what was on
        // screen before it cannot be read back, so the interface image gets `placeholder`.
        let interfaceImage = base
        let restore: (@MainActor () -> Void)?

        if let cached = loader.cachedImage(id: id) {
            interfaceImage.setImage(cached)
            unconfirmedImage = RDLUnconfirmedImage(placeholder: placeholder)
            restore = { [weak interfaceImage] in interfaceImage?.setImage(placeholder) }
        } else {
            if !keepsCurrentImageWhileLoading {
                interfaceImage.setImage(placeholder)
            }

            restore = nil
        }

        run({ try await loader.load(id: id, task: task) }, restoringOnFailure: restore, completion: completion)
    }

    // MARK: - Private methods

    /// - Parameter restoringOnFailure: Called when the load fails, before `completion`, to take an
    /// image from memory off the interface image that the load was meant to confirm. `nil` leaves it
    /// as it is.
    private func run(
        _ load: @escaping @Sendable () async throws -> UIImage,
        restoringOnFailure restore: (@MainActor () -> Void)?,
        completion: (@Sendable (Result<UIImage, Error>) -> Void)?
    ) {
        // Weak: an interface image that goes away while its image loads is not kept alive by the
        // load, and the task only has an image to set while there is one to set it on.
        loadTask = Task { @MainActor [weak interfaceImage = base] in
            do {
                let image = try await load()
                try Task.checkCancellation()

                interfaceImage?.setImage(image)
                interfaceImage?.rdl.unconfirmedImage = nil
                completion?(.success(image))
            } catch is CancellationError {
                // A later `setImage`/`cancel()` call already replaced this load.
            } catch {
                guard !Task.isCancelled else {
                    return
                }

                restore?()
                interfaceImage?.rdl.unconfirmedImage = nil
                completion?(.failure(error))
            }
        }
    }
}

#endif
