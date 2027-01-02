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

    @Test(arguments: ["", " ", "\t", "[]"])
    func destination_whenEmpty_throws(_ destination: String) async throws {
        // Given / When
        let error = await #expect(throws: DNSOverrideError.self) {
            try await resolve(
                DNSOverride(destination, from: "example.com")
            )
        }

        // Then
        #expect(error?.reason == .emptyDestination)
        #expect(error?.destination == destination)
    }

    /// An IPv4 address, a host name or an IPv6 literal in brackets, each with a port.
    @Test(arguments: ["127.0.0.1:8080", "backend.test:443", "[::1]:8080", "[2001:db8::1]:443", "127.0.0.1:"])
    func destination_whenItCarriesAPort_throws(_ destination: String) async throws {
        // Given / When
        let error = await #expect(throws: DNSOverrideError.self) {
            try await resolve(
                DNSOverride(destination, from: "example.com")
            )
        }

        // Then
        #expect(error?.reason == .destinationHasPort)
        #expect(error?.destination == destination)
    }

    /// An IPv6 address has colons that are not a port, so it must keep working with and without
    /// brackets.
    @Test(arguments: [
        ("::1", "::1"),
        ("[::1]", "::1"),
        ("2001:db8::1", "2001:db8::1"),
        ("fe80::1%en0", "fe80::1%en0"),
        ("::ffff:127.0.0.1", "::ffff:127.0.0.1"),
    ])
    func destination_whenAnIPv6Address_isAccepted(_ destination: String, _ expected: String) async throws {
        // Given / When
        let resolved = try await resolve(
            DNSOverride(destination, from: "example.com")
        )

        // Then
        #expect(resolved.session.configuration.dnsOverride == ["example.com": expected])
    }

    @Test
    func destination_whenOneOverrideOfAGroupIsRefused_theResolveThrows() async throws {
        // Given / When
        await #expect(throws: DNSOverrideError.self) {
            try await resolve(
                PropertyGroup {
                    DNSOverride("10.0.0.1", from: "a.example.com")
                    DNSOverride("10.0.0.2:80", from: "b.example.com")
                }
            )
        }
    }

    @Test
    func error_description_saysWhatWasWrongAndThatNothingWasSent() {
        // Given
        let empty = DNSOverrideError(.emptyDestination, destination: "")
        let port = DNSOverrideError(.destinationHasPort, destination: "127.0.0.1:8080")

        // Then
        #expect(empty.description.contains("destination is empty"))
        #expect(port.description.contains("\"127.0.0.1:8080\""))
        #expect(port.description.contains("carries a port"))
        #expect(port.description.contains("The request was not sent."))
        #expect(empty == DNSOverrideError(.emptyDestination, destination: ""))
        #expect(empty != port)
    }

    @Test
    func neverBody() async throws {
        // Given
        let property = DNSOverride("localhost", from: "google.com")

        // Then
        try await assertNever(property.body)
    }
}
