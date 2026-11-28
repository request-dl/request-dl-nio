//
// See LICENSE for this package's licensing information.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.ProcessInfo
#endif

/// Set the `User-Agent` header of the request.
///
/// If the `User-Agent` field is required in the request, the ``RequestDL/UserAgentHeader`` provides two
/// ways to configure the header.
///
/// To use the default value of RequestDL, simply use the empty initializer ``RequestDL/UserAgentHeader/init()``.
/// Alternatively, you can specify your own value using the initializer ``RequestDL/UserAgentHeader/init(_:)``.
///
/// ```swift
/// UserAgentHeader("CustomAgent")
/// ```
///
/// A request that does not add this header is sent with none by `.nio` and `.nioTransportServices`,
/// and with the system's own (`app/version CFNetwork/… Darwin/…`) by `.urlSession`. Some servers
/// refuse a request with no `User-Agent` (the GitHub API answers `403`), so add it where the same
/// code runs on Linux, where `.nio` is the only executor.
///
/// > Note: On `.urlSession` the value of the empty initializer ``RequestDL/UserAgentHeader/init()``
/// is not sent: the system's own is, because it names the app the way the system does. A value you
/// give to ``RequestDL/UserAgentHeader/init(_:)`` is sent as written on every executor.
///
/// > Important: Multiple specifications of ``RequestDL/UserAgentHeader`` are internally resolved by combining
/// the values in the pattern `%@ %@`.
public struct UserAgentHeader: Property {

    // MARK: - Public properties

    /// Returns an exception since `Never` is a type that can never be constructed.
    public var body: Never {
        bodyException()
    }

    // MARK: - Private properties

    private let value: String

    /// Whether this is RequestDL's own built-in default (the empty ``init()``), as opposed to a
    /// caller-supplied value from ``init(_:)``.
    ///
    /// Threaded through to ``HeaderNode`` so the `.urlSession` executor can later drop this header
    /// and let URLSession report its own native `CFNetwork`/`Darwin` value instead of RequestDL's
    /// neutral one (see `RequestConfiguration.dropDefaultUserAgentForNativeReporting()`). Only the
    /// untouched default may be dropped this way; anything the caller wrote must reach the wire as
    /// given.
    private let isDefault: Bool

    /// `ProcessInfo.processInfo.userAgent` bundle/version/OS lookups and string interpolation,
    /// computed once per process rather than on every ``init()`` call: none of its inputs
    /// change while the process is running, and `init()` runs again every time a request's
    /// property tree is rebuilt (`_makeProperty` is called once per resolve), not once per app
    /// launch.
    private static let defaultValue = ProcessInfo.processInfo.userAgent

    // MARK: - Inits

    ///
    /// Initialize with a custom agent to be added to the headers.
    ///
    /// - Parameter userAgent: The custom agent value.
    ///
    public init<S: StringProtocol>(_ userAgent: S) {
        self.value = String(userAgent)
        self.isDefault = false
    }

    /// Initialize the `User-Agent` with **APP\_NAME/APP\_VERSION SYS\_NAME/SYS\_VERSION** value.
    public init() {
        value = Self.defaultValue
        isDefault = true
    }

    // MARK: - Public static methods

    /// This method is used internally and should not be called directly.
    public static func _makeProperty(
        property: _GraphValue<UserAgentHeader>,
        inputs: _PropertyInputs
    ) async throws -> _PropertyOutputs {
        property.assertPathway()
        return .leaf(
            HeaderNode(
                key: "User-Agent",
                value: property.value.trimming(where: \.isWhitespace),
                strategy: inputs.environment.headerStrategy,
                separator: " ",
                hiddenOnRedirect: inputs.environment.hiddenOnRedirect,
                isDefaultUserAgent: property.isDefault
            )
        )
    }
}
