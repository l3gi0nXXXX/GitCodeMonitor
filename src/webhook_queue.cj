package gitcodemonitor

import std.collection.*
import std.env.getProcessId
import std.fs.{Directory, File, FileInfo, Path, exists, remove, rename}
import std.sync.*
import std.time.DateTime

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
    private var hostSender: ?GcmHostEventSender = None<GcmHostEventSender>
    private var cachedPending: Int64 = -1
    private var nextHostRetryAtMs: Int64 = 0
    private var nextHostRetryDeliveryId: String = ""

    public func hostPendingCount(): Int64 {
        synchronized(this.enqueueLock) {
            if (this.cachedPending < 0) { this.cachedPending = countByStatus("pending") }
            this.cachedPending
        }
    }
    // Nearest observed pending retry; zero means no currently known future retry.
    // A single metadata recheck prevents expired/removed records staying visible indefinitely.
    public func hostRetryAtMs(): Int64 {
        synchronized(this.enqueueLock) {
            let delivery = loadFromStatus("pending", this.nextHostRetryDeliveryId)
            let valid = match (delivery) { case Some(value) => value.nextAttemptAtMs == this.nextHostRetryAtMs; case None => false }
            if (!valid || this.nextHostRetryAtMs <= DateTime.now().toUnixTimeStamp().toMilliseconds()) { this.nextHostRetryAtMs = 0 }
            this.nextHostRetryAtMs
        }
    }
    private func pendingAddedLocked(path: String): Unit {
        if (this.cachedPending < 0) { this.cachedPending = countByStatus("pending") }
        if (!exists(Path(path))) { this.cachedPending++ }
    }
    private func observeRetryLocked(id: String, deadline: Int64): Unit {
        if (deadline > 0 && (this.nextHostRetryAtMs == 0 || deadline < this.nextHostRetryAtMs)) {
            this.nextHostRetryAtMs = deadline
            this.nextHostRetryDeliveryId = id
        }
    }

    public func attachHostSender(sender: GcmHostEventSender): Unit {
        synchronized(this.enqueueLock) { this.hostSender = Some<GcmHostEventSender>(sender) }
    }

    public func sharedHostSender(): ?GcmHostEventSender {
        synchronized(this.enqueueLock) { this.hostSender }
    }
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
                pendingAddedLocked(statusPath("pending", delivery.deliveryId))
                File.writeTo(Path(statusPath("pending", delivery.deliveryId)), webhookDeliveryToJson(stored).toJsonString().toArray())
                WebhookQueueResult(true, "enqueued")
            } catch (e: Exception) {
                this.cachedPending = -1
                WebhookQueueResult(false, "queue_unavailable", diagnostic: hashRawPayload(e.message))
            }
        }
    }

    public func claim(nowMs: Int64, maxItems: Int64, hostFramesOnly!: Bool = false): Array<GitCodeWebhookDelivery> {
        synchronized(this.enqueueLock) {
            let out = ArrayList<GitCodeWebhookDelivery>()
            if (maxItems <= 0) { return out.toArray() }
            ensureDirs()
            try {
                for (entry in Directory.readFrom(Path(queueDir).join("pending"))) {
                    if (out.size >= maxItems) { break }
                    if (!entry.isRegular() || !entry.name.endsWith(".json")) { continue }
                    let text = try { String.fromUtf8(File.readFrom(entry.path)) } catch (_: Exception) {
                        rename(entry.path, to: Path(queueDir).join("dead-letter").join(entry.name), overwrite: true)
                        this.cachedPending = -1
                        appendGcmRuntimeDiagnostic("host_queue_delivery_invalid", detail: "status=invalid_response_encoding")
                        continue
                    }
                    let delivery = try { webhookDeliveryFromJson(text) } catch (_: Exception) {
                        rename(entry.path, to: Path(queueDir).join("dead-letter").join(entry.name), overwrite: true)
                        this.cachedPending = -1
                        appendGcmRuntimeDiagnostic("host_queue_delivery_invalid", detail: "status=malformed_json")
                        continue
                    }
                    if (this.nextHostRetryAtMs <= nowMs) { this.nextHostRetryAtMs = 0 }
                    if (delivery.nextAttemptAtMs > nowMs) { observeRetryLocked(delivery.deliveryId, delivery.nextAttemptAtMs) }
                    if (delivery.nextAttemptAtMs > nowMs || (hostFramesOnly && delivery.hostFramePath.isEmpty())) { continue }
                    if (this.cachedPending < 0) { this.cachedPending = countByStatus("pending") }
                    let processing = delivery.withStatus("processing")
                    File.writeTo(Path(statusPath("processing", delivery.deliveryId)), webhookDeliveryToJson(processing).toJsonString().toArray())
                    try { remove(entry.path); this.cachedPending = max(0, this.cachedPending - 1) } catch (_: Exception) { () }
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
        synchronized(this.enqueueLock) {
            observeRetryLocked(deliveryId, nextAttemptAtMs)
            match (loadFromStatus("processing", deliveryId)) {
                case Some(delivery) =>
                    try {
                        let attempts = delivery.attempts + 1
                        let retry = delivery.withStatus("pending", attempts: attempts, lastError: errorKind, nextAttemptAtMs: nextAttemptAtMs)
                        pendingAddedLocked(statusPath("pending", deliveryId))
                        File.writeTo(Path(statusPath("pending", deliveryId)), webhookDeliveryToJson(retry).toJsonString().toArray())
                        try {
                            remove(Path(statusPath("processing", deliveryId)))
                        } catch (e: Exception) {
                            this.cachedPending = -1
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "retry_scheduled")
                    } catch (e: Exception) {
                        this.cachedPending = -1
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None => WebhookQueueResult(false, "delivery_not_found")
            }
        }
    }

    // A prepared frame survives backpressure without repeating its business effects.
    public func stageHostEventFrame(deliveryId: String, eventId: String, encodedFrame: Array<Byte>): WebhookQueueResult {
        let text = try { String.fromUtf8(encodedFrame) } catch (_: Exception) {
            return WebhookQueueResult(false, "invalid_response_encoding")
        }
        let decoded = decodeServiceFrame(text, maxBytes: max(524288, text.size))
        if (!decoded.ok || decoded.frame.method != "emitCapabilityEvent" || decoded.frame.capabilityId != "gitcode.event.accepted") {
            return WebhookQueueResult(false, "malformed_host_frame")
        }
        synchronized(this.enqueueLock) {
            try {
                ensureDirs()
                if (findStatus(deliveryId) == "awaiting-host" || findStatus(deliveryId) == "processed") { return WebhookQueueResult(true, "already_staged") }
                let delivery = loadDelivery(deliveryId) ?? GitCodeWebhookDelivery(deliveryId, "internal-scan", "", 0, "", "", "pending", 0, "", 0, "")
                let framePath = Path(queueDir).join("host-frame").join("${sanitizeDeliveryIdForPath(deliveryId)}.jsonl").toString()
                writeQueueFileAtomic(framePath, encodedFrame)
                let prepared = delivery.withStatus("pending", hostFramePath: framePath, hostEventId: eventId, admissionState: "prepared")
                pendingAddedLocked(statusPath("pending", deliveryId))
                writeQueueFileAtomic(statusPath("pending", deliveryId), webhookDeliveryToJson(prepared).toJsonString().toArray())
                let processing = Path(statusPath("processing", deliveryId))
                if (exists(processing)) { remove(processing) }
                WebhookQueueResult(true, "host_frame_prepared")
            } catch (e: Exception) {
                this.cachedPending = -1
                WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
            }
        }
    }

    public func claimForHostSend(deliveryId: String, nowMs: Int64): ?GitCodeWebhookDelivery {
        synchronized(this.enqueueLock) {
            match (loadFromStatus("pending", deliveryId)) {
                case Some(delivery) =>
                    if (delivery.hostFramePath.isEmpty() || delivery.nextAttemptAtMs > nowMs) { return None<GitCodeWebhookDelivery> }
                    try {
                        let processing = delivery.withStatus("processing")
                        writeQueueFileAtomic(statusPath("processing", deliveryId), webhookDeliveryToJson(processing).toJsonString().toArray())
                        if (this.cachedPending < 0) { this.cachedPending = countByStatus("pending") }
                        remove(Path(statusPath("pending", deliveryId)))
                        this.cachedPending = max(0, this.cachedPending - 1)
                        Some<GitCodeWebhookDelivery>(processing)
                    } catch (_: Exception) { this.cachedPending = -1; None<GitCodeWebhookDelivery> }
                case None => None<GitCodeWebhookDelivery>
            }
        }
    }

    public func deferPreparedHostFrame(deliveryId: String, reason: String, nextAttemptAtMs: Int64): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            match (loadDelivery(deliveryId)) {
                case Some(delivery) =>
                    try {
                        observeRetryLocked(deliveryId, nextAttemptAtMs)
                        let pending = delivery.withStatus("pending", lastError: reason, nextAttemptAtMs: nextAttemptAtMs)
                        pendingAddedLocked(statusPath("pending", deliveryId))
                        writeQueueFileAtomic(statusPath("pending", deliveryId), webhookDeliveryToJson(pending).toJsonString().toArray())
                        let processing = Path(statusPath("processing", deliveryId))
                        if (exists(processing)) { remove(processing) }
                        WebhookQueueResult(true, "host_send_deferred")
                    } catch (_: Exception) { this.cachedPending = -1; WebhookQueueResult(false, "queue_transition_failed") }
                case None => WebhookQueueResult(false, "delivery_not_found")
            }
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
                            this.cachedPending = -1
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "awaiting_host")
                    } catch (e: Exception) {
                        this.cachedPending = -1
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
                        this.cachedPending = -1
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
                            this.cachedPending = -1
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "host_completed")
                    } catch (e: Exception) {
                        this.cachedPending = -1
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
                        observeRetryLocked(deliveryId, nextAttemptAtMs)
                        let retry = delivery.withStatus("pending", lastError: errorKind, nextAttemptAtMs: nextAttemptAtMs, admissionState: "retry")
                        pendingAddedLocked(statusPath("pending", deliveryId))
                        writeQueueFileAtomic(statusPath("pending", deliveryId), webhookDeliveryToJson(retry).toJsonString().toArray())
                        try { remove(Path(statusPath("awaiting-host", deliveryId))) } catch (e: Exception) {
                            this.cachedPending = -1
                            return WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                        }
                        WebhookQueueResult(true, "host_retry_scheduled")
                    } catch (e: Exception) {
                        this.cachedPending = -1
                        WebhookQueueResult(false, "queue_transition_failed", diagnostic: redactServicePayload(e.message).rawHash)
                    }
                case None => WebhookQueueResult(false, "stale_admission_ack")
            }
        }
    }

    public func recoverAwaitingHost(recoverHost!: Bool = true): WebhookQueueResult {
        synchronized(this.enqueueLock) {
            ensureDirs()
            try {
                for (entry in Directory.readFrom(Path(queueDir).join("awaiting-host"))) {
                    if (!recoverHost) { break }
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
                        let expected = Path(queueDir).join("host-frame").join("${sanitizeDeliveryIdForPath(delivery.deliveryId)}.jsonl").toString()
                        if (delivery.hostFramePath != expected) { false } else if (FileInfo(Path(expected)).size > ServiceFrameLimits().maxFrameBytes) {
                            // Keep large prepared frames durable; sender rejects them before reading the body.
                            true
                        } else {
                            let decoded = decodeServiceFrame(String.fromUtf8(File.readFrom(Path(expected))), maxBytes: ServiceFrameLimits().maxFrameBytes)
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
                this.cachedPending = countByStatus("pending")
                WebhookQueueResult(true, "awaiting_host_recovered")
            } catch (e: Exception) {
                this.cachedPending = -1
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
