# Spec: Weighted canary routing between services

| | |
|---|---|
| Issue | #98 |
| Status | **Draft**, open questions in §13 for the owners |
| Scope | Gradual traffic shift from one service to another, sticky assignment, time-based rollout, rollback, health fallback |
| Out of scope | Kubernetes-native progressive delivery (Argo Rollouts, Flagger), A/B tests on response content, traffic mirroring (shadowing) |

## 1. Problem

Operators who run Kong outside Kubernetes (VMs, EC2, ECS, Docker Compose) have
no safe way to move traffic gradually from one version of a backend to the next
([Kong/kong#7328](https://github.com/Kong/kong/discussions/7328)).

Kong OSS can only spread traffic **inside one upstream**, by target weight. That
falls short for a release:

- Both versions must be identical apart from host and port: same scheme, path,
  timeouts and TLS settings.
- Weights are per target, so a "10 %" rollout depends on how many targets each
  version has, and it changes when targets scale.
- Assignment is per request: one user's requests bounce between versions. Many
  releases are not safe for that, for example after a session or schema change.
- There is no schedule and no automatic rollback: someone edits weights by hand
  and watches dashboards.

Kong Enterprise sells a canary plugin for this. Kyorux needs its own design and
implementation. It must not reuse Enterprise code or configuration names.

## 2. Goals

1. Send a configurable share (0-100 %) of a service's traffic to a second
   service, the **canary**. The rest stays on the **stable** service.
2. **Sticky assignment**: a given client (consumer, IP, header or cookie value)
   always lands on the same version for a given rollout. Raising the share only
   moves clients from stable to canary, never back.
3. **Rollout by hand** (`percentage`) or **on a schedule** (`start` +
   `duration`), with no state outside the plugin configuration, so it behaves
   the same on every node: traditional mode, DB-less and hybrid data planes.
4. **Instant rollback**: one Admin API call (or decK change) sends everything
   back to stable.
5. **Health fallback**: when the canary has no healthy targets, its share goes
   to stable instead of failing.
6. Standalone friendly: works with decK, `curl` and Docker Compose. No
   Kubernetes.

## 3. Non-goals

- Automatic promotion. Kyorux never raises the share on its own beyond the
  configured schedule.
- Analysis of business metrics. The automatic rollback in §8.3 (phase 2) only
  looks at 5xx responses and connection errors.
- Routing by request content other than the assignment key, for example "beta
  users go to canary". Routes and `acl` already cover that.
- Mirroring traffic to both versions.

## 4. Concept

A plugin, `kyorux-canary`, is attached to the **stable service**, or to one of
its routes. Its configuration names the **canary service**. For each request,
in the `access` phase, the plugin decides which version serves the request. For
canary requests it points the upstream at the canary service:

```
client -> route -> stable service ---- (100 - p) % ----> stable backend
                       |
                  kyorux-canary
                       +--------------- p % ----------> canary service backend
```

The **route and every plugin on the route or the stable service still apply**
to both versions: authentication, rate limiting and logging stay the same.
Only the upstream side changes: host or upstream, port, scheme, path, timeouts,
retries and TLS settings, all read from the canary service.

Why a plugin and not weighted routes or services:

- It needs no change to Kong's router or schema, and no database migration.
  Plugins already travel through decK, DB-less and hybrid mode.
- Rollback is a plain plugin `PATCH` or `DELETE`. Removing the plugin restores
  Kong 3.9.4 behavior exactly.

## 5. Configuration

| Field | Type | Default | Description |
|---|---|---|---|
| `canary_service` | service reference (`id` or `name`) | required | Service that receives the canary share. It must not be the service the plugin is attached to. |
| `percentage` | number 0-100, up to 2 decimals | `0` | Share sent to canary in manual mode. |
| `start` | timestamp (seconds) | *(empty)* | Turns on scheduled mode: the share grows linearly from `percentage` at `start` to `100` at `start + duration`. |
| `duration` | integer, seconds | *(empty)* | Required with `start`. |
| `steps` | integer >= 1 | *(empty)* | Optional with `start`: the share grows in this many equal jumps instead of linearly, for example 4 gives 25, 50, 75, 100 %. |
| `hash` | `consumer`, `ip`, `header`, `cookie`, `none` | `consumer` | Assignment key (§6). `none` assigns each request at random (not sticky). |
| `hash_header` / `hash_cookie` | string | *(empty)* | Name for `hash = header` or `cookie`. |
| `hash_fallback` | `ip`, `none` | `ip` | Key used when the main key is missing (no consumer, header or cookie). |
| `salt` | string | plugin `id` | Mixed into the hash. Changing it reshuffles who is in the canary. |
| `fallback_unhealthy` | boolean | `true` | Send canary traffic to stable when the canary upstream has no healthy targets (§8.2). |
| `upstream_header` | boolean | `false` | Add `X-Kyorux-Canary: stable|canary` to the response (§9). |

`percentage = 0` with no `start` keeps the plugin attached while sending
everything to stable. This is the rollback state.

## 6. Assignment

```
key    = value of the hash key (consumer id, client IP, header or cookie value)
bucket = crc32(salt .. ":" .. key) % 10000         -- 0 .. 9999
share  = current percentage * 100                  -- 0 .. 10000
canary = bucket < share
```

- **Monotonic.** A client's bucket never changes for the same `salt`, so
  raising the share only adds clients to the canary, and lowering it only removes
  them. No client goes back and forth during a rollout.
- **Independent between rollouts.** Each plugin has its own default salt, its
  `id`, so the same users are not always the first to get new versions.
- `hash = none` uses `math.random` per request. The split is exact on average
  and nothing is sticky.
- 0 % and 100 % never compute a hash: every request goes to stable, or every
  request to canary.

`consumer` is the default because it follows the user across IPs. The plugin
runs after authentication plugins (priority below them) so the consumer is
known. With no authenticated consumer, `hash_fallback` applies.

## 7. Rollout and rollback

### 7.1 Manual

```
PATCH /plugins/{id}  config.percentage=5      # 5 %
PATCH /plugins/{id}  config.percentage=50
PATCH /plugins/{id}  config.percentage=100    # full rollout
```

Full rollout ends with the operator moving the route to the canary service, or
updating the stable service, then deleting the plugin. The plugin never edits
entities by itself.

### 7.2 Scheduled

```
config.percentage = 0, config.start = 1795200000, config.duration = 7200, config.steps = 4
```

The current share is computed per request from the clock:
`p(t) = percentage + (100 - percentage) * progress(t)`. Before `start` it is
`percentage`, and after `start + duration` it is 100. No timers, no shared state:
every node computes the same value, and only clock skew between nodes matters
(seconds). That is negligible over rollouts measured in minutes or hours.

### 7.3 Rollback

- **Pause**: remove `start` and set `percentage` to the current value.
- **Rollback**: `percentage = 0` and no `start`, or delete the plugin.

Both take effect on every node within the normal configuration propagation
time: worker events in traditional mode, the next config push in hybrid mode.
Clients already connected to the canary finish their in-flight request; the
next request goes to stable.

## 8. Failures, retries and health

### 8.1 Retries

A request is assigned **once**, before the balancer runs. Kong's retries
(`retries` of the serving service) stay inside the chosen version. A canary
failure is never retried on stable, because:

- Silent cross-version retries would hide canary errors from the operator.
- Non-idempotent requests could run twice, on two different versions.

### 8.2 Unhealthy targets

When `canary_service` points at an upstream with health checks and that
upstream has **no healthy targets**, the canary share is sent to stable if
`fallback_unhealthy = true` (default), and a warning is logged at most once per
minute per worker. With `false`, those requests fail like any request to an
unhealthy upstream (503).

If the canary service points at a plain host (no upstream), there is no health
information and requests always go there.

Stable health never moves traffic to canary: an unproven version must not take
over all traffic because stable is down.

### 8.3 Automatic rollback (phase 2, open question Q2)

Optional `rollback` settings: `error_rate` (for example 0.05), `window`
(seconds) and `min_requests`. Each node counts canary responses and 5xx /
connection errors in shared memory. When the rate goes over the threshold, that
node sends 100 % to stable for `cooldown` seconds and logs an error. The
decision is per node, because there is no cluster state. The operator still has
to set `percentage = 0` to make it permanent.

## 9. Observability

- Log serializer: `kyorux.canary = "stable" | "canary"` and the share applied,
  available to every logging plugin (`http-log`, `file-log`, ...).
- Prometheus: which service canary requests are counted under is open
  question Q4.
- `X-Kyorux-Canary` response header, off by default. Kyorux hides
  product version headers by default, and this one reveals the
  deployment state to clients.

## 10. Compatibility and limits

- The schema adds no core fields and no migration. The plugin is opt-in and,
  like any other bundled plugin, enabled through `plugins = bundled`.
- Works in traditional, DB-less and hybrid mode. In hybrid mode, data planes
  need a Kyorux version that ships the plugin. Older ones reject it (standard
  plugin compatibility check).
- Protocols: HTTP and HTTPS services, and gRPC/gRPCs on both sides. Stream
  (TCP/TLS) routes are out of phase 1.
- The canary service's plugins do **not** run. Only its connection settings are
  used (§4). The spec and the guide say so explicitly, because it is the most
  likely surprise.
- WebSocket upgrades are assigned like any request and stay on that version
  for the life of the connection.

## 11. Implementation outline

- `kong/plugins/kyorux-canary/` with `schema.lua` and `handler.lua`. The
  priority puts it after authentication and before request transformers.
- `access`: compute the share (§7.2) and the bucket (§6). For canary requests,
  load the canary service from `kong.cache`, then apply it with the PDK:
  `kong.service.set_upstream` or `set_target`, `kong.service.request.set_scheme`,
  the upstream path (service `path` + stripped route path, same rule as the
  router), `set_timeouts`, `set_retries`, `set_tls_verify*`, `set_tls_cert_key`.
- Health (§8.2): the balancer's upstream health (`get_upstream_health`), cached
  briefly per worker.
- Schema check: `canary_service` must exist and differ from the plugin's
  service.

## 12. Tests and deliverables

- Unit: bucket function (stable for a key, monotonic, independent per salt),
  schedule function (before, during, after, steps), schema validation.
- Integration (`spec/03-plugins/`):
  - 0 %, 100 % and partial rollout;
  - stickiness per consumer, IP, header and cookie;
  - rollback by `PATCH` and by `DELETE`;
  - retries stay on the chosen version;
  - unhealthy canary upstream with fallback on and off;
  - path, scheme and timeouts taken from the canary service.
- **Distribution check**: 10 000 requests with distinct keys at 20 %. The
  canary share must fall within 20 % ± 1.5 points (more than 4 standard
  deviations: a false failure about once per 30 000 runs). Repeat at 1 % and
  50 %.
- **Standalone example**: `kyorux/examples/canary/`, a Docker Compose file with
  Kyorux, two versions of an echo backend and a decK file. It also has a script
  that moves 0 -> 10 -> 50 -> 100 % and prints the observed split.
- Docs: guide `docs/guides/canary.md`, CHANGELOG-KYORUX.

## 13. Open questions for the owners

| # | Question | Proposal |
|---|---|---|
| Q1 | The canary is a **service** reference (full connection settings) or just an **upstream / host:port** (simpler, but the same limits as target weights)? | Service. It is what the issue asks for, and it covers path, scheme and TLS differences. |
| Q2 | Automatic rollback on 5xx (§8.3): phase 1 or phase 2? | Phase 2. Phase 1 ships manual and scheduled rollout plus health fallback. |
| Q3 | Default assignment key: `consumer` (sticky per user) or `none` (per request, like target weights)? | `consumer` with `ip` fallback. |
| Q4 | Prometheus: count canary requests under the stable service (current label) or the canary service? | Stable service plus a `kyorux_canary` label, so dashboards per route keep working. |
| Q5 | Plugin name: `kyorux-canary`, or a neutral name such as `traffic-split`? | `kyorux-canary`. It is clear, and it cannot be confused with the Enterprise plugin. |
