package gitcodemonitor

import std.sync.*
import std.time.*

public func gcmPluginLeaseHeartbeatOnce(leasePath: String, lease: GcmPluginLease, nowMs: Int64): GcmPluginLeaseIoResult {
    writeGcmPluginLease(leasePath, lease.withHeartbeat(nowMs))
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
    private let stopRequested = AtomicBool(false)
    private let lock = Mutex()
    private var worker: Option<Future<Unit>> = None
    private var status: String = "not_started"
    private var lastWriteStatus: String = "not_started"
    private var failureCount: Int64 = 0

    public init(leasePath: String, lease: GcmPluginLease, intervalMs!: Int64 = 5000) {
        this.leasePath = leasePath.trimAscii()
        this.baseLease = lease
        this.intervalMs = if (intervalMs <= 0) { 5000 } else { intervalMs }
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
            this.worker = spawn {
                this.runLoop()
            }
        }
    }

    public func stop(): Unit {
        this.stopRequested.store(true)
        let existing = synchronized(this.lock) {
            let current = this.worker
            this.worker = None<Future<Unit>>
            current
        }
        existing?.cancel()
        try { existing?.get() } catch (_: Exception) { () }
    }

    public func snapshot(): GcmPluginLeaseHeartbeatSnapshot {
        synchronized(this.lock) {
            GcmPluginLeaseHeartbeatSnapshot(this.status, lastWriteStatus: this.lastWriteStatus, failureCount: this.failureCount)
        }
    }

    public func tickOnce(nowMs: Int64): GcmPluginLeaseIoResult {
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

    private func runLoop(): Unit {
        while (!this.stopRequested.load() && !Thread.currentThread.hasPendingCancellation) {
            let _ = this.tickOnce(DateTime.now().toUnixTimeStamp().toMilliseconds())
            sleep(Duration.millisecond * this.intervalMs)
        }
    }
}
