# Strudel

Strudel is a native, Docker Engine-compatible runtime for Apple Silicon macOS.
It exposes a Docker API over a user-owned Unix socket and uses Apple's
`Containerization` Swift package directly. It does not shell out to Apple's
`container` executable, start Docker Desktop, or embed Moby/containerd.

The intended host is macOS 26 or newer on Apple Silicon. The current guest and
image contract is Linux ARM64 (`linux/arm64`). The project deliberately makes
that contract explicit instead of silently emulating another architecture.

## The short answer about the VM and the daemon

Virtualization.framework is the VM substrate used indirectly by
`Containerization`; it provides the machinery to run a guest, not the Docker
Engine API and not a guest Linux kernel artifact for this repository. Strudel
currently requires an explicit Linux ARM64 kernel path. A kernel already
present on a machine can be passed to Strudel, but it is not provisioned by
this code.

Yes: Strudel is the Docker-compatible daemon. Point Docker clients at its
socket with `DOCKER_HOST`; no separate Docker daemon is needed. BuildKit is a
separate build daemon, launched by Strudel in a dedicated Linux guest and
exposed through a second Unix socket for Buildx.

## Architecture

```text
Docker CLI / Docker Compose                  Docker Buildx
          |                                      |
          | DOCKER_HOST                         | remote Unix socket
          v                                      v
  HTTPServer -> Router                  BuildKit public socket
                    |                            |
                    v                            v
              DockerEngine              Unix socket relay
              /     |      \                    |
             /      |       \                   v
      StateStore  Network   Volumes       rootless BuildKit guest
                   Manager                         |
             EngineContainerManager                v
                    |                         OCI/Docker image archive
                    v                               |
          AppleRuntime / Containerization <---------+
                    |
                    v
            Linux ARM64 application VMs
```

There are two intentionally separate planes:

- The Engine plane owns Docker identities, API validation, lifecycle state,
  labels, network membership, IPAM, volume metadata, events, and recovery.
- The runtime plane owns native VM/container resources, process I/O, mounts,
  network interfaces, exec sessions, and native statistics.

The Engine does not expose Containerization implementation types as its public
contract. Typed values in `EngineModel`, `Runtime`, and `EngineAPI` are the
boundaries between those planes.

The durable contract follows one direction: Docker JSON is decoded into
`EngineAPI` types, validated and normalized into `EngineModel` records, then
translated into a `RuntimeSpecification`. `ContainerRecord` persists the
normalized create-time resources and isolation settings, so recovery cannot
silently recreate a container with different VM properties. `AppleRuntime`
owns the final translation to Containerization's Linux/OCI configuration.

### Request flow

1. A Docker client connects to the Unix socket.
2. `HTTPServer` parses the HTTP request, applies the socket boundary, and
   streams request/response bodies.
3. `Router` performs Docker API version negotiation and dispatches a typed
   request to `DockerEngine`.
4. `DockerEngine` validates the Docker contract, coordinates state managers,
   and translates the result into a Docker wire response.
5. `EngineContainerManager` persists the API-facing `ContainerRecord` and
   translates it into a `RuntimeSpecification` for `AppleRuntime`.
6. `AppleRuntime` prepares and runs the workload through `Containerization`.

Container creation is not considered complete until the native preparation
and image unpack succeed. A failed preparation cleans up the allocated native
container directory and does not publish a half-created Engine record.

### Build flow

BuildKit is deliberately not reimplemented in Swift. The build path is:

1. Strudel starts `ContainerizationBuildKitGuestRuntime` when a kernel is
   configured.
2. That runtime pulls the official rootless BuildKit image into its own
   Containerization guest and starts `buildkitd` through `rootlesskit`.
3. A host Unix socket relay forwards Buildx traffic to the guest socket.
4. BuildKit executes Dockerfile/LLB work. The workspace is a small virtiofs
   share, while the hot BuildKit state is a persistent journaled ext4
   virtio-block disk under the configured state root.
5. The resulting OCI archive is imported into the same native image store used
   by application containers.

The BuildKit guest uses entitlement-free VZNAT networking, rootless overlayfs
on the Linux block-backed cache, and no process sandbox. The cache disk uses
VZ `fsync` synchronization: BuildKit's bbolt transaction flushes remain
durable across guest recreation without synchronizing every write as VZ's
`full` mode would. These choices are specific to a rootless BuildKit guest
nested inside a Containerization VM; they are not requirements for ordinary
application containers.

