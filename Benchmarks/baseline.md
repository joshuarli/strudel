# Strudel benchmark baseline

This is a reference run for the live Docker-compatible path. It is checked in
so performance changes have a concrete comparison point; it is not a service
level objective.

## Environment

- Date: 2026-08-09
- Host: Apple Silicon ARM64 macOS 26.5.2
- Swift: 6.3.3
- Containerization: 0.40.2
- Docker CLI: 29.4.0
- Docker Compose: v5.1.2
- Kernel: Linux ARM64 `vmlinux-arm64`
- State: isolated temporary state directory for the run
- Command: `make benchmark BENCHMARK_COMPOSE=1 BENCHMARK_PULL=1 ITERATIONS=3`

The measurements below are `/usr/bin/time -l` results for each Docker CLI
invocation. `real` is wall-clock seconds. `max RSS` is the client process's
peak resident memory, not the Strudel daemon's memory. The pull and Compose
build include registry/cache effects and should not be read as pure
orchestration overhead.

`Scripts/benchmark.sh` can record the same measurements as CSV by passing
`RESULTS_FILE=/path/to/run.csv`; the checked-in summary is in
`[baseline.csv](baseline.csv)`. The runner also exercises create-time memory,
fractional CPU, read-only rootfs, tmpfs, `inspect`, `stats --no-stream`,
timestamped/tail logs, and Compose's equivalent resource settings.

## Reference measurements

The successful live run measured the following warm-ish path:

| Operation | Wall time | Client max RSS |
| --- | ---: | ---: |
| Image pull `alpine:3.20` | 0.64 s | 45.2 MiB |
| Compose `up --build -d` | 1.29 s | 70.6 MiB |
| Compose `ps` | 0.07 s | 49.9 MiB |
| Compose `exec` | 0.09 s | 45.9 MiB |
| Compose `logs` | 0.07 s | 49.7 MiB |
| Compose `down -v` | 0.14 s | 49.4 MiB |
| Docker API `version` | 0.02 s | 45.6 MiB |
| Volume create | 0.02 s | 45.8 MiB |
| Container create + native preparation | 0.05 s | 44.9 MiB |
| Container start + native process launch | 0.30 s | 45.3 MiB |
| Container exec | 0.04–0.05 s | 45.8–46.3 MiB |
| Container logs | 0.02 s | 45.5 MiB |
| Container stop + native teardown | 0.06 s | 45.9 MiB |
| Container metadata removal | 0.02 s | 46.0 MiB |

The resource-aware runner pass additionally measured Compose `up --build` at
0.83 s, Compose `ps` at 0.07 s, Compose `exec` at 0.09 s, Compose `logs` at
0.07 s, Compose `down -v` at 0.10 s, and direct `inspect`/`stats` at 0.02 s
each. These are a separate warm-cache pass, not a replacement for the original
reference table.

The direct Containerization spike measured 6.37 s wall time and 51.2 MiB
client max RSS. It is a deliberately rough comparison: it includes its own
image-store lookup/pull path and does not implement the Docker API or Compose
workflow.

## Pull verification

After fixing Docker CLI's anonymous `X-Registry-Auth` envelope handling, the
benchmark runner recorded the pull above. A direct verification also produced:

```text
DOCKER_HOST=unix:///tmp/strudel-perf.sock docker pull alpine:3.20
docker.io/library/alpine:3.20: Pull complete
docker.io/library/alpine:3.20
```

This verifies the native ARM64 image-store pull path through `/images/create`.
Pull latency is intentionally kept separate from lifecycle timing because
registry and cache state are external variables.
