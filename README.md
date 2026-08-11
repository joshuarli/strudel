# Strudel

Strudel is a Docker endpoint for Apple Silicon macOS. It starts one persistent
Linux Docker host through the native Swift 6.3
[`SmolVMSDK`](../smolvm/sdks/swift), then exposes that guest's `dockerd` socket
to local Docker and Compose clients. The former Apple `Containerization`
package and its image, VM, filesystem, and BuildKit guest implementations are
removed.

This is a hard cutover: there is no compatibility runtime, no framework-backed
fallback, and no `smolvm` CLI or daemon subprocess.

## What smolvm replaces

smolvm replaces Strudel's high-level OCI/microVM runtime layer: image-agent
protocols, persistent guest records, virtiofs mounts, workload exec, and VM
lifecycle. It does not replace macOS hardware virtualization. On macOS,
smolvm's libkrun backend still enters the platform hypervisor at the lowest
layer; this is intentionally below Strudel's application-facing runtime API.

### Relation to Colima and Lima

Colima commonly uses Lima to launch one Linux VM, runs a conventional Docker
daemon in that VM, and exposes its Unix socket to the macOS Docker client.
Compose then relies on Docker's established in-guest bridge network, service
DNS, volumes, BuildKit, and event model.

Strudel's Docker-host-VM Compose direction has the same useful topology, but
uses the embedded smolvm SDK instead of Lima:

```text
Colima:  macOS Docker client → Lima VM → dockerd → Compose containers
Strudel: macOS Docker client → SmolVMSDK VM → dockerd → Compose containers
```

The distinction is below the Docker socket: Strudel does not use Lima or
Apple's high-level `Containerization` framework, and it starts the VM through
the native SDK rather than the `smolvm` CLI. Running Docker inside the guest is
an intentional choice to retain Docker Compose's mature multi-service
semantics; it is not a compatibility fallback to the removed Apple runtime.

```text
Docker CLI / Docker Compose
             |
       local Unix socket
             |
Strudel ─ SmolVMSDK ─ smolvm vsock Docker bridge
             |
  persistent Linux VM: dockerd → BuildKit → Compose containers
             |
       libkrun/libkrunfw → macOS Hypervisor.framework
```

## Native SDK bundle

The application loads a small native library, not the `smolvm` executable:

- `libsmolvm_swift_ffi.dylib` — versioned C ABI over `EmbeddedRuntime`
- `smolvm-boot` — a narrow `_boot-vm` helper; it has no CLI/daemon dispatch
- matching non-graphics `libkrun` and `libkrunfw` dylibs
- the smolvm agent rootfs, including the guest-only Docker Engine package

The helper is required today because libkrun's VM-enter operation blocks. It
runs in a fresh single-threaded process, which is the safe macOS lifecycle
model. Eliminating even this helper would be a VMM/lifecycle rewrite, not a
Swift binding change.

All SDK state is explicit. Strudel keeps the embedded database and VM data in
`<state-dir>/smolvm` and its Docker-host endpoint configuration in
`<state-dir>/docker-host`. Docker's images, BuildKit cache, networks, and
volumes live in the guest's durable ext4 disk. The SDK does not mutate `HOME`.

## Build and run

The sibling checkout requested by this cutover is `../smolvm`. Build its agent
rootfs first, then stage the SDK assets:

```sh
cd ../smolvm
# On a fresh macOS checkout this uses a local Docker daemon only to bootstrap
# the guest rootfs. The staged rootfs deliberately contains guest `dockerd`;
# the host neither starts a Docker daemon nor invokes the smolvm CLI.
./scripts/build-libkrun-swift-sdk-macos.sh
./scripts/build-agent-rootfs.sh --arch aarch64
./sdks/swift/scripts/stage-native-sdk.sh

cd ../strudel
make serve
```

`make serve` passes only the staged library, library directory, rootfs, and
boot-helper paths to Strudel. It does not install or invoke `smolvm`.
The staged SDK has no graphics stack: it does not include or require
virglrenderer, MoltenVK, libepoxy, or virtio-gpu.

For an explicit invocation:

```sh
.build/release/strudel \
  --socket /tmp/strudel.sock \
  --state-dir "$HOME/.strudel" \
  --compose-root "$PWD" \
  --publish-port 18080:18080 \
  --smolvm-library ../smolvm/sdks/swift/.build-assets/lib/libsmolvm_swift_ffi.dylib \
  --smolvm-libs ../smolvm/sdks/swift/.build-assets/lib \
  --smolvm-agent-rootfs ../smolvm/sdks/swift/.build-assets/agent-rootfs \
  --smolvm-boot-helper ../smolvm/sdks/swift/.build-assets/smolvm-boot
```

On macOS the staging script signs the boot helper with smolvm's Hypervisor
entitlement. The Strudel daemon itself carries no VM-framework entitlement.
Use `SMOLVM_SIGN_IDENTITY` to choose a signing identity instead of the default
ad-hoc signature.

## Compose behavior and deliberate boundaries

Compose now talks to a real Docker Engine inside the one persistent smolvm.
Consequently, Docker's own bridge networking, service-name DNS, lifecycle
events, BuildKit, named volumes, and `Init` behavior work inside the guest;
Strudel does not reimplement or emulate those subsystems.

Two VM-boundary contracts remain explicit:

- `--compose-root PATH` mirrors one existing host project directory into the
  guest at the same absolute path. Compose resolves a relative bind mount on
  the client before calling Docker, so its source must lie below this root.
  Start a separate Strudel state root for projects outside that share.
- `--publish-port HOST:GUEST` is a fixed smolvm VM mapping. For a Compose
  service publishing `18080:8080`, start Strudel with
  `--publish-port 18080:18080`; Docker owns the guest-side mapping to `8080`.
  smolvm listens on macOS loopback by default. Do not use Docker's
  `127.0.0.1:HOST:CONTAINER` form here: it binds only the guest loopback,
  whereas the VM forward arrives through the guest NIC.
  Ephemeral/dynamically selected host ports cannot cross the VM boundary yet.

The endpoint path, Compose root, and VM port set are persisted together. A
later launch with different values fails rather than silently reconnecting to
the wrong guest configuration. The live acceptance fixture and exact commands
are in [`Tests/IntegrationFixtures/compose/README.md`](Tests/IntegrationFixtures/compose/README.md).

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
