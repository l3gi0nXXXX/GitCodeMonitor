package gitcodemonitor

import std.collection.*
import std.convert.Parsable
import std.env.{getProcessId, getVariable}
import std.fs.{Directory, File, Path, exists, OpenMode}
import std.net.*
import std.sync.*
import std.time.*
import stdx.log.*
import stdx.net.http.*

public class WebhookHttpServerSnapshot {
    public let listenerStatus: String
    public let bind: String
    public let startedAtMs: Int64
    public let lastRequestAtMs: Int64
    public let lastError: String
    public let acceptedCount: Int64
    public let rejectedCount: Int64
    public let lastResponseStatus: Int64
    public let lastRequestDurationMs: Int64
    public let healthzCount: Int64
    public let activeRequestCount: Int64
    public let serveWorkerDone: Bool
    public let stopBounded: Bool

    public init(
        status: String,
        bind!: String = "",
        startedAtMs!: Int64 = 0,
        lastRequestAtMs!: Int64 = 0,
        lastError!: String = "",
        acceptedCount!: Int64 = 0,
        rejectedCount!: Int64 = 0,
        lastResponseStatus!: Int64 = 0,
        lastRequestDurationMs!: Int64 = 0,
        healthzCount!: Int64 = 0,
        activeRequestCount!: Int64 = 0,
        serveWorkerDone!: Bool = true,
        stopBounded!: Bool = true
    ) {
        this.listenerStatus = status.trimAscii()
        this.bind = bind.trimAscii()
        this.startedAtMs = startedAtMs
        this.lastRequestAtMs = lastRequestAtMs
        this.lastError = lastError.trimAscii()
        this.acceptedCount = acceptedCount
        this.rejectedCount = rejectedCount
        this.lastResponseStatus = lastResponseStatus
        this.lastRequestDurationMs = lastRequestDurationMs
        this.healthzCount = healthzCount
        this.activeRequestCount = activeRequestCount
        this.serveWorkerDone = serveWorkerDone
        this.stopBounded = stopBounded
    }
}

public class WebhookHttpServerStartResult {
    public let ok: Bool
    public let status: String
    public let snapshot: WebhookHttpServerSnapshot

    public init(ok: Bool, status: String, snapshot!: WebhookHttpServerSnapshot = WebhookHttpServerSnapshot("not_started")) {
        this.ok = ok
        this.status = status.trimAscii()
        this.snapshot = snapshot
    }
}

public class WebhookHttpServerStopResult {
    public let ok: Bool
    public let status: String
    public let serverClosed: Bool
    public let workerSettled: Bool
    public let portReleased: Bool
    public let durationMs: Int64
    public let snapshot: WebhookHttpServerSnapshot

    public init(ok: Bool, status: String, serverClosed: Bool, workerSettled: Bool, durationMs: Int64, snapshot: WebhookHttpServerSnapshot, portReleased!: Bool = false) {
        this.ok = ok
        this.status = status.trimAscii()
        this.serverClosed = serverClosed
        this.workerSettled = workerSettled
        this.portReleased = portReleased
        this.durationMs = durationMs
        this.snapshot = snapshot
    }
}

public class WebhookBodyReadResult {
    public let ok: Bool
    public let status: String
    public let body: Array<Byte>

    public init(ok: Bool, status: String, body!: Array<Byte> = []) {
        this.ok = ok
        this.status = status
        this.body = body
    }
}

private class WebhookHttpServerCloseStep {
    private let server: Server
    private let beforeCloseForTest: ?() -> Unit
    private let lock = Mutex()
    private let settledCondition: Condition
    private var started: Bool = false
    private var settled: Bool = false
    private var closed: Bool = false
    private var diagnostic: String = ""
    private var worker: ?Future<Unit> = None<Future<Unit>>

