[![Swift Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Frequest-dl%2Frequest-dl-nio%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/request-dl/request-dl-nio)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Frequest-dl%2Frequest-dl-nio%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/request-dl/request-dl-nio)
[![codecov](https://codecov.io/gh/request-dl/request-dl-nio/graph/badge.svg?token=MW5J053T85)](https://codecov.io/gh/request-dl/request-dl-nio)

# RequestDL

RequestDL is a Swift package designed to simplify the process of performing network requests. It provides a set of tools, including the `RequestTask` protocol, which supports different types of requests, including `DataTask`, `DownloadTask`, and `UploadTask`.

Requests can run over Apple's `URLSession`, or over SwiftNIO (either plain `NIO` or `NIOTransportServices` for Network.framework), letting you pick the transport that best fits each platform and deployment target. See [Choosing a transport](#choosing-a-transport) below.

One of the key features of RequestDL is its support for specifying properties of a request, such as `Query`, `Payload`, and `Headers`, among others. You can also use `RequestTaskModifier` and `RequestTaskInterceptor` to process the response after the request is complete, allowing for actions like decoding, mapping, error handling based on status codes, and logging responses in the console.

The `Property` protocol is another powerful feature that allows developers to implement custom properties to define various aspects of the request within a struct specification or using the `@PropertyBuilder`. This makes it easy to customize requests to meet specific needs.

## [Documentation](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl)

Check out our comprehensive documentation to get all the necessary information to start using RequestDL in your project.

### First steps

- [Creating the project property](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/creating-the-project-property)
- [Preparing the certificates](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/preparing-the-certificates)

### Essentials

- [Building the request](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/building-the-request)
- [Executing the request](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/executing-the-request)

## Installation

RequestDL can be installed using Swift Package Manager. To include it in your project, add the following dependency to your Package.swift file:

```swift
dependencies: [
    .package(url: "https://github.com/request-dl/request-dl-nio.git", from: "4.0.0")
]
```

> [!WARNING]
> **RequestDL cannot be mixed with the upstream `async-http-client` or `swift-nio-extras` in the same dependency graph.**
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
> - **The `NIOTransport` trait is not a way out on Linux.** Building without it (see the [Disabling the NIOTransport Trait](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/disabling-the-niotransport-trait) article) is only possible on Apple platforms, so it does not help server apps.
>
> If you cannot avoid the mix, a SwiftPM mirror that points both upstream URLs, with and without `.git`, at the forks keeps resolution stable (`swift package config set-mirror --original <upstream URL> --mirror <fork URL>`, four times). Commit `.swiftpm/configuration/mirrors.json`: a machine without it fails to resolve. This was tried with SwiftPM 6.4.2 on macOS, not with Xcode's own package resolution, and the other dependency still runs on fork code.
>
> The forks use `from:` requirements, so `swift package update` picks up newer tags of the forks.

## Usage

Using RequestDL is easy and intuitive. You can create network requests in a declarative way, specifying the properties of the request through the use of the `Property` protocol or using the `@PropertyBuilder` attribute.

Here's an example of a simple `DataTask` that queries Google for the term "apple", logs the response in the console, and ignores the HTTP's response head:

```swift
try await DataTask {
    BaseURL("google.com")

    HeaderGroup {
        AcceptHeader(.json)
        CustomHeader(name: "xxx-api-key", value: token)
    }

    Query(name: "q", value: "apple")
}
.logInConsole(true)
.decode(GoogleResponse.self)
.extractPayload()
.result()
```

This code creates a `DataTask` with the `BaseURL` set to "google.com", a `HeaderGroup` containing the "Accept" set to "application/json", a "xxx-api-key" header set the API token, and a query parameter with the key "q" and the value "apple". It then sets the `logInConsole` property to true, which will print the response in the console when the request is completed. It also decodes the response into an instance of `GoogleResponse` and then ignores it.

This is just a simple example of what RequestDL can do. Check out the documentation for more information on how to use it.

## Choosing a transport

By default, RequestDL picks the best available transport for the current platform and session configuration: `URLSession` on Darwin platforms, falling back to SwiftNIO where needed. You can express a preference with `preferredExecutor(_:)`, which is honored whenever the rest of the session's configuration supports it, or pin a session to a specific transport with `requiredExecutor(_:)`, which fails the request instead of silently falling back if that transport can't satisfy the configuration:

```swift
try await DataTask {
    BaseURL("api.example.com")

    Session()
        .requiredExecutor(.urlSession)
}
.result()
```

The available executors are `.urlSession` (Apple's `URLSession`), `.nioTransportServices` (SwiftNIO over Network.framework), and `.nio` (plain SwiftNIO, the universal fallback on every supported platform). See the [Session](https://swiftpackageindex.com/request-dl/request-dl-nio/main/documentation/requestdl/session) documentation for details.

## Versioning

We follow semantic versioning for this project. The version number is composed of three parts: MAJOR.MINOR.PATCH.

- MAJOR version: Increments when there are incompatible changes and breaking changes. These changes may require updates to existing code and could potentially break backward compatibility.

- MINOR version: Increments when new features or enhancements are added in a backward-compatible manner. It may include improvements, additions, or modifications to existing functionality.

- The PATCH version includes bug fixes, patches, and safe modifications that address issues, bugs, or vulnerabilities without disrupting existing functionality. It may also include new features, but they must be implemented carefully to avoid breaking changes or compatibility issues.

It is recommended to review the release notes for each version to understand the specific changes and updates made in that particular release.

## Contributing

If you find a bug or have an idea for a new feature, please open an issue or submit a pull request. We welcome contributions from the community!

## Acknowledgments

This library owes a lot to the work of Carson Katri and his Swift package [Request](https://github.com/carson-katri/swift-request). Many of the core concepts and techniques used in RequestDL were inspired by Carson's library, and the original implementation of RequestDL even used a fork of Carson's library as its foundation.

Without Carson's work, this library would not exist in its current form. Thank you, Carson, for your contributions to the Swift community and for inspiring the development of RequestDL.

Thanks also to **Mike Lewis**, whose work on progress tracking is seamlessly integrated into this library, providing a simple and streamlined experience.

## License

RequestDL is released under the [MIT License](LICENSE).
