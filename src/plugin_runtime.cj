package gitcodemonitor

import std.collection.*
import std.env.{getProcessId, getStdOut, getVariable}
import std.fs.{File, OpenMode, Path, exists}
import std.io.StringReader
import std.sync.*
import std.time.*
import stdx.encoding.json.{JsonObject, JsonValue}

public class ServiceInitializeRequest {
    public let protocolVersion: String
    public let configRef: String
    public let hostApis: Array<String>

    public init(protocolVersion: String, configRef!: String = "", hostApis!: Array<String> = []) {
        this.protocolVersion = protocolVersion.trimAscii()
        this.configRef = configRef.trimAscii()
        this.hostApis = hostApis
    }
}

public class GcmRuntimeBuildInfo {
    public let pid: Int64
    public let cwd: String
    public let binaryPath: String
    public let version: String
    public let buildTime: String
    public let gitCommit: String

    public init(
        pid: Int64,
        cwd!: String = "unavailable",
        binaryPath!: String = "unavailable",
        version!: String = "0.1.0",
        buildTime!: String = "unavailable",
        gitCommit!: String = "unavailable"
    ) {
        this.pid = pid
        this.cwd = cwd.trimAscii()
        this.binaryPath = binaryPath.trimAscii()
        this.version = version.trimAscii()
        this.buildTime = buildTime.trimAscii()
        this.gitCommit = gitCommit.trimAscii()
    }
}

public class ServiceInitializeResult {
    public let ok: Bool
    public let status: String
    public let serviceId: String
    public let protocolVersion: String
    public let capabilities: ArrayList<ServiceCapabilityRecord>
    public let diagnostic: String
    public let webhookReceiver: WebhookReceiverRuntimeStatus
    public let runtimeBuild: GcmRuntimeBuildInfo

    public init(
        ok: Bool,
        status: String,
        serviceId!: String = GCM_SERVICE_PLUGIN_ID,
        protocolVersion!: String = GCM_SERVICE_PROTOCOL_VERSION,
        capabilities!: ArrayList<ServiceCapabilityRecord> = ArrayList<ServiceCapabilityRecord>(),
        diagnostic!: String = "",
        webhookReceiver!: WebhookReceiverRuntimeStatus = WebhookReceiverRuntimeStatus("unknown"),
        runtimeBuild!: GcmRuntimeBuildInfo = buildGcmRuntimeBuildInfo()
    ) {
        this.ok = ok
        this.status = status
        this.serviceId = serviceId
        this.protocolVersion = protocolVersion
        this.capabilities = capabilities
        this.diagnostic = diagnostic
        this.webhookReceiver = webhookReceiver
        this.runtimeBuild = runtimeBuild
    }
}

public class GcmConfigResolution {
    public let ok: Bool
    public let configPath: String
    public let status: String
    public init(ok: Bool, configPath!: String = "", status!: String = "ok") {
        this.ok = ok
        this.configPath = configPath.trimAscii()
        this.status = status
    }
}

public class GcmRuntimeConfigResult {
    public let ok: Bool
    public let status: String
    public let config: MonitorConfig
    public let diagnostic: String
    public init(ok: Bool, status: String, config!: MonitorConfig = defaultConfig(), diagnostic!: String = "") {
        this.ok = ok
        this.status = status
        this.config = config
        this.diagnostic = diagnostic
    }
}

public class SecretStateSummary {
    public let gitCodeAuth: String
    public let mcpAuth: String
    public init(gitCodeAuth: String, mcpAuth: String) {
        this.gitCodeAuth = gitCodeAuth
        this.mcpAuth = mcpAuth
    }
}

public class GcmPluginContext {
    public let config: MonitorConfig
    public let state: MonitorState
    public let host: MetisHostClient
    public var initialized: Bool

    public init(config: MonitorConfig, state!: MonitorState = MonitorState(), host!: MetisHostClient = MetisHostClient()) {
        this.config = config
        this.state = state
        this.host = host
        this.initialized = true
    }
}

public class GcmRuntime {
    public let config: MonitorConfig
    public let state: MonitorState
    public let writer: GitCodeWritebackWriter
    public let maintainerContextStore: GcmMaintainerContextStore
    public let maintainerEmailLookupCache: MaintainerEmailLookupCache
    public let emailSender: MaintainerEmailSender
    public let gitCode: ?GitCodeHttpTransport
    public init(
        config: MonitorConfig,
        state!: MonitorState = MonitorState(),
        writer!: GitCodeWritebackWriter = FakeCommentWriter(),
        maintainerContextStore!: GcmMaintainerContextStore = GcmMaintainerContextStore(),
        maintainerEmailLookupCache!: MaintainerEmailLookupCache = MaintainerEmailLookupCache(),
        emailSender!: MaintainerEmailSender = NoopMaintainerEmailSender(),
        gitCode!: ?GitCodeHttpTransport = None<GitCodeHttpTransport>
    ) {
        this.config = config
        this.state = state
        this.writer = writer
        this.maintainerContextStore = maintainerContextStore
        this.maintainerEmailLookupCache = maintainerEmailLookupCache
        this.emailSender = emailSender
        this.gitCode = gitCode
    }
}

public class GcmStatusResult {
    public let ok: Bool
    public let status: String
    public let summary: String
    public init(ok: Bool, status: String, summary!: String = "") {
        this.ok = ok
        this.status = status
        this.summary = summary
    }
}

public class GcmScanOnceResult {
    public let ok: Bool
    public let status: String
    public let accepted: Int64
    public let ignored: Int64
    public let emitted: Int64
    public init(ok: Bool, status: String, accepted!: Int64 = 0, ignored!: Int64 = 0, emitted!: Int64 = 0) {
        this.ok = ok
        this.status = status
        this.accepted = accepted
        this.ignored = ignored
        this.emitted = emitted
    }
}

public class GcmPluginFrameHandleResult {
    public let ok: Bool
    public let frame: ServiceFrame
    public let shouldStop: Bool
    public let asyncJobId: String
    public init(ok: Bool, frame!: ServiceFrame = ServiceFrame("", "", ""), shouldStop!: Bool = false, asyncJobId!: String = "") {
        this.ok = ok
        this.frame = frame
        this.shouldStop = shouldStop
        this.asyncJobId = asyncJobId
    }
}

public interface GcmPluginLineSink {
    func writeln(line: String): Unit
    func flush(): Unit
}

public class GcmStdoutLineSink <: GcmPluginLineSink {
    private let stdout = getStdOut()

    public init() {}

    public func writeln(line: String): Unit {
        stdout.writeln(line)
    }

    public func flush(): Unit {
        stdout.flush()
    }
}

public class GcmMemoryLineSink <: GcmPluginLineSink {
    public let lines = ArrayList<String>()
    private let lock = Mutex()

    public init() {}

    public func writeln(line: String): Unit {
        synchronized(this.lock) { lines.add(line) }
    }

    public func flush(): Unit {}

    public func snapshot(): Array<String> {
        synchronized(this.lock) { lines.toArray() }
    }
}

public class GcmPluginStdioWriter {
    private let sink: GcmPluginLineSink
    private let lock = Mutex()
    private let senderLock = Mutex()
    private var hostSender: ?GcmHostEventSender = None<GcmHostEventSender>

    public func ensureHostSender(queue: WebhookQueue, config: WebhookProcessorConfig, clock!: ?() -> Int64 = None<() -> Int64>): GcmHostEventSender {
        synchronized(this.senderLock) {
            match (this.hostSender) {
                case Some(value) =>
                    if (value.queue.queueDir != queue.queueDir) { throw Exception("host_sender_queue_mismatch") }
                    value
                case None =>
                    let sender = GcmHostEventSender(queue, this, config: config, clock: clock)
                    this.hostSender = Some<GcmHostEventSender>(sender)
                    sender
            }
        }
    }

    public func sharedHostSender(): ?GcmHostEventSender { synchronized(this.senderLock) { this.hostSender } }

    public init(sink: GcmPluginLineSink) {
        this.sink = sink
    }

    public func writeFrame(frame: ServiceFrame): Unit {
        synchronized(lock) {
            sink.writeln(encodeServiceFrame(frame).trimAscii())
            sink.flush()
        }
    }
}

public class PluginPayloadParseResult {
    public let ok: Bool
    public let status: String
    public let payloadObject: JsonObject
    public let diagnostic: String

    public init(ok: Bool, status: String, payloadObject!: JsonObject = JsonObject(), diagnostic!: String = "") {
        this.ok = ok
        this.status = status
        this.payloadObject = payloadObject
        this.diagnostic = diagnostic
    }
}

public class PluginPayloadBoolResult {
    public let ok: Bool
    public let status: String
    public let value: Bool
    public let diagnostic: String

    public init(ok: Bool, status: String, value!: Bool = false, diagnostic!: String = "") {
        this.ok = ok
        this.status = status
        this.value = value
        this.diagnostic = diagnostic
    }
}

public class PluginPayloadStringResult {
    public let ok: Bool
    public let status: String
    public let value: String
    public let diagnostic: String

    public init(ok: Bool, status: String, value!: String = "", diagnostic!: String = "") {
        this.ok = ok
        this.status = status
        this.value = value
        this.diagnostic = diagnostic
    }
}

public class GitCodeIgnoredEvent {
    public let event: GitCodeEvent
    public let reason: String
    public init(event: GitCodeEvent, reason: String) {
        this.event = event
        this.reason = reason
    }
}

public class GcmAuditRecord {
    public let eventId: String
    public let status: String
    public let reason: String
    public init(eventId: String, status: String, reason!: String = "") {
        this.eventId = eventId
        this.status = status
        this.reason = reason
    }
}

public class HostEmitResult {
    public let ok: Bool
    public let status: String
    public let frame: ServiceFrame
    public init(ok: Bool, status: String, frame!: ServiceFrame = ServiceFrame("", "", "")) {
        this.ok = ok
        this.status = status
        this.frame = frame
    }
}

public class HostAuditResult {
    public let ok: Bool
    public let status: String
    public init(ok: Bool, status: String) {
        this.ok = ok
        this.status = status
    }
}

public class MetisHostClient {
    public let emitted = ArrayList<ServiceFrame>()
    public let audits = ArrayList<String>()
    public init() {}
    public func emit(frame: ServiceFrame): HostEmitResult {
        emitted.add(frame)
        HostEmitResult(true, "emitted", frame: frame)
    }
    public func audit(line: String): HostAuditResult {
        audits.add(redactServicePayload(line).text)
        HostAuditResult(true, "appended")
    }
}

public class GcmWritebackRequest {
    public let eventId: String
    public let repo: String
    public let kind: String
    public let number: String
    public let url: String
    public let draft: String
    public let safety: String
    public let needsHumanReview: Bool
    public let duplicate: Bool
    public let parseStatus: String
    public let teamLeaderMentions: Array<String>
    public let codeownerMentions: Array<String>
    public let teamLeaderEmails: Array<String>
    public let codeownerEmails: Array<String>
    public let contextSource: String

    public init(
        eventId: String,
        repo: String,
        kind: String,
        number: String,
        url: String,
        draft: String,
        safety!: String = "approved",
        needsHumanReview!: Bool = false,
        duplicate!: Bool = false,
        parseStatus!: String = "ok",
        teamLeaderMentions!: Array<String> = [],
        codeownerMentions!: Array<String> = [],
        teamLeaderEmails!: Array<String> = [],
        codeownerEmails!: Array<String> = [],
        contextSource!: String = "unavailable"
    ) {
        this.eventId = eventId.trimAscii()
        this.repo = repo.trimAscii()
        this.kind = kind.trimAscii()
        this.number = number.trimAscii()
        this.url = url.trimAscii()
        this.draft = draft
        this.safety = safety.trimAscii()
        this.needsHumanReview = needsHumanReview
        this.duplicate = duplicate
        this.parseStatus = parseStatus.trimAscii()
        this.teamLeaderMentions = sanitizeMentionList(teamLeaderMentions)
        this.codeownerMentions = sanitizeMentionList(codeownerMentions)
        this.teamLeaderEmails = normalizeMaintainerEmails(teamLeaderEmails)
        this.codeownerEmails = normalizeMaintainerEmails(codeownerEmails)
        this.contextSource = contextSource.trimAscii()
    }
}