    public init(server: Server, beforeCloseForTest: ?() -> Unit) {
        this.server = server
        this.beforeCloseForTest = beforeCloseForTest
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
            var closed = false
            var diagnostic = ""
            try {
                this.beforeCloseForTest?()
                this.server.close()
                closed = true
            } catch (e: Exception) {
                diagnostic = redactServicePayload(e.message).rawHash
            }
            synchronized(this.lock) {
                this.closed = closed
                this.diagnostic = diagnostic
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
                let _ = this.settledCondition.waitUntil({=> this.settled}, timeout: Duration.millisecond * timeoutMs)
            }
            (this.settled, this.closed, this.diagnostic)
        }
    }

    public func failed(): Bool {
        synchronized(this.lock) { this.settled && !this.closed }
    }
}

public class WebhookHttpServerRuntime {
    private let config: MonitorConfig
    private let queue: WebhookQueue
    private let lock = Mutex()
    private let bindLock = Mutex()
    private let bindCondition: Condition
    private let beforeCloseForTest: ?() -> Unit
    private let beforeResponseForTest: ?() -> Unit
    private let stopRequested = AtomicBool(false)
    private var server: Option<Server> = None
    private var serveWorker: Option<Future<Unit>> = None
    private var listenerStatus: String = "not_started"
    private var startedAtMs: Int64 = 0
    private var lastRequestAtMs: Int64 = 0
    private var lastError: String = ""
    private var acceptedCount: Int64 = 0
    private var rejectedCount: Int64 = 0
    private var lastResponseStatus: Int64 = 0
    private var lastRequestDurationMs: Int64 = 0
    private var healthzCount: Int64 = 0
    private var activeRequestCount: Int64 = 0
    private var serveWorkerDone: Bool = true
    private var stopBounded: Bool = true
    private var listenerGeneration: Int64 = 0
    private var stopGate: Bool = false
    private var closeStep: ?WebhookHttpServerCloseStep = None<WebhookHttpServerCloseStep>
    private var closingServer: ?Server = None<Server>
    private var bindGeneration: Int64 = 0
    private var bindStatus: String = "idle"
    private var bindDiagnostic: String = ""

    public init(
        config: MonitorConfig,
        queue: WebhookQueue,
        beforeCloseForTest!: ?() -> Unit = None<() -> Unit>,
        beforeResponseForTest!: ?() -> Unit = None<() -> Unit>
    ) {
        this.config = config
        this.queue = queue
        this.beforeCloseForTest = beforeCloseForTest
        this.beforeResponseForTest = beforeResponseForTest
        synchronized(this.bindLock) {
            this.bindCondition = this.bindLock.condition()
        }
    }

