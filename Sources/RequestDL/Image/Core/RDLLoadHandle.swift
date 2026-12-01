//
// See LICENSE for this package's licensing information.
//

#if canImport(UIKit) || canImport(AppKit)

/// The load a view started, stored on the view itself.
///
/// The view holds this and the load only holds the view weakly, so when the view is deallocated
/// this goes with it, and its `deinit` cancels the load. Without it the load ran to its end for a
/// view that was gone, which for a server that answers slowly is as long as the server likes.
final class RDLLoadHandle {

    let task: Task<Void, Never>

    init(_ task: Task<Void, Never>) {
        self.task = task
    }

    deinit {
        task.cancel()
    }
}

#endif
