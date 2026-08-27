package gitcodemonitor

import std.collection.*
import std.env.getProcessId
import std.fs.{Directory, File, Path, exists, remove, rename}
import std.sync.*

public class WebhookQueueResult {
    public let ok: Bool
    public let status: String
    public let diagnostic: String
    public init(ok: Bool, status: String, diagnostic!: String = "") {
        this.ok = ok
        this.status = status
        this.diagnostic = diagnostic
    }
}

public class WebhookPayloadReadResult {
    public let ok: Bool
    public let status: String
    public let payload: String
    public init(ok: Bool, status: String, payload!: String = "") {
        this.ok = ok
        this.status = status
        this.payload = payload
    }
}

public class WebhookQueue {
    public let queueDir: String
    private let enqueueLock = Mutex()
    public init(queueDir: String) {
        this.queueDir = queueDir
    }

    public func statusPath(status: String, deliveryId: String): String {
        Path(queueDir).join(status).join("${sanitizeDeliveryIdForPath(deliveryId)}.json").toString()
    }

    public func payloadPath(deliveryId: String): String {
        Path(queueDir).join("payload").join("${sanitizeDeliveryIdForPath(deliveryId)}.body").toString()
    }

    public func enqueue(delivery: GitCodeWebhookDelivery, body: Array<Byte>): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            try {
                ensureDirs()
                if (findStatus(delivery.deliveryId) != "") {
                    return WebhookQueueResult(true, "already_exists")
                }
                let payload = payloadPath(delivery.deliveryId)
                File.writeTo(Path(payload), body)
                let stored = GitCodeWebhookDelivery(
                    delivery.deliveryId,
                    delivery.endpointId,
                    delivery.eventName,
                    delivery.receivedAtMs,
                    delivery.bodyHash,
                    payload,
                    "pending",
                    delivery.attempts,
                    "",
                    delivery.nextAttemptAtMs,
                    delivery.sourceIpHash
                )
                File.writeTo(Path(statusPath("pending", delivery.deliveryId)), webhookDeliveryToJson(stored).toJsonString().toArray())
                WebhookQueueResult(true, "enqueued")
            } catch (e: Exception) {
                WebhookQueueResult(false, "queue_unavailable", diagnostic: hashRawPayload(e.message))
            }
        }
    }

    public func claim(nowMs: Int64, maxItems: Int64): Array<GitCodeWebhookDelivery> {
        synchronized(this.enqueueLock) {
            let out = ArrayList<GitCodeWebhookDelivery>()
            if (maxItems <= 0) { return out.toArray() }
            ensureDirs()
            try {
                for (entry in Directory.readFrom(Path(queueDir).join("pending"))) {
                    if (out.size >= maxItems) { break }
                    if (!entry.isRegular() || !entry.name.endsWith(".json")) { continue }
                    let delivery = webhookDeliveryFromJson(String.fromUtf8(File.readFrom(entry.path)))
                    if (delivery.nextAttemptAtMs > nowMs) { continue }
                    let processing = delivery.withStatus("processing")
                    File.writeTo(Path(statusPath("processing", delivery.deliveryId)), webhookDeliveryToJson(processing).toJsonString().toArray())
                    try { remove(entry.path) } catch (_: Exception) { () }
                    out.add(processing)
                }
            } catch (_: Exception) { () }
            out.toArray()
        }
    }

    public func markProcessed(deliveryId: String, eventId: String): WebhookQueueResult {
        moveKnown(deliveryId, "processing", "processed", lastError: "", processedEventId: eventId)
    }

    public func markRetry(deliveryId: String, errorKind: String, nextAttemptAtMs: Int64): WebhookQueueResult {
        match (loadFromStatus("processing", deliveryId)) {
            case Some(delivery) =>
                try {
                    let attempts = delivery.attempts + 1
                    let retry = delivery.withStatus("pending", attempts: attempts, lastError: errorKind, nextAttemptAtMs: nextAttemptAtMs)
                    File.writeTo(Path(statusPath("pending", deliveryId)), webhookDeliveryToJson(retry).toJsonString().toArray())
                    try {
                        remove(Path(statusPath("processing", deliveryId)))
                    } catch (e: Exception) {
                        return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                    WebhookQueueResult(true, "retry_scheduled")
                } catch (e: Exception) {
                    WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                }
            case None => WebhookQueueResult(false, "delivery_not_found")
        }
    }

    public func markAwaitingHost(deliveryId: String, eventId: String, attemptToken: String, encodedFrame: String): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            ensureDirs()
            match (loadFromStatus("processing", deliveryId)) {
                case Some(delivery) =>
                    if (delivery.deliveryId != deliveryId) { return WebhookQueueResult(false, "delivery_identity_mismatch") }
                    try {
                        let framePath = Path(queueDir).join("host-frame").join("${sanitizeDeliveryIdForPath(deliveryId)}.jsonl").toString()
                        writeQueueFileAtomic(framePath, encodedFrame.toArray())
                        let awaiting = delivery.withStatus(
                            "awaiting-host",
                            hostFramePath: framePath,
                            hostEventId: eventId,
                            admissionAttempt: delivery.admissionAttempt + 1,
                            admissionToken: attemptToken,
                            admissionState: "awaiting",
                            admittedSessionId: ""
                        )
                        writeQueueFileAtomic(statusPath("awaiting-host", deliveryId), webhookDeliveryToJson(awaiting).toJsonString().toArray())
                        try {
                            remove(Path(statusPath("processing", deliveryId)))
                        } catch (e: Exception) {
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "awaiting_host")
                    } catch (e: Exception) {
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None => WebhookQueueResult(false, "delivery_not_found")
            }
        }
    }

    public func markHostAdmitted(deliveryId: String, eventId: String, attemptToken: String): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            match (loadFromStatus("awaiting-host", deliveryId)) {
                case Some(delivery) =>
                    if (delivery.deliveryId != deliveryId) { return WebhookQueueResult(false, "delivery_identity_mismatch") }
                    if (delivery.hostEventId != eventId || delivery.admissionToken != attemptToken) {
                        return WebhookQueueResult(false, "stale_admission_ack")
                    }
                    if (delivery.admissionState == "admitted") { return WebhookQueueResult(true, "already_admitted") }
                    if (delivery.admissionState != "awaiting") { return WebhookQueueResult(false, "stale_admission_ack") }
                    try {
                        let admitted = delivery.withStatus("awaiting-host", admissionState: "admitted")
                        writeQueueFileAtomic(statusPath("awaiting-host", deliveryId), webhookDeliveryToJson(admitted).toJsonString().toArray())
                        WebhookQueueResult(true, "host_admitted")
                    } catch (e: Exception) {
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None => WebhookQueueResult(false, "stale_admission_ack")
            }
        }
    }

    public func markHostCompleted(deliveryId: String, eventId: String, attemptToken: String): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            match (loadFromStatus("awaiting-host", deliveryId)) {
                case Some(delivery) =>
                    if (delivery.deliveryId != deliveryId) { return WebhookQueueResult(false, "delivery_identity_mismatch") }
                    if (delivery.hostEventId != eventId || delivery.admissionToken != attemptToken) {
                        return WebhookQueueResult(false, "stale_completion_ack")
                    }
                    if (delivery.admissionState != "admitted") { return WebhookQueueResult(false, "completion_before_admission") }
                    try {
                        let completed = delivery.withStatus("processed", lastError: "", processedEventId: eventId, admissionState: "completed")
                        writeQueueFileAtomic(statusPath("processed", deliveryId), webhookDeliveryToJson(completed).toJsonString().toArray())
                        try {
                            remove(Path(statusPath("awaiting-host", deliveryId)))
                            if (!delivery.hostFramePath.isEmpty() && exists(Path(delivery.hostFramePath))) { remove(Path(delivery.hostFramePath)) }
                        } catch (e: Exception) {
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "host_completed")
                    } catch (e: Exception) {
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None =>
                    match (loadFromStatus("processed", deliveryId)) {
                        case Some(delivery) => if (delivery.deliveryId == deliveryId && delivery.admissionToken == attemptToken && delivery.hostEventId == eventId) { WebhookQueueResult(true, "already_completed") } else { WebhookQueueResult(false, "stale_completion_ack") }
                        case None => WebhookQueueResult(false, "stale_completion_ack")
                    }
            }
        }
    }

    public func markHostRetry(deliveryId: String, eventId: String, attemptToken: String, errorKind: String, nextAttemptAtMs: Int64): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            match (loadFromStatus("awaiting-host", deliveryId)) {
                case Some(delivery) =>
                    if (delivery.deliveryId != deliveryId) { return WebhookQueueResult(false, "delivery_identity_mismatch") }
                    if (delivery.hostEventId != eventId || delivery.admissionToken != attemptToken) {
                        return WebhookQueueResult(false, "stale_admission_ack")
                    }
                    try {
                        let retry = delivery.withStatus("pending", lastError: errorKind, nextAttemptAtMs: nextAttemptAtMs, admissionState: "retry")
                        writeQueueFileAtomic(statusPath("pending", deliveryId), webhookDeliveryToJson(retry).toJsonString().toArray())
                        try { remove(Path(statusPath("awaiting-host", deliveryId))) } catch (e: Exception) {
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "host_retry_scheduled")
                    } catch (e: Exception) {
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None => WebhookQueueResult(false, "stale_admission_ack")
            }
        }
    }

    public func recoverAwaitingHost(): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            ensureDirs()
            try {
                for (entry in Directory.readFrom(Path(queueDir).join("awaiting-host"))) {
                    if (!entry.isRegular() || !entry.name.endsWith(".json")) { continue }
                    let delivery = try { webhookDeliveryFromJson(String.fromUtf8(File.readFrom(entry.path))) } catch (_: Exception) {
                        let quarantineId = "corrupt-awaiting-${entry.name}"
                        let quarantined = GitCodeWebhookDelivery(quarantineId, "", "", 0, "", "", "dead-letter", 0, "host_delivery_invalid", 0, "")
                        writeQueueFileAtomic(statusPath("dead-letter", quarantineId), webhookDeliveryToJson(quarantined).toJsonString().toArray())
                        remove(entry.path)
                        continue
                    }
                    let processed = loadFromStatus("processed", delivery.deliveryId)
                    let terminalExists = match (processed) {
                        case Some(value) => value.deliveryId == delivery.deliveryId && value.hostEventId == delivery.hostEventId && value.admissionToken == delivery.admissionToken
                        case None => false
                    } || exists(Path(statusPath("dead-letter", delivery.deliveryId))) || exists(Path(statusPath("cancelled", delivery.deliveryId)))
                    if (terminalExists) {
                        remove(entry.path)
                        if (!delivery.hostFramePath.isEmpty() && exists(Path(delivery.hostFramePath))) { remove(Path(delivery.hostFramePath)) }
                        let processingPath = Path(statusPath("processing", delivery.deliveryId))
                        if (exists(processingPath)) { remove(processingPath) }
                        continue
                    }
                    let pending = loadFromStatus("pending", delivery.deliveryId)
                    let pendingWins = match (pending) {
                        case Some(value) => value.deliveryId == delivery.deliveryId && value.hostEventId == delivery.hostEventId && value.admissionToken == delivery.admissionToken
                        case None => false
                    }
                    if (pendingWins) {
                        remove(entry.path)
                        let processingPath = Path(statusPath("processing", delivery.deliveryId))
                        if (exists(processingPath)) { remove(processingPath) }
                        continue
                    }
                    let frameValid = try {
                        if (delivery.hostFramePath.isEmpty()) { false } else {
                            let decoded = decodeServiceFrame(String.fromUtf8(File.readFrom(Path(delivery.hostFramePath))))
                            decoded.ok && decoded.frame.method == "emitCapabilityEvent" && decoded.frame.capabilityId == "gitcode.event.accepted"
                        }
                    } catch (_: Exception) { false }
                    let recovered = if (frameValid) {
                        delivery.withStatus("pending", lastError: "host_ack_lost", nextAttemptAtMs: 0, admissionState: "recovered")
                    } else {
                        delivery.withStatus("dead-letter", lastError: "host_frame_invalid", admissionState: "invalid")
                    }
                    writeQueueFileAtomic(statusPath(recovered.status, delivery.deliveryId), webhookDeliveryToJson(recovered).toJsonString().toArray())
                    remove(entry.path)
                    let processingPath = Path(statusPath("processing", delivery.deliveryId))
                    if (exists(processingPath)) { remove(processingPath) }
                }
                for (entry in Directory.readFrom(Path(queueDir).join("processing"))) {
                    if (!entry.isRegular() || !entry.name.endsWith(".json")) { continue }
                    let delivery = try { webhookDeliveryFromJson(String.fromUtf8(File.readFrom(entry.path))) } catch (_: Exception) {
                        rename(entry.path, to: Path(queueDir).join("dead-letter").join(entry.name), overwrite: true)
                        continue
                    }
                    let recovered = delivery.withStatus("pending", lastError: "processing_recovered", nextAttemptAtMs: 0)
                    writeQueueFileAtomic(statusPath("pending", delivery.deliveryId), webhookDeliveryToJson(recovered).toJsonString().toArray())
                    remove(entry.path)
                }
                WebhookQueueResult(true, "awaiting_host_recovered")
            } catch (e: Exception) {
                WebhookQueueResult(false, "queue_recovery_failed", diagnostic: redactServicePayload(e.message).rawHash)
            }
        }
    }

    public func markDeadLetter(deliveryId: String, errorKind: String): WebhookQueueResult {
        moveKnown(deliveryId, "processing", "dead-letter", lastError: errorKind)
    }

    public func loadPayload(delivery: GitCodeWebhookDelivery): WebhookPayloadReadResult {
        let path = if (delivery.payloadPath.isEmpty()) { payloadPath(delivery.deliveryId) } else { delivery.payloadPath }
        if (!exists(Path(path))) { return WebhookPayloadReadResult(false, "payload_missing") }
        try {
            WebhookPayloadReadResult(true, "ok", payload: String.fromUtf8(File.readFrom(Path(path))))
        } catch (_: Exception) {
            WebhookPayloadReadResult(false, "payload_unreadable")
        }
    }

    public func countByStatus(status: String): Int64 {
        let dir = Path(queueDir).join(status)
        if (!exists(dir)) { return 0 }
        var count: Int64 = 0
        try {
            for (entry in Directory.readFrom(dir)) {
                if (entry.isRegular() && entry.name.endsWith(".json")) { count++ }
            }
        } catch (_: Exception) { () }
        count
    }

    public func loadDelivery(deliveryId: String): ?GitCodeWebhookDelivery {
        for (status in ["pending", "processing", "awaiting-host", "processed", "dead-letter", "cancelled"]) {
            match (loadFromStatus(status, deliveryId)) {
                case Some(delivery) => return Some<GitCodeWebhookDelivery>(delivery)
                case None => ()
            }
        }
        None<GitCodeWebhookDelivery>
    }

    public func findStatus(deliveryId: String): String {
        for (status in ["pending", "processing", "awaiting-host", "processed", "dead-letter", "cancelled"]) {
            if (exists(Path(statusPath(status, deliveryId)))) { return status }
        }
        ""
    }

    private func ensureDirs(): Unit {
        for (name in ["pending", "processing", "awaiting-host", "processed", "dead-letter", "cancelled", "payload", "host-frame"]) {
            let dir = Path(queueDir).join(name)
            if (!exists(dir)) { Directory.create(dir, recursive: true) }
        }
    }

    private func loadFromStatus(status: String, deliveryId: String): ?GitCodeWebhookDelivery {
        let path = Path(statusPath(status, deliveryId))
        if (!exists(path)) { return None<GitCodeWebhookDelivery> }
        try {
            Some<GitCodeWebhookDelivery>(webhookDeliveryFromJson(String.fromUtf8(File.readFrom(path))))
        } catch (_: Exception) {
            None<GitCodeWebhookDelivery>
        }
    }

    private func moveKnown(deliveryId: String, fromStatus: String, toStatus: String, lastError!: String = "", processedEventId!: String = ""): WebhookQueueResult {
        match (loadFromStatus(fromStatus, deliveryId)) {
            case Some(delivery) =>
                try {
                    let moved = delivery.withStatus(toStatus, lastError: lastError, processedEventId: processedEventId)
                    File.writeTo(Path(statusPath(toStatus, deliveryId)), webhookDeliveryToJson(moved).toJsonString().toArray())
                    try {
                        remove(Path(statusPath(fromStatus, deliveryId)))
                    } catch (e: Exception) {
                        return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                    WebhookQueueResult(true, if (toStatus == "processed") { "processed" } else if (toStatus == "dead-letter") { "dead_lettered" } else { toStatus })
                } catch (e: Exception) {
                    WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                }
            case None => WebhookQueueResult(false, "delivery_not_found")
        }
    }

}

private func writeQueueFileAtomic(path: String, bytes: Array<Byte>): Unit {
    let target = Path(path)
    let temporary = Path(path + ".tmp-${getProcessId()}")
    try {
        File.writeTo(temporary, bytes)
        rename(temporary, to: target, overwrite: true)
    } finally {
        if (exists(temporary)) { try { remove(temporary) } catch (_: Exception) { () } }
    }
}