    public func start(): WebhookHttpServerStartResult {
        appendGcmListenerDiagnostic("start_enter",
            detail: "bind=${this.config.webhook.bindHost}:${this.config.webhook.port} enabled=${this.config.webhook.enabled}")
        var startedGeneration: Int64 = 0
        synchronized(this.lock) {
            if (!this.config.webhook.enabled) {
                this.listenerStatus = "disabled"
                appendGcmListenerDiagnostic("start_disabled")
                return WebhookHttpServerStartResult(false, "disabled", snapshot: this.snapshotLocked())
            }
            let validation = validateWebhookReceiverConfig(this.config.webhook)
            if (!validation.ok) {
                this.listenerStatus = "degraded"
                this.lastError = validation.status
                appendGcmListenerDiagnostic("start_config_degraded", detail: "status=${validation.status}")
                return WebhookHttpServerStartResult(false, validation.status, snapshot: this.snapshotLocked())
            }
            if (this.server.isSome()) {
                appendGcmListenerDiagnostic("start_already_started")
                let alreadyListening = this.listenerStatus == "listening"
                return WebhookHttpServerStartResult(alreadyListening,
                    if (alreadyListening) {
                        "already_started"
                    } else {
                        "starting"
                    }, snapshot: this.snapshotLocked())
            }
            if (this.stopGate) {
                return WebhookHttpServerStartResult(false, "stopping", snapshot: this.snapshotLocked())
            }
            try {
                appendGcmListenerDiagnostic("server_build_enter",
                    detail: "bind=${this.config.webhook.bindHost}:${this.config.webhook.port}")
                this.listenerGeneration++
                let generation = this.listenerGeneration
                this.beginBindAttempt(generation)
                let s = ServerBuilder()
                    .addr(this.config.webhook.bindHost)
                    .port(UInt16(this.config.webhook.port))
                    .afterBind({=> this.completeBindAttempt(generation, "bound")})
                    .build()
                s.logger.level = LogLevel.OFF
                appendGcmListenerDiagnostic("server_build_done")
                for (endpoint in this.config.webhook.endpoints) {
                    if (!endpoint.enabled) { continue }
                    s.distributor.register(endpoint.path, { ctx =>
                        this.handleHttpContext(ctx, endpoint.path)
                    })
                }
                s.distributor.register("/healthz", { ctx =>
                    this.handleHealthzContext(ctx)
                })
                this.server = Some<Server>(s)
                this.stopRequested.store(false)
                this.listenerStatus = "starting"
                this.startedAtMs = DateTime.now().toUnixTimeStamp().toMilliseconds()
                this.lastError = ""
                this.serveWorkerDone = false
                this.stopBounded = true
                appendGcmListenerDiagnostic("serve_worker_spawn")
                let worker = spawn {
                    var failed = false
                    var diagnostic = ""
                    appendGcmListenerDiagnostic("serve_worker_enter")
                    try {
                        s.serve()
                        appendGcmListenerDiagnostic("serve_returned")
                    } catch (e: Exception) {
                        appendGcmListenerDiagnostic("serve_exception", detail: "stopRequested=${this.stopRequested.load()} errorHash=${redactServicePayload(e.message).rawHash}")
                        if (!this.stopRequested.load()) {
                            failed = true
                            diagnostic = redactServicePayload(e.message).rawHash
                        }
                    }
                    this.completeBindAttempt(generation, if (failed) {
                        "failed"
                    } else {
                        "stopped"
                    }, diagnostic: diagnostic)
                    synchronized(this.lock) {
                        if (this.listenerGeneration != generation) { return }
                        this.serveWorkerDone = true
                        this.serveWorker = None<Future<Unit>>
                        this.server = None<Server>
                        if (failed) {
                            this.listenerStatus = "degraded"
                            this.lastError = diagnostic
                        } else if (this.listenerStatus == "listening") {
                            this.listenerStatus = "stopped"
                        }
                    }
                    appendGcmListenerDiagnostic("serve_worker_done", detail: "failed=${failed}")
                }
                this.serveWorker = Some<Future<Unit>>(worker)
                startedGeneration = generation
            } catch (e: Exception) {
                this.listenerStatus = "degraded"
                this.lastError = redactServicePayload(e.message).rawHash
                appendGcmListenerDiagnostic("start_bind_failed", detail: "errorHash=${this.lastError}")
                return WebhookHttpServerStartResult(false, "bind_failed", snapshot: this.snapshotLocked())
            }
        }
        let bindResult = this.waitBindAttempt(startedGeneration, 500)
        if (bindResult[0] == "bound") {
            return synchronized(this.lock) {
                if (this.listenerGeneration == startedGeneration && this.server.isSome() && !this.serveWorkerDone) {
                    this.listenerStatus = "listening"
                    appendGcmListenerDiagnostic("start_listening")
                    WebhookHttpServerStartResult(true, "listening", snapshot: this.snapshotLocked())
                } else {
                    this.listenerStatus = "degraded"
                    this.lastError = "listener_stopped_before_ready"
                    WebhookHttpServerStartResult(false, "bind_failed", snapshot: this.snapshotLocked())
                }
            }
        }
        let failedStatus = if (bindResult[0] == "pending") {
            "bind_timeout"
        } else {
            "bind_failed"
        }
        let _ = this.stop(timeoutMs: 500)
        synchronized(this.lock) {
            if (this.listenerGeneration == startedGeneration) {
                this.listenerStatus = "degraded"
                this.lastError = if (!bindResult[1].isEmpty()) {
                    bindResult[1]
                } else {
                    failedStatus
                }
            }
            WebhookHttpServerStartResult(false, failedStatus, snapshot: this.snapshotLocked())
        }
    }

