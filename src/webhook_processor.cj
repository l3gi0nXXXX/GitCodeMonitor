package gitcodemonitor

import std.collection.*
import std.fs.{File, Path}
import std.time.DateTime
import stdx.encoding.json.{JsonString, JsonValue}

public class WebhookBatchResult {
    public let ok: Bool
    public let status: String
    public let claimed: Int64
    public let processed: Int64
    public let duplicates: Int64
    public let ignored: Int64
    public let retried: Int64
    public let deadLettered: Int64
    public let stateSaved: Bool
    public let stateSaveSkipped: Bool
    public let stateSaveStatus: String
    public let stateSaveDurationMs: Int64
    public let stateSaveBytes: Int64
    public let diagnostic: String

    public init(
        ok: Bool,
        status: String,
        claimed!: Int64 = 0,
        processed!: Int64 = 0,
        duplicates!: Int64 = 0,
        ignored!: Int64 = 0,
        retried!: Int64 = 0,
        deadLettered!: Int64 = 0,
        stateSaved!: Bool = false,
        stateSaveSkipped!: Bool = false,
        stateSaveStatus!: String = "",
        stateSaveDurationMs!: Int64 = 0,
        stateSaveBytes!: Int64 = 0,
        diagnostic!: String = ""
    ) {
        this.ok = ok
        this.status = status
        this.claimed = claimed
        this.processed = processed
        this.duplicates = duplicates
        this.ignored = ignored
        this.retried = retried
        this.deadLettered = deadLettered
        this.stateSaved = stateSaved
        this.stateSaveSkipped = stateSaveSkipped
        this.stateSaveStatus = stateSaveStatus.trimAscii()
        this.stateSaveDurationMs = stateSaveDurationMs
        this.stateSaveBytes = stateSaveBytes
        this.diagnostic = diagnostic
    }
}

public class WebhookHookReconcileRow {
    public let repo: GitCodeRepo
    public let status: String
    public let action: String
    public init(repo: GitCodeRepo, status: String, action!: String = "") {
        this.repo = repo
        this.status = status
        this.action = action
    }
}

public class WebhookHookReconcileResult {
    public let ok: Bool
    public let status: String
    public let results: Array<WebhookHookReconcileRow>
    public init(ok: Bool, status: String, results!: Array<WebhookHookReconcileRow> = []) {
        this.ok = ok
        this.status = status
        this.results = results
    }
}

