package gitcodemonitor

import std.sync.*
import std.time.*

public func gcmPluginLeaseHeartbeatOnce(leasePath: String, lease: GcmPluginLease, nowMs: Int64): GcmPluginLeaseIoResult {
    let written = writeGcmPluginLeaseHeartbeatIfIdentityMatches(leasePath, lease, nowMs)
    if (!written.ok && written.status == "lease_missing") {
        GcmPluginLeaseIoResult(false, "lease_write_failed", lease: lease)
    } else {
        written
    }
}

public class GcmPluginLeaseHeartbeatStopResult {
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

public class GcmPluginLeaseHeartbeatSnapshot {
    public let status: String
    public let lastWriteStatus: String
    public let failureCount: Int64

    public init(status: String, lastWriteStatus!: String = "not_started", failureCount!: Int64 = 0) {
        this.status = status.trimAscii()
        this.lastWriteStatus = lastWriteStatus.trimAscii()
        this.failureCount = failureCount
    }
}

public class GcmPluginLeaseHeartbeatRuntime {
    private let leasePath: String
    private let baseLease: GcmPluginLease
    private let intervalMs: Int64
    private let beforeWriteForTest: ?() -> Unit
    private let stopRequested = AtomicBool(false)
    private let lock = Mutex()
    private let settledCondition: Condition
    private let wakeCondition: Condition
    private var worker: Option<Future<Unit>> = None
    private var workerGeneration: Int64 = 0
    private var workerSettled: Bool = true
    private var status: String = "not_started"
    private var lastWriteStatus: String = "not_started"
    private var failureCount: Int64 = 0

    public init(
        leasePath: String,
        lease: GcmPluginLease,
        intervalMs!: Int64 = 5000,
        beforeWriteForTest!: ?() -> Unit = None<() -> Unit>
    ) {
        this.leasePath = leasePath.trimAscii()
        this.baseLease = lease
        this.intervalMs = if (intervalMs <= 0) { 5000 } else { intervalMs }
        this.beforeWriteForTest = beforeWriteForTest
        synchronized(this.lock) {
            this.settledCondition = this.lock.condition()
            this.wakeCondition = this.lock.condition()
        }
    }

    public func start(): Unit {
        if (this.leasePath.isEmpty()) {
            return
        }
        synchronized(this.lock) {
            if (this.worker.isSome()) {
                return
            }
            this.status = "running"
            this.stopRequested.store(false)
            this.workerGeneration++
            let generation = this.workerGeneration
            this.workerSettled = false
            this.worker = spawn {
                try {
                    this.runLoop(generation)
                } finally {
                    this.finishWorker(generation)
                }
            }
        }
    }

    public func stop(timeoutMs!: Int64 = 2000): GcmPluginLeaseHeartbeatStopResult {
        let started = MonoTime.now()
        let boundedTimeout = max(0, timeoutMs)
        let current = synchronized(this.lock) {
            this.stopRequested.store(true)
            this.wakeCondition.notifyAll()
            if (this.worker.isNone() || this.workerSettled) {
                this.worker = None<Future<Unit>>
                if (this.status != "not_started") { this.status = "stopped" }
                (None<Future<Unit>>, this.workerGeneration, true)
            } else {
                this.status = "stopping"
                (this.worker, this.workerGeneration, false)
            }
        }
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
                this.status = "stopped"
            } else if (!settled) {
                this.status = "cleanup_pending"
            }
        }
        GcmPluginLeaseHeartbeatStopResult(
            settled,
            if (settled) { "stopped" } else { "heartbeat_stop_timeout" },
            settled,
            durationMs: (MonoTime.now() - started).toMilliseconds()
        )
    }

    public func snapshot(): GcmPluginLeaseHeartbeatSnapshot {
        synchronized(this.lock) {
            GcmPluginLeaseHeartbeatSnapshot(this.status, lastWriteStatus: this.lastWriteStatus, failureCount: this.failureCount)
        }
    }

    public func tickOnce(nowMs: Int64): GcmPluginLeaseIoResult {
        this.beforeWriteForTest?()
        if (this.stopRequested.load()) {
            return GcmPluginLeaseIoResult(false, "heartbeat_stopping", lease: this.baseLease)
        }
        let written = gcmPluginLeaseHeartbeatOnce(this.leasePath, this.baseLease, nowMs)
        synchronized(this.lock) {
            this.lastWriteStatus = written.status
            if (written.ok) {
                if (this.status != "stopping") { this.status = "running" }
            } else {
                this.status = "degraded"
                this.failureCount++
            }
        }
        if (!written.ok) {
            appendGcmRuntimeDiagnostic("lease_heartbeat_failed", detail: "status=${written.status} diagnostic=${written.diagnostic}")
        }
        written
    }

    public func leaseIdentity(): GcmPluginLease { this.baseLease }

    private func runLoop(generation: Int64): Unit {
        while (!this.stopRequested.load() && !Thread.currentThread.hasPendingCancellation) {
            let _ = this.tickOnce(DateTime.now().toUnixTimeStamp().toMilliseconds())
            let shouldStop = synchronized(this.lock) {
                let _ = this.wakeCondition.waitUntil(
                    { => this.stopRequested.load() || this.workerGeneration != generation },
                    timeout: Duration.millisecond * this.intervalMs
                )
                this.stopRequested.load() || this.workerGeneration != generation
            }
            if (shouldStop) { break }
        }
    }

    private func finishWorker(generation: Int64): Unit {
        synchronized(this.lock) {
            if (this.workerGeneration == generation) {
                this.workerSettled = true
                if (this.status == "running" || this.status == "stopping") { this.status = "stopped" }
                this.settledCondition.notifyAll()
                this.wakeCondition.notifyAll()
            }
        }
    }
}