    public func stop(timeoutMs!: Int64 = 500): WebhookHttpServerStopResult {
        let stopStarted = MonoTime.now()
        let deadline = stopStarted + Duration.millisecond * max(0, timeoutMs)
        let current = synchronized(this.lock) {
            let s = this.server
            let worker = this.serveWorker
            let status = this.listenerStatus
            let serveDone = this.serveWorkerDone
            let generation = this.listenerGeneration
            this.stopGate = true
            this.server = None<Server>
            if (s.isSome()) { this.closingServer = s }
            this.stopRequested.store(true)
            if (this.listenerStatus == "listening") { this.listenerStatus = "stopped" }
            let step = match ((this.closeStep, s)) {
                case (Some(existing), _) =>
                    if (existing.failed()) {
                        match (this.closingServer) {
                            case Some(value) =>
                                let created = WebhookHttpServerCloseStep(value, this.beforeCloseForTest)
                                this.closeStep = Some<WebhookHttpServerCloseStep>(created)
                                Some<WebhookHttpServerCloseStep>(created)
                            case None => Some<WebhookHttpServerCloseStep>(existing)
                        }
                    } else {
                        Some<WebhookHttpServerCloseStep>(existing)
                    }
                case (None, Some(value)) =>
                    let created = WebhookHttpServerCloseStep(value, this.beforeCloseForTest)
                    this.closeStep = Some<WebhookHttpServerCloseStep>(created)
                    Some<WebhookHttpServerCloseStep>(created)
                case (None, None) => None<WebhookHttpServerCloseStep>
            }
            (s, worker, status, serveDone, generation, step, this.closingServer.isSome())
        }
        appendGcmListenerDiagnostic("stop_enter", detail: "serverPresent=${current[0].isSome()} workerPresent=${current[1].isSome()} statusBefore=${current[2]} serveWorkerDoneBefore=${current[3]}")
        var serverClosed = current[0].isNone()
        appendGcmListenerDiagnostic("stop_server_close_enter", detail: "serverPresent=${current[0].isSome()}")
        current[5]?.start()
        let closeRemaining = max(0, (deadline - MonoTime.now()).toMilliseconds())
        let closeResult = match (current[5]) {
            case Some(step) => step.wait(closeRemaining)
            case None => (true, true, "")
        }
        serverClosed = closeResult[0] && closeResult[1]
        if (!serverClosed) {
            synchronized(this.lock) {
                if (this.listenerGeneration == current[4]) {
                    this.listenerStatus = "degraded"
                    this.lastError = if (!closeResult[0]) { "listener_close_timeout" } else { closeResult[2] }
                }
            }
        }
        let boundedTimeout = max(0, (deadline - MonoTime.now()).toMilliseconds())
        appendGcmListenerDiagnostic("stop_wait_worker_enter", detail: "timeoutMs=${boundedTimeout}")
        let bounded = this.waitServeWorkerDone(boundedTimeout)
        appendGcmListenerDiagnostic("stop_wait_worker_done", detail: "bounded=${bounded}")
        let portReleased = if (serverClosed && bounded) {
            this.verifyPortReleased(current[4], current[6], deadline)
        } else {
            false
        }
        synchronized(this.lock) {
            this.stopBounded = bounded
            if (!bounded) {
                this.lastError = "serve_worker_stop_timeout"
            }
            if (this.listenerGeneration == current[4] && serverClosed && bounded && portReleased) {
                this.closeStep = None<WebhookHttpServerCloseStep>
                this.closingServer = None<Server>
                this.stopGate = false
            }
        }
        let snapshot = this.snapshot()
        let alreadyStopped = current[0].isNone() && current[1].isNone() && current[3]
        let status = if (!serverClosed) {
            "listener_close_failed"
        } else if (!bounded) {
            "worker_stop_timeout"
        } else if (!portReleased) {
            "port_release_unverified"
        } else if (alreadyStopped) {
            "already_stopped"
        } else {
            "stopped"
        }
        WebhookHttpServerStopResult(
            serverClosed && bounded && portReleased,
            status,
            serverClosed,
            bounded,
            (MonoTime.now() - stopStarted).toMilliseconds(),
            snapshot,
            portReleased: portReleased
        )
    }