public func processWebhookBatch(
    config: MonitorConfig,
    runtime: RuntimeContainer,
    state: MonitorState,
    queue: WebhookQueue,
    nowMs!: Int64 = DateTime.now().toUnixTimeStamp().toMilliseconds(),
    maxItems!: Int64 = 20,
    eventWriter!: ?GcmPluginStdioWriter = None<GcmPluginStdioWriter>,
    ckbEventSinkSender!: ?HttpSender = None<HttpSender>,
    pluginStdioMode!: Bool = false,
    effectAcquire!: ?() -> Int64 = None<() -> Int64>,
    effectValid!: ?(Int64) -> Bool = None<(Int64) -> Bool>,
    effectRelease!: ?(Int64) -> Unit = None<(Int64) -> Unit>,
    beforeExternalEffectForTest!: ?() -> Unit = None<() -> Unit>
): WebhookBatchResult {
    if (!config.webhook.processor.enabled) {
        return WebhookBatchResult(true, "processor_disabled")
    }
    let limit = if (maxItems <= 0) { config.webhook.processor.maxBatchSize } else { maxItems }
    let beforeVersion = state.version()
    let claimed = queue.claim(nowMs, limit)
    if (claimed.size == 0) {
        let skipped = runtime.store.markSaveSkipped("skipped_unchanged", "empty_queue")
        return WebhookBatchResult(
            true,
            "ok",
            claimed: 0,
            stateSaved: skipped.saved,
            stateSaveSkipped: skipped.skipped,
            stateSaveStatus: skipped.status,
            stateSaveDurationMs: skipped.durationMs,
            stateSaveBytes: skipped.bytes
        )
    }
    var processed: Int64 = 0
    var duplicates: Int64 = 0
    var ignored: Int64 = 0
    var retried: Int64 = 0
    var dead: Int64 = 0
    var queueTransitionFailed = false
    var queueTransitionDiagnostic = ""
    for (delivery in claimed) {
        if (!delivery.hostFramePath.isEmpty()) {
            let expectedFramePath = Path(queue.queueDir).join("host-frame").join("${sanitizeDeliveryIdForPath(delivery.deliveryId)}.jsonl").toString()
            let savedFrame = try {
                if (delivery.hostFramePath != expectedFramePath) {
                    ServiceFrameDecodeResult(false, errorKind: "host_frame_path_invalid")
                } else {
                    decodeServiceFrame(String.fromUtf8(File.readFrom(Path(expectedFramePath))))
                }
            } catch (_: Exception) {
                ServiceFrameDecodeResult(false, errorKind: "host_frame_unreadable")
            }
            if (!savedFrame.ok || savedFrame.frame.method != "emitCapabilityEvent" || savedFrame.frame.capabilityId != "gitcode.event.accepted") {
                let transition = queue.markDeadLetter(delivery.deliveryId, if (savedFrame.errorKind.isEmpty()) { "host_frame_invalid" } else { savedFrame.errorKind })
                if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) { dead++ } else {
                    queueTransitionFailed = true
                    queueTransitionDiagnostic = transition.status
                }
                continue
            }
            let savedPayload = try { JsonValue.fromStr(savedFrame.frame.payload).asObject() } catch (_: Exception) { JsonValue.fromStr("{}").asObject() }
            let eventId = firstJsonString(savedPayload, ["eventId"])
            let savedDeliveryId = firstJsonString(savedPayload, ["deliveryId"])
            if (eventId.isEmpty() || savedDeliveryId != delivery.deliveryId) {
                let transition = queue.markDeadLetter(delivery.deliveryId, "host_frame_invalid")
                if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) { dead++ } else {
                    queueTransitionFailed = true
                    queueTransitionDiagnostic = transition.status
                }
                continue
            }
            let attemptToken = "${sanitizeDeliveryIdForPath(delivery.deliveryId)}:${delivery.receivedAtMs}:${eventId}:${delivery.admissionAttempt + 1}"
            if (attemptToken.size > 512) {
                let transition = queue.markDeadLetter(delivery.deliveryId, "host_identity_too_large")
                if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) { dead++ } else {
                    queueTransitionFailed = true
                    queueTransitionDiagnostic = transition.status
                }
                continue
            }
            savedPayload.put("attemptToken", JsonString(attemptToken))
            let retryFrame = ServiceFrame(
                savedFrame.frame.frameType,
                attemptToken,
                savedFrame.frame.serviceId,
                method: savedFrame.frame.method,
                capabilityId: savedFrame.frame.capabilityId,
                correlationId: attemptToken,
                payload: savedPayload.toJsonString()
            )
            let transition = queue.markAwaitingHost(delivery.deliveryId, eventId, attemptToken, encodeServiceFrame(retryFrame))
            if (!recordWebhookQueueTransition("markAwaitingHost", delivery.deliveryId, transition)) {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
                continue
            }
            match (eventWriter) {
                case Some(writer) => writer.writeFrame(retryFrame)
                case None =>
                    let retry = queue.markHostRetry(delivery.deliveryId, eventId, attemptToken, "host_writer_unavailable", nowMs + 1000)
                    if (recordWebhookQueueTransition("markHostRetry", delivery.deliveryId, retry)) { retried++ } else {
                        queueTransitionFailed = true
                        queueTransitionDiagnostic = retry.status
                    }
            }
            continue
        }
        let payload = queue.loadPayload(delivery)
        if (!payload.ok) {
            let transition = queue.markDeadLetter(delivery.deliveryId, payload.status)
            if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) {
                dead++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
            continue
        }
        let parsed = parseGitCodeWebhookPayload(delivery.eventName, payload.payload)
        if (!parsed.ok) {
            let transition = queue.markDeadLetter(delivery.deliveryId, parsed.errorKind)
            if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) {
                dead++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
            continue
        }
        match (parsed.repositoryChanged) {
            case Some(repositoryChanged) =>
                let event = repositoryChangedWithDeliveryId(repositoryChanged, delivery.deliveryId)
                let detected = AuditRecord(event.eventId, status: "repository_changed_detected", reason: event.reason)
                detected.requestId = sanitizeDeliveryIdForPath(delivery.deliveryId)
                state.addAudit(detected)
                if (!config.ckbEventSink.enabled) {
                    let audit = ckbEventSinkAudit(event, "disabled", CkbEventSinkSendResult(true, "disabled"))
                    state.addAudit(audit)
                    let transition = queue.markProcessed(delivery.deliveryId, event.eventId)
                    if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                        processed++
                    } else {
                        queueTransitionFailed = true
                        queueTransitionDiagnostic = transition.status
                    }
                    continue
                }
                let sent = if (ckbEventSinkCircuitIsOpen(config.ckbEventSink, state, nowMs)) {
                    appendGcmRuntimeDiagnostic("ckb_event_sink_circuit_open", detail: "eventIdHash=${hashRawPayload(event.eventId)}")
                    CkbEventSinkSendResult(false, "transient_failure", errorCode: "circuit_open", diagnostic: "circuit_open", method: "POST", path: CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH)
                } else {
                    let permit = acquireWebhookExternalEffectPermit(effectAcquire, effectValid, effectRelease)
                    if (!permit.acquired) {
                        CkbEventSinkSendResult(false, "transient_failure", errorCode: "shutdown_fenced", diagnostic: "shutdown_fenced", method: "POST", path: CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH)
                    } else {
                        try {
                            beforeExternalEffectForTest?()
                            if (!permit.isValid()) {
                                CkbEventSinkSendResult(false, "transient_failure", errorCode: "shutdown_fenced", diagnostic: "shutdown_fenced", method: "POST", path: CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH)
                            } else {
                                sendRepositoryChangedEvent(config.ckbEventSink, event, sender: ckbEventSinkSender, pluginStdioMode: pluginStdioMode)
                            }
                        } finally {
                            permit.release()
                        }
                    }
                }
                let auditStatus = if (sent.ok) {
                    sent.status
                } else if (sent.status == "transient_failure") {
                    "retryable_failed"
                } else {
                    "send_failed"
                }
                state.addAudit(ckbEventSinkAudit(event, auditStatus, sent))
                if (sent.ok) {
                    ckbEventSinkCircuitRecordSuccess(state)
                    state.markSeen(event.eventId)
                    let transition = queue.markProcessed(delivery.deliveryId, event.eventId)
                    if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                        processed++
                    } else {
                        queueTransitionFailed = true
                        queueTransitionDiagnostic = transition.status
                    }
                } else if (sent.status == "transient_failure" && config.ckbEventSink.retryTransient) {
                    if (sent.errorCode != "circuit_open") {
                        ckbEventSinkCircuitRecordTransientFailure(config.ckbEventSink, state, nowMs)
                    }
                    if (delivery.attempts + 1 >= config.ckbEventSink.maxAttempts) {
                        let transition = queue.markDeadLetter(delivery.deliveryId, if (sent.errorCode.isEmpty()) { "ckb_event_sink_transient_exhausted" } else { sent.errorCode })
                        if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) {
                            dead++
                        } else {
                            queueTransitionFailed = true
                            queueTransitionDiagnostic = transition.status
                        }
                    } else {
                        let retryAt = if (state.ckbEventSinkCircuitState == "open") {
                            nowMs + config.ckbEventSink.probeAfterMs
                        } else {
                            ckbEventSinkNextRetryAt(nowMs, delivery.attempts, config.ckbEventSink)
                        }
                        let transition = queue.markRetry(delivery.deliveryId, "ckb_event_sink_transient", retryAt)
                        if (recordWebhookQueueTransition("markRetry", delivery.deliveryId, transition)) {
                            retried++
                        } else {
                            queueTransitionFailed = true
                            queueTransitionDiagnostic = transition.status
                        }
                    }
                } else {
                    ckbEventSinkCircuitRecordSuccess(state)
                    let transition = queue.markDeadLetter(delivery.deliveryId, if (sent.errorCode.isEmpty()) { "ckb_event_sink_permanent" } else { sent.errorCode })
                    if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) {
                        dead++
                    } else {
                        queueTransitionFailed = true
                        queueTransitionDiagnostic = transition.status
                    }
                }
                continue
            case None => ()
        }
        if (parsed.ignored) {
            state.addAudit(AuditRecord(delivery.deliveryId, status: "webhook_ignored", reason: parsed.ignoreReason))
            let transition = queue.markProcessed(delivery.deliveryId, "")
            if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                ignored++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
            continue
        }
        let root = try { JsonValue.fromStr(payload.payload).asObject() } catch (_: Exception) { JsonValue.fromStr("{}").asObject() }
        let recordOnly = classifyRecordOnlySubjects(extractWebhookSubjectSet(root), config.authorPolicy)
        if (recordOnly.decision == "record_only") {
            state.markSeen(parsed.event.id)
            let audit = AuditRecord(parsed.event.id, status: "record_only", reason: recordOnly.reason)
            let missingPart = if (recordOnly.missingDiagnostics.size > 0) { ";missing=${joinStrings(recordOnly.missingDiagnostics, ",")}" } else { "" }
            let legacyPart = if (recordOnly.matchedType == "email_domain" && config.authorPolicy.recordOnlyEmailDomains.size > 0) { ";legacy=corporate_author" } else { "" }
            audit.requestId = "scope=${recordOnly.matchedScope};type=${recordOnly.matchedType};valueHash=${recordOnly.matchedValueHash}${missingPart}${legacyPart}"
            state.addAudit(audit)
            let transition = queue.markProcessed(delivery.deliveryId, parsed.event.id)
            if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                processed++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
            continue
        }
        let echo = matchWebhookComment(
            writebackLedgerPathForConfig(config),
            "${parsed.event.org}/${parsed.event.repo}",
            parsed.event.itemKind,
            parsed.event.itemId,
            parsed.event.url,
            ledgerAnchorFromUrl(parsed.event.url),
            parsed.event.content,
            nowMs: nowMs
        )
        if (echo.matched) {
            state.markSeen(parsed.event.id)
            let audit = AuditRecord(parsed.event.id, status: "self_echo_ignored", reason: "self_echo_${echo.matchType}")
            audit.replyUrl = sanitizeWritebackReplyUrlForStorage(parsed.event.url)
            audit.writeDecision = echo.sourceEventId
            state.addAudit(audit)
            let transition = queue.markProcessed(delivery.deliveryId, parsed.event.id)
            if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                processed++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
            continue
        }
        let result = processRuntimeEvent(config, state, parsed.event, baselineMode: false)
        duplicates += result.duplicateEvents
        if (result.failedEvents > 0) {
            let transition = queue.markRetry(delivery.deliveryId, "runtime_failed", nowMs + 60000)
            if (recordWebhookQueueTransition("markRetry", delivery.deliveryId, transition)) {
                retried++
            } else {
                queueTransitionFailed = true
                queueTransitionDiagnostic = transition.status
            }
        } else {
            var awaitingHost = false
            var hostDeliveryRequired = false
            if (result.newEvents > 0) {
                match (eventWriter) {
                    case Some(writer) =>
                        hostDeliveryRequired = true
                        let discussionContext = if (!scanEventCommentId(parsed.event).isEmpty()) {
                            Some<GitCodeDiscussionContext>(fetchGitCodeDiscussionContext(runtime.gitCode, parsed.event, envelope: parsed.envelope))
                        } else {
                            None<GitCodeDiscussionContext>
                        }
                        let maintainerContext = resolveGcmMaintainerContext(
                            runtime.gitCode,
                            parsed.event,
                            emailConfig: config.maintainerNotificationEmail,
                            emailCache: runtime.maintainerEmailLookupCache
                        )
                        let _ = runtime.maintainerContextStore.put(maintainerContext)
                        let permit = acquireWebhookExternalEffectPermit(effectAcquire, effectValid, effectRelease)
                        if (permit.acquired) {
                            try {
                                beforeExternalEffectForTest?()
                                if (permit.isValid()) {
                                    let attemptToken = "${sanitizeDeliveryIdForPath(delivery.deliveryId)}:${delivery.receivedAtMs}:${parsed.event.id}:${delivery.admissionAttempt + 1}"
                                    if (attemptToken.size > 512) {
                                        let transition = queue.markDeadLetter(delivery.deliveryId, "host_identity_too_large")
                                        if (recordWebhookQueueTransition("markDeadLetter", delivery.deliveryId, transition)) {
                                            dead++
                                        } else {
                                            queueTransitionFailed = true
                                            queueTransitionDiagnostic = transition.status
                                        }
                                        continue
                                    }
                                    let frame = gcmAcceptedScanEventFrame(
                                        "webhook-${sanitizeDeliveryIdForPath(delivery.deliveryId)}",
                                        parsed.event,
                                        discussionContext: discussionContext,
                                        maintainerContext: Some<GcmMaintainerContext>(maintainerContext),
                                        deliveryId: delivery.deliveryId,
                                        attemptToken: attemptToken
                                    )
                                    let transition = queue.markAwaitingHost(delivery.deliveryId, parsed.event.id, attemptToken, encodeServiceFrame(frame))
                                    if (recordWebhookQueueTransition("markAwaitingHost", delivery.deliveryId, transition)) {
                                        writer.writeFrame(frame)
                                        awaitingHost = true
                                    } else {
                                        queueTransitionFailed = true
                                        queueTransitionDiagnostic = transition.status
                                    }
                                }
                            } finally {
                                permit.release()
                            }
                        }
                    case None => ()
                }
            }
            if (!awaitingHost && hostDeliveryRequired) {
                let transition = queue.markRetry(delivery.deliveryId, "host_emit_not_committed", nowMs + 1000)
                if (recordWebhookQueueTransition("markRetry", delivery.deliveryId, transition)) {
                    retried++
                } else {
                    queueTransitionFailed = true
                    queueTransitionDiagnostic = transition.status
                }
            } else if (!awaitingHost) {
                let transition = queue.markProcessed(delivery.deliveryId, parsed.event.id)
                if (recordWebhookQueueTransition("markProcessed", delivery.deliveryId, transition)) {
                    processed++
                } else {
                    queueTransitionFailed = true
                    queueTransitionDiagnostic = transition.status
                }
            }
        }
    }
    let saveReason = if (claimed.size > 0 && processed > 0 && duplicates == processed && ignored == 0 && retried == 0 && dead == 0) {
        "duplicate_only"
    } else {
        "batch_processed"
    }
    let saved = runtime.store.saveIfChanged(state, beforeVersion, reason: saveReason)
    let ok = (saved.saved || saved.skipped) && !queueTransitionFailed
    WebhookBatchResult(
        ok,
        if (queueTransitionFailed) { "queue_transition_failed" } else if (ok) { "ok" } else { saved.status },
        claimed: claimed.size,
        processed: processed,
        duplicates: duplicates,
        ignored: ignored,
        retried: retried,
        deadLettered: dead,
        stateSaved: saved.saved,
        stateSaveSkipped: saved.skipped,
        stateSaveStatus: saved.status,
        stateSaveDurationMs: saved.durationMs,
        stateSaveBytes: saved.bytes,
        diagnostic: if (queueTransitionFailed) { queueTransitionDiagnostic } else { saved.diagnostic }
    )
}