public class GcmWritebackDecision {
    public let allowed: Bool
    public let reason: String
    public init(allowed: Bool, reason: String) {
        this.allowed = allowed
        this.reason = reason
    }
}

public class GcmWritebackApplyResult {
    public let ok: Bool
    public let decision: GcmWritebackDecision
    public let writerCalled: Bool
    public let replyUrl: String
    public let maintainerMentionAppended: Bool
    public let teamLeaderCount: Int64
    public let codeownerCount: Int64
    public let posted: Bool
    public let retryable: Bool
    public let contextSource: String
    public let emailNotificationStatus: String
    public let emailSentCount: Int64
    public let emailFailedCount: Int64
    public let emailRetryable: Bool
    public init(
        ok: Bool,
        decision: GcmWritebackDecision,
        writerCalled!: Bool = false,
        replyUrl!: String = "",
        maintainerMentionAppended!: Bool = false,
        teamLeaderCount!: Int64 = 0,
        codeownerCount!: Int64 = 0,
        posted!: Bool = false,
        retryable!: Bool = false,
        contextSource!: String = "unavailable",
        emailNotificationStatus!: String = "email_disabled",
        emailSentCount!: Int64 = 0,
        emailFailedCount!: Int64 = 0,
        emailRetryable!: Bool = false
    ) {
        this.ok = ok
        this.decision = decision
        this.writerCalled = writerCalled
        this.replyUrl = replyUrl
        this.maintainerMentionAppended = maintainerMentionAppended
        this.teamLeaderCount = teamLeaderCount
        this.codeownerCount = codeownerCount
        this.posted = posted
        this.retryable = retryable
        this.contextSource = contextSource
        this.emailNotificationStatus = emailNotificationStatus
        this.emailSentCount = emailSentCount
        this.emailFailedCount = emailFailedCount
        this.emailRetryable = emailRetryable
    }
}

public class GitCodeCommentWriteRequest {
    public let repo: String
    public let kind: String
    public let number: String
    public let body: String
    public let credentialScope: String
    public init(repo: String, kind: String, number: String, body: String, credentialScope!: String = "gcm-internal") {
        this.repo = repo
        this.kind = kind
        this.number = number
        this.body = body
        this.credentialScope = credentialScope
    }
}

public class GcmWritebackAudit {
    public let eventId: String
    public let decision: String
    public let bodyHash: String
    public let replyUrl: String
    public init(eventId: String, decision: String, bodyHash: String, replyUrl!: String = "") {
        this.eventId = eventId
        this.decision = decision
        this.bodyHash = bodyHash
        this.replyUrl = replyUrl
    }
}

public class GcmConfigValidationResult {
    public let ok: Bool
    public let diagnostics: Array<String>
    public init(ok: Bool, diagnostics!: Array<String> = []) {
        this.ok = ok
        this.diagnostics = diagnostics
    }
}

public class GcmConfigSummary {
    public let text: String
    public init(text: String) {
        this.text = text
    }
}

public class ConfigConflict {
    public let field: String
    public let reason: String
    public init(field: String, reason: String) {
        this.field = field
        this.reason = reason
    }
}

public class GcmMcpClientMode {
    public let mode: String
    public let endpointPresent: Bool
    public init(mode: String, endpointPresent!: Bool = false) {
        this.mode = mode
        this.endpointPresent = endpointPresent
    }
}

private func gcmPluginStdinPath(): String {
    getVariable("METIS_SERVICE_PLUGIN_STDIN_PATH") ?? "/dev/stdin"
}

private func readGcmPluginStdioLine(reader: StringReader<File>): (String, String) {
    try {
        match (reader.readln()) {
            case Some(line) => ("ok", line)
            case None => ("eof", "")
        }
    } catch (_: Exception) {
        ("invalid_response_encoding", "")
    }
}

public class GcmPluginShutdownResult {
    public let ok: Bool
    public let status: String
    public let reason: String
    public let listenerStatus: String
    public let portReleased: Bool
    public let processorStatus: String
    public let heartbeatStatus: String
    public let stateStatus: String
    public let leaseStatus: String
    public let durationMs: Int64

    public init(
        ok: Bool,
        status: String,
        reason: String,
        listenerStatus: String,
        portReleased: Bool,
        processorStatus: String,
        heartbeatStatus: String,
        stateStatus: String,
        leaseStatus: String,
        durationMs: Int64
    ) {
        this.ok = ok
        this.status = status.trimAscii()
        this.reason = redactServicePayload(reason.trimAscii()).text
        this.listenerStatus = listenerStatus.trimAscii()
        this.portReleased = portReleased
        this.processorStatus = processorStatus.trimAscii()
        this.heartbeatStatus = heartbeatStatus.trimAscii()
        this.stateStatus = stateStatus.trimAscii()
        this.leaseStatus = leaseStatus.trimAscii()
        this.durationMs = durationMs
    }
}

private class GcmPluginShutdownDeadline {
    private let deadline: MonoTime
    public init(timeoutMs: Int64) {
        this.deadline = MonoTime.now() + Duration.millisecond * max(0, timeoutMs)
    }
    public func remainingMs(): Int64 {
        let remaining = (this.deadline - MonoTime.now()).toMilliseconds()
        if (remaining > 0) { remaining } else { 0 }
    }
}

private class GcmShutdownAsyncStep {
    private let action: () -> (Bool, String)
    private let lock = Mutex()
    private let settledCondition: Condition
    private var started: Bool = false
    private var settled: Bool = false
    private var ok: Bool = false
    private var status: String = "not_started"
    private var worker: ?Future<Unit> = None<Future<Unit>>

    public init(action: () -> (Bool, String)) {
        this.action = action
        synchronized(this.lock) {
            this.settledCondition = this.lock.condition()
        }
    }

    public func start(): Unit {
        let shouldStart = synchronized(this.lock) {
            if (this.started) { false } else {
                this.started = true
                true
            }
        }
        if (!shouldStart) { return }
        let future = spawn {
            let result = try {
                this.action()
            } catch (e: Exception) {
                (false, "step_failed_${redactServicePayload(e.message).rawHash}")
            }
            synchronized(this.lock) {
                this.ok = result[0]
                this.status = result[1].trimAscii()
                this.settled = true
                this.settledCondition.notifyAll()
            }
        }
        synchronized(this.lock) {
            this.worker = Some<Future<Unit>>(future)
        }
    }

    public func wait(timeoutMs: Int64): (Bool, Bool, String) {
        synchronized(this.lock) {
            if (!this.settled && timeoutMs > 0) {
                let _ = this.settledCondition.waitUntil({ => this.settled }, timeout: Duration.millisecond * timeoutMs)
            }
            (this.settled, this.ok, this.status)
        }
    }
}

private class GcmPluginShutdownCoordinator {
    private let lock = Mutex()
    private let settled: Condition
    private var running: Bool = false
    private var epoch: Int64 = 0
    private var completedEpoch: Int64 = 0
    private var lastResult: ?GcmPluginShutdownResult = None<GcmPluginShutdownResult>
    private var terminalResult: ?GcmPluginShutdownResult = None<GcmPluginShutdownResult>
    private var stateStep: ?GcmShutdownAsyncStep = None<GcmShutdownAsyncStep>
    private var leaseStep: ?GcmShutdownAsyncStep = None<GcmShutdownAsyncStep>

    public init() {
        synchronized(this.lock) {
            this.settled = this.lock.condition()
        }
    }

    public func begin(timeoutMs: Int64): (Bool, Int64, ?GcmPluginShutdownResult) {
        synchronized(this.lock) {
            match (this.terminalResult) {
                case Some(result) => return (false, this.epoch, Some<GcmPluginShutdownResult>(result))
                case None => ()
            }
            if (!this.running) {
                this.running = true
                this.epoch++
                return (true, this.epoch, None<GcmPluginShutdownResult>)
            }
            let observed = this.epoch
            let _ = this.settled.waitUntil(
                { => this.completedEpoch >= observed },
                timeout: Duration.millisecond * max(0, timeoutMs)
            )
            if (this.completedEpoch >= observed) {
                return (false, observed, this.lastResult)
            }
            (false, observed, None<GcmPluginShutdownResult>)
        }
    }

    public func finish(epoch: Int64, result: GcmPluginShutdownResult): Unit {
        synchronized(this.lock) {
            if (this.running && this.epoch == epoch) {
                this.running = false
                this.completedEpoch = epoch
                this.lastResult = Some<GcmPluginShutdownResult>(result)
                if (result.ok) {
                    this.terminalResult = Some<GcmPluginShutdownResult>(result)
                }
                this.settled.notifyAll()
            }
        }
    }

    public func runStateStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        let step = synchronized(this.lock) {
            match (this.stateStep) {
                case Some(existing) => existing
                case None =>
                    let created = GcmShutdownAsyncStep(action)
                    this.stateStep = Some<GcmShutdownAsyncStep>(created)
                    created
            }
        }
        step.start()
        let result = step.wait(timeoutMs)
        if (result[0] && !result[1]) {
            synchronized(this.lock) {
                this.stateStep = None<GcmShutdownAsyncStep>
            }
        }
        result
    }

    public func runLeaseStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        let step = synchronized(this.lock) {
            match (this.leaseStep) {
                case Some(existing) => existing
                case None =>
                    let created = GcmShutdownAsyncStep(action)
                    this.leaseStep = Some<GcmShutdownAsyncStep>(created)
                    created
            }
        }
        step.start()
        let result = step.wait(timeoutMs)
        if (result[0] && !result[1]) {
            synchronized(this.lock) {
                this.leaseStep = None<GcmShutdownAsyncStep>
            }
        }
        result
    }
}

private class GcmPluginRuntimeLifecycle {
    private let shutdown = GcmPluginShutdownCoordinator()

    func beginShutdown(timeoutMs: Int64): (Bool, Int64, ?GcmPluginShutdownResult) {
        this.shutdown.begin(timeoutMs)
    }

    func finishShutdown(epoch: Int64, result: GcmPluginShutdownResult): Unit {
        this.shutdown.finish(epoch, result)
    }

    func runStateStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        this.shutdown.runStateStep(action, timeoutMs)
    }

    func runLeaseStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        this.shutdown.runLeaseStep(action, timeoutMs)
    }
}

private class GcmPluginStateSaveFence {
    private let epochLock = Mutex()
    private let mutationLock = Mutex()
    private var currentEpoch: Int64 = 0

    public func claim(): Int64 {
        synchronized(this.epochLock) {
            this.currentEpoch++
            this.currentEpoch
        }
    }

    public func saveIfCurrent(epoch: Int64, action: () -> (Bool, String)): (Bool, String) {
        synchronized(this.mutationLock) {
            let current = synchronized(this.epochLock) { this.currentEpoch == epoch }
            if (!current) { return (false, "state_instance_superseded") }
            action()
        }
    }
}

private let gcmPluginStateSaveFenceRegistryLock = Mutex()
private let gcmPluginStateSaveFences = HashMap<String, GcmPluginStateSaveFence>()

private func claimGcmPluginStateSaveFence(path: String): (GcmPluginStateSaveFence, Int64) {
    let normalized = path.trimAscii()
    let fence = synchronized(gcmPluginStateSaveFenceRegistryLock) {
        match (gcmPluginStateSaveFences.get(normalized)) {
            case Some(existing) => existing
            case None =>
                let created = GcmPluginStateSaveFence()
                gcmPluginStateSaveFences[normalized] = created
                created
        }
    }
    (fence, fence.claim())
}

class GcmPluginRuntimeInstance {
    public let runtime: RuntimeContainer
    public let state: MonitorState
    public let leasePath: ?String
    public let leaseIdentity: ?GcmPluginLease
    public let heartbeat: ?GcmPluginLeaseHeartbeatRuntime
    public let processorLoop: WebhookProcessorLoopRuntime
    public let listener: WebhookHttpServerRuntime
    private let lifecycle = GcmPluginRuntimeLifecycle()
    private let stateSaveFence: GcmPluginStateSaveFence
    private let stateSaveEpoch: Int64
    private let beforeStateSaveFenceForTest: ?() -> Unit
    private let insideStateSaveMutationForTest: ?() -> Unit

