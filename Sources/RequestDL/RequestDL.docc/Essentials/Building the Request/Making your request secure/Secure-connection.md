# Adding a secure connection protocol

Explore the different methods to maintain a secure connection with the server and implement the one that best suits your business needs.

## Overview

Having and maintaining a secure connection is extremely critical in any application and is essential for software security and integrity. SwiftNIO and AsyncHTTPClient make the necessary TLS configuration super easy by providing simple certificate handling.

As supported by SwiftNIO, we have the following definitions:

1. **Trust**
   Validated after receiving the server's certificate to determine whether it is trustworthy.

2. **Client Authorization**
   A local certificate is sent to the server to establish client trust.

3. **PSK**
   Authentication using a pre-shared symmetric key between client and server.

4. **SPKI Pinning**
   Cryptographic pinning of the server's public key structure for explicit trust validation.

> Note: ``RequestDL/TrustRoots``, ``RequestDL/DefaultTrustRoots``, ``RequestDL/AdditionalTrustRoots``, ``RequestDL/Certificates``, ``RequestDL/PrivateKey``, ``RequestDL/PSKIdentity``, and ``RequestDL/SPKIPinning`` can each be declared on their own — RequestDL creates the underlying secure connection configuration automatically the first time one of them is resolved. Wrap them in ``RequestDL/SecureConnection`` only when you also need to configure a setting that lives directly on it, such as the TLS version range or cipher suites (see "TLS settings" below).

> Important: **Behavior change.** A ``RequestDL/SecureConnection`` used to replace everything declared before it, silently dropping, for example, an ``RequestDL/SPKIPinning`` or a ``RequestDL/TrustRoots``. It now builds on top of what was declared before it (``RequestDL/SecureConnectionMode/merging``, the default): pins, trust roots, client certificates and the rest are kept, and only what the ``RequestDL/SecureConnection`` itself configures is applied over them, winning over the same setting declared before. To get the previous behavior, write ``RequestDL/SecureConnection/init(_:)`` with ``RequestDL/SecureConnectionMode/override``.
>
> What is kept includes a weaker setting: a `.verification(.none)` declared before a ``RequestDL/SecureConnection`` stays in effect after it, where the old behavior turned full verification back on by replacing it. Check what a shared base property declares before a ``RequestDL/SecureConnection``.
> ```swift
> SPKIPinning {
>     SPKIHash("base64-active-pin")
> }
>
> // The pins above are kept, and the minimum TLS version is added.
> SecureConnection()
>     .version(minimum: .v1_3)
>
> // Starts over: the pins above are discarded.
> SecureConnection(.override)
>     .version(minimum: .v1_3)
> ```

### SPKI Pinning

SPKI (SubjectPublicKeyInfo) pinning provides defense-in-depth security beyond standard certificate validation. By pinning the cryptographic hash of the server's public key structure, you ensure connections only succeed with certificates containing the exact expected public key — even if a compromised Certificate Authority issues a fraudulent certificate.

#### Key benefits
- ✅ Survives legitimate certificate rotations (same key, new expiration)
- ✅ Prevents algorithm downgrade attacks (algorithm identifier is included in SPKI)
- ✅ Blocks MITM attacks from compromised CAs
- ✅ Stronger security than full-certificate pinning

#### Configuration essentials
- **Active pins**: Hashes of currently deployed production certificates
- **Backup pins**: Pre-deployed hashes for upcoming rotations (*required in production*)
- **Policy modes**:
  - `.strict`: Terminate connections on pin mismatch (production)
  - `.audit`: Allow connections but log warnings (staging/debugging)

Both active and backup pins are declared as ``RequestDL/SPKIHash`` values inside the same
``RequestDL/SPKIPinning`` builder — there is no separate wrapper to distinguish them.

#### Example implementation
```swift
SecureConnection {
    SPKIPinning(policy: .strict) {
        SPKIHash("base64-active-pin-1")
        SPKIHash("base64-active-pin-2")
        SPKIHash("base64-backup-pin")
    }
}
```

> Warning: Pins are not enforced when certificate verification is off. With `.verification(.none)` (see ``RequestDL/CertificateVerification``), the `.nio` and `.urlSession` executors accept any certificate, whatever its key, because the pin check is part of the trust evaluation that `.none` opts out of.
>
> Network.framework (`.nioTransportServices`) runs the whole evaluation instead: the chain, the host name and the pins. The same request can be accepted by one executor and refused by another. RequestDL logs a warning when it sees the combination, but only if you configured a logger. Keep verification on when you pin.

> Warning: Always deploy non-empty backup pins in production. Omitting backup pins risks catastrophic service disruption during certificate rotation. Deploy backup pins ≥30 days before certificate expiration.

> Important: Generate SPKI hashes from the DER-encoded public key structure (not the full certificate):
> ```bash
> openssl s_client -connect example.com:443 -servername example.com 2>/dev/null | \
>   openssl x509 -pubkey -noout | \
>   openssl pkey -pubin -outform der | \
>   openssl dgst -sha256 -binary | \
>   openssl base64 -A
> ```

### Trust

There are two layers of server validation configuration. The first layer is the base certificates to trust the server we are connecting to. The second layer is additional certificates that are also used for the same purpose.

There are two ways to configure the base certificates: one using ``RequestDL/DefaultTrustRoots`` and the other using ``RequestDL/TrustRoots``. The first one uses system certificates, while the second one completely replaces the certificate validation to use only the specified ones.

#### DefaultTrustRoots
```swift
DefaultTrustRoots()
```

#### TrustRoots
```swift
TrustRoots {
  Certificate(file1, format: .pem)
  Certificate(file2, format: .pem)
}
```