    public func snapshot(): WebhookHttpServerSnapshot {
        synchronized(this.lock) {
            this.snapshotLocked()
        }
    }

    private func handleHealthzContext(ctx: HttpContext): Unit {
        let started = DateTime.now().toUnixTimeStamp().toMilliseconds()
        synchronized(this.lock) {
            this.activeRequestCount++
        }
        this.beforeResponseForTest?()
        let response = handleWebhookHealthzRequest()
        match (this.queue.sharedHostSender()) {
            case Some(sender) =>
                let flow = sender.flow.snapshot()
                ctx.responseBuilder.header("X-Gcm-Host-Window-Count", "${flow.windowCount}")
                ctx.responseBuilder.header("X-Gcm-Host-Window-Bytes", "${flow.windowBytes}")
                ctx.responseBuilder.header("X-Gcm-Host-Deferred", "${flow.deferred}")
                ctx.responseBuilder.header("X-Gcm-Host-Deferred-Reason", flow.lastDeferredReason)
                ctx.responseBuilder.header("X-Gcm-Host-Pending", "${this.queue.hostPendingCount()}")
                ctx.responseBuilder.header("X-Gcm-Host-Retry-At-Ms", "${this.queue.hostRetryAtMs()}")
                ctx.responseBuilder.header("X-Gcm-Host-Paused-Reason", flow.pausedReason)
                ctx.responseBuilder.header("X-Gcm-Host-Oldest-Unacked-Age-Ms", "${flow.oldestUnackedAgeMs}")
            case None => ()
        }
        try {
            this.writeWebhookHttpResponse(ctx, response)
            this.finishHealthzRequest(started, response.statusCode)
        } catch (e: Exception) {
            let diagnostic = redactServicePayload(e.message).rawHash
            appendGcmListenerDiagnostic("healthz_response_exception", detail: "errorHash=${diagnostic}")
            this.finishHealthzRequest(started, 500, error: diagnostic)
        }
    }

    private func handleHttpContext(ctx: HttpContext, routePath: String): Unit {
        let started = DateTime.now().toUnixTimeStamp().toMilliseconds()
        synchronized(this.lock) {
            this.activeRequestCount++
        }
        this.beforeResponseForTest?()
        try {
            let read = readWebhookRequestBody(ctx, this.config.webhook.maxBodyBytes + 1)
            let response = if (read.ok) {
                handleWebhookHttpServerRequest(
                    this.config,
                    this.queue,
                    convertWebhookHttpRequest(
                        ctx.request.method,
                        routePath,
                        collectWebhookHeaders(ctx),
                        read.body,
                        webhookRequestRemoteAddress(ctx)
                    )
                )
            } else {
                WebhookHttpResponse(if (read.status == "payload_too_large") { 413 } else { 408 }, read.status)
            }
            this.writeWebhookHttpResponse(ctx, response)
            this.finishWebhookRequest(started, response.statusCode)
        } catch (e: Exception) {
            let diagnostic = redactServicePayload(e.message).rawHash
            appendGcmListenerDiagnostic("webhook_response_exception", detail: "route=${routePath} errorHash=${diagnostic}")
            this.finishWebhookRequest(started, 500, error: diagnostic)
        }
    }

