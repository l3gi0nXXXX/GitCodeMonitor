package gitcodemonitor

import std.collection.*
import std.sync.*
import std.time.*

public class GcmHostEventReservation {
    public let ok: Bool
    public let status: String
    public let generation: Int64
    public let deliveryId: String
    public let attemptToken: String
    public let bytes: Int64
    public let reservedAtMs: Int64
    public var admitted: Bool = false
    public var uncertain: Bool = false
    public init(ok: Bool, status: String, generation: Int64, deliveryId: String, attemptToken: String, bytes: Int64, reservedAtMs: Int64) {
        this.ok = ok; this.status = status; this.generation = generation
        this.deliveryId = deliveryId; this.attemptToken = attemptToken; this.bytes = bytes; this.reservedAtMs = reservedAtMs
    }
}

public class GcmHostEventFlowSnapshot {
    public let windowCount: Int64
    public let windowBytes: Int64
    public let deferred: Int64
    public let oldestUnackedAgeMs: Int64
    public let pausedReason: String
    public let generation: Int64
    public let lastDeferredReason: String
    public init(count: Int64, bytes: Int64, deferred: Int64, ageMs: Int64, pausedReason: String, generation: Int64, lastDeferredReason!: String = "") {
        this.windowCount = count; this.windowBytes = bytes; this.deferred = deferred
        this.oldestUnackedAgeMs = ageMs; this.pausedReason = pausedReason; this.generation = generation
        this.lastDeferredReason = lastDeferredReason
    }
}

// This controller owns credits only. Durable transitions and protocol IO belong to the sender.
public class GcmHostEventFlowController {
    private let lock = Mutex()
    private let changed: Condition
    private var revision: Int64 = 0
    private let config: WebhookProcessorConfig
    private let clock: () -> Int64
    private let reservations = HashMap<String, GcmHostEventReservation>()
    private var generation: Int64 = 1
    private var bytes: Int64 = 0
    private var deferred: Int64 = 0
    private var lastDeferredReason: String = ""
    private var lastSendAtMs: Int64 = -1

    public init(config!: WebhookProcessorConfig = WebhookProcessorConfig(), clock!: ?() -> Int64 = None<() -> Int64>) {
        this.config = config
        synchronized(this.lock) { this.changed = this.lock.condition() }
        let origin = MonoTime.now()
        this.clock = clock ?? { => (MonoTime.now() - origin).toMilliseconds() }
        if (!validateWebhookReceiverConfig(WebhookReceiverConfig(processor: config)).ok) { throw Exception("invalid_config: invalid_host_flow_limits") }
    }

    // Only the worker uses this wait. ACK handling never waits for business credits.
    public func waitForChange(timeoutMs: Int64, cancelled!: ?() -> Bool = None<() -> Bool>, observedRevision!: ?Int64 = None<Int64>): Unit {
        synchronized(this.lock) {
            let observed = observedRevision ?? this.revision
            let _ = this.changed.waitUntil({ => this.revision != observed || (cancelled?() ?? false) }, timeout: Duration.millisecond * max(1, timeoutMs))
        }
    }
    public func wake(): Unit {
        synchronized(this.lock) { this.revision++; this.changed.notifyAll() }
    }

    // Pure pacing/read tickets: neither method expires credits nor mutates flow state.
    public func remainingSendIntervalMs(): Int64 {
        synchronized(this.lock) {
            if (this.lastSendAtMs < 0) { return 0 }
            max(0, this.config.hostSendMinIntervalMs - (this.clock() - this.lastSendAtMs))
        }
    }
    public func changeRevision(): Int64 { synchronized(this.lock) { this.revision } }

    public func maxFrameBytes(): Int64 { this.config.maxHostInFlightBytes }

    public func availableSlots(): Int64 {
        synchronized(this.lock) {
            expireUnknownLocked(this.clock())
            if (hasUncertainLocked()) { return 0 }
            this.config.maxHostInFlight - this.reservations.size
        }
    }

