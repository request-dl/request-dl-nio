# Downloading in the background

Schedule a download that keeps running even if your app is suspended or terminated, using `URLSession`'s background transfer support.

## Overview

``DownloadTask`` waits for a response and hands it back in the same call. ``BackgroundDownloadTask`` can't work that way: the whole point of a background transfer is that it can outlive the process that started it, possibly finishing in a completely different launch of your app. ``BackgroundDownloadTask/result()`` only confirms the download was scheduled — it returns as soon as that happens, not when the file is actually there.

```swift
try await BackgroundDownloadTask(
    id: "episode-42",
    destination: episodesDirectory.appendingPathComponent("episode-42.mp3")
) {
    BaseURL("api.example.com")
    Path("episodes/42/audio")
}
.result()
```

`id` is yours to choose — it's how you tell this download apart from every other one in ``BackgroundDownloads/Event``, described below. `destination` is where the file ends up; anything already there is overwritten once the download finishes.

## Observing progress and completion

Because the call site that scheduled a download might not exist anymore by the time it finishes, there's no per-call completion handler or `async` sequence to await. Instead, register one handler for every background download in the app:

```swift
BackgroundDownloads.onEvent = { event in
    switch event {
    case .progress(let id, _, let bytesWritten, let totalBytesExpected):
        print("\(id): \(bytesWritten)/\(totalBytesExpected)")
    case .completed(let id, let destination):
        print("\(id) finished at \(destination)")
    case .failed(let id, _, let error):
        print("\(id) failed: \(error)")
    }
}
```

Set this once, as early as possible — ideally before your app finishes launching, and unconditionally on every launch, including one the system triggered only to deliver background events, where there's no user-visible UI yet for those events to update.

> Note: ``BackgroundDownloads`` is deliberately not part of ``BackgroundDownloadTask`` itself. A generic type's static members are per-specialization in Swift, and every `BackgroundDownloadTask<Content>` call site has its own concrete `Content` — a handler stored there would only ever see downloads created with that exact `Content` type.

## Reconnecting after a relaunch

For the system to be able to reconnect a background session to a suspended or relaunched app, forward `application(_:handleEventsForBackgroundURLSession:completionHandler:)` from your `UIApplicationDelegate`:

```swift
func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
) {
    BackgroundDownloads.handleEvents(
        forBackgroundURLSession: identifier,
        completionHandler: completionHandler
    )
}
```

This is required, not optional — without it, a download that finishes while your app is suspended or not running has no way to reconnect and report back through ``BackgroundDownloads/onEvent``.

## Decoding the response

``Session/decompressionAlgorithms(_:limit:)`` works for a background download, including a ``Decompressor`` of your own. The system decodes gzip, deflate and brotli by itself, and a list with only those leaves that to it. Once the list holds an algorithm of your own, the request names yours in `Accept-Encoding`, and the file is decoded when it has finished downloading.

Naming something else does not stop the system from decoding gzip, deflate and brotli when the server sends them: it did so on macOS 27.2 for each of them, and left `Content-Encoding` as it was.

A ``Decompressor`` of your own that declares one of those three names (or `x-gzip`, `identity` or `*`) would therefore never run in a background download, because the file arrives decoded already. A download that is continued from resume data could not tell such a file from one that is still encoded.

``BackgroundDownloadTask/result()`` refuses it with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/customAlgorithmNamedLikeSystemEncoding``). Give a codec of your own a name of its own:

```swift
try await BackgroundDownloadTask(
    id: "episode-42",
    destination: episodesDirectory.appendingPathComponent("episode-42.mp3")
) {
    BaseURL("api.example.com")
    Path("episodes/42/audio")
    Session()
        .decompressionAlgorithms([MyCodec()])
}
.result()
```

The file is read in pieces, decoded, and written beside `destination`, so it is never held whole in memory; it takes the place of what was there only once it is complete. ``BackgroundDownloads/Event/completed(id:destination:)`` follows that, and ``BackgroundDownloads/Event/progress(id:destination:bytesWritten:totalBytesExpected:)`` counts the bytes that travel, the encoded ones.

