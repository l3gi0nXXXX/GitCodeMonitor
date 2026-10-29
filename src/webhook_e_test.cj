package gitcodemonitor

import std.collection.{ArrayList, HashMap, HashSet}
import std.env.getProcessId
import std.fs.{Directory, File, Path, exists, remove}
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

private class ThrowingWebhookCkbSender <: HttpSender {
    public let requests = ArrayList<HttpRequestSpec>()
    public init() {}
    public func send(request: HttpRequestSpec): HttpResponseSpec {
        requests.add(request)
        throw Exception("ckb timeout token=secret /Users/alice/.metis 中文🚀")
    }
}

private class GcmWebhookShutdownLatch {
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

private class GcmWebhookRaceBarrier {
    private let lock = Mutex()
    private let condition: Condition
    private let expected: Int64
    private var arrived: Int64 = 0
    private var released: Bool = false

    public init(expected: Int64) {
        this.expected = expected
        synchronized(this.lock) { this.condition = this.lock.condition() }
    }

    public func await(): Unit {
        synchronized(this.lock) {
            this.arrived++
            if (this.arrived == this.expected) {
                this.released = true
                this.condition.notifyAll()
            } else {
                let _ = this.condition.waitUntil({=> this.released}, timeout: Duration.second * 2)
            }
            if (!this.released) { throw Exception("queue race barrier timeout") }
        }
    }

    public func release(): Unit {
        synchronized(this.lock) {
            this.released = true
            this.condition.notifyAll()
        }
    }
}

private class GcmWebhookCountingGate {
    private let lock = Mutex()
    private let condition: Condition
    private var launchWaiters: Int64 = 0
    private var launchReleased: Bool = false
    private var enabled: Bool = false
    private var entered: Int64 = 0
    private var completed: Int64 = 0
    private var released: Bool = false

    public init() {
        synchronized(this.lock) { this.condition = this.lock.condition() }
    }
    public func waitForLaunch(): Unit {
        synchronized(this.lock) {
            this.launchWaiters++
            this.condition.notifyAll()
            let _ = this.condition.waitUntil({=> this.launchReleased}, timeout: Duration.second * 2)
        }
    }
    public func waitForLaunchWaiters(expected: Int64): Bool {
        synchronized(this.lock) {
            let _ = this.condition.waitUntil({=> this.launchWaiters == expected}, timeout: Duration.second)
            this.launchWaiters == expected
        }
    }
    public func releaseLaunch(): Unit {
        synchronized(this.lock) {
            this.launchReleased = true
            this.condition.notifyAll()
        }
    }
    public func enable(): Unit { synchronized(this.lock) { this.enabled = true } }
    public func blockIfEnabled(): Unit {
        let shouldBlock = synchronized(this.lock) {
            if (!this.enabled) { false } else {
                this.entered++
                this.condition.notifyAll()
                true
            }
        }
        while (shouldBlock && synchronized(this.lock) { !this.released }) {
            try { sleep(Duration.millisecond) } catch (_: Exception) { () }
        }
    }
    public func enteredCount(): Int64 { synchronized(this.lock) { this.entered } }
    public func waitEnteredAtLeast(expected: Int64): Bool {
        synchronized(this.lock) {
            let _ = this.condition.waitUntil({=> this.entered >= expected}, timeout: Duration.second * 5)
            this.entered >= expected
        }
    }
    public func markCompleted(): Unit { synchronized(this.lock) { this.completed++ } }
    public func completedCount(): Int64 { synchronized(this.lock) { this.completed } }
    public func release(): Unit { synchronized(this.lock) { this.released = true } }
}

private class GcmWebhookStopBoundaryControl {
    private let lock = Mutex()
    private let condition: Condition
    private var entered: Bool = false
    private var released: Bool = false
    private var workerSettled: Bool = false
    private var stopWaitEntered: Bool = false
    private var elapsedMs: Int64 = 0

    public init() {
        synchronized(this.lock) { this.condition = this.lock.condition() }
    }
    public func blockWorker(): Unit {
        synchronized(this.lock) {
            this.entered = true
            this.condition.notifyAll()
            let _ = this.condition.waitUntil({=> this.released}, timeout: Duration.second * 2)
        }
    }
    public func waitEntered(): Bool {
        synchronized(this.lock) {
            let _ = this.condition.waitUntil({=> this.entered}, timeout: Duration.second)
            this.entered
        }
    }
    public func markStopWaitEntered(): Unit {
        synchronized(this.lock) {
            this.stopWaitEntered = true
            this.condition.notifyAll()
        }
    }
    public func waitStopWaitEntered(): Bool {
        synchronized(this.lock) {
            let _ = this.condition.waitUntil({=> this.stopWaitEntered}, timeout: Duration.second)
            this.stopWaitEntered
        }
    }
    public func advanceAndRelease(elapsedMs: Int64): Unit {
        synchronized(this.lock) {
            this.elapsedMs = elapsedMs
            this.released = true
            this.condition.notifyAll()
        }
    }
    public func currentElapsedMs(): Int64 { synchronized(this.lock) { this.elapsedMs } }
    public func markWorkerSettled(): Unit {
        synchronized(this.lock) {
            this.workerSettled = true
            this.condition.notifyAll()
        }
    }
    public func waitWorkerSettled(): Bool {
        synchronized(this.lock) {
            let _ = this.condition.waitUntil({=> this.workerSettled}, timeout: Duration.second)
            this.workerSettled
        }
    }
    public func release(): Unit {
        synchronized(this.lock) {
            this.released = true
            this.condition.notifyAll()
        }
    }
}

private func gcmWebhookWaitUntil(predicate: () -> Bool, timeoutMs!: Int64 = 1000): Bool {
    let deadline = MonoTime.now() + Duration.millisecond * max(1, timeoutMs)
    while (!predicate() && MonoTime.now() < deadline) { sleep(Duration.millisecond * 2) }
    predicate()
}

private func gcmWebhookTemporaryPort(): Int64 {
    for (_ in 0..8) {
        try (socket = TcpServerSocket(bindAt: 0u16)) {
            socket.bind()
            let port = Int64((socket.localAddress as IPSocketAddress)?.port ?? 0u16)
            if (port > 0 && port != 18080) { return port }
        }
    }
    0
}

private func gcmWebhookCanBindPort(port: Int64): Bool {
    var bound = false
    try (socket = TcpServerSocket(bindAt: UInt16(port))) {
        socket.bind()
        bound = true
    } catch (_: Exception) {
        bound = false
    }
    bound
}

@Test
public class GitCodeWebhookETest {
    private func tempDir(name: String): Path {
        let dir = Path("/tmp").join("${name}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(dir, recursive: true)
        dir
    }

    private func writeConfig(dir: Path, text: String): String {
        let path = dir.join("gcm.json")
        File.writeTo(path, text.toArray())
        path.toString()
    }

    private func s1B1RequestClassification(port: Int64, i: Int64): String {
        try {
            let isHealth = i % 2 == 0
            let response = if (isHealth) {
                NativeHttpSender(timeoutSeconds: 10).send(
                    HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 10000))
            } else {
                NativeHttpSender(timeoutSeconds: 10).send(
                    HttpRequestSpec(
                        "POST",
                        "http://127.0.0.1:${port}/webhooks/gitcode/main",
                        headers: [
                            ("Content-Type", "application/json"),
                            ("X-GitCode-Token", "token-secret"),
                            ("X-GitCode-Event", "Merge Request Hook"),
                            ("X-GitCode-Delivery", "s1-b1-${i}")
                        ],
                        body: mrPayload(),
                        timeoutMs: 10000
                    )
                )
            }
            if (response.statusCode == 598 || response.statusCode == 599) {
                "transport_error"
            } else if (isHealth && response.statusCode == 200) {
                "health_ok"
            } else if (!isHealth && response.statusCode == 202) {
                "webhook_ok"
            } else if (!isHealth && response.statusCode == 503) {
                "webhook_unavailable"
            } else if (isHealth) {
                "health_contract_error"
            } else {
                "webhook_contract_error"
            }
        } catch (_: Exception) {
            "transport_error"
        }
    }

    private func enabledConfig(queueDir: String): MonitorConfig {
        let config = defaultConfig()
        config.statePath = Path(queueDir).parent.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: 18080,
            publicBaseUrl: "https://gcm.example.com",
            maxBodyBytes: 4096,
            queueDir: queueDir,
            endpoints: [
                WebhookEndpointConfig(
                    "main",
                    "/webhooks/gitcode/main",
                    token: "token-secret",
                    signatureSecret: "",
                    allowedEvents: ["Merge Request Hook", "Issue Hook", "Note Hook"],
                    enabled: true
                )
            ]
        )
        config
    }