    public func tryReserve(deliveryId: String, attemptToken: String, encodedBytes: Int64): GcmHostEventReservation {
        synchronized(this.lock) {
            let now = this.clock()
            expireUnknownLocked(now)
            let status = if (deliveryId.isEmpty() || attemptToken.isEmpty() || encodedBytes <= 0) { "invalid_identity" }
                else if (encodedBytes > this.config.maxHostInFlightBytes) { "host_frame_over_budget" }
                else if (this.reservations.contains(deliveryId)) { "already_in_flight" }
                else if (hasUncertainLocked()) { "ack_uncertain" }
                else if (this.reservations.size >= this.config.maxHostInFlight) { "window_full" }
                else if (this.bytes + encodedBytes > this.config.maxHostInFlightBytes) { "byte_window_full" }
                else if (this.lastSendAtMs >= 0 && now - this.lastSendAtMs < this.config.hostSendMinIntervalMs) { "send_interval" }
                else { "reserved" }
            let reservation = GcmHostEventReservation(status == "reserved", status, this.generation, deliveryId, attemptToken, encodedBytes, now)
            if (!reservation.ok) { this.deferred++; this.lastDeferredReason = status; return reservation }
            this.lastDeferredReason = ""
            this.reservations[deliveryId] = reservation
            this.bytes += encodedBytes
            this.lastSendAtMs = now
            reservation
        }
    }

    public func markAdmitted(deliveryId: String, token: String): Bool {
        synchronized(this.lock) {
            match (this.reservations.get(deliveryId)) {
                case Some(value) =>
                    if (value.attemptToken != token || value.generation != this.generation) { return false }
                    value.admitted = true
                    value.uncertain = false
                    this.revision++; this.changed.notifyAll()
                    true
                case None => false
            }
        }
    }

    public func complete(deliveryId: String, token: String): Bool {
        synchronized(this.lock) { releaseLocked(deliveryId, token, true) }
    }

    public func rejectAndSchedule(deliveryId: String, token: String): Bool {
        synchronized(this.lock) { releaseLocked(deliveryId, token, false) }
    }

    public func markUncertain(deliveryId: String, token: String): Unit {
        synchronized(this.lock) {
            match (this.reservations.get(deliveryId)) {
                case Some(value) => if (value.attemptToken == token) { value.uncertain = true }
                case None => ()
            }
        }
    }

    // Caller must have fenced and settled the old worker before beginning a new generation.
    public func resetGeneration(): Unit {
        synchronized(this.lock) {
            this.generation++; this.reservations.clear(); this.bytes = 0; this.lastSendAtMs = -1
            this.revision++; this.changed.notifyAll()
        }
    }

    public func snapshot(): GcmHostEventFlowSnapshot {
        synchronized(this.lock) {
            let now = this.clock()
            expireUnknownLocked(now)
            var age: Int64 = 0
            for ((_, value) in this.reservations) { age = max(age, max(0, now - value.reservedAtMs)) }
            GcmHostEventFlowSnapshot(this.reservations.size, this.bytes, this.deferred, age, if (hasUncertainLocked()) { "ack_uncertain" } else { "" }, this.generation, lastDeferredReason: this.lastDeferredReason)
        }
    }

    // Completion may have been acknowledged before writeFrame/flush returned. Pacing is
    // process-generation state, so its timestamp survives removal of the reservation.
    public func recordWriteFinished(generation: Int64): Unit {
        synchronized(this.lock) {
            if (generation == this.generation) { this.lastSendAtMs = max(this.lastSendAtMs, this.clock()) }
        }
    }

    public func noteDeferred(reason: String): Unit {
        synchronized(this.lock) { this.deferred++; this.lastDeferredReason = reason }
    }

    private func releaseLocked(id: String, token: String, requireAdmission: Bool): Bool {
        match (this.reservations.get(id)) {
            case Some(value) =>
                if (value.attemptToken != token || value.generation != this.generation || (requireAdmission && !value.admitted)) { return false }
                this.bytes -= value.bytes
                this.reservations.remove(id)
                this.revision++; this.changed.notifyAll()
                true
            case None => false
        }
    }
    private func hasUncertainLocked(): Bool {
        for ((_, value) in this.reservations) { if (value.uncertain) { return true } }
        false
    }
    private func expireUnknownLocked(now: Int64): Unit {
        for ((_, value) in this.reservations) {
            if (!value.admitted && now - value.reservedAtMs >= 30000) { value.uncertain = true }
        }
    }
}