    public init(
        runtime: RuntimeContainer,
        state: MonitorState,
        leasePath: ?String,
        heartbeat: ?GcmPluginLeaseHeartbeatRuntime,
        processorLoop: WebhookProcessorLoopRuntime,
        listener: WebhookHttpServerRuntime,
        leaseIdentity!: ?GcmPluginLease = None<GcmPluginLease>,
        beforeStateSaveFenceForTest!: ?() -> Unit = None<() -> Unit>,
        insideStateSaveMutationForTest!: ?() -> Unit = None<() -> Unit>
    ) {
        this.runtime = runtime
        this.state = state
        this.leasePath = leasePath
        this.heartbeat = heartbeat
        this.processorLoop = processorLoop
        this.listener = listener
        let stateSaveClaim = claimGcmPluginStateSaveFence(runtime.config.statePath)
        this.stateSaveFence = stateSaveClaim[0]
        this.stateSaveEpoch = stateSaveClaim[1]
        this.beforeStateSaveFenceForTest = beforeStateSaveFenceForTest
        this.insideStateSaveMutationForTest = insideStateSaveMutationForTest
        this.leaseIdentity = match (leaseIdentity) {
            case Some(value) => Some<GcmPluginLease>(value)
            case None => match (heartbeat) {
                case Some(value) => Some<GcmPluginLease>(value.leaseIdentity())
                case None => None<GcmPluginLease>
            }
        }
    }

    public func beginShutdown(timeoutMs: Int64): (Bool, Int64, ?GcmPluginShutdownResult) {
        this.lifecycle.beginShutdown(timeoutMs)
    }

    public func finishShutdown(epoch: Int64, result: GcmPluginShutdownResult): Unit {
        this.lifecycle.finishShutdown(epoch, result)
    }

    public func runStateStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        this.lifecycle.runStateStep(action, timeoutMs)
    }

    public func runLeaseStep(action: () -> (Bool, String), timeoutMs: Int64): (Bool, Bool, String) {
        this.lifecycle.runLeaseStep(action, timeoutMs)
    }

    public func saveStateForShutdown(): (Bool, String) {
        this.beforeStateSaveFenceForTest?()
        this.stateSaveFence.saveIfCurrent(this.stateSaveEpoch, { =>
            this.insideStateSaveMutationForTest?()
            let saved = this.runtime.store.save(this.state)
            (saved, if (saved) { "saved" } else { "state_flush_failed" })
        })
    }
}

func shutdownGcmPluginRuntime(
    instance: GcmPluginRuntimeInstance,
    reason!: String = "shutdown",
    timeoutMs!: Int64 = 2500
): GcmPluginShutdownResult {
    let started = MonoTime.now()
    let claim = instance.beginShutdown(timeoutMs)
    if (!claim[0]) {
        return match (claim[2]) {
            case Some(result) => result
            case None => GcmPluginShutdownResult(
                false,
                "cleanup_pending",
                reason,
                "shutdown_in_progress",
                false,
                "shutdown_in_progress",
                "shutdown_in_progress",
                "shutdown_in_progress",
                "shutdown_in_progress",
                (MonoTime.now() - started).toMilliseconds()
            )
        }
    }
    try {
        let deadline = GcmPluginShutdownDeadline(timeoutMs)
        appendGcmRuntimeDiagnostic("plugin_shutdown", detail: "reason=${reason.trimAscii()}")
        let listenerBudget = min(500, deadline.remainingMs())
        let listenerResult = instance.listener.stop(timeoutMs: listenerBudget)
        appendGcmRuntimeDiagnostic("plugin_shutdown_listener_done", detail: "status=${listenerResult.status} serverClosed=${listenerResult.serverClosed} workerSettled=${listenerResult.workerSettled}")

        let heartbeatResult = match (instance.heartbeat) {
            case Some(value) => value.stop(timeoutMs: deadline.remainingMs())
            case None => GcmPluginLeaseHeartbeatStopResult(true, "not_started", true)
        }
        appendGcmRuntimeDiagnostic("plugin_shutdown_heartbeat_done", detail: "status=${heartbeatResult.status} workerSettled=${heartbeatResult.workerSettled}")

        let processorResult = instance.processorLoop.stop(timeoutMs: deadline.remainingMs())
        appendGcmRuntimeDiagnostic("plugin_shutdown_processor_done", detail: "status=${processorResult.status} workerSettled=${processorResult.workerSettled}")

        let cleanupReady = listenerResult.ok && heartbeatResult.workerSettled && processorResult.ok && processorResult.workerSettled
        let stateRemaining = deadline.remainingMs()
        let stateResult = if (!cleanupReady) {
            (false, false, "cleanup_pending")
        } else if (stateRemaining <= 0) {
            (false, false, "shutdown_deadline_exhausted")
        } else {
            instance.runStateStep(
                { => instance.saveStateForShutdown() },
                max(1, stateRemaining / 2)
            )
        }
        let stateSaved = stateResult[0] && stateResult[1]
        let stateStatus = if (stateResult[0]) {
            stateResult[2]
        } else if (stateResult[2] == "cleanup_pending" || stateResult[2] == "shutdown_deadline_exhausted") {
            stateResult[2]
        } else {
            "state_flush_timeout"
        }
        let leaseResult = match ((instance.leasePath, instance.leaseIdentity)) {
            case (Some(path), Some(identity)) =>
                if (!cleanupReady || !stateSaved) {
                    GcmPluginLeaseIoResult(false, "cleanup_pending")
                } else if (deadline.remainingMs() <= 0) {
                    GcmPluginLeaseIoResult(false, "shutdown_deadline_exhausted")
                } else {
                    let stepped = instance.runLeaseStep(
                        { =>
                            let written = markGcmPluginLeaseStoppedIfIdentityMatches(
                                path,
                                identity,
                                nowMs: DateTime.now().toUnixTimeStamp().toMilliseconds()
                            )
                            (written.ok, written.status)
                        },
                        deadline.remainingMs()
                    )
                    if (!stepped[0]) {
                        GcmPluginLeaseIoResult(false, "lease_stop_timeout")
                    } else {
                        GcmPluginLeaseIoResult(stepped[1], stepped[2])
                    }
                }
            case (Some(_), None) => GcmPluginLeaseIoResult(false, "missing_lease_identity")
            case (None, _) => GcmPluginLeaseIoResult(true, "not_configured")
        }
        let ok = listenerResult.ok && heartbeatResult.ok && processorResult.ok && stateSaved && leaseResult.ok
        let status = if (ok) { "stopped" } else { "cleanup_pending" }
        appendGcmRuntimeDiagnostic(
            "plugin_shutdown_done",
            detail: "status=${status} listener=${listenerResult.status} processor=${processorResult.status} heartbeat=${heartbeatResult.status} state=${stateStatus} lease=${leaseResult.status}"
        )
        let result = GcmPluginShutdownResult(
            ok,
            status,
            reason,
            listenerResult.status,
            listenerResult.portReleased,
            processorResult.status,
            heartbeatResult.status,
            stateStatus,
            leaseResult.status,
            (MonoTime.now() - started).toMilliseconds()
        )
        instance.finishShutdown(claim[1], result)
        result
    } catch (e: Exception) {
        let failure = GcmPluginShutdownResult(
            false,
            "cleanup_pending",
            reason,
            "shutdown_exception",
            false,
            "shutdown_exception",
            "shutdown_exception",
            "shutdown_exception",
            "shutdown_exception",
            (MonoTime.now() - started).toMilliseconds()
        )
        appendGcmRuntimeDiagnostic("plugin_shutdown_exception", detail: "errorHash=${redactServicePayload(e.message).rawHash}")
        instance.finishShutdown(claim[1], failure)
        failure
    }
}

private class GcmPluginMainDebugOptions {
    public let stdinPath: String
    public let lineSink: ?GcmPluginLineSink
    public let disableLease: Bool
    public let leasePath: String
    public let sessionId: String
    public let parentPid: Int64
    public let beforeInitializeWrite: ?(WebhookProcessorLoopSnapshot) -> Unit
    public init(stdinPath: String, lineSink: ?GcmPluginLineSink, disableLease: Bool, leasePath: String, sessionId: String, parentPid: Int64, beforeInitializeWrite: ?(WebhookProcessorLoopSnapshot) -> Unit) {
        this.stdinPath = stdinPath.trimAscii()
        this.lineSink = lineSink
        this.disableLease = disableLease
        this.leasePath = leasePath.trimAscii()
        this.sessionId = sessionId.trimAscii()
        this.parentPid = parentPid
        this.beforeInitializeWrite = beforeInitializeWrite
    }
}

private let gcmPluginMainDebugLock = Mutex()
private var gcmPluginMainDebugOptions = None<GcmPluginMainDebugOptions>

public func gcmPluginMainForTest(
    args: Array<String>,
    stdinPath: String,
    lineSink: GcmPluginLineSink,
    disableLease!: Bool = true,
    leasePath!: String = "",
    sessionId!: String = "",
    parentPid!: Int64 = 0,
    beforeInitializeWrite!: ?(WebhookProcessorLoopSnapshot) -> Unit = None<(WebhookProcessorLoopSnapshot) -> Unit>
): Int64 {
    synchronized(gcmPluginMainDebugLock) {
        gcmPluginMainDebugOptions = Some<GcmPluginMainDebugOptions>(GcmPluginMainDebugOptions(stdinPath, Some<GcmPluginLineSink>(lineSink), disableLease, leasePath, sessionId, parentPid, beforeInitializeWrite))
    }
    try {
        gcmPluginMain(args)
    } finally {
        synchronized(gcmPluginMainDebugLock) {
            gcmPluginMainDebugOptions = None<GcmPluginMainDebugOptions>
        }
    }
}

func gcmPluginMainDebugEnv(name: String): ?String {
    synchronized(gcmPluginMainDebugLock) {
        match (gcmPluginMainDebugOptions) {
            case Some(options) =>
                if (options.disableLease) {
                    None<String>
                } else if (name == "METIS_SERVICE_PLUGIN_SESSION_ID" && !options.sessionId.isEmpty()) {
                    Some<String>(options.sessionId)
                } else if (name == "METIS_SERVICE_PLUGIN_LEASE_PATH" && !options.leasePath.isEmpty()) {
                    Some<String>(options.leasePath)
                } else if (name == "METIS_SERVICE_PLUGIN_PARENT_PID" && options.parentPid > 0) {
                    Some<String>("${options.parentPid}")
                } else {
                    None<String>
                }
            case None => None<String>
        }
    }
}