private class WebhookExternalEffectPermit {
    public let acquired: Bool
    private let epoch: Int64
    private let valid: ?(Int64) -> Bool
    private let releaser: ?(Int64) -> Unit
    private var released: Bool = false

    public init(acquired: Bool, epoch: Int64, valid: ?(Int64) -> Bool, releaser: ?(Int64) -> Unit) {
        this.acquired = acquired
        this.epoch = epoch
        this.valid = valid
        this.releaser = releaser
    }

    public func isValid(): Bool {
        if (!this.acquired || this.released) { return false }
        match (this.valid) {
            case Some(check) => check(this.epoch)
            case None => true
        }
    }

    public func release(): Unit {
        if (!this.acquired || this.released) { return }
        this.released = true
        this.releaser?(this.epoch)
    }
}

private func acquireWebhookExternalEffectPermit(
    acquire: ?() -> Int64,
    valid: ?(Int64) -> Bool,
    release: ?(Int64) -> Unit
): WebhookExternalEffectPermit {
    let epoch = match (acquire) {
        case Some(claim) => claim()
        case None => 1
    }
    WebhookExternalEffectPermit(epoch > 0, epoch, valid, release)
}

private func recordWebhookQueueTransition(action: String, deliveryId: String, result: WebhookQueueResult): Bool {
    if (result.ok) { return true }
    appendGcmRuntimeDiagnostic(
        "webhook_queue_transition_failed",
        detail: "action=${action.trimAscii()} status=${result.status} deliveryIdHash=${hashRawPayload(deliveryId)} diagnostic=${result.diagnostic}"
    )
    false
}

