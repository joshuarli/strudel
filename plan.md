# Implementation Plan: Minimal Docker Engine for Apple Containerization

## Mission

Implement a **high-performance, open-source Docker Engine-compatible runtime for macOS 26+ on Apple Silicon**, written in **modern Swift 6.3+**, directly on top of Apple's `apple/containerization` package.

The engine must expose a Docker-compatible Unix socket so that **unmodified upstream clients** work:

```bash
docker ps
docker run ...
docker exec ...
docker logs ...

docker compose up
docker compose down
docker compose exec
docker compose logs
docker compose build

docker build ...
docker buildx build ...
```

The project is **not** a Docker Compose implementation.

The project is **not** a general-purpose container runtime.

The project is an intentionally narrow translation layer:

```text
Docker clients
     │
     │ Docker Engine API
     ▼
Swift daemon
     │
     ├──────── runtime ────────→ apple/containerization
     │
     └──────── builds ─────────→ upstream BuildKit
```

Optimize ruthlessly for this single environment:

```text
Host:       macOS 26+
CPU:        Apple Silicon / arm64 only
Language:   Swift 6.3+
Guests:     Linux arm64 only
Runtime:    apple/containerization
Images:     OCI
Builds:     upstream BuildKit
```

Apple Containerization itself requires Apple Silicon, macOS 26 and Xcode 26, uses Virtualization.framework, exposes OCI image/registry/filesystem/VM/process APIs, and runs Linux containers in lightweight VMs.

---

# 1. Core Design Principle

**Compatibility at the socket; native implementation beneath it.**

Do not reproduce Moby's architecture.

Implement only enough Docker semantics for important Docker clients to work, translating those operations directly into native Apple Containerization primitives.

Target architecture:

```text
┌──────────────────────────────────────────────┐
│                  macOS arm64                 │
│                                              │
│   docker                                     │
│   docker compose                             │
│   docker buildx                              │
│   Testcontainers / Dev Containers later     │
│                 │                            │
│                 │ HTTP over Unix socket      │
│                 ▼                            │
│   ┌──────────────────────────────────────┐   │
│   │          Swift Engine Daemon         │   │
│   │                                      │   │
│   │ Engine API                           │   │
│   │ resource/state model                 │   │
│   │ lifecycle orchestration              │   │
│   │ network/service discovery            │   │
│   │ logs/events/exec                     │   │
│   │ BuildKit transport bridge            │   │
│   └──────────────┬───────────┬───────────┘   │
│                  │           │               │
│                  │           │               │
│         Containerization   BuildKit endpoint │
│                  │           │               │
│           lightweight      dedicated         │
│           Linux VMs        BuildKit VM       │
│                  │           │               │
└──────────────────┼───────────┼───────────────┘
                   │           │
                  arm64 Linux guests
```

There must be **no compatibility layer between Swift and Apple Containerization** unless absolutely required.

Import `Containerization` directly.

Do not shell out to Apple's `container` CLI.

---

# 2. Hard Platform Constraints

These are intentional and permanent until explicitly reconsidered.

## Supported

* macOS 26 or newer.
* Apple Silicon.
* `arm64` host process.
* Linux `arm64` OCI images.
* Swift 6.3+.
* Swift structured concurrency.
* Apple `Virtualization.framework` indirectly through `apple/containerization`.
* Docker Engine API over Unix domain socket.
* Current upstream Docker CLI.
* Current upstream Docker Compose v2 CLI.
* Current upstream Docker Buildx.
* OCI registries.
* BuildKit.

## Explicitly unsupported

Do **not** implement:

* Intel Macs.
* `x86_64` hosts.
* Linux hosts.
* Windows hosts.
* Windows containers.
* `linux/amd64` containers.
* Rosetta support.
* QEMU.
* binfmt_misc.
* multi-architecture execution.
* Kubernetes.
* Swarm.
* Docker plugins.
* Docker Desktop extensions.
* containerd as the runtime.
* Docker's Linux daemon.
* Lima.
* QEMU-based VM management.
* alternate OCI runtimes.
* runtime selection.
* rootful daemon operation unless technically unavoidable.
* arbitrary TCP Docker daemon exposure.
* remote Docker hosts.
* TLS daemon endpoints.
* GUI.
* Kubernetes compatibility.
* Docker Desktop feature parity.
* obscure deprecated Engine APIs.

If a client requests an unsupported capability, return a precise Docker-compatible error.

