package gitcodemonitor

import std.env.getProcessId
import std.fs.{Directory, File, Path, exists, remove, rename}
import std.sync.*
import stdx.encoding.json.{JsonInt, JsonObject, JsonString, JsonValue}

private let gcmPluginLeaseIoLock = Mutex()
private let gcmPluginLeaseIoCondition: Condition = synchronized(gcmPluginLeaseIoLock) { gcmPluginLeaseIoLock.condition() }
private var gcmPluginLeaseIoActive: Bool = false
private var gcmPluginLeaseTempSequence: Int64 = 0

private func beginGcmPluginLeaseIo(): Int64 {
    synchronized(gcmPluginLeaseIoLock) {
        let _ = gcmPluginLeaseIoCondition.waitUntil({ => !gcmPluginLeaseIoActive })
        gcmPluginLeaseIoActive = true
        gcmPluginLeaseTempSequence++
        gcmPluginLeaseTempSequence
    }
}

private func finishGcmPluginLeaseIo(): Unit {
    synchronized(gcmPluginLeaseIoLock) {
        gcmPluginLeaseIoActive = false
        gcmPluginLeaseIoCondition.notifyAll()
    }
}

public class GcmPluginLease {
    public let pluginId: String
    public let sessionId: String
    public let pid: Int64
    public let parentPid: Int64
    public let bindHost: String
    public let port: Int64
    public let startedAtMs: Int64
    public let lastHeartbeatMs: Int64
    public let state: String
    public let orphanReason: String

    public init(
        pluginId: String,
        sessionId: String,
        pid: Int64,
        parentPid: Int64,
        bindHost: String,
        port: Int64,
        startedAtMs: Int64,
        lastHeartbeatMs: Int64,
        state: String,
        orphanReason: String
    ) {
        this.pluginId = pluginId.trimAscii()
        this.sessionId = sessionId.trimAscii()
        this.pid = pid
        this.parentPid = parentPid
        this.bindHost = bindHost.trimAscii()
        this.port = port
        this.startedAtMs = startedAtMs
        this.lastHeartbeatMs = lastHeartbeatMs
        this.state = state.trimAscii()
        this.orphanReason = orphanReason.trimAscii()
    }

    public func withHeartbeat(nowMs: Int64): GcmPluginLease {
        GcmPluginLease(this.pluginId, this.sessionId, this.pid, this.parentPid, this.bindHost, this.port, this.startedAtMs, nowMs, "running", "")
    }

    public func withState(state: String, nowMs: Int64, orphanReason!: String = this.orphanReason): GcmPluginLease {
        GcmPluginLease(this.pluginId, this.sessionId, this.pid, this.parentPid, this.bindHost, this.port, this.startedAtMs, nowMs, state, orphanReason)
    }
}

public class GcmPluginLeaseIoResult {
    public let ok: Bool
    public let status: String
    public let lease: GcmPluginLease
    public let diagnostic: String

    public init(ok: Bool, status: String, lease!: GcmPluginLease = emptyGcmPluginLease(), diagnostic!: String = "") {
        this.ok = ok
        this.status = status.trimAscii()
        this.lease = lease
        this.diagnostic = diagnostic.trimAscii()
    }
}

public class GcmPluginLeaseClassification {
    public let status: String
    public let stale: Bool

    public init(status: String, stale!: Bool = false) {
        this.status = status.trimAscii()
        this.stale = stale
    }
}

public class GcmPluginOwnerSnapshot {
    public let pidExists: Bool
    public let portOwnerKnown: Bool
    public let portOwnerPid: Int64
    public let observedParentPid: Int64
    public let pidProbeStatus: String
    public let parentPidProbeStatus: String
    public let observedParentPidStatus: String

    public init(
        pidExists: Bool,
        portOwnerKnown: Bool,
        portOwnerPid: Int64,
        observedParentPid!: Int64 = 0,
        pidProbeStatus!: String = "",
        parentPidProbeStatus!: String = "",
        observedParentPidStatus!: String = "ok"
    ) {
        this.pidExists = pidExists
        this.portOwnerKnown = portOwnerKnown
        this.portOwnerPid = portOwnerPid
        this.observedParentPid = observedParentPid
        this.pidProbeStatus = if (pidProbeStatus.trimAscii().isEmpty()) {
            if (pidExists) { "ok" } else { "pid_missing" }
        } else {
            pidProbeStatus.trimAscii()
        }
        this.parentPidProbeStatus = if (parentPidProbeStatus.trimAscii().isEmpty()) {
            this.pidProbeStatus
        } else {
            parentPidProbeStatus.trimAscii()
        }
        this.observedParentPidStatus = observedParentPidStatus.trimAscii()
    }
}

public class GcmPluginOwnerClassification {
    public let status: String
    public let shouldKill: Bool

    public init(status: String, shouldKill!: Bool = false) {
        this.status = status.trimAscii()
        this.shouldKill = shouldKill
    }
}

public func emptyGcmPluginLease(): GcmPluginLease {
    GcmPluginLease("", "", 0, 0, "", 0, 0, 0, "", "")
}

