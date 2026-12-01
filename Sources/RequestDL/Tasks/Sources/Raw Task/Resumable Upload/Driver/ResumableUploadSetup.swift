//
// See LICENSE for this package's licensing information.
//

/// How an upload is made resumable: the protocol it speaks, and how hard it tries to carry on.
struct ResumableUploadSetup: Sendable {

    // MARK: - Internal properties

    let dialect: any ResumableUploadDialect

    /// Attempts in a row that may end without the server holding a single new byte before the
    /// upload fails for good. Any progress starts the count over, so a long upload over a flaky
    /// network isn't capped while a server that keeps failing is given up on.
    let maximumAttemptsWithoutProgress: Int

    /// Nanoseconds to wait before each attempt.
    let delay: UInt64

    /// What is done on the server when the request is cancelled.
    let cancellation: UploadCancellation

    /// Whether the upload's requests keep the caller's credentials when the server sends them to
    /// another origin.
    let forwardsCredentialsToOtherOrigins: Bool

    /// How the execution waits ``delay``, given in nanoseconds. Always `Task.sleep`; a test replaces
    /// it to see how often the execution waits, and for how long, without waiting for it.
    let sleep: @Sendable (UInt64) async throws -> Void

    // MARK: - Inits

    init(
        dialect: any ResumableUploadDialect,
        maximumAttemptsWithoutProgress: Int = 3,
        delay: UInt64 = 1_000_000_000,
        cancellation: UploadCancellation = .terminate,
        forwardsCredentialsToOtherOrigins: Bool = false,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        precondition(maximumAttemptsWithoutProgress > .zero, "A resumable upload allows at least one attempt")

        self.dialect = dialect
        self.maximumAttemptsWithoutProgress = maximumAttemptsWithoutProgress
        self.delay = delay
        self.cancellation = cancellation
        self.forwardsCredentialsToOtherOrigins = forwardsCredentialsToOtherOrigins
        self.sleep = sleep
    }
}

// MARK: - Environment

private struct ResumableUploadSetupRequestEnvironmentKey: RequestEnvironmentKey {

    static var defaultValue: ResumableUploadSetup? {
        nil
    }
}

extension RequestEnvironmentValues {

    /// Set by ``RequestTask/resumingUploads(_:maximumAttemptsWithoutProgress:delay:onCancellation:forwardsCredentialsToOtherOrigins:)``;
    /// never touched directly.
    ///
    /// `RawTask` is the only thing that reads it, once it has the client an execution runs on.
    var resumableUploadSetup: ResumableUploadSetup? {
        get { self[ResumableUploadSetupRequestEnvironmentKey.self] }
        set { self[ResumableUploadSetupRequestEnvironmentKey.self] = newValue }
    }
}

// MARK: - Modifier

/// Backs `resumingUploads(using:)`. Sets the setup on the environment instead of acting on the task
/// itself: only `RawTask`, sitting under whatever chain of modifiers wraps it, runs a transfer.
struct ResumingUploadsRequestTask<Task: RequestTask>: RequestTask {

    // MARK: - Internal properties

    let task: Task
    let setup: ResumableUploadSetup

    // MARK: - Internal methods

    func _result(environment: RequestEnvironmentValues) async throws -> Task.Element {
        var environment = environment
        environment.resumableUploadSetup = setup
        return try await task._result(environment: environment)
    }
}

extension RequestTask {

