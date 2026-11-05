package gitcodemonitor

import std.env.getProcessId
import std.fs.{Directory, File, Path, exists, remove}
import std.posix.link
import std.sync.AtomicBool
import std.sync.AtomicInt64
import std.time.*
import std.unittest.testmacro.*

@Test
public class GitCodeMonitorPluginLeaseTest {
    private func tempDir(name: String): Path {
        let dir = Path("/tmp").join("${name}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(dir, recursive: true)
        dir
    }

    @TestCase
    public func oprU002LeaseRoundtripMarkRemoveAndStaleClassification(): Unit {
        // GCM-LISTENER-N-001
        let dir = tempDir("gcm-lease-u002")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(
            GCM_SERVICE_PLUGIN_ID,
            "session-u002",
            1001,
            2002,
            "127.0.0.1",
            19081,
            10000,
            10000,
            "running",
            ""
        )
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let loaded = readGcmPluginLease(path)
        @Expect(loaded.ok, true)
        @Expect(loaded.lease.pluginId, GCM_SERVICE_PLUGIN_ID)
        @Expect(loaded.lease.sessionId, "session-u002")
        @Expect(loaded.lease.pid, 1001)
        @Expect(loaded.lease.parentPid, 2002)
        @Expect(loaded.lease.bindHost, "127.0.0.1")
        @Expect(loaded.lease.port, 19081)
        @Expect(loaded.lease.state, "running")

        let fresh = classifyGcmPluginLease(loaded.lease, 15000, heartbeatTtlMs: 10000)
        @Expect(fresh.status, "running")
        let stale = classifyGcmPluginLease(loaded.lease, 25001, heartbeatTtlMs: 10000)
        @Expect(stale.status, "stale")

        @Expect(markGcmPluginLeaseStopped(path, nowMs: 26000).ok, true)
        @Expect(readGcmPluginLease(path).lease.state, "stopped")
        @Expect(removeGcmPluginLease(path).ok, true)
        @Expect(exists(Path(path)), false)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p7u002LeaseHeartbeatOnceUpdatesTimestampWithoutOrphanWatchdogSemantics(): Unit {
        // T-P7-U-002
        let dir = tempDir("gcm-lease-heartbeat-once")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-heartbeat", 101, 202, "127.0.0.1", 19096, 1000, 1000, "running", "old")
        @Expect(writeGcmPluginLease(path, lease).ok, true)

        let heartbeat = gcmPluginLeaseHeartbeatOnce(path, lease, 8000)
        @Expect(heartbeat.ok, true)
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.lastHeartbeatMs, 8000)
        @Expect(reloaded.orphanReason, "")
        @Expect(reloaded.pid, 101)
        @Expect(reloaded.parentPid, 202)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func leaseHeartbeatRuntimeSnapshotRecordsWriteFailure(): Unit {
        // T3-U2
        let dir = tempDir("gcm-lease-heartbeat-failed")
        let badParent = dir.join("lease-parent-file")
        File.writeTo(badParent, "not-a-directory".toArray())
        let badPath = badParent.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-heartbeat-failed", 101, 202, "127.0.0.1", 19096, 1000, 1000, "running", "")
        let heartbeat = GcmPluginLeaseHeartbeatRuntime(badPath, lease, intervalMs: 1)

        let written = heartbeat.tickOnce(8000)
        let snapshot = heartbeat.snapshot()

        @Expect(written.ok, false)
        @Expect(written.status, "lease_write_failed")
        @Expect(written.diagnostic, "lease_lock_owner_write_failed")
        @Expect(snapshot.status, "degraded")
        @Expect(snapshot.lastWriteStatus, "lease_write_failed")
        @Expect(snapshot.failureCount, 1)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p2u002LeaseBaseRecordSemanticsStayStable(): Unit {
        // T-P2-U-002
        let dir = tempDir("gcm-p2-u002-lease-semantics")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(
            GCM_SERVICE_PLUGIN_ID,
            "session-p2-u002",
            3001,
            4002,
            "127.0.0.1",
            19095,
            11000,
            12000,
            "running",
            ""
        )

        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let loaded = readGcmPluginLease(path)
        @Expect(loaded.ok, true)
        @Expect(loaded.lease.pluginId, GCM_SERVICE_PLUGIN_ID)
        @Expect(loaded.lease.sessionId, "session-p2-u002")
        @Expect(loaded.lease.pid, 3001)
        @Expect(loaded.lease.parentPid, 4002)
        @Expect(loaded.lease.bindHost, "127.0.0.1")
        @Expect(loaded.lease.port, 19095)
        @Expect(loaded.lease.startedAtMs, 11000)
        @Expect(loaded.lease.lastHeartbeatMs, 12000)
        @Expect(loaded.lease.state, "running")
        @Expect(loaded.lease.orphanReason, "")
        @Expect(classifyGcmPluginLease(loaded.lease, 12500, heartbeatTtlMs: 10000).status, "running")
        @Expect(markGcmPluginLeaseStopped(path, nowMs: 13000).ok, true)
        let stopped = readGcmPluginLease(path)
        @Expect(stopped.lease.state, "stopped")
        @Expect(stopped.lease.lastHeartbeatMs, 13000)
        @Expect(stopped.lease.orphanReason, "")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func oprB002ClassifiesPidAndPortOwnerMismatchWithoutKill(): Unit {
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-b002", 1111, 2222, "127.0.0.1", 19082, 10000, 11000, "running", "")
        let missingPid = classifyGcmPluginOwner(lease, GcmPluginOwnerSnapshot(false, false, 0))
        @Expect(missingPid.status, "pid_missing")
        @Expect(missingPid.shouldKill, false)

        let mismatch = classifyGcmPluginOwner(lease, GcmPluginOwnerSnapshot(true, true, 3333))
        @Expect(mismatch.status, "port_owner_mismatch")
        @Expect(mismatch.shouldKill, false)

        let aligned = classifyGcmPluginOwner(lease, GcmPluginOwnerSnapshot(true, true, 1111))
        @Expect(aligned.status, "owner_aligned")
        @Expect(aligned.shouldKill, false)
    }

    @TestCase
    public func oprP002WatchdogTickUpdatesHeartbeatWhenParentAndStdinNormal(): Unit {
        // GCM-ORPHAN-U-001
        let dir = tempDir("gcm-lease-p002")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p002", 101, 202, "127.0.0.1", 19083, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let context = GcmPluginWatchdogContext(path, lease, GcmPluginOwnerSnapshot(true, false, 0), forceOrphan: false)
        let tick = gcmPluginWatchdogTick(context, nowMs: 2000)
        @Expect(tick.orphanDetected, false)
        @Expect(tick.status, "heartbeat")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.lastHeartbeatMs, 2000)
        @Expect(reloaded.state, "running")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcmOrphanB001SingleParentProbeFailureIsOnlySuspect(): Unit {
        // GCM-ORPHAN-B-001
        let dir = tempDir("gcm-orphan-b001")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-b001", 101, 202, "127.0.0.1", 19088, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)

        let snapshot = GcmPluginOwnerSnapshot(false, false, 0, observedParentPid: 0, pidProbeStatus: "probe_unavailable", parentPidProbeStatus: "probe_unavailable")
        let tick = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease, snapshot, parentProbeFailureCount: 0, parentProbeFailureThreshold: 3), nowMs: 2000)

        @Expect(tick.orphanDetected, false)
        @Expect(tick.status, "parent_probe_suspect")
        @Expect(tick.reason, "probe_unavailable")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.orphanReason, "")
        @Expect(reloaded.lastHeartbeatMs, 2000)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcmOrphanB002ObservedParentProbeUnavailableDoesNotCauseParentLost(): Unit {
        // GCM-ORPHAN-B-002
        let dir = tempDir("gcm-orphan-b002")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-b002-watchdog", 101, 202, "127.0.0.1", 19089, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)

        let snapshot = GcmPluginOwnerSnapshot(true, false, 0, observedParentPid: 0, observedParentPidStatus: "probe_unavailable")
        let tick = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease, snapshot, parentProbeFailureCount: 0, parentProbeFailureThreshold: 3), nowMs: 2100)

        @Expect(tick.orphanDetected, false)
        @Expect(tick.status, "parent_probe_suspect")
        @Expect(tick.reason, "probe_unavailable")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.orphanReason, "")
        @Expect(reloaded.lastHeartbeatMs, 2100)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func oprN002WatchdogDetectsOrphanWithoutMutatingLeaseBeforeIngressClose(): Unit {
        let dir = tempDir("gcm-lease-n002")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-n002", 101, 202, "127.0.0.1", 19084, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let context = GcmPluginWatchdogContext(path, lease, GcmPluginOwnerSnapshot(false, false, 0), forceOrphan: true)
        let tick = gcmPluginWatchdogTick(context, nowMs: 3000)
        @Expect(tick.orphanDetected, true)
        @Expect(tick.status, "orphan_detected")
        @Expect(tick.reason, "test_injected_orphan")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.orphanReason, "")
        let frame = gcmPluginOrphanDetectedFrame(reloaded)
        @Expect(frame.frameType, "event")
        @Expect(frame.capabilityId, "gitcode.monitor.orphan_detected")
        @Expect(frame.payload.contains("\"sessionId\":\"session-n002\""), true)
        @Expect(frame.payload.contains("\"orphanReason\":\"\""), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcmOrphanN001WrapperPpidMismatchDoesNotOrphanWhileParentProbeIsSuspect(): Unit {
        // GCM-ORPHAN-N-001
        let dir = tempDir("gcm-orphan-n001")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-n001", 101, 202, "127.0.0.1", 19085, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let context = GcmPluginWatchdogContext(path, lease, GcmPluginOwnerSnapshot(false, false, 0, observedParentPid: 303, parentPidProbeStatus: "probe_unavailable"), parentProbeFailureCount: 0, parentProbeFailureThreshold: 3, forceOrphan: false)
        let tick = gcmPluginWatchdogTick(context, nowMs: 4000)
        @Expect(tick.orphanDetected, false)
        @Expect(tick.status, "parent_probe_suspect")
        @Expect(tick.reason, "probe_unavailable")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.orphanReason, "")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func gcmOrphanP001ConfirmedParentMissingRequiresConsecutiveThreshold(): Unit {
        // GCM-ORPHAN-P-001
        let dir = tempDir("gcm-orphan-p001")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p001", 101, 202, "127.0.0.1", 19090, 1000, 1000, "running", "")
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let missing = GcmPluginOwnerSnapshot(false, false, 0, observedParentPid: 0, parentPidProbeStatus: "pid_missing")

        let suspect = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease, missing, parentProbeFailureCount: 1, parentProbeFailureThreshold: 3), nowMs: 2000)
        @Expect(suspect.orphanDetected, false)
        @Expect(suspect.status, "parent_probe_suspect")
        @Expect(readGcmPluginLease(path).lease.state, "running")