public func ckbEventSinkNextRetryAt(nowMs: Int64, attempts: Int64, config: CkbEventSinkConfig): Int64 {
    var delay = config.initialRetryMs
    var remaining = attempts
    while (remaining > 0 && delay < config.maxRetryMs) {
        if (delay > config.maxRetryMs / 2) {
            delay = config.maxRetryMs
        } else {
            delay *= 2
        }
        remaining--
    }
    nowMs + if (delay > config.maxRetryMs) { config.maxRetryMs } else { delay }
}

private func ckbEventSinkCircuitIsOpen(config: CkbEventSinkConfig, state: MonitorState, nowMs: Int64): Bool {
    if (state.ckbEventSinkCircuitState != "open") { return false }
    let elapsed = if (nowMs >= state.ckbEventSinkCircuitOpenedAtMs) { nowMs - state.ckbEventSinkCircuitOpenedAtMs } else { 0 }
    if (elapsed >= config.circuitOpenMs) {
        state.ckbEventSinkCircuitState = "half_open"
        state.touch()
        appendGcmRuntimeDiagnostic("ckb_event_sink_circuit_probe", detail: "openedAtMs=${state.ckbEventSinkCircuitOpenedAtMs}")
        return false
    }
    true
}

private func ckbEventSinkCircuitRecordSuccess(state: MonitorState): Unit {
    if (state.ckbEventSinkCircuitState != "closed" || state.ckbEventSinkConsecutiveTransientFailures != 0 || state.ckbEventSinkCircuitOpenedAtMs != 0) {
        state.ckbEventSinkCircuitState = "closed"
        state.ckbEventSinkConsecutiveTransientFailures = 0
        state.ckbEventSinkCircuitOpenedAtMs = 0
        state.touch()
        appendGcmRuntimeDiagnostic("ckb_event_sink_circuit_closed")
    }
}

