//
// See LICENSE for this package's licensing information.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.ProcessInfo
#endif

#if canImport(Darwin)
import class Foundation.Bundle
#endif

extension ProcessInfo {

    /// A stable identifier for the running application.
    ///
    /// The bundle identifier where there is a bundle, the process name everywhere else. Used
    /// for the `User-Agent` and to name the on-disk cache directory, so it wants to be the same
    /// string across launches of the same program, not globally unique.
    ///
    /// - Note: `processName` is sanitized to a valid RFC 9110 `token`. Unlike a bundle
    /// identifier, it is not guaranteed to already be one (it may contain spaces or other
    /// characters a shell or OS allows in an executable name).
    package var applicationIdentifier: String {
        #if canImport(Darwin)
        return Bundle.main.bundleIdentifier ?? processName.sanitizedAsRFC9110Token
        #else
        return processName.sanitizedAsRFC9110Token
        #endif
    }

    /// The application's marketing version, when the platform has a notion of one.
    package var applicationVersion: String? {
        #if canImport(Darwin)
        return Bundle.main.versionString
        #else
        return nil
        #endif
    }

    /// A `User-Agent` in the `product/version` shape RFC 9110 describes.
    ///
    /// Without a version of the application (there is none off Apple's platforms, nor in a command
    /// line tool with no bundle) the product is alone, `app Linux/6.8.0`: the version is optional in
    /// the grammar (`product = token ["/" product-version]`), and a made up `1.0.0` would tell a
    /// server something that is not true of the application.
    package var userAgent: String {
        let version = operatingSystemVersion

        // Interpolation rather than `String(format:)`. The latter is not part of
        // `FoundationEssentials`, so it would not have compiled off Apple, and it is the slower
        // and less checkable of the two anyway.
        let systemVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

        let product = applicationVersion.map { "\(applicationIdentifier)/\($0)" } ?? applicationIdentifier

        return "\(product) \(Self.systemName)/\(systemVersion)"
    }

    /// The operating system, not the machine.
    ///
    /// - Important: Must not be `hostName`. That puts the user's machine name into the
    /// `User-Agent` of every outgoing request, which on a laptop is usually the owner's real
    /// name (a privacy leak), and it is useless for the header's purpose anyway, since a server
    /// cannot tell platforms apart from a machine name.
    private static var systemName: String {
        #if os(macOS)
        return "macOS"
        #elseif os(iOS)
        return "iOS"
        #elseif os(tvOS)
        return "tvOS"
        #elseif os(watchOS)
        return "watchOS"
        #elseif os(visionOS)
        return "visionOS"
        #elseif os(Linux)
        return "Linux"
        #elseif os(Android)
        return "Android"
        #elseif os(Windows)
        return "Windows"
        #else
        return "Unknown"
        #endif
    }
}