**Never silently emulate unsupported behavior incorrectly.**

---

# 3. Do Not Implement Compose

This is a critical architectural constraint.

Do not:

* parse `compose.yaml`;
* implement Compose interpolation;
* implement profiles;
* implement Compose dependency graphs;
* implement Compose YAML merging;
* implement Compose build planning;
* vendor `compose-go`.

Instead:

```text
compose.yaml
     │
     ▼
upstream `docker compose`
     │
     │ Docker Engine API
     ▼
our daemon
```

The upstream Compose implementation is both the frontend and the compatibility test.

This keeps the engine general enough for `docker` and other Engine API clients without introducing a second orchestration language implementation.

---

# 4. Repository Structure

Start with a Swift Package Manager workspace.

Suggested modules:

```text
Sources/
    EngineDaemon/
        main.swift

    EngineAPI/
        HTTPServer.swift
        Router.swift
        VersionNegotiation.swift
        DockerError.swift
        Streaming.swift

    EngineModel/
        Container.swift
        Image.swift
        Network.swift
        Volume.swift
        Exec.swift
        Port.swift
        Event.swift

    Runtime/
        Runtime.swift
        AppleRuntime.swift
        ContainerLifecycle.swift
        ProcessIO.swift

    Images/
        ImageStore.swift
        Registry.swift

    Networking/
        NetworkManager.swift
        IPAM.swift
        DNS.swift
        PortForwarder.swift

    Volumes/
        VolumeManager.swift
        BindMount.swift

    State/
        StateStore.swift

    Build/
        BuildKitManager.swift
        BuildKitVM.swift
        BuildKitBridge.swift

Tests/
    Unit/
    EngineAPI/
    DockerCLI/
    Compose/
    Buildx/
    Performance/
```

Prefer protocols only at boundaries where they materially aid testing.

Do not create abstract factories or dependency-injection frameworks.

---

# 5. Swift Engineering Rules

Use modern Swift 6.3 semantics aggressively.

Required:

* strict concurrency checking;
* `async`/`await`;
* actors for mutable shared runtime state;
* `Sendable`;
* typed errors where useful;
* RAII-style cleanup;
* Foundation where appropriate;
* Swift System or native system interfaces where necessary;
* SPM.

Prefer:

```swift
actor ContainerManager
actor NetworkManager
actor VolumeManager
actor BuildKitManager
actor EventBus
```

Avoid:

* callback pyramids;
* unnecessary detached tasks;
* global mutable state;
* Objective-C abstractions where Swift APIs exist;
* large dependency graphs;
* Vapor;
* server frameworks;
* ORMs;
* embedded scripting runtimes.

The daemon is a systems program, not a web application.

Keep third-party Swift dependencies near zero.

---

# 6. Docker Socket

Expose an HTTP Docker Engine API over a Unix domain socket.

Suggested default:

```text
~/Library/Application Support/<project>/run/docker.sock
```

or another stable user-owned runtime path.

Permissions:

```text
0600
```

Do not listen on TCP in V1.

Allow:

```bash
DOCKER_HOST=unix:///path/to/docker.sock docker ps
```

and make installation create a Docker context:

```bash
docker context create <engine-name> \
    --docker host=unix:///path/to/docker.sock
```

Do not require ownership of `/var/run/docker.sock`.

The daemon should eventually run as a user LaunchAgent, but initially foreground execution is sufficient.

---

# 7. Engine API Strategy

Target the current Docker Engine API behavior necessary for supported clients rather than attempting complete OpenAPI coverage. Docker currently publishes versioned Engine API references through v1.52.

Start compatibility with:

```text
GET  /_ping
GET  /version
GET  /info
```

Implement version-prefixed requests:

```text
/v1.xx/containers/json
```

and unversioned equivalents where clients use them.

Implement normal Docker API version negotiation.

### Container API

Priority endpoints:

```text
POST   /containers/create
POST   /containers/{id}/start
POST   /containers/{id}/stop
POST   /containers/{id}/restart
POST   /containers/{id}/kill
POST   /containers/{id}/wait
DELETE /containers/{id}

GET    /containers/json
GET    /containers/{id}/json
GET    /containers/{id}/logs
GET    /containers/{id}/stats

POST   /containers/{id}/exec
POST   /exec/{id}/start
GET    /exec/{id}/json

POST   /containers/{id}/attach
```

Correctly implement Docker's streaming behavior.

This includes:

* HTTP connection hijacking where expected;
* raw TTY streams;
* Docker multiplexed stdout/stderr framing for non-TTY streams;
* stdin forwarding;
* terminal resize where required;
* signal handling;
* exit codes.

Do not fake attach/exec using buffered request-response HTTP.

### Images

Implement:

```text
GET    /images/json
GET    /images/{name}/json
POST   /images/create
DELETE /images/{name}
POST   /images/{name}/tag
GET    /images/get
POST   /images/load
```

Back these operations with `Containerization` OCI image APIs wherever possible.

Registry authentication must eventually support Docker credential payloads passed through Engine API requests.

### Volumes

Implement:

```text
GET    /volumes
POST   /volumes/create
GET    /volumes/{name}
DELETE /volumes/{name}
```

V1 volume driver:

```text
local
```

only.

No plugin volume drivers.

### Networks

Implement:

```text
GET    /networks
POST   /networks/create
GET    /networks/{id}
POST   /networks/{id}/connect
POST   /networks/{id}/disconnect
DELETE /networks/{id}
```

Expose Docker-compatible logical networks even if their internal implementation is entirely different.

Initially support only:

```text
bridge-like project networks
```

Do not implement:

```text
overlay
macvlan
ipvlan
swarm networks
```

### Events

Implement:

```text
GET /events
```

as a real streaming event feed.

Compose depends heavily on coherent state transitions. Treat events as a core subsystem, not logging decoration.

---

# 8. Runtime Mapping

A Docker container object maps to an Apple Containerization runtime object.

Do not expose that fact through the Engine API.

Basic lifecycle:

```text
POST /containers/create
        │
        ▼
resolve OCI image
        │
create persistent Engine container record
        │
prepare root filesystem/config
        │
instantiate Apple runtime
        │
        ▼
POST /containers/id/start
        │
boot/start guest
        │
launch configured process
```

Separate Docker's:

```text
created
running
paused
exited
dead
```

state model from Apple's internal state model.

The API-facing state machine belongs to us.

---

# 9. Persistent State

Do not introduce a database server.

Persist only metadata that must survive daemon restart:

```text
containers
images metadata
networks
volumes
exec metadata as necessary
BuildKit configuration
```

Prefer a simple durable local state layout.

For example:

```text
~/Library/Application Support/<project>/
    state/
        containers/
        networks/
        volumes/
    images/
    volumes/
    logs/
    buildkit/
```

Small state objects may use atomic Codable files.

Large binary/container data belongs in dedicated content/filesystem stores, not Codable metadata.

All writes must be atomic.

The daemon must recover cleanly after abrupt termination.

---

# 10. Networking

Networking is a first-class performance component, but it has two separate
contracts in Strudel:

1. the entitlement-free Engine control plane, which owns Docker network
   objects, membership, IPAM, aliases, and service discovery; and
2. a runtime data plane, which makes those addresses reachable between guest
   VMs and from the host.

The control plane must not depend on the availability of Apple's restricted
`com.apple.vm.networking` entitlement. It is useful and testable on its own,
and it is the source of truth that a future data-plane backend consumes.

Prefer Apple's entitlement-free Virtualization networking attachments or a
narrow userspace adapter for the runtime data plane. Do not recreate Docker's
Linux bridge/iptables architecture merely to satisfy the host-side API.

Apple Containerization supports dedicated IP addresses for container VMs, but
the current Strudel runtime deliberately starts without a guest network
interface until an entitlement-free data-plane backend is wired in.

The Engine layer must provide Docker semantics on top:

```text
Docker network object
        │
        ├── membership
        ├── IP assignment
        ├── service aliases
        └── DNS
```

Required for Compose:

```text
web → postgres:5432
worker → redis:6379
```

must work by service/container network alias.

Implement a minimal DNS/service-discovery layer if Containerization does not provide the required semantics directly.

Network identity should be deterministic for the lifetime of a network attachment.

The native vmnet implementation remains a possible future backend, not a
prerequisite for the Engine control plane. Keep any deferred vmnet wiring
clearly marked in code; it must not be silently replaced by a fake successful
network attachment.

### Published ports

Implement host-published TCP ports:

```yaml
ports:
  - "8080:80"
```

Required semantics:

```text
localhost:8080 → guest/container:80
```

Start with TCP only.

Explicitly reject UDP publication until implemented.

Do not emulate Docker iptables.

Use the narrowest native/userspace forwarding mechanism possible.