BuildKit cache mounts (`RUN --mount=type=cache`), cache
imports/exports (`cachefrom`/`cacheto` on the Docker build
API), `docker buildx du`, and Docker build-cache pruning are
supported. `BuildKitCacheRecord` and
`BuildKitCachePruneRequest` keep cache metadata separate from the
application image store. `docker buildx du` talks directly to the
remote BuildKit socket; the Engine's `POST /build/prune` path is the
Docker API equivalent.

The Engine also has a typed `/build` integration that can send a build request
through the active BuildKit manager. The live Compose path currently uses
Buildx's remote driver and `--load`, which sends the resulting image back to
Strudel through `/images/load`.

## Repository map

### Product modules

- `Sources/EngineDaemon/main.swift` — foreground executable, CLI options,
  dependency wiring, recovery, and startup of the HTTP and BuildKit sockets.
- `Sources/EngineAPI/` — Docker HTTP request/response types, routing, version
  negotiation, streaming, and Unix-socket HTTP serving.
- `Sources/Engine/` — `DockerEngine`, lifecycle coordination, events, network
  routes, image routes, and translation from model errors to Docker errors.
- `Sources/EngineModel/` — validated identifiers and durable domain records for
  containers, images, networks, volumes, execs, ports, and events.
- `Sources/Runtime/` — the Engine/runtime protocol, native
  `AppleRuntime`, process I/O, and `EngineContainerManager`.
- `Sources/Build/` — BuildKit configuration, guest lifecycle, remote transport
  bridge, request validation, and Containerization BuildKit integration.
- `Sources/Images/` — registry pulls and the native OCI image store adapter,
  including Docker archive import.
- `Sources/Networking/` — IPAM, logical network management, service discovery,
  entitlement-free runtime networking seams, DNS records, and loopback TCP
  port forwarding.
- `Sources/Volumes/` — local named-volume catalog, safe host-path validation,
  persistence, and bind/named mount translation.
- `Sources/State/` — atomic, typed, recoverable JSON metadata documents.
- `Sources/StrudelSystem/` — the small C socket/filesystem bridge required by
  the Swift implementation.
- `Strudel.entitlements` — the macOS virtualization entitlement used when the
  binary is signed for VM execution.
- `Makefile` — release build/sign/serve/test recipes and Docker/Buildx setup.
- `Benchmarks/` — live Compose/build fixtures and checked-in performance
  baselines.

### Tests

`Tests/` is organized by the same boundaries: API, Engine, EngineModel,
Runtime, Build, Networking, Volumes, and State. The tests favor observable
contracts: Docker JSON field names, state transitions, archive media types,
socket framing, path safety, network allocation, and cleanup behavior.

### Coverage and performance boundaries

The current suite has 90 fast tests. It is strong at contract and failure
coverage, but it is not yet a complete Docker compatibility matrix:

| Area | Automated coverage today | Remaining practical gap |
| --- | --- | --- |
| Docker API/model | Typed requests/responses, versioning, routing, errors, labels, network settings, resource/isolation decoding, update semantics, log query parsing, log frames | More endpoint combinations and client-version matrix |
| Engine lifecycle | Container state transitions, recovery, selector resolution, fake-runtime I/O delegation, restart policy retry limits, restarting inspection state | More concurrent clients and crash/recovery event scenarios |
| State/network/volumes | Atomic recovery, path safety, IPv4/IPAM ranges and reservations, aliases, local volumes, bind mounts, tmpfs options | Long-running and contention tests |
| Images/build | Docker archive import, gzip layers, image-reference/auth validation, BuildKit validation/manager lifecycle, cache metadata/prune contracts | Real registry pulls, cache-mount execution, and restart persistence are live checks |
| Runtime | Protocol-level fake-runtime tests | Kernel-backed Apple Containerization runs are live checks |
| Compose | Compose labels/network-settings contracts and a live smoke fixture | No automated Compose version/feature matrix in `swift test` |
| Logs | Snapshot/stream delegation, stdout/stderr selection, tail, timestamps, since/until, follow backlog filtering, `json-file`/`none`, and Docker multiplex framing | More client-specific framing and log rotation cases |

The practical implication is that `swift test` is a regression suite for
contracts, not proof of Docker Desktop compatibility. The real kernel,
BuildKit guest, Docker CLI, and Compose path must still be exercised on a
macOS ARM64 host.

The repository now includes a small performance harness for that live layer.
Start Strudel first with `make serve`, then run:

```bash
make benchmark                         # lifecycle plus Compose build path
WARM_PULL_ITERATIONS=10 make benchmark # cached pull/manifest overhead
CACHE_BUILD_ITERATIONS=10 make benchmark # cache-mount and BuildKit overhead
ITERATIONS=10 make benchmark BENCHMARK_COMPOSE=0
make benchmark-native                  # direct Containerization baseline
make profile                           # Time Profiler trace + API benchmark
make profile PROFILE_TEMPLATE=Allocations PROFILE_SECONDS=30
```

`make benchmark` uses `/usr/bin/time -l` and reports wall time and peak
resident memory for a cold image pull followed by fully cached/warm pull
rounds, Docker API version, volume creation, container
preparation/start/inspect/stats/exec/logs/stop/remove, and a small real
Compose `up --build`, warm Compose build, `ps`, `exec`, `logs`, and `down -v`
flow. It also runs a BuildKit cache-mount Dockerfile repeatedly and records
BuildKit cache disk usage. The fixtures exercise memory, CPU, read-only
rootfs, tmpfs, named-volume writes, logs, and `RUN --mount=type=cache`.
Set `COMPOSE_SCALE=10` or `COMPOSE_SCALE=50` when measuring service fan-out.
The default pull target is `alpine:3.20`; set `BENCHMARK_PULL=0` to isolate
orchestration from registry and image-store work, or set
`WARM_PULL_ITERATIONS=0`, `WARM_BUILD_ENABLED=0`, and
`CACHE_BUILD_ENABLED=0` for a narrower run. `make benchmark-native` times the
direct Containerization spike as a baseline, though it is not perfectly apples
to apples because the spike includes its own image-store lookup/pull path.

`Benchmarks/baseline.md` and `Benchmarks/baseline.csv` record the checked-in reference run, including the
host/tool versions, measured operations, and the distinction between CLI
process memory and Strudel daemon memory. Repeat the same command on the same
class of host before comparing changes; network, image-cache, guest startup,
and BuildKit cache state can dominate cold timings. Pass
`RESULTS_FILE=Benchmarks/runs/local.csv` to retain a machine-readable run;
generated run files are intentionally not baseline artifacts unless reviewed.

`make profile` attaches Xcode Instruments' `Time Profiler` to the running
Strudel process while it runs the Docker lifecycle benchmark. Use the
`Allocations` template to investigate memory churn. Traces are written under
`.build/profiles/`; set `PID=...` when more than one Strudel process is
running. Set `PROFILE_COMPOSE=1` when profiling the Compose build path too.

## State, storage, and recovery

The default state root is:

```text
~/Library/Application Support/strudel/
```

The daemon accepts `--state-dir PATH`. The important state boundaries are:

```text
state-root/
  state/       Engine records: containers, networks, volumes, execs, images
  volumes/     local named-volume data and catalog
  buildkit/    BuildKit configuration, workspace share, cache.ext4, and public.sock
  ...          Containerization's native image/container data
```

The daemon's built-in default remains the Application Support directory. The
Make workflow passes `~/.strudel` explicitly so its Buildx Unix socket has a
simple path; this is only a path choice, not a different storage model.

`StateStore` writes each JSON document to a same-directory temporary file,
flushes it, and atomically replaces the destination. It validates identifiers
before using them as path components, keeps record families in separate
namespaces, and can promote a valid interrupted write on the next load.

On daemon startup, durable Engine records are restored before the API is
advertised. A container recorded as running or paused is conservatively marked
dead because its native guest cannot be assumed to have survived the daemon.
Created and exited records remain available for retryable native preparation.

Images are stored in Containerization's native OCI store. Docker archive import
is translated into that store and preserves gzip layer media types. Volumes
use the local driver only; metadata and bytes are moved/removed with explicit
rollback and path-safety checks.

## Networking and mounts

`NetworkManager` is the authoritative control plane for Docker network names,
IDs, labels, IPv4 subnets, gateway reservation, attachment aliases, and
service-discovery records. It is separate from the runtime data plane, so a
network API operation does not accidentally become a host networking mutation.

The current application-container data plane uses Containerization's
entitlement-free NAT interface. The restricted native vmnet path is preserved
as a deferred adapter because it requires the `com.apple.vm.networking`
entitlement on the target machine. The default network and user-created
bridge-style networks therefore have logical Engine state plus a native NAT
interface when a container is prepared.

Implemented network behavior includes IPv4 allocation, aliases, container
network inspection, service-discovery records, IPAM allocation ranges and
auxiliary reservations, and loopback-only TCP port publication through
`PortForwarder`. UDP publication and non-loopback host bindings are rejected
explicitly. Docker network modes or features that do not map to this data plane
are rejected before creating state.