    ///
    /// Makes an upload that loses its connection carry on from where the server stopped, instead of
    /// failing: the server is asked how much of the body it holds, and the rest is sent.
    ///
    /// ```swift
    /// try await UploadTask {
    ///     BaseURL("https://example.com")
    ///     Path("/files/report.bin")
    ///     RequestMethod(.put)
    ///     Payload(url: reportURL)
    /// }
    /// .resumingUploads(.tus)
    /// .collectData()
    /// .result()
    /// ```
    ///
    /// Off by default, and never negotiated: the server has to speak the protocol that is asked for
    /// (``IETFResumableUpload`` and ``TUSResumableUpload`` are the two there are), since an upload
    /// that is created for one that doesn't isn't one the server can be asked about afterwards.
    ///
    /// The upload is created first, which is one more request, and the body is then sent to it.
    /// That request is not retried: a failure of it is the failure of the upload (an answer that is
    /// not a success is the response, a lost connection is thrown), and nothing has been sent yet,
    /// so sending the task again costs nothing.
    ///
    /// When the connection is lost, or the server answers "not now" (a `5xx`, `408`, `425` or
    /// `429`, and for tus a `423`, which a server that locks an upload answers while another
    /// request holds it) to the request that sends the body or to the one that asks how much of it
    /// holds, the request waits while a ``RequestController`` it is attached to is suspended, waits
    /// `delay`, asks the server how much it holds, and sends the rest.
    ///
    /// An answer that carries `Retry-After` (seconds or a date) is waited for when that is longer
    /// than `delay`, up to a minute.
    ///
    /// The response to the request that completes the upload is the response of the upload: its
    /// head, and its body, even when it is a failure of the application that the server answered
    /// after it stored everything (an IETF answer that says `Upload-Complete: ?1`; a tus answer of
    /// the tus server, when it is asked and holds the whole body). So is any other `4xx` that
    /// answers the body (a `413`, say), since the server has said no.
    ///
    /// When the attempts run out, the upload fails with the failure of the last one, and the
    /// server is told the upload is abandoned, as it is when the request is cancelled (see
    /// `onCancellation`), unless it answered that it no longer has the upload or could not be
    /// reached.
    ///
    /// - Parameters:
    ///   - protocol: The protocol to speak. Defaults to ``IETFResumableUpload``, written
    ///   `.ietf`.
    ///   - maximumAttemptsWithoutProgress: How many attempts after a loss may end without the
    ///   server holding a single new byte before the upload fails for good, with the failure of
    ///   the last one (``UploadResumptionError/Reason/serverUnavailable(status:)`` for a server that
    ///   kept answering "not now"). Any progress starts the count over, so a long upload over a
    ///   flaky network isn't capped, while a server that keeps failing is given up on. Values below
    ///   one are treated as one.
    ///   - delay: Seconds to wait before each attempt. Negative values are treated as zero.
    ///   - onCancellation: What is done on the server when the request is cancelled, or the upload
    ///   is given up on. Defaults to
    ///   ``UploadCancellation/terminate``.
    ///   - forwardsCredentialsToOtherOrigins: The server chooses where the upload lives, which can
    ///   be another origin than the request's. By default the requests that go there leave behind
    ///   `Authorization`, `Cookie`, `Proxy-Authorization` and `Origin`, and an upload is never
    ///   moved from `https` to `http` or to a scheme that is not `http`. Pass `true` when the
    ///   uploads of a server you trust are served from another origin that expects the same
    ///   credentials. An explicit `Host` stays behind either way: it names the virtual host of the
    ///   origin the request was written for. So do the headers marked with
    ///   ``Property/hiddenOnRedirect(_:)``, whichever the scope: a redirect to another origin removes
    ///   them, and so does the server sending the upload there, whatever this says.
    /// - Returns: A task that produces this task's actual result, exactly as ``result()`` would.
    ///
    /// - Important: Only a request with a body is an upload. A body that is compressed as it is
    /// sent is compressed first, once, so that what the server holds means the same bytes for
    /// every attempt: in memory up to 8 MiB, in a temporary file beyond that. What upload progress
    /// counts is what crossed the network, the bytes that had to be sent again included, so it
    /// can pass the size of the body after a retry. Nothing is kept between launches of the
    /// application, and an upload that is abandoned (a request that is cancelled without the
    /// server being told, an application that is closed) is left to the server to expire.
    ///
    /// - Note: On the `.urlSession` executor, the system may make a plain upload resumable by
    /// itself, without this method (observed on macOS 27.2; the system documents it since iOS 17 and
    /// macOS 14). It adds `Upload-Complete` and `Upload-Draft-Interop-Version` to an upload that has
    /// none, and if the server answers the IETF draft with a `104` and the connection is lost, it
    /// asks the server where the upload stands and sends the rest.
    ///
    /// That is the system's doing, not this task's: it does not wait between attempts, it has no
    /// limit on them except the request's timeout, and it never retries a `5xx`. The `.nio`
    /// executors do none of it, so the same upload can survive a lost connection on one executor
    /// and fail on the other. Use this method when it has to behave the same on both. A request
    /// made resumable with it carries upload headers already, and the system adds nothing to it.
    ///
    /// - Important: tus has no way to say how the bytes of an upload are encoded, so a request that
    /// is sent with a `Content-Encoding` (a body compressed with `.compression(_:)`, or the header
    /// set by hand) is refused with ``UploadResumptionError/Reason/contentEncodingNotSupported``
    /// before anything is sent. The IETF protocol creates the upload with the request that was
    /// written, so it carries the header.
    ///
    public func resumingUploads<Protocol: ResumableUploadProtocol>(
        _ protocol: Protocol,
        maximumAttemptsWithoutProgress: Int = 3,
        delay: Double = 1,
        onCancellation: UploadCancellation = .terminate,
        forwardsCredentialsToOtherOrigins: Bool = false
    ) -> AnyTask<Element> {
        // `NaN` waits as little as a negative delay does: converting it would trap.
        let nanoseconds = (max(delay.isNaN ? .zero : delay, .zero) * 1_000_000_000).rounded()

        let setup = ResumableUploadSetup(
            dialect: `protocol`.dialect,
            maximumAttemptsWithoutProgress: max(1, maximumAttemptsWithoutProgress),
            delay: nanoseconds >= Double(UInt64.max) ? .max : UInt64(nanoseconds),
            cancellation: onCancellation,
            forwardsCredentialsToOtherOrigins: forwardsCredentialsToOtherOrigins
        )

        return resumingUploads(using: setup)
    }

    /// Makes an upload resumable with the IETF working group's protocol, ``IETFResumableUpload``.
    ///
    /// See ``resumingUploads(_:maximumAttemptsWithoutProgress:delay:onCancellation:forwardsCredentialsToOtherOrigins:)``.
    public func resumingUploads(
        maximumAttemptsWithoutProgress: Int = 3,
        delay: Double = 1,
        onCancellation: UploadCancellation = .terminate,
        forwardsCredentialsToOtherOrigins: Bool = false
    ) -> AnyTask<Element> {
        resumingUploads(
            .ietf,
            maximumAttemptsWithoutProgress: maximumAttemptsWithoutProgress,
            delay: delay,
            onCancellation: onCancellation,
            forwardsCredentialsToOtherOrigins: forwardsCredentialsToOtherOrigins
        )
    }

    func resumingUploads(using setup: ResumableUploadSetup) -> AnyTask<Element> {
        ResumingUploadsRequestTask(task: self, setup: setup)
            .eraseToAnyTask()
    }
}