public func gcmPluginMain(args: Array<String>): Int64 {
    let debug = synchronized(gcmPluginMainDebugLock) { gcmPluginMainDebugOptions }
    let writer = match (debug) {
        case Some(options) => match (options.lineSink) {
            case Some(sink) => GcmPluginStdioWriter(sink)
            case None => GcmPluginStdioWriter(GcmStdoutLineSink())
        }
        case None => GcmPluginStdioWriter(GcmStdoutLineSink())
    }
    let configRef = pluginArgValue(args, "--config") ?? pluginArgValue(args, "configRef") ?? defaultConfigPath()
    let bootstrap = initializeGcmPlugin(ServiceInitializeRequest(GCM_SERVICE_PROTOCOL_VERSION, configRef: configRef, hostApis: ["host.audit.append"]))
    if (!bootstrap.ok) {
        writer.writeFrame(ServiceFrame("response", "initialize", GCM_SERVICE_PLUGIN_ID, method: "initialize", payload: gcmInitializeResponsePayload(bootstrap)))
        return 2
    }
    let loaded = loadGcmRuntimeConfig(configRef)
    if (!loaded.ok) {
        writer.writeFrame(ServiceFrame("response", "initialize", GCM_SERVICE_PLUGIN_ID, method: "initialize", payload: "{\"ok\":false,\"status\":\"${jsonEscape(loaded.status)}\"}"))
        return 2
    }
    let runtime = RuntimeContainer(loaded.config, pluginStdioMode: true)
    let state = runtime.store.load()
    let jobs = GcmScanJobStore(maxConcurrent: 1)
    let queue = WebhookQueue(loaded.config.webhook.queueDir)
    let recovered = queue.recoverAwaitingHost()
    if (!recovered.ok) {
        writer.writeFrame(ServiceFrame("response", "initialize", GCM_SERVICE_PLUGIN_ID, method: "initialize", payload: "{\"ok\":false,\"status\":\"${jsonEscape(recovered.status)}\"}"))
        return 2
    }
    let _ = writer.ensureHostSender(queue, loaded.config.webhook.processor)
    let listener = WebhookHttpServerRuntime(loaded.config, queue)
    let _ = listener.start()
    let processorLoop = WebhookProcessorLoopRuntime(loaded.config, runtime, state, queue, pluginStdioMode: true)
    let startedAtMs = DateTime.now().toUnixTimeStamp().toMilliseconds()
    var heartbeatRuntime: ?GcmPluginLeaseHeartbeatRuntime = None<GcmPluginLeaseHeartbeatRuntime>
    let leaseFromEnv = match (debug) {
        case Some(options) => if (options.disableLease) { None<(String, GcmPluginLease, Bool)> } else { buildGcmPluginLeaseFromEnv(loaded.config, startedAtMs) }
        case None => buildGcmPluginLeaseFromEnv(loaded.config, startedAtMs)
    }
    let leasePath = match (leaseFromEnv) {
        case Some((leasePath, lease, _)) =>
            let _ = writeGcmPluginLease(leasePath, lease)
            let heartbeat = GcmPluginLeaseHeartbeatRuntime(leasePath, lease)
            heartbeat.start()
            heartbeatRuntime = Some<GcmPluginLeaseHeartbeatRuntime>(heartbeat)
            Some<String>(leasePath)
        case None => None<String>
    }
    let pluginRuntime = GcmPluginRuntimeInstance(
        runtime,
        state,
        leasePath,
        heartbeatRuntime,
        processorLoop,
        listener
    )
    let initResult = buildGcmPluginInitializeResult(
        loaded.config,
        listenerSnapshot: Some<WebhookHttpServerSnapshot>(listener.snapshot()),
        processorSnapshot: Some<WebhookProcessorLoopSnapshot>(processorLoop.snapshot())
    )
    match (debug) {
        case Some(options) => options.beforeInitializeWrite?(processorLoop.snapshot())
        case None => ()
    }
    try {
        writer.writeFrame(ServiceFrame("response", "initialize", GCM_SERVICE_PLUGIN_ID, method: "initialize", payload: gcmInitializeResponsePayload(initResult)))
    } catch (e: Exception) {
        appendGcmRuntimeDiagnostic("plugin_initialize_write_failed", detail: "errorHash=${redactServicePayload(e.message).rawHash}")
        shutdownGcmPluginRuntime(pluginRuntime, reason: "initialize_write_failed")
        return 2
    }
    processorLoop.start(eventWriter: Some<GcmPluginStdioWriter>(writer))
    let stdinPath = match (debug) {
        case Some(options) => options.stdinPath
        case None => ""
    }
    try (stdinFile = if (stdinPath.isEmpty()) {
        File(gcmPluginStdinPath(), OpenMode.Read)
    } else {
        File(stdinPath, OpenMode.Read)
    }) {
        let stdin = StringReader<File>(stdinFile)
        while (true) {
            let input = readGcmPluginStdioLine(stdin)
            if (input[0] == "invalid_response_encoding") {
                appendGcmRuntimeDiagnostic("plugin_stdin_invalid_response_encoding")
                shutdownGcmPluginRuntime(pluginRuntime, reason: "stdin_invalid_response_encoding")
                return 2
            }
            if (input[0] == "eof") {
                shutdownGcmPluginRuntime(pluginRuntime, reason: "stdin_eof")
                return 0
            }
            let handled = handleGcmPluginInputLineWithJobs(
                input[1],
                loaded.config,
                runtime,
                state,
                jobs,
                webhookQueue: Some<WebhookQueue>(queue),
                listenerSnapshot: Some<WebhookHttpServerSnapshot>(listener.snapshot()),
                processorSnapshot: Some<WebhookProcessorLoopSnapshot>(processorLoop.snapshot())
            )
            if (!handled.frame.frameType.isEmpty()) {
                writer.writeFrame(handled.frame)
            }
            if (!handled.asyncJobId.isEmpty()) {
                startGcmScanJobWorker(handled.asyncJobId, loaded.config, runtime, state, jobs, writer)
            }
            if (handled.shouldStop) {
                shutdownGcmPluginRuntime(pluginRuntime, reason: "stop_request")
                return 0
            }
        }
    } catch (e: Exception) {
        appendGcmRuntimeDiagnostic("plugin_main_exception", detail: "errorHash=${redactServicePayload(e.message).rawHash}")
        shutdownGcmPluginRuntime(pluginRuntime, reason: "main_loop_exception")
        return 2
    }
    0
}

public func initializeGcmPlugin(request: ServiceInitializeRequest): ServiceInitializeResult {
    if (!request.protocolVersion.startsWith("1.")) {
        return ServiceInitializeResult(false, "incompatible_protocol", diagnostic: "unsupported protocol ${request.protocolVersion}")
    }
    let resolution = resolveGcmPluginConfig(request.configRef)
    if (!resolution.ok) {
        return ServiceInitializeResult(false, resolution.status, diagnostic: "configRef is required")
    }
    let loaded = loadGcmRuntimeConfig(resolution.configPath)
    if (!loaded.ok) {
        return ServiceInitializeResult(false, loaded.status, diagnostic: loaded.diagnostic)
    }
    buildGcmPluginInitializeResult(loaded.config)
}

public func buildGcmPluginInitializeResult(
    config: MonitorConfig,
    listenerSnapshot!: ?WebhookHttpServerSnapshot = None<WebhookHttpServerSnapshot>,
    processorSnapshot!: ?WebhookProcessorLoopSnapshot = None<WebhookProcessorLoopSnapshot>
): ServiceInitializeResult {
    let caps = buildGitCodeMonitorCapabilities(config)
    let check = validateGitCodeMonitorCapabilitySet(caps)
    let receiver = evaluateWebhookReceiverRuntime(config, listenerSnapshot: listenerSnapshot, processorSnapshot: processorSnapshot)
    let status = if (!check.ok || receiver.status == "degraded") { "capability_degraded" } else { "ok" }
    let diagnostics = ArrayList<String>()
    if (!check.ok) {
        let capabilityDiagnostics = pluginJoin(check.diagnostics, ",")
        if (!capabilityDiagnostics.isEmpty()) { diagnostics.add(capabilityDiagnostics) }
    }
    diagnostics.add(webhookReceiverRuntimeDiagnostic(receiver))
    ServiceInitializeResult(true, status, capabilities: caps, diagnostic: pluginJoin(diagnostics.toArray(), ","), webhookReceiver: receiver)
}

public func gcmInitializeResponsePayload(result: ServiceInitializeResult): String {
    "{\"ok\":${result.ok}," +
        "\"status\":\"${jsonEscape(result.status)}\"," +
        "\"capabilities\":${result.capabilities.size}," +
        "\"webhookReceiverStatus\":\"${jsonEscape(result.webhookReceiver.status)}\"," +
        "\"configStatus\":\"${jsonEscape(result.webhookReceiver.configStatus)}\"," +
        "\"queueStatus\":\"${jsonEscape(result.webhookReceiver.queueStatus)}\"," +
        "\"listenerStatus\":\"${jsonEscape(result.webhookReceiver.listenerStatus)}\"," +
        "\"processorStatus\":\"${jsonEscape(result.webhookReceiver.processorStatus)}\"," +
        "\"webhookBind\":\"${jsonEscape(result.webhookReceiver.bind)}\"," +
        "\"webhookEndpointCount\":${result.webhookReceiver.endpointCount}," +
        "\"webhookQueueDir\":\"${jsonEscape(redactServicePayload(result.webhookReceiver.queueDir).text)}\"," +
        "\"runtimeBuild\":${gcmRuntimeBuildInfoJson(result.runtimeBuild)}," +
        "\"diagnostic\":\"${jsonEscape(result.webhookReceiver.diagnostic)}\"," +
        "\"lastError\":\"${jsonEscape(result.webhookReceiver.lastError)}\"}"
}

public func buildGcmRuntimeBuildInfo(binaryPath!: String = ""): GcmRuntimeBuildInfo {
    let cwd = safeRuntimeBuildField(getVariable("PWD") ?? "")
    let configuredBinary = binaryPath.trimAscii()
    let envBinary = getVariable("_") ?? ""
    let rawBinary = if (!configuredBinary.isEmpty()) { configuredBinary } else { envBinary }
    let safeBinary = safeRuntimeBuildBinaryPath(rawBinary)
    GcmRuntimeBuildInfo(getProcessId(), cwd: cwd, binaryPath: safeBinary)
}

private func safeRuntimeBuildField(raw: String): String {
    let value = raw.trimAscii()
    if (value.isEmpty()) { return "unavailable" }
    let safe = redactServicePayload(value).text.trimAscii()
    if (safe.isEmpty()) { "unavailable" } else { safe }
}

private func safeRuntimeBuildBinaryPath(raw: String): String {
    let value = raw.trimAscii()
    if (value.isEmpty()) { return "unavailable" }
    let readable = try {
        exists(Path(value))
    } catch (_: Exception) {
        false
    }
    if (!readable) { return "unavailable" }
    safeRuntimeBuildField(value)
}

private func gcmRuntimeBuildInfoJson(info: GcmRuntimeBuildInfo): String {
    "{\"pid\":${info.pid}," +
        "\"cwd\":\"${jsonEscape(info.cwd)}\"," +
        "\"binaryPath\":\"${jsonEscape(info.binaryPath)}\"," +
        "\"version\":\"${jsonEscape(info.version)}\"," +
        "\"buildTime\":\"${jsonEscape(info.buildTime)}\"," +
        "\"gitCommit\":\"${jsonEscape(info.gitCommit)}\"}"
}

public func runGcmPluginLoop(context: GcmPluginContext): Int64 {
    if (!context.initialized) {
        return 2
    }
    let status = handleGcmStatusCapability("{}", GcmRuntime(context.config, state: context.state))
    let _ = context.host.audit("plugin_loop status=${status.status}")
    0
}

public func resolveGcmPluginConfig(configRef: String): GcmConfigResolution {
    let ref = configRef.trimAscii()
    if (ref.isEmpty()) {
        return GcmConfigResolution(false, status: "missing_config_ref")
    }
    GcmConfigResolution(true, configPath: ref)
}

public func loadGcmRuntimeConfig(path: String): GcmRuntimeConfigResult {
    if (path.trimAscii().isEmpty()) {
        return GcmRuntimeConfigResult(false, "missing_config")
    }
    if (!exists(Path(path))) {
        return GcmRuntimeConfigResult(false, "config_missing", diagnostic: "config file is missing")
    }
    let config = loadConfig(path: path)
    let validation = validateGcmPluginModeConfig(config)
    GcmRuntimeConfigResult(validation.ok, if (validation.ok) { "ok" } else { "invalid_config" }, config: config, diagnostic: pluginJoin(validation.diagnostics, ","))
}

public func summarizeGcmSecretState(config: MonitorConfig): SecretStateSummary {
    SecretStateSummary(if (gitCodeAuthPresentForPlugin(config)) { "present" } else { "absent" }, if (config.mcpServiceToken.isEmpty()) { "absent" } else { "present" })
}

public func buildGitCodeMonitorCapabilities(config: MonitorConfig): ArrayList<ServiceCapabilityRecord> {
    buildGitCodeMonitorCapabilityDeclarations()
}

public func handleGcmStatusCapability(payload: String, runtime: GcmRuntime): GcmStatusResult {
    let secret = summarizeGcmSecretState(runtime.config)
    let diagnostics = webhookDiagnosticCounters(runtime.state)
    GcmStatusResult(true, "running", summary: "dryRun=${runtime.config.dryRun} autoReply=${runtime.config.autoReply} ${writebackScopeSummary(runtime.config)} gitCodeAuth=${secret.gitCodeAuth} seen=${runtime.state.seenCount()} baselineScopes=${runtime.state.baselineScopeCount()} recordOnlyEnabled=${runtime.config.authorPolicy.recordOnlyEnabled} recordOnlyDomainCount=${runtime.config.authorPolicy.recordOnlyEmailDomains.size} recordOnlyEffective=${authorPolicyRecordOnlyEffective(runtime.config.authorPolicy)} recordOnly=${diagnostics.recordOnlyCount} recordOnlyTargetAuthor=${diagnostics.recordOnlyTargetAuthorCount} recordOnlyCommentAuthor=${diagnostics.recordOnlyCommentAuthorCount} recordOnlyEventActor=${diagnostics.recordOnlyEventActorCount} selfEchoIgnored=${diagnostics.selfEchoIgnoredCount} ignoredContent=${diagnostics.ignoredContentCount} accepted=${diagnostics.acceptedCount} writebackPosted=${diagnostics.writebackPostedCount} writebackSkipped=${diagnostics.writebackSkippedCount} maintainerMentionSkipped=${diagnostics.maintainerMentionSkippedCount} mentionDegraded=${diagnostics.mentionDegradedCount}")
}