private func ckbEventSinkCircuitRecordTransientFailure(config: CkbEventSinkConfig, state: MonitorState, nowMs: Int64): Unit {
    state.ckbEventSinkConsecutiveTransientFailures++
    if (state.ckbEventSinkConsecutiveTransientFailures >= config.circuitBreakAfter) {
        state.ckbEventSinkCircuitState = "open"
        state.ckbEventSinkCircuitOpenedAtMs = nowMs
        appendGcmRuntimeDiagnostic("ckb_event_sink_circuit_opened", detail: "failureCount=${state.ckbEventSinkConsecutiveTransientFailures}")
    }
    state.touch()
}

func repositoryChangedWithDeliveryId(event: GitCodeRepositoryChangedEvent, deliveryId: String): GitCodeRepositoryChangedEvent {
    if (!event.deliveryId.trimAscii().isEmpty() || deliveryId.trimAscii().isEmpty()) { return event }
    GitCodeRepositoryChangedEvent(
        event.contractVersion,
        event.eventId,
        sanitizeDeliveryIdForPath(deliveryId),
        event.repo,
        event.provider,
        event.eventType,
        event.action,
        event.state,
        event.prNumber,
        event.sourceBranch,
        event.targetBranch,
        event.targetRef,
        event.mergeCommitSha,
        event.changedFiles,
        event.changedFilesTruncated,
        event.changedFilesUnavailable,
        event.url,
        event.reason
    )
}

func ckbEventSinkAudit(event: GitCodeRepositoryChangedEvent, status: String, result: CkbEventSinkSendResult): AuditRecord {
    let audit = AuditRecord(event.eventId, status: "ckb_event_sink", reason: status)
    audit.ckbEventStatus = status
    audit.ckbEventRequestId = result.requestId
    audit.ckbEventDedupeKey = result.dedupeKey
    audit.ckbEventErrorCode = result.errorCode
    audit.requestId = result.requestId
    audit.writeDecision = "ckb_event_sink"
    audit.deliveryStatus = status
    audit
}

public func replayWebhookDelivery(queue: WebhookQueue, deliveryId: String): WebhookQueueResult {
    match (queue.loadDelivery(deliveryId)) {
        case Some(delivery) =>
            if (delivery.status != "dead-letter" && delivery.status != "cancelled" && delivery.status != "processed") {
                return WebhookQueueResult(false, "delivery_not_replayable")
            }
            let replayed = delivery.withStatus("pending", attempts: 0, lastError: "", nextAttemptAtMs: 0)
            try {
                let path = queue.statusPath("pending", deliveryId)
                File.writeTo(Path(path), webhookDeliveryToJson(replayed).toJsonString().toArray())
                WebhookQueueResult(true, "replay_accepted")
            } catch (_: Exception) {
                WebhookQueueResult(false, "queue_unavailable")
            }
        case None => WebhookQueueResult(false, "delivery_not_found")
    }
}

public func cancelWebhookDelivery(queue: WebhookQueue, deliveryId: String): WebhookQueueResult {
    match (queue.loadDelivery(deliveryId)) {
        case Some(delivery) =>
            if (delivery.status == "processed") { return WebhookQueueResult(false, "delivery_already_processed") }
            let cancelled = delivery.withStatus("cancelled")
            try {
                let path = queue.statusPath("cancelled", deliveryId)
                File.writeTo(Path(path), webhookDeliveryToJson(cancelled).toJsonString().toArray())
                WebhookQueueResult(true, "cancelled")
            } catch (_: Exception) {
                WebhookQueueResult(false, "queue_unavailable")
            }
        case None => WebhookQueueResult(false, "delivery_not_found")
    }
}