    private func finishHealthzRequest(started: Int64, statusCode: Int64, error!: String = ""): Unit {
        let ended = DateTime.now().toUnixTimeStamp().toMilliseconds()
        synchronized(this.lock) {
            this.lastRequestAtMs = ended
            this.lastResponseStatus = statusCode
            this.lastRequestDurationMs = if (ended >= started) { ended - started } else { 0 }
            if (!error.isEmpty()) { this.lastError = error }
            this.healthzCount++
            if (this.activeRequestCount > 0) { this.activeRequestCount-- }
        }
    }

    private func finishWebhookRequest(started: Int64, statusCode: Int64, error!: String = ""): Unit {
        let ended = DateTime.now().toUnixTimeStamp().toMilliseconds()
        synchronized(this.lock) {
            this.lastRequestAtMs = ended
            this.lastResponseStatus = statusCode
            this.lastRequestDurationMs = if (ended >= started) { ended - started } else { 0 }
            if (!error.isEmpty()) { this.lastError = error }
            if (statusCode >= 200 && statusCode < 300) {
                this.acceptedCount++
            } else {
                this.rejectedCount++
            }
            if (this.activeRequestCount > 0) { this.activeRequestCount-- }
        }
    }

    private func writeWebhookHttpResponse(ctx: HttpContext, response: WebhookHttpResponse): Unit {
        ctx.responseBuilder.status(UInt16(response.statusCode))
        for ((key, value) in webhookHttpResponseWireHeaders(response)) {
            ctx.responseBuilder.header(key, value)
        }
        ctx.responseBuilder.body(response.body)
    }

    private func snapshotLocked(): WebhookHttpServerSnapshot {
        WebhookHttpServerSnapshot(
            this.listenerStatus,
            bind: "${this.config.webhook.bindHost}:${this.config.webhook.port}",
            startedAtMs: this.startedAtMs,
            lastRequestAtMs: this.lastRequestAtMs,
            lastError: this.lastError,
            acceptedCount: this.acceptedCount,
            rejectedCount: this.rejectedCount,
            lastResponseStatus: this.lastResponseStatus,
            lastRequestDurationMs: this.lastRequestDurationMs,
            healthzCount: this.healthzCount,
            activeRequestCount: this.activeRequestCount,
            serveWorkerDone: this.serveWorkerDone,
            stopBounded: this.stopBounded
        )
    }

    private func waitServeWorkerDone(timeoutMs: Int64): Bool {
        let boundedTimeout = max(0, timeoutMs)
        if (boundedTimeout == 0) {
            return synchronized(this.lock) { this.serveWorkerDone }
        }
        let deadline = MonoTime.now() + Duration.millisecond * boundedTimeout
        while (MonoTime.now() <= deadline) {
            let done = synchronized(this.lock) {
                this.serveWorkerDone
            }
            if (done) { return true }
            sleep(Duration.millisecond * 5)
        }
        synchronized(this.lock) {
            this.serveWorkerDone
        }
    }

    private func beginBindAttempt(generation: Int64): Unit {
        synchronized(this.bindLock) {
            this.bindGeneration = generation
            this.bindStatus = "pending"
            this.bindDiagnostic = ""
        }
    }

    private func completeBindAttempt(generation: Int64, status: String, diagnostic!: String = ""): Unit {
        synchronized(this.bindLock) {
            if (this.bindGeneration != generation || this.bindStatus != "pending") {
                return
            }
            this.bindStatus = status
            this.bindDiagnostic = diagnostic
            this.bindCondition.notifyAll()
        }
    }

