package gitcodemonitor

import std.sync.*
import std.time.*

public class WebhookProcessorLoopSnapshot {
    public let processorStatus: String
    public let lastBatchAtMs: Int64
    public let lastBatchClaimed: Int64
    public let lastBatchProcessed: Int64
    public let lastBatchDuplicates: Int64
    public let lastBatchIgnored: Int64
    public let lastBatchRetried: Int64
    public let lastBatchDeadLettered: Int64
    public let emptyTickCount: Int64
    public let lastStateSaveStatus: String
    public let lastStateSaveSkipped: Bool
    public let lastStateSaveDurationMs: Int64
    public let lastStateSaveBytes: Int64
    public let lastError: String

    public init(
        status: String,
        lastBatchAtMs!: Int64 = 0,
        lastBatchClaimed!: Int64 = 0,
        lastBatchProcessed!: Int64 = 0,
        lastBatchDuplicates!: Int64 = 0,
        lastBatchIgnored!: Int64 = 0,
        lastBatchRetried!: Int64 = 0,
        lastBatchDeadLettered!: Int64 = 0,
        emptyTickCount!: Int64 = 0,
        lastStateSaveStatus!: String = "not_started",
        lastStateSaveSkipped!: Bool = false,
        lastStateSaveDurationMs!: Int64 = 0,
        lastStateSaveBytes!: Int64 = 0,
        lastError!: String = ""
    ) {
        this.processorStatus = status.trimAscii()
        this.lastBatchAtMs = lastBatchAtMs
        this.lastBatchClaimed = lastBatchClaimed
        this.lastBatchProcessed = lastBatchProcessed
        this.lastBatchDuplicates = lastBatchDuplicates
        this.lastBatchIgnored = lastBatchIgnored
        this.lastBatchRetried = lastBatchRetried
        this.lastBatchDeadLettered = lastBatchDeadLettered
        this.emptyTickCount = emptyTickCount
        this.lastStateSaveStatus = lastStateSaveStatus.trimAscii()
        this.lastStateSaveSkipped = lastStateSaveSkipped
        this.lastStateSaveDurationMs = lastStateSaveDurationMs
        this.lastStateSaveBytes = lastStateSaveBytes
        this.lastError = lastError.trimAscii()
    }
}

public class WebhookProcessorLoopTickResult {
    public let result: WebhookBatchResult
    public let sleepMs: Int64

    public init(result: WebhookBatchResult, sleepMs: Int64) {
        this.result = result
        this.sleepMs = sleepMs
    }
}

public class WebhookProcessorLoopStopResult {
    public let ok: Bool
    public let status: String
    public let workerSettled: Bool
    public let durationMs: Int64

    public init(ok: Bool, status: String, workerSettled: Bool, durationMs!: Int64 = 0) {
        this.ok = ok
        this.status = status.trimAscii()
        this.workerSettled = workerSettled
        this.durationMs = durationMs
    }
}

public class WebhookProcessorLoopRuntime {
    private let config: MonitorConfig
    private let runtime: RuntimeContainer
    private let state: MonitorState
    private let queue: WebhookQueue
    private let idleSleepMs: Int64
    private let failureSleepMs: Int64
    private let maxConsecutiveWorkBatchesBeforeYield: Int64
    private let workYieldMs: Int64
    private let pluginStdioMode: Bool
    private let beforeTickForTest: ?() -> Unit
    private let beforeExternalEffectForTest: ?() -> Unit
    private let lock = Mutex()
    private let settledCondition: Condition
    private let stopRequested = AtomicBool(false)
    private var worker: Option<Future<Unit>> = None
    private var workerGeneration: Int64 = 0
    private var workerSettled: Bool = true
    private var processorStatus: String = "not_started"
    private var lastBatchAtMs: Int64 = 0
    private var lastBatchClaimed: Int64 = 0
    private var lastBatchProcessed: Int64 = 0
    private var lastBatchDuplicates: Int64 = 0
    private var lastBatchIgnored: Int64 = 0
    private var lastBatchRetried: Int64 = 0
    private var lastBatchDeadLettered: Int64 = 0
    private var emptyTickCount: Int64 = 0
    private var lastStateSaveStatus: String = "not_started"
    private var lastStateSaveSkipped: Bool = false
    private var lastStateSaveDurationMs: Int64 = 0
    private var lastStateSaveBytes: Int64 = 0
    private var lastError: String = ""
    private var consecutiveWorkBatches: Int64 = 0