public func renderWebhookStatus(
    config: MonitorConfig,
    queue: WebhookQueue,
    listenerSnapshot!: ?WebhookHttpServerSnapshot = None<WebhookHttpServerSnapshot>,
    processorSnapshot!: ?WebhookProcessorLoopSnapshot = None<WebhookProcessorLoopSnapshot>,
    diagnostics!: WebhookDiagnosticCounters = WebhookDiagnosticCounters()
): String {
    let receiver = evaluateWebhookReceiverRuntime(config, listenerSnapshot: listenerSnapshot, processorSnapshot: processorSnapshot)
    let errorPart = if (receiver.lastError.isEmpty()) { "" } else { " lastError=${receiver.lastError}" }
    let processorPart = match (processorSnapshot) {
        case Some(snapshot) => " lastClaimed=${snapshot.lastBatchClaimed} stateSave=${snapshot.lastStateSaveStatus} stateSaveDurationMs=${snapshot.lastStateSaveDurationMs}"
        case None => ""
    }
    "GitCode Webhook receiver=${receiver.status} listener=${receiver.listenerStatus} processor=${receiver.processorStatus} pending=${queue.countByStatus("pending")} processing=${queue.countByStatus("processing")} processed=${queue.countByStatus("processed")} deadLetter=${queue.countByStatus("dead-letter")} cancelled=${queue.countByStatus("cancelled")} recordOnlyEnabled=${config.authorPolicy.recordOnlyEnabled} recordOnlyDomainCount=${config.authorPolicy.recordOnlyEmailDomains.size} recordOnlyEffective=${authorPolicyRecordOnlyEffective(config.authorPolicy)} recordOnlyTargetAuthor=${diagnostics.recordOnlyTargetAuthorCount} recordOnlyCommentAuthor=${diagnostics.recordOnlyCommentAuthorCount} recordOnlyEventActor=${diagnostics.recordOnlyEventActorCount} selfEchoIgnored=${diagnostics.selfEchoIgnoredCount} ignoredContent=${diagnostics.ignoredContentCount}${processorPart}${errorPart}"
}

