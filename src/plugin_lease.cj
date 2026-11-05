package gitcodemonitor

import std.convert.Parsable
import std.env.getProcessId
import std.fs.{Directory, File, Path, exists, remove, rename}
import std.posix.link
import std.posix.rename as posixLeaseRename
import std.sync.*
import std.time.*
import stdx.encoding.json.{JsonInt, JsonObject, JsonString, JsonValue}

private let gcmPluginLeaseIoLock = Mutex()
private var gcmPluginLeaseTempSequence: Int64 = 0

private func nextGcmPluginLeaseIoSequence(): Int64 {
    synchronized(gcmPluginLeaseIoLock) {
        gcmPluginLeaseTempSequence++
        gcmPluginLeaseTempSequence
    }
}

private class GcmPluginLeaseMutationClaim {
    public let ok: Bool
    public let status: String
    public let lockPath: String
    public let ownerPath: String
    public let token: String
    public let sequence: Int64

    public init(ok: Bool, status: String, lockPath: String, ownerPath: String, token: String, sequence: Int64) {
        this.ok = ok
        this.status = status.trimAscii()
        this.lockPath = lockPath.trimAscii()
        this.ownerPath = ownerPath.trimAscii()
        this.token = token.trimAscii()
        this.sequence = sequence
    }
}

private class GcmPluginLeaseLockOwner {
    public let ok: Bool
    public let pid: Int64
    public let startedAtMs: Int64
    public let sequence: Int64

    public init(ok: Bool, pid!: Int64 = 0, startedAtMs!: Int64 = 0, sequence!: Int64 = 0) {
        this.ok = ok
        this.pid = pid
        this.startedAtMs = startedAtMs
        this.sequence = sequence
    }
}

private func parseGcmPluginLeaseLockOwner(token: String): GcmPluginLeaseLockOwner {
    let fields = token.trimAscii().split(":")
    if (fields.size != 3) { return GcmPluginLeaseLockOwner(false) }
    try {
        let pid = Int64.parse(fields[0])
        let startedAtMs = Int64.parse(fields[1])
        let sequence = Int64.parse(fields[2])
        GcmPluginLeaseLockOwner(pid > 0 && startedAtMs > 0 && sequence > 0, pid: pid, startedAtMs: startedAtMs, sequence: sequence)
    } catch (_: Exception) {
        GcmPluginLeaseLockOwner(false)
    }
}

private func readGcmPluginLeaseLockToken(path: String): String {
    try {
        String.fromUtf8(File.readFrom(Path(path))).trimAscii()
    } catch (_: Exception) {
        ""
    }
}

