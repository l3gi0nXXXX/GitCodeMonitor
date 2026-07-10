package gitcodemonitor

import std.collection.ArrayList
import std.fs.{File, Path, exists}
import std.time.DateTime
import stdx.encoding.json.{JsonObject, JsonValue}

public const CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH: String = "/v1/events/gitcode/repository-changed"

public class CkbEventSinkSendResult {
    public let ok: Bool
    public let status: String
    public let requestId: String
    public let dedupeKey: String
    public let errorCode: String
    public let diagnostic: String
    public let method: String
    public let path: String
    public let statusCode: Int64
    public let durationMs: Int64

    public init(
        ok: Bool,
        status: String,
        requestId!: String = "",
        dedupeKey!: String = "",
        errorCode!: String = "",
        diagnostic!: String = "",
        method!: String = "",
        path!: String = "",
        statusCode!: Int64 = 0,
        durationMs!: Int64 = 0
    ) {
        this.ok = ok
        this.status = status
        this.requestId = requestId
        this.dedupeKey = dedupeKey
        this.errorCode = errorCode
        this.diagnostic = diagnostic
        this.method = method.trimAscii().toAsciiUpper()
        this.path = path.trimAscii()
        this.statusCode = statusCode
        this.durationMs = durationMs
    }
}

public class CkbEventSinkClient {
    private let config: CkbEventSinkConfig
    private let sender: HttpSender
    public let senderKind: String

    public init(config: CkbEventSinkConfig, sender!: ?HttpSender = None<HttpSender>, pluginStdioMode!: Bool = false) {
        this.config = config
        this.senderKind = match (sender) {
            case Some(_) => "injected"
            case None => ckbEventSinkDefaultHttpTransport(pluginStdioMode: pluginStdioMode)
        }
        this.sender = match (sender) {
            case Some(value) => value
            case None => buildCkbEventSinkDefaultSender(pluginStdioMode: pluginStdioMode)
        }
    }

    public func send(event: GitCodeRepositoryChangedEvent): CkbEventSinkSendResult {
        sendRepositoryChangedEvent(this.config, event, sender: Some<HttpSender>(this.sender))
    }
}

public func sendRepositoryChangedEvent(
    config: CkbEventSinkConfig,
    event: GitCodeRepositoryChangedEvent,
    sender!: ?HttpSender = None<HttpSender>,
    pluginStdioMode!: Bool = false
): CkbEventSinkSendResult {
    let method = "POST"
    let path = CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH
    let startedAtMs = ckbEventSinkNowMillis()
    try {
        if (!config.enabled) {
            return CkbEventSinkSendResult(true, "disabled", method: method, path: path)
        }
        let validation = validateCkbEventSinkConfig(config)
        if (validation != "ok") {
            return CkbEventSinkSendResult(false, "permanent_failure", errorCode: validation, method: method, path: path)
        }
        let body = renderRepositoryChangedEventJson(event)
        if (body.toArray().size > config.maxRequestBytes) {
            return CkbEventSinkSendResult(false, "permanent_failure", errorCode: "request_too_large", method: method, path: path)
        }
        let headers = ArrayList<(String, String)>()
        let auth = ckbEventSinkAuthHeader(config)
        if (!auth.isEmpty()) { headers.add(("Authorization", auth)) }
        headers.add(("Content-Type", "application/json"))
        let request = HttpRequestSpec(
            method,
            ckbEventSinkRepositoryChangedUrl(config.endpoint),
            headers: headers.toArray(),
            body: body,
            timeoutMs: config.timeoutMs
        )
        let http = match (sender) {
            case Some(value) => value.send(request)
            case None => buildCkbEventSinkDefaultSender(pluginStdioMode: pluginStdioMode).send(request)
        }
        parseCkbEventSinkResponse(http, method: method, path: path, durationMs: ckbEventSinkNowMillis() - startedAtMs)
    } catch (e: Exception) {
        CkbEventSinkSendResult(
            false,
            "transient_failure",
            errorCode: "transport_exception",
            diagnostic: ckbEventSinkSafeDiagnostic(e.message),
            method: method,
            path: path,
            durationMs: ckbEventSinkNowMillis() - startedAtMs
        )
    }
}

public func ckbEventSinkDefaultHttpTransport(pluginStdioMode!: Bool = false): String {
    if (pluginStdioMode) { "curl" } else { "native" }
}

private func buildCkbEventSinkDefaultSender(pluginStdioMode!: Bool = false): HttpSender {
    if (ckbEventSinkDefaultHttpTransport(pluginStdioMode: pluginStdioMode) == "curl") {
        return CurlHttpSender()
    }
    NativeHttpSender()
}

