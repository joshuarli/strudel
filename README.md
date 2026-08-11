# Strudel

Strudel is a Docker-compatible engine for Apple Silicon macOS. Its runtime
plane now uses the native Swift 6.3 [`SmolVMSDK`](../smolvm/sdks/swift), backed
by smolvm's embedded Rust runtime. The former Apple `Containerization` package
and its image, VM, filesystem, and BuildKit guest implementations are removed.

This is a hard cutover: there is no compatibility runtime, no framework-backed
fallback, and no `smolvm` CLI or daemon subprocess.

## What smolvm replaces

smolvm replaces Strudel's high-level OCI/microVM runtime layer: image-agent
protocols, persistent guest records, virtiofs mounts, workload exec, and VM
lifecycle. It does not replace macOS hardware virtualization. On macOS,
smolvm's libkrun backend still enters the platform hypervisor at the lowest
layer; this is intentionally below Strudel's application-facing runtime API.

```text
Docker API
   |
DockerEngine ───── state, networks, volumes, API semantics
   |
SmolRuntime ────── typed Runtime protocol implementation
   |
SmolVMSDK ──────── Swift 6.3 dynamic C-ABI wrapper
   |
smolvm EmbeddedRuntime ─ OCI agent, storage, mounts, guest lifecycle
   |
smolvm-boot + libkrun/libkrunfw ─ guest VMM and macOS hypervisor backend
```

## Native SDK bundle

The application loads a small native library, not the `smolvm` executable:

- `libsmolvm_swift_ffi.dylib` — versioned C ABI over `EmbeddedRuntime`
- `smolvm-boot` — a narrow `_boot-vm` helper; it has no CLI/daemon dispatch
- matching `libkrun`, `libkrunfw`, epoxy, virgl renderer, and MoltenVK dylibs
- the smolvm agent rootfs

The helper is required today because libkrun's VM-enter operation blocks. It
runs in a fresh single-threaded process, which is the safe macOS lifecycle
model. Eliminating even this helper would be a VMM/lifecycle rewrite, not a
Swift binding change.

All SDK state is explicit. Strudel keeps the embedded database and VM data in
`<state-dir>/smolvm`, its Engine metadata in `<state-dir>`, and its image
metadata in `<state-dir>/images`. The SDK does not mutate `HOME`.

## Build and run

The sibling checkout requested by this cutover is `../smolvm`. Build its agent
rootfs first, then stage the SDK assets:

```sh
cd ../smolvm
# On a fresh macOS checkout this uses a local Docker daemon only to bootstrap
# the guest rootfs. Docker and the smolvm CLI are neither staged nor used at
# runtime. An installed smolvm with an existing rootfs remains a fallback.
./scripts/build-agent-rootfs.sh --arch aarch64
./sdks/swift/scripts/stage-native-sdk.sh

cd ../strudel
make serve
```

`make serve` passes only the staged library, library directory, rootfs, and
boot-helper paths to Strudel. It does not install or invoke `smolvm`.

For an explicit invocation:

```sh
.build/release/strudel \
  --socket /tmp/strudel.sock \
  --state-dir "$HOME/.strudel" \
  --smolvm-library ../smolvm/sdks/swift/.build-assets/lib/libsmolvm_swift_ffi.dylib \
  --smolvm-libs ../smolvm/sdks/swift/.build-assets/lib \
  --smolvm-agent-rootfs ../smolvm/sdks/swift/.build-assets/agent-rootfs \
  --smolvm-boot-helper ../smolvm/sdks/swift/.build-assets/smolvm-boot
```

On macOS the staging script signs the boot helper with smolvm's Hypervisor
entitlement. The Strudel daemon itself carries no VM-framework entitlement.
Use `SMOLVM_SIGN_IDENTITY` to choose a signing identity instead of the default
ad-hoc signature.

## Current behavior and deliberate gaps

The native runtime supports persistent machine creation, VM start/stop/delete,
OCI registry pulls, host mounts, image workload execution, deterministic
container-to-machine names, fixed TCP port publication, and live stdout/stderr
streaming. `docker load` persists each Docker archive in Strudel state and
supplies that local archive to smolvm at launch; a registry push is not needed.

Dockerfile builds use a lazy `moby/buildkit:latest` service VM. Its BuildKit
socket is published to Strudel over a Unix socket, while build contexts and
Docker-format result archives cross a dedicated mounted state directory. When
the Docker client uses Strudel's daemon build endpoint (for example,
`DOCKER_BUILDKIT=0` with a locally selected `docker-container` Buildx driver),
`docker compose up --build` stays on the native SDK path without a host
BuildKit binary, smolvm CLI, daemon, or Apple container framework.

Important remaining incompatibilities fail explicitly rather than falling back:
interactive stdin/TTY resize, signals, statistics, custom DNS, tmpfs,
capabilities, and several Docker isolation controls. A client-selected
`docker-container` Buildx driver also cannot bootstrap against Strudel yet: it
requests Docker's injected `Init` process, which Strudel rejects until smolvm
has real guest init/reaper support. Compose's single-service lifecycle,
volumes, fixed host ports, and daemon-routed image builds use the native path;
complete multi-service service-name networking is not yet available because
smolvm's current virtio gateway is isolated per VM. It needs an explicit
shared-network/DNS data plane before this can be described as full Compose
compatibility.

## Development checks

```sh
swift build --target EngineDaemon
swift test

cd ../smolvm
LIBKRUN_DIR="$PWD/lib" cargo test -p smolvm --lib embedded
LIBKRUN_DIR="$PWD/lib" cargo build --release -p smolvm-swift-ffi
LIBKRUN_DIR="$PWD/lib" cargo build --release -p smolvm --bin smolvm-boot
cd sdks/swift && swift test
```

The focused contracts cover native image metadata/archive ingestion, archive
path safety, runtime protocol behavior through fakes, Engine lifecycle, and
the Swift SDK's explicit asset-path configuration. A real VM smoke check needs
the staged libkrun pair and agent rootfs; run `make spike` after staging them.