public func handleGcmScanOnceCapability(payload: String, runtime: GcmRuntime): GcmScanOnceResult {
    let parsed = parsePluginPayloadObject(payload)
    if (!parsed.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    let overlap = pluginPayloadBoolField(parsed.payloadObject, "overlap", defaultValue: false)
    if (!overlap.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    if (overlap.value) {
        runtime.state.skippedOverlappingScans++
        return GcmScanOnceResult(true, "skipped_overlap")
    }
    let offlineFixture = pluginPayloadBoolField(parsed.payloadObject, "offlineFixture", defaultValue: false)
    if (!offlineFixture.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    if (!offlineFixture.value) {
        return GcmScanOnceResult(false, "runtime_required")
    }
    let result = scanOnceOfflineFixture(runtime.config, runtime.state)
    GcmScanOnceResult(true, "ok", accepted: result.accepted, ignored: result.ignored, emitted: result.accepted + result.ignored)
}

public func handleGcmScanOnceCapabilityRuntime(payload: String, config: MonitorConfig, runtime: RuntimeContainer, state: MonitorState): GcmScanOnceResult {
    let parsed = parsePluginPayloadObject(payload)
    if (!parsed.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    let overlap = pluginPayloadBoolField(parsed.payloadObject, "overlap", defaultValue: false)
    if (!overlap.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    if (overlap.value) {
        state.skippedOverlappingScans++
        return GcmScanOnceResult(true, "skipped_overlap")
    }
    let offlineFixture = pluginPayloadBoolField(parsed.payloadObject, "offlineFixture", defaultValue: false)
    if (!offlineFixture.ok) {
        return GcmScanOnceResult(false, "invalid_payload")
    }
    let result = if (offlineFixture.value) {
        scanOnceOfflineFixture(config, state)
    } else {
        scanOnceRuntime(config, runtime, state)
    }
    GcmScanOnceResult(true, "ok", accepted: result.accepted, ignored: result.ignored, emitted: result.accepted + result.ignored)
}

public func handleGcmPluginInputLine(line: String, config: MonitorConfig, runtime: RuntimeContainer, state: MonitorState): GcmPluginFrameHandleResult {
    handleGcmPluginInputLineWithJobs(line, config, runtime, state, GcmScanJobStore(maxConcurrent: 1))
}

public func handleGcmPluginInputLineWithJobs(
    line: String,
    config: MonitorConfig,
    runtime: RuntimeContainer,
    state: MonitorState,
    jobs: GcmScanJobStore,
    webhookQueue!: ?WebhookQueue = None<WebhookQueue>,
    listenerSnapshot!: ?WebhookHttpServerSnapshot = None<WebhookHttpServerSnapshot>,
    processorSnapshot!: ?WebhookProcessorLoopSnapshot = None<WebhookProcessorLoopSnapshot>
): GcmPluginFrameHandleResult {
    let decoded = decodeServiceFrame(line)
    if (!decoded.ok) {
        return GcmPluginFrameHandleResult(false, frame: gcmPluginErrorFrame("decode-error", "", decoded.errorKind, decoded.diagnostic))
    }
    let frame = decoded.frame
    if ((frame.frameType == "response" || frame.frameType == "request") && frame.method == "emitCapabilityEvent") {
        return handleGcmEventAck(frame, webhookQueue)
    }
    if (frame.serviceId != GCM_SERVICE_PLUGIN_ID) {
        return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "service_mismatch", "{\"ok\":false,\"status\":\"service_mismatch\"}"))
    }
    if (frame.method == "heartbeat") {
        return GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "ok", "{\"ok\":true,\"status\":\"ok\"}"))
    }
    if (frame.method == "status") {
        let status = handleGcmStatusCapability(frame.payload, GcmRuntime(config, state: state, writer: runtime.writer, maintainerContextStore: runtime.maintainerContextStore, maintainerEmailLookupCache: runtime.maintainerEmailLookupCache, emailSender: runtime.emailSender, gitCode: Some<GitCodeHttpTransport>(runtime.gitCode)))
        return GcmPluginFrameHandleResult(status.ok, frame: gcmPluginResponseFrame(frame, status.ok, status.status, "{\"ok\":${status.ok},\"status\":\"${status.status}\",\"summary\":\"${jsonEscape(status.summary)}\"}"))
    }
    if (frame.method == "stop") {
        return GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "stopped", "{\"ok\":true,\"status\":\"stopped\"}"), shouldStop: true)
    }
    if (frame.method != "invokeCapability") {
        return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "unknown_method", "{\"ok\":false,\"status\":\"unknown_method\"}"))
    }
    match (frame.capabilityId) {
        case "gitcode.monitor.status" =>
            let status = handleGcmStatusCapability(frame.payload, GcmRuntime(config, state: state, writer: runtime.writer, maintainerContextStore: runtime.maintainerContextStore, maintainerEmailLookupCache: runtime.maintainerEmailLookupCache, emailSender: runtime.emailSender, gitCode: Some<GitCodeHttpTransport>(runtime.gitCode)))
            GcmPluginFrameHandleResult(status.ok, frame: gcmPluginResponseFrame(frame, status.ok, status.status, "{\"ok\":${status.ok},\"status\":\"${status.status}\",\"summary\":\"${jsonEscape(status.summary)}\"}"))
        case "gitcode.monitor.scan_once" =>
            let mode = scanPayloadMode(frame.payload)
            if (mode == "async") {
                let parsed = parseGcmAsyncScanPayload(frame.payload)
                if (!parsed.ok) {
                    return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, parsed.status, gcmJobErrorPayload(parsed.status, diagnostic: parsed.diagnostic)))
                }
                let created = jobs.createOrGet(parsed.payload)
                if (!created.ok) {
                    return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, created.status, gcmJobErrorPayload(created.status, jobId: parsed.payload.jobId)))
                }
                return GcmPluginFrameHandleResult(
                    true,
                    frame: gcmPluginResponseFrame(frame, true, "accepted", gcmJobAcceptedPayload(created.job, created.alreadyRunning)),
                    asyncJobId: if (created.alreadyRunning) { "" } else { created.job.jobId }
                )
            }
            let scan = handleGcmScanOnceCapabilityRuntime(frame.payload, config, runtime, state)
            let saved = runtime.store.save(state)
            let status = if (scan.ok && saved) { scan.status } else { if (!saved) { "state_save_failed" } else { scan.status } }
            GcmPluginFrameHandleResult(scan.ok && saved, frame: gcmPluginResponseFrame(frame, scan.ok && saved, status, gcmScanOncePayload(scan, saved: saved)))
        case "gitcode.monitor.job_status" =>
            let jobId = parseGcmJobIdPayload(frame.payload)
            if (jobId.isEmpty()) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "job_payload_invalid", gcmJobErrorPayload("job_payload_invalid")))
            }
            match (jobs.find(jobId)) {
                case Some(job) =>
                    GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, job.status, gcmJobSnapshotPayload(job)))
                case None =>
                    GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "job_not_found", gcmJobErrorPayload("job_not_found", jobId: jobId)))
            }
        case "gitcode.monitor.cancel_job" =>
            let jobId = parseGcmJobIdPayload(frame.payload)
            if (jobId.isEmpty()) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "job_payload_invalid", gcmJobErrorPayload("job_payload_invalid")))
            }
            let cancelled = jobs.requestCancel(jobId)
            if (!cancelled.ok) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, cancelled.status, gcmJobErrorPayload(cancelled.status, jobId: jobId)))
            }
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "cancel_requested", "{\"ok\":true,\"status\":\"cancel_requested\",\"jobId\":\"${jsonEscape(jobId)}\",\"summary\":\"GitCode scan cancellation requested\"}"))
        case "gitcode.webhook.status" =>
            let queue = WebhookQueue(config.webhook.queueDir)
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "ok", webhookStatusPayload(config, queue, listenerSnapshot: listenerSnapshot, processorSnapshot: processorSnapshot, state: Some<MonitorState>(state))))
        case "gitcode.webhook.dead_letter_list" =>
            let queue = WebhookQueue(config.webhook.queueDir)
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "ok", deadLetterListPayload(queue)))
        case "gitcode.webhook.dead_letter_inspect" =>
            let deliveryId = parseWebhookDeliveryIdPayload(frame.payload)
            if (deliveryId.isEmpty()) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "delivery_payload_invalid", "{\"ok\":false,\"status\":\"delivery_payload_invalid\"}"))
            }
            let queue = WebhookQueue(config.webhook.queueDir)
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "ok", deadLetterInspectPayload(queue, deliveryId)))
        case "gitcode.webhook.replay" =>
            let deliveryId = parseWebhookDeliveryIdPayload(frame.payload)
            if (deliveryId.isEmpty()) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "delivery_payload_invalid", "{\"ok\":false,\"status\":\"delivery_payload_invalid\"}"))
            }
            let queue = WebhookQueue(config.webhook.queueDir)
            let replay = replayWebhookDelivery(queue, deliveryId)
            GcmPluginFrameHandleResult(replay.ok, frame: gcmPluginResponseFrame(frame, replay.ok, replay.status, "{\"ok\":${replay.ok},\"status\":\"${jsonEscape(replay.status)}\",\"deliveryId\":\"${jsonEscape(sanitizeDeliveryIdForPath(deliveryId))}\"}"))
        case "gitcode.webhook.cancel" =>
            let deliveryId = parseWebhookDeliveryIdPayload(frame.payload)
            if (deliveryId.isEmpty()) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "delivery_payload_invalid", "{\"ok\":false,\"status\":\"delivery_payload_invalid\"}"))
            }
            let queue = WebhookQueue(config.webhook.queueDir)
            let cancelled = cancelWebhookDelivery(queue, deliveryId)
            GcmPluginFrameHandleResult(cancelled.ok, frame: gcmPluginResponseFrame(frame, cancelled.ok, cancelled.status, "{\"ok\":${cancelled.ok},\"status\":\"${jsonEscape(cancelled.status)}\",\"deliveryId\":\"${jsonEscape(sanitizeDeliveryIdForPath(deliveryId))}\"}"))
        case "gitcode.webhook.reconcile_hooks" =>
            let parsed = parsePluginPayloadObject(frame.payload)
            if (!parsed.ok) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, parsed.status, "{\"ok\":false,\"status\":\"${jsonEscape(parsed.status)}\"}"))
            }
            let apply = pluginPayloadBoolField(parsed.payloadObject, "apply", defaultValue: false)
            if (!apply.ok) {
                return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, apply.status, "{\"ok\":false,\"status\":\"${jsonEscape(apply.status)}\"}"))
            }
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "ok", hookReconcilePayload(config, apply.value)))
        case "gitcode.webhook.reconcile_events" =>
            let mode = scanPayloadMode(frame.payload)
            if (mode == "async") {
                let parsed = parseGcmAsyncScanPayload(frame.payload)
                if (!parsed.ok) {
                    return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, parsed.status, gcmJobErrorPayload(parsed.status, diagnostic: parsed.diagnostic)))
                }
                let created = jobs.createOrGet(parsed.payload)
                if (!created.ok) {
                    return GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, created.status, gcmJobErrorPayload(created.status, jobId: parsed.payload.jobId)))
                }
                return GcmPluginFrameHandleResult(
                    true,
                    frame: gcmPluginResponseFrame(frame, true, "accepted", gcmJobAcceptedPayload(created.job, created.alreadyRunning)),
                    asyncJobId: if (created.alreadyRunning) { "" } else { created.job.jobId }
                )
            }
            GcmPluginFrameHandleResult(true, frame: gcmPluginResponseFrame(frame, true, "accepted", eventReconcilePayload(config)))
        case "gitcode.writeback.apply_result" =>
            let beforeVersion = state.version()
            let applied = handleGcmWritebackApplyResult(frame.payload, GcmRuntime(config, state: state, writer: runtime.writer, maintainerContextStore: runtime.maintainerContextStore, maintainerEmailLookupCache: runtime.maintainerEmailLookupCache, emailSender: runtime.emailSender, gitCode: Some<GitCodeHttpTransport>(runtime.gitCode)))
            let saved = runtime.store.saveIfChanged(state, beforeVersion, reason: "writeback_apply_result")
            let ok = applied.ok && saved.status != "state_save_failed"
            let status = if (ok) { applied.decision.reason } else { "state_save_failed" }
            GcmPluginFrameHandleResult(ok, frame: gcmPluginResponseFrame(frame, ok, status, gcmWritebackApplyResultPayload(applied)))
        case _ =>
            GcmPluginFrameHandleResult(false, frame: gcmPluginResponseFrame(frame, false, "capability_unsupported", "{\"ok\":false,\"status\":\"capability_unsupported\",\"capabilityId\":\"${jsonEscape(frame.capabilityId)}\"}"))
    }
}

