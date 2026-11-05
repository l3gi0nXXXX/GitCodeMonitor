package gitcodemonitor

import std.fs.{Directory, Path, remove}
import std.env.getProcessId
import std.time.*
import std.sync.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue
import std.fs.File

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

    @TestCase
    public func f11U1RemainingIntervalUsesMonotonicWriteFinish(): Unit {
        f11FlowCase("U1", { flow, mono, _ =>
            @Assert(flow.remainingSendIntervalMs(), 0)
            @Assert(flow.tryReserve("a", "old", 10).ok, true)
            let revision = flow.changeRevision()
            for ((now, expected) in [(200, 300), (388, 112), (499, 1), (500, 0), (501, 0)]) {
                mono.store(now)
                @Assert(flow.remainingSendIntervalMs(), expected)
                @Assert(flow.changeRevision(), revision)
                @Assert(flow.snapshot().windowCount, 1)
                @Assert(flow.snapshot().windowBytes, 10)
                @Assert(flow.snapshot().generation, 1)
                @Assert(flow.snapshot().deferred, 0)
            }
            mono.store(1000); flow.recordWriteFinished(1)
            mono.store(1499); @Assert(flow.remainingSendIntervalMs(), 1)
            mono.store(1500); @Assert(flow.remainingSendIntervalMs(), 0)
            @Assert(flow.changeRevision(), revision)
        })
    }

    @TestCase
    public func f11B1BoundaryResetAndStaleGenerationDoNotMoveDeadline(): Unit {
        f11FlowCase("B1", { flow, mono, _ =>
            let old = flow.tryReserve("a", "old", 10)
            @Assert(old.ok, true)
            mono.store(499); @Assert(flow.tryReserve("next", "next", 10).status, "send_interval")
            mono.store(500); @Assert(flow.tryReserve("next", "next", 10).ok, true)
            flow.resetGeneration()
            @Assert(flow.remainingSendIntervalMs(), 0)
            @Assert(flow.snapshot().windowCount, 0)
            let fresh = flow.tryReserve("a", "new", 20)
            @Assert(fresh.ok, true)
            @Assert(flow.complete("a", "old"), false)
            mono.store(900); flow.recordWriteFinished(old.generation)
            @Assert(flow.remainingSendIntervalMs(), 100)
            @Assert(flow.snapshot().windowCount, 1)
            mono.store(1000); @Assert(flow.remainingSendIntervalMs(), 0)
            flow.recordWriteFinished(fresh.generation)
            mono.store(1499); @Assert(flow.remainingSendIntervalMs(), 1)
            mono.store(1500); @Assert(flow.remainingSendIntervalMs(), 0)
            @Assert(flow.markAdmitted("a", "new"), true)
            @Assert(flow.complete("a", "new"), true)
            @Assert(flow.snapshot().windowBytes, 0)
        })
    }

    @TestCase
    public func f11N1ChangeBeforeWaitAndCancellationArePersistent(): Unit {
        for (kind in ["admission", "wake", "reset", "cancel", "unchanged"]) {
            f11FlowCase("N1-" + kind, { flow, _, dir =>
                @Assert(flow.tryReserve("a", "t", 10).ok, true)
                let revision = flow.changeRevision()
                let cancelled = AtomicBool(kind == "cancel")
                if (kind == "admission") { @Assert(flow.markAdmitted("a", "t"), true) }
                else if (kind == "wake") { flow.wake() }
                else if (kind == "reset") { flow.resetGeneration() }
                f11ObserveFlowWait(flow, revision, cancelled, kind != "unchanged", dir)
            })
        }
    }


}

private func f11FlowCase(name: String, action: (GcmHostEventFlowController, AtomicInt64, Path) -> Unit): Unit {
    let dir = Directory.createTemp("/tmp")
    let mono = AtomicInt64(0)
    let flow = GcmHostEventFlowController(clock: Some<() -> Int64>({ => mono.load() }))
    var formal = false; var saved = false; var firstError = None<Exception>
    try {
        File.writeTo(dir.join("f11-flow.owner"), "gcm-f11-flow-v1\ntestPid:${getProcessId()}\ncase:${name}\n".toArray())
        println("F11-FLOW fixture=${dir.fileName};case=${name}")
        action(flow, mono, dir); formal = true
    } catch (error: Exception) { firstError = Some(error) }
    finally {
        try {
            File.writeTo(dir.join("formal-before-cleanup.json"),
                "{\"formal\":${formal},\"beforeCleanup\":true,\"windowCount\":${flow.snapshot().windowCount},\"windowBytes\":${flow.snapshot().windowBytes}}".toArray())
            saved = true
        } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
        if (formal && saved && firstError.isNone()) {
            try { remove(dir, recursive: true) } catch (error: Exception) { firstError = Some(error) }
        }
    }
    if (let Some(error) <- firstError) { throw error }
}

private func f11ObserveFlowWait(flow: GcmHostEventFlowController, revision: Int64, cancelled: AtomicBool,
    expectEarly: Bool, dir: Path): Unit {
    let entered = AtomicBool(false); let released = AtomicBool(false); let settled = AtomicBool(false)
    let returnedEarly = AtomicBool(false); let failed = AtomicBool(false)
    let observationDeadline = MonoTime.now() + Duration.second * 2
    let worker = spawn {
        try {
            entered.store(true)
            flow.waitForChange(60000, cancelled: Some<() -> Bool>({ => cancelled.load() }), observedRevision: Some(revision))
            returnedEarly.store(!released.load())
        } catch (_: Exception) { failed.store(true) }
        finally { settled.store(true) }
    }
    var joined = false; var firstError = None<Exception>
    try {
        if (!expectEarly) {
            while (!entered.load() && MonoTime.now() < observationDeadline) { sleep(Duration.millisecond) }
            @Assert(entered.load(), true)
            // Black-box control only: this does not claim observation of Condition's private wait entry.
            released.store(true); flow.wake()
        }
        let remaining = observationDeadline - MonoTime.now(); @Assert(remaining > Duration.Zero, true)
        let _ = worker.get(remaining); joined = settled.load()
        @Assert(joined && !failed.load(), true)
        @Assert(returnedEarly.load(), expectEarly)
    } catch (error: Exception) { firstError = Some(error) }
    finally {
        let cleanupDeadline = MonoTime.now() + Duration.second * 2
        try {
            File.writeTo(dir.join("wait-before-fallback.json"),
                "{\"joined\":${joined},\"settled\":${settled.load()},\"returnedBeforeRelease\":${returnedEarly.load()},\"failed\":${failed.load()}}".toArray())
        } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
        finally {
            released.store(true); cancelled.store(true); flow.wake()
            if (!joined) {
                try {
                    let remaining = cleanupDeadline - MonoTime.now()
                    if (remaining <= Duration.Zero) { throw Exception("f11_wait_cleanup_deadline") }
                    let _ = worker.get(remaining); joined = settled.load()
                } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
            }
        }
        if ((!joined || MonoTime.now() > cleanupDeadline) && firstError.isNone()) {
            firstError = Some(Exception("f11_wait_cleanup_pending"))
        }
    }
    if (let Some(error) <- firstError) { throw error }
}
