package gitcodemonitor

import std.fs.{File, FileInfo, Path}
import stdx.crypto.digest.SHA256
import std.sync.*
import std.time.*
import stdx.encoding.json.{JsonString, JsonValue}

// Durable identities must be collision-resistant; hashRawPayload is a redacted size summary.
public func gcmHostEventIdentity(value: String): String {
    let hash = SHA256()
    hash.write(value.toArray())
    let output = StringBuilder()
    let digits = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
    for (byte in hash.finish()) { output.append(digits[Int64(byte >> 4)]); output.append(digits[Int64(byte & 0x0f)]) }
    output.toString()
}

public class GcmHostEventSendResult {
    public let ok: Bool
    public let status: String
    public let sent: Bool
    public let prepared: Bool
    public init(ok: Bool, status: String, sent!: Bool = false, prepared!: Bool = false) {
        this.ok = ok; this.status = status; this.sent = sent; this.prepared = prepared
    }
}

public func computeHostRetryDeadline(nowMs: Int64, attempt: Int64, jitterMs!: Int64 = 0): Int64 {
    var delay: Int64 = 1000
    for (_ in 0..min(6, max(0, attempt - 1))) { delay = min(60000, delay * 2) }
    nowMs + min(60000, delay + min(delay / 10, max(0, jitterMs)))
}

// One sender is attached to the process writer and shared by webhook/history/scan producers.
// It never waits for a credit; deferred work stays in the existing durable queue.
public class GcmHostEventSender {
    public let flow: GcmHostEventFlowController
    public let queue: WebhookQueue
    private let writer: GcmPluginStdioWriter
    private let beforeWriteForTest: ?() -> Unit
    private let sendLock = Mutex()
    private var lastDiagnostic: String = ""
    private let diagnosticLock = Mutex()
    private let fenced = AtomicBool(false)

    public init(queue: WebhookQueue, writer: GcmPluginStdioWriter, config!: WebhookProcessorConfig = WebhookProcessorConfig(), clock!: ?() -> Int64 = None<() -> Int64>, beforeWriteForTest!: ?() -> Unit = None<() -> Unit>) {
        this.queue = queue; this.writer = writer
        this.beforeWriteForTest = beforeWriteForTest
        this.flow = GcmHostEventFlowController(config: config, clock: clock)
        queue.attachHostSender(this)
    }

    public func availableSlots(): Int64 {
        if (this.fenced.load()) { return 0 }
        let slots = this.flow.availableSlots()
        diagnose()
        slots
    }
    public func fence(): Unit { this.fenced.store(true); this.flow.wake() }
    public func resumeSameGeneration(): Unit { this.fenced.store(false); this.flow.wake() }


    public func stageAndTrySend(deliveryId: String, eventId: String, frame: ServiceFrame, nowMs!: Int64 = DateTime.now().toUnixTimeStamp().toMilliseconds()): GcmHostEventSendResult {
        synchronized(this.sendLock) {
            let prepared = this.queue.stageHostEventFrame(deliveryId, eventId, encodeServiceFrame(frame).toArray())
            if (!prepared.ok) { return GcmHostEventSendResult(false, prepared.status) }
            if (prepared.status == "already_staged") { return GcmHostEventSendResult(true, prepared.status, prepared: true) }
            let result = sendPreparedLocked(deliveryId, nowMs)
            GcmHostEventSendResult(result.ok, result.status, sent: result.sent, prepared: true)
        }
    }

    public func resumePending(deliveryId: String, nowMs!: Int64 = DateTime.now().toUnixTimeStamp().toMilliseconds()): GcmHostEventSendResult {
        synchronized(this.sendLock) { sendPreparedLocked(deliveryId, nowMs) }
    }

    public func emitAcceptedEvent(frame: ServiceFrame, deliveryId: String, eventId: String): GcmHostEventSendResult {
        stageAndTrySend(deliveryId, eventId, frame)
    }

    public func recordAdmitted(deliveryId: String, token: String): Unit { let _ = this.flow.markAdmitted(deliveryId, token); diagnose() }
    public func recordCompleted(deliveryId: String, token: String): Unit { let _ = this.flow.complete(deliveryId, token); diagnose() }
    public func recordRejected(deliveryId: String, token: String): Unit { let _ = this.flow.rejectAndSchedule(deliveryId, token); diagnose() }

    public func retryDeadline(deliveryId: String, nowMs: Int64): Int64 {
        let delivery = this.queue.loadDelivery(deliveryId)
        let attempt = match (delivery) { case Some(value) => value.admissionAttempt; case None => 1 }
        // Per-identity jitter is deterministic, bounded and never includes raw identity in diagnostics.
        let jitter = Int64(gcmHostEventIdentity(deliveryId).toArray()[0]) % 101
        computeHostRetryDeadline(nowMs, attempt, jitterMs: jitter)
    }

