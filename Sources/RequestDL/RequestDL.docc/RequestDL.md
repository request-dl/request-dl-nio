# ``RequestDL``

A network layer written in Swift based on the declarative programming paradigm.

@Metadata {
    @PageImage(
        purpose: icon,
        source: "tucano",
        alt: "A technology icon representing the RequestDL framework.")

    @PageColor(blue)

    @Available(macOS, introduced: "12.0")
    @Available(iOS, introduced: "15.0")
    @Available(tvOS, introduced: "15.0")
    @Available(watchOS, introduced: "9.0")
    @Available("Swift", introduced: "6.4")

    @SupportedLanguage(swift)
}

## Overview

RequestDL aims to provide a comprehensive API for developing applications that consume network services. Requests run over Apple's **URLSession**, or over **SwiftNIO** (plain `NIO` or `NIOTransportServices`), so you can pick whichever transport best fits your platform and deployment target.

Leveraging modern networking techniques and extensive integration provided by Apple, RequestDL can accomplish a great deal, all of it through a simplified and concise syntax. On Apple platforms, SwiftNIO and AsyncHTTPClient are themselves optional: see <doc:Disabling-the-NIOTransport-Trait> for building `.urlSession`-only.

### Installation

RequestDL can be installed using Swift Package Manager. To include it in your project, add the following dependency to your `Package.swift` file:

```swift
dependencies: [
    .package(url: "https://github.com/request-dl/request-dl-nio.git", from: "4.0.0")
]
```

> Warning: **RequestDL cannot be mixed with the upstream `async-http-client` or `swift-nio-extras` in the same dependency graph.**
>
> RequestDL does not depend on `swift-server/async-http-client` or `apple/swift-nio-extras`. It depends on forks, `request-dl/async-http-client` and `request-dl/swift-nio-extras`, that carry changes upstream does not have. The fork of AsyncHTTPClient depends on the fork of swift-nio-extras and calls APIs that only exist there (the SOCKS5 credentials used by proxy authentication). RequestDL itself also uses APIs that only the forks have: the client identity providers, the redirect strategy, transaction metrics and the SOCKS5 credentials.
>
> Swift Package Manager identifies a package by the last component of its URL, so for it a fork and the upstream package are the same package. This is a known limitation of how the forks are published. What happens when a graph holds both depends on who asks for upstream:
>
> - **Your own `Package.swift` declares upstream** (`swift-server/async-http-client` or `apple/swift-nio-extras`): resolution fails today, for example with "no versions of 'async-http-client' match the requirement". Once upstream publishes a tag at or above the fork's, the graph resolves to upstream code and the build fails to compile against RequestDL instead.
> - **A dependency brings upstream in** (a server framework such as Vapor or Hummingbird, a generated client, and so on): SwiftPM warns about a conflicting identity, and the forks silently replace upstream for the whole graph, so that dependency runs on fork code its authors did not test.
>
>   Depending on the order of the declarations, `swift package resolve` can succeed without a warning and write a `Package.resolved` that records the upstream URL with the fork's revisions. Every command after it, `swift build` and `swift package update` included, then fails with "unable to read tree".
>
>   In testing, declaring RequestDL before the framework broke this way (with a `revision:` requirement and with `from: "4.6.0"`, on SwiftPM 6.4.2). The other order kept working, with a conflicting identity warning on `swift build` and `swift package show-dependencies`. That is what was observed, not something to rely on.
> - **The `NIOTransport` trait is not a way out on Linux.** Building without it (see <doc:Disabling-the-NIOTransport-Trait>) is only possible on Apple platforms, so it does not help server apps.
>
> If you cannot avoid the mix, a SwiftPM mirror that points both upstream URLs, with and without `.git`, at the forks keeps resolution stable (`swift package config set-mirror --original <upstream URL> --mirror <fork URL>`, four times). Commit `.swiftpm/configuration/mirrors.json`: a machine without it fails to resolve. This was tried with SwiftPM 6.4.2 on macOS, not with Xcode's own package resolution, and the other dependency still runs on fork code.
>
> The forks use `from:` requirements, so `swift package update` picks up newer tags of the forks.