public func gcmPluginLeaseToJson(lease: GcmPluginLease): JsonObject {
    let root = JsonObject()
    root.put("pluginId", JsonString(lease.pluginId))
    root.put("sessionId", JsonString(lease.sessionId))
    root.put("pid", JsonInt(lease.pid))
    root.put("parentPid", JsonInt(lease.parentPid))
    root.put("bindHost", JsonString(lease.bindHost))
    root.put("port", JsonInt(lease.port))
    root.put("startedAtMs", JsonInt(lease.startedAtMs))
    root.put("lastHeartbeatMs", JsonInt(lease.lastHeartbeatMs))
    root.put("state", JsonString(lease.state))
    root.put("orphanReason", JsonString(lease.orphanReason))
    root
}

public func gcmPluginLeaseFromJson(root: JsonObject): GcmPluginLease {
    GcmPluginLease(
        readJsonString(root, "pluginId"),
        readJsonString(root, "sessionId"),
        readJsonInt(root, "pid"),
        readJsonInt(root, "parentPid"),
        readJsonString(root, "bindHost"),
        readJsonInt(root, "port"),
        readJsonInt(root, "startedAtMs"),
        readJsonInt(root, "lastHeartbeatMs"),
        readJsonString(root, "state"),
        readJsonString(root, "orphanReason")
    )
}