public func webhookStatusPayload(
    config: MonitorConfig,
    queue: WebhookQueue,
    listenerSnapshot!: ?WebhookHttpServerSnapshot = None<WebhookHttpServerSnapshot>,
    processorSnapshot!: ?WebhookProcessorLoopSnapshot = None<WebhookProcessorLoopSnapshot>,
    state!: ?MonitorState = None<MonitorState>
): String {
    let receiver = evaluateWebhookReceiverRuntime(config, listenerSnapshot: listenerSnapshot, processorSnapshot: processorSnapshot)
    let auditCount = match (state) {
        case Some(value) => value.audit.size
        case None => 0
    }
    let duplicateSuppressed = match (state) {
        case Some(value) => value.duplicateAuditSuppressedCount
        case None => 0
    }
    let diagnostics = match (state) {
        case Some(value) => webhookDiagnosticCounters(value)
        case None => WebhookDiagnosticCounters()
    }
    let processorDetails = match (processorSnapshot) {
        case Some(snapshot) =>
            "\"lastBatchAtMs\":${snapshot.lastBatchAtMs},\"lastBatchClaimed\":${snapshot.lastBatchClaimed},\"lastBatchProcessed\":${snapshot.lastBatchProcessed},\"lastBatchDuplicates\":${snapshot.lastBatchDuplicates},\"lastBatchIgnored\":${snapshot.lastBatchIgnored},\"lastBatchRetried\":${snapshot.lastBatchRetried},\"lastBatchDeadLettered\":${snapshot.lastBatchDeadLettered},\"emptyTickCount\":${snapshot.emptyTickCount},\"stateSaveStatus\":\"${jsonEscape(snapshot.lastStateSaveStatus)}\",\"stateSaveSkipped\":${snapshot.lastStateSaveSkipped},\"stateSaveDurationMs\":${snapshot.lastStateSaveDurationMs},\"stateSaveBytes\":${snapshot.lastStateSaveBytes},"
        case None =>
            "\"lastBatchAtMs\":0,\"lastBatchClaimed\":0,\"lastBatchProcessed\":0,\"lastBatchDuplicates\":0,\"lastBatchIgnored\":0,\"lastBatchRetried\":0,\"lastBatchDeadLettered\":0,\"emptyTickCount\":0,\"stateSaveStatus\":\"not_started\",\"stateSaveSkipped\":false,\"stateSaveDurationMs\":0,\"stateSaveBytes\":0,"
    }
    let listenerDetails = match (listenerSnapshot) {
        case Some(snapshot) =>
            "\"listenerLastStatus\":${snapshot.lastResponseStatus},\"listenerLastDurationMs\":${snapshot.lastRequestDurationMs},\"healthzCount\":${snapshot.healthzCount},\"activeRequestCount\":${snapshot.activeRequestCount},"
        case None =>
            "\"listenerLastStatus\":0,\"listenerLastDurationMs\":0,\"healthzCount\":0,\"activeRequestCount\":0,"
    }
    let pending = queue.countByStatus("pending")
    let processing = queue.countByStatus("processing")
    let processed = queue.countByStatus("processed")
    let deadLetter = queue.countByStatus("dead-letter")
    let cancelled = queue.countByStatus("cancelled")
    let summary = renderWebhookStatus(config, queue, listenerSnapshot: listenerSnapshot, processorSnapshot: processorSnapshot, diagnostics: diagnostics)
    "{\"ok\":true,\"status\":\"ok\",\"receiver\":\"${jsonEscape(receiver.status)}\",\"webhookReceiverStatus\":\"${jsonEscape(receiver.status)}\",\"configStatus\":\"${jsonEscape(receiver.configStatus)}\",\"queueStatus\":\"${jsonEscape(receiver.queueStatus)}\",\"listenerStatus\":\"${jsonEscape(receiver.listenerStatus)}\",\"processorStatus\":\"${jsonEscape(receiver.processorStatus)}\",\"webhookBind\":\"${jsonEscape(receiver.bind)}\",\"webhookEndpointCount\":${receiver.endpointCount},\"webhookQueueDir\":\"${jsonEscape(redactServicePayload(receiver.queueDir).text)}\",\"publicBaseUrlConfigured\":${!config.webhook.publicBaseUrl.isEmpty()},\"recordOnlyEnabled\":${config.authorPolicy.recordOnlyEnabled},\"recordOnlyDomainCount\":${config.authorPolicy.recordOnlyEmailDomains.size},\"recordOnlyEffective\":${authorPolicyRecordOnlyEffective(config.authorPolicy)},\"diagnostic\":\"${jsonEscape(receiver.diagnostic)}\",\"lastError\":\"${jsonEscape(receiver.lastError)}\",${listenerDetails}${processorDetails}\"receiverHealth\":{${listenerDetails}\"stateSaveStatus\":\"${jsonEscape(receiver.processorStatus)}\"},\"processor\":{${processorDetails}\"status\":\"${jsonEscape(receiver.processorStatus)}\"},\"stateSave\":{\"status\":\"${jsonEscape(match (processorSnapshot) { case Some(snapshot) => snapshot.lastStateSaveStatus case None => "not_started" })}\",\"skipped\":${match (processorSnapshot) { case Some(snapshot) => snapshot.lastStateSaveSkipped case None => false }},\"durationMs\":${match (processorSnapshot) { case Some(snapshot) => snapshot.lastStateSaveDurationMs case None => 0 }},\"bytes\":${match (processorSnapshot) { case Some(snapshot) => snapshot.lastStateSaveBytes case None => 0 }}},\"queue\":{\"pending\":${pending},\"processing\":${processing},\"processed\":${processed},\"deadLetter\":${deadLetter},\"cancelled\":${cancelled}},\"pending\":${pending},\"processing\":${processing},\"processed\":${processed},\"deadLetter\":${deadLetter},\"cancelled\":${cancelled},\"auditCount\":${auditCount},\"auditMax\":${DEFAULT_MAX_AUDIT_RECORDS},\"duplicateSuppressed\":${duplicateSuppressed},\"recordOnlyCount\":${diagnostics.recordOnlyCount},\"recordOnlyTargetAuthorCount\":${diagnostics.recordOnlyTargetAuthorCount},\"recordOnlyCommentAuthorCount\":${diagnostics.recordOnlyCommentAuthorCount},\"recordOnlyEventActorCount\":${diagnostics.recordOnlyEventActorCount},\"selfEchoIgnoredCount\":${diagnostics.selfEchoIgnoredCount},\"acceptedCount\":${diagnostics.acceptedCount},\"degradedCount\":${diagnostics.degradedCount},\"maintainerDegradedCount\":${diagnostics.maintainerDegradedCount},\"writebackPostedCount\":${diagnostics.writebackPostedCount},\"writebackSkippedCount\":${diagnostics.writebackSkippedCount},\"maintainerMentionSkippedCount\":${diagnostics.maintainerMentionSkippedCount},\"mentionDegradedCount\":${diagnostics.mentionDegradedCount},\"adapterDegradedCount\":${diagnostics.adapterDegradedCount},\"ignoredContentCount\":${diagnostics.ignoredContentCount},\"diagnostics\":{\"recordOnly\":${diagnostics.recordOnlyCount},\"recordOnlyTargetAuthor\":${diagnostics.recordOnlyTargetAuthorCount},\"recordOnlyCommentAuthor\":${diagnostics.recordOnlyCommentAuthorCount},\"recordOnlyEventActor\":${diagnostics.recordOnlyEventActorCount},\"selfEchoIgnored\":${diagnostics.selfEchoIgnoredCount},\"accepted\":${diagnostics.acceptedCount},\"degraded\":${diagnostics.degradedCount},\"maintainerDegraded\":${diagnostics.maintainerDegradedCount},\"writebackPosted\":${diagnostics.writebackPostedCount},\"writebackSkipped\":${diagnostics.writebackSkippedCount},\"maintainerMentionSkipped\":${diagnostics.maintainerMentionSkippedCount},\"mentionDegraded\":${diagnostics.mentionDegradedCount},\"adapterDegraded\":${diagnostics.adapterDegradedCount},\"ignoredContent\":${diagnostics.ignoredContentCount}},\"summary\":\"${jsonEscape(summary)}\"}"
}