### Where to start?

RequestDL is divided into two main parts: (a) ``RequestDL/Property``; and (b) ``RequestDL/RequestTask``.

#### The Property protocol

This part is related to request construction, providing various methods and objects to specify the URL, payload, and headers. The ``Property`` utilizes the opaque type `some` to allow the implementation of declarative blocks that are compiled with the help of ``RequestDL/PropertyBuilder``, an `@resultBuilder`.

```swift
@PropertyBuilder
func appleWebsite() -> some Property {
    BaseURL("apple.com")

    RequestMethod(.post)
    AcceptHeader(.json)

    Payload(verbatim: "Hello Apple!")
}
```

#### The RequestTask protocol

This protocol is part of the request result processing. Thanks to async/await, we have the possibility of receiving the data through an `AsyncSequence` as well as the `Data` containing the raw bytes. Additionally, we can use ``RequestDL/RequestTaskModifier`` and ``RequestDL/RequestTaskInterceptor`` to perform various types of operations. The request is finalized using the ``RequestDL/RequestTask/result()`` method.

```swift
try await DataTask {
    BaseURL("apple.com")
    // Other properties
}
.result()
```

### Features

- [x] [Declarative request builder](<doc:Creating-requests-from-scratch>);
- [x] [mTLS / TLS / SSL / PSK](<doc:Secure-connection>);
- [x] [JSON / Codable / Multipart / URL Encoded](<doc:Exploring-payload>);
- [x] [UploadTask / DownloadTask / DataTask / MockedTask](<doc:Exploring-task>);
- [x] [Modifiers & Interceptors](<doc:Modifiers-and-Interceptors>);
- [x] [Monitoring requests](<doc:Monitoring-requests>) (progress and state, for any task);
- [x] [Upload & Download progress (deprecated)](<doc:Upload-and-download-progress>);
- [x] [Swift Concurrency](<doc:Swift-concurrency>);
- [x] [Combine support](<doc:Exploring-combine>) (Apple platforms only);
- [x] [Image loading for SwiftUI, UIKit, AppKit and watchOS](<doc:Loading-images>) (Apple platforms only);
- [x] [Downloading in the background](<doc:Downloading-in-the-Background>) (Apple platforms only);
- [x] [Suspending and resuming requests](<doc:Suspending-and-Resuming-Requests>);
- [x] [Building without SwiftNIO](<doc:Disabling-the-NIOTransport-Trait>) (Apple platforms only);
- [x] [Distributed tracing](<doc:Distributed-tracing>);
- [x] [Emitting metrics](<doc:Emitting-metrics>) (via swift-metrics);
- [x] [Configuration-driven requests](<doc:Configuration-driven-requests>) (via swift-configuration);
- [x] [cURL support](<doc:CURL-support>) — parse a curl command into a request, or describe a request as one;

We are excited to expand this list with many other features. Start by making your contribution in [Discussions](https://github.com/orgs/request-dl/discussions) or by opening a PR (Pull Request).

## Topics

### First steps

- <doc:Creating-the-project-property>
- <doc:Preparing-the-certificates>

### Essentials

- <doc:Building-the-request>
- <doc:Executing-the-request>

### Advanced

- <doc:Request-Customization>
- <doc:Using-Cookies>
- <doc:Using-a-Client-Certificate-with-URLSession>
- <doc:Configuring-App-Transport-Security-for-URLSession>
- <doc:Downloading-in-the-Background>
- <doc:Suspending-and-Resuming-Requests>
- <doc:Disabling-the-NIOTransport-Trait>

### Cookies

- ``CookieJar``
- ``CookieJarError``
- ``PublicSuffixList``
- ``PublicSuffixListError``
