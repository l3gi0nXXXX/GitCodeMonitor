package gitcodemonitor

import std.collection.*
import std.fs.{Directory, File, Path, exists}
import std.sync.*
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

@Test
public class GcmHostEventBackpressureTests {
    @TestCase
    public func bpS3U1(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.stage("finished")
            let completed = f.sink.snapshot()[0]
            f.complete(completed)
            f.mono.store(500)
            let _ = f.stage("unfinished")
            let oldLine = f.sink.snapshot()[1]
            let _ = f.ack(oldLine, "admission", "accepted")
            f.sender.fence()
            @Expect(f.queue.recoverAwaitingHost().ok, true)
            let newSink = GcmMemoryLineSink()
            let newWriter = GcmPluginStdioWriter(newSink)
            let clock = f.mono
            let next = newWriter.ensureHostSender(f.queue, f.config.webhook.processor, clock: Some<() -> Int64>({ => clock.load() }))
            @Expect(next.resumePending("unfinished", nowMs: 2000).sent, true)
            @Expect(next.flow.snapshot().windowCount, 1)
            @Expect(f.ack(oldLine, "completion", "completed").ok, false)
            @Expect(next.flow.snapshot().windowCount, 1)
            @Expect(next.resumePending("finished", nowMs: 2000).sent, false)
            @Expect(newSink.snapshot().size, 1)
            f.complete(newSink.snapshot()[0])
            @Expect(f.queue.countByStatus("processed"), 2)
            @Expect(next.flow.snapshot().windowCount, 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS3B1(): Unit {
        let f = BpSenderFixture()
        try {
            for (i in 0..10000) {
                let id = "backlog-${i}"
                @Expect(f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray()).ok, true)
            }
            @Expect(f.queue.hostPendingCount(), 10000)
            for (i in 0..100) {
                f.mono.store(i * 500)
                let result = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 1000 + i * 500,
                    maxItems: 20, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
                @Expect(result.ok, true)
                @Expect(result.claimed <= 2, true)
                @Expect(f.sender.flow.snapshot().windowCount <= 2, true)
                @Expect(f.sender.flow.snapshot().windowBytes <= 524288, true)
            }
            @Expect(f.sink.snapshot().size, 2)
            @Expect(f.queue.hostPendingCount(), 9998)
            @Expect(f.queue.countByStatus("processing"), 0)
            // The unread backlog remains files, not an array of decoded frames in sender memory.
            @Expect(f.queue.countByStatus("pending"), 9998)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS3P1(): Unit {
        let f = BpSenderFixture()
        try {
            for (i in 0..100) {
                let id = "drain-${i}"
                let _ = f.queue.stageHostEventFrame(id, "event-${id}", encodeServiceFrame(f.frame(id)).toArray())
            }
            let effects = HashSet<String>()
            for (i in 0..2) {
                f.mono.store(i * 500)
                let _ = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 1000 + i * 500, maxItems: 20, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
            }
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            for (i in 0..100) {
                let line = f.sink.snapshot()[i]
                let eventId = firstJsonString(JsonValue.fromStr(decodeServiceFrame(line).frame.payload).asObject(), ["eventId"])
                @Expect(effects.contains(eventId), false)
                effects.add(eventId)
                f.complete(line)
                f.mono.store((i + 2) * 500)
                let _ = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 2000 + i * 500, maxItems: 20, eventWriter: Some<GcmPluginStdioWriter>(f.writer))
                @Expect(f.sender.flow.snapshot().windowCount <= 2, true)
                @Expect(f.sender.flow.snapshot().windowBytes <= 524288, true)
            }
            @Expect(effects.size, 100)
            @Expect(f.sink.snapshot().size, 100)
            @Expect(f.queue.countByStatus("processed"), 100)
            @Expect(f.queue.countByStatus("pending"), 0)
            @Expect(f.queue.countByStatus("awaiting-host"), 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpS3N1(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.stage("a")
            f.mono.store(500)
            let _ = f.stage("b")
            let lines = f.sink.snapshot()
            let _ = f.ack(lines[0], "admission", "queue_full")
            let retry = f.queue.loadDelivery("a").getOrThrow()
            @Expect(f.sender.flow.snapshot().windowCount, 1)
            @Expect(f.sender.resumePending("a", nowMs: retry.nextAttemptAtMs - 1).sent, false)
            f.mono.store(1000)
            @Expect(f.sender.resumePending("a", nowMs: retry.nextAttemptAtMs).sent, true)
            @Expect(f.sender.flow.snapshot().windowCount, 2)
            f.mono.store(32000)
            @Expect(f.stage("paused").sent, false)
            @Expect(f.sender.flow.snapshot().pausedReason, "ack_uncertain")
            // Late valid acknowledgements resolve uncertainty without releasing accepted work.
            let _ = f.ack(lines[1], "admission", "accepted")
            let _ = f.ack(f.sink.snapshot()[2], "admission", "accepted")
            @Expect(f.sender.flow.snapshot().pausedReason, "")
            f.complete(lines[1])
            f.complete(f.sink.snapshot()[2])
            @Expect(f.sender.flow.snapshot().windowCount, 0)
            @Expect(f.sender.resumePending("paused", nowMs: 100000).sent, true)
            f.complete(f.sink.snapshot()[3])
            @Expect(f.queue.countByStatus("processed"), 3)
            f.sender.fence()
            @Expect(f.sender.availableSlots(), 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpH01(): Unit {
        let f = BpSenderFixture()
        try {
            let _ = f.stage("historical")
            let line = f.sink.snapshot()[0]
            @Expect(f.ack(line, "completion", "completed").ok, false)
            @Expect(f.ack(line, "admission", "accepted").ok, true)
            @Expect(f.ack(line, "admission", "accepted").ok, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.ack(line, "completion", "completed").ok, true)
            @Expect(f.queue.countByStatus("processed"), 1)
            @Expect(f.queue.countByStatus("awaiting-host"), 0)
            @Expect(f.sender.flow.snapshot().windowCount, 0)
        } finally { f.cleanup() }
    }

    @TestCase
    public func bpH02(): Unit {
        let f = BpSenderFixture()
        try {
            let event = GitCodeEvent("compat", "test", "repo", "issue", "1", "tester", "", "", "中文🙂")
            let host = MetisHostClient()
            let emitted = emitGcmAcceptedEvent(event, host)
            let original = JsonValue.fromStr(emitted.frame.payload).asObject()
            @Expect(firstJsonString(original, ["eventId"]), "compat")
            @Expect(firstJsonString(original, ["content"]), "中文🙂")
            @Expect(firstJsonString(original, ["deliveryId"]), "")
            @Expect(firstJsonString(original, ["attemptToken"]), "")
            @Expect(emitted.frame.frameId, "accepted-compat")
            @Expect(host.emitted.size, 1)
            // Disabling HTTP/raw-webhook processing does not strand scan's durable host outbox.
            f.config.webhook = WebhookReceiverConfig(queueDir: f.queue.queueDir, processor: WebhookProcessorConfig(enabled: false))
            let _ = f.queue.stageHostEventFrame("scan-pending", "event-scan-pending", encodeServiceFrame(f.frame("scan-pending")).toArray())
            let _ = f.queue.enqueue(GitCodeWebhookDelivery("raw-disabled", "main", "Issue Hook", 1000, "", "", "pending", 0, "", 0, ""), "{}".toArray())
            let result = processWebhookBatch(f.config, f.runtime, f.state, f.queue, nowMs: 2000, maxItems: 20,
                eventWriter: Some<GcmPluginStdioWriter>(f.writer), pluginStdioMode: true)
            @Expect(result.sent, 1)
            @Expect(f.queue.findStatus("raw-disabled"), "pending")
            @Expect(f.queue.findStatus("scan-pending"), "awaiting-host")
        } finally { f.cleanup() }
    }
}