private func handleGcmEventAck(frame: ServiceFrame, webhookQueue: ?WebhookQueue): GcmPluginFrameHandleResult {
    if (frame.serviceId != GCM_SERVICE_PLUGIN_ID || frame.capabilityId != "gitcode.event.accepted") {
        appendGcmRuntimeDiagnostic("event_ack_rejected", detail: "status=ack_identity_mismatch")
        return gcmEventAckHandleResult(frame, false, "ack_identity_mismatch")
    }
    let parsed = parseGcmEventAckPayload(frame.payload)
    if (!parsed.ok) {
        appendGcmRuntimeDiagnostic("event_ack_rejected", detail: "status=${parsed.status}")
        return gcmEventAckHandleResult(frame, false, parsed.status)
    }
    let ack = parsed.ack
    let transportValid = if (ack.phase == "admission") {
        frame.frameType == "response" && frame.correlationId == ack.attemptToken
    } else {
        frame.frameType == "request" && !frame.correlationId.isEmpty()
    }
    if (!transportValid) {
        appendGcmRuntimeDiagnostic("event_ack_rejected", detail: "status=ack_identity_mismatch")
        return gcmEventAckHandleResult(frame, false, "ack_identity_mismatch", ack: ack)
    }
    let queue = match (webhookQueue) {
        case Some(value) => value
        case None =>
            appendGcmRuntimeDiagnostic("event_ack_rejected", detail: "status=ack_queue_unavailable")
            return gcmEventAckHandleResult(frame, false, "ack_queue_unavailable", ack: ack)
    }
    if (ack.phase == "admission") {
        let transition = if (ack.status == "accepted") {
            queue.markHostAdmitted(ack.deliveryId, ack.eventId, ack.attemptToken)
        } else {
            let now = DateTime.now().toUnixTimeStamp().toMilliseconds()
            let deadline = match (queue.sharedHostSender()) {
                case Some(sender) => sender.retryDeadline(ack.deliveryId, now)
                case None => computeHostRetryDeadline(now, (queue.loadDelivery(ack.deliveryId) ?? GitCodeWebhookDelivery("", "", "", 0, "", "", "", 0, "", 0, "")).admissionAttempt)
            }
            queue.markHostRetry(ack.deliveryId, ack.eventId, ack.attemptToken, "host_${ack.status}", deadline)
        }
        if (!transition.ok) {
            appendGcmRuntimeDiagnostic("event_ack_ignored", detail: "status=${transition.status}")
        } else {
            match (queue.sharedHostSender()) {
                case Some(sender) =>
                    if (ack.status == "accepted") { sender.recordAdmitted(ack.deliveryId, ack.attemptToken) }
                    else { sender.recordRejected(ack.deliveryId, ack.attemptToken) }
                case None => ()
            }
        }
        return GcmPluginFrameHandleResult(transition.ok)
    }

    let transition = queue.markHostCompleted(ack.deliveryId, ack.eventId, ack.attemptToken)
    let durable = transition.ok && (transition.status == "host_completed" || transition.status == "already_completed")
    if (!durable) {
        appendGcmRuntimeDiagnostic("event_ack_ignored", detail: "status=${transition.status}")
    }
    if (durable) {
        match (queue.sharedHostSender()) {
            case Some(sender) => sender.recordCompleted(ack.deliveryId, ack.attemptToken)
            case None => ()
        }
    }
    gcmEventAckHandleResult(frame, durable, transition.status, ack: ack)
}

private func gcmEventAckHandleResult(
    frame: ServiceFrame,
    ok: Bool,
    status: String,
    ack!: GcmEventAck = GcmEventAck("", "", "", "", "", "")
): GcmPluginFrameHandleResult {
    if (frame.frameType != "request") { return GcmPluginFrameHandleResult(ok) }
    let payload = "{\"ok\":${ok},\"status\":\"${jsonEscape(status)}\"," +
        "\"protocolVersion\":\"${jsonEscape(ack.protocolVersion)}\"," +
        "\"deliveryId\":\"${jsonEscape(ack.deliveryId)}\"," +
        "\"eventId\":\"${jsonEscape(ack.eventId)}\"," +
        "\"attemptToken\":\"${jsonEscape(ack.attemptToken)}\"}"
    GcmPluginFrameHandleResult(ok, frame: gcmPluginResponseFrame(frame, ok, status, payload))
}

public func handleGcmPluginInputLinesForTest(lines: Array<String>, config: MonitorConfig, runtime: RuntimeContainer, state: MonitorState): Array<String> {
    let out = ArrayList<String>()
    for (line in lines) {
        let handled = handleGcmPluginInputLine(line, config, runtime, state)
        if (!handled.frame.frameType.isEmpty()) {
            out.add(encodeServiceFrame(handled.frame).trimAscii())
        }
        if (handled.shouldStop) {
            break
        }
    }
    out.toArray()
}

public func emitGcmAcceptedEvent(event: GitCodeEvent, host: MetisHostClient, sender!: ?GcmHostEventSender = None<GcmHostEventSender>): HostEmitResult {
    let frame = gcmAcceptedScanEventFrame("internal", event, deliveryId: "internal-${gcmHostEventIdentity(event.id)}", attemptToken: "prepared")
    match (sender) {
        case Some(value) =>
            let result = value.emitAcceptedEvent(frame, "internal-${gcmHostEventIdentity(event.id)}", event.id)
            HostEmitResult(result.ok, result.status, frame: frame)
        case None => host.emit(ServiceFrame("event", "accepted-${event.id}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.accepted", payload: eventPayload(event)))
    }
}

public func emitGcmIgnoredEvent(event: GitCodeIgnoredEvent, host: MetisHostClient): HostEmitResult {
    host.emit(ServiceFrame("event", "ignored-${event.event.id}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.event.ignored", payload: "{\"eventId\":\"${event.event.id}\",\"reason\":\"${event.reason}\"}"))
}

public func appendGcmPluginAudit(audit: GcmAuditRecord, host: MetisHostClient): HostAuditResult {
    host.audit("eventId=${audit.eventId} status=${audit.status} reason=${audit.reason}")
}

public func handleGcmWritebackApplyResult(payload: String, runtime: GcmRuntime): GcmWritebackApplyResult {
    let parsedRequest = parseWritebackRequest(payload)
    let request = withResolvedWritebackMaintainerContext(parsedRequest, runtime)
    let decision = evaluateGcmAutoReplyGate(request, runtime.config)
    if (!decision.allowed) {
        let _ = emitGcmWritebackAudit(buildGcmWritebackAudit(request, decision, replyUrl: ""), MetisHostClient())
        recordGcmWritebackAuditState(runtime.state, request, decision, replyUrl: "", posted: false)
        return GcmWritebackApplyResult(
            request.parseStatus != "invalid_payload",
            decision,
            teamLeaderCount: request.teamLeaderMentions.size,
            codeownerCount: request.codeownerMentions.size,
            contextSource: request.contextSource,
            emailNotificationStatus: "email_disabled"
        )
    }
    let event = GitCodeEvent(request.eventId, request.repo.split("/", 2)[0], if (request.repo.contains("/")) { request.repo.split("/", 2)[1] } else { request.repo }, request.kind, request.number, "metis", "", request.url, request.draft)
    let mention = buildMaintainerMentionSentence(
        request.eventId,
        request.kind,
        teamLeaderMentions: request.teamLeaderMentions,
        codeownerMentions: request.codeownerMentions
    )
    let appended = appendMaintainerMentionSentence(request.draft, mention.sentence)
    if (!appended.appended) {
        runtime.state.addAudit(AuditRecord(request.eventId, status: "maintainer_mention_skipped", reason: pluginJoin(appended.diagnostics, ",")))
    }
    let replyUrl = runtime.writer.write(event, appended.body, runtime.state)
    let writeStatus = if (replyUrl.startsWith("error:")) { replyUrl.split(":", 2)[1] } else { "posted" }
    let finalDecision = GcmWritebackDecision(writeStatus == "posted", writeStatus)
    if (writeStatus == "posted") {
        let _ = recordWriteback(writebackLedgerPathForConfig(runtime.config), request.repo, request.kind, request.number, replyUrl, appended.body, request.eventId)
    }
    let emailResult = if (writeStatus == "posted") {
        sendMaintainerEmailAfterWriteback(request, replyUrl, runtime)
    } else {
        MaintainerEmailSendResult("email_disabled")
    }
    recordGcmWritebackAuditState(runtime.state, request, finalDecision, replyUrl: if (writeStatus == "posted") { replyUrl } else { "" }, posted: writeStatus == "posted", emailResult: emailResult)
    GcmWritebackApplyResult(
        true,
        finalDecision,
        writerCalled: true,
        replyUrl: if (writeStatus == "posted") { replyUrl } else { "" },
        maintainerMentionAppended: appended.appended,
        teamLeaderCount: request.teamLeaderMentions.size,
        codeownerCount: request.codeownerMentions.size,
        posted: writeStatus == "posted",
        retryable: isRetryableGcmWritebackStatus(writeStatus),
        contextSource: request.contextSource,
        emailNotificationStatus: emailResult.status,
        emailSentCount: emailResult.sentCount,
        emailFailedCount: emailResult.failedCount,
        emailRetryable: emailResult.retryable
    )
}

func withResolvedWritebackMaintainerContext(request: GcmWritebackRequest, runtime: GcmRuntime): GcmWritebackRequest {
    if (request.parseStatus != "ok") { return request }
    let context = match (runtime.maintainerContextStore.get(request.eventId)) {
        case Some(stored) => stored
        case None =>
            match (runtime.gitCode) {
                case Some(transport) =>
                    let parts = request.repo.split("/", 2)
                    if (parts.size == 2 && !request.number.isEmpty()) {
                        let fallbackEvent = GitCodeEvent(request.eventId, parts[0], parts[1], request.kind, request.number, "metis", "", request.url, request.draft)
                        let resolved = resolveGcmMaintainerContext(
                            transport,
                            fallbackEvent,
                            emailConfig: runtime.config.maintainerNotificationEmail,
                            emailCache: runtime.maintainerEmailLookupCache
                        )
                        if (resolved.teamLeaderMentions.size > 0 || resolved.codeownerMentions.size > 0) {
                            resolved
                        } else if (request.teamLeaderMentions.size > 0 || request.codeownerMentions.size > 0) {
                            GcmMaintainerContext(request.eventId, request.repo, request.kind, request.number, teamLeaderMentions: request.teamLeaderMentions, codeownerMentions: request.codeownerMentions, contextSource: "payload_compat")
                        } else {
                            GcmMaintainerContext(request.eventId, request.repo, request.kind, request.number, contextSource: "unavailable")
                        }
                    } else {
                        GcmMaintainerContext(request.eventId, request.repo, request.kind, request.number, contextSource: "unavailable")
                    }
                case None =>
                    if (request.teamLeaderMentions.size > 0 || request.codeownerMentions.size > 0) {
                        GcmMaintainerContext(request.eventId, request.repo, request.kind, request.number, teamLeaderMentions: request.teamLeaderMentions, codeownerMentions: request.codeownerMentions, contextSource: "payload_compat")
                    } else {
                        GcmMaintainerContext(request.eventId, request.repo, request.kind, request.number, contextSource: "unavailable")
                    }
            }
    }
    let withEmails = match (runtime.gitCode) {
        case Some(transport) =>
            contextWithResolvedUserEmails(
                context,
                transport.client,
                transport.sender,
                runtime.config.maintainerNotificationEmail,
                runtime.maintainerEmailLookupCache
            )
        case None => contextWithAddressBookEmails(context, runtime.config.maintainerNotificationEmail)
    }
    GcmWritebackRequest(
        request.eventId,
        request.repo,
        request.kind,
        request.number,
        request.url,
        request.draft,
        safety: request.safety,
        needsHumanReview: request.needsHumanReview,
        duplicate: request.duplicate,
        parseStatus: request.parseStatus,
        teamLeaderMentions: withEmails.teamLeaderMentions,
        codeownerMentions: withEmails.codeownerMentions,
        teamLeaderEmails: withEmails.teamLeaderEmails,
        codeownerEmails: withEmails.codeownerEmails,
        contextSource: if (withEmails.contextSource.isEmpty()) { "unavailable" } else { withEmails.contextSource }
    )
}

