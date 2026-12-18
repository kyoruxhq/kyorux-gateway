# Performance scripts (Kong vs Kyorux)

This directory runs everything on one machine: one gateway core, `wrk` with 4
cores. It is indicative only. The published numbers (README, "Performance")
come from the two-host setup on AWS Graviton4 in [aws](aws): gateway host
`m8g.xlarge`, load host `m8g.2xlarge`, eu-west-1.

```bash
export KYORUX_IMAGE=ghcr.io/kyoruxhq/kyorux-gateway:main   # or a local build
docker build -t kyorux-perf/wrk wrk
./run.sh warm 3 20s    # 200 keys, warm cache, 3 rounds rotating the order
./run.sh cold 15s      # 20,000 keys, gateway restarted, no warm-up
./vs-run.sh 3 20s      # production-like plugin chain (key-auth, acl, cors,
                       # transformers, file-log, http-log, Redis rate limiting)
```

CPU pinning is set with `GW_CPUS`, `DB_CPUS`, `UP_CPUS` and `WRK_CPUS`
(defaults: 0, 1, 6-7, 2-5, for a machine with 8 cores and no SMT). On x86 with
SMT, logical CPUs 0 and 1 are usually the same physical core, so the defaults
would put PostgreSQL next to the gateway. Check
`/sys/devices/system/cpu/cpu0/topology/thread_siblings_list` and keep the
gateway's sibling idle. Under WSL2, also keep the gateway off CPU 0: it takes
most hypervisor and network interrupts. E.g. on a 6-core / 12-thread Ryzen:

```bash
export GW_CPUS=2 WRK_CPUS=4-7 UP_CPUS=8-9 DB_CPUS=10-11   # CPUs 0, 1 and 3 left idle
```

The `gw_cpu` of the 5 s `warmup` lines is sampled as the load ends: ignore it.

Results go to `results/` (not committed). A run only counts when every
response is 2xx and the gateway is near 100 % CPU. The runner checks the first
(lines with non-2xx responses are marked `INVALID`) and only records the second
(`gw_cpu`): check it yourself.

Lessons learned:
- The Compose files explicitly set `headers = off` on both gateways to
  keep older and newer images comparable.
- `k6` saturates before the gateway on small machines: use `wrk`.
- With one core, the `/full` route is bimodal: differences under ~12 % are noise.

## Many backends and a multi-service platform (upstream keepalive, large bodies)

Two scenarios for changes that touch upstream connections (#141), each
comparing Kong 3.9.4, Kyorux `main` (`KYORUX_IMAGE`) and a build under test
(`KYORUX_NEW_IMAGE`). Both record the backends' **new connections per 1,000
requests**, which shows whether upstream keepalive reuses connections.

```bash
KYORUX_NEW_IMAGE=kyorux:or131 multi/run.sh 200 3 20s 64 256    # N HTTP + N HTTPS backends, random backend per request
KYORUX_NEW_IMAGE=kyorux:or131 multi/run.sh 1000 3 20s 256 512
KYORUX_NEW_IMAGE=kyorux:or131 platform/run.sh 3 60s 64 256     # multi-service platform
KYORUX_NEW_IMAGE=kyorux:or131 multi/idle-tls.sh 1000 3 512     # memory per idle upstream connection, HTTP vs HTTPS
```

A run is valid only with zero transport errors and every answer a 2xx
(`sother=0`; wrk's own `non2xx` counts only 4xx/5xx). `platform/` samples the
gateway's memory every 5 s (min/median/max) and sends `http-log` to its own
sink, so the backends' connection counter sees only proxy traffic.

`platform/` is a generic archetype, not modelled on any company: eight
services behind one gateway (an onboarding orchestrator, image, video and
audio analysis, signatures, accounts, file downloads, reports), 29 routes, 18
backend replicas in upstreams, 200 tenants with API keys, `key-auth`,
`rate-limiting` (Redis), `request-size-limiting`, `correlation-id` and
`http-log`. Requests carry JSON and multipart bodies from 50 KB to 8 MB;
backend latencies range from 20 ms to 3 s.

## Results: x86 (2026-11-18)

Ryzen 5 2600 (6 cores / 12 threads), Windows 11 + WSL2 + Docker Desktop,
Kyorux built locally from `main` vs the official `kong:3.9.4` (amd64), pinning
`GW_CPUS=2 WRK_CPUS=4-7 UP_CPUS=8-9 DB_CPUS=10-11`. Requests per second,
median of 3 rounds (cold: one pass). Run-to-run noise on this machine is up
to about 8 %.

| Benchmark | Kong 3.9.4 | Kyorux | Kyorux + encryption |
|---|---|---|---|
| warm `/open` | 6,964 | 6,781 (-2.6 %) | 6,385 (-8.3 %, noise: no credential on this route) |
| warm `/key` | 5,655 | 5,704 (+0.9 %) | 5,703 (+0.8 %) |
| warm `/full` | 3,190 | 3,596 (+12.7 %, bimodal) | 3,278 (+2.8 %) |
| cold, 20k keys (PostgreSQL-bound) | 1,692 | 1,720 (+1.7 %) | 1,583 (-6.4 %) |
| warm after cold, 20k keys | 4,329 | 4,426 (+2.2 %) | 4,147 (-4.2 %) |
| vs: GET, production-like chain | 1,453 | 1,367 (-5.9 %) | 1,421 (-2.2 %) |
| vs: POST 1 MB | 70 | 70 | 69 |

Kyorux performs like Kong 3.9.4 on x86. The cold-cache
encryption figure (-6.4 %) comes from a single pass, within this machine's
noise: it suggests encryption may cost a few percent with a cold cache, but
it is not a measurement. The AWS Graviton4 run in [aws](aws) repeats it with more rounds.

Large syncs (20k consumers, 40k entities) overflow the worker events queue
(tens of thousands of `queue overflow` errors) and Kong 3.9.4 can lose the
router rebuild until restarted (Kong/kong#14997); `run.sh cold` restarts the
gateways after the sync for that reason.

## Lost worker events: 20,000-consumer acceptance check (#58, #106)

`resync-20k.sh` starts two gateway nodes (two workers each) on one database.
It syncs a small state with decK and checks that both nodes serve and cache it:
a key-auth route with a `victim-key` credential, and an upstream with a good
and a refusing target. Then it runs one `deck gateway sync` against node 1
with 20,000 consumers plus three changes: a new route, the credential revoked
and the bad target removed. It records how long each node takes until 12 of
12 requests (new connections, any worker) show all three changes, with no
restart. It gives up after 300 s and prints the node as `STALE`.

```bash
GW_IMAGE=kyorux:local ./resync-20k.sh fix          # results/resync-fix.txt
GW_IMAGE=kong:3.9.4   ./resync-20k.sh kong
```

Results (x86 machine above, 3 rounds; seconds after the sync ended, node 1 /
node 2; the decK sync itself takes 45-49 s):

| Round | Kyorux with #111 | Kyorux before #111 (#58 only) | Kong 3.9.4 |
|---|---|---|---|
| 1 | 33.5 / 36.5 | 146.3 / 125.9 | 112.9 / 115.9 |
| 2 | 18.3 / 17.3 | **stale** (removed target still used) / 120.7 | 115.8 / 118.9 |
| 3 | 17.2 / 17.6 | 139.5 / 120.5 | **stale** (revoked key accepted, removed target used) / 67.2 |
| Queue overflows on node 1 | 1,269-1,969 | 338,829-377,447 | 11,185-11,270 |

The #58-only recovery made overflows about 30 times worse than Kong: its
cache deletes were themselves broadcast through the full queue. #111 signals
through shared memory and the database instead.