    public init(
        config: MonitorConfig,
        runtime: RuntimeContainer,
        state: MonitorState,
        queue: WebhookQueue,
        idleSleepMs!: Int64 = 1000,
        failureSleepMs!: Int64 = 5000,
        maxConsecutiveWorkBatchesBeforeYield!: Int64 = 10,
        workYieldMs!: Int64 = 1,
        pluginStdioMode!: Bool = false,
        beforeTickForTest!: ?() -> Unit = None<() -> Unit>,
        beforeExternalEffectForTest!: ?() -> Unit = None<() -> Unit>
    ) {
        this.config = config
        this.runtime = runtime
        this.state = state
        this.queue = queue
        this.idleSleepMs = if (idleSleepMs < 0) { 0 } else { idleSleepMs }
        this.failureSleepMs = if (failureSleepMs < 0) { 0 } else { failureSleepMs }
        this.maxConsecutiveWorkBatchesBeforeYield = if (maxConsecutiveWorkBatchesBeforeYield <= 0) { 10 } else { maxConsecutiveWorkBatchesBeforeYield }
        this.workYieldMs = if (workYieldMs < 0) { 0 } else { workYieldMs }
        this.pluginStdioMode = pluginStdioMode
        this.beforeTickForTest = beforeTickForTest
        this.beforeExternalEffectForTest = beforeExternalEffectForTest
        synchronized(this.lock) {
            this.settledCondition = this.lock.condition()
        }
    }

    public func start(eventWriter!: ?GcmPluginStdioWriter = None<GcmPluginStdioWriter>): Unit {
        synchronized(this.lock) {
            if (this.worker.isSome()) { return }
            if (!this.config.webhook.enabled || !this.config.webhook.processor.enabled) {
                this.processorStatus = "disabled"
                return
            }
            this.processorStatus = "running"
            this.stopRequested.store(false)
            this.workerGeneration++
            let generation = this.workerGeneration
            this.workerSettled = false
            this.worker = spawn {
                try {
                    this.runLoop(eventWriter, generation)
                } finally {
                    this.finishWorker(generation)
                }
            }
        }
    }

    public func stop(timeoutMs!: Int64 = 2000): WebhookProcessorLoopStopResult {
        let started = MonoTime.now()
        let boundedTimeout = max(0, timeoutMs)
        this.stopRequested.store(true)
        let current = synchronized(this.lock) {
            if (this.worker.isNone() || this.workerSettled) {
                this.worker = None<Future<Unit>>
                if (this.processorStatus == "running" || this.processorStatus == "stopping" || this.processorStatus == "cleanup_pending") {
                    this.processorStatus = "stopped"
                }
                (None<Future<Unit>>, this.workerGeneration, true)
            } else {
                this.processorStatus = "stopping"
                (this.worker, this.workerGeneration, false)
            }
        }
        current[0]?.cancel()
        let settled = if (current[2]) {
            true
        } else if (boundedTimeout <= 0) {
            false
        } else {
            synchronized(this.lock) {
                let _ = this.settledCondition.waitUntil(
                    { => this.workerGeneration != current[1] || this.workerSettled },
                    timeout: Duration.millisecond * boundedTimeout
                )
                this.workerGeneration != current[1] || this.workerSettled
            }
        }
        synchronized(this.lock) {
            if (settled && this.workerGeneration == current[1]) {
                this.worker = None<Future<Unit>>
                this.processorStatus = "stopped"
            } else if (!settled) {
                this.processorStatus = "cleanup_pending"
            }
        }
        WebhookProcessorLoopStopResult(
            settled,
            if (settled) { "stopped" } else { "processor_stop_timeout" },
            settled,
            durationMs: (MonoTime.now() - started).toMilliseconds()
        )
    }

