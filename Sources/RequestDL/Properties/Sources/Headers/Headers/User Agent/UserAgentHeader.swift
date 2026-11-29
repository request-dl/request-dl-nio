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
/// ## What is sent
///
/// - `.nio` and `.nioTransportServices` send RequestDL's default value when the request has no
///   `User-Agent`, so adding ``RequestDL/UserAgentHeader/init()`` changes nothing there.
/// - A `User-Agent` you set is sent as you wrote it, whatever the case of the header name
///   (``RequestDL/UserAgentHeader/init(_:)`` leaves out the whitespace around the value, and nothing
///   else). The default is not added to it.
/// - `.urlSession` replaces the default value of ``RequestDL/UserAgentHeader/init()`` with the
///   system's own (`app/version CFNetwork/… Darwin/…`), which names the app the way the system
///   does. A value of your own is not replaced.
/// - There is no option to send no `User-Agent`. An empty value is not one: whether an empty field
///   is sent, or none, is not something this package promises, and it differs between executors.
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
    ///
    /// Without a version of the application (there is none on Linux, nor in a command line tool with
    /// no bundle) the value is **APP\_NAME SYS\_NAME/SYS\_VERSION**: a version is not made up.
    ///
    /// `.urlSession` does not send this value: it sends the system's own in its place. `.nio` and
    /// `.nioTransportServices` send it, also when the request has no `User-Agent` at all. A
    /// `User-Agent` of your own is sent as you wrote it. There is no way to send none.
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