---

# 11. Volumes and Bind Mounts

Support two concepts:

### Bind mounts

```text
/path/on/mac:/path/in/container
```

Use Apple's native filesystem sharing mechanisms exposed through Containerization.

Correctness first, but filesystem performance is a primary benchmark target.

### Named volumes

```yaml
volumes:
  postgres-data:
```

Implement engine-owned persistent storage optimized for Linux guest access.

Avoid putting database-heavy named volumes through a slow host-directory sharing path if a block/ext4-backed implementation is available.

Named volumes should survive:

```bash
docker compose down
```

and be deleted by:

```bash
docker compose down -v
```

when requested through the corresponding Engine API calls.

---

# 12. Build Architecture

**Do not implement Dockerfile builds in Swift.**

Use upstream BuildKit.

BuildKit's daemon is Linux-side, exposes a gRPC API, and supports an OCI worker without requiring a containerd worker.

Create a dedicated, persistent ARM64 BuildKit VM:

```text
BuildKit VM
    │
    ├── tiny Linux environment
    ├── buildkitd
    ├── OCI worker
    ├── runc/crun as required by BuildKit
    └── persistent BuildKit cache
```

No containerd worker unless demonstrated to be necessary.

One BuildKit VM per user/engine is sufficient initially.

Do not create one VM per build.

---

# 13. Buildx Support

Implement Buildx in two phases.

## Phase A: Remote BuildKit driver

First expose the BuildKit daemon through a Unix socket accessible from macOS.

The official Buildx `remote` driver supports connecting directly to an externally managed BuildKit Unix socket.

This must work:

```bash
docker buildx create \
    --name native \
    --driver remote \
    unix:///path/to/buildkit.sock

docker buildx use native

docker buildx build --load -t test .
```

This is the first BuildKit milestone.

It proves:

* BuildKit VM lifecycle;
* BuildKit transport;
* builds;
* cache;
* Dockerfile frontend;
* image export;
* image loading.

The remote driver does not automatically load results into the Docker Engine image store without load semantics, so ensure `--load` interoperates correctly.

## Phase B: Transparent default Buildx driver

The final target is:

```bash
docker buildx build .
```

with no custom builder setup.

Upstream Buildx should see the Engine as a normal Docker-backed builder:

```text
DRIVER = docker
```

The Swift daemon must bridge the Engine-side BuildKit transport to the BuildKit VM.

Conceptually:

```text
Buildx
   │
   │ Engine socket
   ▼
Swift Engine
   │
   │ transparent BuildKit transport
   ▼
buildkitd
```

Do not decode or reinterpret LLB.

Do not implement BuildKit's solver.

Do not implement Dockerfile parsing.

Proxy the protocol faithfully.

The Buildx `docker` driver is the default driver for a Docker daemon; the `remote` driver exists specifically for externally managed BuildKit backends.

---

# 14. Image Handoff From BuildKit

This is a high-priority performance problem.

Avoid:

```text
BuildKit
   ↓
multi-GB tar archive
   ↓
Swift userspace copies
   ↓
Apple image store
```

whenever possible.

Investigate whether BuildKit's OCI output/content store and Apple's OCI `ImageStore` can share or cheaply import content-addressed blobs.

Desired model:

```text
             OCI content
                 │
        ┌────────┴────────┐
        │                 │
    BuildKit          Runtime
```

At minimum:

* deduplicate blobs by digest;
* stream rather than buffer;
* never load complete image archives into Swift memory;
* avoid redundant decompression/recompression;
* measure bytes copied during `build --load`.

Do not prematurely fork BuildKit.

Patch/integrate upstream only if profiling demonstrates a structural bottleneck that cannot be solved at the boundary.

---

# 15. Compose Compatibility Target

The primary acceptance workload is **unmodified upstream Docker Compose**.

Create fixtures such as:

### Basic web stack

```text
nginx
```

### Dependency stack

```text
web
postgres
redis
```

### Full behavioral fixture

Exercise:

* image pulls;
* build;
* bind mounts;
* named volumes;
* environment;
* `.env`;
* commands;
* entrypoints;
* healthchecks;
* `depends_on`;
* service DNS;
* published ports;
* restart;
* logs;
* exec;
* container recreation;
* network creation/removal;
* volume persistence.

Success means:

```bash
docker compose up -d
docker compose ps
docker compose logs
docker compose exec ...
docker compose restart
docker compose down
```