A response encoded in something that was not asked for fails the download with ``UnsupportedContentEncodingError``, even when it is gzip, deflate or brotli, which the system has decoded already. A body that is cut short or corrupt fails with what your decompressor throws, leaving what was at `destination` untouched.

The decoding runs in a callback of the system's own queue and writes to the user's disk, so a body that expands far beyond what was downloaded is worth bounding.

Unlike a foreground request, where the `limit` of ``Session/decompressionAlgorithms(_:limit:)`` leaves an algorithm of your own to bound itself, it does that here as well, even for an algorithm of your own, when it is ``Session/DecompressionLimit/size(_:)`` or ``Session/DecompressionLimit/ratio(_:)``. Once the decoded file passes it, the download fails with ``BackgroundDownloadDecompressionLimitError`` and what had been written is removed.

With ``Session/DecompressionLimit/none``, the default, the bound is a ratio of 100: a file that expands to more than a hundred times what was downloaded fails, because nothing else would stop a small body from filling the disk while every other download's callbacks wait. A response that really is that compressible is a reason to set a limit of your own, and ``Session/DecompressionLimit/size(_:)`` with `Int.max` asks for no bound at all.

A decoder that expands a single piece of the file past the limit still holds that piece whole in memory until it returns.

A request that already has an `Accept-Encoding`, set with ``AcceptEncodingHeader`` say, has it replaced by the one naming your algorithms, unlike a foreground `.urlSession` request, which keeps it. A download continued from resume data finds out from that header that the file is still encoded, which is why it has to be the one RequestDL wrote.

An `Accept-Encoding` you set yourself for a coding the system does not decode, such as `zstd`, without listing a decompressor for it, leaves the file as the server sent it when the download finishes in one go.

Continued from resume data, the header decides: the file is decoded if a decompressor for that name is registered, and the download fails with ``BackgroundDownloadMissingDecompressorError`` if not. The same download can therefore end differently interrupted or not, and listing the decompressor in ``Session/decompressionAlgorithms(_:limit:)`` has it decoded either way.

### Registering your decompressors

The system may finish a download while your app is not running. The launch it starts to deliver the event has none of the content above, and a ``Decompressor`` is a value of your own type, not something that can be kept across a launch. Hand them back early in every launch, where you set ``BackgroundDownloads/onEvent``:

```swift
BackgroundDownloads.registerDecompressors([MyCodec()])
BackgroundDownloads.onEvent = { event in /* ... */ }
```

A download that needs one that is not registered fails with ``BackgroundDownloadMissingDecompressorError``. Its file is not kept, as it is encoded and the system removes it when the callback returns: schedule the download again once the decompressor is registered.

Only what the request asked for is decoded. ``GzipAlgorithm``, ``DeflateAlgorithm`` and ``BrotliURLSessionOnlyAlgorithm`` can't be listed next to an algorithm of your own: they only stand for the system's decoding, and the request does not ask for them, so a response encoded with one of them is not one this download asked for.

The system would decode it all the same; the list is refused anyway, because which encodings the system decodes next to a header it did not write is not something this package builds on. That is the one place where a background download is stricter than a foreground `.urlSession` request, which accepts such a list.

``BackgroundDownloadTask/result()`` refuses such a list with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/nativeAlgorithmNextToCustomAlgorithm``), instead of letting the download fail once it has finished. Leave them out and the server is asked for yours alone.

A download continued from resume data is decoded, or not, by what the request that stopped asked for, so the content you pass when continuing has to list the same algorithms.

> Note: Decoding runs inside the system's callback, so it counts against the time the system gives the app to handle the event, and a very slow codec on a very large file can run out of it. A list with only gzip, deflate and brotli never pays that, because the system decodes them as the bytes arrive.

## Cancelling a download

```swift
let wasRunning = await BackgroundDownloads.cancel(id: "episode-42")
```

To also get what it takes to carry on later, see <doc:Downloading-in-the-Background#Continuing-a-download-that-stopped>. There's no separate "cancelled" case in ``BackgroundDownloads/Event`` — a cancelled download is reported through ``BackgroundDownloads/onEvent`` as an ordinary `.failed` event, with `NSURLErrorCancelled` as its underlying error, the same way any other failure is. ``BackgroundDownloads/cancel(id:)`` returns `false` when there's nothing to cancel — the download already finished, failed, or never existed under that `id`.