        let confirmed = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease.withHeartbeat(2000), missing, parentProbeFailureCount: 2, parentProbeFailureThreshold: 3), nowMs: 3000)
        @Expect(confirmed.orphanDetected, true)
        @Expect(confirmed.status, "orphan_detected")
        @Expect(confirmed.reason, "parent_lost")
        let reloaded = readGcmPluginLease(path).lease
        @Expect(reloaded.state, "running")
        @Expect(reloaded.orphanReason, "")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func p5p6GcmWatchdogAndRuntimeFailClosedDiagnostics(): Unit {
        // T-P5-U-001, T-P5-B-001, T-P5-P-001, T-P5-N-001, T-P6-U-001, T-P6-B-001, T-P6-P-001, T-P6-N-001
        let dir = tempDir("gcm-p5-p6-watchdog")
        try {
            let path = dir.join("lease.json").toString()
            let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-p5p6", 101, 202, "127.0.0.1", 19086, 1000, 1000, "running", "")
            @Expect(writeGcmPluginLease(path, lease).ok, true)
            let healthy = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease, GcmPluginOwnerSnapshot(true, false, 0)), nowMs: 2000)
            @Expect(healthy.orphanDetected, false)
            @Expect(healthy.status, "heartbeat")

            let badParent = dir.join("lease-parent-file")
            File.writeTo(badParent, "not-a-directory".toArray())
            let badLeasePath = badParent.join("lease.json").toString()
            let writeFailed = gcmPluginWatchdogTick(GcmPluginWatchdogContext(badLeasePath, lease, GcmPluginOwnerSnapshot(true, false, 0)), nowMs: 2100)
            @Expect(writeFailed.orphanDetected, false)
            @Expect(writeFailed.status.contains("lease"), true)

            let orphan = gcmPluginWatchdogTick(GcmPluginWatchdogContext(path, lease, GcmPluginOwnerSnapshot(false, false, 0, parentPidProbeStatus: "pid_missing"), parentProbeFailureCount: 2, parentProbeFailureThreshold: 3), nowMs: 3000)
            @Expect(orphan.orphanDetected, true)
            @Expect(orphan.reason, "parent_lost")
            let orphanedLease = readGcmPluginLease(path).lease
            let frame = gcmPluginOrphanDetectedFrame(orphanedLease)
            @Expect(frame.payload.contains("\"pluginId\":\"gitcode-monitor\""), true)
            @Expect(frame.payload.contains("\"sessionId\":\"session-p5p6\""), true)
            @Expect(frame.payload.contains("\"parentPid\":202"), true)
            @Expect(frame.payload.contains("\"bindHost\":\"127.0.0.1\""), true)
            @Expect(frame.payload.contains("\"port\":19086"), true)
            @Expect(frame.payload.contains("token"), false)
            @Expect(frame.payload.contains("/Users/"), false)

            let config = defaultConfig()
            config.statePath = dir.join("state.json").toString()
            config.webhook = WebhookReceiverConfig(enabled: false, queueDir: dir.join("queue").toString())
            let queue = WebhookQueue(config.webhook.queueDir)
            let loop = WebhookProcessorLoopRuntime(config, RuntimeContainer(config), MonitorState(), queue)
            loop.start()
            @Expect(loop.snapshot().processorStatus, "disabled")
            loop.stop()
            @Expect(loop.snapshot().processorStatus == "disabled" || loop.snapshot().processorStatus == "stopped", true)
        } finally {
            remove(dir, recursive: true)
            @Expect(exists(dir), false)
        }
    }

    @TestCase
    public func s2N1LeaseMutationHardLinkLockFailsClosedAndReclaimsDeadOwner(): Unit {
        let dir = tempDir("gcm-s2-n1-cross-process-lock")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-lock", 801, 202, "127.0.0.1", 19087, 1000, 1000, "running", "")
        let lockPath = path + ".lock"
        var ownerPath = ""
        try {
            @Expect(writeGcmPluginLease(path, lease).ok, true)

            let livePid = getProcessId()
            let liveStartedAt = DateTime.now().toUnixTimeStamp().toMilliseconds()
            let liveSequence: Int64 = 900001
            ownerPath = path + ".lock-owner-${livePid}-${liveStartedAt}-${liveSequence}"
            File.writeTo(Path(ownerPath), "${livePid}:${liveStartedAt}:${liveSequence}".toArray())
            @Expect(link(ownerPath, lockPath), 0)
            let liveStarted = MonoTime.now()
            let blocked = writeGcmPluginLease(path, lease.withHeartbeat(2000))
            @Expect(blocked.ok, false)
            @Expect(blocked.status, "lease_lock_timeout")
            @Expect((MonoTime.now() - liveStarted).toMilliseconds() >= 400, true)
            @Expect((MonoTime.now() - liveStarted).toMilliseconds() < 1000, true)
            @Expect(readGcmPluginLease(path).lease.lastHeartbeatMs, 1000)
            remove(Path(lockPath))
            remove(Path(ownerPath))

            let deadPid: Int64 = 99999999
            let deadStartedAt = liveStartedAt - 1000
            let deadSequence: Int64 = 900002
            ownerPath = path + ".lock-owner-${deadPid}-${deadStartedAt}-${deadSequence}"
            File.writeTo(Path(ownerPath), "${deadPid}:${deadStartedAt}:${deadSequence}".toArray())
            @Expect(link(ownerPath, lockPath), 0)
            let reclaimed = writeGcmPluginLease(path, lease.withHeartbeat(3000))
            @Expect(reclaimed.ok, true)
            @Expect(readGcmPluginLease(path).lease.lastHeartbeatMs, 3000)
            @Expect(exists(Path(lockPath)), false)
            @Expect(exists(Path(ownerPath)), false)

            ownerPath = path + ".lock-owner-malformed"
            File.writeTo(Path(ownerPath), "invalid-owner-token-中文🙂".toArray())
            @Expect(link(ownerPath, lockPath), 0)
            let malformed = markGcmPluginLeaseStopped(path, nowMs: 4000)
            @Expect(malformed.ok, false)
            @Expect(malformed.status, "lease_lock_timeout")
            @Expect(readGcmPluginLease(path).lease.state, "running")
        } finally {
            if (exists(Path(lockPath))) { try { remove(Path(lockPath)) } catch (_: Exception) { () } }
            if (!ownerPath.isEmpty() && exists(Path(ownerPath))) { try { remove(Path(ownerPath)) } catch (_: Exception) { () } }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func s2N1StaleReclaimTokenFenceCannotRemoveReplacementLock(): Unit {
        let dir = tempDir("gcm-s2-n1-stale-token-fence")
        let path = dir.join("lease.json").toString()
        let lockPath = path + ".lock"
        let oldPid: Int64 = 99999991
        let oldStartedAt: Int64 = 1000
        let oldSequence: Int64 = 7001
        let oldToken = "${oldPid}:${oldStartedAt}:${oldSequence}"
        let oldOwnerPath = path + ".lock-owner-${oldPid}-${oldStartedAt}-${oldSequence}"
        let replacementPid = getProcessId()
        let replacementStartedAt: Int64 = DateTime.now().toUnixTimeStamp().toMilliseconds()
        let replacementSequence: Int64 = 7002
        let replacementToken = "${replacementPid}:${replacementStartedAt}:${replacementSequence}"
        let replacementOwnerPath = path + ".lock-owner-${replacementPid}-${replacementStartedAt}-${replacementSequence}"
        let hookRan = AtomicBool(false)
        try {
            let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-token-fence", 901, 202, "127.0.0.1", 0, 1000, 1000, "running", "")
            @Expect(writeGcmPluginLease(path, lease).ok, true)
            File.writeTo(Path(oldOwnerPath), oldToken.toArray())
            @Expect(link(oldOwnerPath, lockPath), 0)
            File.writeTo(Path(replacementOwnerPath), replacementToken.toArray())
            let blocked = writeGcmPluginLeaseWithStaleReclaimHookForTest(
                path,
                lease.withHeartbeat(2000),
                { =>
                    if (!hookRan.load()) {
                        hookRan.store(true)
                        remove(Path(lockPath))
                        @Expect(link(replacementOwnerPath, lockPath), 0)
                    }
                }
            )
            @Expect(hookRan.load(), true)
            @Expect(blocked.ok, false)
            @Expect(blocked.status, "lease_lock_timeout")
            let observedToken = try { String.fromUtf8(File.readFrom(Path(lockPath))).trimAscii() } catch (_: Exception) { "invalid_token_encoding" }
            @Expect(observedToken, replacementToken)
            @Expect(readGcmPluginLease(path).lease.lastHeartbeatMs, 1000)
        } finally {
            for (candidate in [lockPath, oldOwnerPath, replacementOwnerPath]) {
                if (exists(Path(candidate))) { try { remove(Path(candidate)) } catch (_: Exception) { () } }
            }
            try { remove(dir, recursive: true) } catch (_: Exception) { () }
        }
    }

    @TestCase
    public func p6WatchdogOrphanHandlerEmitsFrameAndStopsRuntimesWithoutExit(): Unit {
        // T-P6-U-001, T-P6-P-001
        let dir = tempDir("gcm-p6-orphan-helper")
        let path = dir.join("lease.json").toString()
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "session-helper", 101, 202, "127.0.0.1", 19087, 1000, 3000, "orphan_detected", "parent_lost")
        @Expect(writeGcmPluginLease(path, lease).ok, true)
        let config = defaultConfig()
        config.statePath = dir.join("state.json").toString()
        let port = 19100 + (DateTime.now().toUnixTimeStamp().toNanoseconds() % 1000)
        config.webhook = WebhookReceiverConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: port,
            queueDir: dir.join("queue").toString(),
            endpoints: [WebhookEndpointConfig("main", "/webhooks/gitcode/main", token: "receiver-token")]
        )
        let queue = WebhookQueue(config.webhook.queueDir)
        let runtime = RuntimeContainer(config)
        let state = MonitorState()
        let processor = WebhookProcessorLoopRuntime(config, runtime, state, queue)
        processor.start()
        let listener = WebhookHttpServerRuntime(config, queue)
        @Expect(listener.start().ok, true)
        sleep(Duration.millisecond * 20)
        let sink = GcmMemoryLineSink()
        let writer = GcmPluginStdioWriter(sink)

        let handled = gcmPluginHandleOrphanForTest(
            writer,
            GcmPluginRuntimeInstance(
                runtime,
                state,
                Some<String>(path),
                None<GcmPluginLeaseHeartbeatRuntime>,
                processor,
                listener,
                leaseIdentity: Some<GcmPluginLease>(lease)
            )
        )

        @Expect(handled.orphanHandled, true)
        @Expect(handled.frameEmitted, true)
        @Expect(sink.lines.size, 1)
        @Expect(decodeServiceFrame(sink.lines[0]).frame.capabilityId, "gitcode.monitor.orphan_detected")
        @Expect(processor.snapshot().processorStatus, "stopped")
        @Expect(handled.processorStopped, true)
        @Expect(handled.listenerStopped, true)
        @Expect(listener.snapshot().serveWorkerDone, true)
        @Expect(listener.snapshot().stopBounded, true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }
}