Mount parsing belongs to the Engine. `RuntimeMount` is the narrow handoff to
Containerization. The local volume driver and validated host bind mounts are
supported, as are Docker tmpfs mounts with options such as size, mode, and
read-only state; native runtime code never derives a host path from an
unvalidated Docker string.

### Resources, isolation, and lifecycle

Positive Docker `Memory` is applied as the Apple VM memory allocation. Missing,
zero, or negative memory preserves Containerization's native default; it does
not pretend that Apple VMs have an unlimited-memory mode. Positive `NanoCpus`
is validated against host capacity and floors to at least one whole vCPU, so a
fractional Docker CPU request is an explicit VM provisioning approximation.
These create-time resources are immutable after preparation.

The supported create-time isolation subset is read-only rootfs, `/dev/shm`
size, tmpfs, sysctls, capability add/drop, `no-new-privileges`, init process,
DNS settings, extra hosts, and local bind/named volumes. `json-file` and
`none` are the supported log drivers. Docker restart policies (`no`, `always`,
`unless-stopped`, and `on-failure`) are persisted and enforced by the Engine;
`/containers/{id}/update` changes restart policy, while fixed VM resources are
rejected or returned as explicit warnings rather than being silently changed.
Automatic restart attempts are visible as Docker `restarting` state.

## In scope

The current project targets this usable slice:

- Docker Engine API access over a local Unix socket, including ping, version,
  info, API negotiation, streaming responses, events, and errors.
- Linux ARM64 image pulls, inspection, tagging, deletion, Docker archive load,
  and execution from the shared native image store.
- Container create/start/stop/restart/remove, logs, attach/streaming I/O,
  stdin, exec, TTY resize, health metadata, recovery metadata, and native
  statistics where Containerization provides the counters.
- Create-time memory and whole-vCPU provisioning, read-only rootfs, shm/tmpfs,
  sysctls, capabilities, no-new-privileges, init, DNS/hosts, restart policies,
  and explicit update responses for immutable VM resources.
- Local named volumes, safe bind mounts, logical bridge-style IPv4 networks,
  aliases, network inspection, and loopback TCP publication.
- A dedicated rootless ARM64 BuildKit guest with a remote Buildx endpoint,
  persistent build workspace/cache, journaled ext4 block-backed cache mounts,
  Dockerfile builds, build arguments, targets, no-cache builds, cache
  imports/exports, cache inspection/pruning, and image import.
- Basic Docker Compose lifecycle: project labels, build, image load, network
  creation, named volumes, container start, logs, exec, inspect, `ps`, and
  `down`. This slice has been tested against Docker Compose v5.1.2 using the
  explicit remote builder described below.

“In scope” means the behavior has an implementation and a corresponding
contract boundary; it does not mean every Docker API option is a drop-in
replacement for Docker Desktop.

## Not supported or intentionally limited

These boundaries are part of the current contract, not hidden fallbacks:

- Intel hosts, non-macOS hosts, Linux/Windows Docker hosts, `linux/amd64`,
  multi-architecture images, QEMU, Rosetta, and binfmt emulation.
- Docker Desktop, a Moby daemon, containerd as the application runtime, Lima,
  or an external Docker daemon. Strudel is the Engine endpoint in this design.
- TCP/TLS remote Engine serving; the Engine endpoint is a local Unix socket.
- Kubernetes, Swarm, overlay/macvlan/ipvlan networks, plugin drivers, native
  vmnet without the required entitlement, and non-local volume drivers.
- UDP port publication, non-loopback host bindings, multiple network
  attachments for one container where the runtime contract cannot represent
  them, and unsupported mount or network feature flags.
- Docker image archive export through `docker image save` until the native
  archive adapter is implemented. Client archive sources and unsupported
  archive media types are rejected explicitly.
- Registry-authenticated Engine image-create flows (anonymous pulls work;
  credentials are not forwarded yet), remote-URL image sources,
  unsupported image filters/delete options, and shared-size image reporting.
  BuildKit cache ownership remains inside the BuildKit guest; the Engine does
  not duplicate it into the application image store.
- Docker memory swap/reservation, CPU period/quota/shares/cpuset, pids,
  blkio, realtime, swappiness, OOM controls, and post-create VM resource
  resizing. Apple Container exposes VM resources rather than Linux cgroup
  controls, so these fields are rejected explicitly.
- Log drivers other than `json-file` and `none`; daemon-wide log rotation and
  external logging backends are outside the native capture contract.
- A transparent default Buildx/Compose builder. A fresh Docker CLI's default
  `docker-container` builder attempts to bootstrap its own BuildKit image. Use
  Strudel's already-running remote endpoint until a dedicated transparent
  Buildx driver is added.