    private func waitBindAttempt(generation: Int64, timeoutMs: Int64): (String, String) {
        synchronized(this.bindLock) {
            if (this.bindGeneration == generation && this.bindStatus == "pending" && timeoutMs > 0) {
                let _ = this
                    .bindCondition
                    .waitUntil(
                        {=> this.bindGeneration != generation || this.bindStatus != "pending"},
                        timeout: Duration.millisecond * timeoutMs
                    )
            }
            if (this.bindGeneration != generation) {
                return ("superseded", "")
            }
            (this.bindStatus, this.bindDiagnostic)
        }
    }

    private func verifyPortReleased(expectedGeneration: Int64, hadServer: Bool, deadline: MonoTime): Bool {
        if (!hadServer || !this.config.webhook.enabled) { return true }
        let host = this.config.webhook.bindHost.trimAscii()
        if (host != "127.0.0.1" && host != "localhost" && host != "::1") { return false }
        while (MonoTime.now() < deadline) {
            let identityMatches = synchronized(this.lock) {
                this.listenerGeneration == expectedGeneration && this.stopGate && this.server.isNone()
            }
            if (!identityMatches) { return false }
            var rebound = false
            try (socket = TcpServerSocket(bindAt: IPSocketAddress(host, UInt16(this.config.webhook.port)))) {
                socket.bind()
                rebound = true
            } catch (_: Exception) {
                rebound = false
            }
            if (rebound) {
                return synchronized(this.lock) {
                    this.listenerGeneration == expectedGeneration && this.stopGate && this.server.isNone()
                }
            }
            let remainingMs = max(0, (deadline - MonoTime.now()).toMilliseconds())
            if (remainingMs <= 0) { break }
            try { sleep(Duration.millisecond * min(5, remainingMs)) } catch (_: Exception) { () }
        }
        false
    }
}

private func appendGcmListenerDiagnostic(phase: String, detail!: String = ""): Unit {
    appendGcmRuntimeDiagnostic(phase, detail: detail)
}

public func appendGcmRuntimeDiagnostic(phase: String, detail!: String = ""): Unit {
    let path = gcmRuntimeDiagnosticPath()
    if (path.isEmpty()) { return }
    let safePhase = phase.trimAscii()
    if (safePhase.isEmpty()) { return }
    let safeDetail = redactServicePayload(detail.trimAscii()).text
    let nowMs = DateTime.now().toUnixTimeStamp().toMilliseconds()
    let line = if (safeDetail.isEmpty()) {
        "${nowMs} pid=${getProcessId()} phase=${safePhase}\n"
    } else {
        "${nowMs} pid=${getProcessId()} phase=${safePhase} ${safeDetail}\n"
    }
    try {
        let target = Path(path)
        let parent = target.parent
        if (!exists(parent)) { Directory.create(parent, recursive: true) }
        try (file = File(target, OpenMode.Append)) {
            file.write(line.toArray())
        }
    } catch (_: Exception) {
        ()
    }
}

private func gcmRuntimeDiagnosticPath(): String {
    let configuredLeasePath = match (gcmPluginMainDebugEnv("METIS_SERVICE_PLUGIN_LEASE_PATH")) {
        case Some(value) => Some<String>(value)
        case None => getVariable("METIS_SERVICE_PLUGIN_LEASE_PATH")
    }
    let leasePath = match (configuredLeasePath) {
        case Some(value) => value.trimAscii()
        case None => ""
    }
    if (leasePath.isEmpty()) { return "" }
    try {
        Path(leasePath).parent.join("listener-diagnostics.log").toString()
    } catch (_: Exception) {
        ""
    }
}

public func convertWebhookHttpRequest(method: String, path: String, headers: Array<(String, String)>, body: Array<Byte>, remoteAddr: String): WebhookHttpRequest {
    WebhookHttpRequest(method.trimAscii(), path.trimAscii(), headers, body, remoteAddr.trimAscii())
}

public func handleWebhookHttpServerRequest(config: MonitorConfig, queue: WebhookQueue, request: WebhookHttpRequest): WebhookHttpResponse {
    handleGitCodeWebhookRequest(config, request, queue)
}