@When[os == "macOS" || os == "Linux"]
@Test
public class GcmPluginLeaseAtomicPublicationTests {
    @TestCase
    public func f11LeaseU1MissingSourcePreservesPublishedBytes(): Unit {
        let dir = Directory.createTemp(Path("/tmp"))
        let target = dir.join("lease.json")
        let missing = dir.join("missing-source")
        let original: Array<UInt8> = [0xe4, 0xb8, 0xad, 0xe6, 0x96, 0x87, 0xf0, 0x9f, 0x99, 0x82, 0x00, 0xff]
        var formal = false; var saved = false; var failed = false
        var firstError = None<Exception>
        try {
            File.writeTo(dir.join("f11-lease.owner"), "gcm-f11-lease-v1\ntestPid:${getProcessId()}\ncase:U1\n".toArray())
            println("F11-LEASE fixture=${dir.fileName};case=U1")
            File.writeTo(target, original)
            try { gcmPluginLeasePublishFileAtomic(missing, target) }
            catch (_: Exception) { failed = true }
            @Assert(failed, true)
            @Assert(exists(target), true)
            let observed = File.readFrom(target)
            @Assert(observed.size, original.size)
            for (index in 0..original.size) { @Assert(observed[index], original[index]) }
            @Assert(exists(missing), false)
            formal = true
        } catch (error: Exception) { firstError = Some(error) }
        finally {
            try {
                File.writeTo(dir.join("before-cleanup.json"),
                    "{\"formal\":${formal},\"beforeCleanup\":true,\"renameFailed\":${failed},\"targetPresent\":${exists(target)},\"sourcePresent\":${exists(missing)}}".toArray())
                saved = true
            } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
            if (formal && saved && firstError.isNone()) {
                try { remove(dir, recursive: true) } catch (error: Exception) { firstError = Some(error) }
            }
        }
        if (let Some(error) <- firstError) { throw error }
    }