public func ckbEventSinkAuthHeader(config: CkbEventSinkConfig): String {
    let tokenPath = config.tokenFile.trimAscii()
    if (tokenPath.isEmpty()) { return "" }
    if (!exists(Path(tokenPath))) { return "" }
    let token = try {
        String.fromUtf8(File.readFrom(Path(tokenPath))).trimAscii()
    } catch (_: Exception) {
        ""
    }
    if (token.isEmpty()) { "" } else { "Bearer ${token}" }
}

public func ckbEventSinkErrorToStatus(statusCode: Int64, body: String): String {
    if (statusCode == 408 || statusCode == 429 || statusCode == 598 || statusCode == 599 || statusCode >= 500) {
        return "transient_failure"
    }
    if (statusCode == 400 || statusCode == 401 || statusCode == 403) {
        return "permanent_failure"
    }
    let lower = body.toAsciiLower()
    if (lower.contains("timeout") || lower.contains("temporar") || lower.contains("unavailable")) {
        return "transient_failure"
    }
    "permanent_failure"
}

func ckbEventSinkRepositoryChangedUrl(endpoint: String): String {
    let base = endpoint.trimAscii()
    if (base.endsWith("/")) {
        return "${ckbEventSinkTrimOneTrailingSlash(base)}${CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH}"
    }
    "${base}${CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH}"
}

private func ckbEventSinkTrimOneTrailingSlash(value: String): String {
    let runes = value.toRuneArray()
    if (runes.size == 0 || runes[runes.size - 1] != r'/') { return value }
    String(runes[0..runes.size - 1])
}

func parseCkbEventSinkResponse(response: HttpResponseSpec, method!: String = "", path!: String = "", durationMs!: Int64 = 0): CkbEventSinkSendResult {
    let statusCode = response.statusCode
    if (statusCode == 200 || statusCode == 202) {
        let root = try {
            JsonValue.fromStr(response.body).asObject()
        } catch (_: Exception) {
            return CkbEventSinkSendResult(false, "permanent_failure", errorCode: "invalid_response", method: method, path: path, statusCode: statusCode, durationMs: durationMs)
        }
        let ok = firstJsonBool(root, ["ok"], false)
        if (!ok) {
            return CkbEventSinkSendResult(false, ckbEventSinkErrorToStatus(statusCode, response.body), errorCode: ckbEventSinkErrorCode(root, response.body), method: method, path: path, statusCode: statusCode, durationMs: durationMs)
        }
        let data = nestedObject(root, ["data", "result"])
        let intakeStatus = firstJsonString(data, ["status"]).toAsciiLower()
        let requestId = firstJsonString(data, ["requestId", "request_id"])
        let dedupeKey = firstJsonString(data, ["dedupeKey", "dedupe_key"])
        if (intakeStatus == "duplicate") {
            return CkbEventSinkSendResult(true, "duplicate", requestId: requestId, dedupeKey: dedupeKey, method: method, path: path, statusCode: statusCode, durationMs: durationMs)
        }
        return CkbEventSinkSendResult(true, "sent", requestId: requestId, dedupeKey: dedupeKey, method: method, path: path, statusCode: statusCode, durationMs: durationMs)
    }
    CkbEventSinkSendResult(false, ckbEventSinkErrorToStatus(statusCode, response.body), errorCode: ckbEventSinkErrorCodeFromBody(response.body, statusCode), method: method, path: path, statusCode: statusCode, durationMs: durationMs)
}

private func ckbEventSinkNowMillis(): Int64 {
    DateTime.now().toUnixTimeStamp().toMilliseconds()
}

public func ckbEventSinkSafeDiagnostic(message: String): String {
    redactServicePayload(message).rawHash
}

func ckbEventSinkErrorCode(root: JsonObject, body: String): String {
    let error = nestedObject(root, ["error"])
    let code = firstJsonString(error, ["code"])
    if (!code.isEmpty()) { return code }
    ckbEventSinkErrorCodeFromBody(body, 0)
}

func ckbEventSinkErrorCodeFromBody(body: String, statusCode: Int64): String {
    let root = try {
        JsonValue.fromStr(body).asObject()
    } catch (_: Exception) {
        if (statusCode == 599 || body.toAsciiLower().contains("timeout")) { return "timeout" }
        return if (statusCode > 0) { "http_${statusCode}" } else { "ckb.event_sink_error" }
    }
    let error = nestedObject(root, ["error"])
    let code = firstJsonString(error, ["code"])
    if (!code.isEmpty()) { return code }
    if (statusCode > 0) { "http_${statusCode}" } else { "ckb.event_sink_error" }
}
