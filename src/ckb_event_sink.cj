package gitcodemonitor

import std.collection.ArrayList
import std.fs.{File, Path, exists}
import stdx.encoding.json.{JsonObject, JsonValue}

public class CkbEventSinkSendResult {
    public let ok: Bool
    public let status: String
    public let requestId: String
    public let dedupeKey: String
    public let errorCode: String
    public let diagnostic: String

    public init(
        ok: Bool,
        status: String,
        requestId!: String = "",
        dedupeKey!: String = "",
        errorCode!: String = "",
        diagnostic!: String = ""
    ) {
        this.ok = ok
        this.status = status
        this.requestId = requestId
        this.dedupeKey = dedupeKey
        this.errorCode = errorCode
        this.diagnostic = diagnostic
    }
}

public class CkbEventSinkClient {
    private let config: CkbEventSinkConfig
    private let sender: HttpSender

    public init(config: CkbEventSinkConfig, sender!: HttpSender = NativeHttpSender()) {
        this.config = config
        this.sender = sender
    }

    public func send(event: GitCodeRepositoryChangedEvent): CkbEventSinkSendResult {
        sendRepositoryChangedEvent(this.config, event, sender: Some<HttpSender>(this.sender))
    }
}

public func sendRepositoryChangedEvent(
    config: CkbEventSinkConfig,
    event: GitCodeRepositoryChangedEvent,
    sender!: ?HttpSender = None<HttpSender>
): CkbEventSinkSendResult {
    if (!config.enabled) {
        return CkbEventSinkSendResult(true, "disabled")
    }
    let validation = validateCkbEventSinkConfig(config)
    if (validation != "ok") {
        return CkbEventSinkSendResult(false, "permanent_failure", errorCode: validation)
    }
    let body = renderRepositoryChangedEventJson(event)
    if (body.toArray().size > config.maxRequestBytes) {
        return CkbEventSinkSendResult(false, "permanent_failure", errorCode: "request_too_large")
    }
    let headers = ArrayList<(String, String)>()
    let auth = ckbEventSinkAuthHeader(config)
    if (!auth.isEmpty()) { headers.add(("Authorization", auth)) }
    headers.add(("Content-Type", "application/json"))
    let request = HttpRequestSpec(
        "POST",
        ckbEventSinkRepositoryChangedUrl(config.endpoint),
        headers: headers.toArray(),
        body: body,
        timeoutMs: config.timeoutMs
    )
    let http = match (sender) {
        case Some(value) => value.send(request)
        case None => NativeHttpSender().send(request)
    }
    parseCkbEventSinkResponse(http)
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
        return "${base[0..base.size - 1]}/v1/events/gitcode/repository-changed"
    }
    "${base}/v1/events/gitcode/repository-changed"
}

func parseCkbEventSinkResponse(response: HttpResponseSpec): CkbEventSinkSendResult {
    let statusCode = response.statusCode
    if (statusCode == 200 || statusCode == 202) {
        let root = try {
            JsonValue.fromStr(response.body).asObject()
        } catch (_: Exception) {
            return CkbEventSinkSendResult(false, "permanent_failure", errorCode: "invalid_response")
        }
        let ok = firstJsonBool(root, ["ok"], false)
        if (!ok) {
            return CkbEventSinkSendResult(false, ckbEventSinkErrorToStatus(statusCode, response.body), errorCode: ckbEventSinkErrorCode(root, response.body))
        }
        let data = nestedObject(root, ["data", "result"])
        let intakeStatus = firstJsonString(data, ["status"]).toAsciiLower()
        let requestId = firstJsonString(data, ["requestId", "request_id"])
        let dedupeKey = firstJsonString(data, ["dedupeKey", "dedupe_key"])
        if (intakeStatus == "duplicate") {
            return CkbEventSinkSendResult(true, "duplicate", requestId: requestId, dedupeKey: dedupeKey)
        }
        return CkbEventSinkSendResult(true, "sent", requestId: requestId, dedupeKey: dedupeKey)
    }
    CkbEventSinkSendResult(false, ckbEventSinkErrorToStatus(statusCode, response.body), errorCode: ckbEventSinkErrorCodeFromBody(response.body, statusCode))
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
