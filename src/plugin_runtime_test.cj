package gitcodemonitor

import std.collection.*
import std.fs.{Directory, File, Path, exists, remove}
import std.net.*
import std.process.*
import std.sync.*
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

// Explicit paths keep legacy runtime/writeback tests independent of the repository cwd.
class GcmIsolatedTestConfigFixture {
    public let root: Path
    public init(name: String) {
        this.root = Path("/tmp").join("gcm-safe-fixture-${name}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(this.root, recursive: true)
    }
    public func config(): MonitorConfig {
        let config = defaultConfig()
        config.statePath = this.root.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(queueDir: this.root.join("queue").toString())
        config
    }
    public func cleanup(): Unit {
        remove(this.root, recursive: true)
        if (exists(this.root)) { throw Exception("test_fixture_cleanup_failed") }
    }
}

private class GcmShutdownTestLatch {
    private let entered = AtomicBool(false)
    private let released = AtomicBool(false)

    public func block(): Unit {
        this.entered.store(true)
        while (!this.released.load()) {
            try { sleep(Duration.millisecond) } catch (_: Exception) { () }
        }
    }

    public func hasEntered(): Bool { this.entered.load() }
    public func release(): Unit { this.released.store(true) }
}

private class GcmShutdownCountingLatch {
    private let lock = Mutex()
    private var entered: Int64 = 0
    private var released: Bool = false

    public func block(): Unit {
        synchronized(this.lock) { this.entered++ }
        while (synchronized(this.lock) { !this.released }) {
            try { sleep(Duration.millisecond) } catch (_: Exception) { () }
        }
    }

    public func enteredCount(): Int64 { synchronized(this.lock) { this.entered } }
    public func release(): Unit { synchronized(this.lock) { this.released = true } }
}

private class GcmShutdownFailOnce {
    private let lock = Mutex()
    private var failed: Bool = false

    public func run(): Unit {
        let shouldFail = synchronized(this.lock) {
            if (this.failed) { false } else {
                this.failed = true
                true
            }
        }
        if (shouldFail) { throw Exception("close failed token=secret /Users/private 中文🙂") }
    }
}

private class GcmInitializeFailingLineSink <: GcmPluginLineSink {
    private let lock = Mutex()
    private var writes: Int64 = 0

    public func writeln(_line: String): Unit {
        synchronized(this.lock) { this.writes++ }
        throw Exception("initialize sink failed token=secret /Users/private 中文🙂")
    }

    public func flush(): Unit {}
    public func writeCount(): Int64 { synchronized(this.lock) { this.writes } }
}

private func gcmShutdownWaitUntil(predicate: () -> Bool, timeoutMs!: Int64 = 1000): Bool {
    let deadline = MonoTime.now() + Duration.millisecond * max(1, timeoutMs)
    while (!predicate() && MonoTime.now() < deadline) {
        sleep(Duration.millisecond * 2)
    }
    predicate()
}

private func gcmShutdownTemporaryPort(): Int64 {
    for (_ in 0..8) {
        try (socket = TcpServerSocket(bindAt: 0u16)) {
            socket.bind()
            let port = (socket.localAddress as IPSocketAddress)?.port ?? 0u16
            let value = Int64(port)
            if (value > 0 && value != 18080) { return value }
        }
    }
    0
}

private func gcmShutdownPortAcceptsHealth(port: Int64): Bool {
    if (port <= 0) { return false }
    try {
        CurlHttpSender().send(HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 300)).statusCode == 200
    } catch (_: Exception) {
        false
    }
}

private func gcmShutdownCanBindPort(port: Int64): Bool {
    if (port <= 0) { return false }
    var rebound = false
    try (socket = TcpServerSocket(bindAt: UInt16(port))) {
        socket.bind()
        rebound = true
    } catch (_: Exception) {
        rebound = false
    }
    rebound
}

private func gcmShutdownTemporaryPortAt(host: String): Int64 {
    var port: Int64 = 0
    try (socket = TcpServerSocket(bindAt: IPSocketAddress(host, 0u16))) {
        socket.bind()
        port = Int64((socket.localAddress as IPSocketAddress)?.port ?? 0u16)
    } catch (_: Exception) {
        port = 0
    }
    port
}

private func gcmShutdownCanBindAddress(host: String, port: Int64): Bool {
    if (port <= 0) {
        return false
    }
    var rebound = false
    try (socket = TcpServerSocket(bindAt: IPSocketAddress(host, UInt16(port)))) {
        socket.bind()
        rebound = true
    } catch (_: Exception) {
        rebound = false
    }
    rebound
}

@Test
public class GitCodeMonitorPluginRuntimeTest {
    private func tempConfigPath(name: String): String {
        Path("/tmp").join("${name}.json").toString()
    }