    private func sendPreparedLocked(id: String, nowMs: Int64): GcmHostEventSendResult {
        if (this.fenced.load()) { return GcmHostEventSendResult(true, "sender_fenced") }
        let delivery = match (this.queue.loadDelivery(id)) {
            case Some(value) => value
            case None => return GcmHostEventSendResult(false, "delivery_not_found")
        }
        if (delivery.status == "awaiting-host" || delivery.status == "processed") { return GcmHostEventSendResult(true, "already_in_flight") }
        if (delivery.nextAttemptAtMs > nowMs) { return GcmHostEventSendResult(true, "retry_deferred") }
        let expected = Path(this.queue.queueDir).join("host-frame").join("${sanitizeDeliveryIdForPath(id)}.jsonl").toString()
        if (delivery.hostFramePath != expected) { return deferInvalid(id, "host_frame_path_invalid", nowMs) }
        let frameLimit = min(this.flow.maxFrameBytes(), ServiceFrameLimits().maxFrameBytes)
        let frameBytes = try { FileInfo(Path(expected)).size } catch (_: Exception) { return deferInvalid(id, "host_frame_unreadable", nowMs) }
        if (frameBytes > frameLimit) {
            let deferred = this.queue.deferPreparedHostFrame(id, "host_frame_over_budget", nowMs + 60000)
            this.flow.noteDeferred("host_frame_over_budget")
            diagnose()
            return GcmHostEventSendResult(deferred.ok, "host_frame_over_budget")
        }
        let bytes = try { File.readFrom(Path(expected)) } catch (_: Exception) {
            return deferInvalid(id, "host_frame_unreadable", nowMs)
        }
        let text = try { String.fromUtf8(bytes) } catch (_: Exception) {
            return deferInvalid(id, "invalid_response_encoding", nowMs)
        }
        let decoded = decodeServiceFrame(text, maxBytes: frameLimit)
        if (!decoded.ok || decoded.frame.method != "emitCapabilityEvent" || decoded.frame.capabilityId != "gitcode.event.accepted") { return deferInvalid(id, "malformed_host_frame", nowMs) }
        let payload = try { JsonValue.fromStr(decoded.frame.payload).asObject() } catch (_: Exception) { return deferInvalid(id, "malformed_host_frame", nowMs) }
        let eventId = firstJsonString(payload, ["eventId"])
        if (eventId.isEmpty() || firstJsonString(payload, ["deliveryId"]) != id) { return deferInvalid(id, "host_identity_mismatch", nowMs) }
        let token = "${sanitizeDeliveryIdForPath(id)}:${delivery.receivedAtMs}:${gcmHostEventIdentity(eventId)}:${delivery.admissionAttempt + 1}"
        payload.put("attemptToken", JsonString(token))
        let frame = ServiceFrame(decoded.frame.frameType, token, GCM_SERVICE_PLUGIN_ID, method: decoded.frame.method, capabilityId: decoded.frame.capabilityId, correlationId: token, payload: payload.toJsonString())
        let encoded = encodeServiceFrame(frame)
        if (encoded.toArray().size > frameLimit) {
            let deferred = this.queue.deferPreparedHostFrame(id, "host_frame_over_budget", nowMs + 60000)
            this.flow.noteDeferred("host_frame_over_budget")
            diagnose()
            return GcmHostEventSendResult(deferred.ok, "host_frame_over_budget")
        }
        let credit = this.flow.tryReserve(id, token, encoded.toArray().size)
        if (!credit.ok) {
            let retryAt = if (credit.status == "host_frame_over_budget") { nowMs + 60000 } else { 0 }
            let deferred = this.queue.deferPreparedHostFrame(id, credit.status, retryAt)
            diagnose()
            return GcmHostEventSendResult(deferred.ok, if (deferred.ok) { credit.status } else { deferred.status })
        }
        let processing = if (delivery.status == "processing") { Some<GitCodeWebhookDelivery>(delivery) } else { this.queue.claimForHostSend(id, nowMs) }
        if (processing.isNone()) {
            let _ = this.flow.rejectAndSchedule(id, token)
            return GcmHostEventSendResult(false, "queue_claim_failed")
        }
        let committed = this.queue.markAwaitingHost(id, eventId, token, encoded)
        if (!committed.ok) {
            // Disk transition may already have written awaiting-host: retain unknown credits.
            this.flow.markUncertain(id, token)
            diagnose()
            return GcmHostEventSendResult(false, committed.status)
        }
        try { this.beforeWriteForTest?(); this.writer.writeFrame(frame) } catch (_: Exception) {
            this.flow.markUncertain(id, token)
            diagnose()
            return GcmHostEventSendResult(false, "host_write_uncertain")
        } finally {
            // Slow persistence or writes must not permit the next frame to bunch after this one.
            // This also runs after an uncertain write and after a fast durable completion ACK.
            this.flow.recordWriteFinished(credit.generation)
        }
        diagnose()
        GcmHostEventSendResult(true, "host_sent", sent: true)
    }

    private func deferInvalid(id: String, status: String, nowMs: Int64): GcmHostEventSendResult {
        let _ = this.queue.deferPreparedHostFrame(id, status, nowMs + 60000)
        this.flow.noteDeferred(status)
        diagnose()
        GcmHostEventSendResult(false, status)
    }

    private func diagnose(): Unit {
        synchronized(this.diagnosticLock) {
            let snapshot = this.flow.snapshot()
            let status = "count=${snapshot.windowCount};bytes=${snapshot.windowBytes};paused=${snapshot.pausedReason};deferredReason=${snapshot.lastDeferredReason}"
            if (status == this.lastDiagnostic) { return }
            this.lastDiagnostic = status
            appendGcmRuntimeDiagnostic("host_event_flow_changed", detail: "windowCount=${snapshot.windowCount};windowBytes=${snapshot.windowBytes};deferred=${snapshot.deferred};oldestUnackedAgeMs=${snapshot.oldestUnackedAgeMs};pausedReason=${snapshot.pausedReason};deferredReason=${snapshot.lastDeferredReason};pending=${this.queue.hostPendingCount()};retryAt=${this.queue.hostRetryAtMs()}")
        }
    }
}