public func handleWebhookHealthzRequest(): WebhookHttpResponse {
    WebhookHttpResponse(200, "ok")
}

public func webhookHttpResponseWireHeaders(response: WebhookHttpResponse): Array<(String, String)> {
    let headers = ArrayList<(String, String)>()
    var hasConnection = false
    var hasContentLength = false
    for ((key, value) in response.headers) {
        let lower = key.trimAscii().toAsciiLower()
        if (lower == "connection") { hasConnection = true }
        if (lower == "content-length") { hasContentLength = true }
        headers.add((key, value))
    }
    if (!hasConnection) { headers.add(("Connection", "close")) }
    if (!hasContentLength) { headers.add(("Content-Length", "${response.body.toArray().size}")) }
    headers.toArray()
}

public func collectWebhookHeaders(ctx: HttpContext): Array<(String, String)> {
    let names = [
        "Content-Type",
        "content-type",
        "X-GitCode-Token",
        "x-gitcode-token",
        "X-GitCode-Event",
        "x-gitcode-event",
        "X-GitCode-Delivery",
        "x-gitcode-delivery",
        "X-Gitlab-Event",
        "x-gitlab-event",
        "X-Gitlab-Delivery",
        "x-gitlab-delivery",
        "X-Gitee-Event",
        "x-gitee-event",
        "X-Gitee-Delivery",
        "x-gitee-delivery",
        "X-Request-Id",
        "x-request-id",
        "X-Forwarded-For",
        "x-forwarded-for",
        "X-Real-IP",
        "x-real-ip",
        "Content-Length",
        "content-length"
    ]
    let headers = ArrayList<(String, String)>()
    for (name in names) {
        let value = ctx.request.headers.getFirst(name) ?? ""
        if (!value.isEmpty()) {
            headers.add((name, value))
        }
    }
    headers.toArray()
}

public func webhookRequestRemoteAddress(ctx: HttpContext): String {
    (ctx
        .request
        .headers
        .getFirst("X-Forwarded-For") ?? ctx
        .request
        .headers
        .getFirst("x-forwarded-for") ?? ctx
        .request
        .headers
        .getFirst("X-Real-IP") ?? ctx
        .request
        .headers
        .getFirst("x-real-ip") ?? "")
        .trimAscii()
}

public func readWebhookRequestBody(ctx: HttpContext, maxBytes: Int64): WebhookBodyReadResult {
    try {
        let contentLength = ctx.request.headers.getFirst("Content-Length") ?? ctx.request.headers.getFirst("content-length") ?? ""
        if (!contentLength.trimAscii().isEmpty()) {
            let declared = try {
                Int64.parse(contentLength.trimAscii())
            } catch (_: Exception) {
                return WebhookBodyReadResult(false, "malformed_content_length")
            }
            if (maxBytes > 0 && declared > maxBytes) {
                return WebhookBodyReadResult(false, "payload_too_large")
            }
        }
        let output = ArrayList<Byte>()
        let buffer = Array<Byte>(8192, repeat: 0)
        var chunks: Int64 = 0
        let maxChunks = if (maxBytes <= 0) { 4096 } else { (maxBytes / 8192) + 2 }
        while (true) {
            let n = ctx.request.body.read(buffer)
            if (n <= 0) { break }
            chunks++
            if (chunks > maxChunks) {
                return WebhookBodyReadResult(false, "body_read_chunk_limit")
            }
            if (maxBytes > 0 && Int64(output.size) + Int64(n) > maxBytes) {
                return WebhookBodyReadResult(false, "payload_too_large")
            }
            output.add(all: buffer[..n])
        }
        WebhookBodyReadResult(true, "ok", body: output.toArray())
    } catch (_: Exception) {
        WebhookBodyReadResult(false, "body_read_failed")
    }
}