func sendMaintainerEmailAfterWriteback(request: GcmWritebackRequest, replyUrl: String, runtime: GcmRuntime): MaintainerEmailSendResult {
    let emails = ArrayList<String>()
    for (email in request.teamLeaderEmails) { emails.add(email) }
    for (email in request.codeownerEmails) { emails.add(email) }
    let mentions = ArrayList<String>()
    for (mention in request.teamLeaderMentions) { mentions.add(mention) }
    for (mention in request.codeownerMentions) { mentions.add(mention) }
    let plan = buildMaintainerNotificationPlan(mentions.toArray(), emails: emails.toArray(), emailNotificationEnabled: runtime.config.maintainerNotificationEmail.enabled)
    if (plan.emailNotificationStatus != "ready") {
        return MaintainerEmailSendResult(plan.emailNotificationStatus)
    }
    let message = MaintainerEmailMessage(
        plan.emailPlan,
        "GitCode ${request.repo} ${request.kind} #${request.number} 需要维护者关注",
        "GitCode 讨论有新回复，请在页面中查看。\nrepo=${request.repo}\nkind=${request.kind}\nnumber=${request.number}\nurl=${request.url}\nreplyUrl=${replyUrl}",
        repo: request.repo,
        kind: request.kind,
        number: request.number,
        url: request.url,
        replyUrl: replyUrl
    )
    runtime.emailSender.send(message)
}

public func evaluateGcmAutoReplyGate(request: GcmWritebackRequest, config: MonitorConfig): GcmWritebackDecision {
    if (request.parseStatus != "ok") { return GcmWritebackDecision(false, request.parseStatus) }
    if (request.draft.trimAscii().isEmpty()) { return GcmWritebackDecision(false, "draft_empty") }
    if (!config.autoReply) { return GcmWritebackDecision(false, "auto_reply_disabled") }
    if (config.dryRun) { return GcmWritebackDecision(false, "dry_run") }
    let scopeDecision = evaluateWritebackScope(config, request.repo)
    if (!scopeDecision.allowed) { return GcmWritebackDecision(false, scopeDecision.reason) }
    let safety = request.safety.toAsciiLower()
    if (safety != "approved" && safety != "safe") { return GcmWritebackDecision(false, "safety_rejected") }
    if (request.needsHumanReview) { return GcmWritebackDecision(false, "needs_human_review") }
    if (request.duplicate) { return GcmWritebackDecision(false, "duplicate") }
    if (containsSecret(request.draft)) { return GcmWritebackDecision(false, "secret_detected") }
    if (containsLocalPath(request.draft)) { return GcmWritebackDecision(false, "local_path_detected") }
    if (gcmWritebackDraftLooksLikeToolJson(request.draft)) { return GcmWritebackDecision(false, "draft_invalid_tool_json") }
    if (gcmWritebackDraftLooksLikeRawJson(request.draft)) { return GcmWritebackDecision(false, "draft_raw_json") }
    if (gcmWritebackDraftContainsForbiddenMarker(request.draft)) { return GcmWritebackDecision(false, "draft_forbidden_marker") }
    GcmWritebackDecision(true, "allow_write")
}

private func gcmWritebackDraftLooksLikeToolJson(draft: String): Bool {
    let trimmed = draft.trimAscii()
    let root = try {
        JsonValue.fromStr(trimmed).asObject()
    } catch (_: Exception) {
        return false
    }
    if (gcmJsonObjectHasAnyKey(root, ["tool", "name", "arguments", "function_call", "tool_calls"])) {
        return true
    }
    gcmJsonObjectHasAnyStringValue(root, ["tool", "name", "function_call"], ["_answer_", "functions._answer_"]) ||
        gcmJsonTextHasAnyQuotedValue(root.toJsonString(), ["_answer_", "functions._answer_"])
}

private func gcmWritebackDraftLooksLikeRawJson(draft: String): Bool {
    let trimmed = draft.trimAscii()
    let parsed = try {
        JsonValue.fromStr(trimmed)
    } catch (_: Exception) {
        return false
    }
    try {
        let _ = parsed.asObject()
        return !gcmWritebackDraftLooksLikeToolJson(draft)
    } catch (_: Exception) {
        ()
    }
    try {
        let _ = parsed.asArray()
        return true
    } catch (_: Exception) {
        return false
    }
}

private func gcmWritebackDraftContainsForbiddenMarker(draft: String): Bool {
    let lower = draft.toAsciiLower()
    lower.contains("auto-reply") ||
        lower.contains("gitcodemonitor") ||
        lower.contains("<!--") ||
        lower.contains("hidden marker") ||
        lower.contains("bot attribution")
}

private func gcmJsonObjectHasAnyKey(root: JsonObject, keys: Array<String>): Bool {
    for (key in keys) {
        match (root.get(key)) {
            case Some(_) => return true
            case None => ()
        }
    }
    false
}

private func gcmJsonObjectHasAnyStringValue(root: JsonObject, keys: Array<String>, values: Array<String>): Bool {
    for (key in keys) {
        match (root.get(key)) {
            case Some(value) =>
                let text = try { value.asString().getValue() } catch (_: Exception) { "" }
                for (expected in values) {
                    if (text == expected) { return true }
                }
            case None => ()
        }
    }
    false
}

private func gcmJsonTextHasAnyQuotedValue(json: String, values: Array<String>): Bool {
    for (value in values) {
        if (json.contains("\"${jsonEscape(value)}\"")) { return true }
    }
    false
}

public func emitGcmWritebackAudit(audit: GcmWritebackAudit, host: MetisHostClient): HostEmitResult {
    let safeReplyUrl = sanitizeWritebackReplyUrlForStorage(audit.replyUrl)
    let frame = ServiceFrame("event", "writeback-${audit.eventId}", GCM_SERVICE_PLUGIN_ID, method: "emitCapabilityEvent", capabilityId: "gitcode.writeback.audit", payload: "{\"eventId\":\"${jsonEscape(audit.eventId)}\",\"decision\":\"${jsonEscape(audit.decision)}\",\"bodyHash\":\"${jsonEscape(audit.bodyHash)}\",\"replyUrl\":\"${jsonEscape(safeReplyUrl)}\"}")
    host.emit(frame)
}

public func buildGitCodeCommentWriteRequest(request: GcmWritebackRequest): GitCodeCommentWriteRequest {
    let mention = buildMaintainerMentionSentence(request.eventId, request.kind, teamLeaderMentions: request.teamLeaderMentions, codeownerMentions: request.codeownerMentions)
    GitCodeCommentWriteRequest(request.repo, request.kind, request.number, appendMaintainerMentionSentence(request.draft, mention.sentence).body)
}

public func hasGcmSelfMarker(body: String): Bool {
    body.contains(SELF_MARKER)
}

public func buildGcmWritebackAudit(request: GcmWritebackRequest, decision: GcmWritebackDecision, replyUrl!: String = ""): GcmWritebackAudit {
    GcmWritebackAudit(request.eventId, decision.reason, hashRawPayload(request.draft), replyUrl: sanitizeWritebackReplyUrlForStorage(replyUrl))
}

private func recordGcmWritebackAuditState(state: MonitorState, request: GcmWritebackRequest, decision: GcmWritebackDecision, replyUrl!: String = "", posted!: Bool = false, emailResult!: MaintainerEmailSendResult = MaintainerEmailSendResult("email_disabled")): Unit {
    let status = if (posted) { "writeback_posted" } else { "writeback_skipped" }
    let record = AuditRecord(if (request.eventId.isEmpty()) { "writeback" } else { request.eventId }, status: status, reason: decision.reason)
    record.replyUrl = sanitizeWritebackReplyUrlForStorage(replyUrl)
    record.writeDecision = decision.reason
    record.safety = request.safety
    record.emailNotificationStatus = emailResult.status
    record.emailSentCount = emailResult.sentCount
    record.emailFailedCount = emailResult.failedCount
    record.emailRetryable = emailResult.retryable
    record.emailDiagnostic = sanitizeGcmEmailDiagnosticForAudit(emailResult.diagnostic)
    state.addAudit(record)
}

private func sanitizeGcmEmailDiagnosticForAudit(raw: String): String {
    compactSummary(redactSecrets(raw), limit: 200)
}

private func isRetryableGcmWritebackStatus(status: String): Bool {
    status == "gitcode_api_unavailable" || status == "gitcode_api_timeout" || status == "rate_limited" || status == "server_error"
}

public func gcmWritebackApplyResultPayload(result: GcmWritebackApplyResult): String {
    "{\"ok\":${result.ok}," +
        "\"status\":\"${jsonEscape(result.decision.reason)}\"," +
        "\"writerCalled\":${result.writerCalled}," +
        "\"posted\":${result.posted}," +
        "\"retryable\":${result.retryable}," +
        "\"replyUrl\":\"${jsonEscape(result.replyUrl)}\"," +
        "\"maintainerMentionAppended\":${result.maintainerMentionAppended}," +
        "\"teamLeaderCount\":${result.teamLeaderCount}," +
        "\"codeownerCount\":${result.codeownerCount}," +
        "\"contextSource\":\"${jsonEscape(result.contextSource)}\"," +
        "\"emailNotificationStatus\":\"${jsonEscape(result.emailNotificationStatus)}\"," +
        "\"emailSentCount\":${result.emailSentCount}," +
        "\"emailFailedCount\":${result.emailFailedCount}," +
        "\"emailRetryable\":${result.emailRetryable}" +
    "}"
}

public func validateGcmPluginModeConfig(config: MonitorConfig): GcmConfigValidationResult {
    let diagnostics = ArrayList<String>()
    if (config.gitCodeBaseUrl.trimAscii().isEmpty()) { diagnostics.add("gitcode.baseUrl missing") }
    if (config.statePath.trimAscii().isEmpty()) { diagnostics.add("statePath missing") }
    if (config.fullScanIntervalMinutes < 5) { diagnostics.add("fullScanIntervalMinutes below production minimum") }
    for (diagnostic in validateWritebackScopeConfig(config.writebackScope, config.repoAllowlist)) {
        diagnostics.add("writebackScope ${diagnostic}")
    }
    if (!config.dryRun && config.autoReply && !writebackScopeHasAllow(config)) { diagnostics.add("writebackScope has no allowed orgs or repos") }
    GcmConfigValidationResult(diagnostics.size == 0, diagnostics: diagnostics.toArray())
}

public func summarizeGcmPluginModeConfig(config: MonitorConfig): GcmConfigSummary {
    let secret = summarizeGcmSecretState(config)
    GcmConfigSummary("orgs=${config.orgs.size} dryRun=${config.dryRun} autoReply=${config.autoReply} ${writebackScopeSummary(config)} gitCodeAuth=${secret.gitCodeAuth} mcpAuth=${secret.mcpAuth} statePath=${redactServicePayload(config.statePath).text}")
}

public func migrateLegacyAutoReply(config: MonitorConfig): MonitorConfig {
    config
}

public func detectAutoReplyConfigConflict(config: MonitorConfig): ?ConfigConflict {
    None<ConfigConflict>
}

