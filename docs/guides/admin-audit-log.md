# Admin API audit log: getting it out of the gateway

When [Admin API authentication](https://kyorux.com/docs/security/admin-api-auth/)
is enabled (`kyorux_admin_auth = on`), Kyorux writes one JSON line per Admin API
write and per denied request (and per read with `kyorux_admin_audit_reads = on`):

```json
{"event":"kyorux.admin_audit","ts":"2026-11-17T19:30:00.123Z","token":"deck-ci","role":"rw",
 "method":"PATCH","route":"/services/:services/plugins","status":200,
 "client_ip":"10.0.4.17","request_id":"3b1f...","node":"kong-7c9d"}
```

Bodies, query strings, raw paths and tokens are never written: `route` is the
matched route pattern, because some endpoints are addressed by secrets. `event` is always
`kyorux.admin_audit`, so the lines can be filtered out of a shared stream.

**A file inside a container is lost when the container is replaced.** For
investigations or compliance evidence (ISO 27001, SOC 2), always ship the log
to a central store with a retention policy.

## Choosing the destination

| Where Kyorux runs | Recommended `kyorux_admin_audit_log` | Collected by |
|---|---|---|
| ECS / Fargate | `/dev/stdout` | `awslogs` driver (CloudWatch) or FireLens (Fluent Bit) |
| Kubernetes | `/dev/stdout` | The cluster's node agent (Fluent Bit, Vector, Filebeat, CloudWatch agent) |
| Kubernetes, separate stream | `/usr/local/kong/logs/admin_audit.log` on a shared `emptyDir` | A sidecar shipper |
| VM / EC2 | `logs/admin_audit.log` (default, relative to the prefix) | Filebeat, Fluent Bit, Vector or the CloudWatch agent tailing the file |

Kyorux opens the destination once, in the master process at startup, so the
workers (unprivileged) can write to it. `/dev/stdout` requires
`nginx_daemon = off` (the default in the Kyorux image); Kyorux refuses to start
otherwise, because a daemonized nginx would lose the entries.

## ECS / Fargate

Task definition (container):

```json
"environment": [
  { "name": "KONG_KYORUX_ADMIN_AUTH", "value": "on" },
  { "name": "KONG_KYORUX_ADMIN_AUDIT_LOG", "value": "/dev/stdout" }
],
"secrets": [
  { "name": "KONG_KYORUX_ADMIN_AUTH_TOKEN", "valueFrom": "arn:aws:ssm:eu-west-1:123456789012:parameter/kyorux/admin-token" }
],
"logConfiguration": {
  "logDriver": "awslogs",
  "options": {
    "awslogs-group": "/kyorux/gateway",
    "awslogs-region": "eu-west-1",
    "awslogs-stream-prefix": "kyorux"
  }
}
```

CloudWatch Logs Insights detects the JSON fields:

```
fields ts, token, role, method, route, status, client_ip
| filter event = "kyorux.admin_audit"
| sort ts desc
```

To keep the audit log in its own log group with a longer retention, add a
subscription filter on the gateway group with the pattern
`{ $.event = "kyorux.admin_audit" }`, or use FireLens with a Fluent Bit `rewrite_tag`
filter (below) to route it to a separate output.

## Fluent Bit (FireLens, Kubernetes DaemonSet or VM)

Route audit lines to their own output, everything else keeps its usual path:

```ini
[FILTER]
    Name     parser
    Match    kyorux*
    Key_Name log
    Parser   json
    Reserve_Data On

[FILTER]
    Name   rewrite_tag
    Match  kyorux*
    Rule   $event ^kyorux\.admin_audit$ kyorux.audit false

[OUTPUT]
    Name              cloudwatch_logs
    Match             kyorux.audit
    region            eu-west-1
    log_group_name    /kyorux/admin-audit
    log_stream_prefix audit-
    auto_create_group true
```

On a VM, read the file instead:

```ini
[INPUT]
    Name   tail
    Path   /usr/local/kong/logs/admin_audit.log
    Tag    kyorux.audit
    Parser json
    DB     /var/lib/fluent-bit/kyorux-audit.db
```

## Vector

```toml
[sources.kyorux]
type = "kubernetes_logs"            # or "docker_logs"; "file" on a VM
extra_label_selector = "app=kyorux"

[transforms.kyorux_audit]
type = "remap"
inputs = ["kyorux"]
source = '''
. = parse_json!(.message)
'''

[transforms.only_audit]
type = "filter"
inputs = ["kyorux_audit"]
condition = '.event == "kyorux.admin_audit"'

[sinks.audit_store]
type = "aws_s3"                     # or opensearch, loki, cloudwatch_logs...
inputs = ["only_audit"]
bucket = "my-audit-bucket"
key_prefix = "kyorux/admin-audit/%Y/%m/%d/"
region = "eu-west-1"
encoding.codec = "json"
```

On a VM use `type = "file"` with `include = ["/usr/local/kong/logs/admin_audit.log"]`.

## Filebeat

```yaml
filebeat.inputs:
  - type: filestream
    id: kyorux-admin-audit
    paths: ["/usr/local/kong/logs/admin_audit.log"]
    parsers:
      - ndjson:
          target: "kyorux"
          add_error_key: true
    fields: { log_type: kyorux_admin_audit }
```

For containers writing to stdout, use the `container` input (or autodiscover)
with the same `ndjson` parser and keep events where `kyorux.event` is
`kyorux.admin_audit`.

## CloudWatch agent (EC2)

```json
{
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/usr/local/kong/logs/admin_audit.log",
            "log_group_name": "/kyorux/admin-audit",
            "log_stream_name": "{instance_id}",
            "retention_in_days": 400
          }
        ]
      }
    }
  }
}
```

## Kubernetes sidecar (separate stream)

```yaml
volumes:
  - name: kyorux-logs
    emptyDir: {}
containers:
  - name: kyorux
    env:
      - { name: KONG_KYORUX_ADMIN_AUDIT_LOG, value: /usr/local/kong/logs/admin_audit.log }
    volumeMounts:
      - { name: kyorux-logs, mountPath: /usr/local/kong/logs }
  - name: audit-shipper           # Fluent Bit / Vector / Filebeat tailing the file
    volumeMounts:
      - { name: kyorux-logs, mountPath: /logs, readOnly: true }
```

## Rotation (files only)

Kyorux keeps the file open. Rotate with **`copytruncate`**, which keeps the same
file:

```
/usr/local/kong/logs/admin_audit.log {
    daily
    rotate 14
    compress
    copytruncate
    missingok
    notifempty
}
```

If the file is renamed or deleted instead, new lines keep going to the old
file until `kong reload` (or a restart), which reopens it. With `/dev/stdout`
rotation is handled by the container runtime.

## Recommended alerts

- Writes (`method != "GET"`) from a `client_ip` outside the expected callers
  (CI runners, KIC pods, bastion).
- More than N `status = 401` in a few minutes (token guessing or a client with
  a revoked token).
- Any write by a token that should be read-only in practice (for example
  `token = "kic"` outside deploy windows).

See also the incident procedure in
[the Admin API authentication spec](../specs/admin-api-auth.md#10-lost-or-compromised-token).
