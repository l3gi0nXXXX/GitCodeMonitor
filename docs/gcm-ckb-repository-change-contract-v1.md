# GCM CKB Repository Change Contract v1

Contract version: `gcm-ckb-repository-change-v1`

This contract is used only by GitCodeMonitor when it has parsed a GitCode `Merge Request Hook` that is definitely merged. It is sent directly to the CKB event intake endpoint:

```text
POST /v1/events/gitcode/repository-changed
```

GCM must not send this payload to Metis, must not emit a `gitcode.event.accepted` service-plugin frame for the same merge event, and must not call CKB query or admin APIs.

## Payload

```json
{
  "contractVersion": "gcm-ckb-repository-change-v1",
  "eventId": "gitcode:cangjie/cangjie_tools:pr:9:repository_changed",
  "deliveryId": "gitcode-delivery-id",
  "repo": "Cangjie/cangjie_tools",
  "provider": "gitcode",
  "eventType": "merge_request",
  "action": "merge",
  "state": "merged",
  "prNumber": "9",
  "sourceBranch": "feature/ckb",
  "targetBranch": "main",
  "targetRef": "refs/heads/main",
  "mergeCommitSha": "abc123",
  "changedFiles": ["src/main.cj"],
  "changedFilesTruncated": false,
  "changedFilesUnavailable": false,
  "url": "https://gitcode.com/Cangjie/cangjie_tools/pulls/9",
  "reason": "pr_merged"
}
```

If GitCode does not provide changed files, GCM sends `changedFiles: []` and `changedFilesUnavailable: true`. If GitCode does not provide a merge commit SHA, GCM sends `mergeCommitSha: ""`.

## Sink Configuration

GCM reads `ckbEventSink.*` at the top level or under `gitcode.ckbEventSink.*`.

```json
{
  "ckbEventSink": {
    "enabled": true,
    "endpoint": "http://127.0.0.1:18890",
    "tokenFile": "/path/to/event-token",
    "timeoutMs": 5000,
    "maxRequestBytes": 65536,
    "retryTransient": true
  }
}
```

The first implementation only accepts local HTTP endpoints matching `http://127.0.0.1:*`. The token file, when configured, is read as a bearer token and is never written to audit records.

## Processing Semantics

CKB HTTP `202` or `200` with `ok=true` and non-duplicate status is audited as `ckbEventStatus=sent`.

CKB HTTP `200` with `ok=true` and `data.status=duplicate` is audited as `ckbEventStatus=duplicate`.

HTTP `400`, `401`, and `403` are permanent failures. GCM dead-letters the delivery and audits `ckbEventStatus=send_failed`.

Timeouts, transport errors, and 5xx responses are retryable failures. GCM leaves the delivery retryable and audits `ckbEventStatus=retryable_failed`.

When `ckbEventSink.enabled=false`, GCM marks the merged PR delivery processed, audits `ckbEventStatus=disabled`, and does not emit a Metis service-plugin frame.
