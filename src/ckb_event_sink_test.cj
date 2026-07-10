package gitcodemonitor

import std.collection.ArrayList
import std.fs.{Directory, File, Path, remove}
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

private class ThrowingCkbHttpSender <: HttpSender {
    public let requests = ArrayList<HttpRequestSpec>()
    public init() {}
    public func send(request: HttpRequestSpec): HttpResponseSpec {
        requests.add(request)
        throw Exception("Authorization: Bearer secret-token timeout /Users/alice/.metis 中文🚀")
    }
}

@Test
public class CkbEventSinkTest {
    private func tempDir(name: String): Path {
        let dir = Path("/tmp").join("${name}-${DateTime.now().toUnixTimeStamp().toNanoseconds()}")
        Directory.create(dir, recursive: true)
        dir
    }

    private func event(changedFilesUnavailable!: Bool = false): GitCodeRepositoryChangedEvent {
        GitCodeRepositoryChangedEvent(
            GITCODE_REPOSITORY_CHANGED_CONTRACT_VERSION,
            "gitcode:Cangjie/cangjie_tools:pr:9:repository_changed",
            "delivery-9",
            "Cangjie/cangjie_tools",
            "gitcode",
            "merge_request",
            "merge",
            "merged",
            "9",
            "feature/ckb",
            "main",
            "refs/heads/main",
            "abc123",
            if (changedFilesUnavailable) { [] } else { ["src/main.cj"] },
            false,
            changedFilesUnavailable,
            "https://gitcode.com/Cangjie/cangjie_tools/pulls/9",
            "pr_merged"
        )
    }

    @TestCase
    public func gcm1Ut003RenderRepositoryChangedEventJsonIsSafeAndComplete(): Unit {
        // GCM1-UT-003
        let payload = renderRepositoryChangedEventJson(event(changedFilesUnavailable: true))
        let root = JsonValue.fromStr(payload).asObject()
        @Expect(firstJsonString(root, ["contractVersion"]), GITCODE_REPOSITORY_CHANGED_CONTRACT_VERSION)
        @Expect(firstJsonString(root, ["repo"]), "Cangjie/cangjie_tools")
        @Expect(firstJsonString(root, ["prNumber"]), "9")
        @Expect(firstJsonString(root, ["reason"]), "pr_merged")
        @Expect(payload.contains("\"changedFilesUnavailable\":true"), true)
        @Expect(payload.contains("src/main.cj"), false)
        @Expect(payload.contains("/Users/"), false)
        @Expect(payload.contains("token="), false)
        @Expect(payload.contains("\"Authorization\""), false)
    }

    @TestCase
    public func ckbEventSinkBuildsAuthorizedPostAndMapsAcceptedDuplicate(): Unit {
        let dir = tempDir("gcm1-ckb-sink")
        let tokenPath = dir.join("event-token.txt")
        File.writeTo(tokenPath, "sink-token\n".toArray())
        let config = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", tokenFile: tokenPath.toString(), timeoutMs: 1500, maxRequestBytes: 8192)
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(202, body: "{\"ok\":true,\"data\":{\"status\":\"accepted\",\"requestId\":\"req-1\",\"dedupeKey\":\"repo:9\"}}"))
        sender.enqueue(HttpResponseSpec(200, body: "{\"ok\":true,\"data\":{\"status\":\"duplicate\",\"requestId\":\"req-2\",\"dedupeKey\":\"repo:9\"}}"))