private func acquireGcmPluginLeaseMutation(
    path: String,
    timeoutMs!: Int64 = 500,
    beforeStaleReclaimForTest!: ?() -> Unit = None<() -> Unit>
): GcmPluginLeaseMutationClaim {
    if (path.trimAscii().isEmpty()) {
        return GcmPluginLeaseMutationClaim(false, "missing_lease_path", "", "", "", 0)
    }
    let sequence = nextGcmPluginLeaseIoSequence()
    let pid = getProcessId()
    let startedAtMs = DateTime.now().toUnixTimeStamp().toMilliseconds()
    let token = "${pid}:${startedAtMs}:${sequence}"
    let lockPath = path + ".lock"
    let ownerPath = path + ".lock-owner-${pid}-${startedAtMs}-${sequence}"
    try {
        let parent = Path(path).parent
        if (!exists(parent)) { Directory.create(parent, recursive: true) }
        File.writeTo(Path(ownerPath), token.toArray())
    } catch (e: Exception) {
        if (exists(Path(ownerPath)) && readGcmPluginLeaseLockToken(ownerPath) == token) {
            try { remove(Path(ownerPath)) } catch (_: Exception) { () }
        }
        return GcmPluginLeaseMutationClaim(false, "lease_lock_owner_write_failed", lockPath, ownerPath, token, sequence)
    }
    let deadline = MonoTime.now() + Duration.millisecond * max(0, timeoutMs)
    var completed = None<GcmPluginLeaseMutationClaim>
    while (completed.isNone()) {
        if (link(ownerPath, lockPath) == 0) {
            completed = Some<GcmPluginLeaseMutationClaim>(GcmPluginLeaseMutationClaim(true, "acquired", lockPath, ownerPath, token, sequence))
            break
        }
        let observedToken = readGcmPluginLeaseLockToken(lockPath)
        let observed = parseGcmPluginLeaseLockOwner(observedToken)
        if (observed.ok) {
            let probe = gcmProbeProcessExists(observed.pid)
            if (probe.status == "pid_missing") {
                beforeStaleReclaimForTest?()
                let reclaimPath = lockPath + ".reclaim-${observed.pid}-${observed.startedAtMs}-${observed.sequence}"
                if (link(ownerPath, reclaimPath) == 0) {
                    var reclaimed = false
                    try {
                        let currentToken = readGcmPluginLeaseLockToken(lockPath)
                        let confirmedProbe = gcmProbeProcessExists(observed.pid)
                        if (readGcmPluginLeaseLockToken(reclaimPath) == token && currentToken == observedToken &&
                            confirmedProbe.status == "pid_missing") {
                            try {
                                remove(Path(lockPath))
                                reclaimed = true
                            } catch (_: Exception) {
                                reclaimed = false
                            }
                        }
                    } finally {
                        if (exists(Path(reclaimPath)) && readGcmPluginLeaseLockToken(reclaimPath) == token) {
                            try { remove(Path(reclaimPath)) } catch (_: Exception) { () }
                        }
                    }
                    if (reclaimed) {
                        let staleOwner = path + ".lock-owner-${observed.pid}-${observed.startedAtMs}-${observed.sequence}"
                        if (exists(Path(staleOwner)) && readGcmPluginLeaseLockToken(staleOwner) == observedToken) {
                            try { remove(Path(staleOwner)) } catch (_: Exception) { () }
                        }
                        continue
                    }
                } else {
                    let reclaimToken = readGcmPluginLeaseLockToken(reclaimPath)
                    let reclaimOwner = parseGcmPluginLeaseLockOwner(reclaimToken)
                    if (reclaimOwner.ok && gcmProbeProcessExists(reclaimOwner.pid).status == "pid_missing" &&
                        readGcmPluginLeaseLockToken(reclaimPath) == reclaimToken) {
                        try { remove(Path(reclaimPath)) } catch (_: Exception) { () }
                    }
                }
            }
        }
        if (MonoTime.now() >= deadline) {
            if (exists(Path(ownerPath)) && readGcmPluginLeaseLockToken(ownerPath) == token) {
                try { remove(Path(ownerPath)) } catch (_: Exception) { () }
            }
            completed = Some<GcmPluginLeaseMutationClaim>(GcmPluginLeaseMutationClaim(false, "lease_lock_timeout", lockPath, ownerPath, token, sequence))
            break
        }
        sleep(Duration.millisecond * 2)
    }
    completed.getOrThrow()
}

private func releaseGcmPluginLeaseMutation(claim: GcmPluginLeaseMutationClaim): Unit {
    if (!claim.ok) { return }
    if (readGcmPluginLeaseLockToken(claim.lockPath) == claim.token) {
        try { remove(Path(claim.lockPath)) } catch (_: Exception) { () }
    }
    if (exists(Path(claim.ownerPath)) && readGcmPluginLeaseLockToken(claim.ownerPath) == claim.token) {
        try { remove(Path(claim.ownerPath)) } catch (_: Exception) { () }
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
    writeGcmPluginLeaseWithStaleReclaimHook(path, lease, None<() -> Unit>)
}

func writeGcmPluginLeaseWithStaleReclaimHookForTest(
    path: String,
    lease: GcmPluginLease,
    beforeStaleReclaim: () -> Unit
): GcmPluginLeaseIoResult {
    writeGcmPluginLeaseWithStaleReclaimHook(path, lease, Some<() -> Unit>(beforeStaleReclaim))
}

private func writeGcmPluginLeaseWithStaleReclaimHook(
    path: String,
    lease: GcmPluginLease,
    beforeStaleReclaim: ?() -> Unit
): GcmPluginLeaseIoResult {
    let claim = acquireGcmPluginLeaseMutation(path, beforeStaleReclaimForTest: beforeStaleReclaim)
    if (!claim.ok) {
        let publicStatus = if (claim.status == "lease_lock_owner_write_failed") { "lease_write_failed" } else { claim.status }
        let diagnostic = if (publicStatus == claim.status) { "" } else { claim.status }
        return GcmPluginLeaseIoResult(false, publicStatus, lease: lease, diagnostic: diagnostic)
    }
    try {
        writeGcmPluginLeaseUnlocked(path, lease, sequence: claim.sequence)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
    }
}

// Publish within the existing mutation claim; callers own temporary-file cleanup.
@When[os == "macOS" || os == "Linux"]
func gcmPluginLeasePublishFileAtomic(temporary: Path, target: Path): Unit {
    if (posixLeaseRename(temporary.toString(), target.toString()) != 0) {
        throw Exception("lease_atomic_replace_failed")
    }
}

@When[os != "macOS" && os != "Linux"]
func gcmPluginLeasePublishFileAtomic(temporary: Path, target: Path): Unit {
    rename(temporary, to: target, overwrite: true)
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
            gcmPluginLeasePublishFileAtomic(temporary, leasePath)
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
        gcmPluginLeasePublishFileAtomic(temporary, leasePath)
        GcmPluginLeaseIoResult(true, "ok", lease: replacement)
    } catch (e: Exception) {
        GcmPluginLeaseIoResult(false, "lease_write_failed", lease: replacement, diagnostic: redactServicePayload(e.message).rawHash)
    } finally {
        if (exists(temporary)) { try { remove(temporary) } catch (_: Exception) { () } }
    }
}