public func writeGcmPluginLease(path: String, lease: GcmPluginLease): GcmPluginLeaseIoResult {
    let sequence = beginGcmPluginLeaseIo()
    try {
        writeGcmPluginLeaseUnlocked(path, lease, sequence: sequence)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

private func writeGcmPluginLeaseUnlocked(path: String, lease: GcmPluginLease, sequence!: Int64 = 0): GcmPluginLeaseIoResult {
    if (path.trimAscii().isEmpty()) {
        return GcmPluginLeaseIoResult(false, "missing_lease_path")
    }
    let leasePath = Path(path)
    try {
        let parent = leasePath.parent
        if (!exists(parent)) { Directory.create(parent, recursive: true) }
        let suffix = if (sequence > 0) { sequence } else { getProcessId() }
        let temporary = Path(path + ".tmp-${getProcessId()}-${suffix}")
        try {
            File.writeTo(temporary, gcmPluginLeaseToJson(lease).toJsonString().toArray())
            rename(temporary, to: leasePath, overwrite: true)
        } finally {
            if (exists(temporary)) { try { remove(temporary) } catch (_: Exception) { () } }
        }
        GcmPluginLeaseIoResult(true, "ok", lease: lease)
    } catch (e: Exception) {
        GcmPluginLeaseIoResult(false, "lease_write_failed", lease: lease, diagnostic: redactServicePayload(e.message).rawHash)
    }
}

private func writeGcmPluginLeaseIfIdentityMatchesUnlocked(
    path: String,
    expected: GcmPluginLease,
    replacement: GcmPluginLease,
    sequence: Int64
): GcmPluginLeaseIoResult {
    if (path.trimAscii().isEmpty()) { return GcmPluginLeaseIoResult(false, "missing_lease_path") }
    let leasePath = Path(path)
    let temporary = Path(path + ".tmp-${getProcessId()}-${sequence}")
    try {
        let parent = leasePath.parent
        if (!exists(parent)) { Directory.create(parent, recursive: true) }
        File.writeTo(temporary, gcmPluginLeaseToJson(replacement).toJsonString().toArray())
        let current = readGcmPluginLeaseUnlocked(path)
        if (!current.ok) { return current }
        if (!gcmPluginLeaseIdentityMatches(current.lease, expected)) {
            return GcmPluginLeaseIoResult(false, "lease_identity_mismatch", lease: current.lease)
        }
        rename(temporary, to: leasePath, overwrite: true)
        GcmPluginLeaseIoResult(true, "ok", lease: replacement)
    } catch (e: Exception) {
        GcmPluginLeaseIoResult(false, "lease_write_failed", lease: replacement, diagnostic: redactServicePayload(e.message).rawHash)
    } finally {
        if (exists(temporary)) { try { remove(temporary) } catch (_: Exception) { () } }
    }
}

public func readGcmPluginLease(path: String): GcmPluginLeaseIoResult {
    let _ = beginGcmPluginLeaseIo()
    try {
        readGcmPluginLeaseUnlocked(path)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

private func readGcmPluginLeaseUnlocked(path: String): GcmPluginLeaseIoResult {
    if (path.trimAscii().isEmpty()) {
        return GcmPluginLeaseIoResult(false, "missing_lease_path")
    }
    let leasePath = Path(path)
    if (!exists(leasePath)) {
        return GcmPluginLeaseIoResult(false, "lease_missing")
    }
    try {
        let root = JsonValue.fromStr(String.fromUtf8(File.readFrom(leasePath))).asObject()
        GcmPluginLeaseIoResult(true, "ok", lease: gcmPluginLeaseFromJson(root))
    } catch (e: Exception) {
        GcmPluginLeaseIoResult(false, "lease_read_failed", diagnostic: redactServicePayload(e.message).rawHash)
    }
}

public func removeGcmPluginLease(path: String): GcmPluginLeaseIoResult {
    let _ = beginGcmPluginLeaseIo()
    try {
        removeGcmPluginLeaseUnlocked(path)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

private func removeGcmPluginLeaseUnlocked(path: String): GcmPluginLeaseIoResult {
    if (path.trimAscii().isEmpty()) {
        return GcmPluginLeaseIoResult(false, "missing_lease_path")
    }
    try {
        let leasePath = Path(path)
        if (exists(leasePath)) { remove(leasePath) }
        GcmPluginLeaseIoResult(true, "removed")
    } catch (e: Exception) {
        GcmPluginLeaseIoResult(false, "lease_remove_failed", diagnostic: redactServicePayload(e.message).rawHash)
    }
}

public func markGcmPluginLeaseStopped(path: String, nowMs!: Int64): GcmPluginLeaseIoResult {
    let sequence = beginGcmPluginLeaseIo()
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        writeGcmPluginLeaseUnlocked(path, loaded.lease.withState("stopped", nowMs, orphanReason: ""), sequence: sequence)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

public func markGcmPluginLeaseStoppedIfIdentityMatches(
    path: String,
    expected: GcmPluginLease,
    nowMs!: Int64,
    afterReadForTest!: ?() -> Unit = None<() -> Unit>
): GcmPluginLeaseIoResult {
    let sequence = beginGcmPluginLeaseIo()
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        afterReadForTest?()
        let current = readGcmPluginLeaseUnlocked(path)
        if (!current.ok) { return current }
        if (!gcmPluginLeaseIdentityMatches(current.lease, expected)) {
            return GcmPluginLeaseIoResult(false, "lease_identity_mismatch", lease: current.lease)
        }
        writeGcmPluginLeaseIfIdentityMatchesUnlocked(path, expected, current.lease.withState("stopped", nowMs, orphanReason: ""), sequence)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

public func writeGcmPluginLeaseHeartbeatIfIdentityMatches(
    path: String,
    expected: GcmPluginLease,
    nowMs: Int64,
    afterReadForTest!: ?() -> Unit = None<() -> Unit>
): GcmPluginLeaseIoResult {
    let sequence = beginGcmPluginLeaseIo()
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        afterReadForTest?()
        let current = readGcmPluginLeaseUnlocked(path)
        if (!current.ok) { return current }
        if (!gcmPluginLeaseIdentityMatches(current.lease, expected)) {
            return GcmPluginLeaseIoResult(false, "lease_identity_mismatch", lease: current.lease)
        }
        writeGcmPluginLeaseIfIdentityMatchesUnlocked(path, expected, current.lease.withHeartbeat(nowMs), sequence)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

public func gcmPluginLeaseIdentityMatches(actual: GcmPluginLease, expected: GcmPluginLease): Bool {
    actual.pluginId == expected.pluginId &&
        actual.sessionId == expected.sessionId &&
        actual.pid == expected.pid &&
        actual.startedAtMs == expected.startedAtMs
}

public func markGcmPluginLeaseOrphan(path: String, reason: String, nowMs!: Int64): GcmPluginLeaseIoResult {
    let sequence = beginGcmPluginLeaseIo()
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        writeGcmPluginLeaseUnlocked(path, loaded.lease.withState("orphan_detected", nowMs, orphanReason: reason), sequence: sequence)
    } finally {
        finishGcmPluginLeaseIo()
    }
}

public func classifyGcmPluginLease(lease: GcmPluginLease, nowMs: Int64, heartbeatTtlMs!: Int64 = 15000): GcmPluginLeaseClassification {
    if (lease.state == "orphan_detected") { return GcmPluginLeaseClassification("orphan_detected") }
    if (lease.state == "stopped") { return GcmPluginLeaseClassification("stopped") }
    let ttl = if (heartbeatTtlMs <= 0) { 15000 } else { heartbeatTtlMs }
    if (lease.lastHeartbeatMs > 0 && nowMs - lease.lastHeartbeatMs > ttl) {
        return GcmPluginLeaseClassification("stale", stale: true)
    }
    GcmPluginLeaseClassification(if (lease.state.isEmpty()) { "unknown" } else { lease.state })
}

public func classifyGcmPluginOwner(lease: GcmPluginLease, snapshot: GcmPluginOwnerSnapshot): GcmPluginOwnerClassification {
    if (snapshot.pidProbeStatus == "probe_unavailable" || snapshot.parentPidProbeStatus == "probe_unavailable") {
        return GcmPluginOwnerClassification("probe_unavailable")
    }
    if (!snapshot.pidExists) {
        return GcmPluginOwnerClassification("pid_missing")
    }
    if (snapshot.portOwnerKnown && snapshot.portOwnerPid != lease.pid) {
        return GcmPluginOwnerClassification("port_owner_mismatch")
    }
    GcmPluginOwnerClassification("owner_aligned")
}
