//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.UUID
#endif

struct DNSOverrideTests {

    @Test
    func dnsOverride() async throws {
        // Given
        let destination = UUID().uuidString
        let origin = UUID().uuidString

        // When
        let resolved = try await resolve(
            DNSOverride(destination, from: origin)
        )

        // Then: the origin is kept in lower case, the way the table is matched.
        #expect(
            resolved.session.configuration.dnsOverride == [
                origin.lowercased(): destination
            ]
        )
    }

    /// The name of the request and the key must meet whichever way each was written: a miss sends
    /// the request, with its credentials, to the address DNS gives.
    @Test(arguments: [
        ("First.Test", "first.test"),
        ("first.test.", "first.test"),
        ("FIRST.TEST.", "first.test"),
        ("[::1]", "::1"),
        ("::1", "::1"),
        ("[2001:DB8::1]", "2001:db8::1"),
    ])
    func origin_isKeptInTheSpellingTheLookupUses(_ origin: String, _ key: String) async throws {
        // Given / When
        let resolved = try await resolve(
            DNSOverride("127.0.0.1", from: origin)
        )

        // Then
        #expect(resolved.session.configuration.dnsOverride == [key: "127.0.0.1"])
    }

    @Test
    func origins_thatDifferOnlyInSpelling_areOneOverride() async throws {
        // Given / When
        let resolved = try await resolve(
            PropertyGroup {
                DNSOverride("10.0.0.1", from: "Api.Example.com")
                DNSOverride("10.0.0.2", from: "api.example.com.")
            }
        )

        // Then: the later one replaces the earlier, as it does for the same spelling.
        #expect(resolved.session.configuration.dnsOverride == ["api.example.com": "10.0.0.2"])
    }

    @Test(arguments: [("[::1]", "::1"), ("::1", "::1"), ("127.0.0.1", "127.0.0.1"), ("Backend.Test", "Backend.Test")])
    func destination_losesTheBracketsOfAnIPv6Literal(_ destination: String, _ expected: String) async throws {
        // Given / When
        let resolved = try await resolve(
            DNSOverride(destination, from: "example.com")
        )

        // Then
        #expect(resolved.session.configuration.dnsOverride == ["example.com": expected])
    }

    @Test
    func neverBody() async throws {
        // Given
        let property = DNSOverride("localhost", from: "google.com")

        // Then
        try await assertNever(property.body)
    }
}
