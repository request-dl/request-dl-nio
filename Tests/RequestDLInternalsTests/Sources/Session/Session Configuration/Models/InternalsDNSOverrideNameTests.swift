//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals

struct InternalsDNSOverrideNameTests {

    @Test(arguments: [
        ("example.com", "example.com"),
        ("EXAMPLE.com", "example.com"),
        ("example.com.", "example.com"),
        ("Example.COM.", "example.com"),
        ("localhost", "localhost"),
        ("127.0.0.1", "127.0.0.1"),
        ("[::1]", "::1"),
        ("::1", "::1"),
        ("[2001:DB8::1]", "2001:db8::1"),
        (".", "."),
    ])
    func normalizedOrigin_isLowerCaseWithoutTheTrailingDotOrTheBrackets(_ origin: String, _ expected: String) {
        #expect(Internals.DNSOverrideName.normalizedOrigin(origin) == expected)
    }

    /// One dot is the root of the name; a second is not one to drop.
    @Test
    func normalizedOrigin_dropsOnlyOneTrailingDot() {
        #expect(Internals.DNSOverrideName.normalizedOrigin("example.com..") == "example.com.")
    }

    @Test(arguments: [
        ("[::1]", "::1"),
        ("::1", "::1"),
        ("10.0.0.1", "10.0.0.1"),
        ("Backend.Test", "Backend.Test"),
        ("[", "["),
        ("[]", "[]"),
    ])
    func normalizedDestination_losesTheBracketsOfAnIPv6LiteralOnly(_ destination: String, _ expected: String) {
        #expect(Internals.DNSOverrideName.normalizedDestination(destination) == expected)
    }

    @Test(arguments: [
        ("127.0.0.1:8080", true),
        ("backend.test:443", true),
        ("[::1]:8080", true),
        ("127.0.0.1", false),
        ("backend.test", false),
        ("::1", false),
        ("[::1]", false),
        ("2001:db8::1", false),
    ])
    func hasPort_tellsAPortFromAnIPv6Literal(_ destination: String, _ expected: Bool) {
        #expect(Internals.DNSOverrideName.hasPort(destination) == expected)
    }

    @Test(arguments: [
        ("", true),
        (" ", true),
        ("\t\n", true),
        ("[]", true),
        ("127.0.0.1", false),
        ("::1", false),
        ("[::1]", false),
        ("a", false),
    ])
    func isEmptyDestination_isTrueOnlyForNothing(_ destination: String, _ expected: Bool) {
        #expect(Internals.DNSOverrideName.isEmptyDestination(destination) == expected)
    }
}
