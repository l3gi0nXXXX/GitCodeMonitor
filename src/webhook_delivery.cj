package gitcodemonitor

import stdx.encoding.json.{JsonInt, JsonObject, JsonString, JsonValue}

public class GitCodeWebhookDelivery {
    public let deliveryId: String
    public let endpointId: String
    public let eventName: String
    public let receivedAtMs: Int64
    public let bodyHash: String
    public let payloadPath: String
    public let status: String
    public let attempts: Int64
    public let lastError: String
    public let nextAttemptAtMs: Int64
    public let sourceIpHash: String
    public let processedEventId: String
    public let hostFramePath: String
    public let hostEventId: String
    public let admissionAttempt: Int64
    public let admissionToken: String
    public let admissionState: String
    public let admittedSessionId: String

    public init(
        deliveryId: String,
        endpointId: String,
        eventName: String,
        receivedAtMs: Int64,
        bodyHash: String,
        payloadPath: String,
        status: String,
        attempts: Int64,
        lastError: String,
        nextAttemptAtMs: Int64,
        sourceIpHash: String,
        processedEventId!: String = "",
        hostFramePath!: String = "",
        hostEventId!: String = "",
        admissionAttempt!: Int64 = 0,
        admissionToken!: String = "",
        admissionState!: String = "",
        admittedSessionId!: String = ""
    ) {
        this.deliveryId = deliveryId
        this.endpointId = endpointId
        this.eventName = eventName
        this.receivedAtMs = receivedAtMs
        this.bodyHash = bodyHash
        this.payloadPath = payloadPath
        this.status = status
        this.attempts = attempts
        this.lastError = lastError
        this.nextAttemptAtMs = nextAttemptAtMs
        this.sourceIpHash = sourceIpHash
        this.processedEventId = processedEventId
        this.hostFramePath = hostFramePath
        this.hostEventId = hostEventId
        this.admissionAttempt = admissionAttempt
        this.admissionToken = admissionToken
        this.admissionState = admissionState
        this.admittedSessionId = admittedSessionId
    }

    public func withStatus(status: String, attempts!: Int64 = this.attempts, lastError!: String = this.lastError, nextAttemptAtMs!: Int64 = this.nextAttemptAtMs, processedEventId!: String = this.processedEventId, hostFramePath!: String = this.hostFramePath, hostEventId!: String = this.hostEventId, admissionAttempt!: Int64 = this.admissionAttempt, admissionToken!: String = this.admissionToken, admissionState!: String = this.admissionState, admittedSessionId!: String = this.admittedSessionId): GitCodeWebhookDelivery {
        GitCodeWebhookDelivery(deliveryId, endpointId, eventName, receivedAtMs, bodyHash, payloadPath, status, attempts, lastError, nextAttemptAtMs, sourceIpHash, processedEventId: processedEventId, hostFramePath: hostFramePath, hostEventId: hostEventId, admissionAttempt: admissionAttempt, admissionToken: admissionToken, admissionState: admissionState, admittedSessionId: admittedSessionId)
    }
}

public func webhookDeliveryToJson(delivery: GitCodeWebhookDelivery): JsonObject {
    let obj = JsonObject()
    obj.put("deliveryId", JsonString(delivery.deliveryId))
    obj.put("endpointId", JsonString(delivery.endpointId))
    obj.put("eventName", JsonString(delivery.eventName))
    obj.put("receivedAtMs", JsonInt(delivery.receivedAtMs))
    obj.put("bodyHash", JsonString(delivery.bodyHash))
    obj.put("payloadPath", JsonString(delivery.payloadPath))
    obj.put("status", JsonString(delivery.status))
    obj.put("attempts", JsonInt(delivery.attempts))
    obj.put("lastError", JsonString(redactSecrets(redactUrl(delivery.lastError))))
    obj.put("nextAttemptAtMs", JsonInt(delivery.nextAttemptAtMs))
    obj.put("sourceIpHash", JsonString(delivery.sourceIpHash))
    obj.put("processedEventId", JsonString(delivery.processedEventId))
    obj.put("hostFramePath", JsonString(delivery.hostFramePath))
    obj.put("hostEventId", JsonString(delivery.hostEventId))
    obj.put("admissionAttempt", JsonInt(delivery.admissionAttempt))
    obj.put("admissionToken", JsonString(delivery.admissionToken))
    obj.put("admissionState", JsonString(delivery.admissionState))
    obj.put("admittedSessionId", JsonString(delivery.admittedSessionId))
    obj
}

public func webhookDeliveryFromJson(text: String): GitCodeWebhookDelivery {
    let obj = JsonValue.fromStr(text).asObject()
    GitCodeWebhookDelivery(
        readJsonString(obj, "deliveryId"),
        readJsonString(obj, "endpointId"),
        readJsonString(obj, "eventName"),
        readJsonInt(obj, "receivedAtMs"),
        readJsonString(obj, "bodyHash"),
        readJsonString(obj, "payloadPath"),
        readJsonString(obj, "status"),
        readJsonInt(obj, "attempts"),
        readJsonString(obj, "lastError"),
        readJsonInt(obj, "nextAttemptAtMs"),
        readJsonString(obj, "sourceIpHash"),
        processedEventId: readJsonString(obj, "processedEventId"),
        hostFramePath: readJsonString(obj, "hostFramePath"),
        hostEventId: readJsonString(obj, "hostEventId"),
        admissionAttempt: readJsonInt(obj, "admissionAttempt"),
        admissionToken: readJsonString(obj, "admissionToken"),
        admissionState: readJsonString(obj, "admissionState"),
        admittedSessionId: readJsonString(obj, "admittedSessionId")
    )
}

public func sanitizeDeliveryIdForPath(deliveryId: String): String {
    var out = ""
    for (r in deliveryId.runes()) {
        let ok = (r >= r'a' && r <= r'z') || (r >= r'A' && r <= r'Z') || (r >= r'0' && r <= r'9') || r == r'.' || r == r'_' || r == r'-'
        out += if (ok) { String([r]) } else { "_" }
        if (out.toRuneArray().size >= 160) { break }
    }
    if (out.trimAscii().isEmpty()) { "delivery" } else { out }
}
