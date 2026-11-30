//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Crypto
import NIOSSL
import SwiftASN1
import X509

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A private certificate authority made when a test runs, so no fixture can expire.
///
/// Every certificate is P-256 (a leaf can be Ed25519) and valid from an hour ago for 300 days,
/// inside the 825-day limit Security.framework applies to server certificates even under custom
/// anchors. A leaf carries `extendedKeyUsage=serverAuth`.
package struct TestPKI: Sendable {

    /// One certificate and its key, ready for a NIOSSL server or a `TrustRoots`.
    package struct Identity: Sendable {
        package let certificate: X509.Certificate
        package let privateKey: X509.Certificate.PrivateKey

        /// The certificate in PEM, as `TrustRoots(_:)` takes it.
        package var pemBytes: [UInt8] {
            get throws {
                Array(try certificate.serializeAsPEM().pemString.utf8)
            }
        }

        package var derBytes: [UInt8] {
            get throws {
                var serializer = DER.Serializer()
                try serializer.serialize(certificate)
                return serializer.serializedBytes
            }
        }

        package func nioSSLCertificate() throws -> NIOSSLCertificate {
            try NIOSSLCertificate(bytes: derBytes, format: .der)
        }

        package func nioSSLPrivateKey() throws -> NIOSSLPrivateKey {
            try NIOSSLPrivateKey(bytes: Array(privateKey.serializeAsPEM().pemString.utf8), format: .pem)
        }
    }

    /// The key type of a leaf.
    package enum KeyType: Sendable {
        case p256
        case ed25519
    }

    /// A name a leaf can carry in its `subjectAlternativeName`.
    package enum Name: Sendable {
        case dns(String)
        case ipv4(UInt8, UInt8, UInt8, UInt8)
    }

    package let root: Identity

    package init() throws {
        let key = P256.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("RequestDL Test Root \(UUID().uuidString.prefix(8))") }

        let certificate = try X509.Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: .init(key.publicKey),
            notValidBefore: Date().addingTimeInterval(-3_600),
            notValidAfter: Date().addingTimeInterval(300 * 86_400),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try X509.Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            },
            issuerPrivateKey: .init(key)
        )

        self.root = Identity(certificate: certificate, privateKey: .init(key))
    }

    /// A leaf issued by ``root``.
    ///
    /// - Parameters:
    ///   - names: The `subjectAlternativeName` entries. Empty leaves the extension out.
    ///   - commonName: The subject's CN.
    ///   - keyType: The leaf's key. The root always signs with P-256.
    package func leaf(
        names: [Name],
        commonName: String = "RequestDL Test Leaf",
        keyType: KeyType = .p256
    ) throws -> Identity {
        let key: X509.Certificate.PrivateKey
        switch keyType {
        case .p256:
            key = .init(P256.Signing.PrivateKey())
        case .ed25519:
            key = .init(Curve25519.Signing.PrivateKey())
        }
        let subject = try DistinguishedName { CommonName(commonName) }

        let alternativeNames: [GeneralName] = names.map { name in
            switch name {
            case .dns(let value):
                return .dnsName(value)
            case .ipv4(let a, let b, let c, let d):
                return .ipAddress(ASN1OctetString(contentBytes: [a, b, c, d]))
            }
        }

        let certificate = try X509.Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: key.publicKey,
            notValidBefore: Date().addingTimeInterval(-3_600),
            notValidAfter: Date().addingTimeInterval(300 * 86_400),
            issuer: root.certificate.subject,
            subject: subject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try X509.Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                if !alternativeNames.isEmpty {
                    SubjectAlternativeNames(alternativeNames)
                }
            },
            issuerPrivateKey: root.privateKey
        )

        return Identity(certificate: certificate, privateKey: key)
    }
}

#endif