work **using an unmodified release build of Docker Compose**.

Do not special-case Compose in the daemon.

If Compose exposes an Engine API incompatibility, fix the Engine semantics.

---

# 16. Development Milestones

## M0 — Runtime spike

Prove direct Containerization usage.

Deliver:

```text
pull arm64 alpine
create runtime
run /bin/sh -c "echo hello"
capture stdout
capture exit status
destroy runtime
```

No use of Apple's `container` executable.

Gate:

> Entire lifecycle occurs through Swift Containerization APIs.

---

## M1 — Minimal Engine socket

Implement:

```text
/_ping
/version
/info
```

Gate:

```bash
docker -H unix://... version
docker -H unix://... info
```

can communicate successfully.

---

## M2 — `docker run`

Implement images + container lifecycle.

Gate:

```bash
docker pull alpine
docker run --rm alpine echo hello
docker ps
docker ps -a
docker inspect ...
docker stop ...
docker rm ...
```

---

## M3 — Interactive process model

Implement:

```text
logs
attach
exec
stdin
TTY
signals
wait
```

Gate:

```bash
docker run -it alpine sh
docker exec -it <id> sh
docker logs -f <id>
```

behave correctly.

---

## M4 — Logical Networking

Implement the entitlement-free networking control plane:

```text
network create
network list
network inspect
typed network attach/detach state
IPAM
service aliases and DNS resolution
```

Gate:

Network records, membership invariants, deterministic addresses, aliases, and
DNS answers are observable through typed Engine behavior and focused tests.

The live guest-to-guest and host-to-guest traffic gate is deferred until an
entitlement-free runtime data plane exists. It is not claimed by M4:

```text
Two containers on the same logical Docker network communicate by alias/name.
Host can access a published container port.
```

TCP port parsing and the loopback forwarder remain implemented and tested in
isolation, but published ports continue to be rejected by the Engine until a
runtime can make the allocated guest address reachable.

<!--
DO NOT REMOVE: this is the original native-vmnet M4 gate. It is retained as a
future integration target, but it is not a prerequisite for the logical M4
milestone while this Mac has no authorized com.apple.vm.networking profile.
-->

---

## M5 — Volumes

Implement bind mounts and named volumes.

Gate:

Persistent Postgres data survives container deletion/recreation.

Bind-mounted source code behaves correctly under representative development workloads.

---

## M6 — Upstream Compose

Gate:

A realistic:

```text
web + postgres + redis
```

project passes:

```bash
docker compose up
docker compose ps
docker compose exec
docker compose logs
docker compose restart
docker compose down
docker compose down -v
```

without modification to Docker Compose.

At this milestone the core project is already useful.

---

## M7 — BuildKit remote backend

Create/manage the specialized BuildKit guest.

Gate:

```bash
docker buildx create --driver remote ...
docker buildx build --load .
```

works.

---

## M8 — Native `docker build`

Integrate the Docker Engine build surface with BuildKit.

Gate:

```bash
docker build -t foo .
```

works and produces an image immediately runnable by:

```bash
docker run foo
```

---

## M9 — Transparent Buildx

Gate:

```bash
docker buildx build .
docker buildx bake
docker compose build
docker compose up --build
```

work without manual remote-builder configuration.

---

## M10 — Performance hardening

Only after semantic correctness.

Benchmark against:

```text
Docker Desktop
Docker Desktop + Docker VMM
OrbStack
```

Measure:

* daemon cold start;
* container cold start;
* container warm start;
* `compose up`;
* `compose down`;
* 10-container parallel start;
* bind-mounted source traversal;
* Git status;
* package-manager install;
* small-file metadata operations;
* PostgreSQL named-volume performance;
* TCP throughput;
* loopback latency;
* image pull;
* repeated image pull;
* build cold cache;
* build warm cache;
* `build --load`;
* idle RSS;
* idle CPU;
* VM memory overhead.

Do not claim performance superiority without reproducible benchmarks.

---

# 17. Testing Philosophy

Upstream tools are the conformance harness.

Every implemented capability should have:

```text
unit test
     +
raw Engine API integration test
     +
upstream Docker CLI test
```

Compose functionality additionally gets:

```text
upstream docker compose integration test
```

Build functionality gets:

```text
upstream docker buildx integration test
```

Prefer black-box compatibility tests over tests tied to implementation details.

Maintain a compatibility matrix:

```text
docker command                    status
docker compose operation          status
Engine endpoint                   status
Buildx operation                  status
```

