package gitcodemonitor

import std.collection.*
import std.env.{getProcessId, getVariable, setVariable}
import std.fs.{Directory, File, Path, exists, remove}
import std.sync.*
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.{JsonString, JsonValue}

private class BpThrowingLineSink <: GcmPluginLineSink {
    public let lines = ArrayList<String>()
    private let afterWrite: Bool
    public init(afterWrite: Bool) { this.afterWrite = afterWrite }
    public func writeln(line: String): Unit {
        if (this.afterWrite) { this.lines.add(line) }
        throw Exception("synthetic_write_failure")
    }
    public func flush(): Unit {}
}

private class BpPacingLineSink <: GcmPluginLineSink {
    public let lines = ArrayList<String>()
    public let writtenAt = ArrayList<Int64>()
    private let clock: AtomicInt64
    private let slowFirstWrite: Bool
    private let uncertainFirstWrite: Bool
    private let onWrite: (String) -> Unit
    public init(clock: AtomicInt64, slowFirstWrite: Bool, uncertainFirstWrite: Bool, onWrite: (String) -> Unit) {
        this.clock = clock; this.slowFirstWrite = slowFirstWrite
        this.uncertainFirstWrite = uncertainFirstWrite; this.onWrite = onWrite
    }
    public func writeln(line: String): Unit {
        let first = this.lines.isEmpty()
        if (first && this.slowFirstWrite) { this.clock.store(this.clock.load() + 1000) }
        this.lines.add(line)
        this.writtenAt.add(this.clock.load())
        this.onWrite(line)
        if (first && this.uncertainFirstWrite) { throw Exception("synthetic_write_uncertain_after_confirmed_delivery") }
    }
    public func flush(): Unit {}
}