public func readGcmPluginLease(path: String): GcmPluginLeaseIoResult {
    readGcmPluginLeaseUnlocked(path)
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
    let claim = acquireGcmPluginLeaseMutation(path)
    if (!claim.ok) { return GcmPluginLeaseIoResult(false, claim.status) }
    try {
        removeGcmPluginLeaseUnlocked(path)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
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
    let claim = acquireGcmPluginLeaseMutation(path)
    if (!claim.ok) { return GcmPluginLeaseIoResult(false, claim.status) }
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        writeGcmPluginLeaseUnlocked(path, loaded.lease.withState("stopped", nowMs, orphanReason: ""), sequence: claim.sequence)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
    }
}

public func markGcmPluginLeaseStoppedIfIdentityMatches(
    path: String,
    expected: GcmPluginLease,
    nowMs!: Int64,
    afterReadForTest!: ?() -> Unit = None<() -> Unit>
): GcmPluginLeaseIoResult {
    let claim = acquireGcmPluginLeaseMutation(path)
    if (!claim.ok) { return GcmPluginLeaseIoResult(false, claim.status) }
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        afterReadForTest?()
        let current = readGcmPluginLeaseUnlocked(path)
        if (!current.ok) { return current }
        if (!gcmPluginLeaseIdentityMatches(current.lease, expected)) {
            return GcmPluginLeaseIoResult(false, "lease_identity_mismatch", lease: current.lease)
        }
        writeGcmPluginLeaseIfIdentityMatchesUnlocked(path, expected, current.lease.withState("stopped", nowMs, orphanReason: ""), claim.sequence)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
    }
}

public func writeGcmPluginLeaseHeartbeatIfIdentityMatches(
    path: String,
    expected: GcmPluginLease,
    nowMs: Int64,
    afterReadForTest!: ?() -> Unit = None<() -> Unit>
): GcmPluginLeaseIoResult {
    let claim = acquireGcmPluginLeaseMutation(path)
    if (!claim.ok) {
        let publicStatus = if (claim.status == "lease_lock_owner_write_failed") { "lease_write_failed" } else { claim.status }
        let diagnostic = if (publicStatus == claim.status) { "" } else { claim.status }
        return GcmPluginLeaseIoResult(false, publicStatus, diagnostic: diagnostic)
    }
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        afterReadForTest?()
        let current = readGcmPluginLeaseUnlocked(path)
        if (!current.ok) { return current }
        if (!gcmPluginLeaseIdentityMatches(current.lease, expected)) {
            return GcmPluginLeaseIoResult(false, "lease_identity_mismatch", lease: current.lease)
        }
        writeGcmPluginLeaseIfIdentityMatchesUnlocked(path, expected, current.lease.withHeartbeat(nowMs), claim.sequence)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
    }
}

public func gcmPluginLeaseIdentityMatches(actual: GcmPluginLease, expected: GcmPluginLease): Bool {
    actual.pluginId == expected.pluginId &&
        actual.sessionId == expected.sessionId &&
        actual.pid == expected.pid &&
        actual.startedAtMs == expected.startedAtMs
}

public func markGcmPluginLeaseOrphan(path: String, reason: String, nowMs!: Int64): GcmPluginLeaseIoResult {
    let claim = acquireGcmPluginLeaseMutation(path)
    if (!claim.ok) { return GcmPluginLeaseIoResult(false, claim.status) }
    try {
        let loaded = readGcmPluginLeaseUnlocked(path)
        if (!loaded.ok) { return loaded }
        writeGcmPluginLeaseUnlocked(path, loaded.lease.withState("orphan_detected", nowMs, orphanReason: reason), sequence: claim.sequence)
    } finally {
        releaseGcmPluginLeaseMutation(claim)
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