    private func completeAcceptedFrameThroughHostAck(
        config: MonitorConfig,
        runtime: RuntimeContainer,
        state: MonitorState,
        queue: WebhookQueue,
        line: String
    ): Unit {
        let decoded = decodeServiceFrame(line)
        @Expect(decoded.ok, true)
        @Expect(decoded.frame.frameType, "event")
        @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
        let payload = JsonValue.fromStr(decoded.frame.payload).asObject()
        let deliveryId = firstJsonString(payload, ["deliveryId"])
        let eventId = firstJsonString(payload, ["eventId"])
        let attemptToken = firstJsonString(payload, ["attemptToken"])
        @Expect(deliveryId.isEmpty(), false)
        @Expect(eventId.isEmpty(), false)
        @Expect(attemptToken.isEmpty(), false)
        @Expect(decoded.frame.correlationId, attemptToken)
        @Expect(queue.findStatus(deliveryId), "awaiting-host")

        let jobs = GcmScanJobStore(maxConcurrent: 1)
        let admission = ServiceFrame(
            "response",
            "test-admission-${attemptToken}",
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: attemptToken,
            payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "admission", "accepted"))
        )
        let admitted = handleGcmPluginInputLineWithJobs(
            encodeServiceFrame(admission).trimAscii(),
            config,
            runtime,
            state,
            jobs,
            webhookQueue: Some<WebhookQueue>(queue)
        )
        @Expect(admitted.ok, true)
        @Expect(admitted.frame.frameType, "")
        @Expect(queue.loadDelivery(deliveryId).getOrThrow().admissionState, "admitted")

        let completion = ServiceFrame(
            "request",
            "test-completion-${attemptToken}",
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: "confirm-${attemptToken}",
            payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "completion", "completed"))
        )
        let completed = handleGcmPluginInputLineWithJobs(
            encodeServiceFrame(completion).trimAscii(),
            config,
            runtime,
            state,
            jobs,
            webhookQueue: Some<WebhookQueue>(queue)
        )
        @Expect(completed.ok, true)
        @Expect(completed.frame.frameType, "response")
        @Expect(completed.frame.correlationId, "confirm-${attemptToken}")
        let confirmation = JsonValue.fromStr(completed.frame.payload).asObject()
        @Expect(firstJsonString(confirmation, ["status"]), "host_completed")
        @Expect(firstJsonString(confirmation, ["deliveryId"]), deliveryId)
        @Expect(firstJsonString(confirmation, ["eventId"]), eventId)
        @Expect(firstJsonString(confirmation, ["attemptToken"]), attemptToken)
        @Expect(queue.findStatus(deliveryId), "processed")
    }

    private func queueAwaitingHostDelivery(
        queue: WebhookQueue,
        deliveryId: String,
        eventId: String,
        attemptToken: String,
        receivedAtMs!: Int64 = 1000,
        admitted!: Bool = false
    ): Unit {
        @Expect(queue.enqueue(
            GitCodeWebhookDelivery(deliveryId, "main", "Merge Request Hook", receivedAtMs, "payload-${deliveryId}", "", "pending", 0, "", 0, "ip-hash"),
            mrPayload().toArray()
        ).ok, true)
        let claimed = queue.claim(receivedAtMs, 1)
        @Expect(claimed.size, 1)
        @Expect(claimed[0].deliveryId, deliveryId)
        let frame = ServiceFrame(
            "event",
            attemptToken,
            GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent",
            capabilityId: "gitcode.event.accepted",
            correlationId: attemptToken,
            payload: "{\"deliveryId\":\"${deliveryId}\",\"eventId\":\"${eventId}\",\"attemptToken\":\"${attemptToken}\"}"
        )
        @Expect(queue.markAwaitingHost(deliveryId, eventId, attemptToken, encodeServiceFrame(frame)).ok, true)
        if (admitted) { @Expect(queue.markHostAdmitted(deliveryId, eventId, attemptToken).ok, true) }
    }

    private func mrPayload(): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"cangjie/compiler\"}," +
            "\"object_attributes\":{\"iid\":71,\"action\":\"open\",\"title\":\"Fix parser\",\"description\":\"please review\",\"url\":\"https://gitcode.com/cangjie/compiler/pulls/71\"}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func s5LifecyclePayload(number: Int64, tag: String): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"cangjie/compiler\"}," +
            "\"object_attributes\":{\"iid\":${number},\"action\":\"open\",\"title\":\"S5 中文🙂 ${tag}\",\"description\":\"cycle ${tag}\",\"url\":\"https://gitcode.com/cangjie/compiler/pulls/${number}\"}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func runS5LifecycleGeneration(
        cycleDir: Path,
        port: Int64,
        round: Int64,
        generation: String,
        previousGeneration!: String = ""
    ): Unit {
        let config = enabledConfig(cycleDir.join("queue").toString())
        config.statePath = cycleDir.join("state.json").toString()
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            publicBaseUrl: config.webhook.publicBaseUrl,
            maxBodyBytes: config.webhook.maxBodyBytes,
            queueDir: config.webhook.queueDir,
            endpoints: config.webhook.endpoints,
            processor: config.webhook.processor
        )
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = runtime.store.load()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let listener = WebhookHttpServerRuntime(config, queue)
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue, idleSleepMs: 1)
        let leasePath = cycleDir.join("lease.json").toString()
        let sessionId = "s5-round-${round}-${generation}"
        let pid = getProcessId()
        let lease = GcmPluginLease(
            GCM_SERVICE_PLUGIN_ID,
            sessionId,
            pid,
            202,
            "127.0.0.1",
            port,
            1000 + round,
            1000 + round,
            "running",
            ""
        )
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease, intervalMs: 5)
        let instance = GcmPluginRuntimeInstance(
            runtime,
            state,
            Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat),
            processor,
            listener
        )
        var shutdownCompleted = false
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            heartbeat.start()
            processor.start(eventWriter: Some<GcmPluginStdioWriter>(writer))
            @Expect(listener.start().ok, true)
            @Expect(gcmWebhookWaitUntil({ =>
                try {
                    CurlHttpSender().send(
                        HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 300)
                    ).statusCode == 200
                } catch (_: Exception) {
                    false
                }
            }), true)

            for (_ in 0..4) {
                let health = CurlHttpSender().send(
                    HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 500)
                )
                @Expect(health.statusCode, 200)
                @Expect(health.body.trimAscii(), "ok")
            }
            let processedBaseline = queue.countByStatus("processed")
            for (item in 0..4) {
                let number = 10000 + round * 16 + (if (generation == "a") { 0 } else { 8 }) + item
                let tag = "${sessionId}-event-${item}"
                let response = CurlHttpSender().send(HttpRequestSpec(
                    "POST",
                    "http://127.0.0.1:${port}/webhooks/gitcode/main",
                    headers: [
                        ("Content-Type", "application/json"),
                        ("X-GitCode-Token", "token-secret"),
                        ("X-GitCode-Event", "Merge Request Hook"),
                        ("X-GitCode-Delivery", tag)
                    ],
                    body: this.s5LifecyclePayload(number, tag),
                    timeoutMs: 500
                ))
                @Expect(response.statusCode, 202)
            }
            // Complete each received event before requesting more from the bounded host window.
            for (item in 0..4) {
                @Expect(gcmWebhookWaitUntil({ => sink.snapshot().size > item }, timeoutMs: 2000), true)
                let emittedLines = sink.snapshot()
                @Expect(emittedLines.size <= item + 2, true)
                let line = emittedLines[item]
                let decoded = decodeServiceFrame(line)
                @Expect(decoded.ok, true)
                @Expect(decoded.frame.frameType, "event")
                @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
                @Expect(decoded.frame.payload.contains(sessionId), true)
                @Expect(decoded.frame.payload.contains("中文🙂"), true)
                @Expect(line.contains("token-secret"), false)
                @Expect(line.contains(cycleDir.toString()), false)
                if (!previousGeneration.isEmpty()) {
                    @Expect(decoded.frame.payload.contains(previousGeneration), false)
                }
                this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, line)
            }
            @Expect(sink.snapshot().size, 4)
            for (item in 0..4) {
                let number = 10000 + round * 16 + (if (generation == "a") { 0 } else { 8 }) + item
                @Expect(state.hasSeen("gitcode:cangjie/compiler:pr:${number}"), true)
            }
            @Expect(queue.countByStatus("processed"), processedBaseline + 4)
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(queue.countByStatus("pending"), 0)
            for (item in 0..4) {
                let deliveryId = "${sessionId}-event-${item}"
                @Expect(queue.findStatus(deliveryId), "processed")
            }
            let runningLease = readGcmPluginLease(leasePath)
            @Expect(runningLease.ok, true)
            @Expect(runningLease.lease.sessionId, sessionId)
            @Expect(runningLease.lease.pid, pid)
            @Expect(runningLease.lease.port, port)
            @Expect(runningLease.lease.state, "running")

            let stopped = shutdownGcmPluginRuntime(
                instance,
                reason: "s5_cycle_${round}_${generation}",
                timeoutMs: 2000
            )
            @Expect(stopped.ok, true)
            @Expect(stopped.status, "stopped")
            @Expect(stopped.portReleased, true)
            let finalLines = sink.snapshot()
            @Expect(finalLines.size, 4)
            let finalDeliveryIds = HashSet<String>()
            let finalAttemptTokens = HashSet<String>()
            for (line in finalLines) {
                let decoded = decodeServiceFrame(line)
                @Expect(decoded.ok, true)
                let payload = JsonValue.fromStr(decoded.frame.payload).asObject()
                let deliveryId = firstJsonString(payload, ["deliveryId"])
                let attemptToken = firstJsonString(payload, ["attemptToken"])
                @Expect(finalDeliveryIds.contains(deliveryId), false)
                @Expect(finalAttemptTokens.contains(attemptToken), false)
                @Expect(decoded.frame.correlationId, attemptToken)
                finalDeliveryIds.add(deliveryId)
                finalAttemptTokens.add(attemptToken)
            }
            @Expect(finalDeliveryIds.size, 4)
            @Expect(finalAttemptTokens.size, 4)
            for (item in 0..4) {
                @Expect(finalDeliveryIds.contains("${sessionId}-event-${item}"), true)
            }
            shutdownCompleted = true
            let stoppedLease = readGcmPluginLease(leasePath)
            @Expect(stoppedLease.ok, true)
            @Expect(stoppedLease.lease.sessionId, sessionId)
            @Expect(stoppedLease.lease.pid, pid)
            @Expect(stoppedLease.lease.port, port)
            @Expect(stoppedLease.lease.state, "stopped")
            @Expect(listener.snapshot().activeRequestCount, 0)
            @Expect(gcmWebhookCanBindPort(port), true)
        } finally {
            if (!shutdownCompleted) {
                let _ = shutdownGcmPluginRuntime(
                    instance,
                    reason: "s5_cycle_finally_${round}_${generation}",
                    timeoutMs: 2000
                )
            }
            let _ = heartbeat.stop(timeoutMs: 500)
            let _ = processor.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
        }
    }

    private func mrMergePayload(action!: String = "merge", state!: String = "merged", repo!: String = "Cangjie/cangjie_tools", prNumber!: String = "9", includeMergeSha!: Bool = true, includeChangedFiles!: Bool = true): String {
        let mergeSha = if (includeMergeSha) { ",\"merge_commit_sha\":\"abc123def\"" } else { "" }
        let files = if (includeChangedFiles) { ",\"changedFiles\":[\"src/main.cj\",\"repo_list.md\"]" } else { "" }
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"${repo}\"}," +
            "\"object_attributes\":{\"iid\":${prNumber},\"action\":\"${action}\",\"state\":\"${state}\",\"source_branch\":\"feature/ckb\",\"target_branch\":\"main\",\"target_ref\":\"refs/heads/main\",\"title\":\"Merge CKB docs\",\"description\":\"ready\",\"url\":\"https://gitcode.com/${repo}/pulls/${prNumber}\"${mergeSha}${files}}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func mrMergePayloadMissingRepo(): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"object_attributes\":{\"iid\":9,\"action\":\"merge\",\"state\":\"merged\",\"target_branch\":\"main\"}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func mrMergePayloadMissingNumber(): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/cangjie_tools\"}," +
            "\"object_attributes\":{\"action\":\"merge\",\"state\":\"merged\",\"target_branch\":\"main\"}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func issuePayload(): String {
        "{" +
            "\"object_kind\":\"issue\"," +
            "\"project\":{\"path_with_namespace\":\"cangjie/compiler\"}," +
            "\"object_attributes\":{\"iid\":72,\"action\":\"open\",\"title\":\"Fix docs\",\"description\":\"please document\",\"url\":\"https://gitcode.com/cangjie/compiler/issues/72\"}," +
            "\"user\":{\"name\":\"alice\",\"username\":\"alice\"}" +
        "}"
    }

    private func notePayload(noteableType: String): String {
        "{" +
            "\"object_kind\":\"note\"," +
            "\"project\":{\"path_with_namespace\":\"cangjie/compiler\"}," +
            "\"merge_request\":{\"iid\":71,\"title\":\"Fix parser\",\"url\":\"https://gitcode.com/cangjie/compiler/pulls/71\"}," +
            "\"object_attributes\":{\"id\":9001,\"note\":\"Looks good token=secret /Users/alice/.metis\",\"noteable_type\":\"${noteableType}\",\"url\":\"https://gitcode.com/cangjie/compiler/pulls/71#note_9001\"}," +
            "\"user\":{\"name\":\"bob\"}" +
        "}"
    }

    private func fixtureLine(name: String): String {
        let candidates = [
            "test/fixtures/service_plugin/gcm_webhook/${name}",
            "../test/fixtures/service_plugin/gcm_webhook/${name}",
            "fixtures/service_plugin/gcm_webhook/${name}"
        ]
        for (path in candidates) {
            if (exists(Path(path))) {
                return String.fromUtf8(File.readFrom(Path(path))).trimAscii()
            }
        }
        ""
    }

    private func payloadHasField(payload: String, field: String): Bool {
        let root = JsonValue.fromStr(payload).asObject()
        match (root.get(field)) {
            case Some(_) => true
            case None => false
        }
    }

    private func payloadString(payload: String, field: String): String {
        let root = JsonValue.fromStr(payload).asObject()
        firstJsonString(root, [field])
    }

    private func stateFileSize(path: String): Int64 {
        if (!exists(Path(path))) { return 0 }
        File.readFrom(Path(path)).size
    }

    private func readProjectFile(path: String): String {
        let candidates = [path, "../${path}"]
        for (candidate in candidates) {
            if (exists(Path(candidate))) {
                return String.fromUtf8(File.readFrom(Path(candidate))).trimAscii()
            }
        }
        ""
    }

    @TestCase
    public func configParsesTopLevelAndGitCodeWebhookWithoutLeakingSecrets(): Unit {
        let dir = tempDir("gcm-webhook-config")
        let queueDir = dir.join("queue").toString()
        let configPath = writeConfig(dir, "{" +
            "\"monitor\":{\"statePath\":\"${dir.join("state.json").toString()}\"}," +
                "\"gitcode\":{\"token\":\"gitcode-secret\",\"webhook\":{\"enabled\":true,\"bindHost\":\"0.0.0.0\",\"port\":18081,\"publicBaseUrl\":\"https://gcm.example.com/\",\"queueDir\":\"${queueDir}\",\"maxBodyBytes\":2048,\"endpoints\":[{\"id\":\"main\",\"path\":\"/webhooks/gitcode/main\",\"token\":\"receiver-token\",\"signatureSecret\":\"signature-secret\",\"allowedEvents\":[\"Merge Request Hook\",\"Issue Hook\"]}]}}" +
                "}")
        let config = loadConfig(path: configPath)
        @Expect(config.webhook.enabled, true)
        @Expect(config.webhook.port, 18081)
        @Expect(config.webhook.endpoints.size, 1)
        @Expect(config.webhook.endpoints[0].allowedEvents.size, 2)
        @Expect(validateWebhookReceiverConfig(config.webhook).ok, true)
        let summary = configSummary(config)
        @Expect(summary.contains("webhook=enabled"), true)
        @Expect(summary.contains("receiver-token"), false)
        @Expect(summary.contains("signature-secret"), false)
        @Expect(summary.contains("gitcode-secret"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func receiverValidatesRequestAuthAndFastAcksAfterQueueEnqueue(): Unit {
        let dir = tempDir("gcm-webhook-receiver")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let ok = handleGitCodeWebhookRequest(
            config,
            WebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook"), ("X-GitCode-Delivery", "delivery/../71")],
                mrPayload().toArray(),
                "203.0.113.1"
            ),
            queue
        )
        @Expect(ok.statusCode, 202)
        @Expect(ok.body.contains("accepted"), true)
        @Expect(queue.countByStatus("pending"), 1)
        @Expect(queue.countByStatus("processing"), 0)

        let badToken = handleGitCodeWebhookRequest(
            config,
            WebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "wrong"), ("X-GitCode-Event", "Merge Request Hook")],
                mrPayload().toArray(),
                "203.0.113.2"
            ),
            queue
        )
        @Expect(badToken.statusCode, 401)
        @Expect(queue.countByStatus("pending"), 1)

        let tooLarge = handleGitCodeWebhookRequest(
            config,
            WebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook")],
                Array<Byte>(4097, repeat: 120),
                "203.0.113.3"
            ),
            queue
        )
        @Expect(tooLarge.statusCode, 413)
        @Expect(tooLarge.body.contains("{\""), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func httpServerRequestConversionAndHandlerKeepReceiverSemantics(): Unit {
        let dir = tempDir("gcm-webhook-http-server")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let converted = convertWebhookHttpRequest(
            "POST",
            "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook"), ("X-GitCode-Delivery", "delivery-http-1")],
            mrPayload().toArray(),
            "198.51.100.11"
        )
        @Expect(converted.method, "POST")
        @Expect(converted.path, "/webhooks/gitcode/main")
        @Expect(webhookHeader(converted.headers, ["Content-Type"]), "application/json")
        @Expect(String.fromUtf8(converted.body).contains("\"merge_request\""), true)
        @Expect(converted.remoteAddr, "198.51.100.11")

        let ok = handleWebhookHttpServerRequest(config, queue, converted)
        @Expect(ok.statusCode, 202)
        @Expect(queue.countByStatus("pending"), 1)
        let duplicate = handleWebhookHttpServerRequest(config, queue, converted)
        @Expect(duplicate.statusCode, 202)
        @Expect(duplicate.body.contains("duplicate accepted"), true)
        @Expect(queue.countByStatus("pending"), 1)

        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("GET", "/webhooks/gitcode/main", converted.headers, Array<Byte>(), "198.51.100.12")).statusCode, 405)
        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/wrong", converted.headers, mrPayload().toArray(), "198.51.100.13")).statusCode, 404)
        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", [("Content-Type", "application/json"), ("X-GitCode-Token", "wrong"), ("X-GitCode-Event", "Merge Request Hook")], mrPayload().toArray(), "198.51.100.14")).statusCode, 401)
        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", [("Content-Type", "text/plain"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook")], mrPayload().toArray(), "198.51.100.15")).statusCode, 415)
        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook")], "{".toArray(), "198.51.100.16")).statusCode, 400)
        @Expect(handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook")], Array<Byte>(4097, repeat: 120), "198.51.100.17")).statusCode, 413)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Neg01OversizedWebhookBodyReturnsPayloadTooLargeWithoutQueueMutation(): Unit {
        let dir = tempDir("gcm-webhook-p1-oversized")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let beforePending = queue.countByStatus("pending")

        let response = handleWebhookHttpServerRequest(
            config,
            queue,
            convertWebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook"), ("Content-Length", "4097")],
                Array<Byte>(4097, repeat: 120),
                "198.51.100.18"
            )
        )

        @Expect(response.statusCode, 413)
        @Expect(response.body, "payload_too_large")
        @Expect(queue.countByStatus("pending"), beforePending)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Neg02MalformedAndEmptyWebhookBodiesReturnExplicitBadRequestWithoutQueueMutation(): Unit {
        let dir = tempDir("gcm-webhook-p1-malformed")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let headers = [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook")]

        let malformed = handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", headers, "{".toArray(), "198.51.100.19"))
        let empty = handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", headers, Array<Byte>(), "198.51.100.20"))
        let binary = handleWebhookHttpServerRequest(config, queue, convertWebhookHttpRequest("POST", "/webhooks/gitcode/main", headers, Array<Byte>(2, repeat: 255), "198.51.100.21"))

        @Expect(malformed.statusCode, 400)
        @Expect(malformed.body, "malformed_json")
        @Expect(empty.statusCode, 400)
        @Expect(empty.body, "empty_body")
        @Expect(binary.statusCode, 400)
        @Expect(binary.body, "payload is not utf8 json")
        @Expect(queue.countByStatus("pending"), 0)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(queue.countByStatus("dead-letter"), 0)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func queueClaimsRetriesDeadLettersReplaysAndCancelsSafely(): Unit {
        let dir = tempDir("gcm-webhook-queue")
        let queue = WebhookQueue(dir.join("queue").toString())
        let delivery = GitCodeWebhookDelivery("delivery/../A", "main", "Issue Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash")
        @Expect(queue.enqueue(delivery, "{\"ok\":true}".toArray()).status, "enqueued")
        @Expect(queue.enqueue(delivery, "{\"ok\":false}".toArray()).status, "already_exists")
        let claimed = queue.claim(2000, 1)
        @Expect(claimed.size, 1)
        @Expect(claimed[0].deliveryId, "delivery/../A")
        @Expect(exists(Path(queue.statusPath("pending", delivery.deliveryId))), false)
        @Expect(queue.markRetry(claimed[0].deliveryId, "metis_unavailable", 3000).status, "retry_scheduled")
        @Expect(queue.countByStatus("pending"), 1)
        let claimedAgain = queue.claim(4000, 1)
        @Expect(queue.markDeadLetter(claimedAgain[0].deliveryId, "missing_repo").status, "dead_lettered")
        @Expect(queue.countByStatus("dead-letter"), 1)
        @Expect(replayWebhookDelivery(queue, claimedAgain[0].deliveryId).status, "replay_accepted")
        @Expect(queue.countByStatus("pending"), 1)
        let pending = queue.claim(5000, 1)
        @Expect(cancelWebhookDelivery(queue, pending[0].deliveryId).status, "cancelled")
        @Expect(queue.countByStatus("cancelled"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s5N1ConcurrentEnqueueAndClaimAreExactlyOnce(): Unit {
        let dir = tempDir("gcm-s5-queue-enqueue-claim")
        let queue = WebhookQueue(dir.join("queue").toString())
        let barrier = GcmWebhookRaceBarrier(33)
        let producers = ArrayList<Future<WebhookQueueResult>>()
        var claimer = None<Future<Array<String>>>
        var completed = false
        try {
            for (item in 0..32) {
                producers.add(spawn {
                    barrier.await()
                    queue.enqueue(
                        GitCodeWebhookDelivery(
                            "s5-race-${item}",
                            "main",
                            "Merge Request Hook",
                            1000 + item,
                            "payload-${item}",
                            "",
                            "pending",
                            0,
                            "",
                            0,
                            "ip-hash"
                        ),
                        "{\"tag\":\"s5-race-${item}-中文🙂\"}".toArray()
                    )
                })
            }
            claimer = Some(spawn {
                barrier.await()
                let claimedIds = ArrayList<String>()
                let deadline = MonoTime.now() + Duration.second * 3
                while (claimedIds.size < 32 && MonoTime.now() < deadline) {
                    let claimed = queue.claim(DateTime.now().toUnixTimeStamp().toMilliseconds(), 32)
                    for (delivery in claimed) {
                        let transitioned = queue.markProcessed(delivery.deliveryId, "event-${delivery.deliveryId}")
                        if (!transitioned.ok) { throw Exception("queue mark processed failed") }
                        claimedIds.add(delivery.deliveryId)
                    }
                    if (claimed.size == 0) { sleep(Duration.millisecond) }
                }
                if (claimedIds.size != 32) { throw Exception("queue claim deadline exceeded") }
                claimedIds.toArray()
            })

            for (producer in producers) {
                let result = producer.get(Duration.second * 4)
                @Expect(result.ok, true)
                @Expect(result.status, "enqueued")
            }
            let claimedIds = match (claimer) {
                case Some(value) => value.get(Duration.second * 4)
                case None => throw Exception("queue claimer was not started")
            }
            let counts = HashMap<String, Int64>()
            for (deliveryId in claimedIds) {
                let previous = match (counts.get(deliveryId)) {
                    case Some(value) => value
                    case None => 0
                }
                counts[deliveryId] = previous + 1
            }
            @Expect(counts.size, 32)
            for (item in 0..32) {
                let deliveryId = "s5-race-${item}"
                @Expect(counts.get(deliveryId) ?? 0, 1)
                @Expect(queue.findStatus(deliveryId), "processed")
            }
            @Expect(queue.countByStatus("pending"), 0)
            @Expect(queue.countByStatus("processing"), 0)
            @Expect(queue.countByStatus("processed"), 32)
            completed = true
        } finally {
            barrier.release()
            if (!completed) {
                for (producer in producers) {
                    try { let _ = producer.get(Duration.second * 4) } catch (_: Exception) { () }
                }
                match (claimer) {
                    case Some(value) => try { let _ = value.get(Duration.second * 4) } catch (_: Exception) { () }
                    case None => ()
                }
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func parserNormalizesSupportedPayloadsAndRedactsDiagnostics(): Unit {
        let mr = parseGitCodeWebhookPayload("Merge Request Hook", mrPayload())
        @Expect(mr.ok, true)
        @Expect(mr.event.id, "gitcode:cangjie/compiler:pr:71")
        @Expect(mr.event.itemKind, "pr")
        @Expect(mr.repositoryChanged.isNone(), true)
        let note = parseGitCodeWebhookPayload("Note Hook", notePayload("MergeRequest"))
        @Expect(note.ok, true)
        @Expect(note.event.id, "gitcode:cangjie/compiler:pr:71:comment:9001")
        @Expect(note.event.content.contains("token=secret"), false)
        @Expect(note.event.content.contains("/Users/"), false)
        let ignored = parseGitCodeWebhookPayload("Note Hook", notePayload("Commit"))
        @Expect(ignored.ignored, true)
        @Expect(ignored.ignoreReason, "unsupported_noteable_type")
        let missing = parseGitCodeWebhookPayload("Issue Hook", "{\"object_attributes\":{\"action\":\"open\"}}")
        @Expect(missing.ok, false)
        @Expect(missing.errorKind, "missing_repo")
        @Expect(missing.diagnostic.contains("{\"object_attributes\""), false)
    }

    @TestCase
    public func gcm1Ut001MergeWebhookParsesRepositoryChangedInsteadOfNonReplyAction(): Unit {
        // GCM1-UT-001
        let parsed = parseGitCodeWebhookPayload("Merge Request Hook", mrMergePayload(action: "merge", state: "merged"))
        @Expect(parsed.ok, true)
        @Expect(parsed.ignored, false)
        @Expect(parsed.ignoreReason, "")
        @Expect(parsed.repositoryChanged.isSome(), true)
        match (parsed.repositoryChanged) {
            case Some(event) =>
                @Expect(event.contractVersion, GITCODE_REPOSITORY_CHANGED_CONTRACT_VERSION)
                @Expect(event.repo, "Cangjie/cangjie_tools")
                @Expect(event.prNumber, "9")
                @Expect(event.reason, "pr_merged")
                @Expect(event.changedFilesUnavailable, false)
            case None => @Expect(true, false)
        }
    }

    @TestCase
    public func gcm1Ut002OpenOrUpdatePrStillUsesOrdinaryReviewEvent(): Unit {
        // GCM1-UT-002
        let parsed = parseGitCodeWebhookPayload("Merge Request Hook", mrMergePayload(action: "update", state: "opened"))
        @Expect(parsed.ok, true)
        @Expect(parsed.repositoryChanged.isNone(), true)
        @Expect(parsed.event.id, "gitcode:cangjie/cangjie_tools:pr:9")
        @Expect(parsed.event.itemKind, "pr")
    }

    @TestCase
    public func gcm1Bnd001MergePayloadMissingShaOrFilesMarksChangedFilesUnavailable(): Unit {
        // GCM1-BND-001
        let parsed = parseGitCodeWebhookPayload("Merge Request Hook", mrMergePayload(includeMergeSha: false, includeChangedFiles: false))
        @Expect(parsed.ok, true)
        match (parsed.repositoryChanged) {
            case Some(event) =>
                @Expect(event.mergeCommitSha, "")
                @Expect(event.changedFiles.size, 0)
                @Expect(event.changedFilesUnavailable, true)
            case None => @Expect(true, false)
        }
    }

    @TestCase
    public func gcm1Bnd002OrdinaryNoteTextDoesNotBecomeRepositoryChanged(): Unit {
        // GCM1-BND-002
        let parsed = parseGitCodeWebhookPayload("Note Hook", notePayload("MergeRequest").replace("Looks good token=secret /Users/alice/.metis", "合入了 pull request 9"))
        @Expect(parsed.ok, true)
        @Expect(parsed.repositoryChanged.isNone(), true)
        @Expect(parsed.event.itemKind, "pr")
        @Expect(parsed.event.content.contains("pull request"), true)
    }

    @TestCase
    public func gcm1Neg001MergePayloadMissingRepoOrPrNumberDeadLettersWithoutCkbSend(): Unit {
        // GCM1-NEG-001
        let missingRepo = parseGitCodeWebhookPayload("Merge Request Hook", mrMergePayloadMissingRepo())
        @Expect(missingRepo.ok, false)
        @Expect(missingRepo.errorKind, "missing_repo")
        let missingNumber = parseGitCodeWebhookPayload("Merge Request Hook", mrMergePayloadMissingNumber())
        @Expect(missingNumber.ok, false)
        @Expect(missingNumber.errorKind, "missing_item_id")
    }

    @TestCase
    public func processorReusesRuntimeEventPathWithoutBaselineSeed(): Unit {
        let dir = tempDir("gcm-webhook-processor")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let delivery = GitCodeWebhookDelivery("d1", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash")
        @Expect(queue.enqueue(delivery, mrPayload().toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.nextResponse = HttpResponseSpec(200, body: "{\"approved\":true,\"draft\":\"thanks\"}")
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1)
        @Expect(result.processed, 1)
        @Expect(state.hasSeen("gitcode:cangjie/compiler:pr:71"), true)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcm1Bnd003DisabledCkbEventSinkDoesNotDispatchMergeToMetis(): Unit {
        // GCM1-BND-003
        let dir = tempDir("gcm1-disabled-sink")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: false)
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-disabled", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        var unicodeText = ""
        for (_ in 0..512) { unicodeText += "中文🙂" }
        state.addAudit(AuditRecord("s2-b1-unicode", status: "accepted", reason: unicodeText))
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let ckbSender = FakeHttpSender()

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer), ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.processed, 1)
        @Expect(result.retried, 0)
        @Expect(result.deadLettered, 0)
        @Expect(ckbSender.requests.size, 0)
        @Expect(sink.lines.size, 0)
        @Expect(queue.countByStatus("processed"), 1)
        @Expect(auditContains(state, "repository_changed_detected"), true)
        @Expect(auditContains(state, "ckb_event_sink", reason: "disabled"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventStatus, "disabled")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcm1Pos001ProcessWebhookBatchPostsMergedPrOnlyToCkbEventSink(): Unit {
        // GCM1-POS-001
        let dir = tempDir("gcm1-ckb-sent")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", timeoutMs: 1000, maxRequestBytes: 8192)
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-sent", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let ckbSender = FakeHttpSender()
        ckbSender.nextResponse = HttpResponseSpec(202, body: "{\"ok\":true,\"data\":{\"status\":\"accepted\",\"requestId\":\"req-1\",\"dedupeKey\":\"repo:9\"}}")

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer), ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.processed, 1)
        @Expect(result.retried, 0)
        @Expect(result.deadLettered, 0)
        @Expect(ckbSender.requests.size, 1)
        @Expect(ckbSender.requests[0].method, "POST")
        @Expect(ckbSender.requests[0].url, "http://127.0.0.1:18890/v1/events/gitcode/repository-changed")
        @Expect(ckbSender.requests[0].body.contains("\"eventType\":\"merge_request\""), true)
        @Expect(sink.lines.size, 0)
        @Expect(auditContains(state, "ckb_event_sink", reason: "sent"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventStatus, "sent")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcm1Pos002DuplicateCkbResponseMarksDeliveryProcessed(): Unit {
        // GCM1-POS-002
        let dir = tempDir("gcm1-ckb-duplicate")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-duplicate", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let ckbSender = FakeHttpSender()
        ckbSender.nextResponse = HttpResponseSpec(200, body: "{\"ok\":true,\"data\":{\"status\":\"duplicate\",\"requestId\":\"req-dup\",\"dedupeKey\":\"repo:9\"}}")

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.processed, 1)
        @Expect(queue.countByStatus("processed"), 1)
        @Expect(auditContains(state, "ckb_event_sink", reason: "duplicate"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventStatus, "duplicate")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcm1Neg002PermanentCkbFailureDeadLettersDelivery(): Unit {
        // GCM1-NEG-002
        let dir = tempDir("gcm1-ckb-permanent")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-permanent", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let ckbSender = FakeHttpSender()
        ckbSender.nextResponse = HttpResponseSpec(401, body: "{\"ok\":false,\"error\":{\"code\":\"ckb.unauthorized\"}}")

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.processed, 0)
        @Expect(result.deadLettered, 1)
        @Expect(queue.countByStatus("dead-letter"), 1)
        @Expect(auditContains(state, "ckb_event_sink", reason: "send_failed"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventStatus, "send_failed")
        @Expect(state.audit[state.audit.size - 1].ckbEventErrorCode, "ckb.unauthorized")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcm1Neg003TransientCkbFailureKeepsDeliveryRetryable(): Unit {
        // GCM1-NEG-003
        let dir = tempDir("gcm1-ckb-transient")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", retryTransient: true)
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-transient", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let ckbSender = FakeHttpSender()
        ckbSender.nextResponse = HttpResponseSpec(503, body: "{\"ok\":false,\"error\":{\"code\":\"ckb.unavailable\"}}")

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.processed, 0)
        @Expect(result.retried, 1)
        @Expect(queue.countByStatus("pending"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(auditContains(state, "ckb_event_sink", reason: "retryable_failed"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventStatus, "retryable_failed")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func processorKeepsRunningWhenCkbSinkThrowsAndRetries(): Unit {
        // T0-U2, T1-N1
        let dir = tempDir("gcm1-ckb-throws")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", retryTransient: true)
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("gcm1-throws", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let ckbSender = ThrowingWebhookCkbSender()

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer), ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.ok, true)
        @Expect(result.retried, 1)
        @Expect(result.deadLettered, 0)
        @Expect(queue.countByStatus("pending"), 1)
        @Expect(ckbSender.requests.size, 1)
        @Expect(sink.lines.size, 0)
        @Expect(auditContains(state, "ckb_event_sink", reason: "retryable_failed"), true)
        @Expect(state.audit[state.audit.size - 1].ckbEventErrorCode, "transport_exception")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ckbRetryMaxAttemptsCircuitBreakerAndProbeClose(): Unit {
        // T2-U2, T2-U3, T2-P1, T2-N1
        let dir = tempDir("gcm1-ckb-circuit")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(
            enabled: true,
            endpoint: "http://127.0.0.1:18890",
            initialRetryMs: 1000,
            maxRetryMs: 4000,
            maxAttempts: 3,
            circuitBreakAfter: 2,
            circuitOpenMs: 5000,
            probeAfterMs: 2000,
            retryTransient: true
        )
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let ckbSender = FakeHttpSender()
        ckbSender.enqueue(HttpResponseSpec(599, body: "transport_error: timeout 中文🚀"))
        ckbSender.enqueue(HttpResponseSpec(599, body: "transport_error: timeout again"))
        ckbSender.enqueue(
            HttpResponseSpec(202, body: "{\"ok\":true,\"data\":{\"status\":\"accepted\",\"requestId\":\"probe-ok\"}}"))

        @Expect(queue.enqueue(GitCodeWebhookDelivery("circuit-1", "main", "Merge Request Hook", 1000, "payload-1", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let first = processWebhookBatch(config, runtime, state, queue, nowMs: 10000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))
        @Expect(first.retried, 1)
        @Expect(state.ckbEventSinkCircuitState, "closed")
        @Expect(queue.loadDelivery("circuit-1").getOrThrow().nextAttemptAtMs, 11000)

        @Expect(queue.enqueue(GitCodeWebhookDelivery("circuit-2", "main", "Merge Request Hook", 1001, "payload-2", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload(prNumber: "10").toArray()).ok, true)
        let second = processWebhookBatch(config, runtime, state, queue, nowMs: 12000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))
        @Expect(second.retried, 1)
        @Expect(state.ckbEventSinkCircuitState, "open")
        @Expect(state.ckbEventSinkConsecutiveTransientFailures, 2)

        @Expect(queue.enqueue(GitCodeWebhookDelivery("circuit-3", "main", "Merge Request Hook", 1002, "payload-3", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload(prNumber: "11").toArray()).ok, true)
        let skipped = processWebhookBatch(config, runtime, state, queue, nowMs: 13000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))
        @Expect(skipped.retried, 1)
        @Expect(ckbSender.requests.size, 2)
        @Expect(queue.loadDelivery("circuit-3").getOrThrow().nextAttemptAtMs, 15000)
        @Expect(state.audit[state.audit.size - 1].ckbEventErrorCode, "circuit_open")

        @Expect(queue.enqueue(GitCodeWebhookDelivery("circuit-4", "main", "Merge Request Hook", 1003, "payload-4", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload(prNumber: "12").toArray()).ok, true)
        let probe = processWebhookBatch(config, runtime, state, queue, nowMs: 18000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))
        @Expect(probe.processed, 1)
        @Expect(ckbSender.requests.size, 3)
        @Expect(state.ckbEventSinkCircuitState, "closed")
        @Expect(state.ckbEventSinkConsecutiveTransientFailures, 0)

        let deadConfig = enabledConfig(dir.join("dead-queue").toString())
        deadConfig.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", maxAttempts: 2, retryTransient: true)
        let deadQueue = WebhookQueue(deadConfig.webhook.queueDir)
        @Expect(deadQueue.enqueue(GitCodeWebhookDelivery("ckb-dead", "main", "Merge Request Hook", 2000, "payload-dead", "", "pending", 1, "", 0, "ip-hash"), mrMergePayload(prNumber: "13").toArray()).ok, true)
        let deadSender = FakeHttpSender()
        deadSender.nextResponse = HttpResponseSpec(599, body: "transport_error: timeout")
        let deadResult = processWebhookBatch(deadConfig, RuntimeContainer(deadConfig), MonitorState(), deadQueue, nowMs: 20000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(deadSender))
        @Expect(deadResult.deadLettered, 1)
        @Expect(deadQueue.countByStatus("dead-letter"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func queueTransitionFailureDoesNotEscapeProcessor(): Unit {
        // T2-B1, T3-N1
        let dir = tempDir("gcm1-queue-transition-failed")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("queue-transition", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let processedDir = Path(queue.statusPath("processed", "queue-transition")).parent
        try { remove(processedDir, recursive: true) } catch (_: Exception) { () }
        File.writeTo(processedDir, "not-a-directory".toArray())
        let ckbSender = FakeHttpSender()
        ckbSender.nextResponse = HttpResponseSpec(202, body: "{\"ok\":true,\"data\":{\"status\":\"accepted\"}}")

        let result = processWebhookBatch(config, RuntimeContainer(config), MonitorState(), queue, nowMs: 2000, maxItems: 1, ckbEventSinkSender: Some<HttpSender>(ckbSender))

        @Expect(result.ok, false)
        @Expect(result.status, "queue_transition_failed")
        @Expect(result.processed, 0)

        let retryQueue = WebhookQueue(dir.join("retry-queue").toString())
        @Expect(retryQueue.enqueue(GitCodeWebhookDelivery("retry-transition", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let retryClaimed = retryQueue.claim(2000, 1)
        let pendingDir = Path(retryQueue.statusPath("pending", "retry-transition")).parent
        try { remove(pendingDir, recursive: true) } catch (_: Exception) { () }
        File.writeTo(pendingDir, "not-a-directory".toArray())
        @Expect(retryQueue.markRetry(retryClaimed[0].deliveryId, "ckb_event_sink_transient", 3000).status, "queue_transition_failed")

        let deadQueue = WebhookQueue(dir.join("dead-queue").toString())
        @Expect(deadQueue.enqueue(GitCodeWebhookDelivery("dead-transition", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrMergePayload().toArray()).ok, true)
        let deadClaimed = deadQueue.claim(2000, 1)
        let deadDir = Path(deadQueue.statusPath("dead-letter", "dead-transition")).parent
        try { remove(deadDir, recursive: true) } catch (_: Exception) { () }
        File.writeTo(deadDir, "not-a-directory".toArray())
        @Expect(deadQueue.markDeadLetter(deadClaimed[0].deliveryId, "invalid_json").status, "queue_transition_failed")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func processorLoopTickExceptionDegradesAndContinues(): Unit {
        // T3-U3
        let dir = tempDir("gcm1-processor-loop-exception")
        let badParent = dir.join("queue-parent-file")
        File.writeTo(badParent, "not-a-directory".toArray())
        let config = enabledConfig(badParent.join("queue").toString())
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let queue = WebhookQueue(config.webhook.queueDir)
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue, idleSleepMs: 1, failureSleepMs: 7)

        let ticked = loop.tick(nowMs: 2000)

        @Expect(ticked.result.ok, false)
        @Expect(ticked.result.status, "processor_loop_exception")
        @Expect(ticked.sleepMs, 7)
        @Expect(loop.snapshot().processorStatus, "degraded")
        @Expect(loop.snapshot().lastError, "processor_loop_exception")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Ut01DuplicateRuntimeEventDoesNotAdvanceStateVersionOrAudit(): Unit {
        let fixture = GcmIsolatedTestConfigFixture("p1Ut01DuplicateRuntimeEventDoesNotAdvanceStateVersionOrAudit")
        try {
            let config = fixture.config()
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let state = MonitorState()
            let event = GitCodeEvent("gitcode:cangjie/compiler:pr:71", "cangjie", "compiler", "pr", "71", "alice", "", "https://gitcode.com/cangjie/compiler/pulls/71", "Fix parser")
            state.markSeen(event.id)
            let versionBefore = state.version()
            let auditCountBefore = state.audit.size

            let result = processRuntimeEvent(config, state, event, baselineMode: false)

            @Expect(result.duplicateEvents, 1)
            @Expect(state.version(), versionBefore)
            @Expect(state.audit.size, auditCountBefore)
        } finally { fixture.cleanup() }
    }

    @TestCase
    public func p0Ut03DuplicateWebhookDoesNotForceFullStateSaveEveryTime(): Unit {
        let dir = tempDir("gcm-webhook-p0-duplicate-save")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        @Expect(queue.enqueue(GitCodeWebhookDelivery("dup-first", "main", "Merge Request Hook", 1000, "payload-1", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        let first = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1)
        @Expect(first.stateSaved, true)
        @Expect(first.stateSaveStatus, "saved")
        let versionBeforeDuplicate = state.version()
        @Expect(queue.enqueue(GitCodeWebhookDelivery("dup-second", "main", "Merge Request Hook", 3000, "payload-2", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)

        let second = processWebhookBatch(config, runtime, state, queue, nowMs: 4000, maxItems: 1)

        @Expect(second.duplicates, 1)
        @Expect(second.stateSaved, false)
        @Expect(second.stateSaveSkipped, true)
        @Expect(second.stateSaveStatus, "skipped_duplicate_only")
        @Expect(state.version(), versionBeforeDuplicate)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Ut02DuplicateOnlyBatchSkipsStateSaveAndKeepsStateFileStable(): Unit {
        let dir = tempDir("gcm-webhook-p1-duplicate-only")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        @Expect(queue.enqueue(GitCodeWebhookDelivery("p1-first", "main", "Merge Request Hook", 1000, "payload-1", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        let first = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1)
        @Expect(first.processed, 1)
        @Expect(first.stateSaved, true)
        let stateTextBefore = String.fromUtf8(File.readFrom(Path(config.statePath)))
        @Expect(queue.enqueue(GitCodeWebhookDelivery("p1-second", "main", "Merge Request Hook", 3000, "payload-2", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)

        let duplicate = processWebhookBatch(config, runtime, state, queue, nowMs: 4000, maxItems: 1)

        @Expect(duplicate.claimed, 1)
        @Expect(duplicate.processed, 1)
        @Expect(duplicate.duplicates, 1)
        @Expect(duplicate.stateSaved, false)
        @Expect(duplicate.stateSaveSkipped, true)
        @Expect(duplicate.stateSaveStatus, "skipped_duplicate_only")
        @Expect(String.fromUtf8(File.readFrom(Path(config.statePath))), stateTextBefore)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func processorEmptyQueueDoesNotPersistState(): Unit {
        let dir = tempDir("gcm-webhook-empty-queue-no-save")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 20)

        @Expect(result.ok, true)
        @Expect(result.claimed, 0)
        @Expect(result.processed, 0)
        @Expect(result.stateSaved, false)
        @Expect(result.stateSaveSkipped, true)
        @Expect(result.stateSaveStatus, "skipped_unchanged")
        @Expect(runtime.store.lastSaveStatus, "skipped_unchanged")
        @Expect(runtime.store.lastSaveSkippedReason, "empty_queue")
        @Expect(exists(Path(config.statePath)), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Ut03StateStoreSaveIfChangedReportsDuplicateOnlySkip(): Unit {
        let dir = tempDir("gcm-webhook-p1-state-store-duplicate")
        let store = StateStore(dir.join("state.json").toString())
        let state = MonitorState()

        let result = store.saveIfChanged(state, state.version(), reason: "duplicate_only")

        @Expect(result.saved, false)
        @Expect(result.skipped, true)
        @Expect(result.status, "skipped_duplicate_only")
        @Expect(result.durationMs, 0)
        @Expect(result.bytes, 0)
        @Expect(store.lastSaveStatus, "skipped_duplicate_only")
        @Expect(store.lastSaveSkippedReason, "duplicate_only")
        @Expect(exists(store.path), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func monitorStateVersionAndStateStoreSaveOnlyWhenDirty(): Unit {
        let dir = tempDir("gcm-webhook-state-dirty-save")
        let store = StateStore(dir.join("state.json").toString())
        let state = MonitorState()
        let version0 = state.version()

        let clean = store.saveIfChanged(state, version0)
        @Expect(clean.saved, false)
        @Expect(clean.skipped, true)
        @Expect(clean.status, "skipped_unchanged")
        @Expect(exists(store.path), false)

        state.markSeen("gitcode:cangjie/compiler:issue:1")
        let version1 = state.version()
        @Expect(version1 > version0, true)
        state.markSeen("gitcode:cangjie/compiler:issue:1")
        @Expect(state.version(), version1)

        let dirty = store.saveIfChanged(state, version0)
        @Expect(dirty.saved, true)
        @Expect(dirty.skipped, false)
        @Expect(dirty.status, "saved")
        @Expect(dirty.bytes > 0, true)
        @Expect(exists(store.path), true)
        @Expect(store.lastSaveStatus, "saved")

        let unchanged = store.saveIfChanged(state, state.version())
        @Expect(unchanged.saved, false)
        @Expect(unchanged.skipped, true)
        @Expect(unchanged.status, "skipped_unchanged")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Bnd01DuplicateWebhookFloodDoesNotGrowStateFileOrPersistAudit(): Unit {
        let dir = tempDir("gcm-webhook-p1-duplicate-boundary")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        @Expect(queue.enqueue(GitCodeWebhookDelivery("flood-first", "main", "Merge Request Hook", 1000, "payload-1", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        let first = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1)
        @Expect(first.stateSaved, true)
        let sizeBefore = stateFileSize(config.statePath)
        let auditBefore = state.audit.size
        var duplicateCount: Int64 = 0
        var skippedCount: Int64 = 0
        for (i in 0..1000) {
            @Expect(queue.enqueue(GitCodeWebhookDelivery("flood-${i}", "main", "Merge Request Hook", 3000 + i, "payload-${i}", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
            let ticked = processWebhookBatch(config, runtime, state, queue, nowMs: 5000 + i, maxItems: 1)
            duplicateCount += ticked.duplicates
            if (ticked.stateSaveStatus == "skipped_duplicate_only") { skippedCount++ }
        }

        @Expect(stateFileSize(config.statePath), sizeBefore)
        @Expect(state.audit.size, auditBefore)
        @Expect(skippedCount, 1000)
        @Expect(duplicateCount, 1000)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func monitorStateAuditIsCappedWhenPersistedAndLoaded(): Unit {
        let dir = tempDir("gcm-webhook-audit-cap")
        let store = StateStore(dir.join("state.json").toString())
        let state = MonitorState()
        for (i in 0..(DEFAULT_MAX_AUDIT_RECORDS + 5)) {
            state.addAudit(AuditRecord("audit-${i}", status: "accepted"))
        }

        @Expect(state.audit.size, DEFAULT_MAX_AUDIT_RECORDS)
        @Expect(state.audit[0].eventId, "audit-5")
        @Expect(store.save(state), true)
        let loaded = store.load()
        @Expect(loaded.audit.size, DEFAULT_MAX_AUDIT_RECORDS)
        @Expect(loaded.audit[0].eventId, "audit-5")
        @Expect(loaded.audit[loaded.audit.size - 1].eventId, "audit-${DEFAULT_MAX_AUDIT_RECORDS + 4}")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func wrongWebhookTokenDoesNotEnqueueOrPersistState(): Unit {
        let dir = tempDir("gcm-webhook-bad-token-no-side-effects")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let response = handleGitCodeWebhookRequest(
            config,
            WebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "wrong"), ("X-GitCode-Event", "Merge Request Hook")],
                mrPayload().toArray(),
                "203.0.113.22"
            ),
            queue
        )

        @Expect(response.statusCode, 401)
        @Expect(queue.countByStatus("pending"), 0)
        @Expect(queue.countByStatus("processing"), 0)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(exists(Path(config.statePath)), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func healthzResponseIsIndependentFromWebhookTokenBodyAndQueue(): Unit {
        let healthz = handleWebhookHealthzRequest()
        @Expect(healthz.statusCode, 200)
        @Expect(healthz.body, "ok")
        @Expect(healthz.headers[0][0].toAsciiLower(), "content-type")
        @Expect(healthz.body.contains("token"), false)
        @Expect(healthz.body.contains("{"), false)
        let wireHeaders = webhookHttpResponseWireHeaders(healthz)
        @Expect(webhookHeader(wireHeaders, ["Connection"]), "close")
        @Expect(webhookHeader(wireHeaders, ["Content-Length"]), "2")
    }

    @TestCase
    public func processorEmitsAcceptedServiceEventWhenWriterIsConfigured(): Unit {
        let dir = tempDir("gcm-webhook-processor-event-writer")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let delivery = GitCodeWebhookDelivery("d-event", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash")
        @Expect(queue.enqueue(delivery, mrPayload().toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.nextResponse = HttpResponseSpec(200, body: "{\"approved\":true,\"draft\":\"thanks\"}")
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))
        @Expect(result.processed, 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(sink.lines.size, 1)
        let decoded = decodeServiceFrame(sink.lines[0])
        @Expect(decoded.ok, true)
        @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
        @Expect(decoded.frame.payload.contains("webhook-d-event"), true)
        @Expect(decoded.frame.payload.contains("https://gitcode.com/cangjie/compiler/pulls/71"), true)
        @Expect(decoded.frame.payload.contains("token-secret"), false)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Pos01NewWebhookBatchSavesStateAndEmitsAcceptedFrame(): Unit {
        let dir = tempDir("gcm-webhook-p1-positive")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("p1-pos", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.claimed, 1)
        @Expect(result.processed, 0)
        @Expect(result.duplicates, 0)
        @Expect(result.stateSaved, true)
        @Expect(result.stateSaveStatus, "saved")
        @Expect(sink.lines.size, 1)
        let decoded = decodeServiceFrame(sink.lines[0])
        @Expect(decoded.frame.frameType, "event")
        @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
        @Expect(state.hasSeen("gitcode:cangjie/compiler:pr:71"), true)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func processorLoopTickConsumesPendingAndIdleTickSleeps(): Unit {
        let dir = tempDir("gcm-webhook-processor-loop")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let delivery = GitCodeWebhookDelivery("loop-d1", "main", "Merge Request Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash")
        @Expect(queue.enqueue(delivery, mrPayload().toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.nextResponse = HttpResponseSpec(200, body: "{\"approved\":true,\"draft\":\"thanks\"}")
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue, idleSleepMs: 250, failureSleepMs: 1000)
        let processed = loop.tick(nowMs: 2000)
        @Expect(processed.result.claimed, 1)
        @Expect(processed.result.processed, 1)
        @Expect(processed.result.stateSaved, true)
        @Expect(processed.result.stateSaveStatus, "saved")
        @Expect(processed.sleepMs, 0)
        @Expect(loop.snapshot().processorStatus, "running")
        @Expect(loop.snapshot().lastBatchClaimed, 1)
        @Expect(loop.snapshot().lastBatchProcessed, 1)
        @Expect(loop.snapshot().lastStateSaveStatus, "saved")
        let idle = loop.tick(nowMs: 3000)
        @Expect(idle.result.claimed, 0)
        @Expect(idle.result.processed, 0)
        @Expect(idle.result.stateSaved, false)
        @Expect(idle.result.stateSaveSkipped, true)
        @Expect(idle.result.stateSaveStatus, "skipped_unchanged")
        @Expect(idle.sleepMs, 250)
        @Expect(loop.snapshot().emptyTickCount >= 1, true)
        @Expect(loop.snapshot().lastStateSaveStatus, "skipped_unchanged")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Stress01DuplicateProcessorLoadYieldsAndHealthzRemainsFastInFakeRuntime(): Unit {
        let dir = tempDir("gcm-webhook-p1-stress")
        let config = enabledConfig(dir.join("queue").toString())
        let port = 19000 + (DateTime.now().toUnixTimeStamp().toNanoseconds() % 1000)
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: config.webhook.bindHost,
            port: port,
            publicBaseUrl: config.webhook.publicBaseUrl,
            maxBodyBytes: config.webhook.maxBodyBytes,
            queueDir: config.webhook.queueDir,
            endpoints: config.webhook.endpoints,
            processor: WebhookProcessorConfig(maxBatchSize: 1)
        )
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let server = WebhookHttpServerRuntime(config, queue)
        let started = server.start()
        @Expect(started.ok, true)
        sleep(Duration.millisecond * 20)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("stress-first", "main", "Merge Request Hook", 1000, "payload-1", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue, idleSleepMs: 250, failureSleepMs: 1000, maxConsecutiveWorkBatchesBeforeYield: 10, workYieldMs: 1)
        let first = loop.tick(nowMs: 2000)
        @Expect(first.result.processed, 1)
        for (i in 0..500) {
            @Expect(queue.enqueue(GitCodeWebhookDelivery("stress-${i}", "main", "Merge Request Hook", 3000 + i, "payload-${i}", "", "pending", 0, "", 0, "ip-hash"), mrPayload().toArray()).ok, true)
        }
        var healthzOk: Int64 = 0
        var yielded: Bool = false
        var duplicates: Int64 = 0
        let curl = CurlHttpSender()
        for (i in 0..500) {
            let started = DateTime.now().toUnixTimeStamp().toMilliseconds()
            let healthz = curl.send(HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz"))
            let ended = DateTime.now().toUnixTimeStamp().toMilliseconds()
            if (healthz.statusCode == 200 && healthz.body.trimAscii() == "ok" && ended - started < 1000) { healthzOk++ }
            let ticked = loop.tick(nowMs: 4000 + i)
            duplicates += ticked.result.duplicates
            if (ticked.sleepMs == 1) { yielded = true }
        }

        @Expect(healthzOk, 500)
        @Expect(duplicates, 500)
        @Expect(yielded, true)
        @Expect(loop.snapshot().processorStatus, "running")
        @Expect(queue.countByStatus("dead-letter"), 0)
        server.stop()
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Stress02HealthzBurstKeepsRuntimeListening(): Unit {
        let dir = tempDir("gcm-webhook-p1-healthz-burst")
        let config = enabledConfig(dir.join("queue").toString())
        let port = 19100 + (DateTime.now().toUnixTimeStamp().toNanoseconds() % 1000)
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: config.webhook.bindHost,
            port: port,
            publicBaseUrl: config.webhook.publicBaseUrl,
            maxBodyBytes: config.webhook.maxBodyBytes,
            queueDir: config.webhook.queueDir,
            endpoints: config.webhook.endpoints,
            processor: config.webhook.processor
        )
        let server = WebhookHttpServerRuntime(config, WebhookQueue(config.webhook.queueDir))
        @Expect(server.start().ok, true)
        sleep(Duration.millisecond * 20)

        let curl = CurlHttpSender()
        var healthzOk: Int64 = 0
        for (_ in 0..40) {
            let healthz = curl.send(HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz"))
            if (healthz.statusCode == 200 && healthz.body.trimAscii() == "ok") { healthzOk++ }
        }
        let snapshot = server.snapshot()

        @Expect(healthzOk, 40)
        @Expect(snapshot.listenerStatus, "listening")
        @Expect(snapshot.healthzCount, 40)
        @Expect(snapshot.activeRequestCount, 0)
        @Expect(snapshot.lastResponseStatus, 200)
        server.stop()
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p1Stress03WebhookServerDisablesStdXHttpLoggerBeforeServe(): Unit {
        let source = readProjectFile("src/webhook_http_server.cj")
        let beforeServe = source.split("s.serve()")[0]

        @Expect(source.contains("import stdx.log.*"), true)
        @Expect(source.contains("s.logger.level = LogLevel.OFF"), true)
        @Expect(beforeServe.contains("s.logger.level = LogLevel.OFF"), true)
    }

    @TestCase
    public func gcmListenerU001StopReportsBoundedServeWorkerShutdown(): Unit {
        // GCM-LISTENER-U-001
        let dir = tempDir("gcm-listener-u001")
        let config = enabledConfig(dir.join("queue").toString())
        let port = 19200 + (DateTime.now().toUnixTimeStamp().toNanoseconds() % 1000)
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: config.webhook.bindHost,
            port: port,
            publicBaseUrl: config.webhook.publicBaseUrl,
            maxBodyBytes: config.webhook.maxBodyBytes,
            queueDir: config.webhook.queueDir,
            endpoints: config.webhook.endpoints,
            processor: config.webhook.processor
        )
        let server = WebhookHttpServerRuntime(config, WebhookQueue(config.webhook.queueDir))

        @Expect(server.start().ok, true)
        sleep(Duration.millisecond * 20)
        server.stop()
        let stopped = server.snapshot()

        @Expect(stopped.listenerStatus == "stopped" || stopped.listenerStatus == "disabled" || stopped.listenerStatus == "not_started", true)
        @Expect(stopped.serveWorkerDone, true)
        @Expect(stopped.stopBounded, true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s1B1ListenerBurstStopIsBoundedAndIdempotent(): Unit {
        let dir = tempDir("gcm-s1-b1-listener-burst")
        let config = enabledConfig(dir.join("queue").toString())
        let port = gcmWebhookTemporaryPort()
        @Expect(port > 0, true)
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            publicBaseUrl: config.webhook.publicBaseUrl,
            maxBodyBytes: config.webhook.maxBodyBytes,
            queueDir: config.webhook.queueDir,
            endpoints: config.webhook.endpoints,
            processor: config.webhook.processor
        )
        let gate = GcmWebhookCountingGate()
        let server = WebhookHttpServerRuntime(
            config,
            WebhookQueue(config.webhook.queueDir),
            beforeResponseForTest: Some<() -> Unit>({=> gate.blockIfEnabled()})
        )
        let futures = ArrayList<Future<String>>()
        var stopFuture = None<Future<WebhookHttpServerStopResult>>
        try {
            @Expect(server.start().ok, true)
            @Expect(gcmWebhookWaitUntil({ =>
                try {
                    CurlHttpSender().send(HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 300)).statusCode == 200
                } catch (_: Exception) { false }
            }), true)
            var healthSucceeded: Int64 = 0
            var webhookSucceeded: Int64 = 0
            var healthContractFailures: Int64 = 0
            var webhookUnavailable: Int64 = 0
            var webhookContractFailures: Int64 = 0
            var transportErrors: Int64 = 0
            gate.enable()
            for (i in 0..32) {
                futures.add(spawn {
                    gate.waitForLaunch()
                    let classification = this.s1B1RequestClassification(port, i)
                    gate.markCompleted()
                    classification
                })
            }
            @Expect(gate.waitForLaunchWaiters(32), true)
            gate.releaseLaunch()
            @Expect(gate.waitEnteredAtLeast(32), true)
            @Expect(gate.enteredCount(), 32)
            @Expect(server.snapshot().activeRequestCount, 32)
            @Expect(gate.completedCount() < 32, true)
            stopFuture = Some(spawn { server.stop(timeoutMs: 1000) })
            @Expect(gcmWebhookWaitUntil({ => server.snapshot().listenerStatus == "stopped" }), true)
            let acceptedBeforeRelease = gate.enteredCount()
            @Expect(acceptedBeforeRelease, 32)
            gate.release()
            let first = match (stopFuture) {
                case Some(value) => value.get(Duration.second * 2)
                case None => throw Exception("listener stop was not started")
            }
            @Expect(first.ok, true)
            @Expect(first.serverClosed, true)
            @Expect(first.workerSettled, true)
            @Expect(first.portReleased, true)
            @Expect(first.status, "stopped")
            @Expect(gcmWebhookCanBindPort(port), true)
            for (future in futures) {
                let classification = try { future.get(Duration.second * 2) } catch (_: Exception) { "transport_error" }
                if (classification == "health_ok") {
                    healthSucceeded++
                } else if (classification == "webhook_ok") {
                    webhookSucceeded++
                } else if (classification == "health_contract_error") {
                    healthContractFailures++
                } else if (classification == "webhook_unavailable") {
                    webhookUnavailable++
                } else if (classification == "webhook_contract_error") {
                    webhookContractFailures++
                } else {
                    transportErrors++
                }
            }
            @Expect(gate.completedCount(), 32)
            @Expect(healthSucceeded + webhookSucceeded + transportErrors, 32)
            @Expect(transportErrors >= acceptedBeforeRelease, true)
            @Expect(healthContractFailures, 0)
            @Expect(webhookUnavailable, 0)
            @Expect(webhookContractFailures, 0)
            let second = server.stop(timeoutMs: 500)
            @Expect(second.serverClosed, true)
            @Expect(second.status, "already_stopped")
            var postCloseNon2xx: Int64 = 0
            var postCloseTransportClosed: Int64 = 0
            var postCloseUnexpected2xx: Int64 = 0
            for (_ in 0..8) {
                try {
                    let response = CurlHttpSender().send(
                        HttpRequestSpec("GET", "http://127.0.0.1:${port}/healthz", timeoutMs: 100))
                    if (response.statusCode >= 200 && response.statusCode < 300) {
                        postCloseUnexpected2xx++
                    } else {
                        postCloseNon2xx++
                    }
                } catch (_: Exception) {
                    postCloseTransportClosed++
                }
            }
            @Expect(postCloseNon2xx + postCloseTransportClosed, 8)
            @Expect(postCloseUnexpected2xx, 0)
            @Expect(server.snapshot().activeRequestCount, 0)
            @Expect(gcmWebhookCanBindPort(port), true)
        } finally {
            gate.releaseLaunch()
            gate.release()
            let _ = server.stop(timeoutMs: 500)
            for (future in futures) {
                try {
                    let _ = future.get(Duration.second * 2)
                } catch (_: Exception) {
                    ()
                }
            }
            match (stopFuture) {
                case Some(value) => try { let _ = value.get(Duration.second * 2) } catch (_: Exception) { () }
                case None => ()
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2B1ProcessorTimeoutFencesLateAcceptedFrame(): Unit {
        let dir = tempDir("gcm-s2-b1-processor-fence")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(
            GitCodeWebhookDelivery("s2-b1", "main", "Merge Request Hook", 1000, "payload-s2-b1", "", "pending", 0, "", 0, "ip-hash"),
            mrPayload().toArray()
        ).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let latch = GcmWebhookShutdownLatch()
        let loop = WebhookProcessorLoopRuntime(
            config,
            runtime,
            state,
            queue,
            idleSleepMs: 1,
            beforeExternalEffectForTest: Some<() -> Unit>({=> latch.block()})
        )
        let listener = WebhookHttpServerRuntime(config, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s2-b1", 811, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease)
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), loop, listener)
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            loop.start(eventWriter: Some<GcmPluginStdioWriter>(writer))
            @Expect(gcmWebhookWaitUntil({ => latch.hasEntered() }), true)
            let timedOut = shutdownGcmPluginRuntime(
                instance,
                reason: "blocked_dispatch",
                timeoutMs: 20
            )
            @Expect(timedOut.ok, false)
            @Expect(timedOut.status, "cleanup_pending")
            @Expect(timedOut.processorStatus, "processor_stop_timeout")
            @Expect(timedOut.stateStatus, "cleanup_pending")
            @Expect(timedOut.leaseStatus, "cleanup_pending")
            @Expect(readGcmPluginLease(leasePath).lease.state, "running")
            latch.release()
            let settled = shutdownGcmPluginRuntime(
                instance,
                reason: "blocked_dispatch_retry",
                timeoutMs: 1000
            )
            @Expect(settled.ok, true)
            @Expect(settled.status, "stopped")
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
            @Expect(sink.lines.size, 0)
            let stateBytes = File.readFrom(Path(config.statePath))
            @Expect(stateBytes.size > 0, true)
            let decodedState = try { String.fromUtf8(stateBytes) } catch (_: Exception) { "" }
            @Expect(decodedState.isEmpty(), false)
        } finally {
            latch.release()
            let _ = heartbeat.stop(timeoutMs: 500)
            let _ = loop.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2B1ProcessorDeadlineMinusOneZeroAndPlusOneRemainBounded(): Unit {
        let deadlineMs: Int64 = 100
        for (settleAtMs in [deadlineMs - 1, deadlineMs, deadlineMs + 1]) {
            let dir = tempDir("gcm-s2-b1-processor-boundary-${settleAtMs}")
            let config = enabledConfig(dir.join("queue").toString())
            config.statePath = dir.join("state-中文🙂.json").toString()
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let state = MonitorState()
            var longText = ""
            for (_ in 0..600) { longText += "边界中文🙂" }
            state.addAudit(AuditRecord("s2-b1-${settleAtMs}", status: "accepted", reason: longText))
            let queue = WebhookQueue(config.webhook.queueDir)
            let deliveryId = "s2-b1-recovery-${settleAtMs}"
            let eventId = "s2-b1-event-${settleAtMs}"
            let attemptToken = "s2-b1-token-${settleAtMs}"
            this.queueAwaitingHostDelivery(queue, deliveryId, eventId, attemptToken, admitted: true)
            let control = GcmWebhookStopBoundaryControl()
            let loop = WebhookProcessorLoopRuntime(
                config,
                runtime,
                state,
                queue,
                idleSleepMs: 1,
                beforeTickForTest: Some<() -> Unit>({=> control.blockWorker()}),
                beforeStopWaitForTest: Some<() -> Unit>({=> control.markStopWaitEntered()}),
                stopElapsedMsForTest: Some<() -> Int64>({=> control.currentElapsedMs()}),
                afterWorkerSettledForTest: Some<() -> Unit>({=> control.markWorkerSettled()})
            )
            var stopFuture = None<Future<WebhookProcessorLoopStopResult>>
            try {
                loop.start()
                @Expect(control.waitEntered(), true)
                let started = MonoTime.now()
                stopFuture = Some(spawn { loop.stop(timeoutMs: deadlineMs) })
                @Expect(control.waitStopWaitEntered(), true)
                control.advanceAndRelease(settleAtMs)
                @Expect(control.waitWorkerSettled(), true)
                let boundary = match (stopFuture) {
                    case Some(value) => value.get(Duration.second)
                    case None => throw Exception("processor stop was not started")
                }
                if (settleAtMs < deadlineMs) {
                    @Expect(boundary.ok, true)
                    @Expect(boundary.status, "stopped")
                    @Expect(boundary.workerSettled, true)
                    @Expect(queue.countByStatus("pending"), 1)
                    @Expect(queue.countByStatus("awaiting-host"), 0)
                } else {
                    @Expect(boundary.ok, false)
                    @Expect(boundary.status, "processor_stop_timeout")
                    @Expect(boundary.workerSettled, true)
                    @Expect(queue.countByStatus("pending"), 0)
                    @Expect(queue.countByStatus("awaiting-host"), 1)
                }
                @Expect((MonoTime.now() - started).toMilliseconds() < 200, true)
                control.release()
                let settled = loop.stop(timeoutMs: 500)
                @Expect(settled.ok, true)
                @Expect(settled.workerSettled, true)
                @Expect(queue.countByStatus("pending"), 1)
                @Expect(queue.countByStatus("awaiting-host"), 0)
                @Expect(queue.countByStatus("processed"), 0)
                let staleCompletion = ServiceFrame(
                    "response",
                    "stale-completion-${settleAtMs}",
                    GCM_SERVICE_PLUGIN_ID,
                    method: "emitCapabilityEvent",
                    capabilityId: "gitcode.event.accepted",
                    correlationId: attemptToken,
                    payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "completion", "completed"))
                )
                let stale = handleGcmPluginInputLineWithJobs(
                    encodeServiceFrame(staleCompletion).trimAscii(),
                    config,
                    runtime,
                    state,
                    GcmScanJobStore(maxConcurrent: 1),
                    webhookQueue: Some<WebhookQueue>(queue)
                )
                @Expect(stale.ok, false)
                @Expect(stale.frame.frameType, "")
                @Expect(queue.countByStatus("pending") + queue.countByStatus("awaiting-host") + queue.countByStatus("processed"), 1)
                @Expect(runtime.store.save(state), true)
                let stateBytes = File.readFrom(Path(config.statePath))
                let decoded = try { String.fromUtf8(stateBytes) } catch (_: Exception) { "" }
                @Expect(decoded.isEmpty(), false)
                @Expect(decoded.contains("边界中文🙂"), true)
                @Expect(decoded.contains(longText), true)
            } finally {
                control.release()
                match (stopFuture) {
                    case Some(value) => try { let _ = value.get(Duration.second) } catch (_: Exception) { () }
                    case None => ()
                }
                let _ = loop.stop(timeoutMs: 500)
                try {
                    remove(dir, recursive: true)
                } catch (_: Exception) {
                    ()
                }
            }
        }
    }

    @TestCase
    public func s2B1ProcessorStopFencesCkbSendAfterPermitAcquisition(): Unit {
        let dir = tempDir("gcm-s2-b1-ckb-permit-fence")
        let config = enabledConfig(dir.join("queue").toString())
        config.ckbEventSink = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(
            GitCodeWebhookDelivery("s2-b1-ckb", "main", "Merge Request Hook", 1000, "payload-s2-b1-ckb", "", "pending", 0, "", 0, "ip-hash"),
            mrMergePayload(prNumber: "93").toArray()
        ).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sender = FakeHttpSender()
        sender.nextResponse = HttpResponseSpec(202, body: "{\"ok\":true,\"data\":{\"status\":\"accepted\"}}")
        let latch = GcmWebhookShutdownLatch()
        let loop = WebhookProcessorLoopRuntime(
            config,
            runtime,
            state,
            queue,
            idleSleepMs: 1,
            beforeExternalEffectForTest: Some<() -> Unit>({=> latch.block()}),
            ckbEventSinkSender: Some<HttpSender>(sender)
        )
        try {
            loop.start()
            @Expect(gcmWebhookWaitUntil({ => latch.hasEntered() }), true)
            let timedOut = loop.stop(timeoutMs: 20)
            @Expect(timedOut.ok, false)
            @Expect(timedOut.status, "processor_stop_timeout")
            @Expect(sender.requests.size, 0)
            latch.release()
            let settled = loop.stop(timeoutMs: 500)
            @Expect(settled.ok, true)
            @Expect(sender.requests.size, 0)
        } finally {
            latch.release()
            let _ = loop.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2P1CompletedBatchPersistsAndOldHeartbeatCannotPolluteRestart(): Unit {
        let dir = tempDir("gcm-s2-p1-restart")
        let config = enabledConfig(dir.join("queue").toString())
        config.statePath = dir.join("state-中文🙂.json").toString()
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(
            GitCodeWebhookDelivery("s2-p1", "main", "Merge Request Hook", 1000, "payload-s2-p1", "", "pending", 0, "", 0, "ip-hash"),
            mrPayload().toArray()
        ).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = runtime.store.load()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let processed = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))
        @Expect(processed.ok, true)
        @Expect(processed.processed, 0)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).ok, true)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        let leasePath = dir.join("lease.json").toString()
        let oldLease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s2-p1-old", 701, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, oldLease, intervalMs: 5)
        let listener = WebhookHttpServerRuntime(config, queue)
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let instance = GcmPluginRuntimeInstance(runtime, state, Some<String>(leasePath),
            Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat), loop, listener)
        var restartedHeartbeat = None<GcmPluginLeaseHeartbeatRuntime>
        var restartedLoop = None<WebhookProcessorLoopRuntime>
        var restartedListener = None<WebhookHttpServerRuntime>
        try {
            @Expect(writeGcmPluginLease(leasePath, oldLease).ok, true)
            heartbeat.start()
            let stopped = shutdownGcmPluginRuntime(
                instance,
                reason: "s2_p1_restart",
                timeoutMs: 2000
            )
            @Expect(stopped.ok, true)
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
            let replacement = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-s2-p1-new", 702, 202, "127.0.0.1", 0, 3000, 3000, "running", "")
            @Expect(writeGcmPluginLease(leasePath, replacement).ok, true)
            @Expect(heartbeat.tickOnce(4000).status, "heartbeat_stopping")
            @Expect(queue.enqueue(
                GitCodeWebhookDelivery("s2-p1-restarted", "main", "Merge Request Hook", 4000, "payload-s2-p1-restarted", "", "pending", 0, "", 0, "ip-hash"),
                mrPayload().replace("\"iid\":71", "\"iid\":72").replace("pulls/71", "pulls/72").toArray()
            ).ok, true)
            let restartedRuntime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let restartedState = restartedRuntime.store.load()
            @Expect(restartedState.hasSeen("gitcode:cangjie/compiler:pr:71"), true)
            let restartedSink = GcmMemoryLineSink()
            let newHeartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, replacement, intervalMs: 5)
            let newLoop = WebhookProcessorLoopRuntime(config, restartedRuntime, restartedState, queue, idleSleepMs: 1)
            let newListener = WebhookHttpServerRuntime(config, queue)
            let restartedInstance = GcmPluginRuntimeInstance(
                restartedRuntime,
                restartedState,
                Some<String>(leasePath),
                Some<GcmPluginLeaseHeartbeatRuntime>(newHeartbeat),
                newLoop,
                newListener
            )
            restartedHeartbeat = Some<GcmPluginLeaseHeartbeatRuntime>(newHeartbeat)
            restartedLoop = Some<WebhookProcessorLoopRuntime>(newLoop)
            restartedListener = Some<WebhookHttpServerRuntime>(newListener)
            newHeartbeat.start()
            newLoop.start(eventWriter: Some<GcmPluginStdioWriter>(GcmPluginStdioWriter(restartedSink)))
            @Expect(gcmWebhookWaitUntil({ => restartedState.hasSeen("gitcode:cangjie/compiler:pr:72") }), true)
            @Expect(restartedSink.lines.size, 1)
            @Expect(decodeServiceFrame(restartedSink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
            let runningLease = readGcmPluginLease(leasePath).lease
            @Expect(runningLease.sessionId, "session-s2-p1-new")
            @Expect(runningLease.pid, 702)
            @Expect(runningLease.state, "running")
            let restartedStopped = shutdownGcmPluginRuntime(
                restartedInstance,
                reason: "s2_p1_restarted_stop",
                timeoutMs: 2000
            )
            @Expect(restartedStopped.ok, true)
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
        } finally {
            let _ = heartbeat.stop(timeoutMs: 500)
            let _ = loop.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            match (restartedHeartbeat) {
                case Some(value) =>
                    let _ = value.stop(timeoutMs: 500)
                case None => ()
            }
            match (restartedLoop) {
                case Some(value) =>
                    let _ = value.stop(timeoutMs: 500)
                case None => ()
            }
            match (restartedListener) {
                case Some(value) =>
                    let _ = value.stop(timeoutMs: 500)
                case None => ()
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s5B1ThirtyTwoStartStopRestartCyclesReleasePortAndLease(): Unit {
        let root = tempDir("gcm-s5-b1-32-cycles")
        try {
            for (round in 0..32) {
                let cycleDir = root.join("round-${round}")
                Directory.create(cycleDir, recursive: true)
                let port = gcmWebhookTemporaryPort()
                @Expect(port > 0, true)
                @Expect(port != 18080, true)
                this.runS5LifecycleGeneration(cycleDir, port, round, "a")
                @Expect(gcmWebhookCanBindPort(port), true)
                this.runS5LifecycleGeneration(
                    cycleDir,
                    port,
                    round,
                    "b",
                    previousGeneration: "s5-round-${round}-a"
                )
                @Expect(gcmWebhookCanBindPort(port), true)
                let finalLease = readGcmPluginLease(cycleDir.join("lease.json").toString())
                @Expect(finalLease.ok, true)
                @Expect(finalLease.lease.sessionId, "s5-round-${round}-b")
                @Expect(finalLease.lease.pid, getProcessId())
                @Expect(finalLease.lease.port, port)
                @Expect(finalLease.lease.state, "stopped")
            }
        } finally {
            try { remove(root, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func p8E2e02FakeHttpPostQueuesProcessesAndEmitsAcceptedFrame(): Unit {
        let dir = tempDir("gcm-webhook-p8-e2e")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let response = handleWebhookHttpServerRequest(
            config,
            queue,
            convertWebhookHttpRequest(
                "POST",
                "/webhooks/gitcode/main",
            [("Content-Type", "application/json"), ("X-GitCode-Token", "token-secret"), ("X-GitCode-Event", "Merge Request Hook"), ("X-GitCode-Delivery", "p8-e2e")],
                mrPayload().toArray(),
                "198.51.100.21"
            )
        )
        @Expect(response.statusCode, 202)
        @Expect(queue.countByStatus("pending"), 1)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let processed = processWebhookBatch(config, runtime, state, queue, nowMs: 3000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(processed.processed, 0)
        @Expect(queue.countByStatus("pending"), 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func statusReconcileAndPluginCapabilitiesReturnStructuredSafePayloads(): Unit {
        let dir = tempDir("gcm-webhook-status")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("dlq-1", "main", "Issue Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), "{}".toArray()).ok, true)
        let status = renderWebhookStatus(config, queue)
        @Expect(status.contains("receiver=degraded"), true)
        @Expect(status.contains("listener=not_started"), true)
        @Expect(status.contains("pending=1"), true)
        @Expect(status.contains("token-secret"), false)
        let client = GitCodeApiClient(token: "gitcode-token")
        let hookReq = client.createRepoWebhookRequest(GitCodeRepo("cangjie", "compiler"), "https://gcm.example.com/webhooks/gitcode/main", "receiver-token", ["Merge Request Hook"])
        @Expect(hookReq.method, "POST")
        @Expect(hookReq.redactedLogLine().contains("gitcode-token"), false)
        let reconcile = reconcileWebhookHooksDryRun(config, [GitCodeRepo("cangjie", "compiler")])
        @Expect(reconcile.results[0].status, "missing")

        let caps = requiredGitCodeMonitorCapabilityIds()
        @Expect(arrayContains(caps, "gitcode.webhook.status"), true)
        @Expect(arrayContains(caps, "gitcode.webhook.reconcile_events"), true)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let frame = ServiceFrame("request", "webhook-status-1", GCM_SERVICE_PLUGIN_ID, method: "invokeCapability", capabilityId: "gitcode.webhook.status", correlationId: "corr-webhook-status", payload: "{}")
        let handled = handleGcmPluginInputLine(encodeServiceFrame(frame).trimAscii(), config, runtime, state)
        @Expect(handled.ok, true)
        @Expect(handled.frame.payload.contains("\"receiver\":\"degraded\""), true)
        @Expect(handled.frame.payload.contains("\"listenerStatus\":\"not_started\""), true)
        @Expect(handled.frame.payload.contains("\"lastError\":\"\""), true)
        @Expect(handled.frame.payload.contains("\"summary\""), true)
        @Expect(handled.frame.payload.contains("token-secret"), false)
        let reconcilePayload = "{" +
            "\"mode\":\"async\"," +
            "\"jobId\":\"gcm-reconcile-1\"," +
            "\"idempotencyKey\":\"idem-1\"," +
            "\"deliveryTarget\":{\"channel\":\"telegram\",\"accountId\":\"bot\",\"peerId\":\"chat\"}," +
            "\"limits\":{\"maxRepos\":1,\"maxItems\":2}," +
            "\"options\":{\"dryRun\":true}" +
        "}"
        let reconcileFrame = ServiceFrame("request", "webhook-reconcile-1", GCM_SERVICE_PLUGIN_ID, method: "invokeCapability", capabilityId: "gitcode.webhook.reconcile_events", correlationId: "corr-webhook-reconcile", payload: reconcilePayload)
        let reconcileHandled = handleGcmPluginInputLine(encodeServiceFrame(reconcileFrame).trimAscii(), config, runtime, state)
        @Expect(reconcileHandled.ok, true)
        @Expect(reconcileHandled.asyncJobId, "gcm-reconcile-1")
        @Expect(reconcileHandled.frame.payload.contains("gcm-reconcile-1"), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func webhookStatusReflectsDisabledRunningAndDegradedRuntimeSemantics(): Unit {
        let disabledDir = tempDir("gcm-webhook-status-disabled")
        let disabled = defaultConfig()
        disabled.webhook = WebhookReceiverConfig(enabled: false, queueDir: disabledDir.join("queue").toString())
        let disabledQueue = WebhookQueue(disabled.webhook.queueDir)
        let disabledPayload = webhookStatusPayload(disabled, disabledQueue)
        @Expect(disabledPayload.contains("\"receiver\":\"disabled\""), true)
        @Expect(disabledPayload.contains("\"pending\":0"), true)

        let runningDir = tempDir("gcm-webhook-status-running")
        let running = enabledConfig(runningDir.join("queue").toString())
        let runningQueue = WebhookQueue(running.webhook.queueDir)
        @Expect(runningQueue.enqueue(GitCodeWebhookDelivery("pending-1", "main", "Issue Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), "{}".toArray()).ok, true)
        let runningPayload = webhookStatusPayload(
            running,
            runningQueue,
            listenerSnapshot: Some<WebhookHttpServerSnapshot>(
                WebhookHttpServerSnapshot("listening", bind: "127.0.0.1:18080", lastResponseStatus: 202,
                    lastRequestDurationMs: 3, healthzCount: 2, activeRequestCount: 0)),
            processorSnapshot: Some<WebhookProcessorLoopSnapshot>(
                WebhookProcessorLoopSnapshot("running", lastBatchClaimed: 1, lastStateSaveStatus: "saved",
                    lastStateSaveDurationMs: 4, lastStateSaveBytes: 512))
        )
        @Expect(runningPayload.contains("\"receiver\":\"running\""), true)
        @Expect(runningPayload.contains("\"listenerStatus\":\"listening\""), true)
        @Expect(runningPayload.contains("\"listenerLastStatus\":202"), true)
        @Expect(runningPayload.contains("\"listenerLastDurationMs\":3"), true)
        @Expect(runningPayload.contains("\"healthzCount\":2"), true)
        @Expect(runningPayload.contains("\"activeRequestCount\":0"), true)
        @Expect(runningPayload.contains("\"processorStatus\":\"running\""), true)
        @Expect(runningPayload.contains("\"lastBatchClaimed\":1"), true)
        @Expect(runningPayload.contains("\"stateSaveStatus\":\"saved\""), true)
        @Expect(runningPayload.contains("\"stateSaveDurationMs\":4"), true)
        @Expect(runningPayload.contains("\"stateSaveBytes\":512"), true)
        @Expect(runningPayload.contains("\"receiverHealth\""), true)
        @Expect(runningPayload.contains("\"stateSave\""), true)
        @Expect(runningPayload.contains("\"processor\""), true)
        @Expect(runningPayload.contains("\"queue\""), true)
        @Expect(runningPayload.contains("\"pending\":1"), true)
        @Expect(runningPayload.contains("token-secret"), false)

        let notStartedPayload = webhookStatusPayload(running, runningQueue)
        @Expect(notStartedPayload.contains("\"receiver\":\"degraded\""), true)
        @Expect(notStartedPayload.contains("\"listenerStatus\":\"not_started\""), true)
        @Expect(notStartedPayload.contains("listener_not_started"), true)

        let degradedDir = tempDir("gcm-webhook-status-degraded")
        let degraded = enabledConfig(degradedDir.join("queue").toString())
        degraded.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: 18080,
            queueDir: degraded.webhook.queueDir,
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main")]
        )
        let degradedPayload = webhookStatusPayload(degraded, WebhookQueue(degraded.webhook.queueDir))
        @Expect(degradedPayload.contains("\"receiver\":\"degraded\""), true)
        @Expect(degradedPayload.contains("missing_endpoint_secret"), true)

        try { remove(disabledDir, recursive: true) } catch (_: Exception) { () }
        try { remove(runningDir, recursive: true) } catch (_: Exception) { () }
        try { remove(degradedDir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p6GcmStatusPayloadExposesReceiverQueueProcessorAndStateSaveSnapshots(): Unit {
        let dir = tempDir("gcm-webhook-p6-status")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("p6-pending", "main", "Issue Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), "{}".toArray()).ok, true)

        let payload = webhookStatusPayload(
            config,
            queue,
            listenerSnapshot: Some<WebhookHttpServerSnapshot>(
                WebhookHttpServerSnapshot("listening", bind: "127.0.0.1:18080", lastResponseStatus: 202,
                    lastRequestDurationMs: 5, healthzCount: 3, activeRequestCount: 1)),
            processorSnapshot: Some<WebhookProcessorLoopSnapshot>(
                WebhookProcessorLoopSnapshot("running", lastBatchClaimed: 2, lastBatchProcessed: 1,
                    lastStateSaveStatus: "skipped_duplicate_only", lastStateSaveSkipped: true,
                    lastStateSaveDurationMs: 0, lastStateSaveBytes: 0))
        )

        @Expect(payload.contains("\"receiverHealth\""), true)
        @Expect(payload.contains("\"healthzCount\":3"), true)
        @Expect(payload.contains("\"activeRequestCount\":1"), true)
        @Expect(payload.contains("\"queue\""), true)
        @Expect(payload.contains("\"processor\""), true)
        @Expect(payload.contains("\"lastBatchClaimed\":2"), true)
        @Expect(payload.contains("\"stateSave\""), true)
        @Expect(payload.contains("\"stateSaveStatus\":\"skipped_duplicate_only\""), true)
        @Expect(payload.contains("token-secret"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p7Ut01GcmWebhookAcceptedPrFixtureContainsRequiredProducerFields(): Unit {
        let decoded = decodeServiceFrame(fixtureLine("gitcode_event_accepted_pr.jsonl"))

        @Expect(decoded.ok, true)
        @Expect(decoded.frame.frameType, "event")
        @Expect(decoded.frame.serviceId, GCM_SERVICE_PLUGIN_ID)
        @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
        for (field in ["jobId", "eventId", "repo", "kind", "number", "url", "title"]) {
            @Expect(payloadHasField(decoded.frame.payload, field), true)
        }
    }

    @TestCase
    public func p7Pos01GcmWebhookAcceptedFixturesCoverPrIssueAndCommentWithoutSensitiveRawData(): Unit {
        let fixtures = [
            ("gitcode_event_accepted_pr.jsonl", "pr", "/pulls/71"),
            ("gitcode_event_accepted_issue.jsonl", "issue", "/issues/72"),
            ("gitcode_event_accepted_comment.jsonl", "comment", "#comment-9001")
        ]
        for ((name, kind, urlPart) in fixtures) {
            let decoded = decodeServiceFrame(fixtureLine(name))
            @Expect(decoded.ok, true)
            @Expect(decoded.frame.capabilityId, "gitcode.event.accepted")
            @Expect(payloadString(decoded.frame.payload, "kind"), kind)
            @Expect(payloadString(decoded.frame.payload, "url").contains(urlPart), true)
            @Expect(decoded.frame.payload.contains("Authorization"), false)
            @Expect(decoded.frame.payload.contains("Bearer secret"), false)
            @Expect(decoded.frame.payload.contains("X-GitCode-Token"), false)
            @Expect(decoded.frame.payload.contains("rawBody"), false)
        }
    }

    @TestCase
    public func p7GcmProducerTruncatesLongAcceptedContentAndFlagsRedaction(): Unit {
        let longContent = "Authorization: Bearer secret token=abc " + String(Array<Rune>(5000, repeat: r'x'))
        let event = GitCodeEvent("gitcode:cangjie/compiler:pr:80", "cangjie", "compiler", "pr", "80", "alice", "", "https://gitcode.com/cangjie/compiler/pulls/80", longContent)
        let frame = gcmAcceptedScanEventFrame("webhook-long", event)

        @Expect(frame.payload.contains("Authorization"), false)
        @Expect(frame.payload.contains("Bearer secret"), false)
        @Expect(frame.payload.contains("token=abc"), false)
        @Expect(frame.payload.contains("\"contentRedacted\":true"), true)
        @Expect(frame.payload.contains("\"truncated\":true"), true)
        @Expect(payloadString(frame.payload, "content").toRuneArray().size <= 4096, true)
    }

    @TestCase
    public func webhookRuntimeStatusDegradesWhenQueueDirCannotBeInitialized(): Unit {
        let dir = tempDir("gcm-webhook-status-queue-unavailable")
        let queuePath = dir.join("queue-file")
        File.writeTo(queuePath, "not-a-directory".toArray())
        let config = enabledConfig(queuePath.toString())
        let runtime = evaluateWebhookReceiverRuntime(config)
        @Expect(runtime.status, "degraded")
        @Expect(runtime.lastError, "queue_unavailable")
        let payload = webhookStatusPayload(config, WebhookQueue(config.webhook.queueDir))
        @Expect(payload.contains("\"receiver\":\"degraded\""), true)
        @Expect(payload.contains("queue_unavailable"), true)
        @Expect(payload.contains("token-secret"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s1aU1AndN1EventAckEnvelopeIsStrictAndUnicodeSafe(): Unit {
        let admission = GcmEventAck("1.0", "投递🙂", "事件🙂", "投递🙂::1", "admission", "accepted")
        let decodedAdmission = parseGcmEventAckPayload(encodeGcmEventAckPayload(admission))
        @Expect(decodedAdmission.ok, true)
        @Expect(decodedAdmission.ack.deliveryId, "投递🙂")
        @Expect(decodedAdmission.ack.eventId, "事件🙂")
        @Expect(decodedAdmission.ack.attemptToken, "投递🙂::1")
        let completion = parseGcmEventAckPayload(encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", "投递🙂::1", "completion", "completed")))
        @Expect(completion.ok, true)
        @Expect(completion.ack.status, "completed")
        @Expect(parseGcmEventAckPayload("{").status, "ack_invalid_json")
        @Expect(parseGcmEventAckPayload("{}").status, "ack_missing_field")
        @Expect(parseGcmEventAckPayload("{\"deliveryId\":\"d\",\"eventId\":\"e\",\"attemptToken\":\"t\",\"phase\":\"admission\",\"status\":\"accepted\"}").status, "ack_missing_field")
        @Expect(parseGcmEventAckPayload("{\"protocolVersion\":\"1.0\",\"deliveryId\":\"d\",\"eventId\":\"e\",\"attemptToken\":\"t\",\"phase\":\"unknown\",\"status\":\"accepted\"}").status, "ack_unknown_phase")
        @Expect(parseGcmEventAckPayload("{\"protocolVersion\":\"1.0\",\"deliveryId\":\"d\",\"eventId\":\"e\",\"attemptToken\":\"t\",\"phase\":\"completion\",\"status\":\"accepted\"}").status, "ack_unknown_status")
        let oversized = encodeGcmEventAckPayload(GcmEventAck("1.0", "d", "e", String(Array<Rune>(4097, repeat: r'x')), "admission", "accepted"))
        @Expect(parseGcmEventAckPayload(oversized).status, "ack_field_too_large")
    }

    @TestCase
    public func s1aP1AndB1OneWayAckUsesAttemptFenceWithoutAckOfAck(): Unit {
        let dir = tempDir("gcm-s1a-ack")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("投递🙂", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let token = "事件🙂::1"
        let hostFrame = ServiceFrame("event", token, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: "{\"deliveryId\":\"投递🙂\",\"eventId\":\"事件🙂\",\"attemptToken\":\"事件🙂::1\"}")
        @Expect(queue.markAwaitingHost("投递🙂", "事件🙂", token, encodeServiceFrame(hostFrame)).ok, true)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let acceptedAck = ServiceFrame("response", "ack-a", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", token, "admission", "accepted")))
        let accepted = handleGcmPluginInputLineWithJobs(encodeServiceFrame(acceptedAck).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(accepted.ok, true)
        @Expect(accepted.frame.frameType, "")
        let duplicate = handleGcmPluginInputLineWithJobs(encodeServiceFrame(acceptedAck).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(duplicate.ok, true)
        @Expect(duplicate.frame.frameType, "")
        let stale = ServiceFrame("request", "ack-stale", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "confirm-stale", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", "事件🙂::0", "completion", "completed")))
        let staleResult = handleGcmPluginInputLineWithJobs(encodeServiceFrame(stale).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(staleResult.ok, false)
        @Expect(staleResult.frame.frameType, "response")
        @Expect(staleResult.frame.payload.contains("\"status\":\"stale_completion_ack\""), true)
        let completedAck = ServiceFrame("request", "ack-c", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "confirm-事件🙂-1", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", token, "completion", "completed")))
        let completed = handleGcmPluginInputLineWithJobs(encodeServiceFrame(completedAck).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(completed.ok, true)
        @Expect(completed.frame.frameType, "response")
        @Expect(completed.frame.correlationId, "confirm-事件🙂-1")
        @Expect(completed.frame.payload.contains("\"status\":\"host_completed\""), true)
        @Expect(queue.findStatus("投递🙂"), "processed")
        let wrongService = ServiceFrame("request", "ack-wrong-service", "other-service", method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "confirm-wrong-service", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", token, "completion", "completed")))
        let rejectedService = handleGcmPluginInputLineWithJobs(encodeServiceFrame(wrongService).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(rejectedService.ok, false)
        @Expect(rejectedService.frame.frameType, "response")
        let wrongCapability = ServiceFrame("request", "ack-wrong-capability", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.ignored", correlationId: "confirm-wrong-capability", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "投递🙂", "事件🙂", token, "completion", "completed")))
        let rejectedCapability = handleGcmPluginInputLineWithJobs(encodeServiceFrame(wrongCapability).trimAscii(), config, runtime, state, GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(queue))
        @Expect(rejectedCapability.ok, false)
        @Expect(rejectedCapability.frame.frameType, "response")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func c01C02C03C10C11CompletionConfirmationIsDurableIdempotentAndStrict(): Unit {
        // C01 admission one-way; C02 durable completion response; C03 lost-response replay;
        // C10 100 duplicate confirmations; C11 malformed/stale/write-failure isolation.
        let dir = tempDir("gcm-completion-confirmation")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let deliveryId = "确认投递🙂"
        let eventId = "确认事件🙂"
        let attemptToken = "业务-attempt🙂-1"
        @Expect(queue.enqueue(GitCodeWebhookDelivery(deliveryId, "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let hostFrame = ServiceFrame("event", attemptToken, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: attemptToken, payload: "{\"deliveryId\":\"${deliveryId}\",\"eventId\":\"${eventId}\",\"attemptToken\":\"${attemptToken}\"}")
        @Expect(queue.markAwaitingHost(deliveryId, eventId, attemptToken, encodeServiceFrame(hostFrame)).ok, true)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let jobs = GcmScanJobStore(maxConcurrent: 1)

        let admission = ServiceFrame("response", "c01-admission", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: attemptToken, payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "admission", "accepted")))
        let admitted = handleGcmPluginInputLineWithJobs(encodeServiceFrame(admission).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
        @Expect(admitted.ok, true)
        @Expect(admitted.frame.frameType, "")
        @Expect(queue.loadDelivery(deliveryId).getOrThrow().admissionState, "admitted")

        let completionPayload = encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "completion", "completed"))
        let firstCompletion = ServiceFrame("request", "c02-completion", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "transport-confirm-1", payload: completionPayload)
        let first = handleGcmPluginInputLineWithJobs(encodeServiceFrame(firstCompletion).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
        @Expect(first.ok, true)
        @Expect(first.frame.frameType, "response")
        @Expect(first.frame.method, "emitCapabilityEvent")
        @Expect(first.frame.capabilityId, "gitcode.event.accepted")
        @Expect(first.frame.correlationId, "transport-confirm-1")
        @Expect(first.frame.payload.contains("\"ok\":true"), true)
        @Expect(first.frame.payload.contains("\"status\":\"host_completed\""), true)
        @Expect(first.frame.payload.contains("\"attemptToken\":\"${attemptToken}\""), true)
        @Expect(decodeServiceFrame(encodeServiceFrame(first.frame).trimAscii()).ok, true)
        @Expect(queue.findStatus(deliveryId), "processed")
        let processedTruth = String.fromUtf8(File.readFrom(Path(queue.statusPath("processed", deliveryId))))
        let firstAckOfAck = handleGcmPluginInputLineWithJobs(encodeServiceFrame(first.frame).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
        @Expect(firstAckOfAck.ok, false)
        @Expect(firstAckOfAck.frame.frameType, "")
        @Expect(handleGcmPluginInputLinesForTest([encodeServiceFrame(first.frame).trimAscii()], config, runtime, state).size, 0)
        @Expect(String.fromUtf8(File.readFrom(Path(queue.statusPath("processed", deliveryId)))), processedTruth)
        @Expect(queue.countByStatus("processed"), 1)
        @Expect(queue.countByStatus("awaiting-host"), 0)

        // Treat the first response as lost. Every replay confirms the same durable four-tuple.
        for (i in 0..100) {
            let replay = ServiceFrame("request", "c10-replay-${i}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "transport-replay-${i}", payload: completionPayload)
            let confirmed = handleGcmPluginInputLineWithJobs(encodeServiceFrame(replay).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
            @Expect(confirmed.ok, true)
            @Expect(confirmed.frame.frameType, "response")
            @Expect(confirmed.frame.correlationId, "transport-replay-${i}")
            @Expect(confirmed.frame.payload.contains("\"status\":\"already_completed\""), true)
            @Expect(decodeServiceFrame(encodeServiceFrame(confirmed.frame).trimAscii()).ok, true)
            if (i == 0) {
                let duplicateAckOfAck = handleGcmPluginInputLineWithJobs(encodeServiceFrame(confirmed.frame).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
                @Expect(duplicateAckOfAck.ok, false)
                @Expect(duplicateAckOfAck.frame.frameType, "")
                @Expect(handleGcmPluginInputLinesForTest([encodeServiceFrame(confirmed.frame).trimAscii()], config, runtime, state).size, 0)
                @Expect(String.fromUtf8(File.readFrom(Path(queue.statusPath("processed", deliveryId)))), processedTruth)
            }
        }
        @Expect(queue.countByStatus("processed"), 1)
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("pending"), 0)

        let stalePayload = encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, "业务-attempt🙂-0", "completion", "completed"))
        let stale = ServiceFrame("request", "c11-stale", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "transport-stale", payload: stalePayload)
        let staleResult = handleGcmPluginInputLineWithJobs(encodeServiceFrame(stale).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
        @Expect(staleResult.ok, false)
        @Expect(staleResult.frame.payload.contains("\"status\":\"stale_completion_ack\""), true)
        let malformed = ServiceFrame("request", "c11-malformed", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "transport-malformed", payload: "{")
        let malformedResult = handleGcmPluginInputLineWithJobs(encodeServiceFrame(malformed).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
        @Expect(malformedResult.ok, false)
        @Expect(malformedResult.frame.payload.contains("\"status\":\"ack_invalid_json\""), true)
        @Expect(queue.countByStatus("processed"), 1)

        let failureQueue = WebhookQueue(dir.join("failure-queue").toString())
        @Expect(failureQueue.enqueue(GitCodeWebhookDelivery("failure-delivery", "main", "Issue Hook", 2000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(failureQueue.claim(2000, 1).size, 1)
        @Expect(failureQueue.markAwaitingHost("failure-delivery", "failure-event", "failure-token", encodeServiceFrame(hostFrame)).ok, true)
        @Expect(failureQueue.markHostAdmitted("failure-delivery", "failure-event", "failure-token").ok, true)
        let processedPath = dir.join("failure-queue").join("processed")
        remove(processedPath, recursive: true)
        File.writeTo(processedPath, "not-a-directory".toArray())
        let failedCompletion = ServiceFrame("request", "c11-write-failure", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "transport-write-failure", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "failure-delivery", "failure-event", "failure-token", "completion", "completed")))
        let failed = handleGcmPluginInputLineWithJobs(encodeServiceFrame(failedCompletion).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(failureQueue))
        @Expect(failed.ok, false)
        @Expect(failed.frame.frameType, "response")
        @Expect(failed.frame.payload.contains("\"ok\":false"), true)
        @Expect(failed.frame.payload.contains("\"status\":\"queue_transition_failed\""), true)
        @Expect(failureQueue.findStatus("failure-delivery"), "awaiting-host")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s1bU1AndB1DurableHostLifecycleRetriesWithNewAttempt(): Unit {
        let dir = tempDir("gcm-s1b-lifecycle")
        let queue = WebhookQueue(dir.join("queue").toString())
        @Expect(queue.enqueue(GitCodeWebhookDelivery("d1", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let frame1 = ServiceFrame("event", "e1::1", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "e1::1", payload: "{\"deliveryId\":\"d1\",\"eventId\":\"e1\",\"attemptToken\":\"e1::1\"}")
        @Expect(queue.markAwaitingHost("d1", "e1", "e1::1", encodeServiceFrame(frame1)).status, "awaiting_host")
        @Expect(queue.countByStatus("processing"), 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.markHostRetry("d1", "e1", "e1::1", "host_queue_full", 2000).status, "host_retry_scheduled")
        @Expect(queue.claim(1999, 1).size, 0)
        let attempt2 = queue.claim(2000, 1)[0]
        @Expect(attempt2.admissionAttempt, 1)
        let frame2 = ServiceFrame("event", "e1::2", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "e1::2", payload: "{\"deliveryId\":\"d1\",\"eventId\":\"e1\",\"attemptToken\":\"e1::2\"}")
        @Expect(queue.markAwaitingHost("d1", "e1", "e1::2", encodeServiceFrame(frame2)).ok, true)
        @Expect(queue.markHostAdmitted("d1", "e1", "e1::2").status, "host_admitted")
        @Expect(queue.markHostCompleted("d1", "e1", "e1::2").status, "host_completed")
        @Expect(queue.findStatus("d1"), "processed")
        @Expect(exists(Path(attempt2.hostFramePath)), false)

        let boundaryConfig = enabledConfig(dir.join("boundary-queue").toString())
        let boundaryQueue = WebhookQueue(boundaryConfig.webhook.queueDir)
        for (i in 0..131) {
            let deliveryId = "boundary-${i}"
            let eventId = "boundary-event-${i}"
            let token = "${eventId}::1"
            @Expect(boundaryQueue.enqueue(GitCodeWebhookDelivery(deliveryId, "main", "Issue Hook", 3000 + i, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
            @Expect(boundaryQueue.claim(4000 + i, 1).size, 1)
            let frame = ServiceFrame("event", token, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: "{\"deliveryId\":\"${deliveryId}\",\"eventId\":\"${eventId}\",\"attemptToken\":\"${token}\"}")
            @Expect(boundaryQueue.markAwaitingHost(deliveryId, eventId, token, encodeServiceFrame(frame)).ok, true)
            if (i < 130) { @Expect(boundaryQueue.markHostAdmitted(deliveryId, eventId, token).ok, true) }
        }
        @Expect(boundaryQueue.countByStatus("awaiting-host"), 131)
        let boundaryRuntime = RuntimeContainer(boundaryConfig)
        let overflowToken = "boundary-event-130::1"
        let queueFull = ServiceFrame("response", "queue-full", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: overflowToken, payload: encodeGcmEventAckPayload(GcmEventAck("1.0", "boundary-130", "boundary-event-130", overflowToken, "admission", "queue_full")))
        @Expect(handleGcmPluginInputLineWithJobs(encodeServiceFrame(queueFull).trimAscii(), boundaryConfig, boundaryRuntime, MonitorState(), GcmScanJobStore(maxConcurrent: 1), webhookQueue: Some<WebhookQueue>(boundaryQueue)).frame.frameType, "")
        @Expect(boundaryQueue.findStatus("boundary-130"), "pending")
        let retryClaim = boundaryQueue.claim(DateTime.now().toUnixTimeStamp().toMilliseconds() + 5000, 1)[0]
        @Expect(retryClaim.deliveryId, "boundary-130")
        let retryToken = "boundary-event-130::2"
        let retryBoundaryFrame = ServiceFrame("event", retryToken, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: retryToken, payload: "{\"deliveryId\":\"boundary-130\",\"eventId\":\"boundary-event-130\",\"attemptToken\":\"boundary-event-130::2\"}")
        @Expect(boundaryQueue.markAwaitingHost("boundary-130", "boundary-event-130", retryToken, encodeServiceFrame(retryBoundaryFrame)).ok, true)
        @Expect(boundaryQueue.markHostAdmitted("boundary-130", "boundary-event-130", retryToken).ok, true)
        @Expect(boundaryQueue.markHostCompleted("boundary-130", "boundary-event-130", retryToken).ok, true)
        @Expect(boundaryQueue.findStatus("boundary-130"), "processed")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s1bN1RecoveryPrefersAwaitingAndIsolatesCorruptFrames(): Unit {
        let dir = tempDir("gcm-s1b-recovery")
        let queue = WebhookQueue(dir.join("queue").toString())
        @Expect(queue.enqueue(GitCodeWebhookDelivery("overlap", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let frame = ServiceFrame("event", "overlap::1", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "overlap::1", payload: "{\"deliveryId\":\"overlap\",\"eventId\":\"e\",\"attemptToken\":\"overlap::1\"}")
        @Expect(queue.markAwaitingHost("overlap", "e", "overlap::1", encodeServiceFrame(frame)).ok, true)
        File.writeTo(Path(queue.statusPath("processing", "overlap")), webhookDeliveryToJson(GitCodeWebhookDelivery("overlap", "main", "Issue Hook", 1000, "body", "", "processing", 0, "", 0, "ip")).toJsonString().toArray())
        @Expect(queue.recoverAwaitingHost().ok, true)
        @Expect(queue.findStatus("overlap"), "pending")
        @Expect(queue.countByStatus("processing"), 0)

        @Expect(queue.enqueue(GitCodeWebhookDelivery("corrupt", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let corruptFrame = ServiceFrame("event", "corrupt::1", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "corrupt::1", payload: "{\"deliveryId\":\"corrupt\",\"eventId\":\"e\",\"attemptToken\":\"corrupt::1\"}")
        @Expect(queue.markAwaitingHost("corrupt", "e", "corrupt::1", encodeServiceFrame(corruptFrame)).ok, true)
        let corrupt = queue.loadDelivery("corrupt").getOrThrow()
        File.writeTo(Path(corrupt.hostFramePath), [0xff])
        @Expect(queue.recoverAwaitingHost().ok, true)
        @Expect(queue.findStatus("corrupt"), "dead-letter")

        @Expect(queue.enqueue(GitCodeWebhookDelivery("complete-window", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let completeFrame = ServiceFrame("event", "complete-event::1", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "complete-event::1", payload: "{\"deliveryId\":\"complete-window\",\"eventId\":\"complete-event\",\"attemptToken\":\"complete-event::1\"}")
        @Expect(queue.markAwaitingHost("complete-window", "complete-event", "complete-event::1", encodeServiceFrame(completeFrame)).ok, true)
        let completing = queue.loadDelivery("complete-window").getOrThrow()
        File.writeTo(Path(queue.statusPath("processed", "complete-window")), webhookDeliveryToJson(completing.withStatus("processed", processedEventId: "complete-event", admissionState: "completed")).toJsonString().toArray())
        @Expect(queue.recoverAwaitingHost().ok, true)
        @Expect(queue.findStatus("complete-window"), "processed")
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(exists(Path(completing.hostFramePath)), false)

        @Expect(queue.enqueue(GitCodeWebhookDelivery("retry-window", "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
        @Expect(queue.claim(1000, 1).size, 1)
        let retryFrame = ServiceFrame("event", "retry-event::1", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "retry-event::1", payload: "{\"deliveryId\":\"retry-window\",\"eventId\":\"retry-event\",\"attemptToken\":\"retry-event::1\"}")
        @Expect(queue.markAwaitingHost("retry-window", "retry-event", "retry-event::1", encodeServiceFrame(retryFrame)).ok, true)
        let retrying = queue.loadDelivery("retry-window").getOrThrow()
        File.writeTo(Path(queue.statusPath("pending", "retry-window")), webhookDeliveryToJson(retrying.withStatus("pending", admissionState: "retry", nextAttemptAtMs: 2000)).toJsonString().toArray())
        @Expect(queue.recoverAwaitingHost().ok, true)
        @Expect(queue.findStatus("retry-window"), "pending")
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(exists(Path(retrying.hostFramePath)), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s1bP1CompletesOneHundredEightUniqueDeliveriesExactlyOnce(): Unit {
        let dir = tempDir("gcm-s1b-108")
        try {
            let config = enabledConfig(dir.join("queue").toString())
            let queue = WebhookQueue(config.webhook.queueDir)
            let expected = HashSet<String>()
            for (i in 0..108) {
                let deliveryId = "delivery-${i}"
                let eventId = "gitcode:cangjie/compiler:pr:${1000 + i}"
                expected.add(eventId)
                @Expect(queue.enqueue(GitCodeWebhookDelivery(deliveryId, "main", "Merge Request Hook", 1000 + i, "body", "", "pending", 0, "", 0, "ip"), s5LifecyclePayload(1000 + i, "s1b-${i}").toArray()).ok, true)
            }
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let state = MonitorState()
            let sink = GcmMemoryLineSink()
            let writer = GcmPluginStdioWriter(sink)
            let mono = AtomicInt64(0)
            let sender = writer.ensureHostSender(queue, config.webhook.processor, clock: Some<() -> Int64>({ => mono.load() }))
            let emitted = HashSet<String>()
            let jobs = GcmScanJobStore(maxConcurrent: 1)
            // Preserve all108 identities and completion checks while respecting the new send window.
            for (i in 0..108) {
                mono.store(i * 500)
                let batch = processWebhookBatch(config, runtime, state, queue, nowMs: 5000 + i * 500, maxItems: 108, eventWriter: Some<GcmPluginStdioWriter>(writer))
                @Expect(batch.ok, true)
                @Expect(batch.claimed <= 2, true)
                @Expect(sender.flow.snapshot().windowCount <= 2, true)
                @Expect(sender.flow.snapshot().windowBytes <= 524288, true)
                let lines = sink.snapshot()
                @Expect(lines.size, i + 1)
                let line = lines[i]
                let decoded = decodeServiceFrame(line)
                @Expect(decoded.ok, true)
                let payload = JsonValue.fromStr(decoded.frame.payload).asObject()
                let deliveryId = firstJsonString(payload, ["deliveryId"])
                let eventId = firstJsonString(payload, ["eventId"])
                let token = firstJsonString(payload, ["attemptToken"])
                @Expect(decoded.frame.correlationId, token)
                @Expect(expected.contains(eventId), true)
                @Expect(emitted.contains(eventId), false)
                emitted.add(eventId)
                let admission = ServiceFrame("response", "admission-${deliveryId}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, token, "admission", "accepted")))
                @Expect(handleGcmPluginInputLineWithJobs(encodeServiceFrame(admission).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue)).frame.frameType, "")
                let completion = ServiceFrame("request", "completion-${deliveryId}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: "confirm-${deliveryId}", payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, token, "completion", "completed")))
                let confirmation = handleGcmPluginInputLineWithJobs(encodeServiceFrame(completion).trimAscii(), config, runtime, state, jobs, webhookQueue: Some<WebhookQueue>(queue))
                @Expect(confirmation.frame.frameType, "response")
                @Expect(confirmation.frame.payload.contains("\"status\":\"host_completed\""), true)
            }
            @Expect(sink.snapshot().size, 108)
            @Expect(emitted.size, expected.size)
            @Expect(queue.countByStatus("processed"), 108)
            @Expect(queue.countByStatus("pending"), 0)
            @Expect(queue.countByStatus("processing"), 0)
            @Expect(queue.countByStatus("awaiting-host"), 0)
        } finally { remove(dir, recursive: true) }
    }
    @TestCase
    public func s2U1CancelledAndRetryAcksReturnThirtyDeliveriesToPending(): Unit {
        let dir = tempDir("gcm-s2-u1-cancelled-retry")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let jobs = GcmScanJobStore(maxConcurrent: 1)
        for (i in 0..30) {
            let deliveryId = "s2-u1-${i}"
            let eventId = "s2-u1-event-${i}"
            let attemptToken = "s2-u1-token-${i}"
            this.queueAwaitingHostDelivery(queue, deliveryId, eventId, attemptToken, receivedAtMs: 1000 + i, admitted: i % 2 == 0)
            let ackStatus = if (i % 2 == 0) { "cancelled" } else { "retry" }
            let ack = ServiceFrame(
                "response",
                "s2-u1-ack-${i}",
                GCM_SERVICE_PLUGIN_ID,
                method: "emitCapabilityEvent",
                capabilityId: "gitcode.event.accepted",
                correlationId: attemptToken,
                payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, attemptToken, "admission", ackStatus))
            )
            let consumed = handleGcmPluginInputLineWithJobs(
                encodeServiceFrame(ack).trimAscii(),
                config,
                runtime,
                state,
                jobs,
                webhookQueue: Some<WebhookQueue>(queue)
            )
            @Expect(consumed.ok, true)
            @Expect(consumed.frame.frameType, "")
        }
        @Expect(queue.countByStatus("pending"), 30)
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processing"), 0)
        @Expect(queue.countByStatus("processed"), 0)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func s2P1ShutdownKeepsTwelveCompletedDeliveriesTerminal(): Unit {
        let dir = tempDir("gcm-s2-p1-completed-shutdown")
        let config = enabledConfig(dir.join("queue").toString())
        config.statePath = dir.join("state.json").toString()
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        for (i in 0..12) {
            let deliveryId = "s2-p1-completed-${i}"
            let eventId = "s2-p1-event-${i}"
            let attemptToken = "s2-p1-token-${i}"
            this.queueAwaitingHostDelivery(queue, deliveryId, eventId, attemptToken, receivedAtMs: 2000 + i)
            let delivery = queue.loadDelivery(deliveryId).getOrThrow()
            let line = try { String.fromUtf8(File.readFrom(Path(delivery.hostFramePath))) } catch (_: Exception) { "" }
            this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, line)
        }
        @Expect(queue.countByStatus("processed"), 12)
        @Expect(queue.countByStatus("awaiting-host"), 0)
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let listener = WebhookHttpServerRuntime(config, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "s2-p1-session", 901, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let instance = GcmPluginRuntimeInstance(
            runtime,
            state,
            Some<String>(leasePath),
            None<GcmPluginLeaseHeartbeatRuntime>,
            loop,
            listener,
            leaseIdentity: Some<GcmPluginLease>(lease)
        )
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            let stopped = shutdownGcmPluginRuntime(instance, reason: "s2_p1_completed", timeoutMs: 1000)
            @Expect(stopped.ok, true)
            @Expect(stopped.status, "stopped")
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
            @Expect(queue.countByStatus("processed"), 12)
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(queue.countByStatus("pending"), 0)
        } finally {
            let _ = loop.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2N1TimedOutShutdownRecoversAdmittedDeliveryAndFencesOldAck(): Unit {
        let dir = tempDir("gcm-s2-n1-timeout-restart")
        let config = enabledConfig(dir.join("queue").toString())
        config.statePath = dir.join("state.json").toString()
        let queue = WebhookQueue(config.webhook.queueDir)
        let deliveryId = "s2-n1-delivery"
        let eventId = "s2-n1-event"
        let oldToken = "s2-n1-token-1"
        this.queueAwaitingHostDelivery(queue, deliveryId, eventId, oldToken, admitted: true)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let latch = GcmWebhookShutdownLatch()
        let loop = WebhookProcessorLoopRuntime(
            config,
            runtime,
            state,
            queue,
            idleSleepMs: 1,
            beforeTickForTest: Some<() -> Unit>({=> latch.block()})
        )
        let listener = WebhookHttpServerRuntime(config, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "s2-n1-session", 902, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let instance = GcmPluginRuntimeInstance(
            runtime,
            state,
            Some<String>(leasePath),
            None<GcmPluginLeaseHeartbeatRuntime>,
            loop,
            listener,
            leaseIdentity: Some<GcmPluginLease>(lease)
        )
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            loop.start()
            @Expect(gcmWebhookWaitUntil({ => latch.hasEntered() }), true)
            let timedOut = shutdownGcmPluginRuntime(instance, reason: "s2_n1_timeout", timeoutMs: 20)
            @Expect(timedOut.ok, false)
            @Expect(timedOut.processorStatus, "processor_stop_timeout")
            @Expect(readGcmPluginLease(leasePath).lease.state, "running")
            @Expect(queue.countByStatus("awaiting-host"), 1)
            @Expect(queue.countByStatus("pending"), 0)

            latch.release()
            let settled = shutdownGcmPluginRuntime(instance, reason: "s2_n1_retry", timeoutMs: 1000)
            @Expect(settled.ok, true)
            @Expect(settled.status, "stopped")
            @Expect(readGcmPluginLease(leasePath).lease.state, "stopped")
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(queue.countByStatus("pending"), 1)

            let staleCompletion = ServiceFrame(
                "response",
                "s2-n1-stale",
                GCM_SERVICE_PLUGIN_ID,
                method: "emitCapabilityEvent",
                capabilityId: "gitcode.event.accepted",
                correlationId: oldToken,
                payload: encodeGcmEventAckPayload(GcmEventAck("1.0", deliveryId, eventId, oldToken, "completion", "completed"))
            )
            let stale = handleGcmPluginInputLineWithJobs(
                encodeServiceFrame(staleCompletion).trimAscii(),
                config,
                runtime,
                state,
                GcmScanJobStore(maxConcurrent: 1),
                webhookQueue: Some<WebhookQueue>(queue)
            )
            @Expect(stale.ok, false)
            @Expect(stale.frame.frameType, "")
            @Expect(queue.countByStatus("pending"), 1)

            let sink = GcmMemoryLineSink()
            let restarted = processWebhookBatch(
                config,
                runtime,
                state,
                queue,
                nowMs: 5000,
                maxItems: 1,
                eventWriter: Some<GcmPluginStdioWriter>(GcmPluginStdioWriter(sink))
            )
            @Expect(restarted.claimed, 1)
            @Expect(sink.lines.size, 1)
            let retriedFrame = decodeServiceFrame(sink.lines[0])
            @Expect(retriedFrame.ok, true)
            @Expect(retriedFrame.frame.correlationId == oldToken, false)
            this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
            @Expect(queue.countByStatus("processed"), 1)
            @Expect(queue.countByStatus("awaiting-host"), 0)
            @Expect(queue.countByStatus("pending"), 0)
        } finally {
            latch.release()
            let _ = loop.stop(timeoutMs: 500)
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2N1QueueRecoveryFailureKeepsLeaseRunning(): Unit {
        let dir = tempDir("gcm-s2-n1-recovery-failure")
        let config = enabledConfig(dir.join("queue").toString())
        config.statePath = dir.join("state.json").toString()
        let queue = WebhookQueue(config.webhook.queueDir)
        Directory.create(Path(config.webhook.queueDir), recursive: true)
        let awaitingPath = Path(config.webhook.queueDir).join("awaiting-host")
        try { remove(awaitingPath, recursive: true) } catch (_: Exception) { () }
        File.writeTo(awaitingPath, "not-a-directory".toArray())
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let loop = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        let listener = WebhookHttpServerRuntime(config, queue)
        let leasePath = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "s2-n1-recovery-failed", 903, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let instance = GcmPluginRuntimeInstance(
            runtime,
            state,
            Some<String>(leasePath),
            None<GcmPluginLeaseHeartbeatRuntime>,
            loop,
            listener,
            leaseIdentity: Some<GcmPluginLease>(lease)
        )
        try {
            @Expect(writeGcmPluginLease(leasePath, lease).ok, true)
            let failed = shutdownGcmPluginRuntime(instance, reason: "s2_n1_recovery_failed", timeoutMs: 1000)
            @Expect(failed.ok, false)
            @Expect(failed.status, "cleanup_pending")
            @Expect(failed.processorStatus, "processor_queue_recovery_failed")
            @Expect(failed.stateStatus, "cleanup_pending")
            @Expect(failed.leaseStatus, "cleanup_pending")
            @Expect(readGcmPluginLease(leasePath).lease.state, "running")
        } finally {
            let _ = listener.stop(timeoutMs: 500)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    private func reviewFactsIssuePayload(email!: String = "alice@example.com", action!: String = "open", body!: String = "details"): String {
        "{" +
            "\"object_kind\":\"issue\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/cangjie_tools\"}," +
            "\"object_attributes\":{\"iid\":71,\"action\":\"${action}\",\"title\":\"[Bug]: parser\",\"description\":\"${body}\",\"url\":\"https://gitcode.com/Cangjie/cangjie_tools/issues/71\"}," +
            "\"user\":{\"name\":\"Alice\",\"username\":\"alice\",\"email\":\"${email}\",\"html_url\":\"https://gitcode.com/alice\"}" +
            "}"
    }

    private func reviewFactsIssuePayloadWithoutEmail(): String {
        "{" +
            "\"object_kind\":\"issue\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/cangjie_tools\"}," +
            "\"object_attributes\":{\"iid\":71,\"action\":\"open\",\"title\":\"[Bug]: parser\",\"description\":\"details\",\"url\":\"https://gitcode.com/Cangjie/cangjie_tools/issues/71\"}," +
            "\"user\":{\"name\":\"Alice\",\"username\":\"alice\",\"html_url\":\"https://gitcode.com/alice\"}" +
        "}"
    }

    private func auditContains(state: MonitorState, status: String, reason!: String = ""): Bool {
        for (audit in state.audit) {
            if (audit.status == status && (reason.isEmpty() || audit.reason == reason)) {
                return true
            }
        }
        false
    }

    private func scopedIssuePayload(authorId: String, authorUsername: String, authorEmail: String, actorId!: String = "900000", actorUsername!: String = "reviewer", actorEmail!: String = "reviewer@example.com"): String {
        "{" +
            "\"object_kind\":\"issue\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"object_attributes\":{\"iid\":4,\"action\":\"open\",\"title\":\"Need help\",\"description\":\"please check\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4\",\"author\":{\"id\":${authorId},\"username\":\"${authorUsername}\",\"email\":\"${authorEmail}\",\"web_url\":\"https://gitcode.com/${authorUsername}\"}}," +
            "\"user\":{\"id\":${actorId},\"username\":\"${actorUsername}\",\"email\":\"${actorEmail}\",\"web_url\":\"https://gitcode.com/${actorUsername}\"}" +
            "}"
    }

    private func scopedPrPayload(targetId: String, targetUsername: String, targetEmail: String, actorId!: String = "856442", actorUsername!: String = "l3gi0n", actorEmail!: String = "huxiaoming6@huawei.com"): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"merge_request\":{\"iid\":8,\"author_id\":${targetId},\"author\":{\"id\":${targetId},\"username\":\"${targetUsername}\",\"email\":\"${targetEmail}\"},\"title\":\"PR title\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\"}," +
            "\"object_attributes\":{\"iid\":8,\"action\":\"open\",\"author_id\":${targetId},\"author\":{\"id\":${targetId},\"username\":\"${targetUsername}\",\"email\":\"${targetEmail}\"},\"title\":\"PR title\",\"description\":\"body\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/8\"}," +
            "\"user\":{\"id\":${actorId},\"username\":\"${actorUsername}\",\"email\":\"${actorEmail}\"}" +
        "}"
    }

    private func scopedIssuePayloadMissingTarget(actorId!: String = "856442", actorUsername!: String = "l3gi0n", actorEmail!: String = "huxiaoming6@huawei.com"): String {
        "{" +
            "\"object_kind\":\"issue\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"object_attributes\":{\"iid\":5,\"action\":\"open\",\"title\":\"Need help\",\"description\":\"please check\",\"url\":\"https://gitcode.com/Cangjie/community/issues/5\"}," +
            "\"user\":{\"id\":${actorId},\"username\":\"${actorUsername}\",\"email\":\"${actorEmail}\",\"web_url\":\"https://gitcode.com/${actorUsername}\"}" +
            "}"
    }

    private func scopedPrPayloadMissingTarget(actorId!: String = "856442", actorUsername!: String = "l3gi0n", actorEmail!: String = "huxiaoming6@huawei.com"): String {
        "{" +
            "\"object_kind\":\"merge_request\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"merge_request\":{\"iid\":9,\"title\":\"PR title\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/9\"}," +
            "\"object_attributes\":{\"iid\":9,\"action\":\"open\",\"title\":\"PR title\",\"description\":\"body\",\"url\":\"https://gitcode.com/Cangjie/community/pulls/9\"}," +
            "\"user\":{\"id\":${actorId},\"username\":\"${actorUsername}\",\"email\":\"${actorEmail}\"}" +
        "}"
    }

    private func issue4NotePayload(commentId!: String = "9001", note!: String = "natural comment"): String {
        "{" +
            "\"object_kind\":\"note\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"issue\":{\"iid\":4,\"author_id\":707874,\"author\":{\"id\":707874,\"username\":\"Leporide\",\"email\":\"leporide@example.com\"},\"title\":\"Issue 4\",\"description\":\"body\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4\"}," +
            "\"object_attributes\":{\"id\":${commentId},\"author_id\":856442,\"note\":\"${note}\",\"noteable_type\":\"Issue\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4#note_${commentId}\"}," +
            "\"user\":{\"id\":856442,\"username\":\"l3gi0n\",\"email\":\"huxiaoming6@huawei.com\",\"web_url\":\"https://gitcode.com/l3gi0n\"}" +
            "}"
    }

    private func issue4NotePayloadMissingTarget(commentId!: String = "9010", note!: String = "natural comment"): String {
        "{" +
            "\"object_kind\":\"note\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"issue\":{\"iid\":4,\"title\":\"Issue 4\",\"description\":\"body\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4\"}," +
            "\"object_attributes\":{\"id\":${commentId},\"author_id\":856442,\"note\":\"${note}\",\"noteable_type\":\"Issue\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4#note_${commentId}\"}," +
            "\"user\":{\"id\":856442,\"username\":\"l3gi0n\",\"email\":\"huxiaoming6@huawei.com\",\"web_url\":\"https://gitcode.com/l3gi0n\"}" +
            "}"
    }

    private func issue4NotePayloadWithoutUrl(commentId!: String = "9020", note!: String = "natural comment"): String {
        "{" +
            "\"object_kind\":\"note\"," +
            "\"project\":{\"path_with_namespace\":\"Cangjie/community\"}," +
            "\"issue\":{\"iid\":4,\"author_id\":707874,\"author\":{\"id\":707874,\"username\":\"Leporide\",\"email\":\"leporide@example.com\"},\"title\":\"Issue 4\",\"description\":\"body\",\"url\":\"https://gitcode.com/Cangjie/community/issues/4\"}," +
            "\"object_attributes\":{\"id\":${commentId},\"author_id\":999999,\"note\":\"${note}\",\"noteable_type\":\"Issue\"}," +
            "\"user\":{\"id\":999999,\"username\":\"external\",\"email\":\"external@example.com\",\"web_url\":\"https://gitcode.com/external\"}" +
            "}"
    }

    private func processOnePayload(config: MonitorConfig, payload: String, eventName: String): (MonitorState, GcmMemoryLineSink, WebhookBatchResult, WebhookQueue, RuntimeContainer) {
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("delivery-${hashRawPayload(payload)}", "main", eventName, 1000, hashRawPayload(payload), "", "pending", 0, "", 0, "ip"), payload.toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = runtime.store.load()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))
        (state, sink, result, queue, runtime)
    }

    @TestCase
    public func p1SubjectsExtractByScopeAndClassifyWithoutScopeBleed(): Unit {
        // T-P1-P-001, T-P1-P-002, T-P1-N-001, T-P3-B-001
        let issueSubjects = extractWebhookSubjectSet(
            JsonValue.fromStr(scopedIssuePayload("856442", "l3gi0n", "huxiaoming6@huawei.com")).asObject())
        @Expect(issueSubjects.targetAuthor.isSome(), true)
        @Expect(issueSubjects.eventActor.isSome(), true)
        @Expect(issueSubjects.commentAuthor.isNone(), true)
        match (issueSubjects.targetAuthor) {
            case Some(author) =>
                @Expect(author.id, "856442")
                @Expect(author.login, "l3gi0n")
                @Expect(author.emails[0], "huxiaoming6@huawei.com")
            case None => @Expect(true, false)
        }

        let prSubjects = extractWebhookSubjectSet(
            JsonValue.fromStr(scopedPrPayload("707874", "target", "target@example.com")).asObject())
        let prPolicy = AuthorPolicyConfig()
        prPolicy.recordOnlyEnabled = true
        prPolicy.targetAuthorRule.emails = ["target@example.com"]
        let prDecision = classifyRecordOnlySubjects(prSubjects, prPolicy)
        @Expect(prDecision.decision, "record_only")
        @Expect(prDecision.reason, "record_only_target_author_email")

        let noteSubjects = extractWebhookSubjectSet(JsonValue.fromStr(issue4NotePayload()).asObject())
        match (noteSubjects.commentAuthor) {
            case Some(author) =>
                @Expect(author.id, "856442")
                @Expect(author.login, "l3gi0n")
            case None => @Expect(true, false)
        }
        match (noteSubjects.targetAuthor) {
            case Some(author) =>
                @Expect(author.id, "707874")
                @Expect(author.login.toAsciiLower(), "leporide")
            case None => @Expect(true, false)
        }
        let targetOnly = AuthorPolicyConfig()
        targetOnly.recordOnlyEnabled = true
        targetOnly.targetAuthorRule.ids = ["856442"]
        @Expect(classifyRecordOnlySubjects(noteSubjects, targetOnly).decision, "process")
        @Expect(classifyRecordOnlySubjects(noteSubjects, targetOnly).missingDiagnostics.contains("target_subject_missing"), false)

        let missingTargetSubjects = extractWebhookSubjectSet(
            JsonValue.fromStr(issue4NotePayloadMissingTarget()).asObject())
        @Expect(missingTargetSubjects.targetAuthor.isNone(), true)
        @Expect(missingTargetSubjects.commentAuthor.isSome(), true)
        let missingPolicy = AuthorPolicyConfig()
        missingPolicy.recordOnlyEnabled = true
        missingPolicy.commentAuthorRule.ids = ["856442"]
        missingPolicy.targetAuthorRule.ids = ["707874"]
        let missingDecision = classifyRecordOnlySubjects(missingTargetSubjects, missingPolicy)
        @Expect(missingDecision.decision, "record_only")
        @Expect(missingDecision.reason, "record_only_comment_author_id")
        @Expect(missingDecision.missingDiagnostics.contains("target_subject_missing"), true)

        let missingIssueSubjects = extractWebhookSubjectSet(
            JsonValue.fromStr(scopedIssuePayloadMissingTarget()).asObject())
        @Expect(missingIssueSubjects.targetAuthor.isNone(), true)
        @Expect(missingIssueSubjects.eventActor.isSome(), true)
        let issueTargetPolicy = AuthorPolicyConfig()
        issueTargetPolicy.recordOnlyEnabled = true
        issueTargetPolicy.targetAuthorRule.ids = ["856442"]
        let missingIssueDecision = classifyRecordOnlySubjects(missingIssueSubjects, issueTargetPolicy)
        @Expect(missingIssueDecision.decision, "process")
        @Expect(missingIssueDecision.missingDiagnostics.contains("target_subject_missing"), true)

        let missingPrSubjects = extractWebhookSubjectSet(JsonValue.fromStr(scopedPrPayloadMissingTarget()).asObject())
        @Expect(missingPrSubjects.targetAuthor.isNone(), true)
        @Expect(missingPrSubjects.eventActor.isSome(), true)
        let missingPrDecision = classifyRecordOnlySubjects(missingPrSubjects, issueTargetPolicy)
        @Expect(missingPrDecision.decision, "process")
        @Expect(missingPrDecision.missingDiagnostics.contains("target_subject_missing"), true)
    }

    @TestCase
    public func p0p1p3p7ScopedRecordOnlyProcessorAcceptsOnlyWhenRulesDoNotMatch(): Unit {
        // T-P0-P-001, T-P0-N-001, T-P1-P-003, T-P1-P-004, T-P1-N-002, T-P3-U-001, T-P3-N-001, T-P7-E2E-001, T-P7-E2E-002, T-P7-E2E-005
        let commentIdConfigDir = tempDir("gcm-p1-comment-id-record-only")
        let commentIdConfig = enabledConfig(commentIdConfigDir.join("queue").toString())
        commentIdConfig.authorPolicy.recordOnlyEnabled = true
        commentIdConfig.authorPolicy.commentAuthorRule.ids = ["856442"]
        let (commentState, commentSink, commentResult, _, _) = processOnePayload(commentIdConfig, issue4NotePayload(), "Note Hook")
        @Expect(commentResult.processed, 1)
        @Expect(commentSink.lines.size, 0)
        @Expect(auditContains(commentState, "record_only", reason: "record_only_comment_author_id"), true)
        @Expect(commentState.audit[0].reason.contains("huxiaoming6@huawei.com"), false)
        @Expect(webhookStatusPayload(commentIdConfig, WebhookQueue(commentIdConfig.webhook.queueDir), state: Some<MonitorState>(commentState)).contains("\"recordOnlyCommentAuthorCount\":1"), true)
        try { remove(commentIdConfigDir, recursive: true) } catch (_: Exception) { () }

        let issueMissingDir = tempDir("gcm-p1-issue-target-missing")
        let issueMissingConfig = enabledConfig(issueMissingDir.join("queue").toString())
        issueMissingConfig.authorPolicy.recordOnlyEnabled = true
        issueMissingConfig.authorPolicy.targetAuthorRule.ids = ["856442"]
        let (issueMissingState, issueMissingSink, issueMissingResult, issueMissingQueue, issueMissingRuntime) = processOnePayload(issueMissingConfig, scopedIssuePayloadMissingTarget(), "Issue Hook")
        @Expect(issueMissingResult.processed, 0)
        @Expect(issueMissingQueue.countByStatus("awaiting-host"), 1)
        @Expect(issueMissingQueue.countByStatus("processed"), 0)
        @Expect(issueMissingSink.lines.size, 1)
        @Expect(auditContains(issueMissingState, "record_only"), false)
        this.completeAcceptedFrameThroughHostAck(issueMissingConfig, issueMissingRuntime, issueMissingState, issueMissingQueue, issueMissingSink.lines[0])
        @Expect(issueMissingQueue.countByStatus("awaiting-host"), 0)
        @Expect(issueMissingQueue.countByStatus("processed"), 1)
        try { remove(issueMissingDir, recursive: true) } catch (_: Exception) { () }

        let legacyNoteDir = tempDir("gcm-legacy-domain-note-comment")
        let legacyNoteConfig = enabledConfig(legacyNoteDir.join("queue").toString())
        legacyNoteConfig.authorPolicy.recordOnlyEnabled = true
        legacyNoteConfig.authorPolicy.recordOnlyEmailDomains = ["@huawei.com"]
        legacyNoteConfig.authorPolicy.targetAuthorRule.emailDomains = ["@huawei.com"]
        let (legacyNoteState, legacyNoteSink, legacyNoteResult, legacyNoteQueue, legacyNoteRuntime) = processOnePayload(legacyNoteConfig, issue4NotePayload(commentId: "9011"), "Note Hook")
        @Expect(legacyNoteResult.processed, 0)
        @Expect(legacyNoteQueue.countByStatus("awaiting-host"), 1)
        @Expect(legacyNoteQueue.countByStatus("processed"), 0)
        @Expect(legacyNoteSink.lines.size, 1)
        @Expect(auditContains(legacyNoteState, "record_only"), false)
        this.completeAcceptedFrameThroughHostAck(legacyNoteConfig, legacyNoteRuntime, legacyNoteState, legacyNoteQueue, legacyNoteSink.lines[0])
        @Expect(legacyNoteQueue.countByStatus("awaiting-host"), 0)
        @Expect(legacyNoteQueue.countByStatus("processed"), 1)
        try { remove(legacyNoteDir, recursive: true) } catch (_: Exception) { () }

        let missingTargetDir = tempDir("gcm-p3-missing-target-record-only")
        let missingTargetConfig = enabledConfig(missingTargetDir.join("queue").toString())
        missingTargetConfig.authorPolicy.recordOnlyEnabled = true
        missingTargetConfig.authorPolicy.commentAuthorRule.ids = ["856442"]
        missingTargetConfig.authorPolicy.targetAuthorRule.ids = ["707874"]
        let (missingTargetState, missingTargetSink, missingTargetResult, _, _) = processOnePayload(missingTargetConfig, issue4NotePayloadMissingTarget(), "Note Hook")
        @Expect(missingTargetResult.processed, 1)
        @Expect(missingTargetSink.lines.size, 0)
        @Expect(auditContains(missingTargetState, "record_only", reason: "record_only_comment_author_id"), true)
        @Expect(missingTargetState.audit[0].requestId.contains("target_subject_missing"), true)
        @Expect(missingTargetState.audit[0].requestId.contains("huxiaoming6@huawei.com"), false)
        try { remove(missingTargetDir, recursive: true) } catch (_: Exception) { () }

        let commentEmailDir = tempDir("gcm-p1-comment-email-record-only")
        let commentEmailConfig = enabledConfig(commentEmailDir.join("queue").toString())
        commentEmailConfig.authorPolicy.recordOnlyEnabled = true
        commentEmailConfig.authorPolicy.commentAuthorRule.emails = ["huxiaoming6@huawei.com"]
        let (emailState, emailSink, _, _, _) = processOnePayload(commentEmailConfig, issue4NotePayload(commentId: "9002"), "Note Hook")
        @Expect(emailSink.lines.size, 0)
        @Expect(auditContains(emailState, "record_only", reason: "record_only_comment_author_email"), true)
        @Expect(emailState.audit[0].requestId.contains("huxiaoming6@huawei.com"), false)
        try { remove(commentEmailDir, recursive: true) } catch (_: Exception) { () }

        let targetEmailDir = tempDir("gcm-p1-target-email-record-only")
        let targetEmailConfig = enabledConfig(targetEmailDir.join("queue").toString())
        targetEmailConfig.authorPolicy.recordOnlyEnabled = true
        targetEmailConfig.authorPolicy.targetAuthorRule.emails = ["target@example.com"]
        let (targetState, targetSink, _, _, _) = processOnePayload(targetEmailConfig, scopedPrPayload("707874", "target", "target@example.com"), "Merge Request Hook")
        @Expect(targetSink.lines.size, 0)
        @Expect(auditContains(targetState, "record_only", reason: "record_only_target_author_email"), true)
        try { remove(targetEmailDir, recursive: true) } catch (_: Exception) { () }

        let domainCounterDir = tempDir("gcm-p3-domain-counters")
        let targetDomainConfig = enabledConfig(domainCounterDir.join("target").toString())
        targetDomainConfig.authorPolicy.recordOnlyEnabled = true
        targetDomainConfig.authorPolicy.targetAuthorRule.emailDomains = ["@example.com"]
        let (targetDomainState, _, _, _, _) = processOnePayload(targetDomainConfig, scopedPrPayload("707874", "target", "target@example.com"), "Merge Request Hook")
        let targetDomainStatus = webhookStatusPayload(targetDomainConfig, WebhookQueue(targetDomainConfig.webhook.queueDir), state: Some<MonitorState>(targetDomainState))
        @Expect(auditContains(targetDomainState, "record_only", reason: "record_only_target_author_email_domain"), true)
        @Expect(targetDomainStatus.contains("\"recordOnlyTargetAuthorCount\":1"), true)

        let commentDomainConfig = enabledConfig(domainCounterDir.join("comment").toString())
        commentDomainConfig.authorPolicy.recordOnlyEnabled = true
        commentDomainConfig.authorPolicy.commentAuthorRule.emailDomains = ["@huawei.com"]
        let (commentDomainState, _, _, _, _) = processOnePayload(commentDomainConfig, issue4NotePayload(commentId: "9012"), "Note Hook")
        let commentDomainStatus = webhookStatusPayload(commentDomainConfig, WebhookQueue(commentDomainConfig.webhook.queueDir), state: Some<MonitorState>(commentDomainState))
        @Expect(auditContains(commentDomainState, "record_only", reason: "record_only_comment_author_email_domain"), true)
        @Expect(commentDomainStatus.contains("\"recordOnlyCommentAuthorCount\":1"), true)
        try { remove(domainCounterDir, recursive: true) } catch (_: Exception) { () }

        let acceptedDir = tempDir("gcm-p1-accepted-no-match")
        let acceptedConfig = enabledConfig(acceptedDir.join("queue").toString())
        acceptedConfig.authorPolicy.recordOnlyEnabled = true
        acceptedConfig.authorPolicy.commentAuthorRule.ids = ["999999"]
        let (acceptedState, acceptedSink, acceptedResult, acceptedQueue, acceptedRuntime) = processOnePayload(acceptedConfig, issue4NotePayload(commentId: "9003"), "Note Hook")
        @Expect(acceptedResult.processed, 0)
        @Expect(acceptedQueue.countByStatus("awaiting-host"), 1)
        @Expect(acceptedQueue.countByStatus("processed"), 0)
        @Expect(acceptedSink.lines.size, 1)
        @Expect(decodeServiceFrame(acceptedSink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
        @Expect(auditContains(acceptedState, "record_only"), false)
        this.completeAcceptedFrameThroughHostAck(acceptedConfig, acceptedRuntime, acceptedState, acceptedQueue, acceptedSink.lines[0])
        @Expect(acceptedQueue.countByStatus("awaiting-host"), 0)
        @Expect(acceptedQueue.countByStatus("processed"), 1)
        @Expect(webhookStatusPayload(acceptedConfig, WebhookQueue(acceptedConfig.webhook.queueDir), state: Some<MonitorState>(acceptedState)).contains("\"selfEchoIgnoredCount\":0"), true)
        try { remove(acceptedDir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p2p3p7WritebackLedgerSuppressesSelfEchoWithoutBodyLeakOrFalsePositive(): Unit {
        // T-P2-U-001, T-P2-B-001, T-P2-P-001, T-P2-N-001, T-P3-P-001, T-P7-E2E-004
        let dir = tempDir("gcm-p2-ledger")
        let config = enabledConfig(dir.join("queue").toString())
        let ledgerPath = writebackLedgerPathForConfig(config)
        let body = "natural comment"
        let recorded = recordWriteback(ledgerPath, "Cangjie/community", "issue", "4", "https://gitcode.com/Cangjie/community/issues/4#note_9004", body, "source-event-1", nowMs: 1000)
        @Expect(recorded.ok, true)
        let ledgerText = String.fromUtf8(File.readFrom(Path(ledgerPath)))
        @Expect(ledgerText.contains(body), false)
        @Expect(ledgerText.contains("token"), false)
        @Expect(ledgerText.contains("note_9004"), true)

        @Expect(recordWriteback(ledgerPath, "Cangjie/community", "issue", "4", "https://gitcode.com/Cangjie/community/issues/4#note_9010", body, "https://audit.local/events/1?token=gitcode-token", nowMs: 1000).ok, true)
        @Expect(recordWriteback(ledgerPath, "Cangjie/community", "issue", "4", "https://gitcode.com/Cangjie/community/issues/4#note_9011", body, "/Users/alice/.metis/source-event", nowMs: 1000).ok, true)
        let safeLedgerText = String.fromUtf8(File.readFrom(Path(ledgerPath)))
        @Expect(safeLedgerText.contains("gitcode-token"), false)
        @Expect(safeLedgerText.contains("token="), false)
        @Expect(safeLedgerText.contains("/Users/alice"), false)
        let safeSourceMatch = matchWebhookComment(ledgerPath, "Cangjie/community", "issue", "4", "", "note_9010", body, nowMs: 2000)
        @Expect(safeSourceMatch.matched, true)
        @Expect(safeSourceMatch.sourceEventId.contains("gitcode-token"), false)
        @Expect(safeSourceMatch.sourceEventId.contains("token="), false)
        let localPathSourceMatch = matchWebhookComment(ledgerPath, "Cangjie/community", "issue", "4", "", "note_9011", body, nowMs: 2000)
        @Expect(localPathSourceMatch.matched, true)
        @Expect(localPathSourceMatch.sourceEventId.contains("/Users/alice"), false)

        let echo = issue4NotePayload(commentId: "9004", note: body)
        let (state, sink, result, _, _) = processOnePayload(config, echo, "Note Hook")
        @Expect(result.processed, 1)
        @Expect(sink.lines.size, 0)
        @Expect(auditContains(state, "self_echo_ignored"), true)
        @Expect(webhookStatusPayload(config, WebhookQueue(config.webhook.queueDir), state: Some<MonitorState>(state)).contains("\"selfEchoIgnoredCount\":1"), true)

        let mismatchDir = tempDir("gcm-p2-ledger-mismatch")
        let mismatchConfig = enabledConfig(mismatchDir.join("queue").toString())
        @Expect(recordWriteback(writebackLedgerPathForConfig(mismatchConfig), "Other/community", "issue", "4", "https://gitcode.com/Other/community/issues/4#note_9005", body, "source-event-2", nowMs: 1000).ok, true)
        let (mismatchState, mismatchSink, _, _, _) = processOnePayload(mismatchConfig, issue4NotePayload(commentId: "9005", note: body), "Note Hook")
        @Expect(mismatchSink.lines.size, 1)
        @Expect(auditContains(mismatchState, "self_echo_ignored"), false)

        let expired = matchWebhookComment(ledgerPath, "Cangjie/community", "issue", "4", "", "note_missing", body, nowMs: 1000 + WRITEBACK_LEDGER_TTL_MS + 1)
        @Expect(expired.matched, false)
        let expiredUrl = matchWebhookComment(ledgerPath, "Cangjie/community", "issue", "4", "https://gitcode.com/Cangjie/community/issues/4#note_9004", "", body, nowMs: 1000 + WRITEBACK_LEDGER_TTL_MS + 1)
        @Expect(expiredUrl.matched, false)
        let expiredAnchor = matchWebhookComment(ledgerPath, "Cangjie/community", "issue", "4", "", "note_9004", body, nowMs: 1000 + WRITEBACK_LEDGER_TTL_MS + 1)
        @Expect(expiredAnchor.matched, false)

        let bodyOnlyDir = tempDir("gcm-p2-ledger-bodyhash-untrusted")
        let bodyOnlyConfig = enabledConfig(bodyOnlyDir.join("queue").toString())
        @Expect(recordWriteback(writebackLedgerPathForConfig(bodyOnlyConfig), "Cangjie/community", "issue", "4", "", body, "source-event-body", nowMs: 1000).ok, true)
        let bodyHashOnly = matchWebhookComment(writebackLedgerPathForConfig(bodyOnlyConfig), "Cangjie/community", "issue", "4", "", "", body, nowMs: 2000)
        @Expect(bodyHashOnly.matched, false)
        @Expect(bodyHashOnly.status, "body_hash_untrusted")
        let (bodyOnlyState, bodyOnlySink, _, _, _) = processOnePayload(bodyOnlyConfig, issue4NotePayloadWithoutUrl(note: body), "Note Hook")
        @Expect(bodyOnlySink.lines.size, 1)
        @Expect(auditContains(bodyOnlyState, "self_echo_ignored"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
        try { remove(mismatchDir, recursive: true) } catch (_: Exception) { () }
        try { remove(bodyOnlyDir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func reviewContractValidationCoversRequiredAndUnsafePayloads(): Unit {
        // T-CONTRACT-001, T-CONTRACT-002, T-CONTRACT-003, T-CONTRACT-004, T-CONTRACT-005, T-CONTRACT-009
        let event = GitCodeEvent("gitcode:cangjie/compiler:issue:1", "cangjie", "compiler", "issue", "1", "alice", "", "https://gitcode.com/cangjie/compiler/issues/1", "bug body")
        let payload = renderReviewRequestJson("job-contract", event, issueKind: "bug")
        let ok = validateReviewRequestForTest(payload)
        @Expect(ok.ok, true)
        @Expect(ok.contractVersion, "gcm-metis-gitcode-review-v1")
        @Expect(validateReviewRequestForTest("{\"reviewRequest\":{\"repo\":\"cangjie/compiler\"}}").status, "contract_version_missing")
        @Expect(validateReviewRequestForTest("{\"contractVersion\":\"unknown\",\"reviewRequest\":{\"repo\":\"cangjie/compiler\"}}").status, "contract_version_unsupported")
        let secret = validateReviewRequestForTest(
            "{\"contractVersion\":\"gcm-metis-gitcode-review-v1\",\"reviewRequest\":{\"repo\":\"cangjie/compiler\",\"body\":\"Authorization: Bearer x\"}}")
        @Expect(secret.status, "payload_contains_secret")
        @Expect(secret.diagnostic.contains("Bearer x"), false)
        let localPath = validateReviewRequestForTest(
            "{\"contractVersion\":\"gcm-metis-gitcode-review-v1\",\"reviewRequest\":{\"repo\":\"cangjie/compiler\",\"body\":\"/Users/alice/private\"}}")
        @Expect(localPath.status, "payload_contains_local_path")
        @Expect(localPath.diagnostic.contains("/Users/alice"), false)
        @Expect(validateReviewRequestForTest("{\"contractVersion\":\"gcm-metis-gitcode-review-v1\",\"reviewRequest\":{\"repo\":\"\"}}").status, "repo_missing")
    }

    @TestCase
    public func ctxP2U001U002AndP4U001ReviewContractRendersContextAndKeepsLegacyCompatibility(): Unit {
        // CTX-P2-U-001, CTX-P2-U-002, CTX-P4-U-001
        let event = GitCodeEvent("gitcode:cangjie/compiler:issue:4:comment:9003", "cangjie", "compiler", "issue", "4", "bob", "", "https://gitcode.com/cangjie/compiler/issues/4#note_9003", "trigger body")
        let context = GitCodeDiscussionContext(
            status: "resolved",
            repo: "cangjie/compiler",
            kind: "issue",
            number: "4",
            commentId: "9003",
            parent: GitCodeDiscussionParent(kind: "issue", number: "4", title: "Issue 4", body: "Parent issue body", url: "https://gitcode.com/cangjie/compiler/issues/4", author: "alice"),
            triggerComment: GitCodeDiscussionComment(id: "9003", body: "trigger body", author: "bob"),
            previousComments: [GitCodeDiscussionComment(id: "9001", body: "previous comment body", author: "carol")],
            previousCommentsTotal: 1,
            previousCommentsIncluded: 1
        )

        let payload = renderReviewRequestJson("job-context", event, discussionContext: Some<GitCodeDiscussionContext>(context))
        let root = JsonValue.fromStr(payload).asObject()
        let request = nestedObject(root, ["reviewRequest"])
        let contextJson = nestedObject(request, ["context"])
        let parent = nestedObject(contextJson, ["parent"])
        let previous = contextJson.get("previousComments").getOrThrow().asArray().getItems()
        let previous0 = previous[0].asObject()
        let oldPayload = renderReviewRequestJson("job-legacy", event)

        @Expect(firstJsonString(parent, ["body"]), "Parent issue body")
        @Expect(firstJsonString(previous0, ["body"]), "previous comment body")
        @Expect(payloadHasField(payload, "kind"), true)
        @Expect(validateReviewRequestForTest(payload).ok, true)
        @Expect(validateReviewRequestForTest(oldPayload).ok, true)
        @Expect(oldPayload.contains("\"context\""), false)

        let unsafeContext = GitCodeDiscussionContext(
            status: "resolved",
            repo: "cangjie/compiler",
            kind: "issue",
            number: "4",
            commentId: "9004",
            parent: GitCodeDiscussionParent(kind: "issue", number: "4", body: "gitcode_token=fake-secret /Users/example/private"),
            triggerComment: GitCodeDiscussionComment(id: "9004", body: "safe"),
            previousComments: []
        )
        let safeRendered = renderReviewRequestJson("job-safe-context", event, discussionContext: Some<GitCodeDiscussionContext>(unsafeContext))
        @Expect(validateReviewRequestForTest(safeRendered).ok, true)
        @Expect(safeRendered.contains("fake-secret"), false)
        @Expect(safeRendered.contains("/Users/example"), false)
        let rawUnsafe = "{\"contractVersion\":\"gcm-metis-gitcode-review-v1\",\"reviewRequest\":{\"repo\":\"cangjie/compiler\",\"context\":{\"parent\":{\"body\":\"gitcode_token=fake-secret /Users/example/private\"}}}}"
        @Expect(validateReviewRequestForTest(rawUnsafe).ok, false)
    }

    @TestCase
    public func ctxP2B001ReviewContractTruncatesLongContextAndValidates(): Unit {
        // CTX-P2-B-001
        let event = GitCodeEvent("gitcode:cangjie/compiler:issue:5:comment:9010", "cangjie", "compiler", "issue", "5", "bob", "", "https://gitcode.com/cangjie/compiler/issues/5#note_9010", "trigger body")
        let comments = ArrayList<GitCodeDiscussionComment>()
        for (i in 1..=20) {
            comments.add(
                GitCodeDiscussionComment(id: "${i}", body: "previous-${i}-" + String(Array<Rune>(900, repeat: r'x')),
                    author: "user${i}", createdAtMs: i * 1000))
        }
        let context = GitCodeDiscussionContext(
            status: "resolved",
            repo: "cangjie/compiler",
            kind: "issue",
            number: "5",
            commentId: "9010",
            parent: GitCodeDiscussionParent(kind: "issue", number: "5", body: String(Array<Rune>(9000, repeat: r'p'))),
            triggerComment: GitCodeDiscussionComment(id: "9010", body: "trigger body"),
            previousComments: comments.toArray(),
            previousCommentsTotal: comments.size,
            previousCommentsIncluded: comments.size
        )

        let payload = renderReviewRequestJson("job-long-context", event, discussionContext: Some<GitCodeDiscussionContext>(context))

        @Expect(payload.contains("\"context\""), true)
        @Expect(payload.contains("\"truncated\":true"), true)
        @Expect(validateReviewRequestForTest(payload).ok, true)
    }

    @TestCase
    public func ctxP2P001WebhookNoteAcceptedFrameIncludesDiscussionContext(): Unit {
        // CTX-P2-P-001
        let dir = tempDir("gcm-ctx-p2-p001")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("ctx-p2-p001", "main", "Note Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), issue4NotePayload(commentId: "9003", note: "trigger context").toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.enqueue(
            HttpResponseSpec(200,
                body: "{\"iid\":4,\"title\":\"Issue 4\",\"description\":\"API parent issue body\",\"html_url\":\"https://gitcode.com/Cangjie/community/issues/4\"}"))
        sender.enqueue(
            HttpResponseSpec(200,
                body: "{\"comments\":[" + "{\"id\":9001,\"body\":\"previous context A\",\"created_at_ms\":1000}," +
                    "{\"id\":9002,\"body\":\"previous context B\",\"created_at_ms\":2000}," +
            "{\"id\":9003,\"body\":\"trigger context\",\"created_at_ms\":3000}" +
        "]}"))
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.processed, 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(sink.lines.size, 1)
        @Expect(sender.requests.size, 3)
        let decoded = decodeServiceFrame(sink.lines[0])
        @Expect(decoded.frame.payload.contains("\"context\""), true)
        @Expect(decoded.frame.payload.contains("API parent issue body"), true)
        @Expect(decoded.frame.payload.contains("previous context A"), true)
        @Expect(decoded.frame.payload.contains("trigger context"), true)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ctxP2N001ContextFetchFailureStillEmitsDegradedAcceptedFrame(): Unit {
        // CTX-P2-N-001
        let dir = tempDir("gcm-ctx-p2-n001")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("ctx-p2-n001", "main", "Note Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), issue4NotePayload(commentId: "9006", note: "trigger degraded").toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(500, body: "{\"message\":\"temporary\"}"))
        sender.enqueue(HttpResponseSpec(500, body: "{\"message\":\"temporary\"}"))
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.processed, 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(sink.lines.size, 1)
        let payload = decodeServiceFrame(sink.lines[0]).frame.payload
        let context = nestedObject(nestedObject(JsonValue.fromStr(payload).asObject(), ["reviewRequest"]), ["context"])
        @Expect(payload.contains("\"context\""), true)
        @Expect(firstJsonString(context, ["status"]), "degraded")
        @Expect(payload.contains("detail_fetch_failed:server_error"), true)
        @Expect(payload.contains("comments_fetch_failed:server_error"), true)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ctxP2N002RecordOnlyCommentAuthorDoesNotFetchContextOrEmitAccepted(): Unit {
        // CTX-P2-N-002
        let dir = tempDir("gcm-ctx-p2-n002")
        let config = enabledConfig(dir.join("queue").toString())
        config.authorPolicy.commentAuthorRule.ids = ["856442"]
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("ctx-p2-n002", "main", "Note Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), issue4NotePayload(commentId: "9007", note: "record only").toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(200, body: "{\"iid\":4,\"title\":\"should not fetch\"}"))
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.processed, 1)
        @Expect(sink.lines.size, 0)
        @Expect(sender.requests.size, 0)
        @Expect(auditContains(state, "record_only", reason: "record_only_comment_author_id"), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ifM3IgnoredContentWebhookStopsBeforeAcceptedContextAndMaintainerWork(): Unit {
        // IF-M3-P-001
        let dir = tempDir("gcm-if-m3-p001")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("if-m3-p001", "main", "Note Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), issue4NotePayload(commentId: "9101", note: "start merge").toArray()).ok, true)
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(200, body: "{\"iid\":4,\"title\":\"should not fetch\"}"))
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(sender))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.processed, 1)
        @Expect(result.duplicates, 0)
        @Expect(sink.lines.size, 0)
        @Expect(sender.requests.size, 0)
        @Expect(runtime.maintainerContextStore.toSafeJson(), "[]")
        @Expect(auditContains(state, "ignored", reason: "ignored_content_exact"), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ifM3ExplicitIgnoredContentExactReplacesDefaultAndLetsStartMergeThrough(): Unit {
        // IF-M3-N-001
        let dir = tempDir("gcm-if-m3-n001")
        let config = enabledConfig(dir.join("queue").toString())
        config.eventFilter.ignoredContent.exact = ["start build"]
        let queue = WebhookQueue(config.webhook.queueDir)
        @Expect(queue.enqueue(GitCodeWebhookDelivery("if-m3-n001", "main", "Note Hook", 1000, "payload-hash", "", "pending", 0, "", 0, "ip-hash"), issue4NotePayload(commentId: "9102", note: "start merge").toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = MonitorState()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))

        @Expect(result.processed, 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
        @Expect(auditContains(state, "ignored", reason: "ignored_content_exact"), false)
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ifM3RecordOnlyPrecedesIgnoredContent(): Unit {
        // IF-M3-B-001
        let dir = tempDir("gcm-if-m3-b001")
        let config = enabledConfig(dir.join("queue").toString())
        config.authorPolicy.commentAuthorRule.ids = ["856442"]
        config.eventFilter.ignoredContent.exact = ["start merge"]

        let (state, sink, result, _, _) = processOnePayload(config, issue4NotePayload(commentId: "9103", note: "start merge"), "Note Hook")

        @Expect(result.processed, 1)
        @Expect(sink.lines.size, 0)
        @Expect(auditContains(state, "record_only", reason: "record_only_comment_author_id"), true)
        @Expect(auditContains(state, "ignored", reason: "ignored_content_exact"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ifM3DefaultIgnoredContentHandlesTrimmedStartBuildAndStartMerge(): Unit {
        // IF-M3-B-002
        let buildDir = tempDir("gcm-if-m3-b002-build")
        let buildConfig = enabledConfig(buildDir.join("queue").toString())
        let (buildState, buildSink, _, _, _) = processOnePayload(buildConfig, issue4NotePayload(commentId: "9104", note: "  start build  "), "Note Hook")
        @Expect(buildSink.lines.size, 0)
        @Expect(auditContains(buildState, "ignored", reason: "start_build"), true)
        try { remove(buildDir, recursive: true) } catch (_: Exception) { () }

        let mergeDir = tempDir("gcm-if-m3-b002-merge")
        let mergeConfig = enabledConfig(mergeDir.join("queue").toString())
        let (mergeState, mergeSink, _, _, _) = processOnePayload(mergeConfig, issue4NotePayload(commentId: "9105", note: "  start merge  "), "Note Hook")
        @Expect(mergeSink.lines.size, 0)
        @Expect(auditContains(mergeState, "ignored", reason: "ignored_content_exact"), true)
        try { remove(mergeDir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ifM4IgnoredContentDiagnosticsAreCountedAndExposed(): Unit {
        // IF-M4-U-001, IF-M4-B-001, IF-M4-P-001, IF-M4-N-001
        let state = MonitorState()
        state.addAudit(AuditRecord("if-m4-build", status: "ignored", reason: "start_build"))
        state.addAudit(AuditRecord("if-m4-merge", status: "ignored", reason: "ignored_content_exact"))
        state.addAudit(AuditRecord("if-m4-cangjiepl", status: "ignored", reason: "CangjiePL"))
        state.addAudit(AuditRecord("if-m4-self", status: "self_echo_ignored", reason: "self_echo_body_hash"))
        state.addAudit(AuditRecord("if-m4-record", status: "record_only", reason: "record_only_comment_author_id"))
        let diagnostics = webhookDiagnosticCounters(state)
        @Expect(diagnostics.ignoredContentCount, 2)

        let dir = tempDir("gcm-if-m4")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let payload = webhookStatusPayload(config, queue, state: Some<MonitorState>(state))
        @Expect(payload.contains("\"ignoredContentCount\":2"), true)
        @Expect(payload.contains("\"ignoredContent\":2"), true)
        @Expect(payload.contains("\"writebackPostedCount\":0"), true)
        @Expect(payload.contains("\"maintainerMentionSkippedCount\":0"), true)
        @Expect(payload.contains("\"mentionDegradedCount\":0"), true)
        @Expect(payload.contains("\"adapterDegradedCount\":0"), true)
        @Expect(payload.contains("ignoredContent=2"), true)

        let emptyPayload = webhookStatusPayload(config, queue)
        @Expect(emptyPayload.contains("\"ignoredContentCount\":0"), true)
        @Expect(emptyPayload.contains("\"ignoredContent\":0"), true)

        let status = handleGcmStatusCapability("{}", GcmRuntime(config, state: state))
        @Expect(status.summary.contains("ignoredContent=2"), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func reviewIdentityExtractsEmailsClassifiesCorporateAndDegrades(): Unit {
        // T-IDENTITY-001, T-IDENTITY-002, T-IDENTITY-003, T-IDENTITY-004, T-IDENTITY-005, T-IDENTITY-006, T-IDENTITY-007, T-IDENTITY-008, T-IDENTITY-010
        let corporate = JsonValue.fromStr(reviewFactsIssuePayload(email: "A@HUAWEI.COM")).asObject()
        let corporateIdentity = classifyCorporateAuthor(resolveAuthorEmails(corporate, GitCodeApiClient()), ["@huawei.com", "@h-partners.com"])
        @Expect(corporateIdentity.decision, "record_only")
        @Expect(corporateIdentity.corporateDomain, "@huawei.com")
        let partner = JsonValue
            .fromStr("{\"user\":{\"username\":\"u\",\"emails\":[\"a@example.com\",\"b@h-partners.com\"]}}")
            .asObject()
        @Expect(classifyCorporateAuthor(resolveAuthorEmails(partner, GitCodeApiClient()), ["@huawei.com", "@h-partners.com"]).decision, "record_only")
        let external = JsonValue.fromStr(reviewFactsIssuePayload(email: "user@example.com")).asObject()
        @Expect(classifyCorporateAuthor(resolveAuthorEmails(external, GitCodeApiClient()), ["@huawei.com", "@h-partners.com"]).decision, "process")
        let missing = JsonValue.fromStr("{\"user\":{\"username\":\"unknown\"}}").asObject()
        let missingIdentity = classifyCorporateAuthor(resolveAuthorEmails(missing, GitCodeApiClient()), ["@huawei.com"])
        @Expect(missingIdentity.emailResolveStatus, "email_unavailable")
        @Expect(missingIdentity.decision, "process")
        let malformed = JsonValue.fromStr("{\"user\":{\"username\":\"bad\",\"email\":\"not-mail\"}}").asObject()
        @Expect(resolveAuthorEmails(malformed, GitCodeApiClient()).diagnostics[0].code, "invalid_email")
        let mrAuthor = JsonValue
            .fromStr("{\"merge_request\":{\"author\":{\"username\":\"carol\",\"name\":\"Carol\"}}}")
            .asObject()
        @Expect(extractAuthorIdentityFromWebhook(mrAuthor).login, "carol")
        @Expect(extractAuthorIdentityFromWebhook(mrAuthor).displayName, "Carol")
        let objectAuthor = JsonValue
            .fromStr("{\"object_attributes\":{\"author\":{\"username\":\"dan\",\"name\":\"Dan\"}}}")
            .asObject()
        @Expect(extractAuthorIdentityFromWebhook(objectAuthor).login, "dan")
        let timeout = JsonValue
            .fromStr("{\"user\":{\"username\":\"erin\"},\"emailResolveStatus\":\"timeout\"}")
            .asObject()
        @Expect(resolveAuthorEmails(timeout, GitCodeApiClient()).emailResolveStatus, "timeout")
    }

    @TestCase
    public func reviewMaintainersParseResolveAndRenderContract(): Unit {
        // T-MAINT-001, T-MAINT-002, T-MAINT-004, T-MAINT-005, T-MAINT-006, T-MAINT-007, T-MAINT-008
        let text = "<table><tr><th>Team</th><th>Team Leader</th><th>org</th><th>repo_name</th></tr>" +
            "<tr><td>Tools Team</td><td><a href=\"https://atomgit.com/l3gi0n\">@l3gi0n</a> / <a href=\"https://gitcode.com/zjdd\">@zjdd</a></td><td>Cangjie</td><td>cangjie_tools</td></tr>" +
            "<tr><td>Empty Team</td><td></td><td>Cangjie</td><td>empty</td></tr></table>"
        let parsed = parseRepoListMd(text)
        @Expect(parsed.rows.size, 2)
        let resolved = resolveTeamLeaders("cangjie/CANGJIE_TOOLS", rows: parsed.rows)
        @Expect(resolved.teamLeaderStatus, "resolved")
        @Expect(resolved.team, "Tools Team")
        @Expect(resolved.teamLeaders[0].mention, "@l3gi0n")
        @Expect(resolved.teamLeaders[0].url, "https://atomgit.com/l3gi0n")
        @Expect(resolveTeamLeaders("Cangjie/empty", rows: parsed.rows).teamLeaderStatus, "not_found")
        @Expect(resolveTeamLeaders("Cangjie/missing", rows: parsed.rows).teamLeaderStatus, "not_found")
        @Expect(parseRepoListMd(String(Array<Rune>(210000, repeat: r'x'))).status, "truncated_catalog")
        let event = GitCodeEvent("gitcode:cangjie/cangjie_tools:issue:1", "cangjie", "cangjie_tools", "issue", "1", "alice", "", "", "body")
        let contract = renderReviewRequestJson("job-maint", event, maintainer: resolved)
        @Expect(contract.contains("\"teamLeaders\""), true)
        @Expect(contract.contains("@l3gi0n"), true)
    }

    @TestCase
    public func reviewCodeownersParseMatchOverrideAndRenderStatuses(): Unit {
        // T-CODEOWNERS-001, T-CODEOWNERS-002, T-CODEOWNERS-003, T-CODEOWNERS-004, T-CODEOWNERS-007, T-CODEOWNERS-008, T-CODEOWNERS-009, T-CODEOWNERS-010
        let parsed = parseCodeowners("# comment\n/.gitcode/ @jyf219 bad-owner\n/cjpm/ @old\n/cjpm/main.cj @new\n")
        @Expect(parsed.rules.size, 3)
        @Expect(parsed.diagnostics[0].code, "invalid_owner")
        @Expect(resolveCodeownersForPaths(parsed.rules, [".gitcode/config.yml"]).owners[0].mention, "@jyf219")
        let overridden = resolveCodeownersForPaths(parsed.rules, ["cjpm/main.cj"])
        @Expect(overridden.owners[0].mention, "@new")
        @Expect(resolveCodeownersForPaths(parseCodeowners("").rules, ["a.cj"]).codeownerStatus, "empty")
        let many = ArrayList<String>()
        for (i in 0..110) { many.add("cjpm/file${i}.cj") }
        @Expect(resolveCodeownersForPaths(parsed.rules, many.toArray()).changedFilesTruncated, true)
        let prEvent = GitCodeEvent("gitcode:cangjie/cangjie_tools:pr:9", "cangjie", "cangjie_tools", "pr", "9", "alice", "", "", "pr")
        @Expect(renderReviewRequestJson("job-codeowners", prEvent, codeowners: overridden).contains("\"codeownerStatus\":\"resolved\""), true)
        let issueEvent = GitCodeEvent("gitcode:cangjie/cangjie_tools:issue:9", "cangjie", "cangjie_tools", "issue", "9", "alice", "", "", "issue")
        @Expect(renderReviewRequestJson("job-codeowners-issue", issueEvent).contains("\"codeownerStatus\":\"not_applicable\""), true)
    }

    @TestCase
    public func reviewTemplatesClassifyExtractAndRedact(): Unit {
        // T-TEMPLATE-001, T-TEMPLATE-002, T-TEMPLATE-003, T-TEMPLATE-004, T-TEMPLATE-005, T-TEMPLATE-006, T-TEMPLATE-007, T-TEMPLATE-008, T-TEMPLATE-009, T-TEMPLATE-010, T-TEMPLATE-011, T-TEMPLATE-012
        let bugBody = "### cjc版本信息 | cjc version information\n0.53.4\n### 分支版本信息 | Branch version information\n- [x] main\n- [ ] dev\nAuthorization: Bearer secret\n/Users/alice/private\n"
        let bugFields = extractIssueFields(bugBody, "bug", [])
        @Expect(bugFields.cjcVersion, "0.53.4")
        @Expect(bugFields.branchVersions[0], "main")
        @Expect(bugFields.description.contains("Bearer secret"), false)
        @Expect(bugFields.description.contains("/Users/alice"), false)
        @Expect(classifyIssueKind("[Feature]: add cache", [], "", []), "feature-request")
        @Expect(classifyIssueKind("need help", ["question"], "", []), "question")
        @Expect(classifyIssueKind("broken yaml", [], "name: [", []), "unknown")
        let prEn = extractPrFields(
            "## Change Type\n- [x] Bugfix\n## Related Issue\nhttps://gitcode.com/cangjie/compiler/issues/1", [])
        @Expect(prEn.changeTypes[0], "Bugfix")
        @Expect(prEn.relatedIssues[0], "https://gitcode.com/cangjie/compiler/issues/1")
        @Expect(extractPrFields("## 变更类型\n- [x] 问题修复\n## 关联 Issue\n无", []).changeTypes[0], "问题修复")
    }

    @TestCase
    public func reviewWebhookEnvelopeAndDefaultCorporateAuthorProcessesNormally(): Unit {
        // T-CONTRACT-007, T-TEMPLATE-013, T-TEMPLATE-014, T-IDENTITY-009, T-AP-PROCESSOR-001, T-AP-E2E-001
        let parsed = parseGitCodeWebhookPayload("Note Hook", "{" +
            "\"project\":{\"path_with_namespace\":\"cangjie/compiler\"}," +
                "\"issue\":{\"iid\":12,\"title\":\"question\",\"description\":\"issue body\"}," +
                "\"object_attributes\":{\"id\":9001,\"action\":\"create\",\"note\":\"comment body\",\"noteable_type\":\"Issue\",\"url\":\"https://gitcode.com/cangjie/compiler/issues/12#note_9001\"}," +
            "\"user\":{\"username\":\"alice\",\"email\":\"alice@example.com\"}" +
        "}")
        @Expect(parsed.ok, true)
        @Expect(parsed.envelope.isSome(), true)
        @Expect(parsed.envelope.getOrThrow().eventType, "comment")
        @Expect(parsed.envelope.getOrThrow().commentBody, "comment body")
        @Expect(parsed.envelope.getOrThrow().body, "issue body")
        let missingComment = parseGitCodeWebhookPayload("Note Hook", "{\"project\":{\"path_with_namespace\":\"cangjie/compiler\"},\"issue\":{\"iid\":12},\"object_attributes\":{\"note\":\"x\",\"noteable_type\":\"Issue\"}}")
        @Expect(missingComment.ok, false)
        @Expect(missingComment.errorKind, "missing_comment_id")
        let dir = tempDir("gcm-record-only")
        let config = enabledConfig(dir.join("queue").toString())
        let queue = WebhookQueue(config.webhook.queueDir)
        let delivery = GitCodeWebhookDelivery("delivery-corporate", "main", "Issue Hook", 1000, hashRawPayload("payload"), "", "pending", 0, "", 0, "ip")
        @Expect(queue.enqueue(delivery, reviewFactsIssuePayload(email: "dev@huawei.com").toArray()).ok, true)
        let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
        let state = runtime.store.load()
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)
        let result = processWebhookBatch(config, runtime, state, queue, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))
        @Expect(result.processed, 0)
        @Expect(queue.countByStatus("awaiting-host"), 1)
        @Expect(queue.countByStatus("processed"), 0)
        @Expect(state.hasSeen("gitcode:cangjie/cangjie_tools:issue:71"), true)
        @Expect(auditContains(state, "record_only", reason: "corporate_author"), false)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
        this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
        @Expect(queue.countByStatus("awaiting-host"), 0)
        @Expect(queue.countByStatus("processed"), 1)
        let statusPayload = webhookStatusPayload(config, queue, state: Some<MonitorState>(state))
        @Expect(statusPayload.contains("\"recordOnly\":0"), true)
        @Expect(statusPayload.contains("token-secret"), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func authorPolicyConfiguredDomainsDriveWebhookRecordOnlyDecisions(): Unit {
        // T-AP-PROCESSOR-002, T-AP-PROCESSOR-003, T-AP-PROCESSOR-004, T-AP-PROCESSOR-005, T-AP-PROCESSOR-006, T-AP-PROCESSOR-007, T-AP-DIAG-001, T-AP-DIAG-002, T-AP-DIAG-003, T-AP-E2E-002, T-AP-E2E-003
        let cases = [
            ("configured-huawei", ["@huawei.com", "@h-partners.com"], true, scopedIssuePayload("707874", "dev", "dev@huawei.com"), true),
            ("configured-example", ["@example.com"], true, scopedIssuePayload("707874", "dev", "dev@example.com"), true),
            ("disabled-huawei", ["@huawei.com"], false, scopedIssuePayload("707874", "dev", "dev@huawei.com"), false),
            ("subdomain-not-matched", ["@huawei.com"], true, scopedIssuePayload("707874", "dev", "dev@sub.huawei.com"), false),
            ("missing-email", ["@huawei.com"], true, reviewFactsIssuePayloadWithoutEmail(), false),
            ("custom-does-not-imply-huawei", ["@example.com"], true, scopedIssuePayload("707874", "dev", "dev@huawei.com"), false)
        ]
        for ((name, domains, enabled, payload, expectRecordOnly) in cases) {
            let dir = tempDir("gcm-author-policy-${name}")
            let config = enabledConfig(dir.join("queue").toString())
            config.authorPolicy.recordOnlyEnabled = enabled
            config.authorPolicy.recordOnlyEmailDomains = domains
            let queue = WebhookQueue(config.webhook.queueDir)
            let delivery = GitCodeWebhookDelivery("delivery-${name}", "main", "Issue Hook", 1000, hashRawPayload(payload), "", "pending", 0, "", 0, "ip")
            @Expect(queue.enqueue(delivery, payload.toArray()).ok, true)
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let state = runtime.store.load()
            let sink = GcmMemoryLineSink()
            let writer = GcmPluginStdioWriter(sink)
            let result = processWebhookBatch(config, runtime, state, queue, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(writer))
            if (expectRecordOnly) {
                @Expect(result.processed, 1)
                @Expect(queue.countByStatus("awaiting-host"), 0)
                @Expect(queue.countByStatus("processed"), 1)
                @Expect(auditContains(state, "record_only", reason: "record_only_target_author_email_domain"), true)
                @Expect(sink.lines.size, 0)
            } else {
                @Expect(result.processed, 0)
                @Expect(queue.countByStatus("awaiting-host"), 1)
                @Expect(queue.countByStatus("processed"), 0)
                @Expect(auditContains(state, "record_only", reason: "record_only_target_author_email_domain"), false)
                @Expect(sink.lines.size, 1)
                @Expect(decodeServiceFrame(sink.lines[0]).frame.capabilityId, "gitcode.event.accepted")
                this.completeAcceptedFrameThroughHostAck(config, runtime, state, queue, sink.lines[0])
                @Expect(queue.countByStatus("awaiting-host"), 0)
                @Expect(queue.countByStatus("processed"), 1)
            }
            let statusPayload = webhookStatusPayload(config, queue, state: Some<MonitorState>(state))
            @Expect(statusPayload.contains("\"recordOnlyEnabled\":${enabled}"), true)
            @Expect(statusPayload.contains("\"recordOnlyDomainCount\":${domains.size}"), true)
            @Expect(statusPayload.contains("\"recordOnlyEffective\":${enabled && domains.size > 0}"), true)
            @Expect(statusPayload.contains("dev@"), false)
            @Expect(statusPayload.contains("token-secret"), false)
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func reviewGitCodeRequestBuildersCoverContentsAndPullRequestFiles(): Unit {
        // T-MAINT-003, T-CODEOWNERS-005, T-CODEOWNERS-006, T-TEMPLATE-006
        let client = GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5/", token: "secret")
        let contents = client.contentsRequest(GitCodeRepo("Cangjie", "community"), "team/repo_list.md", "main")
        @Expect(contents.method, "GET")
        @Expect(contents.url, "https://mock.gitcode.test/api/v5/repos/Cangjie/community/contents/team%2Frepo_list.md?ref=main")
        @Expect(contents.redactedLogLine().contains("secret"), false)
        @Expect(fetchIssueTemplateCatalog(client, GitCodeRepo("Cangjie", "cangjie_tools"), "main").status, "missing")
        @Expect(fetchPrTemplateCatalog(client, GitCodeRepo("Cangjie", "cangjie_tools"), "main").status, "missing")
        @Expect(client.pullRequestFilesRequest(GitCodeRepo("Cangjie", "cangjie_tools"), 9).url, "https://mock.gitcode.test/api/v5/repos/Cangjie/cangjie_tools/pulls/9/files")
    }

    @TestCase
    public func t1GcmUnit001002FetchMaintainersAndCodeownersThroughFakeGitCodeApi(): Unit {
        // T1-GCM-UNIT-001, T1-GCM-UNIT-002, T1-GCM-NEG-002, T1-GCM-BOUND-001
        let sender = FakeHttpSender()
        sender.enqueue(
            HttpResponseSpec(200,
                body: "{\"content\":\"PHRhYmxlPjx0cj48dGQ+VG9vbHM8L3RkPjx0ZD5AYWxpY2UgQGJvYjwvdGQ+PHRkPkNhbmdqaWU8L3RkPjx0ZD5jYW5namllX3Rvb2xzPC90ZD48L3RyPjwvdGFibGU+\",\"encoding\":\"base64\"}"))
        sender.enqueue(
            HttpResponseSpec(200, body: "{\"content\":\"/src/ @codeowner bad-owner\\n/src/special.cj @specific\\n\"}"))
        sender.enqueue(
            HttpResponseSpec(200,
                body: "{\"files\":[{\"filename\":\"src/file0.cj\"},{\"filename\":\"src/special.cj\"}]}"))
        let client = GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5", token: "secret-token")
        let repoList = fetchRepoListMd(client, sender: sender)
        let team = resolveTeamLeaders("Cangjie/cangjie_tools", rows: parseRepoListMd(repoList.text).rows)
        let codeowners = fetchCodeowners(client, GitCodeRepo("Cangjie", "cangjie_tools"), "main", sender: sender)
        let parsed = parseCodeowners(codeowners.text)
        let files = fetchPullRequestChangedFiles(client, GitCodeRepo("Cangjie", "cangjie_tools"), "9", sender: sender)
        let resolved = resolveCodeownersForPaths(parsed.rules, files.paths)

        @Expect(repoList.ok, true)
        @Expect(team.teamLeaderStatus, "resolved")
        @Expect(team.teamLeaders[0].mention, "@alice")
        @Expect(codeowners.ok, true)
        @Expect(parsed.diagnostics[0].code, "invalid_owner")
        @Expect(resolved.codeownerStatus, "resolved")
        var hasSpecific = false
        for (owner in resolved.owners) {
            if (owner.mention == "@specific") { hasSpecific = true }
        }
        @Expect(hasSpecific, true)
        @Expect(files.paths.size, 2)
        @Expect(sender.requests[0].url.contains("contents/team%2Frepo_list.md"), true)
        @Expect(sender.requests[1].url.contains("contents/.gitcode%2FCODEOWNERS"), true)
        @Expect(sender.requests[2].url.contains("/pulls/9/files"), true)

        let many = ArrayList<String>()
        for (i in 0..130) { many.add("src/file${i}.cj") }
        @Expect(resolveCodeownersForPaths(parsed.rules, many.toArray()).changedFilesTruncated, true)
    }

    @TestCase
    public func t1GcmPos001002003Neg001Reg001AcceptedFramesUseResolvedMaintainerContext(): Unit {
        // T1-GCM-POS-001, T1-GCM-POS-002, T1-GCM-POS-003, T1-GCM-NEG-001, T1-GCM-REG-001, T5-E2E-POS-001
        let sender = FakeHttpSender()
        let repoListBody = "{\"content\":\"<table><tr><td>Tools</td><td>@alice</td><td>Cangjie</td><td>cangjie_tools</td></tr></table>\"}"
        sender.enqueue(HttpResponseSpec(200, body: repoListBody))
        sender.enqueue(HttpResponseSpec(200, body: "{\"content\":\"/src/ @codeowner\\n\"}"))
        sender.enqueue(HttpResponseSpec(200, body: "[{\"filename\":\"src/main.cj\"}]"))
        let transport = GitCodeHttpTransport(GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5"), sender: sender, pageSize: 100)
        let prEvent = GitCodeEvent("gitcode:Cangjie/cangjie_tools:pr:9", "Cangjie", "cangjie_tools", "pr", "9", "alice", "", "https://gitcode.com/Cangjie/cangjie_tools/pulls/9", "pr body")
        let prContext = resolveGcmMaintainerContext(transport, prEvent)
        let prPayload = gcmAcceptedScanEventPayload("job-t1-pr", prEvent, maintainerContext: Some<GcmMaintainerContext>(prContext))
        let prMaintainers = nestedObject(nestedObject(JsonValue.fromStr(prPayload).asObject(), ["reviewRequest"]), ["maintainers"])

        @Expect(firstJsonString(prMaintainers, ["teamLeaderStatus"]), "resolved")
        @Expect(firstJsonString(prMaintainers, ["codeownerStatus"]), "resolved")
        @Expect(prPayload.contains("@alice"), true)
        @Expect(prPayload.contains("@codeowner"), true)

        sender.enqueue(HttpResponseSpec(200, body: repoListBody))
        let issueEvent = GitCodeEvent("gitcode:Cangjie/cangjie_tools:issue:10", "Cangjie", "cangjie_tools", "issue", "10", "alice", "", "https://gitcode.com/Cangjie/cangjie_tools/issues/10", "issue body")
        let issueContext = resolveGcmMaintainerContext(transport, issueEvent)
        @Expect(issueContext.codeownerStatus, "not_applicable")

        sender.enqueue(HttpResponseSpec(500, body: "{\"message\":\"temporary\"}"))
        let degraded = resolveGcmMaintainerContext(transport, issueEvent)
        @Expect(degraded.teamLeaderStatus, "fetch_failed")
        let degradedPayload = gcmAcceptedScanEventPayload("job-t1-neg", issueEvent, maintainerContext: Some<GcmMaintainerContext>(degraded))
        @Expect(degradedPayload.contains("temporary"), false)

        let emailSender = FakeHttpSender()
        emailSender.enqueue(HttpResponseSpec(200, body: repoListBody))
        emailSender.enqueue(HttpResponseSpec(200, body: "{\"email\":\"Alice@Example.com\"}"))
        let emailTransport = GitCodeHttpTransport(GitCodeApiClient(baseUrl: "https://mock.gitcode.test/api/v5"), sender: emailSender, pageSize: 100)
        let emailConfig = MaintainerNotificationEmailConfig(enabled: true, allowedDomains: ["example.com"])
        let emailContext = resolveGcmMaintainerContext(emailTransport, issueEvent, emailConfig: emailConfig, emailCache: MaintainerEmailLookupCache())
        @Expect(emailContext.teamLeaderMentions[0], "@alice")
        @Expect(emailContext.teamLeaderEmails[0], "alice@example.com")
        @Expect(emailSender.requests[1].url, "https://mock.gitcode.test/api/v5/users/alice")
    }
}
