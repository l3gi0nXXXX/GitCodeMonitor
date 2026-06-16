package gitcodemonitor

import std.fs.{Directory, File, Path, remove}
import std.time.*
import std.unittest.testmacro.*
import stdx.encoding.json.JsonValue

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