    @TestCase
    public func f11LeaseP1ConcurrentPublicAndCasPublicationNeverDisappears(): Unit {
        let dir = Directory.createTemp(Path("/tmp")); let path = dir.join("lease.json").toString()
        var session = "租约🙂"
        for (_ in 0..256) { session += "中文🙂" }
        let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, session, getProcessId(), 202, "127.0.0.1", 0, 1000, 1000, "running", "")
        let released = AtomicBool(false); let settled = AtomicBool(false); let invalid = AtomicBool(false)
        let samples = AtomicInt64(0)
        var reader = None<Future<Unit>>; var joined = false
        var formal = false; var saved = false; var firstError = None<Exception>
        try {
            File.writeTo(dir.join("f11-lease.owner"), "gcm-f11-lease-v1\ntestPid:${getProcessId()}\ncase:P1\n".toArray())
            println("F11-LEASE fixture=${dir.fileName};case=P1")
            @Assert(writeGcmPluginLease(path, lease).ok, true)
            let deadline = MonoTime.now() + Duration.second * 5
            let reading = spawn {
                try {
                    while (!released.load()) {
                        let loaded = readGcmPluginLease(path)
                        if (!loaded.ok || loaded.lease.sessionId != lease.sessionId || loaded.lease.pid != lease.pid ||
                            loaded.lease.parentPid != lease.parentPid || loaded.lease.startedAtMs != 1000 ||
                            loaded.lease.state != "running" || loaded.lease.lastHeartbeatMs < 1000 || loaded.lease.lastHeartbeatMs > 2063) {
                            invalid.store(true)
                        }
                        samples.fetchAdd(1)
                    }
                } catch (_: Exception) { invalid.store(true) }
                finally { settled.store(true) }
            }
            reader = Some(reading)
            while (samples.load() == 0 && MonoTime.now() < deadline) { sleep(Duration.millisecond) }
            @Assert(samples.load() > 0, true)
            for (round in 0..64) {
                @Assert(MonoTime.now() < deadline, true)
                @Assert(writeGcmPluginLease(path, lease.withHeartbeat(1000 + round)).ok, true)
                @Assert(writeGcmPluginLeaseHeartbeatIfIdentityMatches(path, lease, 2000 + round).ok, true)
            }
            released.store(true)
            let remaining = deadline - MonoTime.now()
            @Assert(remaining > Duration.Zero, true)
            reading.get(remaining); joined = true
            @Assert(settled.load(), true)
            @Assert(invalid.load(), false)
            @Assert(samples.load() > 0, true)
            @Assert(readGcmPluginLease(path).lease.lastHeartbeatMs, 2063)
            formal = true
        } catch (error: Exception) { firstError = Some(error) }
        finally {
            let cleanupDeadline = MonoTime.now() + Duration.second * 2
            try {
                File.writeTo(dir.join("before-fallback.json"),
                    "{\"formal\":${formal},\"beforeFallback\":true,\"samples\":${samples.load()},\"invalidSnapshot\":${invalid.load()},\"readerJoined\":${joined},\"readerSettled\":${settled.load()}}".toArray())
                saved = true
            } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
            finally {
                released.store(true)
                if (let Some(reading) <- reader) {
                    if (!joined) {
                        try {
                            let remaining = cleanupDeadline - MonoTime.now()
                            if (remaining <= Duration.Zero) { throw Exception("f11_lease_reader_cleanup_pending") }
                            reading.get(remaining); joined = true
                        } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
                    }
                }
            }
            if ((!joined || !settled.load() || MonoTime.now() > cleanupDeadline) && firstError.isNone()) {
                firstError = Some(Exception("f11_lease_reader_cleanup_pending"))
            }
            if (formal && saved && joined && settled.load() && firstError.isNone()) {
                try { remove(dir, recursive: true) } catch (error: Exception) { firstError = Some(error) }
            }
        }
        if (let Some(error) <- firstError) { throw error }
    }

    @TestCase
    public func f11LeaseN1Utf8MalformedAndIdentityFenceStayStrict(): Unit {
        let dir = Directory.createTemp(Path("/tmp")); let target = dir.join("lease.json"); let path = target.toString()
        var formal = false; var saved = false; var firstError = None<Exception>
        try {
            File.writeTo(dir.join("f11-lease.owner"), "gcm-f11-lease-v1\ntestPid:${getProcessId()}\ncase:N1\n".toArray())
            println("F11-LEASE fixture=${dir.fileName};case=N1")
            let invalidBytes: Array<UInt8> = [0xff, 0xfe, 0x00]
            File.writeTo(target, invalidBytes)
            let invalid = readGcmPluginLease(path)
            @Assert(invalid.ok, false); @Assert(invalid.status, "lease_read_failed")
            File.writeTo(target, "{malformed中文🙂".toArray())
            let malformed = readGcmPluginLease(path)
            @Assert(malformed.ok, false); @Assert(malformed.status, "lease_read_failed")
            var session = "租约🙂"
            for (_ in 0..256) { session += "中文🙂" }
            let lease = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, session, getProcessId(), 202, "127.0.0.1", 0, 1000, 1000, "running", "")
            @Assert(writeGcmPluginLease(path, lease).ok, true)
            let loaded = readGcmPluginLease(path)
            @Assert(loaded.ok, true); @Assert(loaded.lease.sessionId, session)
            let original = File.readFrom(target)
            let wrong = GcmPluginLease(GCM_SERVICE_PLUGIN_ID, "wrong-generation", getProcessId(), 202, "127.0.0.1", 0, 1000, 1000, "running", "")
            let rejected = writeGcmPluginLeaseHeartbeatIfIdentityMatches(path, wrong, 2000)
            @Assert(rejected.ok, false); @Assert(rejected.status, "lease_identity_mismatch")
            let observed = File.readFrom(target)
            @Assert(observed.size, original.size)
            for (index in 0..original.size) { @Assert(observed[index], original[index]) }
            formal = true
        } catch (error: Exception) { firstError = Some(error) }
        finally {
            try {
                File.writeTo(dir.join("before-cleanup.json"), "{\"formal\":${formal},\"beforeCleanup\":true}".toArray())
                saved = true
            } catch (error: Exception) { if (firstError.isNone()) { firstError = Some(error) } }
            if (formal && saved && firstError.isNone()) {
                try { remove(dir, recursive: true) } catch (error: Exception) { firstError = Some(error) }
            }
        }
        if (let Some(error) <- firstError) { throw error }
    }
}