## Pausing and resuming a download

```swift
await BackgroundDownloads.suspend(id: "episode-42")
// ...
await BackgroundDownloads.resume(id: "episode-42")
```

``BackgroundDownloads/suspend(id:)`` holds a running download back until ``BackgroundDownloads/resume(id:)``. Both return `false` when no running download has that `id`. A pause is something you asked for, so it isn't reported through ``BackgroundDownloads/onEvent``: a paused download simply makes no more progress. If the system or the server gives up the connection while it waits, it reconnects when you resume, from where it got to.

## Continuing a download that stopped

A download can stop before it finishes: the network failed for longer than the system keeps trying, or you cancelled it. When some of the file had arrived and the server can say whether the resource is still the same one, `URLSession` keeps what it takes to carry on from there, and you can use it instead of starting over:

```swift
BackgroundDownloads.onEvent = { event in
    if case .failed(let id, _, let error) = event,
       let resumeData = BackgroundDownloads.resumeData(from: error) {
        save(resumeData, for: id)   // it is `Codable`
    }
}

// Later, even after a relaunch:
try await BackgroundDownloadTask(
    id: "episode-42",
    destination: episodesDirectory.appendingPathComponent("episode-42.mp3"),
    resumingFrom: savedResumeData
) {
    BaseURL("api.example.com")
    Path("episodes/42/audio")
}
.result()
```

``BackgroundDownloads/resumeData(from:)`` reads it from the error of a ``BackgroundDownloads/Event/failed(id:destination:error:)`` event, and returns `nil` when there is none (the failure is one that continuing can't fix, nothing of the file had arrived, or the server doesn't support asking for a part). To cancel and get it in one step, use ``BackgroundDownloads/cancelProducingResumeData(id:)``: the download is cancelled either way, and still reported as a `.failed` event.

The content you pass when continuing is the request of the download that stopped, written again. What is asked for comes from the resume data; the content is what the download needs besides that: its trust and client certificate configuration, and the host the latter is bound to.

If the resource changed in the meantime, the system starts the download over instead of continuing it, so what ends up at `destination` is always one version of the file and never a mix of two. Check the size, or use a validator of your own, if you need to know which.

> Note: ``BackgroundDownloadResumeData`` is opaque: it is `URLSession`'s own, in a format that is neither documented nor stable across versions of the system. RequestDL stores nothing; keeping it is yours. It isn't interchangeable with a ``DownloadResumptionPoint``, which belongs to ``DownloadTask`` and ``RequestTask/continuingDownload(from:whenChanged:)`` and works on every platform.

## Trusting a specific server certificate

``TrustRoots``, ``AdditionalTrustRoots``, and ``SecureConnection/verification(_:)`` all work exactly as they do with ``DownloadTask``:

```swift
try await BackgroundDownloadTask(
    id: "episode-42",
    destination: episodesDirectory.appendingPathComponent("episode-42.mp3")
) {
    BaseURL("api.example.com")
    Path("episodes/42/audio")

    SecureConnection {
        TrustRoots(certificateURL)
    }
}
.result()
```

None of these need anything beyond the certificate bytes themselves to survive a relaunch, which travel alongside `id`/`destination` in the scheduled task's own state, the same way.

## Presenting a client certificate (mTLS)

Works too, as long as both ``Certificate`` and ``PrivateKey`` come from a **file path**, not in-memory bytes:

```swift
try await BackgroundDownloadTask(
    id: "episode-42",
    destination: episodesDirectory.appendingPathComponent("episode-42.mp3")
) {
    BaseURL("api.example.com")
    Path("episodes/42/audio")

    SecureConnection {
        Certificates(certificateFileURL.absolutePath(percentEncoded: false))
        PrivateKey(privateKeyFileURL.absolutePath(percentEncoded: false))
    }
}
.result()
```

Only the file path is persisted alongside `id`/`destination` — never the key material itself. The identity is rebuilt in memory from that file the first time a challenge for that descriptor arrives in a process, and reused after that (a relaunch rebuilds it), the same way it would be for a foreground request; nothing is stored in the Keychain.