    private func tempRuntimeDir(name: String): Path {
        let dir = Path("/tmp").join("${name}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(dir, recursive: true)
        dir
    }

    private func writeConfig(path: String, text!: String = "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\".gitcodemonitor/state.json\"},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\"}}"): Unit {
        File.writeTo(Path(path), text.toArray())
    }

    private func prepareStartupRetryDelivery(
        queue: WebhookQueue,
        deliveryId: String,
        eventId: String,
        oldAttemptToken: String,
        pendingBeforeStart!: Bool = true
    ): String {
        @Expect(queue.enqueue(
            GitCodeWebhookDelivery(deliveryId, "main", "Issue Hook", 1000, "body-中文🙂", "", "pending", 0, "", 0, "ip"),
            "{}".toArray()
        ).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let savedFrame = ServiceFrame(
            "event",
            oldAttemptToken,
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: oldAttemptToken,
            payload: "{\"deliveryId\":\"${deliveryId}\",\"eventId\":\"${eventId}\",\"attemptToken\":\"${oldAttemptToken}\",\"title\":\"中文🙂\"}"
        )
        @Expect(queue.markAwaitingHost(deliveryId, eventId, oldAttemptToken, encodeServiceFrame(savedFrame)).ok, true)
        if (pendingBeforeStart) {
            @Expect(queue.markHostRetry(deliveryId, eventId, oldAttemptToken, "host_ack_lost", 0).ok, true)
        }
        "${sanitizeDeliveryIdForPath(deliveryId)}:1000:${gcmHostEventIdentity(eventId)}:2"
    }

    private func readFixture(path: String): String {
        String.fromUtf8(File.readFrom(Path(path))).trimAscii()
    }

    private func joinDiagnostics(items: Array<String>): String {
        var out = ""
        for (item in items) {
            if (out.isEmpty()) {
                out = item
            } else {
                out += "," + item
            }
        }
        out
    }

    private func scanResponsePayloadFor(rawPayload: String): String {
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = tempConfigPath("gcm-plugin-payload-state")
        let fakeSender = FakeHttpSender()
        fakeSender.nextResponse = HttpResponseSpec(200, body: "[]")
        let sender: HttpSender = fakeSender
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = runtime.store.load()
        let scanFrame = ServiceFrame(
            "request",
            "scan-payload",
            GCM_SERVICE_PLUGIN_ID,
            method: "invokeCapability",
            capabilityId: "gitcode.monitor.scan_once",
            correlationId: "corr-payload",
            payload: rawPayload
        )
        let handled = handleGcmPluginInputLine(encodeServiceFrame(scanFrame).trimAscii(), config, runtime, state)
        if (exists(Path(config.statePath))) { remove(Path(config.statePath)) }
        handled.frame.payload
    }

    @TestCase
    public func s1U1ShutdownClosesIngressBeforeBlockedHeartbeat(): Unit {
        let dir = tempRuntimeDir("gcm-s1-u1-ingress-first")
        let port = gcmShutdownTemporaryPort()
        @Expect(port > 0, true)
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s1-token")],
            processor: WebhookProcessorConfig(enabled: false)
        )
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let queue = WebhookQueue(config.webhook.queueDir)
        let listener = WebhookHttpServerRuntime(config, queue)
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s1-u1", 101, 202, "127.0.0.1", port, 1000, 1000, "running", "")
        let heartbeatLatch = GcmShutdownTestLatch()
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(
            leasePath,
            lease,
            intervalMs: 1,
            beforeWriteForTest: Some<() -> Unit>({=> heartbeatLatch.block()})
        )
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), processor, listener)
        var shutdownFuture = None<Future<GcmPluginShutdownResult>>
        var shutdownResult = None<GcmPluginShutdownResult>
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            @Expect(listener.start().ok, true)
            @Expect(gcmShutdownWaitUntil({ => gcmShutdownPortAcceptsHealth(port) }), true)
            heartbeat.start()
            @Expect(gcmShutdownWaitUntil({ => heartbeatLatch.hasEntered() }), true)
            shutdownFuture = Some(spawn {
                shutdownGcmPluginRuntime(
                    instance,
                    reason: "s1_u1_blocked_中文🙂"
                )
            })
            @Expect(gcmShutdownWaitUntil({ => !gcmShutdownPortAcceptsHealth(port) }, timeoutMs: 500), true)
            @Expect(heartbeatLatch.hasEntered(), true)
        } finally {
            heartbeatLatch.release()
            match (shutdownFuture) {
                case Some(value) => try {
                    shutdownResult = Some<GcmPluginShutdownResult>(value.get(Duration.second * 3))
                } catch (_: Exception) { () }
                case None => ()
            }
            heartbeat.stop()
            processor.stop()
            listener.stop()
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
        match (shutdownResult) {
            case Some(result) =>
                @Expect(result.ok, true)
                @Expect(result.status, "stopped")
                @Expect(result.listenerStatus, "stopped")
                @Expect(result.portReleased, true)
                @Expect(result.heartbeatStatus, "stopped")
                @Expect(result.processorStatus == "stopped" || result.processorStatus == "not_started", true)
                @Expect(result.stateStatus, "saved")
                @Expect(result.leaseStatus, "ok")
            case None => @Expect(false, true)
        }
        let listenerSnapshot = listener.snapshot()
        @Expect(listenerSnapshot.activeRequestCount, 0)
        @Expect(listenerSnapshot.serveWorkerDone, true)
        @Expect(gcmShutdownCanBindPort(port), true)
    }

    @TestCase
    public func s1U1ConcurrentShutdownHasOneOwnerAndCloseTimeoutCanRetry(): Unit {
        let dir = tempRuntimeDir("gcm-s1-u1-single-shutdown-owner")
        let port = gcmShutdownTemporaryPort()
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s1-token")],
            processor: WebhookProcessorConfig(enabled: false)
        )
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let queue = WebhookQueue(config.webhook.queueDir)
        let closeLatch = GcmShutdownCountingLatch()
        let retryLatch = GcmShutdownTestLatch()
        let listener = WebhookHttpServerRuntime(config, queue,
            beforeCloseForTest: Some<() -> Unit>({=> closeLatch.block()}))
        let retryListener = WebhookHttpServerRuntime(config, queue,
            beforeCloseForTest: Some<() -> Unit>({=> retryLatch.block()}))
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let instance = GcmPluginRuntimeInstance(runtime, state, None<String>, None<GcmPluginLeaseHeartbeatRuntime>,
            processor, listener)
        var first = None<Future<GcmPluginShutdownResult>>
        var second = None<Future<GcmPluginShutdownResult>>
        try {
            @Expect(listener.start().ok, true)
            first = Some(spawn {
                shutdownGcmPluginRuntime(
                    instance,
                    reason: "concurrent_first",
                    timeoutMs: 1000
                )
            })
            @Expect(gcmShutdownWaitUntil({ => closeLatch.enteredCount() == 1 }), true)
            second = Some(spawn {
                shutdownGcmPluginRuntime(
                    instance,
                    reason: "concurrent_second",
                    timeoutMs: 1000
                )
            })
            sleep(Duration.millisecond * 20)
            @Expect(closeLatch.enteredCount(), 1)
            closeLatch.release()
            let firstResult = match (first) {
                case Some(value) => value.get(Duration.second * 2)
                case None => throw Exception("first shutdown was not started")
            }
            let secondResult = match (second) {
                case Some(value) => value.get(Duration.second * 2)
                case None => throw Exception("second shutdown was not started")
            }
            @Expect(firstResult.ok, true)
            @Expect(secondResult.ok, true)
            @Expect(firstResult.portReleased, true)
            @Expect(gcmShutdownCanBindPort(port), true)
            @Expect(secondResult.status, firstResult.status)
            @Expect(secondResult.listenerStatus, firstResult.listenerStatus)
            @Expect(closeLatch.enteredCount(), 1)

            @Expect(retryListener.start().ok, true)
            let timedOut = retryListener.stop(timeoutMs: 20)
            @Expect(timedOut.ok, false)
            @Expect(timedOut.status, "listener_close_failed")
            retryLatch.release()
            let retried = retryListener.stop(timeoutMs: 500)
            @Expect(retried.ok, true)
            @Expect(retried.status == "stopped" || retried.status == "already_stopped", true)
        } finally {
            closeLatch.release()
            retryLatch.release()
            match (first) {
                case Some(value) => try { let _ = value.get(Duration.second * 2) } catch (_: Exception) { () }
                case None => ()
            }
            match (second) {
                case Some(value) => try { let _ = value.get(Duration.second * 2) } catch (_: Exception) { () }
                case None => ()
            }
            let _ = processor.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            let _ = retryListener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s1B1ListenerCloseDeadlineMinusOneZeroAndPlusOneStayBounded(): Unit {
        for (timeoutMs in [-1, 0, 1]) {
            let dir = tempRuntimeDir("gcm-s1-b1-close-boundary-${timeoutMs}")
            let port = gcmShutdownTemporaryPort()
            let config = defaultConfig()
            config.webhook = WebhookReceiverConfig(
                enabled: true,
                bindHost: "127.0.0.1",
                port: port,
                queueDir: dir.join("queue").toString(),
                endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s1-token")],
                processor: WebhookProcessorConfig(enabled: false)
            )
            let latch = GcmShutdownTestLatch()
            let listener = WebhookHttpServerRuntime(config, WebhookQueue(config.webhook.queueDir),
                beforeCloseForTest: Some<() -> Unit>({=> latch.block()}))
            try {
                @Expect(listener.start().ok, true)
                @Expect(gcmShutdownWaitUntil({ => gcmShutdownPortAcceptsHealth(port) }), true)
                let started = MonoTime.now()
                let timedOut = listener.stop(timeoutMs: timeoutMs)
                @Expect(timedOut.ok, false)
                @Expect(timedOut.status != "stopped", true)
                @Expect(timedOut.serverClosed, false)
                @Expect(timedOut.portReleased, false)
                @Expect((MonoTime.now() - started).toMilliseconds() < 200, true)
                latch.release()
                let settled = listener.stop(timeoutMs: 500)
                @Expect(settled.ok, true)
                @Expect(settled.portReleased, true)
                @Expect(gcmShutdownCanBindPort(port), true)
            } finally {
                latch.release()
                let _ = listener.stop(timeoutMs: 500)
                try { remove(dir, recursive: true) } catch (_: Exception) { () }
            }
        }
        let dir = tempRuntimeDir("gcm-s1-b1-close-exception")
        let port = gcmShutdownTemporaryPort()
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s1-token")],
            processor: WebhookProcessorConfig(enabled: false)
        )
        let failOnce = GcmShutdownFailOnce()
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let listener = WebhookHttpServerRuntime(config, queue, beforeCloseForTest: Some<() -> Unit>({=> failOnce.run()}))
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s1-b1-close-failure", 913, 202, "127.0.0.1", port,
            1000, 1000, "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease)
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), processor, listener)
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            @Expect(listener.start().ok, true)
            let failed = shutdownGcmPluginRuntime(
                instance,
                reason: "listener_close_failed",
                timeoutMs: 500
            )
            @Expect(failed.ok, false)
            @Expect(failed.status, "cleanup_pending")
            @Expect(failed.listenerStatus, "listener_close_failed")
            @Expect(failed.stateStatus, "cleanup_pending")
            @Expect(failed.leaseStatus, "cleanup_pending")
            @Expect(readGcmPluginLease(leasePath).lease.state, "running")
            @Expect(listener.snapshot().lastError.contains("secret"), false)
            @Expect(listener.snapshot().lastError.contains("/Users/"), false)
            let retried = shutdownGcmPluginRuntime(
                instance,
                reason: "listener_close_retry",
                timeoutMs: 500
            )
            @Expect(retried.ok, true)
            @Expect(retried.portReleased, true)
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
        } finally {
            let _ = heartbeat.stop(timeoutMs: 500)
            let _ = processor.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s1B1ListenerReleaseProbeUsesExactIpv6BindAddress(): Unit {
        let dir = tempRuntimeDir("gcm-s1-b1-ipv6-rebind")
        let port = gcmShutdownTemporaryPortAt("::1")
        @Expect(port > 0, true)
        let config = defaultConfig()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "::1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-ipv6-token")],
            processor: WebhookProcessorConfig(enabled: false)
        )
        let listener = WebhookHttpServerRuntime(config, WebhookQueue(config.webhook.queueDir))
        try {
            @Expect(listener.start().ok, true)
            @Expect(listener.snapshot().listenerStatus, "listening")
            @Expect(gcmShutdownCanBindAddress("::1", port), false)
            let stopped = listener.stop(timeoutMs: 500)
            @Expect(stopped.ok, true)
            @Expect(stopped.status, "stopped")
            @Expect(stopped.serverClosed, true)
            @Expect(stopped.workerSettled, true)
            @Expect(stopped.portReleased, true)
            @Expect(gcmShutdownCanBindAddress("::1", port), true)
        } finally {
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s1P1StopFrameAndEofUseRealMainWithFrameOnlyStdout(): Unit {
        for (mode in ["stop", "eof"]) {
            let dir = tempRuntimeDir("gcm-s1-p1-${mode}")
            let port = gcmShutdownTemporaryPort()
            @Expect(port > 0, true)
            let configPath = dir.join("config.json").toString()
            let statePath = dir.join("state.json").toString()
            let stdinPath = dir.join("stdin.txt").toString()
            let leasePath = dir.join("lease.json").toString()
            writeConfig(
                configPath,
                text: "{" +
                    "\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${statePath}\"}," +
                    "\"gitcode\":{\"baseUrl\":\"https://api.gitcode.invalid/api/v5\",\"token\":\"fake-s1-token\",\"webhook\":{" +
                    "\"enabled\":true,\"bindHost\":\"127.0.0.1\",\"port\":${port},\"queueDir\":\"${dir.join("queue").toString()}\"," +
                    "\"processor\":{\"enabled\":false},\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\",\"token\":\"fake-s1-token\",\"allowedEvents\":[\"Merge Request Hook\"]}]}}}"
            )
            let sink = GcmMemoryLineSink()
            if (mode == "stop") {
                let stopFrame = ServiceFrame(
                    "request",
                    "s1-p1-stop",
                    GCM_SERVICE_PLUGIN_ID,
                    method: "stop",
                    correlationId: "corr-s1-p1-stop",
                    payload: "{}"
                )
                File.writeTo(Path(stdinPath), (encodeServiceFrame(stopFrame).trimAscii() + "\n").toArray())
            } else {
                File.writeTo(Path(stdinPath), "".toArray())
            }
            try {
                @Expect(gcmPluginMainForTest(
                    ["--config", configPath],
                    stdinPath,
                    sink,
                    disableLease: false,
                    leasePath: leasePath,
                    sessionId: "session-s1-p1-${mode}",
                    parentPid: 202
                ), 0)
                @Expect(sink.lines.size, if (mode == "stop") { 2 } else { 1 })
                for (line in sink.lines) {
                    @Expect(decodeServiceFrame(line).ok, true)
                    @Expect(line.contains("fake-s1-token"), false)
                    @Expect(line.contains("/Users/"), false)
                }
                if (mode == "stop") {
                    @Expect(decodeServiceFrame(sink.lines[1]).frame.correlationId, "corr-s1-p1-stop")
                }
                @Expect(gcmShutdownPortAcceptsHealth(port), false)
                @Expect(gcmShutdownCanBindPort(port), true)
                let stateBytes = File.readFrom(Path(statePath))
                let decodedState = try { String.fromUtf8(stateBytes) } catch (_: Exception) { "" }
                @Expect(decodedState.isEmpty(), false)
                let stoppedLease = readGcmPluginLease(leasePath)
                @Expect(stoppedLease.ok, true)
                @Expect(stoppedLease.lease.sessionId, "session-s1-p1-${mode}")
                @Expect(stoppedLease.lease.port, port)
                @Expect(stoppedLease.lease.state, "stopped")
                let diagnosticsPath = dir.join("listener-diagnostics.log")
                let diagnostics = try { String.fromUtf8(File.readFrom(diagnosticsPath)) } catch (_: Exception) { "" }
                var listenerPhase: Int64 = -1
                var heartbeatPhase: Int64 = -1
                var processorPhase: Int64 = -1
                var donePhase: Int64 = -1
                var phaseIndex: Int64 = 0
                for (line in diagnostics.split("\n")) {
                    if (line.contains("phase=plugin_shutdown_listener_done")) { listenerPhase = phaseIndex }
                    if (line.contains("phase=plugin_shutdown_heartbeat_done")) { heartbeatPhase = phaseIndex }
                    if (line.contains("phase=plugin_shutdown_processor_done")) { processorPhase = phaseIndex }
                    if (line.contains("phase=plugin_shutdown_done")) { donePhase = phaseIndex }
                    phaseIndex++
                }
                @Expect(listenerPhase >= 0, true)
                @Expect(listenerPhase < heartbeatPhase, true)
                @Expect(heartbeatPhase < processorPhase, true)
                @Expect(processorPhase < donePhase, true)
                @Expect(diagnostics.contains("fake-s1-token"), false)
                @Expect(diagnostics.contains("/Users/"), false)
            } finally {
                try { remove(dir, recursive: true) } catch (_: Exception) { () }
            }
        }
    }

    @TestCase
    public func startupInitializeResponsePrecedesRecoveredPendingEventAndCompletes(): Unit {
        let dir = tempRuntimeDir("gcm-startup-init-before-event-中文🙂")
        let port = gcmShutdownTemporaryPort()
        @Expect(port > 0, true)
        let configPath = dir.join("config.json").toString()
        let statePath = dir.join("state.json").toString()
        let queueDir = dir.join("queue").toString()
        let stdinPath = dir.join("stdin.fifo").toString()
        let leasePath = dir.join("lease.json").toString()
        let deliveryId = "启动投递🙂"
        let eventId = "启动事件🙂"
        let oldAttemptToken = "旧-attempt🙂-1"
        writeConfig(
            configPath,
            text: "{" +
                "\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${statePath}\"}," +
                "\"gitcode\":{\"baseUrl\":\"https://api.gitcode.invalid/api/v5\",\"token\":\"fake-startup-token\",\"webhook\":{" +
                "\"enabled\":true,\"bindHost\":\"127.0.0.1\",\"port\":${port},\"queueDir\":\"${queueDir}\"," +
                "\"processor\":{\"enabled\":true,\"maxBatchSize\":1}," +
                "\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\",\"token\":\"fake-startup-token\",\"allowedEvents\":[\"Issue Hook\"]}]}}}"
        )
        let queue = WebhookQueue(queueDir)
        let newAttemptToken = prepareStartupRetryDelivery(queue, deliveryId, eventId, oldAttemptToken)
        let admission = ServiceFrame(
            "response",
            "startup-admission",
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: newAttemptToken,
            payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, newAttemptToken, "admission", "accepted"))
        )
        let completion = ServiceFrame(
            "request",
            "startup-completion",
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: "confirm-startup-中文🙂",
            payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, newAttemptToken, "completion", "completed"))
        )
        let stop = ServiceFrame(
            "request",
            "startup-stop",
            GCM_SERVICE_PLUGIN_ID,
            method: "stop",
            correlationId: "startup-stop-correlation",
            payload: "{}"
        )
        let input = encodeServiceFrame(admission).trimAscii() + "\n" +
            encodeServiceFrame(completion).trimAscii() + "\n" + encodeServiceFrame(stop).trimAscii() + "\n"
        let fifoMaker = launch(
            "/usr/bin/mkfifo",
            [stdinPath],
            stdIn: ProcessRedirect.Discard,
            stdOut: ProcessRedirect.Discard,
            stdErr: ProcessRedirect.Discard
        )
        try { let _ = fifoMaker.wait(timeout: Duration.second) } catch (_: Exception) { () }
        @Expect(exists(Path(stdinPath)), true)
        let sink = GcmMemoryLineSink()
        var inputFuture = None<Future<Unit>>
        let beforeInitializeWriteObservations = ArrayList<WebhookProcessorLoopSnapshot>()
        try {
            inputFuture = Some(spawn {
                let eventReady = gcmShutdownWaitUntil({ => sink.snapshot().size >= 2 }, timeoutMs: 3000)
                File.writeTo(Path(stdinPath), input.toArray())
                if (!eventReady) { throw Exception("startup event was not emitted") }
            })
            @Expect(gcmPluginMainForTest(
                ["--config", configPath],
                stdinPath,
                sink,
                disableLease: false,
                leasePath: leasePath,
                sessionId: "session-startup-order-中文🙂",
                parentPid: 202,
                beforeInitializeWrite: Some({ snapshot: WebhookProcessorLoopSnapshot =>
                    beforeInitializeWriteObservations.add(snapshot)
                })
            ), 0)
            match (inputFuture) {
                case Some(value) => value.get(Duration.second * 3)
                case None => @Expect(false, true)
            }
            let lines = sink.snapshot()
            @Expect(beforeInitializeWriteObservations.size, 1)
            @Expect(beforeInitializeWriteObservations[0].processorStatus, "not_started")
            @Expect(lines.size, 4)
            for (line in lines) {
                @Expect(decodeServiceFrame(line).ok, true)
                @Expect(line.contains("fake-startup-token"), false)
                @Expect(line.contains("/Users/"), false)
            }
            let initialize = decodeServiceFrame(lines[0]).frame
            @Expect(initialize.frameType, "response")
            @Expect(initialize.method, "initialize")
            @Expect(initialize.frameId, "initialize")
            let emitted = decodeServiceFrame(lines[1]).frame
            @Expect(emitted.frameType, "event")
            @Expect(emitted.method, "emitCapabilityEvent")
            @Expect(emitted.capabilityId, "gitcode.event.accepted")
            @Expect(emitted.correlationId, newAttemptToken)
            let emittedPayload = JsonValue.fromStr(emitted.payload).asObject()
            @Expect(firstJsonString(emittedPayload, ["deliveryId"]), deliveryId)
            @Expect(firstJsonString(emittedPayload, ["eventId"]), eventId)
            @Expect(firstJsonString(emittedPayload, ["attemptToken"]), newAttemptToken)
            @Expect(emitted.payload.contains("中文🙂"), true)
            let confirmed = decodeServiceFrame(lines[2]).frame
            @Expect(confirmed.frameType, "response")
            @Expect(confirmed.correlationId, "confirm-startup-中文🙂")
            let confirmedPayload = JsonValue.fromStr(confirmed.payload).asObject()
            @Expect(firstJsonString(confirmedPayload, ["status"]), "host_completed")
            @Expect(firstJsonString(confirmedPayload, ["deliveryId"]), deliveryId)
            @Expect(firstJsonString(confirmedPayload, ["eventId"]), eventId)
            @Expect(firstJsonString(confirmedPayload, ["attemptToken"]), newAttemptToken)
            let stopped = decodeServiceFrame(lines[3]).frame
            @Expect(stopped.method, "stop")
            @Expect(stopped.correlationId, "startup-stop-correlation")
            @Expect(queue.findStatus(deliveryId), "processed")
            @Expect(queue.countByStatus("processed"), 1)
            @Expect(queue.countByStatus("pending"), 0)
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
            @Expect(gcmShutdownCanBindPort(port), true)
        } finally {
            match (inputFuture) {
                case Some(value) => try { value.get(Duration.second * 3) } catch (_: Exception) { () }
                case None => ()
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func startupInitializeWriteFailureStopsUnstartedProcessorWithoutLeak(): Unit {
        let dir = tempRuntimeDir("gcm-startup-init-write-failure")
        let port = gcmShutdownTemporaryPort()
        @Expect(port > 0, true)
        let configPath = dir.join("config.json").toString()
        let statePath = dir.join("state.json").toString()
        let queueDir = dir.join("queue").toString()
        let stdinPath = dir.join("stdin.txt").toString()
        let leasePath = dir.join("lease.json").toString()
        writeConfig(
            configPath,
            text: "{" +
                "\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${statePath}\"}," +
                "\"gitcode\":{\"baseUrl\":\"https://api.gitcode.invalid/api/v5\",\"token\":\"fake-init-failure-token\",\"webhook\":{" +
                "\"enabled\":true,\"bindHost\":\"127.0.0.1\",\"port\":${port},\"queueDir\":\"${queueDir}\"," +
                "\"processor\":{\"enabled\":true,\"maxBatchSize\":1}," +
                "\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\",\"token\":\"fake-init-failure-token\",\"allowedEvents\":[\"Issue Hook\"]}]}}}"
        )
        File.writeTo(Path(stdinPath), "".toArray())
        let deliveryId = "失败启动投递🙂"
        let eventId = "失败启动事件🙂"
        let oldAttemptToken = "失败-old-attempt🙂-1"
        let queue = WebhookQueue(queueDir)
        let _ = prepareStartupRetryDelivery(queue, deliveryId, eventId, oldAttemptToken, pendingBeforeStart: false)
        let sink = GcmInitializeFailingLineSink()
        let beforeInitializeWriteObservations = ArrayList<WebhookProcessorLoopSnapshot>()
        try {
            @Expect(gcmPluginMainForTest(
                ["--config", configPath],
                stdinPath,
                sink,
                disableLease: false,
                leasePath: leasePath,
                sessionId: "session-init-write-failure",
                parentPid: 202,
                beforeInitializeWrite: Some({ snapshot: WebhookProcessorLoopSnapshot =>
                    beforeInitializeWriteObservations.add(snapshot)
                })
            ), 2)
            @Expect(beforeInitializeWriteObservations.size, 1)
            @Expect(beforeInitializeWriteObservations[0].processorStatus, "not_started")
            @Expect(sink.writeCount(), 1)
            @Expect(gcmShutdownPortAcceptsHealth(port), false)
            @Expect(gcmShutdownCanBindPort(port), true)
            let lease = readGcmPluginLease(leasePath)
            @Expect(lease.ok, true)
            @Expect(lease.lease.state, "stopped")
            @Expect(queue.findStatus(deliveryId), "pending")
            @Expect(queue.loadDelivery(deliveryId).getOrThrow().admissionState, "recovered")
            @Expect(queue.countByStatus("pending"), 1)
            @Expect(queue.countByStatus("processing"), 0)
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(queue.countByStatus("processed"), 0)
            let diagnostics = try { String.fromUtf8(File.readFrom(dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "" }
            @Expect(diagnostics.contains("phase=plugin_initialize_write_failed"), true)
            @Expect(diagnostics.contains("phase=plugin_shutdown_processor_done status=stopped"), true)
            @Expect(diagnostics.contains("phase=plugin_shutdown_done status=stopped"), true)
            @Expect(diagnostics.contains("token=secret"), false)
            @Expect(diagnostics.contains("/Users/private"), false)
            @Expect(diagnostics.contains("fake-init-failure-token"), false)
        } finally {
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2P1FormalMainCreatesAndStopsIdentityBoundLease(): Unit {
        let dir = tempRuntimeDir("gcm-s2-p1-formal-main-lease")
        let configPath = dir.join("config.json").toString()
        let statePath = dir.join("state.json").toString()
        let stdinPath = dir.join("stdin.txt").toString()
        let leasePath = dir.join("lease.json").toString()
        writeConfig(
            configPath,
            text: "{" +
                "\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${statePath}\"}," +
                "\"gitcode\":{\"baseUrl\":\"https://api.gitcode.invalid/api/v5\",\"token\":\"fake-s2-token\",\"webhook\":{" +
                "\"enabled\":false,\"queueDir\":\"${dir.join("queue").toString()}\"}}}"
        )
        let stopFrame = ServiceFrame("request", "s2-p1-main-stop", GCM_SERVICE_PLUGIN_ID, method: "stop", correlationId: "corr-s2-p1-main-stop", payload: "{}")
        File.writeTo(Path(stdinPath), (encodeServiceFrame(stopFrame).trimAscii() + "\n").toArray())
        let sink = GcmMemoryLineSink()
        try {
            @Expect(gcmPluginMainForTest(
                ["--config", configPath],
                stdinPath,
                sink,
                disableLease: false,
                leasePath: leasePath,
                sessionId: "session-s2-p1-formal",
                parentPid: 202
            ), 0)
            let loaded = readGcmPluginLease(leasePath)
            @Expect(loaded.ok, true)
            @Expect(loaded.lease.sessionId, "session-s2-p1-formal")
            @Expect(loaded.lease.parentPid, 202)
            @Expect(loaded.lease.state, "stopped")
            @Expect(sink.lines.size, 2)
            for (line in sink.lines) {
                @Expect(decodeServiceFrame(line).ok, true)
                @Expect(line.contains("fake-s2-token"), false)
                @Expect(line.contains("/Users/"), false)
            }
        } finally {
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s1N1OrphanShutdownClosesIngressBeforeBlockedProcessor(): Unit {
        let dir = tempRuntimeDir("gcm-s1-n1-orphan")
        let port = gcmShutdownTemporaryPort()
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s1-token", allowedEvents: ["Merge Request Hook"])],
            processor: WebhookProcessorConfig(enabled: true)
        )
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let queue = WebhookQueue(config.webhook.queueDir)
        let listener = WebhookHttpServerRuntime(config, queue)
        let processorLatch = GcmShutdownTestLatch()
        let processor = WebhookProcessorLoopRuntime(
            config,
            runtime,
            state,
            queue,
            idleSleepMs: 1,
            beforeTickForTest: Some<() -> Unit>({=> processorLatch.block()})
        )
        let leasePath = dir.join("lease.json").toString()
        var fullPayload = ""
        for (_ in 0..400) { fullPayload += "敏感正文中文🙂" }
        let unsafeReason = "Authorization: Bearer fake-secret C:\\Users\\private\\.gcm\\config.json /Users/private/.gcm/config.json ${fullPayload}"
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s1-n1", 601, 202, "127.0.0.1", port, 1000, 1000, "orphan_detected", unsafeReason)
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let instance = GcmPluginRuntimeInstance(
            runtime,
            state,
            Some<String>(leasePath),
            None<GcmPluginLeaseHeartbeatRuntime>,
            processor,
            listener,
            leaseIdentity: Some<GcmPluginLease>(lease)
        )
        var orphanFuture = None<Future<GcmPluginOrphanHandleResult>>
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            @Expect(listener.start().ok, true)
            @Expect(gcmShutdownWaitUntil({ => gcmShutdownPortAcceptsHealth(port) }), true)
            processor.start()
            @Expect(gcmShutdownWaitUntil({ => processorLatch.hasEntered() }), true)
            orphanFuture = Some(spawn {
                gcmPluginHandleOrphanForTest(writer, instance)
            })
            @Expect(gcmShutdownWaitUntil({ => !gcmShutdownPortAcceptsHealth(port) }, timeoutMs: 500), true)
            processorLatch.release()
            match (orphanFuture) {
                case Some(value) =>
                    let handled = value.get(Duration.second * 3)
                    @Expect(handled.listenerStopped, true)
                    @Expect(handled.processorStopped, true)
                case None => @Expect(false, true)
            }
            @Expect(sink.lines.size, 1)
            @Expect(decodeServiceFrame(sink.lines[0]).ok, true)
            @Expect(sink.lines[0].contains("/Users/"), false)
            @Expect(sink.lines[0].contains("Authorization"), false)
            @Expect(sink.lines[0].contains("Bearer"), false)
            @Expect(sink.lines[0].contains("C:\\Users\\private"), false)
            @Expect(sink.lines[0].contains("fake-secret"), false)
            @Expect(sink.lines[0].contains(fullPayload), false)
            let safePayload = gcmPluginOrphanDetectedPayload(GcmPluginLease(
                GCM_SERVICE_PLUGIN_ID,
                "session-s1-n1-safe",
                602,
                202,
                "127.0.0.1",
                port,
                1001,
                1001,
                "orphan_detected",
                "父进程退出🙂"
            ))
            @Expect(safePayload.contains("父进程退出🙂"), true)
        } finally {
            processorLatch.release()
            match (orphanFuture) {
                case Some(value) => try { let _ = value.get(Duration.second * 3) } catch (_: Exception) { () }
                case None => ()
            }
            let _ = processor.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2U1IdleWorkersSettleAndLeaseStopsWithinSharedDeadline(): Unit {
        let dir = tempRuntimeDir("gcm-s2-u1-idle-stop")
        let port = gcmShutdownTemporaryPort()
        @Expect(port > 0, true)
        let config = defaultConfig()
        config.statePath = dir.join("state-中文🙂.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "fake-s2-u1-token")],
            processor: WebhookProcessorConfig(enabled: true)
        )
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let queue = WebhookQueue(config.webhook.queueDir)
        let listener = WebhookHttpServerRuntime(config, queue)
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        processor.start()
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s2-u1", 301, 202, "127.0.0.1", port, 1000, 1000,
            "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease, intervalMs: 5)
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), processor, listener)
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            @Expect(listener.start().ok, true)
            @Expect(gcmShutdownWaitUntil({ => gcmShutdownPortAcceptsHealth(port) }), true)
            processor.start()
            @Expect(gcmShutdownWaitUntil({ => processor.snapshot().processorStatus == "running" }), true)
            heartbeat.start()
            let stopped = shutdownGcmPluginRuntime(
                instance,
                reason: "s2_u1_中文🙂",
                timeoutMs: 2000
            )
            @Expect(stopped.ok, true)
            @Expect(stopped.status, "stopped")
            @Expect(stopped.portReleased, true)
            @Expect(stopped.processorStatus, "stopped")
            @Expect(stopped.heartbeatStatus, "stopped")
            @Expect(stopped.stateStatus, "saved")
            @Expect(stopped.leaseStatus, "ok")
            @Expect(stopped.durationMs < 2000, true)
            @Expect(stopped.reason.contains("中文🙂"), true)
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
        } finally {
            let _ = heartbeat.stop(timeoutMs: 500)
            let _ = processor.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2N1TimedOutHeartbeatCannotOverwriteReplacementLease(): Unit {
        let dir = tempRuntimeDir("gcm-s2-n1-heartbeat-fence")
        let leasePath = dir.join("lease.json").toString()
        let oldOwner = launch("/bin/sh", ["-c", "sleep 30"], stdIn: ProcessRedirect.Discard,
            stdOut: ProcessRedirect.Discard, stdErr: ProcessRedirect.Discard)
        let oldOwnerPid = oldOwner.pid
        let oldLease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-old", oldOwnerPid, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let replacement = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-new", 402, 202, "127.0.0.1", 0, 2000, 2000, "running", "")
        let latch = GcmShutdownTestLatch()
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(
            leasePath,
            oldLease,
            intervalMs: 1,
            beforeWriteForTest: Some<() -> Unit>({=> latch.block()})
        )
        try {
            @Expect(writeGcmPluginLease(leasePath, oldLease).ok, true)
            heartbeat.start()
            @Expect(gcmShutdownWaitUntil({ => latch.hasEntered() }), true)
            let timedOut = heartbeat.stop(timeoutMs: 20)
            @Expect(timedOut.ok, false)
            @Expect(timedOut.status, "heartbeat_stop_timeout")
            @Expect(timedOut.workerSettled, false)
            @Expect(writeGcmPluginLease(leasePath, replacement).ok, true)
            latch.release()
            let settled = heartbeat.stop(timeoutMs: 500)
            @Expect(settled.ok, true)
            let loaded = readGcmPluginLease(leasePath)
            @Expect(loaded.ok, true)
            @Expect(loaded.lease.sessionId, "session-new")
            @Expect(loaded.lease.pid, 402)
            @Expect(loaded.lease.state, "running")

            let badStateParent = dir.join("state-parent-file")
            File.writeTo(badStateParent, "not-a-directory".toArray())
            let failureConfig = defaultConfig()
            failureConfig.statePath = badStateParent.join("state.json").toString()
            failureConfig.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir
                .join("failure-queue")
                .toString())
            let failureRuntime = RuntimeContainer(failureConfig)
            let failureState = failureRuntime.store.load()
            let failureQueue = WebhookQueue(failureConfig.webhook.queueDir)
            let failureLeasePath = dir.join("failure-lease.json").toString()
            let failureLease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-state-failure", 403, 202, "127.0.0.1", 0, 3000, 3000, "running", "")
            let failureHeartbeat = GcmPluginLeaseHeartbeatRuntime(failureLeasePath, failureLease)
            let failureInstance = GcmPluginRuntimeInstance(
                failureRuntime,
                failureState,
                Some<String>(failureLeasePath),
                Some<GcmPluginLeaseHeartbeatRuntime>(failureHeartbeat),
                WebhookProcessorLoopRuntime(failureConfig, failureRuntime, failureState, failureQueue),
                WebhookHttpServerRuntime(failureConfig, failureQueue)
            )
            @Expect(writeGcmPluginLease(failureLeasePath, failureLease).ok, true)
            let failureShutdown = shutdownGcmPluginRuntime(
                failureInstance,
                reason: "state_failure_token=fake /Users/fake/.gcm 中文🙂",
                timeoutMs: 500
            )
            @Expect(failureShutdown.ok, false)
            @Expect(failureShutdown.status, "cleanup_pending")
            @Expect(failureShutdown.stateStatus, "state_flush_failed")
            @Expect(failureShutdown.portReleased, true)
            @Expect(failureShutdown.leaseStatus, "cleanup_pending")
            @Expect(readGcmPluginLease(failureLeasePath).lease.state, "running")
            @Expect(failureShutdown.reason.contains("token=fake"), false)
            @Expect(failureShutdown.reason.contains("/Users/"), false)
            @Expect(failureShutdown.reason, "[REDACTED]")
        } finally {
            latch.release()
            let _ = heartbeat.stop(timeoutMs: 500)
            if (oldOwner.isAlive()) {
                try { oldOwner.terminate(force: true) } catch (_: Exception) { () }
            }
            try { let _ = oldOwner.wait(timeout: Duration.second) } catch (_: Exception) { () }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
        @Expect(gcmShutdownWaitUntil({ => !gcmProcessExists(oldOwnerPid) }), true)
    }

    @TestCase
    public func s2N1LeaseReadModifyWriteSerializesReplacementIdentity(): Unit {
        let dir = tempRuntimeDir("gcm-s2-p1-lease-rmw")
        let leasePath = dir.join("lease.json").toString()
        let oldLease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-rmw-old", 501, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let replacement = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-rmw-new", 502, 202, "127.0.0.1", 0, 2000, 2000, "running", "")
        let latch = GcmShutdownTestLatch()
        let replacementDone = AtomicBool(false)
        var stoppedFuture = None<Future<GcmPluginLeaseIoResult>>
        var replacementFuture = None<Future<GcmPluginLeaseIoResult>>
        try {
            @Expect(writeGcmPluginLease(leasePath, oldLease).ok, true)
            stoppedFuture = Some(
                spawn {
                    markGcmPluginLeaseStoppedIfIdentityMatches(
                        leasePath,
                        oldLease,
                        nowMs: 3000,
                        afterReadForTest: Some<() -> Unit>({=> latch.block()})
                    )
                })
            @Expect(gcmShutdownWaitUntil({ => latch.hasEntered() }), true)
            replacementFuture = Some(
                spawn {
                    let result = writeGcmPluginLease(leasePath, replacement)
                    replacementDone.store(true)
                    result
                })
            sleep(Duration.millisecond * 20)
            @Expect(replacementDone.load(), false)
            latch.release()
            match (stoppedFuture) {
                case Some(value) => @Expect(value.get(Duration.second).ok, true)
                case None => @Expect(false, true)
            }
            match (replacementFuture) {
                case Some(value) => @Expect(value.get(Duration.second).ok, true)
                case None => @Expect(false, true)
            }
            let loaded = readGcmPluginLease(leasePath)
            @Expect(loaded.lease.sessionId, "session-rmw-new")
            @Expect(loaded.lease.state, "running")
        } finally {
            latch.release()
            match (stoppedFuture) {
                case Some(value) => try { let _ = value.get(Duration.second) } catch (_: Exception) { () }
                case None => ()
            }
            match (replacementFuture) {
                case Some(value) => try { let _ = value.get(Duration.second) } catch (_: Exception) { () }
                case None => ()
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2N1TimedOutStateStepCannotOverwriteNewRuntimeInstance(): Unit {
        for (mode in ["before_fence", "inside_mutation"]) {
            let dir = tempRuntimeDir("gcm-s2-n1-state-epoch-${mode}")
            let statePath = dir.join("state.json").toString()
            let config = defaultConfig()
            config.statePath = statePath
            config.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir.join("queue").toString())
            let oldRuntime = RuntimeContainer(config)
            let oldState = MonitorState()
            oldState.addAudit(AuditRecord("old-中文🙂-${mode}", status: "accepted", reason: "旧状态"))
            let oldQueue = WebhookQueue(config.webhook.queueDir)
            let oldLatch = GcmShutdownTestLatch()
            let oldInstance = GcmPluginRuntimeInstance(
                oldRuntime,
                oldState,
                None<String>,
                None<GcmPluginLeaseHeartbeatRuntime>,
                WebhookProcessorLoopRuntime(config, oldRuntime, oldState, oldQueue),
                WebhookHttpServerRuntime(config, oldQueue),
                beforeStateSaveFenceForTest: if (mode == "before_fence") { Some<() -> Unit>({=> oldLatch.block()}) } else { None<() -> Unit> },
                insideStateSaveMutationForTest: if (mode == "inside_mutation") { Some<() -> Unit>({=> oldLatch.block()}) } else { None<() -> Unit> }
            )
            var oldFuture = None<Future<GcmPluginShutdownResult>>
            var newFuture = None<Future<GcmPluginShutdownResult>>
            try {
                oldFuture = Some(spawn { shutdownGcmPluginRuntime(oldInstance, reason: "old_state_timeout", timeoutMs: 20) })
                @Expect(gcmShutdownWaitUntil({ => oldLatch.hasEntered() }), true)
                let oldTimedOut = match (oldFuture) {
                    case Some(value) => value.get(Duration.second)
                    case None => throw Exception("old shutdown was not started")
                }
                @Expect(oldTimedOut.ok, false)
                @Expect(oldTimedOut.stateStatus, "state_flush_timeout")

                let claimStarted = MonoTime.now()
                let newRuntime = RuntimeContainer(config)
                let newState = MonitorState()
                newState.addAudit(AuditRecord("new-中文🙂-${mode}", status: "accepted", reason: "新状态"))
                let newQueue = WebhookQueue(config.webhook.queueDir)
                let newInstance = GcmPluginRuntimeInstance(
                    newRuntime,
                    newState,
                    None<String>,
                    None<GcmPluginLeaseHeartbeatRuntime>,
                    WebhookProcessorLoopRuntime(config, newRuntime, newState, newQueue),
                    WebhookHttpServerRuntime(config, newQueue)
                )
                @Expect((MonoTime.now() - claimStarted).toMilliseconds() < 100, true)
                newFuture = Some(spawn { shutdownGcmPluginRuntime(newInstance, reason: "new_state_save", timeoutMs: 1000) })
                oldLatch.release()
                let newStopped = match (newFuture) {
                    case Some(value) => value.get(Duration.second * 2)
                    case None => throw Exception("new shutdown was not started")
                }
                @Expect(newStopped.ok, true)
                @Expect(newStopped.stateStatus, "saved")
                sleep(Duration.millisecond * 20)
                let decoded = try { String.fromUtf8(File.readFrom(Path(statePath))) } catch (_: Exception) { "" }
                @Expect(decoded.contains("new-中文🙂-${mode}"), true)
                @Expect(decoded.contains("old-中文🙂-${mode}"), false)
            } finally {
                oldLatch.release()
                match (oldFuture) {
                    case Some(value) => try { let _ = value.get(Duration.second) } catch (_: Exception) { () }
                    case None => ()
                }
                match (newFuture) {
                    case Some(value) => try { let _ = value.get(Duration.second * 2) } catch (_: Exception) { () }
                    case None => ()
                }
                try { remove(dir, recursive: true) } catch (_: Exception) { () }
            }
        }
    }

    @TestCase
    public func initializeNegotiatesProtocolAndLoadsConfigWithoutLeakingSecrets(): Unit {
        let path = tempConfigPath("gcm-plugin-init")
        writeConfig(path)
        let initResult = initializeGcmPlugin(
            ServiceInitializeRequest("1.0", configRef: path, hostApis: ["host.agent.invoke"]))
        @Expect(initResult.ok, true)
        @Expect(initResult.serviceId, GCM_SERVICE_PLUGIN_ID)
        @Expect(initResult.capabilities.size, 20)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.event.accepted"), true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.monitor.orphan_detected"), true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.writeback.apply_result"), true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.agent.draft_request"), false)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.notification.generated_reply"), false)
        @Expect(initResult.diagnostic.contains("fake-token"), false)
        @Expect(initializeGcmPlugin(ServiceInitializeRequest("2.0", configRef: path)).status, "incompatible_protocol")
        @Expect(initializeGcmPlugin(ServiceInitializeRequest("1.0", configRef: "")).status, "missing_config_ref")
        @Expect(loadGcmRuntimeConfig("/tmp/does-not-exist-gcm-plugin.json").status, "config_missing")
        if (exists(Path(path))) { remove(Path(path)) }
    }

    @TestCase
    public func initializePayloadIncludesSafeRuntimeBuild(): Unit {
        // T5-U1, T5-B1
        let path = tempConfigPath("gcm-plugin-init-runtime-build")
        writeConfig(path, text: "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\".gitcodemonitor/state.json\"},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\",\"ckbEventSink\":{\"enabled\":true,\"endpoint\":\"http://127.0.0.1:18890\",\"tokenFile\":\"/Users/alice/.metis/token\"}}}")

        let initResult = initializeGcmPlugin(ServiceInitializeRequest("1.0", configRef: path))
        let payload = gcmInitializeResponsePayload(initResult)
        let unavailable = buildGcmRuntimeBuildInfo(binaryPath: "/definitely/missing/gitcodemonitor")

        @Expect(payload.contains("\"runtimeBuild\""), true)
        @Expect(payload.contains("\"pid\""), true)
        @Expect(payload.contains("\"binaryPath\""), true)
        @Expect(payload.contains("\"gitCommit\""), true)
        @Expect(payload.contains("fake-token"), false)
        @Expect(payload.contains("Authorization"), false)
        @Expect(payload.contains("/Users/alice"), false)
        @Expect(unavailable.binaryPath, "unavailable")
        if (exists(Path(path))) { remove(Path(path)) }
    }

    @TestCase
    public func pluginRuntimeShutdownReasonsAreExplicitAndDiagnosticOnly(): Unit {
        // T3-U1, T3-P1
        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("appendGcmRuntimeDiagnostic(\"plugin_shutdown\""), true)
        @Expect(runtimeSource.contains("reason: \"stop_request\""), true)
        @Expect(runtimeSource.contains("reason: \"stdin_eof\""), true)
        @Expect(runtimeSource.contains("reason: \"main_loop_exception\""), true)
    }

    @TestCase
    public func initializeReportsWebhookReceiverDisabledWithoutSecretLeaks(): Unit {
        let dir = tempRuntimeDir("gcm-plugin-init-webhook-disabled")
        let path = dir.join("gcm.json").toString()
        writeConfig(
            path,
            text: "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${dir.join("state.json").toString()}\"},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\",\"webhook\":{\"enabled\":false}}}"
        )
        let initResult = initializeGcmPlugin(ServiceInitializeRequest("1.0", configRef: path))
        @Expect(initResult.ok, true)
        @Expect(initResult.status, "ok")
        @Expect(initResult.diagnostic.contains("webhookReceiver.status=disabled"), true)
        @Expect(initResult.diagnostic.contains("fake-token"), false)
        let payload = gcmInitializeResponsePayload(initResult)
        @Expect(payload.contains("\"webhookReceiverStatus\":\"disabled\""), true)
        @Expect(payload.contains("fake-token"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func initializeReportsWebhookReceiverNotStartedWithRedactedSummary(): Unit {
        let dir = tempRuntimeDir("gcm-plugin-init-webhook-running")
        let queueDir = dir.join("queue").toString()
        let path = dir.join("gcm.json").toString()
        writeConfig(
            path,
            text: "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${dir.join("state.json").toString()}\"},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\",\"webhook\":{\"enabled\":true,\"bindHost\":\"127.0.0.1\",\"port\":18080,\"queueDir\":\"${queueDir}\",\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\",\"token\":\"receiver-token\",\"signatureSecret\":\"signature-secret\"}]}}}"
        )
        let initResult = initializeGcmPlugin(ServiceInitializeRequest("1.0", configRef: path))
        @Expect(initResult.ok, true)
        @Expect(initResult.status, "capability_degraded")
        @Expect(initResult.diagnostic.contains("webhookReceiver.status=degraded"), true)
        @Expect(initResult.diagnostic.contains("listenerStatus=not_started"), true)
        let payload = gcmInitializeResponsePayload(initResult)
        @Expect(payload.contains("\"webhookReceiverStatus\":\"degraded\""), true)
        @Expect(payload.contains("\"listenerStatus\":\"not_started\""), true)
        @Expect(payload.contains("\"webhookBind\":\"127.0.0.1:18080\""), true)
        @Expect(payload.contains("\"webhookEndpointCount\":1"), true)
        @Expect(payload.contains("\"webhookQueueDir\""), true)
        @Expect(payload.contains("receiver-token"), false)
        @Expect(payload.contains("signature-secret"), false)
        @Expect(payload.contains("fake-token"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func initializeDegradesWebhookReceiverWithoutCrashingWhenSecretMissing(): Unit {
        let dir = tempRuntimeDir("gcm-plugin-init-webhook-degraded")
        let path = dir.join("gcm.json").toString()
        writeConfig(
            path,
            text: "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${dir.join("state.json").toString()}\"},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\",\"webhook\":{\"enabled\":true,\"bindHost\":\"127.0.0.1\",\"port\":18080,\"queueDir\":\"${dir.join("queue").toString()}\",\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\"}]}}}"
        )
        let initResult = initializeGcmPlugin(ServiceInitializeRequest("1.0", configRef: path))
        @Expect(initResult.ok, true)
        @Expect(initResult.status, "capability_degraded")
        @Expect(initResult.diagnostic.contains("webhookReceiver.status=degraded"), true)
        @Expect(initResult.diagnostic.contains("missing_endpoint_secret"), true)
        let payload = gcmInitializeResponsePayload(initResult)
        @Expect(payload.contains("\"webhookReceiverStatus\":\"degraded\""), true)
        @Expect(payload.contains("missing_endpoint_secret"), true)
        @Expect(payload.contains("fake-token"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func pluginMainRejectsInvalidConfigWithoutWaitingForStdin(): Unit {
        let path = tempConfigPath("gcm-plugin-main")
        @Expect(gcmPluginMain(["--config", "/tmp/missing-gcm-plugin-main.json"]), 2)
        if (exists(Path(path))) { remove(Path(path)) }
    }

    @TestCase
    public func s1aN1InvalidUtf8StdinFailsClosedWithoutProtocolNoise(): Unit {
        let dir = tempRuntimeDir("gcm-s1a-invalid-utf8")
        let configPath = dir.join("config.json").toString()
        let stdinPath = dir.join("stdin.bin").toString()
        writeConfig(
            configPath,
            text: "{" +
                "\"monitor\":{\"statePath\":\"${dir.join("state.json").toString()}\"}," +
                "\"gitcode\":{\"baseUrl\":\"https://api.gitcode.invalid/api/v5\",\"token\":\"fake-s1a-token\",\"webhook\":{\"enabled\":false,\"queueDir\":\"${dir.join("queue").toString()}\",\"processor\":{\"enabled\":false}}}}"
        )
        File.writeTo(Path(stdinPath), [0xff])
        let sink = GcmMemoryLineSink()
        @Expect(gcmPluginMainForTest(
            ["--config", configPath],
            stdinPath,
            sink,
            disableLease: false,
            leasePath: dir.join("lease.json").toString(),
            sessionId: "session-s1a-invalid-utf8",
            parentPid: 202
        ), 2)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).ok, true)
        @Expect(sink.lines[0].contains("fake-s1a-token"), false)
        @Expect(sink.lines[0].contains("/Users/"), false)
        let diagnostics = try { String.fromUtf8(File.readFrom(dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "" }
        @Expect(diagnostics.contains("plugin_stdin_invalid_response_encoding"), true)
        @Expect(diagnostics.contains("stdin_invalid_response_encoding"), true)
        @Expect(diagnostics.contains("fake-s1a-token"), false)
        @Expect(diagnostics.contains("/Users/"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func stdioProtocolFixturesDecodeValidFramesAndRejectNoiseLine(): Unit {
        let initLine = readFixture("test/fixtures/service_plugin/stdio_protocol/valid_initialize.jsonl")
        let scanLine = readFixture("test/fixtures/service_plugin/stdio_protocol/valid_scan_response.jsonl")
        let noisy = readFixture("test/fixtures/service_plugin/stdio_protocol/noisy_stdout_before_response.txt").split(
            "\n")
        let initFrame = decodeServiceFrame(initLine)
        @Expect(initFrame.ok, true)
        @Expect(initFrame.frame.method, "initialize")
        @Expect(initFrame.frame.payload.contains("\"capabilities\""), true)
        let scanFrame = decodeServiceFrame(scanLine)
        @Expect(scanFrame.ok, true)
        @Expect(scanFrame.frame.method, "invokeCapability")
        @Expect(scanFrame.frame.capabilityId, "gitcode.monitor.scan_once")
        @Expect(scanFrame.frame.correlationId, "corr-scan-1")
        @Expect(noisy.size, 3)
        @Expect(decodeServiceFrame(noisy[0]).ok, true)
        @Expect(decodeServiceFrame(noisy[1]).ok, false)
        @Expect(decodeServiceFrame(noisy[1]).errorKind, "invalid_json")
        @Expect(decodeServiceFrame(noisy[2]).ok, true)
        @Expect(initLine.contains("Authorization"), false)
        @Expect(scanLine.contains("/Users/"), false)
        @Expect(readFixture("test/fixtures/service_plugin/stdio_protocol/noisy_stdout_before_response.txt").contains("fake-token"), false)
    }

    @TestCase
    public func pluginStdioWriterWritesOnlyEncodedFrames(): Unit {
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        writer.writeFrame(
            ServiceFrame("response", "initialize", GCM_SERVICE_PLUGIN_ID, method: "initialize",
                payload: "{\"ok\":true,\"status\":\"ok\"}"))
        writer.writeFrame(
            ServiceFrame("response", "stop-1", GCM_SERVICE_PLUGIN_ID, method: "stop", correlationId: "corr-stop",
                payload: "{\"ok\":true,\"status\":\"stopped\"}"))
        @Expect(sink.lines.size, 2)
        for (line in sink.lines) {
            @Expect(line.contains("\n"), false)
            @Expect(line.startsWith("{"), true)
            @Expect(decodeServiceFrame(line).ok, true)
        }
    }

    @TestCase
    public func pluginModeRuntimeUsesCapturedHttpSenderWhenLoggerCannotBeRedirected(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("pluginModeRuntimeUsesCapturedHttpSenderWhenLoggerCannotBeRedirected")
        try {
            let config = fixture.config()
            @Expect(configuredHttpTransport(config), "native")
            let runtime = RuntimeContainer(config, pluginStdioMode: true)
            @Expect(runtime.httpTransportKind, "curl")
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func p1u001RuntimeInitializationWritesLeaseWithoutStartingWatchdogWorker(): Unit {
        // T-P1-U-001
        let dir = tempRuntimeDir("gcm-p1-u001-lease-only")
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p1-u001", 101, 202, "127.0.0.1", 19091, 1000, 1000, "running", "")

        @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
        let loaded = readGcmPluginLease(leasePath)
        @Expect(loaded.ok, true)
        @Expect(loaded.lease.state, "running")
        @Expect(loaded.lease.lastHeartbeatMs, 1000)

        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("GcmPluginWatchdogRuntime"), false)
        @Expect(runtimeSource.contains("watchdog.start()"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1u002RuntimeStopMarksLeaseStoppedWithoutWatchdogStopDependency(): Unit {
        // T-P1-U-002
        let dir = tempRuntimeDir("gcm-p1-u002-stop-lease")
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p1-u002", 101, 202, "127.0.0.1", 19092, 1000, 1000, "running", "parent_lost")

        @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
        @Expect(markGcmPluginLeaseStopped(leasePath, nowMs: 2000).ok, true)
        let stopped = readGcmPluginLease(leasePath)
        @Expect(stopped.ok, true)
        @Expect(stopped.lease.state, "stopped")
        @Expect(stopped.lease.lastHeartbeatMs, 2000)
        @Expect(stopped.lease.orphanReason, "")

        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("watchdog.stop()"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1b001MissingLeaseEnvironmentKeepsBasicCapabilities(): Unit {
        // T-P1-B-001
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        let leaseFromEnv = buildGcmPluginLeaseFromEnv(config, 1000)
        @Expect(leaseFromEnv.isNone(), true)

        let initResult = buildGcmPluginInitializeResult(config)
        @Expect(initResult.ok, true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.monitor.status"), true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.monitor.scan_once"), true)
        @Expect(arrayContains(requiredGitCodeMonitorCapabilityIds(), "gitcode.monitor.orphan_detected"), true)
    }

    @TestCase
    public func p1b002LeaseWriteFailureDoesNotBreakStdioProtocol(): Unit {
        // T-P1-B-002
        let dir = tempRuntimeDir("gcm-p1-b002-lease-write-failed")
        let badParent = dir.join("lease-parent-file")
        File.writeTo(badParent, "not-a-directory".toArray())
        let badLeasePath = badParent.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p1-b002", 101, 202, "127.0.0.1", 19093, 1000, 1000, "running", "")
        let writeFailed = writeGcmPluginLease(badLeasePath, lease)
        @Expect(writeFailed.ok, false)
        @Expect(writeFailed.status, "lease_write_failed")
        @Expect(writeFailed.diagnostic, "lease_lock_owner_write_failed")

        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir.join("queue").toString())
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let statusFrame = ServiceFrame("request", "status-p1-b002", GCM_SERVICE_PLUGIN_ID, method: "invokeCapability",
            capabilityId: "gitcode.monitor.status", correlationId: "corr-p1-b002-status", payload: "{}")
        let stopFrame = ServiceFrame("request", "stop-p1-b002", GCM_SERVICE_PLUGIN_ID, method: "stop",
            correlationId: "corr-p1-b002-stop", payload: "{}")
        let out = handleGcmPluginInputLinesForTest(
            [encodeServiceFrame(statusFrame).trimAscii(), encodeServiceFrame(stopFrame).trimAscii()], config, runtime,
            state)

        @Expect(out.size, 2)
        @Expect(decodeServiceFrame(out[0]).ok, true)
        @Expect(decodeServiceFrame(out[0]).frame.correlationId, "corr-p1-b002-status")
        @Expect(decodeServiceFrame(out[1]).ok, true)
        @Expect(decodeServiceFrame(out[1]).frame.correlationId, "corr-p1-b002-stop")
        @Expect(out[0].contains("lease_write_failed"), false)
        @Expect(out[1].contains("lease_write_failed"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1n001StopOrEofShutdownMarksLeaseStoppedAndStopsRuntimes(): Unit {
        // T-P1-N-001
        let dir = tempRuntimeDir("gcm-p1-n001-stop-eof")
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir.join("queue").toString())
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let queue = WebhookQueue(config.webhook.queueDir)
        let listener = WebhookHttpServerRuntime(config, queue)
        let _ = listener.start()
        let processorLoop = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        processorLoop.start()
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p1-n001", 101, 202, "127.0.0.1", 19094, 1000, 1000, "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease)
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), processorLoop, listener)
        @Expect(writeGcmPluginLease(leasePath, lease).ok, true)

        let stopFrame = ServiceFrame("request", "stop-p1-n001", GCM_SERVICE_PLUGIN_ID, method: "stop", correlationId: "corr-p1-n001-stop", payload: "{}")
        let handled = handleGcmPluginInputLineWithJobs(encodeServiceFrame(stopFrame).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1))
        @Expect(handled.shouldStop, true)

        let stopped = shutdownGcmPluginRuntime(
            instance,
            reason: "historical_stop_frame"
        )

        @Expect(stopped.ok, true)
        @Expect(exists(Path(config.statePath)), true)
        @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
        let processorStatus = processorLoop.snapshot().processorStatus
        @Expect(processorStatus == "disabled" || processorStatus == "stopped", true)
        let listenerStatus = listener.snapshot().listenerStatus
        @Expect(listenerStatus == "disabled" || listenerStatus == "stopped", true)
        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("watchdog.stop()"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1u003PluginStdioUsesFileBackedStdinInsteadOfConsoleReader(): Unit {
        // T-P1-U-003
        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("getStdIn"), false)
        @Expect(runtimeSource.contains("ConsoleReader"), false)
        @Expect(runtimeSource.contains("METIS_SERVICE_PLUGIN_STDIN_PATH"), true)
        @Expect(runtimeSource.contains("File(gcmPluginStdinPath(), OpenMode.Read)"), true)
        @Expect(runtimeSource.contains("StringReader<File>"), true)
        @Expect(runtimeSource.contains("GcmPluginLeaseHeartbeatRuntime"), true)
    }

    @TestCase
    public func p1u004PluginStdioStartsLeaseHeartbeatWithoutWatchdogRuntime(): Unit {
        // T-P1-U-004
        let runtimeSource = readFixture("src/plugin_runtime.cj")
        let heartbeatSource = readFixture("src/plugin_lease_heartbeat.cj")
        @Expect(runtimeSource.contains("GcmPluginLeaseHeartbeatRuntime"), true)
        @Expect(runtimeSource.contains("heartbeatRuntime"), true)
        @Expect(runtimeSource.contains("GcmPluginWatchdogRuntime"), false)
        @Expect(heartbeatSource.contains("parentPid"), false)
        @Expect(heartbeatSource.contains("orphan_detected"), false)
        @Expect(heartbeatSource.contains("gcmPluginLeaseHeartbeatOnce"), true)
    }

    @TestCase
    public func p2u001OrphanCapabilityRemainsAsHistoricalDiagnosticCompatibility(): Unit {
        // T-P2-U-001
        let records = buildGitCodeMonitorCapabilityDeclarations()
        var orphanDescription = ""
        for (record in records) {
            if (record.capabilityId == "gitcode.monitor.orphan_detected") {
                orphanDescription = record.description
            }
        }
        @Expect(orphanDescription.isEmpty(), false)
        @Expect(orphanDescription.contains("historical"), true)
        @Expect(orphanDescription.contains("diagnostic"), true)
        @Expect(orphanDescription.contains("no longer"), true)
        @Expect(orphanDescription.contains("built-in watchdog"), true)
        @Expect(buildGitCodeMonitorServicePluginManifest().contains("gitcode.monitor.orphan_detected"), true)
        @Expect(validateGitCodeMonitorCapabilitySet(records).ok, true)
    }

    @TestCase
    public func p2n001ProductionIdleStdioPathDoesNotEmitOrphanFrame(): Unit {
        // T-P2-N-001
        let dir = tempRuntimeDir("gcm-p2-n001-no-orphan")
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = dir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir.join("queue").toString())
        let runtime = RuntimeContainer(config)
        let state = runtime.store.load()
        let statusFrame = ServiceFrame("request", "status-p2-n001", GCM_SERVICE_PLUGIN_ID, method: "invokeCapability",
            capabilityId: "gitcode.monitor.status", correlationId: "corr-p2-n001-status", payload: "{}")
        let stopFrame = ServiceFrame("request", "stop-p2-n001", GCM_SERVICE_PLUGIN_ID, method: "stop",
            correlationId: "corr-p2-n001-stop", payload: "{}")
        let out = handleGcmPluginInputLinesForTest(
            [encodeServiceFrame(statusFrame).trimAscii(), encodeServiceFrame(stopFrame).trimAscii()], config, runtime,
            state)

        @Expect(out.size, 2)
        for (line in out) {
            @Expect(line.contains("gitcode.monitor.orphan_detected"), false)
            @Expect(line.contains("orphan_detected"), false)
        }
        let runtimeSource = readFixture("src/plugin_runtime.cj")
        @Expect(runtimeSource.contains("gcmPluginOrphanDetectedFrame("), false)
        @Expect(runtimeSource.contains("GcmPluginWatchdogRuntime"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func configResolutionSecretSummaryAndValidationAreExplicit(): Unit {
        @Expect(resolveGcmPluginConfig("").ok, false)
        let config = defaultConfig()
        config.gitCodeToken = "fake-token"
        config.mcpServiceToken = "metis-token"
        config.fullScanIntervalMinutes = 10
        let secret = summarizeGcmSecretState(config)
        @Expect(secret.gitCodeAuth, "present")
        @Expect(secret.mcpAuth, "present")
        let summary = summarizeGcmPluginModeConfig(config).text
        @Expect(summary.contains("fake-token"), false)
        @Expect(summary.contains("legacyNotify"), false)
        @Expect(summary.contains("telegram"), false)
        @Expect(validateGcmPluginModeConfig(config).ok, true)
        config.fullScanIntervalMinutes = 1
        @Expect(validateGcmPluginModeConfig(config).ok, false)
    }

    @TestCase
    public func statusAndScanOnceCapabilitiesReturnBoundedPluginResults(): Unit {
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        let runtime = GcmRuntime(config)
        let status = handleGcmStatusCapability("{}", runtime)
        @Expect(status.ok, true)
        @Expect(status.summary.contains("dryRun=true"), true)
        @Expect(status.summary.contains("baselineScopes=0"), true)
        let scan = handleGcmScanOnceCapability("{\"offlineFixture\":true}", runtime)
        @Expect(scan.ok, true)
        @Expect(scan.status, "ok")
        @Expect(scan.accepted >= 0, true)
        let runtimeRequired = handleGcmScanOnceCapability("{}", runtime)
        @Expect(runtimeRequired.ok, false)
        @Expect(runtimeRequired.status, "runtime_required")
        let overlap = handleGcmScanOnceCapability("{\"overlap\":true}", runtime)
        @Expect(overlap.status, "skipped_overlap")
        @Expect(runtime.state.skippedOverlappingScans, 1)
    }

    @TestCase
    public func scanPayloadRejectsStringBooleanArrayAndOversizePayloads(): Unit {
        @Expect(scanResponsePayloadFor("{\"offlineFixture\":true}").contains("\"status\":\"ok\""), true)
        @Expect(scanResponsePayloadFor("{\"offlineFixture\":\"true\"}").contains("\"status\":\"invalid_payload\""), true)
        @Expect(scanResponsePayloadFor("[]").contains("\"status\":\"invalid_payload\""), true)
        @Expect(scanResponsePayloadFor("{\"overlap\":\"true\"}").contains("\"status\":\"invalid_payload\""), true)

        let filler = StringBuilder()
        for (_ in 0..16386) { filler.append("x") }
        let oversize = "{\"offlineFixture\":true,\"pad\":\"${filler.toString()}\"}"
        @Expect(scanResponsePayloadFor(oversize).contains("\"status\":\"invalid_payload\""), true)
    }

    @TestCase
    public func writebackPayloadParsesEscapedStringsAndBooleansStructurally(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("writebackPayloadParsesEscapedStringsAndBooleansStructurally")
        try {
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer)
            let draft = "line one\nline two \"quoted\""
            let payload = "{" +
                "\"eventId\":\"e1\"," +
                "\"repo\":\"Cangjie/community\"," +
                "\"kind\":\"issue\"," +
                "\"number\":\"1\"," +
                "\"url\":\"https://gitcode.com/Cangjie/community/issues/1\"," +
                "\"draft\":\"${jsonEscape(draft)}\"," +
                "\"safety\":\"approved\"," +
                "\"needsHumanReview\":false," +
                "\"duplicate\":false" +
                "}"
            let applied = handleGcmWritebackApplyResult(payload, runtime)
            @Expect(applied.ok, true)
            @Expect(applied.writerCalled, true)
            @Expect(writer.written.size, 1)
            @Expect(writer.written[0].contains("line two \"quoted\""), true)
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func pluginStdioFramesHandleStatusScanMalformedAndStopWithTempState(): Unit {
        let configPath = tempConfigPath("gcm-plugin-stdio-loop")
        let statePath = tempConfigPath("gcm-plugin-stdio-state")
        writeConfig(
            configPath,
            text: "{\"monitor\":{\"fullScanIntervalMinutes\":10,\"dryRun\":true,\"statePath\":\"${statePath}\",\"orgs\":[\"cangjie\"]},\"gitcode\":{\"baseUrl\":\"https://api.gitcode.com/api/v5\",\"token\":\"fake-token\"}}"
        )
        let loaded = loadGcmRuntimeConfig(configPath)
        @Expect(loaded.ok, true)
        let runtime = RuntimeContainer(loaded.config)
        let state = runtime.store.load()
        let statusFrame = ServiceFrame(
            "request",
            "status-1",
            GCM_SERVICE_PLUGIN_ID,
            method: "invokeCapability",
            capabilityId: "gitcode.monitor.status",
            correlationId: "corr-status",
            payload: "{}"
        )
        let scanFrame = ServiceFrame(
            "request",
            "scan-1",
            GCM_SERVICE_PLUGIN_ID,
            method: "invokeCapability",
            capabilityId: "gitcode.monitor.scan_once",
            correlationId: "corr-scan",
            payload: "{\"offlineFixture\":true}"
        )
        let stopFrame = ServiceFrame(
            "request",
            "stop-1",
            GCM_SERVICE_PLUGIN_ID,
            method: "stop",
            correlationId: "corr-stop",
            payload: "{}"
        )
        let out = handleGcmPluginInputLinesForTest(
            ["{not-json", encodeServiceFrame(statusFrame).trimAscii(), encodeServiceFrame(scanFrame).trimAscii(), encodeServiceFrame(stopFrame).trimAscii()],
            loaded.config,
            runtime,
            state
        )
        @Expect(out.size, 4)
        @Expect(out[0].contains("invalid_json"), true)
        let statusResponse = decodeServiceFrame(out[1])
        @Expect(statusResponse.ok, true)
        @Expect(statusResponse.frame.correlationId, "corr-status")
        @Expect(statusResponse.frame.payload.contains("dryRun=true"), true)
        let scanResponse = decodeServiceFrame(out[2])
        @Expect(scanResponse.ok, true)
        @Expect(scanResponse.frame.correlationId, "corr-scan")
        @Expect(scanResponse.frame.payload.contains("\"accepted\":"), true)
        @Expect(scanResponse.frame.payload.contains("\"ignored\":"), true)
        @Expect(scanResponse.frame.payload.contains("\"emitted\":"), true)
        @Expect(exists(Path(statePath)), true)
        let stopResponse = decodeServiceFrame(out[3])
        @Expect(stopResponse.ok, true)
        @Expect(stopResponse.frame.correlationId, "corr-stop")
        if (exists(Path(configPath))) { remove(Path(configPath)) }
        if (exists(Path(statePath))) { remove(Path(statePath)) }
    }

    @TestCase
    public func pluginLoopKeepsFakeNetworkWarningsInsideResponseFrames(): Unit {
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = tempConfigPath("gcm-plugin-warning-state")
        config.orgs = ["cangjie"]
        let fakeSender = FakeHttpSender()
        let warning = "2026-05-30T00:54:06.196142+08:00 WARN [HttpEngine1#connect] TLS handshake error, the connection is closed."
        fakeSender.nextResponse = HttpResponseSpec(599, body: warning)
        let sender: HttpSender = fakeSender
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = runtime.store.load()
        let scanFrame = ServiceFrame(
            "request",
            "scan-warning",
            GCM_SERVICE_PLUGIN_ID,
            method: "invokeCapability",
            capabilityId: "gitcode.monitor.scan_once",
            correlationId: "corr-warning",
            payload: "{}"
        )
        let out = handleGcmPluginInputLinesForTest([encodeServiceFrame(scanFrame).trimAscii()], config, runtime, state)
        @Expect(out.size, 1)
        @Expect(out[0] != warning, true)
        @Expect(out[0].startsWith("{"), true)
        @Expect(decodeServiceFrame(out[0]).ok, true)
        if (exists(Path(config.statePath))) { remove(Path(config.statePath)) }
    }

    @TestCase
    public func acceptedIgnoredAndAuditEventsEmitServiceFrames(): Unit {
        let host = MetisHostClient()
        let event = GitCodeEvent("e1", "Cangjie", "community", "issue", "1", "alice", "https://gitcode.com/alice", "https://gitcode.com/Cangjie/community/issues/1", "hello")
        let accepted = emitGcmAcceptedEvent(event, host)
        @Expect(accepted.ok, true)
        @Expect(accepted.frame.capabilityId, "gitcode.event.accepted")
        @Expect(host.emitted.size, 1)
        let ignored = emitGcmIgnoredEvent(GitCodeIgnoredEvent(event, "start_build"), host)
        @Expect(ignored.frame.capabilityId, "gitcode.event.ignored")
        let audit = appendGcmPluginAudit(GcmAuditRecord("e1", "ignored", reason: "token=secret"), host)
        @Expect(audit.ok, true)
        @Expect(host.audits[0].contains("secret"), false)
    }

    @TestCase
    public func autoReplyGateRejectsEveryUnsafeConditionAndAllowsOnlySafeLiveWriteback(): Unit {
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        let request = GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", "https://gitcode.com/Cangjie/community/issues/1", "safe draft", safety: "approved")
        @Expect(evaluateGcmAutoReplyGate(request, config).reason, "auto_reply_disabled")
        config.autoReply = true
        @Expect(evaluateGcmAutoReplyGate(request, config).reason, "dry_run")
        config.dryRun = false
        @Expect(evaluateGcmAutoReplyGate(request, config).reason, "repo_not_allowlisted")
        config.writebackScope.allowedRepos = ["Cangjie/community"]
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "safe", safety: "rejected"), config).reason, "safety_rejected")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "safe", needsHumanReview: true), config).reason, "needs_human_review")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "safe", duplicate: true), config).reason, "duplicate")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "token=secret"), config).reason, "secret_detected")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "/Users/name/file"), config).reason, "local_path_detected")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, ""), config).reason, "draft_empty")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("e1", "Cangjie/community", "issue", "1", request.url, "safe", parseStatus: "draft_too_large"), config).reason, "draft_too_large")
        // DRAFT-M4-U-001
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("draft-m4-u-001", "Cangjie/community", "issue", "1", request.url, "{\"tool\":\"functions._answer_\",\"reason\":\"x\"}", safety: "approved"), config).reason, "draft_invalid_tool_json")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("draft-m4-u-002", "Cangjie/community", "issue", "1", request.url, "{\"reason\":\"_answer_\"}", safety: "approved"), config).reason, "draft_invalid_tool_json")
        // DRAFT-M4-B-001
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("draft-m4-b-001", "Cangjie/community", "issue", "1", request.url, "[\"x\"]", safety: "approved"), config).reason, "draft_raw_json")
        // DRAFT-M4-N-001
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("draft-m4-n-001", "Cangjie/community", "issue", "1", request.url, "{\"result\":\"x\"}", safety: "approved"), config).reason, "draft_raw_json")
        // DRAFT-M4-N-002
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("draft-m4-n-002", "Cangjie/community", "issue", "1", request.url, "auto-reply by gitcodemonitor", safety: "approved"), config).reason, "draft_forbidden_marker")
        // DRAFT-M4-P-001
        @Expect(evaluateGcmAutoReplyGate(request, config).reason, "allow_write")
    }

    @TestCase
    public func autoReplyGateUsesWritebackScopeForOrgAllowDenyAndUnsafeDrafts(): Unit {
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.autoReply = true
        config.dryRun = false
        config.writebackScope.allowedOrgs = ["cangjie"]
        let request = GcmWritebackRequest("wb-scope-p2-pos-002", "Cangjie/community", "issue", "1", "https://gitcode.com/Cangjie/community/issues/1", "safe draft", safety: "approved")
        @Expect(evaluateGcmAutoReplyGate(request, config).allowed, true)
        @Expect(evaluateGcmAutoReplyGate(request, config).reason, "allow_write")

        config.writebackScope.deniedRepos = ["Cangjie/community"]
        let denied = evaluateGcmAutoReplyGate(request, config)
        @Expect(denied.allowed, false)
        @Expect(denied.reason, "repo_denied_by_writeback_scope")

        config.writebackScope.deniedRepos = []
        let otherOrg = GcmWritebackRequest("wb-scope-p4-bnd-001", "CangjieSig/community", "issue", "1", request.url, "safe draft", safety: "approved")
        @Expect(evaluateGcmAutoReplyGate(otherOrg, config).reason, "repo_not_allowlisted")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("wb-scope-p4-neg-001", "Cangjie/community", "issue", "1", request.url, "safe draft", safety: "rejected"), config).reason, "safety_rejected")
        @Expect(evaluateGcmAutoReplyGate(GcmWritebackRequest("wb-scope-p4-neg-002", "Cangjie/community", "issue", "1", request.url, "Authorization: Bearer secret", safety: "approved"), config).reason, "secret_detected")
    }

    @TestCase
    public func writebackApplyUsesFakeWriterOnlyWhenGateAllows(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("writebackApplyUsesFakeWriterOnlyWhenGateAllows")
        try {
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer)
            let payload = "{\"eventId\":\"e1\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"1\",\"url\":\"https://gitcode.com/Cangjie/community/issues/1\",\"draft\":\"safe draft\",\"safety\":\"approved\"}"
            let applied = handleGcmWritebackApplyResult(payload, runtime)
            @Expect(applied.ok, true)
            @Expect(applied.writerCalled, true)
            @Expect(applied.posted, true)
            @Expect(writer.written.size, 1)
            @Expect(writer.written[0].contains(SELF_MARKER), false)

            let blocked = handleGcmWritebackApplyResult(payload.replace("\"approved\"", "\"rejected\""), runtime)
            @Expect(blocked.writerCalled, false)
            @Expect(blocked.decision.reason, "safety_rejected")
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func p0p2WritebackBodyIsNaturalAndPostedResultRecordsLedger(): Unit {
        // T-P0-U-001, T-P2-U-001, T-P7-E2E-003
        let dir = tempRuntimeDir("gcm-p2-writeback-runtime-ledger")
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.statePath = dir.join("state.json").toString()
        config.autoReply = true
        config.dryRun = false
        config.writebackScope.allowedRepos = ["Cangjie/community"]
        let writer = FakeCommentWriter()
        let runtime = GcmRuntime(config, writer: writer)
        let payload = "{\"eventId\":\"source-event-runtime\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"4\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4\",\"draft\":\"natural reply body\",\"safety\":\"approved\"}"

        let applied = handleGcmWritebackApplyResult(payload, runtime)

        @Expect(applied.ok, true)
        @Expect(applied.posted, true)
        @Expect(writer.written.size, 1)
        @Expect(writer.written[0].contains("auto-reply"), false)
        @Expect(writer.written[0].contains("auto reply"), false)
        @Expect(writer.written[0].contains("automatic reply"), false)
        @Expect(writer.written[0].toAsciiLower().contains("gitcodemonitor"), false)
        @Expect(writer.written[0].contains("generated-by"), false)
        @Expect(writer.written[0].contains("bot attribution"), false)
        @Expect(writer.written[0].contains("<!--"), false)
        let ledgerPath = writebackLedgerPathForConfig(config)
        @Expect(exists(Path(ledgerPath)), true)
        let ledgerText = String.fromUtf8(File.readFrom(Path(ledgerPath)))
        @Expect(ledgerText.contains("source-event-runtime"), true)
        @Expect(ledgerText.contains("natural reply body"), false)
        @Expect(ledgerText.contains("auto-reply"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p0NoProductionWriteHelperCanAppendSelfMarker(): Unit {
        // T-P0-U-001 regression: only read-compatible marker helpers may remain.
        let source = readFixture("src/plugin_runtime.cj")
        @Expect(source.contains("func appendGcmSelfMarker"), false)
        @Expect(source.contains("body + \"\\n\\n\" + SELF_MARKER"), false)
        @Expect(source.contains("func hasGcmSelfMarker"), true)
    }

    @TestCase
    public func p2WritebackLedgerAndAuditRedactSecretReplyUrls(): Unit {
        // T-P2-U-001, T-P3-U-001
        let dir = tempRuntimeDir("gcm-p2-secret-reply-url")
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        let secretUrl = "https://gitcode.com/Cangjie/community/issues/4#note_1?access_token=secret-token"
        let ledgerPath = writebackLedgerPathForConfig(config)

        @Expect(recordWriteback(ledgerPath, "Cangjie/community", "issue", "4", secretUrl, "safe body", "source-secret", nowMs: 1000).ok, true)
        let ledgerText = String.fromUtf8(File.readFrom(Path(ledgerPath)))
        @Expect(ledgerText.contains("secret-token"), false)
        @Expect(ledgerText.contains("access_token"), false)
        @Expect(ledgerText.contains(secretUrl), false)

        let audit = buildGcmWritebackAudit(
            GcmWritebackRequest("source-secret", "Cangjie/community", "issue", "4",
                "https://gitcode.com/Cangjie/community/issues/4", "safe body"), GcmWritebackDecision(true, "posted"),
            replyUrl: secretUrl)
        let host = MetisHostClient()
        let emitted = emitGcmWritebackAudit(audit, host)
        @Expect(emitted.ok, true)
        @Expect(emitted.frame.payload.contains("secret-token"), false)
        @Expect(emitted.frame.payload.contains("access_token"), false)
        @Expect(emitted.frame.payload.contains(secretUrl), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func writebackApplyResultHonorsOrgScopeDeniedReposAndLegacyAllowlist(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("writebackApplyResultHonorsOrgScopeDeniedReposAndLegacyAllowlist")
        try {
            let payload = "{\"eventId\":\"wb-scope-p4-e2e\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"1\",\"url\":\"https://gitcode.com/Cangjie/community/issues/1\",\"draft\":\"safe draft\",\"safety\":\"approved\"}"

            let orgConfig = fixture.config()
            orgConfig.fullScanIntervalMinutes = 10
            orgConfig.autoReply = true
            orgConfig.dryRun = false
            orgConfig.writebackScope.allowedOrgs = ["cangjie"]
            let orgWriter = FakeCommentWriter()
            let orgRuntime = GcmRuntime(orgConfig, writer: orgWriter)
            let orgApplied = handleGcmWritebackApplyResult(payload, orgRuntime)
            @Expect(orgApplied.writerCalled, true)
            @Expect(orgApplied.posted, true)
            @Expect(orgWriter.written.size, 1)

            let deniedConfig = fixture.config()
            deniedConfig.fullScanIntervalMinutes = 10
            deniedConfig.autoReply = true
            deniedConfig.dryRun = false
            deniedConfig.writebackScope.allowedOrgs = ["cangjie"]
            deniedConfig.writebackScope.deniedRepos = ["Cangjie/community"]
            let deniedWriter = FakeCommentWriter()
            let deniedRuntime = GcmRuntime(deniedConfig, writer: deniedWriter)
            let deniedApplied = handleGcmWritebackApplyResult(payload, deniedRuntime)
            @Expect(deniedApplied.writerCalled, false)
            @Expect(deniedApplied.decision.reason, "repo_denied_by_writeback_scope")
            @Expect(deniedWriter.written.size, 0)

            let legacyConfig = fixture.config()
            legacyConfig.fullScanIntervalMinutes = 10
            legacyConfig.autoReply = true
            legacyConfig.dryRun = false
            legacyConfig.repoAllowlist = ["Cangjie/community"]
            let legacyApplied = handleGcmWritebackApplyResult(payload, GcmRuntime(legacyConfig))
            @Expect(legacyApplied.writerCalled, false)
            @Expect(legacyApplied.decision.reason, "repo_not_allowlisted")

            let otherOrgConfig = fixture.config()
            otherOrgConfig.fullScanIntervalMinutes = 10
            otherOrgConfig.autoReply = true
            otherOrgConfig.dryRun = false
            otherOrgConfig.writebackScope.allowedOrgs = ["cangjie-sig"]
            let otherOrgApplied = handleGcmWritebackApplyResult(payload, GcmRuntime(otherOrgConfig))
            @Expect(otherOrgApplied.writerCalled, false)
            @Expect(otherOrgApplied.decision.reason, "repo_not_allowlisted")

            let rejected = handleGcmWritebackApplyResult(payload.replace("\"approved\"", "\"rejected\""), GcmRuntime(orgConfig))
            @Expect(rejected.writerCalled, false)
            @Expect(rejected.decision.reason, "safety_rejected")

            let secret = handleGcmWritebackApplyResult(payload.replace("safe draft", "Authorization: Bearer secret"), GcmRuntime(orgConfig))
            @Expect(secret.writerCalled, false)
            @Expect(secret.decision.reason, "secret_detected")
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func writebackHelpersBuildRequestsMarkerAndAuditsWithoutSecrets(): Unit {
        let request = GcmWritebackRequest("e2", "Cangjie/stdx", "pr", "2", "https://gitcode.com/Cangjie/stdx/pulls/2", "draft", teamLeaderMentions: ["@alice"], codeownerMentions: ["@bob"])
        let write = buildGitCodeCommentWriteRequest(request)
        @Expect(write.credentialScope, "gcm-internal")
        @Expect(write.body.contains(SELF_MARKER), false)
        @Expect(hasGcmSelfMarker(write.body), false)
        @Expect(write.body.contains("@alice，@bob"), true)
        let audit = buildGcmWritebackAudit(request, GcmWritebackDecision(false, "dry_run"))
        @Expect(audit.bodyHash.startsWith("payload-"), true)
        let host = MetisHostClient()
        let emitted = emitGcmWritebackAudit(audit, host)
        @Expect(emitted.ok, true)
        @Expect(emitted.frame.capabilityId, "gitcode.writeback.audit")
        @Expect(emitted.frame.payload.contains("draft"), false)

        let client = GitCodeApiClient(baseUrl: "https://gitcode.example/api/v5")
        let prPost = client.postCommentRequest(GitCodeEvent("e-pr", "Cangjie", "stdx", "pr", "2", "", "", "", ""), write.body)
        @Expect(prPost.url, "https://gitcode.example/api/v5/repos/Cangjie/stdx/pulls/2/comments")
        @Expect(prPost.body.contains(SELF_MARKER), false)
        let issuePost = client.postCommentRequest(GitCodeEvent("e-issue", "Cangjie", "stdx", "issue", "3", "", "", "", ""), "body")
        @Expect(issuePost.url, "https://gitcode.example/api/v5/repos/Cangjie/stdx/issues/3/comments")
        @Expect(issuePost.body.contains(SELF_MARKER), false)
    }

    @TestCase
    public func maintainerMentionBuildersCoverNaturalFooterAndNotificationPlan(): Unit {
        let sanitized = sanitizeMentionList(["alice", "@Bob", "@alice", "@bad:name", "", "@carol.dev"])
        @Expect(sanitized.size, 3)
        @Expect(sanitized[0], "@alice")
        @Expect(sanitized[1], "@Bob")
        @Expect(sanitized[2], "@carol.dev")

        let teamOnly = buildMaintainerMentionSentence("T-WRITEBACK-001", "issue", teamLeaderMentions: ["@alice", "@bob"])
        @Expect(teamOnly.sentence.contains("@alice，@bob"), true)
        @Expect(teamOnly.sentence.endsWith("。"), true)
        @Expect(teamOnly.sentence.contains("---"), false)
        @Expect(teamOnly.sentence.contains("@Team Leader:"), false)
        @Expect(teamOnly.sentence.contains("@Codeowner:"), false)
        @Expect(teamOnly.sentence.contains("auto-reply"), false)
        @Expect(teamOnly.sentence.contains("gitcodemonitor"), false)
        @Expect(teamOnly.sentence.contains("<!--"), false)

        let mixed = buildMaintainerMentionSentence("T-WRITEBACK-002", "pr", teamLeaderMentions: ["@alice"], codeownerMentions: ["@carol", "@dave", "@alice"])
        @Expect(mixed.mentions.size, 3)
        @Expect(mixed.sentence.contains("@alice，@carol，@dave"), true)

        let invalid = buildMaintainerMentionSentence("T-WRITEBACK-003", "issue", teamLeaderMentions: ["bad:name"], codeownerMentions: ["@bad/name"])
        @Expect(invalid.sentence, "")
        @Expect(invalid.diagnostics[0], "maintainer_mention_unavailable")

        let appended = appendMaintainerMentionSentence("分析结果  \n", teamOnly.sentence)
        @Expect(appended.appended, true)
        @Expect(appended.body.contains("\n\n"), false)
        @Expect(appended.body.endsWith(teamOnly.sentence), true)
        let dedup = appendMaintainerMentionSentence(appended.body, teamOnly.sentence)
        @Expect(dedup.appended, false)
        @Expect(dedup.diagnostics[0], "maintainer_mention_already_present")

        let mentionOnly = buildMaintainerNotificationPlan(["@alice"], emails: [], emailNotificationEnabled: false)
        @Expect(mentionOnly.mentionPlan.size, 1)
        @Expect(mentionOnly.emailPlan.size, 0)
        @Expect(mentionOnly.emailNotificationStatus, "email_disabled")
        let emailReady = buildMaintainerNotificationPlan(["@alice"], emails: ["alice@example.com"], emailNotificationEnabled: true)
        @Expect(emailReady.emailPlan.size, 1)
        @Expect(emailReady.emailNotificationStatus, "ready")
        let emailInvalid = buildMaintainerNotificationPlan(["@alice"], emails: ["bad email"], emailNotificationEnabled: true)
        @Expect(emailInvalid.emailPlan.size, 0)
        @Expect(emailInvalid.emailNotificationStatus, "email_unavailable")
        @Expect(emailInvalid.diagnostics[0], "invalid_email")
    }

    @TestCase
    public func t2GcmUnit001002ContextStorePutGetPruneAndSafety(): Unit {
        // T2-GCM-UNIT-001, T2-GCM-UNIT-002
        let store = GcmMaintainerContextStore(maxEntries: 2, ttlMs: 1000)
        let first = GcmMaintainerContext(
            "event-1",
            "Cangjie/community",
            "pr",
            "1",
            teamLeaderMentions: ["@alice"],
            codeownerMentions: ["@bob"],
            teamLeaderEmails: ["Alice@Example.com"],
            codeownerEmails: ["bob@example.com"],
            teamLeaderStatus: "resolved",
            codeownerStatus: "resolved",
            contextSource: "store",
            createdAtMs: 1000
        )
        let second = GcmMaintainerContext("event-2", "Cangjie/community", "issue", "2", teamLeaderMentions: ["@carol"], teamLeaderStatus: "resolved", codeownerStatus: "not_applicable", createdAtMs: 1500)
        let third = GcmMaintainerContext("event-3", "Cangjie/community", "issue", "3", teamLeaderMentions: ["@dave"], teamLeaderStatus: "resolved", codeownerStatus: "not_applicable", createdAtMs: 2500)

        @Expect(store.put(first).ok, true)
        @Expect(store.put(second).ok, true)
        @Expect(store.get("event-1").getOrThrow().teamLeaderMentions[0], "@alice")
        @Expect(store.get("event-1").getOrThrow().teamLeaderEmails[0], "alice@example.com")
        @Expect(store.put(third).ok, true)
        @Expect(store.get("event-1").isNone(), true)
        @Expect(store.get("event-3").isSome(), true)
        @Expect(store.prune(4000), 2)
        @Expect(store.get("event-2").isNone(), true)
        @Expect(store.get("event-3").isNone(), true)
        @Expect(store.toSafeJson().contains("password"), false)
        @Expect(store.toSafeJson().contains("rawPayload"), false)
    }

    @TestCase
    public func t2GcmPosNegBoundWritebackUsesStoreFallbackPayloadCompatPriority(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("t2GcmPosNegBoundWritebackUsesStoreFallbackPayloadCompatPriority")
        try {
            // T2-GCM-POS-001, T2-GCM-POS-002, T2-GCM-NEG-001, T2-GCM-NEG-002, T2-GCM-BOUND-001, T5-E2E-BOUND-001, T5-E2E-REG-001
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            let store = GcmMaintainerContextStore()
            @Expect(store.put(GcmMaintainerContext("event-store", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@store"], codeownerMentions: ["@owner"], contextSource: "store")).ok, true)
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer, maintainerContextStore: store)
            let payload = "{\"eventId\":\"event-store\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\",\"maintainers\":{\"teamLeaders\":[\"@payload\"]}}"

            let applied = handleGcmWritebackApplyResult(payload, runtime)
            @Expect(applied.posted, true)
            @Expect(applied.contextSource, "store")
            @Expect(applied.teamLeaderCount, 1)
            @Expect(applied.codeownerCount, 1)
            @Expect(writer.written[0].contains("@store，@owner"), true)
            @Expect(writer.written[0].contains("@payload"), false)

            let compat = handleGcmWritebackApplyResult(payload.replace("event-store", "event-compat"), GcmRuntime(config, writer: FakeCommentWriter()))
            @Expect(compat.contextSource, "payload_compat")
            @Expect(compat.teamLeaderCount, 1)

            let unavailableWriter = FakeCommentWriter()
            let unavailable = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-none\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"1\",\"url\":\"https://gitcode.com/Cangjie/community/issues/1\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                GcmRuntime(config, writer: unavailableWriter))
            @Expect(unavailable.posted, true)
            @Expect(unavailable.contextSource, "unavailable")
            @Expect(unavailable.maintainerMentionAppended, false)
            @Expect(unavailableWriter.written[0].contains("@"), false)
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func t3GcmEmailSenderAndWritebackSemanticsUseOnlyFakeTransport(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("t3GcmEmailSenderAndWritebackSemanticsUseOnlyFakeTransport")
        try {
            // T3-GCM-POS-001, T3-GCM-POS-002, T3-GCM-NEG-001, T3-GCM-NEG-002, T3-GCM-NEG-003, T3-GCM-NEG-004, T3-GCM-BOUND-001, T3-GCM-BOUND-004, T3-GCM-REG-001, T5-E2E-POS-003, T5-E2E-NEG-001, T5-E2E-NEG-002, T5-E2E-BOUND-002, E0-UNIT-001, E0-POS-001, E0-NEG-001, E3-POS-003, E3-NEG-001, E3-BOUND-001, E3-BOUND-002, E4-POS-001, E4-NEG-001
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            config.maintainerNotificationEmail = MaintainerNotificationEmailConfig(
                enabled: true,
                smtp: MaintainerSmtpConfig("smtp.example.test", 465, "ssl", "bot@example.com", "GCM_FAKE_SMTP_PASSWORD"),
                from: "bot@example.com",
                replyTo: "bot@example.com",
                allowedDomains: ["example.com"],
                addressBook: [("@alice", ["Alice@Example.com"]), ("@bob", ["bob@example.com", "ALICE@example.com"])]
            )
            let store = GcmMaintainerContextStore()
            @Expect(store.put(GcmMaintainerContext("event-mail", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@alice"], codeownerMentions: ["@bob"], contextSource: "store")).ok, true)
            let emailSender = FakeMaintainerEmailSender()
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer, maintainerContextStore: store, emailSender: emailSender)

            let sent = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-mail\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                runtime)
            @Expect(sent.posted, true)
            @Expect(sent.emailNotificationStatus, "sent")
            @Expect(sent.emailSentCount, 2)
            let sentAudit = runtime.state.audit[runtime.state.audit.size - 1]
            @Expect(sentAudit.emailNotificationStatus, "sent")
            @Expect(sentAudit.emailSentCount, 2)
            @Expect(sentAudit.emailFailedCount, 0)
            @Expect(sentAudit.emailRetryable, false)
            let sentStateJson = stateToJson(runtime.state).toJsonString()
            @Expect(sentStateJson.contains("\"emailNotificationStatus\""), true)
            @Expect(sentStateJson.contains("\"sent\""), true)
            @Expect(sentStateJson.contains("\"emailSentCount\""), true)
            @Expect(sentStateJson.contains("GCM_FAKE_SMTP_PASSWORD"), false)
            @Expect(emailSender.messages.size, 1)
            @Expect(emailSender.messages[0].recipients.size, 2)
            @Expect(emailSender.messages[0].body.contains("safe draft"), false)
            @Expect(emailSender.messages[0].body.contains("token="), false)

            let dry = fixture.config()
            dry.fullScanIntervalMinutes = 10
            dry.autoReply = true
            dry.dryRun = true
            dry.writebackScope.allowedRepos = ["Cangjie/community"]
            let blockedSender = FakeMaintainerEmailSender()
            let blocked = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-mail\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"token=secret\",\"safety\":\"approved\"}",
                GcmRuntime(dry, writer: FakeCommentWriter(), maintainerContextStore: store, emailSender: blockedSender))
            @Expect(blocked.writerCalled, false)
            @Expect(blockedSender.messages.size, 0)

            let failedSender = FakeMaintainerEmailSender()
            failedSender.nextResult = MaintainerEmailSendResult("send_failed", retryable: true, sentCount: 0, failedCount: 2,
                diagnostic: "smtp_auth_failed")
            let failedRuntime = GcmRuntime(config, writer: FakeCommentWriter(), maintainerContextStore: store,
                emailSender: failedSender)
            let failed = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-mail\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft 2\",\"safety\":\"approved\"}",
                failedRuntime)
            @Expect(failed.posted, true)
            @Expect(failed.emailNotificationStatus, "send_failed")
            @Expect(failed.emailRetryable, true)
            let failedAudit = failedRuntime.state.audit[failedRuntime.state.audit.size - 1]
            @Expect(failedAudit.emailNotificationStatus, "send_failed")
            @Expect(failedAudit.emailSentCount, 0)
            @Expect(failedAudit.emailFailedCount, 2)
            @Expect(failedAudit.emailRetryable, true)
            @Expect(failedAudit.emailDiagnostic.contains("smtp_auth_failed"), true)
            @Expect(failedAudit.emailDiagnostic.contains("secret"), false)
            let failedStateJson = stateToJson(failedRuntime.state).toJsonString()
            @Expect(failedStateJson.contains("\"emailNotificationStatus\""), true)
            @Expect(failedStateJson.contains("\"send_failed\""), true)
            @Expect(failedStateJson.contains("\"emailFailedCount\""), true)
            @Expect(failedStateJson.contains("secret"), false)
            let auditStatePath = fixture.root.join("email-audit-state.json").toString()
            let auditStore = StateStore(auditStatePath)
            @Expect(auditStore.save(failedRuntime.state), true)
            let reloadedAuditState = auditStore.load()
            let reloadedAudit = reloadedAuditState.audit[reloadedAuditState.audit.size - 1]
            @Expect(reloadedAudit.emailNotificationStatus, "send_failed")
            @Expect(reloadedAudit.emailFailedCount, 2)
            @Expect(reloadedAudit.emailRetryable, true)
            @Expect(reloadedAudit.emailDiagnostic.contains("smtp_auth_failed"), true)
            if (exists(Path(auditStatePath))) { remove(Path(auditStatePath)) }

            let missingEnvSender = SmtpMaintainerEmailSender(config.maintainerNotificationEmail,
                transport: FakeSmtpTransport())
            let missing = missingEnvSender.send(
                MaintainerEmailMessage(["alice@example.com"], "subject", "body", repo: "Cangjie/community", kind: "pr",
                    number: "8", url: "https://gitcode.com/Cangjie/community/pulls/8",
                    replyUrl: "https://gitcode.com/Cangjie/community/pulls/8#note_1"))
            @Expect(missing.status, "send_failed")
            @Expect(missing.retryable, false)
            @Expect(missingEnvSender.connectCount, 0)

            let disabledLookup = fixture.config()
            disabledLookup.fullScanIntervalMinutes = 10
            disabledLookup.autoReply = true
            disabledLookup.dryRun = false
            disabledLookup.writebackScope.allowedRepos = ["Cangjie/community"]
            disabledLookup.maintainerNotificationEmail = MaintainerNotificationEmailConfig(
                enabled: true,
                userLookup: MaintainerUserEmailLookupConfig(enabled: false),
                smtp: MaintainerSmtpConfig("smtp.example.test", 465, "ssl", "bot@example.com", "GCM_FAKE_SMTP_PASSWORD"),
                from: "bot@example.com"
            )
            let disabledStore = GcmMaintainerContextStore()
            @Expect(disabledStore.put(GcmMaintainerContext("event-disabled-lookup", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@alice"], contextSource: "store")).ok, true)
            let disabledSender = FakeMaintainerEmailSender()
            let disabled = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-disabled-lookup\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                GcmRuntime(disabledLookup, writer: FakeCommentWriter(), maintainerContextStore: disabledStore,
                    emailSender: disabledSender))
            @Expect(disabled.posted, true)
            @Expect(disabled.emailNotificationStatus, "email_unavailable")
            @Expect(disabledSender.messages.size, 0)

            let dynamic = fixture.config()
            dynamic.fullScanIntervalMinutes = 10
            dynamic.autoReply = true
            dynamic.dryRun = false
            dynamic.writebackScope.allowedRepos = ["Cangjie/community"]
            dynamic.maintainerNotificationEmail = MaintainerNotificationEmailConfig(
                enabled: true,
                smtp: MaintainerSmtpConfig("smtp.example.test", 465, "ssl", "bot@example.com", "GCM_FAKE_SMTP_PASSWORD"),
                from: "bot@example.com",
                allowedDomains: ["example.com"]
            )
            let dynamicStore = GcmMaintainerContextStore()
            @Expect(dynamicStore.put(GcmMaintainerContext("event-dynamic-mail", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@alice"], contextSource: "store")).ok, true)
            let dynamicHttp = FakeHttpSender()
            dynamicHttp.enqueue(HttpResponseSpec(200, body: "{\"email\":\"Alice@Example.com\"}"))
            let dynamicEmailSender = FakeMaintainerEmailSender()
            let dynamicRuntime = GcmRuntime(
                dynamic,
                writer: FakeCommentWriter(),
                maintainerContextStore: dynamicStore,
                maintainerEmailLookupCache: MaintainerEmailLookupCache(),
                emailSender: dynamicEmailSender,
                gitCode: Some<GitCodeHttpTransport>(
                    GitCodeHttpTransport(GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5"), sender: dynamicHttp))
            )
            let dynamicSent = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-dynamic-mail\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                dynamicRuntime)
            @Expect(dynamicSent.posted, true)
            @Expect(dynamicSent.emailNotificationStatus, "sent")
            @Expect(dynamicSent.emailSentCount, 1)
            @Expect(dynamicEmailSender.messages[0].recipients[0], "alice@example.com")
            @Expect(dynamicHttp.requests[0].url, "https://mock.gitcode.test/api/v5/users/alice")

            let storedEmailHttp = FakeHttpSender()
            let storedEmailStore = GcmMaintainerContextStore()
            @Expect(storedEmailStore.put(GcmMaintainerContext("event-stored-email", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@alice"], teamLeaderEmails: ["alice@example.com"], contextSource: "store")).ok, true)
            let storedEmailSender = FakeMaintainerEmailSender()
            let storedEmail = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-stored-email\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                GcmRuntime(dynamic, writer: FakeCommentWriter(), maintainerContextStore: storedEmailStore,
                    emailSender: storedEmailSender,
                    gitCode: Some<GitCodeHttpTransport>(
                        GitCodeHttpTransport(GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5"),
                            sender: storedEmailHttp))))
            @Expect(storedEmail.emailNotificationStatus, "sent")
            @Expect(storedEmailHttp.requests.size, 0)

            let unavailableHttp = FakeHttpSender()
            unavailableHttp.enqueue(HttpResponseSpec(404, body: "{\"message\":\"not found\"}"))
            let unavailableStore = GcmMaintainerContextStore()
            @Expect(unavailableStore.put(GcmMaintainerContext("event-api-missing", "Cangjie/community", "pr", "8", teamLeaderMentions: ["@missing"], contextSource: "store")).ok, true)
            let unavailableSender = FakeMaintainerEmailSender()
            let unavailable = handleGcmWritebackApplyResult(
                "{\"eventId\":\"event-api-missing\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"safe draft\",\"safety\":\"approved\"}",
                GcmRuntime(dynamic, writer: FakeCommentWriter(), maintainerContextStore: unavailableStore,
                    emailSender: unavailableSender,
                    gitCode: Some<GitCodeHttpTransport>(
                        GitCodeHttpTransport(GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5"),
                            sender: unavailableHttp))))
            @Expect(unavailable.posted, true)
            @Expect(unavailable.emailNotificationStatus, "email_unavailable")
            @Expect(unavailableSender.messages.size, 0)
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func t4GcmUnit001WritebackResponseIncludesSafeContextAndEmailStatus(): Unit {
        // T4-GCM-UNIT-001, T5-E2E-ARCH-001
        let result = GcmWritebackApplyResult(
            true,
            GcmWritebackDecision(true, "posted"),
            writerCalled: true,
            replyUrl: "https://gitcode.com/Cangjie/community/issues/1#note_1",
            maintainerMentionAppended: true,
            teamLeaderCount: 1,
            codeownerCount: 2,
            posted: true,
            contextSource: "store",
            emailNotificationStatus: "sent",
            emailSentCount: 2,
            emailFailedCount: 0,
            emailRetryable: false
        )
        let payload = gcmWritebackApplyResultPayload(result)
        @Expect(payload.contains("\"contextSource\":\"store\""), true)
        @Expect(payload.contains("\"emailNotificationStatus\":\"sent\""), true)
        @Expect(payload.contains("\"emailSentCount\":2"), true)
        @Expect(payload.contains("alice@example.com"), false)
        @Expect(payload.contains("body"), false)
        @Expect(payload.contains("password"), false)
        @Expect(payload.contains("GCM_FAKE_SMTP_PASSWORD"), false)
        @Expect(payload.contains("token="), false)
    }

    @TestCase
    public func writebackApplyResultCoversGeneratedReplyV1GatesAndStructuredResponse(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("writebackApplyResultCoversGeneratedReplyV1GatesAndStructuredResponse")
        try {
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer)
            let payload = "{" +
                "\"contractVersion\":\"gcm-metis-gitcode-review-v1\"," +
                "\"generatedReply\":{\"eventId\":\"e-generated\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"初步看没有发现阻塞问题。\",\"safety\":\"approved\",\"needsHumanReview\":false}," +
                "\"reviewRequest\":{\"maintainers\":{\"teamLeaders\":[\"@alice\"],\"codeowners\":[{\"mention\":\"@carol\"},{\"mention\":\"@alice\"}]}}" +
                "}"
            let applied = handleGcmWritebackApplyResult(payload, runtime)
            @Expect(applied.ok, true)
            @Expect(applied.writerCalled, true)
            @Expect(applied.posted, true)
            @Expect(applied.maintainerMentionAppended, true)
            @Expect(applied.teamLeaderCount, 1)
            @Expect(applied.codeownerCount, 2)
            @Expect(writer.written[0].contains("@alice，@carol"), true)
            @Expect(writer.written[0].contains("auto-reply"), false)
            @Expect(writer.written[0].contains("gitcodemonitor"), false)
            @Expect(writer.written[0].contains("<!--"), false)

            // DRAFT-M4-U-001
            let toolJson = handleGcmWritebackApplyResult(
                payload.replace("初步看没有发现阻塞问题。",
                    "{\\\"tool\\\":\\\"functions._answer_\\\",\\\"reason\\\":\\\"x\\\"}"), GcmRuntime(config))
            @Expect(toolJson.writerCalled, false)
            @Expect(toolJson.decision.reason, "draft_invalid_tool_json")
            // DRAFT-M4-B-001
            let rawArrayJson = handleGcmWritebackApplyResult(payload.replace("初步看没有发现阻塞问题。", "[\\\"x\\\"]"), GcmRuntime(config))
            @Expect(rawArrayJson.writerCalled, false)
            @Expect(rawArrayJson.decision.reason, "draft_raw_json")
            // DRAFT-M4-N-001
            let rawObjectJson = handleGcmWritebackApplyResult(
                payload.replace("初步看没有发现阻塞问题。", "{\\\"result\\\":\\\"x\\\"}"), GcmRuntime(config))
            @Expect(rawObjectJson.writerCalled, false)
            @Expect(rawObjectJson.decision.reason, "draft_raw_json")
            // DRAFT-M4-N-002
            let forbiddenMarker = handleGcmWritebackApplyResult(
                payload.replace("初步看没有发现阻塞问题。", "auto-reply by gitcodemonitor"), GcmRuntime(config))
            @Expect(forbiddenMarker.writerCalled, false)
            @Expect(forbiddenMarker.decision.reason, "draft_forbidden_marker")

            let human = handleGcmWritebackApplyResult(
                payload.replace("\"needsHumanReview\":false", "\"needsHumanReview\":true"), GcmRuntime(config))
            @Expect(human.writerCalled, false)
            @Expect(human.decision.reason, "needs_human_review")
            let rejected = handleGcmWritebackApplyResult(payload.replace("\"approved\"", "\"rejected\""), GcmRuntime(config))
            @Expect(rejected.writerCalled, false)
            @Expect(rejected.decision.reason, "safety_rejected")
            let secret = handleGcmWritebackApplyResult(payload.replace("初步看没有发现阻塞问题。", "token=secret"), GcmRuntime(config))
            @Expect(secret.writerCalled, false)
            @Expect(secret.decision.reason, "secret_detected")
            let localPath = handleGcmWritebackApplyResult(
                payload.replace("初步看没有发现阻塞问题。", "/Users/alice/project/file.cj"), GcmRuntime(config))
            @Expect(localPath.writerCalled, false)
            @Expect(localPath.decision.reason, "local_path_detected")
            let empty = handleGcmWritebackApplyResult(payload.replace("初步看没有发现阻塞问题。", ""), GcmRuntime(config))
            @Expect(empty.writerCalled, false)
            @Expect(empty.decision.reason, "draft_empty")

            let dry = fixture.config()
            dry.fullScanIntervalMinutes = 10
            dry.autoReply = true
            dry.dryRun = true
            dry.writebackScope.allowedRepos = ["Cangjie/community"]
            @Expect(handleGcmWritebackApplyResult(payload, GcmRuntime(dry)).decision.reason, "dry_run")
            let disabled = fixture.config()
            disabled.fullScanIntervalMinutes = 10
            disabled.autoReply = false
            disabled.dryRun = false
            disabled.writebackScope.allowedRepos = ["Cangjie/community"]
            @Expect(handleGcmWritebackApplyResult(payload, GcmRuntime(disabled)).decision.reason, "auto_reply_disabled")

            let apiWriter = FakeCommentWriter()
            apiWriter.nextStatus = "gitcode_api_forbidden"
            let apiRuntime = GcmRuntime(config, writer: apiWriter)
            let forbidden = handleGcmWritebackApplyResult(payload, apiRuntime)
            @Expect(forbidden.writerCalled, true)
            @Expect(forbidden.posted, false)
            @Expect(forbidden.decision.reason, "gitcode_api_forbidden")
            @Expect(forbidden.retryable, false)

            let big = StringBuilder()
            for (_ in 0..33000) { big.append("x") }
            let tooLarge = handleGcmWritebackApplyResult(payload.replace("初步看没有发现阻塞问题。", big.toString()), GcmRuntime(config))
            @Expect(tooLarge.writerCalled, false)
            @Expect(tooLarge.decision.reason, "draft_too_large")
            let malformed = handleGcmWritebackApplyResult("{not-json", GcmRuntime(config))
            @Expect(malformed.ok, false)
            @Expect(malformed.writerCalled, false)
            @Expect(malformed.decision.reason, "invalid_payload")
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func draftE2E003GeneratedReplyToolJsonBypassMetisDoesNotCallWriter(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("draftE2E003GeneratedReplyToolJsonBypassMetisDoesNotCallWriter")
        try {
            // DRAFT-E2E-003.
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedRepos = ["Cangjie/community"]
            let writer = FakeCommentWriter()
            let runtime = GcmRuntime(config, writer: writer)
            let badPayload = "{" +
                "\"contractVersion\":\"gcm-metis-gitcode-review-v1\"," +
                "\"generatedReply\":{\"eventId\":\"draft-e2e-003\",\"repo\":\"Cangjie/community\",\"kind\":\"pr\",\"number\":\"8\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\",\"draft\":\"{\\\"tool\\\":\\\"functions._answer_\\\",\\\"reason\\\":\\\"当前任务只需要输出中文回复草稿\\\"}\",\"safety\":\"approved\",\"needsHumanReview\":false}" +
                "}"
            let blocked = handleGcmWritebackApplyResult(badPayload, runtime)
            @Expect(blocked.ok, true)
            @Expect(blocked.writerCalled, false)
            @Expect(blocked.posted, false)
            @Expect(blocked.decision.allowed, false)
            @Expect(blocked.decision.reason, "draft_invalid_tool_json")
            @Expect(writer.written.size, 0)

            let safePayload = badPayload.replace(
                "{\\\"tool\\\":\\\"functions._answer_\\\",\\\"reason\\\":\\\"当前任务只需要输出中文回复草稿\\\"}",
                "建议补充回归测试。")
            let posted = handleGcmWritebackApplyResult(safePayload, runtime)
            @Expect(posted.ok, true)
            @Expect(posted.writerCalled, true)
            @Expect(posted.posted, true)
            @Expect(posted.decision.reason, "posted")
            @Expect(writer.written.size, 1)
            @Expect(writer.written[0].contains("建议补充回归测试。"), true)
            @Expect(writer.written[0].contains("\"tool\""), false)
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func writebackResponseFrameAndWebhookDiagnosticsExposeNewCounters(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("writebackResponseFrameAndWebhookDiagnosticsExposeNewCounters")
        try {
            let config = fixture.config()
            config.fullScanIntervalMinutes = 10
            config.autoReply = true
            config.dryRun = false
            config.writebackScope.allowedOrgs = ["cangjie"]
            config.writebackScope.allowedRepos = ["Cangjie/compiler"]
            config.writebackScope.deniedRepos = ["Cangjie/experimental", "Cangjie/playground"]
            config.repoAllowlist = ["Cangjie/community"]
            let sender = FakeHttpSender()
            sender.enqueue(HttpResponseSpec(404, body: "{\"message\":\"synthetic maintainer context unavailable\"}"))
            sender.enqueue(HttpResponseSpec(201, body: "{\"html_url\":\"https://gitcode.example.invalid/comments/1\"}"))
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
            let state = MonitorState()
            state.addAudit(AuditRecord("corp", status: "record_only", reason: "corporate_author"))
            state.addAudit(AuditRecord("accepted", status: "accepted"))
            state.addAudit(AuditRecord("posted", status: "writeback_posted"))
            state.addAudit(AuditRecord("skipped", status: "writeback_skipped", reason: "dry_run"))
            state.addAudit(
                AuditRecord("mention", status: "maintainer_mention_skipped", reason: "maintainer_mention_unavailable"))
            let status = handleGcmStatusCapability("{}", GcmRuntime(config, state: state))
            @Expect(status.summary.contains("recordOnly=1"), true)
            @Expect(status.summary.contains("accepted=1"), true)
            @Expect(status.summary.contains("writebackPosted=1"), true)
            @Expect(status.summary.contains("maintainerMentionSkipped=1"), true)
            @Expect(status.summary.contains("allowedOrgs=1"), true)
            @Expect(status.summary.contains("allowedRepos=1"), true)
            @Expect(status.summary.contains("deniedRepos=2"), true)
            @Expect(status.summary.contains("legacyRepoAllowlist=1"), true)

            let payload = webhookStatusPayload(config, WebhookQueue(config.webhook.queueDir), state: Some<MonitorState>(state))
            @Expect(payload.contains("\"recordOnlyCount\":1"), true)
            @Expect(payload.contains("\"acceptedCount\":1"), true)
            @Expect(payload.contains("\"writebackPostedCount\":1"), true)
            @Expect(payload.contains("\"writebackSkippedCount\":1"), true)
            @Expect(payload.contains("\"maintainerMentionSkippedCount\":1"), true)
            @Expect(payload.contains("token="), false)

            let frame = ServiceFrame(
                "request",
                "writeback-frame",
                GCM_SERVICE_PLUGIN_ID,
                method: "invokeCapability",
                capabilityId: "gitcode.writeback.apply_result",
                correlationId: "corr-writeback",
                payload: "{\"eventId\":\"e-frame\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"1\",\"url\":\"https://gitcode.com/Cangjie/community/issues/1\",\"draft\":\"safe\",\"safety\":\"approved\",\"teamLeaders\":[\"@alice\"]}"
            )
            let handled = handleGcmPluginInputLine(encodeServiceFrame(frame).trimAscii(), config, runtime, state)
            @Expect(handled.frame.payload.contains("\"writerCalled\":true"), true)
            @Expect(handled.frame.payload.contains("\"maintainerMentionAppended\":true"), true)
            @Expect(handled.frame.payload.contains("\"teamLeaderCount\":1"), true)
            @Expect(sender.requests.size, 2)
            @Expect(sender.requests[0].method, "GET")
            @Expect(sender.requests[1].method, "POST")
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func writebackApplyResultUsesRuntimeWriterHttpSenderAndPersistsState(): Unit {
        // T-ROOT-004, T-WRITER-006, T-WRITER-008
        let dir = tempRuntimeDir("gcm-plugin-writeback-real-writer")
        let config = defaultConfig()
        config.fullScanIntervalMinutes = 10
        config.autoReply = true
        config.dryRun = false
        config.statePath = dir.join("state.json").toString()
        config.gitCodeBaseUrl = "https://gitcode.example/api/v5"
        config.writebackScope.allowedRepos = ["Cangjie/community"]
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(404, body: "{\"message\":\"repo list absent in this writer test\"}"))
        sender.enqueue(
            HttpResponseSpec(201, body: "{\"html_url\":\"https://gitcode.com/Cangjie/community/issues/3#note_9\"}"))
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = runtime.store.load()
        let frame = ServiceFrame(
            "request",
            "writeback-real-writer",
            GCM_SERVICE_PLUGIN_ID,
            method: "invokeCapability",
            capabilityId: "gitcode.writeback.apply_result",
            correlationId: "corr-writeback-real-writer",
            payload: "{\"eventId\":\"real-writer-e1\",\"repo\":\"Cangjie/community\",\"kind\":\"issue\",\"number\":\"3\",\"url\":\"https://gitcode.com/Cangjie/community/issues/3\",\"draft\":\"safe draft\",\"safety\":\"approved\",\"needsHumanReview\":false}"
        )

        let handled = handleGcmPluginInputLineWithJobs(encodeServiceFrame(frame).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1))

        @Expect(handled.ok, true)
        @Expect(handled.frame.payload.contains("\"posted\":true"), true)
        @Expect(sender.requests.size, 2)
        @Expect(sender.requests[0].method, "GET")
        @Expect(sender.requests[1].method, "POST")
        @Expect(sender.requests[1].url, "https://gitcode.example/api/v5/repos/Cangjie/community/issues/3/comments")
        @Expect(sender.requests[1].body.contains("safe draft"), true)
        @Expect(state.hasReply("real-writer-e1"), true)
        @Expect(exists(Path(config.statePath)), true)
        @Expect(String.fromUtf8(File.readFrom(Path(config.statePath))).contains("writeback_posted"), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func writebackScopeSummaryAndPluginModeValidationUseScopeDiagnostics(): Unit {
        let config = defaultConfig()
        config.gitCodeToken = "token-secret"
        config.gitCodeCookie = "cookie-secret"
        config.writebackScope.allowedOrgs = ["cangjie", "cangjie-sig", "cangjie-tpc"]
        config.writebackScope.allowedRepos = ["Cangjie/community"]
        config.writebackScope.deniedRepos = ["Cangjie/experimental", "Cangjie/playground"]
        let summary = writebackScopeSummary(config)
        @Expect(summary.contains("allowedOrgs=3 allowedRepos=1 deniedRepos=2"), true)
        @Expect(summary.contains("legacyRepoAllowlist=0"), true)
        @Expect(summary.contains("token-secret"), false)
        @Expect(summary.contains("cookie-secret"), false)

        let liveNoAllow = defaultConfig()
        liveNoAllow.fullScanIntervalMinutes = 10
        liveNoAllow.autoReply = true
        liveNoAllow.dryRun = false
        let validation = validateGcmPluginModeConfig(liveNoAllow)
        @Expect(validation.ok, false)
        @Expect(joinDiagnostics(validation.diagnostics).contains("writebackScope has no allowed orgs or repos"), true)
        @Expect(joinDiagnostics(validation.diagnostics).contains("repoAllowlist required"), false)

        let denyOnly = defaultConfig()
        denyOnly.fullScanIntervalMinutes = 10
        denyOnly.autoReply = true
        denyOnly.dryRun = false
        denyOnly.writebackScope.deniedRepos = ["Cangjie/community"]
        @Expect(joinDiagnostics(validateGcmPluginModeConfig(denyOnly).diagnostics).contains("writebackScope has no allowed orgs or repos"), true)

        let invalid = defaultConfig()
        invalid.fullScanIntervalMinutes = 10
        invalid.writebackScope.allowedOrgs = ["Cangjie/community"]
        @Expect(joinDiagnostics(validateGcmPluginModeConfig(invalid).diagnostics).contains("writebackScope invalid org scope: Cangjie/community"), true)
    }

    @TestCase
    public func deletedNotificationAndMcpDiagnosticModesStayOutOfPrimaryPath(): Unit {
        let config = defaultConfig()
        let summary = summarizeGcmPluginModeConfig(config).text
        @Expect(summary.contains("legacyNotify"), false)
        @Expect(summary.contains("feishu"), false)
        @Expect(summary.contains("telegram"), false)
        @Expect(classifyGcmMcpClientMode(config).mode, "disabled")
        config.mcpEndpoint = "http://127.0.0.1:9000"
        let mcp = classifyGcmMcpClientMode(config)
        @Expect(mcp.mode, "diagnostic_legacy")
        @Expect(renderGcmMcpLegacyNotice(mcp).contains("diagnostic/legacy"), true)
    }

    @TestCase
    public func autoReplyMigrationAndProtocolMalformedInputAreCovered(): Unit {
        let config = defaultConfig()
        @Expect(migrateLegacyAutoReply(config).autoReply, false)
        @Expect(detectAutoReplyConfigConflict(config).isNone(), true)
        match (detectAutoReplyConfigTextConflict("{\"autoReply\":true,\"autoReply\":{\"enabled\":false}}")) {
            case Some(conflict) =>
                @Expect(conflict.field, "autoReply")
            case None => @Expect(true, false)
        }
        @Expect(decodeServiceFrame("{not-json").errorKind, "invalid_json")
        @Expect(decodeServiceFrame("{\"type\":\"request\",\"frameId\":\"f\",\"serviceId\":\"gitcode-monitor\",\"method\":\"unknown\"}").errorKind, "unknown_method")
        @Expect(decodeServiceFrame("0123456789", maxBytes: 4).errorKind, "frame_too_large")
    }
}