Unsupported behavior should be represented by a typed validation error or a
Docker error response. Adding a compatibility shim is only appropriate when it
preserves the native ARM64 and explicit-resource contract.

## Build, run, and test

The top-level `Makefile` is the normal developer entry point. It uses a
release build, ad-hoc signing, the standard local ARM64 kernel location, a
stable `/tmp/strudel.sock`, and `~/.strudel` for persistent Engine state.
Override `KERNEL`, `SOCKET`, or `STATE_DIR` when needed.

```bash
make build       # release build
make sign        # release build plus ad-hoc signing
make verify      # sign, then verify the code signature
make test        # complete Swift test suite
```

Start the Docker-compatible daemon in the foreground:

```bash
make serve
```

`make serve` builds and signs the release binary, starts the BuildKit guest,
and serves the Engine at `/tmp/strudel.sock`. It prints the shell setup line;
in another terminal, run:

```bash
eval "$(make env)"
docker version
docker info
docker ps
```

The `eval` is necessary because a child `make` process cannot export
environment variables into the shell that invoked it. After the server is
running, register its BuildKit endpoint once if you need Compose builds:

```bash
make builder
docker compose up --build -d
```

Or let Make run Compose with the correct endpoint and builder for one command:

```bash
make compose
```

The direct commands remain available when a custom setup is required:

```bash
swift build --configuration release
codesign --force --sign - --entitlements Strudel.entitlements .build/release/strudel
codesign --verify --verbose=2 .build/release/strudel

.build/release/strudel \
  --kernel "/absolute/path/to/vmlinux-arm64" \
  --socket /tmp/strudel.sock \
  --state-dir "$HOME/.strudel"
```

Then point Docker clients at Strudel if you are not using `make env`:

```bash
DOCKER_HOST=unix:///tmp/strudel.sock docker version
DOCKER_HOST=unix:///tmp/strudel.sock docker info
```

The `spike` subcommand remains a narrow direct Containerization lifecycle
proof, separate from the Docker API:

```bash
.build/release/strudel spike \
  --kernel "/absolute/path/to/vmlinux-arm64" \
  --state-dir "$HOME/.strudel/m0"
```

Run the test suite with:

```bash
swift test
```

### Live Compose build

Strudel starts its BuildKit guest at `STATE_DIR/buildkit/public.sock`. The
Make workflow handles the endpoint and builder setup:

```bash
make serve                         # in terminal 1
eval "$(make env)"                 # in terminal 2
make builder
docker compose up --build -d
```

`make compose` combines the builder setup and Compose invocation. For a manual
state root, register its socket as a remote Buildx builder and set
`BUILDX_BUILDER` for Compose:

```bash
docker buildx create \
  --name strudel \
  --driver remote \
  --use \
  "unix:///absolute/path/to/state/buildkit/public.sock"

BUILDX_BUILDER=strudel \
DOCKER_HOST=unix:///tmp/strudel.sock \
docker compose up --build -d

BUILDX_BUILDER=strudel \
DOCKER_HOST=unix:///tmp/strudel.sock \
docker compose ps
```

The live fixture used by development verifies all of the important boundaries:
BuildKit runs a Dockerfile, the image is imported into Strudel, Compose labels
survive create/inspect, a logical network and named volume are created, the
container starts, logs are readable, `docker exec` sees both the built image
marker and persistent volume data, and `docker compose down` removes the
container/network. As with Docker Compose generally, a named volume remains
after `down` unless `down -v` is requested.

## Design rules

The codebase follows a few durable rules:

- Prefer upstream clients and daemons for protocols with an existing stable
  implementation. Strudel owns the Engine boundary and VM/resource adapters,
  not Compose, BuildKit's solver, Dockerfile parsing, or LLB.
- Keep API state, native runtime resources, and persistence separately typed.
  Invalid identifiers, paths, platforms, and feature combinations should fail
  before crossing a boundary.
- Make failure and cleanup observable. A failed VM, image import, archive
  conversion, socket relay, or atomic write must not appear as a successful
  Docker resource.
- Keep deferred integrations visible in their owning module. The vmnet adapter
  and future Buildx driver are explicit seams, not silent fallback behavior.
- Use the nearest hard judge first: focused contract tests, then `swift test`,
  then a signed daemon and real Docker client/Compose interaction.

The former planning document has been retired. Durable architecture, scope,
limitations, and operating instructions belong here; transient milestone notes
belong in code comments, tests, or the change history.
