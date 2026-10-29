package gitcodemonitor

import std.fs.{Directory, Path, remove}
import std.env.getProcessId
import std.time.*
import std.sync.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

@Test
public class GcmHostEventFlowControlTests {
    @TestCase
    public func bpS0U1LegacySendPath(): Unit {
        let dir = Path("/tmp").join("gcm-bp-legacy-${getProcessId()}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(dir, recursive: true)
        try {
            let config = defaultConfig()
            config.statePath = dir.join("state.json").toString()
            config.webhook = WebhookReceiverConfig(queueDir: dir.join("queue").toString())
            let queue = WebhookQueue(config.webhook.queueDir)
            for (i in 0..100) {
                let id = "legacy-${i}"
                let token = "old-${i}"
                let eventId = "event-${i}"
                let frame = ServiceFrame("event", token, GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", correlationId: token, payload: "{\"deliveryId\":\"${id}\",\"eventId\":\"${eventId}\",\"attemptToken\":\"${token}\"}")
                @Expect(queue.enqueue(GitCodeWebhookDelivery(id, "main", "Issue Hook", 1000, "body", "", "pending", 0, "", 0, "ip"), "{}".toArray()).ok, true)
                @Expect(queue.claim(1000, 1).size, 1)
                @Expect(queue.markAwaitingHost(id, eventId, token, encodeServiceFrame(frame)).ok, true)
            }
            @Expect(queue.recoverAwaitingHost().ok, true)
            let sink = GcmMemoryLineSink()
            let writer = GcmPluginStdioWriter(sink)
            let mono = AtomicInt64(0)
            let _ = writer.ensureHostSender(queue, config.webhook.processor, clock: Some<() -> Int64>({ => mono.load() }))
            let runtime = RuntimeContainer(config, sender: Some<HttpSender>(FakeHttpSender()))
            let state = MonitorState()
            for (i in 0..5) {
                mono.store(i * 500)
                let result = processWebhookBatch(config, runtime, state, queue, nowMs: 2000 + i * 1000, maxItems: 20, eventWriter: Some<GcmPluginStdioWriter>(writer))
                @Expect(result.ok, true)
            }
            @Expect(sink.snapshot().size, 2)
            @Expect(queue.countByStatus("processing"), 0)
        } finally {
            remove(dir, recursive: true)
        }
    }
    @TestCase
    public func bpS0U1(): Unit {
        let now = AtomicInt64(0)
        let flow = GcmHostEventFlowController(clock: Some<() -> Int64>({ => now.load() }))
        var accepted: Int64 = 0
        for (i in 0..100) {
            if (flow.tryReserve("d-${i}", "t-${i}", 100).ok) { accepted++ }
            now.store(min(1000, now.load() + 500))
        }
        @Expect(accepted, 2)
        @Expect(flow.snapshot().windowCount, 2)
        @Expect(flow.tryReserve("other", "other", 100).status, "window_full")
    }

    @TestCase
    public func bpS0B1(): Unit {
        let now = AtomicInt64(0)
        let flow = GcmHostEventFlowController(clock: Some<() -> Int64>({ => now.load() }))
        let text = "中文🙂"
        @Expect(text.toArray().size, 10)
        @Expect(flow.tryReserve("unicode", "t", text.toArray().size).ok, true)
        now.store(now.load() + 500)
        @Expect(flow.tryReserve("exact", "t2", 524288 - text.toArray().size).ok, true)
        @Expect(flow.snapshot().windowBytes, 524288)
        let other = GcmHostEventFlowController()
        @Expect(other.tryReserve("oversize", "t", 524289).status, "host_frame_over_budget")
    }

    @TestCase
    public func bpS0P1(): Unit {
        let now = AtomicInt64(0)
        let flow = GcmHostEventFlowController(clock: Some<() -> Int64>({ => now.load() }))
        @Expect(flow.tryReserve("a", "t1", 10).ok, true)
        now.store(now.load() + 500)
        @Expect(flow.tryReserve("b", "t2", 20).ok, true)
        @Expect(flow.markAdmitted("a", "t1"), true)
        @Expect(flow.complete("a", "t1"), true)
        @Expect(flow.snapshot().windowCount, 1)
        now.store(now.load() + 500)
        @Expect(flow.tryReserve("c", "t3", 30).ok, true)
        @Expect(flow.snapshot().windowCount, 2)
        @Expect(flow.snapshot().windowBytes, 50)
    }

    @TestCase
    public func bpS0N1(): Unit {
        for (value in [0, -1, 3, 9223372036854775807]) {
            @Expect(validateWebhookReceiverConfig(WebhookReceiverConfig(processor: WebhookProcessorConfig(maxHostInFlight: value))).status, "invalid_config")
        }
        for (value in [0, -1, 524289]) {
            @Expect(validateWebhookReceiverConfig(WebhookReceiverConfig(processor: WebhookProcessorConfig(maxHostInFlightBytes: value))).status, "invalid_config")
        }
        for (value in [0, -1, 499, 60001]) {
            @Expect(validateWebhookReceiverConfig(WebhookReceiverConfig(processor: WebhookProcessorConfig(hostSendMinIntervalMs: value))).status, "invalid_config")
        }
        let config = defaultConfig()
        applyWebhookSection(config, JsonValue.fromStr("{\"processor\":{\"maxHostInFlight\":0}}").asObject())
        @Expect(validateWebhookReceiverConfig(config.webhook).status, "invalid_config")
        applyWebhookSection(config, JsonValue.fromStr("{\"processor\":{\"maxHostInFlight\":1,\"maxHostInFlightBytes\":1024,\"hostSendMinIntervalMs\":750}}").asObject())
        @Expect(config.webhook.processor.maxHostInFlight, 1)
        @Expect(config.webhook.processor.maxHostInFlightBytes, 1024)
        @Expect(config.webhook.processor.hostSendMinIntervalMs, 750)
        let flow = GcmHostEventFlowController()
        @Expect(flow.tryReserve("d", "old", 10).ok, true)
        @Expect(flow.complete("d", "old"), false)
        flow.resetGeneration()
        @Expect(flow.tryReserve("d", "new", 20).ok, true)
        @Expect(flow.complete("d", "old"), false)
        @Expect(flow.markAdmitted("d", "new"), true)
        @Expect(flow.complete("d", "new"), true)
        @Expect(flow.complete("d", "new"), false)
        @Expect(flow.snapshot().windowCount, 0)
        @Expect(flow.snapshot().windowBytes, 0)
    }

}