Do not mark partial implementations as supported.

---

# 18. Performance Rules

Performance is a design requirement, not a cleanup task.

Follow these rules from the beginning:

1. Avoid subprocesses on the hot path.
2. Never shell out to `container`.
3. Avoid unnecessary copies across macOS/VM boundaries.
4. Stream image and log data.
5. Never buffer complete images in memory.
6. Parallelize independent image pulls.
7. Parallelize independent container starts.
8. Preserve BuildKit's native DAG parallelism.
9. Keep the Swift daemon almost entirely idle when containers are idle.
10. Avoid polling when event-driven APIs exist.
11. Keep persistent helper processes to a minimum.
12. Profile before introducing caching complexity.

Use Swift `TaskGroup` for naturally parallel lifecycle operations when appropriate.

Do not serialize Compose-created container starts merely because Docker API requests arrive close together.

---

# 19. Architecture Constraints

Do not introduce abstractions that imitate Linux Docker internals.

There should be no:

```text
libnetwork clone
containerd clone
runc clone
shim layer
snapshotter abstraction
storage-driver framework
runtime plugin framework
Swarm layer
```

unless a concrete supported feature requires it.

Prefer:

```text
Docker semantic operation
        ↓
small Swift translation
        ↓
Apple primitive
```

The codebase should remain understandable by one engineer.

---

# 20. Strategic Future Optimization: LinuxPod

Do **not** make LinuxPod/project-level VM packing a V1 dependency.

Start with the stable Containerization execution model and get Docker compatibility correct.

However, keep Engine container identity logically separate from VM identity.

Do not bake:

```text
1 Docker container == permanently 1 VM
```

into the Engine model.

This leaves room for a later optimizer:

```text
Compose project
     │
     ├── web
     ├── worker
     ├── postgres
     └── redis
           │
           ▼
    shared LinuxPod VM
```

if Containerization's LinuxPod facilities mature sufficiently.

This could amortize kernels and make intra-project networking extremely cheap while retaining Docker's external semantics.

It is explicitly **future work**, not an MVP requirement.

---

# 21. Definition of V1

V1 is complete when a user can install the daemon, select its Docker context, clone an ordinary ARM64-compatible Docker Compose project and run:

```bash
docker compose up --build
```

using the **official unmodified Docker CLI, Compose plugin and Buildx plugin**, with:

* OCI pulls;
* ARM64 Linux containers;
* environment variables;
* commands/entrypoints;
* health checks;
* service dependency behavior provided by Compose;
* service-name networking;
* TCP published ports;
* bind mounts;
* named volumes;
* logs;
* exec;
* lifecycle operations;
* BuildKit Dockerfile builds;
* persistent build cache.

No Docker Desktop, OrbStack, Lima, containerd runtime, QEMU or Moby daemon should be running.

The implementation should remain:

```text
Swift Engine
    +
Apple Containerization
    +
small specialized BuildKit Linux guest
```

Everything else must justify its existence.

---

# 22. First Coding Task

Do not begin by implementing the whole Engine API.

Create a minimal executable and prove the core vertical slice:

```text
docker client
    ↓
Unix socket
    ↓
Swift HTTP parser/router
    ↓
POST /containers/create
    ↓
Containerization image/runtime
    ↓
POST /containers/{id}/start
    ↓
Linux arm64 process
    ↓
GET /containers/{id}/logs
    ↓
Docker client stdout
```

Use:

```bash
docker run --rm alpine echo hello
```

as the first major end-to-end target.

Before adding Compose, make this pathway small, direct and measurable.

Then add API surface **only when an upstream client requires it**.

When uncertain about Docker semantics:

1. inspect the published Engine API specification;
2. inspect Moby only as a behavioral reference;
3. observe actual upstream Docker CLI/Compose/Buildx requests;
4. write a black-box compatibility test;
5. implement the minimum correct behavior.

Do not copy Moby's architecture merely because Moby implements the same API.

---

# Final Product Philosophy

The project should answer one question:

> What would Docker Engine look like if it were designed from scratch in 2026 exclusively for Apple Silicon Macs?

The answer should not be a smaller Linux Docker VM.

It should be:

```text
Docker protocol compatibility
          +
Swift 6 native host daemon
          +
Apple-native VM/container primitives
          +
upstream BuildKit
```

Preserve the ecosystem at the **protocol boundary**.

Delete the historical architecture underneath it.