This is exactly why the path has to be stable: a certificate/key backed by in-memory bytes has nothing left to rebuild from once the process that held them is gone. See ``BackgroundDownloadUnsupportedConfigurationError`` for the specific cases that still aren't supported (in-memory bytes, a pre-built certificate, or a password-protected private key).

## What's not supported yet

- **`hiddenOnRedirect(_:)`.** The system follows the redirects of a background download on its own, without asking the app, so a header marked to be removed from a redirect would still be sent to whichever host the redirect names. ``BackgroundDownloadTask/result()`` refuses the request with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/hiddenOnRedirectHeaders``) instead of ignoring the marker. Authenticate with `Authorization`, which the system removes on every redirect, or a signed URL, or use ``DownloadTask`` in the foreground.
- **`Session/cookieJar(_:)`.** The download runs in the system's own process, which reads and writes the cookie storage the system gives a background session and never the ``CookieJar`` of `content`, so the jar's cookies would not be sent and the ones the server sets would not reach it. ``BackgroundDownloadTask/result()`` refuses the request with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/cookieJar``) instead of ignoring the jar. Without a jar, the system's storage still applies to a background download, which is not the "no cookies" a foreground request has; use ``DownloadTask`` when that matters.
- **``Proxy``.** The system's process connects the way the system is configured to and does not take a proxy from the request. ``BackgroundDownloadTask/result()`` refuses a declared ``Proxy`` with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/proxy``). Without one, the system's own proxy settings apply. A ``SystemProxy`` is not refused, on any network: it asks for those same settings, so a session that declares it for its foreground requests can be handed to a background download as it is. It is not looked up, so no PAC script is fetched for it.
- **``DNSOverride``.** The system's process asks its own DNS for the host, so the request, with its headers, would go to the address DNS gives and not to the one the override names. ``BackgroundDownloadTask/result()`` refuses it with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/dnsOverride``).
- **A TLS version range and cipher suites.** The system's process connects with its own range and its own list, so a download that asked for TLS 1.3 only could go out over TLS 1.2. ``BackgroundDownloadTask/result()`` refuses `version(minimum:)`, `version(maximum:)` (and the `version(_:)` forms) and `cipherSuites(_:)` of ``SecureConnection`` with ``BackgroundDownloadUnsupportedConfigurationError`` (``BackgroundDownloadUnsupportedConfigurationError/Reason/tlsVersionRange`` and ``BackgroundDownloadUnsupportedConfigurationError/Reason/cipherSuites``). App Transport Security still decides the floor of what is left. An app that builds one session for its foreground and its background downloads has to take these settings out of what the background download receives, and keep them on the foreground tasks.
- **Settings of the session that are not read.** A request that declares one of these is not refused, and it is not applied either, so the download behaves as if it were not there:
  - ``Session/httpVersion(_:)`` with `.http1Only`, ``Session/requiredExecutor(_:)``, ``Session/preferredExecutor(_:)`` and ``Session/enableNetworkFramework(_:)``: the system's own process makes the connection and negotiates the protocol itself.
  - ``SecureConnection/trustDecisionObserver(_:)``: it is never called.
  - The timeouts, ``Session/waitsForConnectivity(_:)``, ``Session/allowsCellularAccess(_:)`` and the other connectivity settings, ``Session/maximumConcurrentConnections(_:)``, the tracer and the metrics factory: the system schedules a background transfer by its own rules.
- **Modifiers and interceptors.** ``BackgroundDownloadTask`` does not conform to ``RequestTask`` — its result doesn't arrive in-process the way every modifier/interceptor assumes.

## Topics

### Scheduling a download

- ``BackgroundDownloadTask``

### Observing and managing downloads

- ``BackgroundDownloads``
- ``BackgroundDownloads/Event``

### Continuing a download that stopped

- ``BackgroundDownloadResumeData``
- ``BackgroundDownloads/resumeData(from:)``
- ``BackgroundDownloads/cancelProducingResumeData(id:)``
- ``BackgroundDownloadTask/init(id:destination:resumingFrom:content:)``

### Errors

- ``BackgroundDownloadUnsupportedConfigurationError``
- ``BackgroundDownloadStatusCodeError``
- ``BackgroundDownloadMissingDecompressorError``
- ``BackgroundDownloadDecompressionLimitError``