        let sent = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let duplicate = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))

        @Expect(sent.ok, true)
        @Expect(sent.status, "sent")
        @Expect(sent.requestId, "req-1")
        @Expect(duplicate.ok, true)
        @Expect(duplicate.status, "duplicate")
        @Expect(sender.requests.size, 2)
        @Expect(sender.requests[0].method, "POST")
        @Expect(sender.requests[0].url, "http://127.0.0.1:18890/v1/events/gitcode/repository-changed")
        @Expect(sender.requests[0].headers[0][0], "Authorization")
        @Expect(sender.requests[0].headers[0][1], "Bearer sink-token")
        @Expect(sender.requests[0].body.contains("\"contractVersion\""), true)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ckbEventSinkSenderExceptionIsTransientFailure(): Unit {
        // T0-U1, T0-B1, T1-U1, T3-B1
        let config = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let sender = ThrowingCkbHttpSender()

        let first = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let second = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let third = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))

        for (result in [first, second, third]) {
            @Expect(result.ok, false)
            @Expect(result.status, "transient_failure")
            @Expect(result.errorCode, "transport_exception")
            @Expect(result.method, "POST")
            @Expect(result.path, CKB_EVENT_SINK_REPOSITORY_CHANGED_PATH)
            @Expect(result.diagnostic.contains("secret-token"), false)
            @Expect(result.diagnostic.contains("Authorization"), false)
            @Expect(result.diagnostic.contains("/Users/alice"), false)
        }
        @Expect(sender.requests.size, 3)
    }

    @TestCase
    public func ckbEventSinkUtf8UrlTokenAndMalformedJsonStayControlled(): Unit {
        // T1-U2, T1-B1, T1-B2
        let dir = tempDir("gcm1-ckb-utf8")
        let tokenDir = dir.join("token-dir")
        Directory.create(tokenDir, recursive: true)
        let config = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890/路径🚀/", tokenFile: tokenDir.toString())
        @Expect(ckbEventSinkRepositoryChangedUrl(config.endpoint), "http://127.0.0.1:18890/路径🚀/v1/events/gitcode/repository-changed")
        @Expect(ckbEventSinkAuthHeader(config), "")

        let emptyToken = dir.join("empty-token.txt")
        File.writeTo(emptyToken, "\n".toArray())
        @Expect(ckbEventSinkAuthHeader(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", tokenFile: emptyToken.toString())), "")
        @Expect(ckbEventSinkAuthHeader(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", tokenFile: dir.join("missing-token.txt").toString())), "")

        let sender = FakeHttpSender()
        sender.nextResponse = HttpResponseSpec(202, body: "{ malformed json 中文🚀")
        let malformed = sendRepositoryChangedEvent(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890"), event(), sender: Some<HttpSender>(sender))
        @Expect(malformed.ok, false)
        @Expect(malformed.status, "permanent_failure")
        @Expect(malformed.errorCode, "invalid_response")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ckbEventSinkMapsPermanentAndTransientFailures(): Unit {
        let config = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        let sender = FakeHttpSender()
        sender.enqueue(HttpResponseSpec(400, body: "{\"ok\":false,\"error\":{\"code\":\"ckb.bad_request\"}}"))
        sender.enqueue(HttpResponseSpec(401, body: "{\"ok\":false,\"error\":{\"code\":\"ckb.unauthorized\"}}"))
        sender.enqueue(HttpResponseSpec(503, body: "{\"ok\":false,\"error\":{\"code\":\"ckb.unavailable\"}}"))
        sender.enqueue(HttpResponseSpec(599, body: "transport_error: timeout"))

        let bad = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let unauthorized = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let unavailable = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))
        let timeout = sendRepositoryChangedEvent(config, event(), sender: Some<HttpSender>(sender))

        @Expect(bad.ok, false)
        @Expect(bad.status, "permanent_failure")
        @Expect(bad.errorCode, "ckb.bad_request")
        @Expect(unauthorized.status, "permanent_failure")
        @Expect(unavailable.status, "transient_failure")
        @Expect(timeout.status, "transient_failure")
    }

    @TestCase
    public func ckbEventSinkRetryConfigDefaultsParsingAndBackoffValidate(): Unit {
        // T2-U1, T2-B1
        let config = CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890")
        @Expect(config.initialRetryMs, 60000)
        @Expect(config.maxRetryMs, 1800000)
        @Expect(config.maxAttempts, 10)
        @Expect(config.circuitBreakAfter, 5)
        @Expect(config.circuitOpenMs, 300000)
        @Expect(config.probeAfterMs, 60000)
        @Expect(ckbEventSinkNextRetryAt(1000, 0, config), 61000)
        @Expect(ckbEventSinkNextRetryAt(1000, 1, config), 121000)
        @Expect(ckbEventSinkNextRetryAt(1000, 2, config), 241000)
        @Expect(ckbEventSinkNextRetryAt(1000, 10, config), 1801000)

        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", initialRetryMs: 999)), "initialRetryMs")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", initialRetryMs: 60000, maxRetryMs: 30000)), "maxRetryMs")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", maxAttempts: 0)), "maxAttempts")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", circuitBreakAfter: 0)), "circuitBreakAfter")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", probeAfterMs: 999)), "probeAfterMs")

        let dir = tempDir("gcm1-ckb-retry-config")
        let path = dir.join("gcm.json")
        File.writeTo(path, ("{" +
            "\"gitcode\":{\"ckbEventSink\":{\"enabled\":true,\"endpoint\":\"http://127.0.0.1:18890\",\"initialRetryMs\":2000,\"maxRetryMs\":8000,\"maxAttempts\":3,\"circuitBreakAfter\":2,\"circuitOpenMs\":7000,\"probeAfterMs\":3000}}" +
        "}").toArray())
        let loaded = loadConfig(path: path.toString())
        @Expect(loaded.ckbEventSink.initialRetryMs, 2000)
        @Expect(loaded.ckbEventSink.maxRetryMs, 8000)
        @Expect(loaded.ckbEventSink.maxAttempts, 3)
        @Expect(loaded.ckbEventSink.circuitBreakAfter, 2)
        @Expect(loaded.ckbEventSink.circuitOpenMs, 7000)
        @Expect(loaded.ckbEventSink.probeAfterMs, 3000)
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }

    @TestCase
    public func ckbEventSinkConfigDefaultsDisabledAndValidatesLocalEndpoint(): Unit {
        let disabled = defaultConfig()
        @Expect(disabled.ckbEventSink.enabled, false)
        @Expect(validateCkbEventSinkConfig(disabled.ckbEventSink), "ok")

        let dir = tempDir("gcm1-ckb-config")
        let path = dir.join("gcm.json")
        File.writeTo(path, ("{" +
            "\"ckbEventSink\":{\"enabled\":true,\"endpoint\":\"http://127.0.0.1:18890\",\"tokenFile\":\"${dir.join("token.txt").toString()}\",\"timeoutMs\":1500,\"maxRequestBytes\":4096,\"retryTransient\":false}," +
            "\"gitcode\":{\"ckbEventSink\":{\"enabled\":true,\"endpoint\":\"http://127.0.0.1:18891\",\"timeoutMs\":2000}}" +
        "}").toArray())
        let loaded = loadConfig(path: path.toString())
        @Expect(loaded.ckbEventSink.enabled, true)
        @Expect(loaded.ckbEventSink.endpoint, "http://127.0.0.1:18891")
        @Expect(loaded.ckbEventSink.timeoutMs, 2000)
        @Expect(validateCkbEventSinkConfig(loaded.ckbEventSink), "ok")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "https://ckb.example.com", timeoutMs: 2000)), "endpoint_not_allowed")
        @Expect(validateCkbEventSinkConfig(CkbEventSinkConfig(enabled: true, endpoint: "http://127.0.0.1:18890", timeoutMs: 999)), "timeoutMs")
        try { remove(dir, recursive: true) } catch (_: Exception) { () }
    }
}