public func detectAutoReplyConfigTextConflict(raw: String): ?ConfigConflict {
    if (raw.contains("\"autoReply\":true") && raw.contains("\"autoReply\":{\"enabled\":false")) {
        return Some(ConfigConflict("autoReply", "legacy true conflicts with autoReply.enabled false"))
    }
    if (raw.contains("\"autoReply\":false") && raw.contains("\"autoReply\":{\"enabled\":true")) {
        return Some(ConfigConflict("autoReply", "legacy false conflicts with autoReply.enabled true"))
    }
    None<ConfigConflict>
}

public func classifyGcmMcpClientMode(config: MonitorConfig): GcmMcpClientMode {
    if (config.mcpEndpoint.trimAscii().isEmpty()) {
        return GcmMcpClientMode("disabled")
    }
    GcmMcpClientMode("diagnostic_legacy", endpointPresent: true)
}

public func renderGcmMcpLegacyNotice(mode: GcmMcpClientMode): String {
    if (mode.mode == "disabled") {
        return "MCP client disabled"
    }
    "GCM MCP client is diagnostic/legacy; main intelligent reply flow is Metis service plugin host"
}

func scanPayloadMode(payload: String): String {
    let parsed = parsePluginPayloadObject(payload)
    if (!parsed.ok) { return "" }
    let mode = pluginPayloadStringField(parsed.payloadObject, "mode", defaultValue: "")
    if (!mode.ok) { return "" }
    mode.value
}

func parseGcmJobIdPayload(payload: String): String {
    let parsed = parsePluginPayloadObject(payload)
    if (!parsed.ok) { return "" }
    let jobId = pluginPayloadStringField(parsed.payloadObject, "jobId", maxBytes: 128)
    if (!jobId.ok || !isGcmJobIdSafe(jobId.value)) { return "" }
    jobId.value
}

func parseWebhookDeliveryIdPayload(payload: String): String {
    let parsed = parsePluginPayloadObject(payload)
    if (!parsed.ok) { return "" }
    let deliveryId = pluginPayloadStringField(parsed.payloadObject, "deliveryId", maxBytes: 256)
    if (!deliveryId.ok || !isWebhookDeliveryIdSafe(deliveryId.value)) { return "" }
    deliveryId.value
}

func isWebhookDeliveryIdSafe(value: String): Bool {
    let id = value.trimAscii()
    if (id.isEmpty()) { return false }
    if (id.contains("/") || id.contains("\\") || id.contains("..") || id.contains(" ")) { return false }
    true
}

private func pluginArgValue(args: Array<String>, key: String): ?String {
    var index = 0
    while (index < args.size) {
        if (args[index] == key && index + 1 < args.size) {
            return Some(args[index + 1])
        }
        if (args[index].startsWith("${key}=")) {
            return Some(args[index].split("=", 2)[1])
        }
        index++
    }
    None<String>
}

private func eventPayload(event: GitCodeEvent, jobId!: String = ""): String {
    let jobPart = if (jobId.trimAscii().isEmpty()) { "" } else { "\"jobId\":\"${jsonEscape(jobId.trimAscii())}\"," }
    "{\"eventId\":\"${jsonEscape(event.id)}\",${jobPart}\"repo\":\"${jsonEscape(event.org)}/${jsonEscape(event.repo)}\",\"kind\":\"${jsonEscape(event.itemKind)}\",\"number\":\"${jsonEscape(event.itemId)}\",\"author\":\"${jsonEscape(event.actor)}\",\"url\":\"${jsonEscape(event.url)}\",\"title\":\"${jsonEscape(compactSummary(redactSecrets(scanEventTitle(event)), limit: 160))}\",\"content\":\"${jsonEscape(compactSummary(redactSecrets(event.content), limit: 500))}\"}"
}

const GCM_WRITEBACK_DRAFT_MAX_BYTES: Int64 = 32768

private func parseWritebackRequest(payload: String): GcmWritebackRequest {
    let parsed = parsePluginPayloadObject(payload, maxBytes: 65536)
    if (!parsed.ok) {
        return GcmWritebackRequest("", "", "", "", "", "", parseStatus: "invalid_payload")
    }
    let root = generatedReplyObjectForWriteback(parsed.payloadObject)
    let eventId = pluginPayloadStringField(root, "eventId")
    let repo = pluginPayloadStringField(root, "repo")
    let kind = pluginPayloadStringField(root, "kind")
    let number = pluginPayloadStringField(root, "number")
    let url = pluginPayloadStringField(root, "url")
    let draft = pluginPayloadStringField(root, "draft", maxBytes: 65536)
    let safety = pluginPayloadStringField(root, "safety", defaultValue: "approved")
    let needsHumanReview = pluginPayloadBoolField(root, "needsHumanReview", defaultValue: false)
    let duplicate = pluginPayloadBoolField(root, "duplicate", defaultValue: false)
    if (!eventId.ok || !repo.ok || !kind.ok || !number.ok || !url.ok || !draft.ok || !safety.ok || !needsHumanReview.ok || !duplicate.ok) {
        return GcmWritebackRequest("", "", "", "", "", "", parseStatus: "invalid_payload")
    }
    if (draft.value.size > GCM_WRITEBACK_DRAFT_MAX_BYTES) {
        return GcmWritebackRequest(eventId.value, repo.value, kind.value, number.value, url.value, "", parseStatus: "draft_too_large")
    }
    let maintainers = writebackMaintainerContext(parsed.payloadObject, root)
    GcmWritebackRequest(
        eventId.value,
        repo.value,
        kind.value,
        number.value,
        url.value,
        draft.value,
        safety: safety.value,
        needsHumanReview: needsHumanReview.value,
        duplicate: duplicate.value,
        teamLeaderMentions: maintainers.teamLeaderMentions,
        codeownerMentions: maintainers.codeownerMentions
    )
}

public class WritebackMaintainerContext {
    public let teamLeaderMentions: Array<String>
    public let codeownerMentions: Array<String>
    public init(teamLeaderMentions!: Array<String> = [], codeownerMentions!: Array<String> = []) {
        this.teamLeaderMentions = teamLeaderMentions
        this.codeownerMentions = codeownerMentions
    }
}

private func generatedReplyObjectForWriteback(root: JsonObject): JsonObject {
    match (root.get("generatedReply")) {
        case Some(value) =>
            try { return value.asObject() } catch (_: Exception) { () }
        case None => ()
    }
    root
}

public func writebackMaintainerContext(payloadRoot: JsonObject, replyRoot: JsonObject): WritebackMaintainerContext {
    let team = ArrayList<String>()
    let owners = ArrayList<String>()
    addJsonStringArray(team, replyRoot, "teamLeaders")
    addJsonStringArray(owners, replyRoot, "codeowners")
    addJsonStringArray(team, payloadRoot, "teamLeaders")
    addJsonStringArray(owners, payloadRoot, "codeowners")
    addMaintainersObject(team, owners, replyRoot)
    addMaintainersObject(team, owners, payloadRoot)
    match (payloadRoot.get("reviewRequest")) {
        case Some(value) =>
            try {
                let review = value.asObject()
                addMaintainersObject(team, owners, review)
            } catch (_: Exception) { () }
        case None => ()
    }
    WritebackMaintainerContext(teamLeaderMentions: sanitizeMentionList(team.toArray()), codeownerMentions: sanitizeMentionList(owners.toArray()))
}

private func addMaintainersObject(team: ArrayList<String>, owners: ArrayList<String>, root: JsonObject): Unit {
    match (root.get("maintainers")) {
        case Some(value) =>
            try {
                let obj = value.asObject()
                addJsonStringArray(team, obj, "teamLeaders")
                addJsonStringArray(team, obj, "teamLeaderMentions")
                addJsonStringArray(owners, obj, "codeowners")
                addJsonStringArray(owners, obj, "codeownerMentions")
            } catch (_: Exception) { () }
        case None => ()
    }
}

private func addJsonStringArray(out: ArrayList<String>, root: JsonObject, key: String): Unit {
    match (root.get(key)) {
        case Some(value) =>
            try {
                let text = value.asString().getValue()
                out.add(text)
                return
            } catch (_: Exception) { () }
            try {
                for (item in value.asArray().getItems()) {
                    try { out.add(item.asString().getValue()) } catch (_: Exception) { () }
                    try {
                        let obj = item.asObject()
                        let mention = firstJsonString(obj, ["mention", "login", "username", "name"])
                        if (!mention.isEmpty()) { out.add(mention) }
                    } catch (_: Exception) { () }
                }
            } catch (_: Exception) { () }
        case None => ()
    }
}

public func parsePluginPayloadObject(payload: String, maxBytes!: Int64 = 16384): PluginPayloadParseResult {
    let normalized = payload.trimAscii()
    if (normalized.size > maxBytes) {
        return PluginPayloadParseResult(false, "invalid_payload", diagnostic: "payload_too_large")
    }
    if (normalized.isEmpty()) {
        return PluginPayloadParseResult(true, "ok", payloadObject: JsonObject())
    }
    let root = try {
        JsonValue.fromStr(normalized).asObject()
    } catch (_: Exception) {
        return PluginPayloadParseResult(false, "invalid_payload", diagnostic: "payload must be a JSON object")
    }
    PluginPayloadParseResult(true, "ok", payloadObject: root)
}

public func pluginPayloadBoolField(root: JsonObject, key: String, defaultValue!: Bool = false): PluginPayloadBoolResult {
    match (root.get(key)) {
        case Some(value) =>
            let raw = value.toJsonString().trimAscii()
            if (raw == "true") {
                return PluginPayloadBoolResult(true, "ok", value: true)
            }
            if (raw == "false") {
                return PluginPayloadBoolResult(true, "ok", value: false)
            }
            PluginPayloadBoolResult(false, "invalid_payload", diagnostic: "field ${key} must be bool")
        case None => PluginPayloadBoolResult(true, "ok", value: defaultValue)
    }
}

public func pluginPayloadStringField(root: JsonObject, key: String, defaultValue!: String = "", maxBytes!: Int64 = 4096): PluginPayloadStringResult {
    match (root.get(key)) {
        case Some(value) =>
            let text = try {
                value.asString().getValue()
            } catch (_: Exception) {
                return PluginPayloadStringResult(false, "invalid_payload", diagnostic: "field ${key} must be string")
            }
            if (text.size > maxBytes) {
                return PluginPayloadStringResult(false, "invalid_payload", diagnostic: "field ${key} exceeds ${maxBytes} bytes")
            }
            PluginPayloadStringResult(true, "ok", value: text)
        case None => PluginPayloadStringResult(true, "ok", value: defaultValue)
    }
}

private func gcmPluginResponseFrame(request: ServiceFrame, ok: Bool, status: String, payload: String): ServiceFrame {
    let normalizedPayload = if (payload.trimAscii().isEmpty()) {
        "{\"ok\":${ok},\"status\":\"${jsonEscape(status)}\"}"
    } else {
        payload
    }
    ServiceFrame(
        "response",
        "response-${request.frameId}",
        GCM_SERVICE_PLUGIN_ID,
        method: request.method,
        capabilityId: request.capabilityId,
        correlationId: request.correlationId,
        payload: normalizedPayload
    )
}

private func gcmPluginErrorFrame(frameId: String, correlationId: String, status: String, diagnostic: String): ServiceFrame {
    ServiceFrame(
        "response",
        frameId,
        GCM_SERVICE_PLUGIN_ID,
        method: "invokeCapability",
        correlationId: correlationId,
        payload: "{\"ok\":false,\"status\":\"${jsonEscape(status)}\",\"diagnostic\":\"${jsonEscape(diagnostic)}\"}"
    )
}

private func gcmScanOncePayload(result: GcmScanOnceResult, saved!: Bool = true): String {
    let status = if (saved) { result.status } else { "state_save_failed" }
    "{\"ok\":${result.ok && saved},\"status\":\"${status}\",\"accepted\":${result.accepted},\"ignored\":${result.ignored},\"emitted\":${result.emitted},\"stateSaved\":${saved}}"
}

private func gitCodeAuthPresentForPlugin(config: MonitorConfig): Bool {
    !config.gitCodeToken.isEmpty() || !config.gitCodeCookie.isEmpty() || (!config.gitCodeUsername.isEmpty() && !config.gitCodePassword.isEmpty())
}

private func pluginJoin(items: Array<String>, separator: String): String {
    var out = ""
    for (item in items) {
        if (out.isEmpty()) {
            out = item
        } else {
            out += separator + item
        }
    }
    out
}