> Important: ``RequestDL/TrustRoots`` *replaces* the system's trusted roots, so it needs at least one certificate. A ``RequestDL/TrustRoots`` that ends up with none (an empty builder, a false `if`, an empty ``RequestDL/PropertyForEach``) throws `EmptyTrustRootsError` when the request is resolved, instead of silently trusting the system roots. To trust the system roots, use ``RequestDL/DefaultTrustRoots``, or leave the trust roots out.

After defining the base certificates, you need to specify additional certificates to be used as alternative server validation. It is optional and can be explored depending on the server's specifications.

> Tip: In an application where security is not a priority, you can combine ``RequestDL/DefaultTrustRoots`` with ``RequestDL/AdditionalTrustRoots`` to include both system certificates and the ones you want to trust.

#### Which engine checks the chain on `.nio`

On Apple platforms, `.nio` checks the chain with BoringSSL until a ``RequestDL/SPKIPinning``, a ``RequestDL/SecureConnection/revocationPolicy(_:)`` or a ``RequestDL/SecureConnection/trustDecisionObserver(_:)`` is set. With any of them, Security.framework checks it, as on `.nioTransportServices` and `.urlSession`. The two engines disagree on a few certificates:

| Server certificate, with ``RequestDL/TrustRoots`` | `.nio` with none of the three | `.nio` with one of them, `.nioTransportServices`, `.urlSession` |
| --- | --- | --- |
| RSA key shorter than 2048 bits | accepted | refused |
| Leaf valid for more than 825 days | accepted | refused |
| ``RequestDL/TrustRoots`` holds an intermediate or the leaf, not the root | refused | accepted |

So adding an observer to a working `.nio` configuration can break a connection, or let one through. Test a configuration with the same properties you ship. On Linux, BoringSSL checks the chain unless pins or an observer are set; then swift-certificates checks it.

### Client Authorization

Authentication of the client is performed by combining public and private certificates using ``RequestDL/Certificates`` and ``RequestDL/PrivateKey``.

#### Certificates
Represents public certificates used by the client to authenticate with the server.
```swift
Certificates {
    Certificate(file1, format: .pem)
    Certificate(file2, format: .pem)
}
```

#### PrivateKey
The private key corresponding to the public certificate.
```swift
PrivateKey(privateFile1)
```
> Important: Password-protected private keys use the `password:` parameter during initialization.

#### Which servers receive the certificate

The client certificate is presented to the host and the port a request was made to, and to no other, whichever executor runs it. A redirect to another host, or to another port of the same host, does not get it: the server you were sent to is not the one the certificate was configured for, and presenting it there would tell it who you are.

The origins a request was made to stay known to the session for as long as it is in use. A redirect that comes back to one of them is given the certificate, because you addressed that origin yourself with this session. Checking the server (trust roots, pinning) is a separate matter and applies to every host and port, redirect targets included.

### PSK

Pre-Shared Key (PSK) authentication uses symmetric keys shared between client and server. Configure using `SSLPSKIdentityResolver`, secured via ``StoredObject`` for efficiency:
```swift
struct GithubAPI: Property {
    @StoredObject var psk = GithubPSKResolver()

    var body: some Property {
        // Other property specifications
        PSKIdentity(psk)
    }
}
```

> Warning: Exclusively choose either Trust/Client Authorization *or* PSK. Defining both may cause undefined behavior.

### TLS settings

Every executor refuses TLS 1.0 and 1.1 unless you lower the minimum with ``RequestDL/SecureConnection/version(minimum:)``, or cap the maximum under TLS 1.2, which makes that cap the minimum too.

Some settings — the TLS version range, cipher suites, key logging, renegotiation support, and so on — only exist on ``RequestDL/SecureConnection`` itself, not on any of the properties above. Use it directly, the same way you'd use ``RequestDL/Session``:

```swift
SecureConnection()
    .version(minimum: .v1_3)
    .cipherSuites(.TLS_CHACHA20_POLY1305_SHA256)
```

You can still wrap other content in it when you want to configure both at once:

```swift
SecureConnection {
    TrustRoots {
        Certificate(caFile, format: .pem)
    }
}
.version(minimum: .v1_3)
```

### Optimizations

Although ``RequestDL/Property/body-swift.property`` executes per request, RequestDL optimizes certificate loading to avoid redundant file reads.

> Warning: Runtime certificate updates require changing the filename. RequestDL caches certificates by filename and won't detect content changes. Idle periods may trigger cache expiration, causing fallback to original certificates unless filenames change.

## Topics

### Certificate fundamentals
- ``RequestDL/Certificate``
- ``RequestDL/SecureFileError``

### Configuring the server trust

- ``RequestDL/DefaultTrustRoots``
- ``RequestDL/TrustRoots``
- ``RequestDL/AdditionalTrustRoots``

### SPKI Pinning
- ``RequestDL/SPKIPinning``
- ``RequestDL/SPKIHash``
- ``RequestDL/SPKIPinningPolicy``

### Client authorization
- ``RequestDL/Certificates``
- ``RequestDL/PrivateKey``
- ``RequestDL/SecureBytes``

### PSK authentication
- ``RequestDL/PSKIdentity``
- ``RequestDL/SSLPSKIdentityResolver``

### TLS configuration
- ``RequestDL/SecureConnectionMode``
- ``RequestDL/SecureConnection``
- ``RequestDL/TLSVersion``
- ``RequestDL/TLSCipher``
- ``RequestDL/CertificateVerification``
- ``RequestDL/SignatureAlgorithm``
- ``RequestDL/RenegotiationSupport``
- ``RequestDL/RevocationPolicy``
- ``RequestDL/SSLKeyLogger``

### Trust decision observability
- ``RequestDL/TrustDecisionObserver``
- ``RequestDL/TrustDecision``
