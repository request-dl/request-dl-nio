//
// See LICENSE for this package's licensing information.
//

import Logging

private struct LoggerRequestEnvironmentKey: RequestEnvironmentKey {
    static var defaultValue: Logger? {
        nil
    }
}

extension RequestEnvironmentValues {

    /// The logger of the request, or `nil` when none was set.
    public internal(set) var logger: Logger? {
        get { self[LoggerRequestEnvironmentKey.self] }
        set { self[LoggerRequestEnvironmentKey.self] = newValue }
    }
}