class BpSenderFixture {
    public let dir: Path
    public let config: MonitorConfig
    public let queue: WebhookQueue
    public let mono: AtomicInt64
    public let sink: GcmMemoryLineSink
    public let writer: GcmPluginStdioWriter
    public let sender: GcmHostEventSender
    public let runtime: RuntimeContainer
    public let state = MonitorState()
    public let jobs = GcmScanJobStore(maxConcurrent: 1)
    public init(processor!: WebhookProcessorConfig = WebhookProcessorConfig()) {
        let root = Path("/tmp").join("gcm-bp-sender-${getProcessId()}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(root, recursive: true)
        this.dir = root
        let cfg = defaultConfig()
        cfg.statePath = root.join("state.json").toString()
        cfg.webhook = WebhookReceiverConfig(queueDir: root.join("queue").toString(), processor: processor)
        this.config = cfg
        let queue = WebhookQueue(cfg.webhook.queueDir)
        this.queue = queue
        let clock = AtomicInt64(0)
        this.mono = clock
        let sink = GcmMemoryLineSink()
        this.sink = sink
        let writer = GcmPluginStdioWriter(sink)
        this.writer = writer
        this.sender = writer.ensureHostSender(queue, cfg.webhook.processor, clock: Some<() -> Int64>({ => clock.load() }))
        this.runtime = RuntimeContainer(cfg, sender: Some<HttpSender>(FakeHttpSender()))
    }
    public func frame(id: String, content!: String = "中文🙂"): ServiceFrame {
        let event = GitCodeEvent("event-${id}", "test", "repo", "issue", id, "tester", "", "https://example.invalid/test/repo/issues/${id}", content)
        gcmAcceptedScanEventFrame("test", event, deliveryId: id, attemptToken: "prepared")
    }
    public func frameOfSize(id: String, size: Int64): ServiceFrame {
        let token = "${id}:0:${gcmHostEventIdentity("event-${id}")}:1"
        let payload = JsonValue.fromStr("{}").asObject()
        payload.put("deliveryId", JsonString(id))
        payload.put("eventId", JsonString("event-${id}"))
        payload.put("attemptToken", JsonString(token))
        payload.put("padding", JsonString("中文🙂"))
        let initial = ServiceFrame("event", token, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: payload.toJsonString())
        let pad = StringBuilder()
        for (_ in 0..(size - encodeServiceFrame(initial).toArray().size)) { pad.append("a") }
        payload.put("padding", JsonString("中文🙂" + pad.toString()))
        ServiceFrame("event", token, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: payload.toJsonString())
    }
    public func stage(id: String): GcmHostEventSendResult {
        this.sender.stageAndTrySend(id, "event-${id}", frame(id), nowMs: 1000 + this.mono.load())
    }
    public func ack(line: String, phase: String, status: String): GcmPluginFrameHandleResult {
        let decoded = decodeServiceFrame(line).frame
        let payload = JsonValue.fromStr(decoded.payload).asObject()
        let id = firstJsonString(payload, ["deliveryId"])
        let eventId = firstJsonString(payload, ["eventId"])
        let token = firstJsonString(payload, ["attemptToken"])
        let ackFrame = ServiceFrame(if (phase == "admission") { "response" } else { "request" }, "ack-${id}", GCM_SERVICE_PLUGIN_ID,
            method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: if (phase == "admission") { token } else { "completion-${token}" },
            payload: encodeGcmEventAckPayload(GcmEventAck("1.0", id, eventId, token, phase, status)))
        handleGcmPluginInputLineWithJobs(encodeServiceFrame(ackFrame).trimAscii(), this.config, this.runtime, this.state, this.jobs, webhookQueue: Some<WebhookQueue>(this.queue))
    }
    public func complete(line: String): Unit {
        let _ = ack(line, "admission", "accepted")
        let _ = ack(line, "completion", "completed")
    }
    public func cleanup(): Unit { remove(this.dir, recursive: true) }
}

@Test
public class GcmHostEventSenderTests {
    @TestCase
    public func bpS1U1(): Unit {
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("first").sent, true)
            f.mono.store(500)
            for (i in 0..20) {
                let id = "pending-${i}"
                @Expect(f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray()).ok, true)
            }
            let batch = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 2000, maxItems: 20, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            @Expect(batch.claimed, 1)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            @Expect(f.queue.countByStatus("processing"), 0)
            @Expect(f.queue.countByStatus("pending"), 19)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS1B1(): Unit {
        let f = BpSenderFixture()
        let oldLeasePath = getVariable("METIS_SERVICE_PLUGIN_LEASE_PATH")
        setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", f.dir.join("test.lease.json").toString())
        try {
            let largeFrame = f.frameOfSize("oversize", 524289)
            let result = f.sender.stageAndTrySend("oversize", "event-oversize", largeFrame, nowMs: 1000)
            @Expect(result.status, "host_frame_over_budget")
            @Expect(f.queue.findStatus("oversize"), "pending")
            @Expect(exists(Path(f.queue.loadDelivery("oversize").getOrThrow().hostFramePath)), true)
            @Expect(f.sink.snapshot().size, 0)
            @Expect(f.sender.flow.snapshot().lastDeferredReason, "host_frame_over_budget")
            @Expect(f.sender.flow.snapshot().pausedReason, "")
            let diagnostic = try { String.fromUtf8(File.readFrom(f.dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "invalid_response_encoding" }
            @Expect(diagnostic.contains("deferredReason=host_frame_over_budget"), true)
            @Expect(diagnostic.contains("windowCount=0"), true)
            @Expect(diagnostic.contains("padding"), false)
            @Expect(f.stage("small").sent, true)
            @Expect(f.queue.stageHostEventFrame("bad-bytes", "bad", [0xff, 0x80]).status, "invalid_response_encoding")
            @Expect(f.queue.stageHostEventFrame("bad-json", "bad", "{malformed中文🙂".toArray()).status, "malformed_host_frame")
            let corruptCases: Array<(String, Array<Byte>, String)> = [("saved-binary", [0xff, 0x80], "invalid_response_encoding"), ("saved-json", "{malformed中文🙂".toArray(), "malformed_host_frame")]
            for ((id, bytes, status) in corruptCases) {
                @Expect(f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray()).ok, true)
                let path = Path(f.queue.loadDelivery(id).getOrThrow().hostFramePath)
                File.writeTo(path, bytes)
                @Expect(f.sender.resumePending(id, nowMs: 2000).status, status)
                @Expect(f.queue.findStatus(id), "pending")
                @Expect(exists(path), true)
            }
        } finally {
            setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", oldLeasePath ?? "")
            f.cleanup()
        }
    }

    @TestCase
    public func bpS1P1(): Unit {
        let f = BpSenderFixture()
        try {
            for (i in 0..300) {
                f.mono.store(i * 500)
                let id = "mixed-${i}"
                if (i % 3 == 0) {
                    let body = "{\"object_kind\":\"merge_request\",\"project\":{\"path_with_namespace\":\"cangjie/compiler\"},\"object_attributes\":{\"iid\":${10000 + i},\"action\":\"open\",\"title\":\"中文🙂\",\"description\":\"review\",\"url\":\"https://example.invalid/pulls/${10000 + i}\"},\"user\":{\"name\":\"tester\",\"username\":\"tester\"}}"
                    let _ = f.queue.enqueue(GitCodeWebhookDelivery(id, "main", "Merge Request Hook", 1000, "body", "", "pending", 0, "", 0, ""), body.toArray())
                    let _ = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 1000 + i * 500, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
                } else if (i % 3 == 1) {
                    let _ = f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray())
                    let _ = f.sender.resumePending(id, nowMs: 1000 + i * 500)
                } else {
                    emitGcmAcceptedScanEvent("job", GitCodeEvent("event-${id}", "test", "repo", "issue", id, "tester", "", "", "中文🙂"), f.writer)
                }
                @Expect(f.sender.flow.snapshot().windowCount <= 2, true)
                @Expect(f.sender.flow.snapshot().windowBytes <= 524288, true)
            }
            @Expect(f.sink.snapshot().size, 2)
            @Expect(f.queue.countByStatus("pending"), 298)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS1N1(): Unit {
        for (afterWrite in [false, true]) {
            let f = BpSenderFixture()
            try {
                let sink = BpThrowingLineSink(afterWrite)
                let writer = GcmPluginStdioWriter(sink)
                let clock = f.mono
                let sender = writer.ensureHostSender(f.queue, f.config.webhook.processor, clock: Some<() -> Int64>({ => clock.load() }))
                @Expect(sender.stageAndTrySend("unknown", "event-unknown", f.frame("unknown")).status, "host_write_uncertain")
                @Expect(sender.flow.snapshot().windowCount, 1)
                @Expect(sender.flow.snapshot().pausedReason, "ack_uncertain")
                @Expect(f.queue.findStatus("unknown"), "awaiting-host")
                @Expect(sender.stageAndTrySend("next", "event-next", f.frame("next")).sent, false)
                @Expect(f.queue.findStatus("next"), "pending")
                @Expect(sink.lines.size, if (afterWrite) { 1 } else { 0 })
            } finally { f.cleanup() }
        }
        let f = BpSenderFixture()
        try {
            Directory.create(Path(f.queue.queueDir), recursive: true)
            File.writeTo(Path(f.queue.queueDir).join("host-frame"), "synthetic-disk-block".toArray())
            @Expect(f.stage("disk-failure").ok, false)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
            @Expect(f.sink.snapshot().size, 0)
            let body = "{\"object_kind\":\"merge_request\",\"project\":{\"path_with_namespace\":\"cangjie/compiler\"},\"object_attributes\":{\"iid\":12345,\"action\":\"open\",\"title\":\"中文🙂\",\"description\":\"review\",\"url\":\"https://example.invalid/pulls/12345\"},\"user\":{\"name\":\"tester\",\"username\":\"tester\"}}"
            @Expect(f.queue.enqueue(GitCodeWebhookDelivery("raw-disk-failure", "main", "Merge Request Hook", 1000, "body", "", "pending", 0, "", 0, ""), body.toArray()).ok, true)
            let batch = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 2000, maxItems: 1, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            @Expect(batch.ok, false)
            @Expect(f.state.hasSeen("gitcode:cangjie/compiler:pr:12345"), false)
            @Expect(f.queue.findStatus("raw-disk-failure"), "pending")
            @Expect(f.sink.snapshot().size, 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS1B2(): Unit {
        let f = BpSenderFixture()
        try {
            for (i in 0..100) {
                let id = "tick-${i}"
                let _ = f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray())
            }
            let loop = WebhookProcessorLoopRuntime(f.config, f.runtime, f.state, f.queue, pluginStdioMode: true)
            for (i in 0..100) {
                f.mono.store(i * 500)
                let tick = loop.tick(nowMs: 1000 + i * 500, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
                @Expect(tick.result.ok, true)
                @Expect(f.sender.flow.snapshot().windowCount <= 2, true)
            }
            @Expect(f.sink.snapshot().size, 2)
            @Expect(f.queue.countByStatus("pending"), 98)
            @Expect(f.queue.countByStatus("processing"), 0)
            // Receiver admission stays independent of the exhausted host window.
            @Expect(f.queue.enqueue(GitCodeWebhookDelivery("http-arrival", "test", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, ""), "{}".toArray()).ok, true)
        } finally { f.cleanup() }
    }
    @TestCase
    public func bpS2U1(): Unit {
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("a").sent, true)
            f.mono.store(500)
            @Expect(f.stage("b").sent, true)
            let lines = f.sink.snapshot()
            @Expect(f.ack(lines[0], "admission", "accepted").ok, true)
            @Expect(f.ack(lines[1], "admission", "accepted").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            f.mono.store(1000)
            @Expect(f.stage("c").sent, false)
            @Expect(f.ack(lines[0], "completion", "completed").ok, true)
            @Expect(f.queue.findStatus("a"), "processed")
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            @Expect(f.sender.resumePending("c", nowMs: 2000).sent, true)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2B1(): Unit {
        let f = BpSenderFixture()
        let oldLeasePath = getVariable("METIS_SERVICE_PLUGIN_LEASE_PATH")
        setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", f.dir.join("test.lease.json").toString())
        try {
            @Expect(f.stage("a").sent, true)
            f.mono.store(500)
            @Expect(f.stage("b").sent, true)
            let lines = f.sink.snapshot()
            @Expect(f.ack(lines[0], "admission", "accepted").ok, true)
            @Expect(f.ack(lines[1], "admission", "accepted").ok, true)
            f.mono.store(60000)
            @Expect(f.sender.flow.snapshot().pausedReason, "")
            @Expect(f.ack(lines[1], "completion", "completed").ok, true)
            @Expect(f.stage("c").sent, true)
            f.mono.store(90001)
            let loop = WebhookProcessorLoopRuntime(f.config, f.runtime, f.state, f.queue, pluginStdioMode: true)
            let _ = loop.tick(nowMs: 100000, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            let diagnostic = try { String.fromUtf8(File.readFrom(f.dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "invalid_response_encoding" }
            @Expect(diagnostic.contains("pausedReason=ack_uncertain"), true)
            @Expect(f.sender.flow.snapshot().pausedReason, "ack_uncertain")
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            @Expect(f.stage("d").sent, false)
            // A backwards wall clock is irrelevant; monotonic interval and reserved credits hold.
            f.mono.store(10)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            @Expect(f.stage("e").sent, false)
            @Expect(f.sink.snapshot().size, 3)
        } finally {
            setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", oldLeasePath ?? "")
            f.cleanup()
        }
    }

    @TestCase
    public func bpS2N1(): Unit {
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("a").sent, true)
            let line = f.sink.snapshot()[0]
            @Expect(f.ack(line, "completion", "completed").ok, false)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            let before = f.sender.flow.snapshot().windowBytes
            @Expect(f.sender.flow.complete("a", "wrong-token"), false)
            @Expect(f.sender.flow.snapshot().windowBytes, before)
            @Expect(f.ack(line, "admission", "accepted").ok, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
            @Expect(f.sender.flow.snapshot().windowBytes, 0)
            f.sender.flow.resetGeneration()
            f.mono.store(500)
            @Expect(f.stage("b").sent, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2B2(): Unit {
        let expected: Array<Int64> = [1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000, 60000, 60000]
        for (i in 0..10) {
            @Expect(computeHostRetryDeadline(1234, i + 1) - 1234, expected[i])
            @Expect(computeHostRetryDeadline(1234, i + 1, jitterMs: 999999) - 1234, min(60000, expected[i] + expected[i] / 10))
        }
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("retry").sent, true)
            for (i in 0..10) {
                let line = f.sink.snapshot()[i]
                let before = DateTime.now().toUnixTimeStamp().toMilliseconds()
                @Expect(f.ack(line, "admission", "queue_full").ok, true)
                @Expect(f.sender.flow.snapshot().windowCount, 0)
                let delivery = f.queue.loadDelivery("retry").getOrThrow()
                @Expect(delivery.nextAttemptAtMs >= before + expected[i], true)
                @Expect(delivery.nextAttemptAtMs <= DateTime.now().toUnixTimeStamp().toMilliseconds() + expected[i] + expected[i] / 10, true)
                @Expect(f.sender.resumePending("retry", nowMs: before).sent, false)
                f.mono.store((i + 1) * 500)
                @Expect(f.sender.resumePending("retry", nowMs: delivery.nextAttemptAtMs).sent, true)
                @Expect(f.sender.flow.snapshot().windowCount, 1)
            }
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2N2(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.stage("a")
            f.mono.store(500)
            let _ = f.stage("b")
            let started = MonoTime.now()
            for (method in ["heartbeat", "stop"]) {
                let frame = ServiceFrame("request", method, GCM_SERVICE_PLUGIN_ID, method: method, payload: "{}")
                let handled = handleGcmPluginInputLineWithJobs(encodeServiceFrame(frame).trimAscii(), f.config, f.runtime, f.state, f.jobs, webhookQueue: Some<WebhookQueue>(f.queue))
                @Expect(handled.ok, true)
                f.writer.writeFrame(handled.frame)
            }
            @Expect(f.sink.snapshot().size, 4)
            for (line in f.sink.snapshot()) { @Expect(decodeServiceFrame(line).ok, true) }
            @Expect((MonoTime.now() - started).toMilliseconds() < 1000, true)
            let loop = WebhookProcessorLoopRuntime(f.config, f.runtime, f.state, f.queue)
            @Expect(loop.stop().ok, true)
            @Expect(f.sender.availableSlots(), 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2N2MaximumIntervalWorkerStopIsInterruptible(): Unit {
        let f = BpSenderFixture(processor: WebhookProcessorConfig(hostSendMinIntervalMs: 60000))
        let worker = WebhookProcessorLoopRuntime(f.config, f.runtime, f.state, f.queue, pluginStdioMode: true)
        try {
            @Expect(f.queue.stageHostEventFrame("long-wait", "event-long-wait", encodeServiceFrame(f.frame("long-wait")).toArray()).ok, true)
            worker.start(eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            let deadline = MonoTime.now() + Duration.second * 2
            while (f.sink.snapshot().isEmpty() && MonoTime.now() < deadline) { sleep(Duration.millisecond) }
            @Expect(f.sink.snapshot().size, 1)
            // Let the actual worker enter its configured sixty-second pacing wait.
            sleep(Duration.millisecond * 20)
            let stopped = worker.stop()
            @Expect(stopped.ok, true)
            @Expect(stopped.workerSettled, true)
            @Expect(stopped.durationMs < 2000, true)
            @Expect(f.queue.countByStatus("awaiting-host"), 1)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
        } finally {
            @Expect(worker.stop().workerSettled, true)
            f.cleanup()
        }
    }

    @TestCase
    public func bpS2N2CancellationBeforeWaitDoesNotLoseWake(): Unit {
        let flow = GcmHostEventFlowController()
        let cancelled = AtomicBool(true)
        let finished = AtomicBool(false)
        // The notification deliberately precedes waitForChange's revision snapshot.
        flow.wake()
        let worker = spawn {
            flow.waitForChange(60000, cancelled: Some<() -> Bool>({ => cancelled.load() }))
            finished.store(true)
        }
        let deadline = MonoTime.now() + Duration.second
        while (!finished.load() && MonoTime.now() < deadline) { sleep(Duration.millisecond) }
        let returnedWithoutAnotherWake = finished.load()
        // Always release a failing implementation and join; never leave a test worker.
        flow.wake()
        let _ = worker.get()
        @Expect(returnedWithoutAnotherWake, true)
    }

    @TestCase
    public func bpS2B3(): Unit {
        let f = BpSenderFixture()
        let oldLeasePath = getVariable("METIS_SERVICE_PLUGIN_LEASE_PATH")
        setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", f.dir.join("test.lease.json").toString())
        try {
            let frame = f.frame("unicode", content: "中文🙂 token=synthetic-secret /Users/example/private")
            let result = f.sender.stageAndTrySend("unicode", "event-unicode", frame)
            @Expect(result.sent, true)
            @Expect(f.sink.snapshot().size, 1)
            @Expect(decodeServiceFrame(f.sink.snapshot()[0]).ok, true)
            let snapshot = f.sender.flow.snapshot()
            @Expect(snapshot.windowCount, 1)
            @Expect(snapshot.windowBytes, encodeServiceFrame(decodeServiceFrame(f.sink.snapshot()[0]).frame).toArray().size)
            @Expect(snapshot.deferred, 0)
            @Expect(snapshot.pausedReason, "")
            let text = try { String.fromUtf8(File.readFrom(f.dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "invalid_response_encoding" }
            @Expect(text.contains("windowCount=1"), true)
            @Expect(text.contains("windowBytes="), true)
            @Expect(text.contains("synthetic-secret"), false)
            @Expect(text.contains("/Users/example/private"), false)
            @Expect(text.contains("中文🙂"), false)
        } finally {
            setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", oldLeasePath ?? "")
            f.cleanup()
        }
    }

    @TestCase
    public func bpS2N2SameGenerationRestartKeepsAdmittedCredits(): Unit {
        let f = BpSenderFixture()
        var loop = None<WebhookProcessorLoopRuntime>
        let gateReleased = AtomicBool(false)
        let gateEntered = AtomicBool(false)
        try {
            let _ = f.stage("a")
            f.mono.store(500)
            let _ = f.stage("b")
            let lines = f.sink.snapshot()
            let _ = f.ack(lines[0], "admission", "accepted")
            let _ = f.ack(lines[1], "admission", "accepted")
            let _ = f.queue.stageHostEventFrame("c", "event-c", encodeServiceFrame(f.frame("c")).toArray())
            let worker = WebhookProcessorLoopRuntime(f.config, f.runtime, f.state, f.queue, pluginStdioMode: true,
                beforeTickForTest: Some<() -> Unit>({ =>
                    gateEntered.store(true)
                    while (!gateReleased.load()) { sleep(Duration.millisecond) }
                }))
            loop = Some<WebhookProcessorLoopRuntime>(worker)
            @Expect(worker.stop().ok, true)
            @Expect(f.queue.countByStatus("awaiting-host"), 2)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            worker.start(eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            let deadline = MonoTime.now() + Duration.second
            while (!gateEntered.load() && MonoTime.now() < deadline) { sleep(Duration.millisecond) }
            @Expect(gateEntered.load(), true)
            f.mono.store(1000)
            let _ = worker.tick(nowMs: 2000, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            @Expect(f.sink.snapshot().size, 2)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            @Expect(f.ack(lines[0], "completion", "completed").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
        } finally {
            gateReleased.store(true)
            match (loop) { case Some(value) =>
                let stopped = value.stop()
                @Expect(stopped.ok, true)
                @Expect(stopped.workerSettled, true)
            case None => () }
            f.cleanup()
        }
    }

    @TestCase
    public func bpS2P1(): Unit {
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("receipt").sent, true)
            let line = f.sink.snapshot()[0]
            let first = f.ack(line, "completion", "completed")
            @Expect(first.ok, false)
            @Expect(first.frame.payload.contains("completion_before_admission"), true)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            // Host's verified durable receipt replays admission before retrying completion.
            @Expect(f.ack(line, "admission", "accepted").ok, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.queue.findStatus("receipt"), "processed")
            @Expect(f.queue.countByStatus("processed"), 1)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2B3PendingAndRetryDiagnosticsTrackTransitions(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.queue.stageHostEventFrame("counter", "event-counter", encodeServiceFrame(f.frame("counter")).toArray())
            @Expect(f.queue.hostPendingCount(), 1)
            let delivery = f.queue.claim(1000, 1)[0]
            @Expect(delivery.deliveryId, "counter")
            @Expect(f.queue.hostPendingCount(), 0)
            @Expect(f.queue.deferPreparedHostFrame("counter", "send_interval", 0).ok, true)
            @Expect(f.queue.hostPendingCount(), 1)
            @Expect(f.sender.resumePending("counter", nowMs: 1000).sent, true)
            @Expect(f.queue.hostPendingCount(), 0)
            @Expect(f.ack(f.sink.snapshot()[0], "admission", "queue_full").ok, true)
            @Expect(f.queue.hostPendingCount(), 1)
            @Expect(f.queue.hostRetryAtMs() > DateTime.now().toUnixTimeStamp().toMilliseconds(), true)
            let retry = f.queue.loadDelivery("counter").getOrThrow()
            f.mono.store(500)
            @Expect(f.sender.resumePending("counter", nowMs: retry.nextAttemptAtMs).sent, true)
            @Expect(f.queue.hostPendingCount(), 0)
            @Expect(f.queue.hostRetryAtMs(), 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS1P1IdentityIsStableAndCollisionResistant(): Unit {
        let first = "event-甲🙂"
        let second = "event-乙🙂"
        @Expect(first.toArray().size, second.toArray().size)
        @Expect(first.toRuneArray().size, second.toRuneArray().size)
        @Expect(gcmHostEventIdentity(first), gcmHostEventIdentity(first))
        @Expect(gcmHostEventIdentity(first).size, 64)
        @Expect(gcmHostEventIdentity(first) != gcmHostEventIdentity(second), true)
        let f = BpSenderFixture()
        try {
            let a = GitCodeEvent(first, "test", "repo", "issue", "1", "tester", "", "", "中文🙂")
            let b = GitCodeEvent(second, "test", "repo", "issue", "2", "tester", "", "", "中文🙂")
            emitGcmAcceptedScanEvent("job", a, f.writer)
            f.mono.store(500)
            emitGcmAcceptedScanEvent("job", b, f.writer)
            f.mono.store(1000)
            emitGcmAcceptedScanEvent("job", a, f.writer)
            @Expect(f.sink.snapshot().size, 2)
            @Expect(f.queue.countByStatus("awaiting-host"), 2)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            @Expect(f.queue.hostPendingCount(), 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS1B1PreservesNativeProtocolFrameLimit(): Unit {
        for (size in [65535, 65536, 65537]) {
            let f = BpSenderFixture()
            try {
                let frame = f.frameOfSize("frame-boundary", size)
                @Expect(encodeServiceFrame(frame).toArray().size, size)
                let emitted = f.sender.stageAndTrySend("frame-boundary", "event-frame-boundary", frame)
                if (size <= 65536) {
                    @Expect(emitted.sent, true)
                    @Expect(f.sender.flow.snapshot().windowBytes, size)
                    @Expect(decodeServiceFrame(f.sink.snapshot()[0]).ok, true)
                } else {
                    @Expect(emitted.status, "host_frame_over_budget")
                    @Expect(f.sink.snapshot().size, 0)
                    @Expect(f.queue.findStatus("frame-boundary"), "pending")
                    @Expect(exists(Path(f.queue.loadDelivery("frame-boundary").getOrThrow().hostFramePath)), true)
                }
            } finally { f.cleanup() }
        }
    }

    @TestCase
    public func bpS2U1CompletionDiskFailureRetainsCredit(): Unit {
        let f = BpSenderFixture()
        try {
            @Expect(f.stage("completion-disk").sent, true)
            let line = f.sink.snapshot()[0]
            @Expect(f.ack(line, "admission", "accepted").ok, true)
            let processed = Path(f.queue.queueDir).join("processed")
            remove(processed, recursive: true)
            File.writeTo(processed, "synthetic-disk-block".toArray())
            @Expect(f.ack(line, "completion", "completed").ok, false)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            @Expect(f.queue.findStatus("completion-disk"), "awaiting-host")
            remove(processed)
            Directory.create(processed)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
            @Expect(f.queue.findStatus("completion-disk"), "processed")
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS2N1WrongAckIdentityNeverReleasesCredit(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.stage("identity")
            let line = f.sink.snapshot()[0]
            let frame = decodeServiceFrame(line).frame
            let payload = JsonValue.fromStr(frame.payload).asObject()
            payload.put("attemptToken", JsonString("wrong-attempt"))
            let wrong = ServiceFrame(frame.frameType, frame.frameId, frame.serviceId, method: frame.method,
                capabilityId: frame.capabilityId, correlationId: "wrong-attempt", payload: payload.toJsonString())
            @Expect(f.ack(encodeServiceFrame(wrong), "admission", "accepted").ok, false)
            @Expect(f.ack(encodeServiceFrame(wrong), "completion", "completed").ok, false)
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            @Expect(f.queue.findStatus("identity"), "awaiting-host")
            f.complete(line)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpArch02(): Unit {
        let f = BpSenderFixture()
        let oldLeasePath = getVariable("METIS_SERVICE_PLUGIN_LEASE_PATH")
        setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", f.dir.join("test.lease.json").toString())
        try {
            let frame = f.frame("arch", content: "中文🙂 token=synthetic-arch-secret /Users/example/private/payload-sentinel")
            @Expect(f.sender.stageAndTrySend("arch", "event-arch", frame).sent, true)
            f.mono.store(500)
            @Expect(f.stage("arch-second").sent, true)
            let business = f.sink.snapshot()[0]
            let rejectedCompletion = f.ack(business, "completion", "completed")
            @Expect(rejectedCompletion.ok, false)
            f.writer.writeFrame(rejectedCompletion.frame)
            for (method in ["heartbeat", "stop"]) {
                let request = ServiceFrame("request", method, GCM_SERVICE_PLUGIN_ID, method: method, payload: "{}")
                let handled = handleGcmPluginInputLineWithJobs(encodeServiceFrame(request), f.config, f.runtime, f.state, f.jobs, webhookQueue: Some<WebhookQueue>(f.queue))
                @Expect(handled.ok, true)
                f.writer.writeFrame(handled.frame)
            }
            @Expect(f.sink.snapshot().size, 5)
            for (line in f.sink.snapshot()) {
                @Expect(decodeServiceFrame(line).ok, true)
                @Expect(line.contains("\n"), false)
            }
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            let diagnostic = try { String.fromUtf8(File.readFrom(f.dir.join("listener-diagnostics.log"))) } catch (_: Exception) { "invalid_response_encoding" }
            for (field in ["windowCount=", "windowBytes=", "deferred=", "oldestUnackedAgeMs=", "pausedReason=", "pending=", "retryAt="]) { @Expect(diagnostic.contains(field), true) }
            for (secret in ["synthetic-arch-secret", "/Users/example/private", "payload-sentinel", "中文🙂"]) { @Expect(diagnostic.contains(secret), false) }
        } finally {
            setVariable("METIS_SERVICE_PLUGIN_LEASE_PATH", oldLeasePath ?? "")
            f.cleanup()
        }
    }

    @TestCase
    public func bpS2B2SlowIoUsesActualEmissionDeadline(): Unit {
        for (mode in ["prewrite", "write", "uncertain-write"]) {
            let f = BpSenderFixture()
            try {
                let clock = f.mono
                let firstPrewrite = AtomicBool(true)
                let sink = BpPacingLineSink(clock, mode != "prewrite", mode == "uncertain-write", { line => f.complete(line) })
                let writer = GcmPluginStdioWriter(sink)
                let sender = GcmHostEventSender(f.queue, writer, clock: Some<() -> Int64>({ => clock.load() }), beforeWriteForTest: Some<() -> Unit>({ =>
                    if (mode == "prewrite" && firstPrewrite.load()) {
                        firstPrewrite.store(false)
                        clock.store(clock.load() + 1000)
                    }
                }))
                let _ = sender.stageAndTrySend("pacing-first", "event-pacing-first", f.frame("pacing-first"))
                @Expect(clock.load(), 1000)
                @Expect(sink.lines.size, 1)
                // ACK completed synchronously before writer returned; there is no credit to hide a pacing bug.
                @Expect(sender.flow.snapshot().windowCount, 0)
                @Expect(f.queue.findStatus("pacing-first"), "processed")
                let immediate = sender.stageAndTrySend("pacing-next", "event-pacing-next", f.frame("pacing-next"))
                @Expect(immediate.sent, false)
                @Expect(sink.lines.size, 1)
                if (immediate.sent) {
                    @Expect(sink.writtenAt[1] - sink.writtenAt[0], 500)
                    continue
                }
                clock.store(1499)
                @Expect(sender.resumePending("pacing-next").sent, false)
                clock.store(1500)
                @Expect(sender.resumePending("pacing-next").sent, true)
                @Expect(sink.lines.size, 2)
                @Expect(sink.writtenAt[1] - sink.writtenAt[0], 500)
            } finally { f.cleanup() }
        }
    }

}
