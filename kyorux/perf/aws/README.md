# Two-host benchmark on AWS Graviton

Used for the numbers in the repository README. The gateway host runs
PostgreSQL, Redis and the gateways; the load host runs the mock upstream
(nginx, [`../upstream.conf`](../upstream.conf)) and `wrk`, so the load
generator never takes CPU from the gateway.

| Role | Instance | What runs | Pinned to |
|---|---|---|---|
| Gateway host | `m8g.xlarge` (4 vCPU, Graviton4, no SMT) | one gateway at a time loaded, PostgreSQL and Redis | gateway: CPU 2; PostgreSQL and Redis: CPU 3; CPUs 0-1 left to the system |
| Load host | `m8g.2xlarge` (8 vCPU) | `wrk -t4`, nginx upstream | `wrk`: CPUs 0-5; nginx: CPUs 6-7 |

Both hosts are in the same availability zone and run the same image (Ubuntu
24.04 arm64, Docker from the distribution). Contenders run with `headers = off`,
one nginx worker and identical settings; each has its own database.

## Reproduce

1. Start the two instances in one security group that allows traffic from
   itself (SSH from the gateway host to the load host; nothing from the
   internet). Install `docker.io`, `docker-compose-v2`, `ethtool` and
   `python3`, copy `kyorux/perf` to `~/perf` on both hosts and build the
   `wrk` image there: `docker build -t kyorux-perf/wrk ~/perf/wrk`.
2. Build the Kyorux image natively on arm64
   (`kyorux/dev/build-image.sh kyorux:local`) and load it on the gateway host.
3. On the gateway host:

```bash
cd ~/perf/aws
export LOAD_SSH=ubuntu@<load host private IP> UPSTREAM_IP=<load host private IP>
export KYORUX_IMAGE=kyorux:local
export KONG394_IMAGE=kong:3.9.4 KONG395_IMAGE=kong:3.9.5   # pin by digest for publishable runs
./run.sh warm 3 60   # /open, /key, /full with 200 keys
./run.sh vs 3 60     # production-like plugin chain (GET); POST1M=1 adds a 1 MB POST
./run.sh cold 3 60   # 20,000 keys, gateway restarted before each pass
```

`run.sh` runs rounds with rotating order, and records for each pass the
`wrk` result, the busy share of the gateway CPU (from `/proc/stat`) and the
ENA allowance counters. A pass is marked `INVALID` and rerun (up to twice)
with any non-2xx answer or transport error, or with the gateway core under
90 % busy. Results go to `results/` (not committed).

The 1 MB POST scenario is off by default: on `m8g.xlarge` it reaches the
instance network allowance (hundreds of thousands of `allowance_exceeded`
events per pass), so it measures the instance, not the gateway.

`summarize.py results/*.txt` prints mean and standard deviation per gateway.