public class WebhookDiagnosticCounters {
    public var recordOnlyCount: Int64 = 0
    public var recordOnlyTargetAuthorCount: Int64 = 0
    public var recordOnlyCommentAuthorCount: Int64 = 0
    public var recordOnlyEventActorCount: Int64 = 0
    public var selfEchoIgnoredCount: Int64 = 0
    public var acceptedCount: Int64 = 0
    public var degradedCount: Int64 = 0
    public var maintainerDegradedCount: Int64 = 0
    public var writebackPostedCount: Int64 = 0
    public var writebackSkippedCount: Int64 = 0
    public var maintainerMentionSkippedCount: Int64 = 0
    public var mentionDegradedCount: Int64 = 0
    public var adapterDegradedCount: Int64 = 0
    public var ignoredContentCount: Int64 = 0
    public init() {}
}

public func webhookDiagnosticCounters(state: MonitorState): WebhookDiagnosticCounters {
    let counters = WebhookDiagnosticCounters()
    for (record in state.audit) {
        let status = record.status.toAsciiLower()
        let reason = record.reason.toAsciiLower()
        if (status == "record_only" || reason == "corporate_author") { counters.recordOnlyCount++ }
        if (status == "ignored" && (reason == "start_build" || reason == "ignored_content_exact")) { counters.ignoredContentCount++ }
        if (status == "record_only" && reason.contains("target_author")) { counters.recordOnlyTargetAuthorCount++ }
        if (status == "record_only" && reason.contains("comment_author")) { counters.recordOnlyCommentAuthorCount++ }
        if (status == "record_only" && reason.contains("event_actor")) { counters.recordOnlyEventActorCount++ }
        if (status == "self_echo_ignored") { counters.selfEchoIgnoredCount++ }
        if (status == "accepted") { counters.acceptedCount++ }
        if (status.contains("degraded") || status.contains("error")) { counters.degradedCount++ }
        if (reason.contains("maintainer") || reason.contains("teamleader") || reason.contains("codeowner")) { counters.maintainerDegradedCount++ }
        if (status == "writeback_posted") { counters.writebackPostedCount++ }
        if (status == "writeback_skipped") { counters.writebackSkippedCount++ }
        if (status == "maintainer_mention_skipped" || reason.contains("maintainer_mention_skipped") || reason.contains("maintainer_mention_already_present")) { counters.maintainerMentionSkippedCount++ }
        if (reason.contains("maintainer") && (reason.contains("unavailable") || reason.contains("failed") || reason.contains("degraded"))) { counters.mentionDegradedCount++ }
        if (reason.contains("adapter") && (reason.contains("timeout") || reason.contains("degraded") || reason.contains("unavailable"))) { counters.adapterDegradedCount++ }
    }
    counters
}

public func deadLetterListPayload(queue: WebhookQueue): String {
    "{\"ok\":true,\"status\":\"ok\",\"count\":${queue.countByStatus("dead-letter")}}"
}

public func deadLetterInspectPayload(queue: WebhookQueue, deliveryId: String): String {
    match (queue.loadDelivery(deliveryId)) {
        case Some(delivery) =>
            "{\"ok\":true,\"status\":\"${jsonEscape(delivery.status)}\",\"deliveryId\":\"${jsonEscape(sanitizeDeliveryIdForPath(delivery.deliveryId))}\",\"eventName\":\"${jsonEscape(delivery.eventName)}\",\"attempts\":${delivery.attempts},\"errorKind\":\"${jsonEscape(delivery.lastError)}\"}"
        case None =>
            "{\"ok\":false,\"status\":\"delivery_not_found\",\"deliveryId\":\"${jsonEscape(sanitizeDeliveryIdForPath(deliveryId))}\"}"
    }
}

public func reconcileWebhookHooksDryRun(config: MonitorConfig, repos: Array<GitCodeRepo>): WebhookHookReconcileResult {
    let rows = ArrayList<WebhookHookReconcileRow>()
    let configured = config.webhook.enabled && config.webhook.endpoints.size > 0 && !config.webhook.publicBaseUrl.isEmpty()
    for (repo in repos) {
        rows.add(WebhookHookReconcileRow(repo, if (configured) { "missing" } else { "receiver_not_configured" }, action: if (configured) { "create" } else { "skip" }))
    }
    WebhookHookReconcileResult(true, "dry_run", results: rows.toArray())
}

public func hookReconcilePayload(config: MonitorConfig, apply: Bool): String {
    if (apply && config.webhook.publicBaseUrl.trimAscii().isEmpty()) {
        return "{\"ok\":false,\"status\":\"apply_rejected\",\"apply\":true,\"applyRejected\":true,\"rejectReason\":\"publicBaseUrl missing\",\"aligned\":0,\"missing\":0,\"wrong_url\":0,\"wrong_events\":0,\"auth_failed\":0,\"failed\":0,\"summary\":\"GitCode webhook hook reconcile apply rejected\"}"
    }
    let status = if (apply) { "apply_unavailable" } else { "dry_run" }
    "{\"ok\":true,\"status\":\"${status}\",\"apply\":${apply},\"aligned\":0,\"missing\":0,\"wrong_url\":0,\"wrong_events\":0,\"auth_failed\":0,\"failed\":0,\"updated\":0,\"summary\":\"GitCode webhook hook reconcile ${status}\"}"
}

public func eventReconcilePayload(config: MonitorConfig): String {
    "{\"ok\":true,\"status\":\"accepted\",\"mode\":\"async\",\"lookbackHours\":${config.webhook.reconcile.lookbackHours},\"repos\":0,\"candidates\":0,\"newEvents\":0,\"drafts\":0,\"notifications\":0,\"writes\":0,\"summary\":\"GitCode webhook reconcile accepted\"}"
}