    public func tick(
        nowMs!: Int64 = DateTime.now().toUnixTimeStamp().toMilliseconds(),
        eventWriter!: ?GcmPluginStdioWriter = None<GcmPluginStdioWriter>,
        effectAllowed!: ?() -> Bool = None<() -> Bool>
    ): WebhookProcessorLoopTickResult {
        let result = try {
            processWebhookBatch(
                this.config,
                this.runtime,
                this.state,
                this.queue,
                nowMs: nowMs,
                maxItems: this.config.webhook.processor.maxBatchSize,
                eventWriter: eventWriter,
                pluginStdioMode: this.pluginStdioMode,
                effectAllowed: effectAllowed,
                beforeExternalEffectForTest: this.beforeExternalEffectForTest
            )
        } catch (e: Exception) {
            this.recordProcessorLoopException(e)
        }
        let didWork = result.processed > 0 || result.ignored > 0 || result.retried > 0 || result.deadLettered > 0
        var sleepMs: Int64 = 0
        if (!result.ok) {
            this.consecutiveWorkBatches = 0
            sleepMs = this.failureSleepMs
        } else if (didWork) {
            this.consecutiveWorkBatches++
            if (this.consecutiveWorkBatches >= this.maxConsecutiveWorkBatchesBeforeYield) {
                this.consecutiveWorkBatches = 0
                sleepMs = this.workYieldMs
            } else {
                sleepMs = 0
            }
        } else {
            this.consecutiveWorkBatches = 0
            sleepMs = this.idleSleepMs
        }
        synchronized(this.lock) {
            this.processorStatus = if (result.ok) { "running" } else { "degraded" }
            this.lastBatchAtMs = nowMs
            this.lastBatchClaimed = result.claimed
            this.lastBatchProcessed = result.processed
            this.lastBatchDuplicates = result.duplicates
            this.lastBatchIgnored = result.ignored
            this.lastBatchRetried = result.retried
            this.lastBatchDeadLettered = result.deadLettered
            this.lastStateSaveStatus = result.stateSaveStatus
            this.lastStateSaveSkipped = result.stateSaveSkipped
            this.lastStateSaveDurationMs = result.stateSaveDurationMs
            this.lastStateSaveBytes = result.stateSaveBytes
            if (!didWork) { this.emptyTickCount++ }
            this.lastError = if (result.ok) { "" } else { result.status }
        }
        WebhookProcessorLoopTickResult(result, sleepMs)
    }

    private func recordProcessorLoopException(e: Exception): WebhookBatchResult {
        let diagnostic = redactServicePayload(e.message).rawHash
        appendGcmRuntimeDiagnostic("webhook_processor_loop_exception", detail: "errorHash=${diagnostic}")
        WebhookBatchResult(false, "processor_loop_exception", diagnostic: diagnostic)
    }

    public func snapshot(): WebhookProcessorLoopSnapshot {
        synchronized(this.lock) {
            WebhookProcessorLoopSnapshot(
                this.processorStatus,
                lastBatchAtMs: this.lastBatchAtMs,
                lastBatchClaimed: this.lastBatchClaimed,
                lastBatchProcessed: this.lastBatchProcessed,
                lastBatchDuplicates: this.lastBatchDuplicates,
                lastBatchIgnored: this.lastBatchIgnored,
                lastBatchRetried: this.lastBatchRetried,
                lastBatchDeadLettered: this.lastBatchDeadLettered,
                emptyTickCount: this.emptyTickCount,
                lastStateSaveStatus: this.lastStateSaveStatus,
                lastStateSaveSkipped: this.lastStateSaveSkipped,
                lastStateSaveDurationMs: this.lastStateSaveDurationMs,
                lastStateSaveBytes: this.lastStateSaveBytes,
                lastError: this.lastError
            )
        }
    }

    private func runLoop(eventWriter: ?GcmPluginStdioWriter, generation: Int64): Unit {
        while (!this.stopRequested.load() && !Thread.currentThread.hasPendingCancellation) {
            this.beforeTickForTest?()
            let ticked = try {
                this.tick(
                    eventWriter: eventWriter,
                    effectAllowed: Some<() -> Bool>({ => this.workerEffectAllowed(generation) })
                )
            } catch (e: Exception) {
                WebhookProcessorLoopTickResult(this.recordProcessorLoopException(e), this.failureSleepMs)
            }
            if (ticked.sleepMs > 0) {
                sleep(Duration.millisecond * ticked.sleepMs)
            }
        }
    }

    private func workerEffectAllowed(generation: Int64): Bool {
        if (this.stopRequested.load()) { return false }
        synchronized(this.lock) {
            this.workerGeneration == generation && !this.workerSettled && this.processorStatus == "running"
        }
    }

    private func finishWorker(generation: Int64): Unit {
        synchronized(this.lock) {
            if (this.workerGeneration == generation) {
                this.workerSettled = true
                if (this.processorStatus == "running" || this.processorStatus == "stopping") {
                    this.processorStatus = "stopped"
                }
                this.settledCondition.notifyAll()
            }
        }
    }
}
