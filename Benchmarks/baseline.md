# Strudel legacy pre-cutover benchmark baseline

This is the checked-in reference run from before the native smolvm cutover. It
is retained only as a historical comparison point; it is not a current runtime
baseline or a service-level objective.

## Environment

- Date: 2026-08-10
- Host: Apple Silicon ARM64 macOS 26.5.2
- Swift: 6.3.3
- Legacy runtime: Apple Containerization 0.40.2
- Docker CLI: 29.4.0
- Docker Compose: v5.1.2
- Kernel: Linux ARM64 `vmlinux-arm64`
- BuildKit: v0.32.2, rootless OCI worker, overlayfs snapshotter
- BuildKit state: isolated temporary state directory with an 8 GiB journaled
  ext4 virtio-block cache disk (`fsync` synchronization) and a virtiofs
  workspace share
- Command: `make benchmark SOCKET=/tmp/strudel-cache-observe-20260810.sock
  ENGINE_HOST=unix:///tmp/strudel-cache-observe-20260810.sock
  STATE_DIR=/tmp/strudel-cache-observe-20260810 BUILDER=strudel ITERATIONS=2
  WARM_PULL_ITERATIONS=2 CACHE_BUILD_ITERATIONS=2`

The measurements are `/usr/bin/time -l` results for each Docker CLI
invocation. `real` is wall-clock seconds. `max RSS` is the client process's
peak resident memory, not the Strudel daemon's memory. Pull and Compose build
times include registry/cache effects and should not be read as pure
orchestration overhead.

`Scripts/benchmark.sh` writes the same measurements as CSV when passed
`RESULTS_FILE=/path/to/run.csv`; the checked-in run is in
[`baseline.csv`](baseline.csv). The runner separates cold and warm pulls,
warm Compose builds, and repeated BuildKit cache-mount builds so those costs
can be compared independently.

## Reference measurements

| Operation | Wall time | Client max RSS |
| --- | ---: | ---: |
| Image pull `alpine:3.20` | 0.71 s | 45.1 MiB |
| Warm image pull round 1 | 0.62 s | 45.0 MiB |
| Warm image pull round 2 | 0.75 s | 45.4 MiB |
| Compose `up --build` | 1.32 s | 63.2 MiB |
| Warm Compose build | 0.50 s | 63.7 MiB |
| BuildKit cache-mount build round 1 | 0.85 s | 61.4 MiB |
| BuildKit cache-mount build round 2 | 0.62 s | 59.8 MiB |
| BuildKit cache disk usage | 0.06 s | 46.9 MiB |
| Compose `ps` | 0.07 s | 49.7 MiB |
| Compose `exec` | 0.09 s | 45.1 MiB |
| Compose `logs` | 0.07 s | 49.8 MiB |
| Compose `down -v` | 0.14 s | 49.8 MiB |
| Docker API `version` | 0.02 s | 45.2 MiB |
| Volume create | 0.02 s | 45.7 MiB |
| Container create + native preparation | 0.05 s | 45.0 MiB |
| Container start + native process launch | 0.31 s | 44.5 MiB |
| Container inspect resources | 0.02 s | 45.2 MiB |
| Container stats snapshot | 0.03 s | 45.2 MiB |
| Container exec | 0.05 s | 45.5–46.2 MiB |
| Container logs | 0.02 s | 45.7 MiB |
| Container stop + native teardown | 0.04 s | 45.6 MiB |
| Container metadata removal | 0.02 s | 45.3 MiB |

The cache fixture uses `RUN --mount=type=cache,target=/var/cache/strudel` and
changes a build argument between rounds. The second build reused the base
image and cache mount. `docker buildx du --verbose` reported the cache records
from the dedicated guest disk, and `docker buildx prune --force` successfully
reached the same BuildKit cache authority.

The cache was also tested across a Strudel daemon restart. The base layer was
`CACHED`, the executable layer rebuilt successfully, and OCI export completed
after the restart. This verifies that the cache is not merely an in-memory
warm benchmark artifact.

## Interpretation

These numbers provide a useful starting point for profiling, but they combine
several layers: Docker CLI startup, Unix-socket HTTP, Engine state work, the
legacy guest lifecycle, BuildKit RPC, image-store access, and (for
pulls/builds) registry or cache state. Compare like-for-like runs on the same
host and state policy. Use `make profile` with Time Profiler for CPU paths and
`PROFILE_TEMPLATE=Allocations make profile` for allocation churn; the daemon's
RSS must be measured separately from the client numbers above.

The next useful comparisons are warm Engine lifecycle with `BENCHMARK_PULL=0`,
warm Compose fan-out with `COMPOSE_SCALE=10`, and cold versus warm BuildKit
state. The goal is to optimize the orchestration layer only after separating
guest startup, image transfer, context copying, BuildKit solver work, cache
disk I/O, and socket-relay overhead.
