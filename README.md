# strudel

`strudel` is a Docker Engine-compatible runtime for Apple Silicon macOS. It
uses Apple's `Containerization` Swift package directly; it does not invoke the
Apple `container` executable.

## M0 runtime spike

The first milestone is a deliberately small native lifecycle proof: pull an
ARM64 Alpine image, boot a runtime, execute `echo hello`, capture stdout and
the exit status, then remove the runtime resources. It needs a Linux ARM64
kernel compatible with Containerization (see that project's kernel
documentation).

```bash
swift build
codesign --force --sign - --entitlements Strudel.entitlements .build/debug/strudel
.build/debug/strudel spike --kernel /absolute/path/to/vmlinux-arm64
```

The image store is kept at
`~/Library/Application Support/strudel/m0`; use `--state-dir PATH` to choose a
different store. The temporary container directory is deleted after every run,
including a failed startup.

The implementation is [`AppleRuntime`](Sources/Runtime/AppleRuntime.swift),
and the command-level M0 proof is `EngineDaemon.runRuntimeSpike`.

## Engine daemon

The foreground daemon exposes the Docker Engine API over a user-owned Unix
socket. It requires the same Linux ARM64 kernel and state directory:

```bash
swift build
codesign --force --sign - --entitlements Strudel.entitlements .build/debug/strudel
.build/debug/strudel \
  --kernel /absolute/path/to/vmlinux-arm64 \
  --socket "$PWD/docker.sock"
DOCKER_HOST=unix://"$PWD/docker.sock" docker ps
```

The implemented Engine surface covers native ARM64 image pulls, container
lifecycle, logs, exec, TCP publication, logical bridge networks, bind mounts,
named volumes, health state, events, recovery metadata, and native stats.

BuildKit runs as a separate rootless ARM64 guest using the official
`docker.io/moby/buildkit:rootless` image. `ContainerizationBuildKitGuestRuntime`
uses an entitlement-free NAT interface, shared workspace/cache directories, and
a host Unix-socket relay. The daemon starts this backend when `--kernel` is
provided, so Buildx's `remote` driver can use the persisted socket under the
state directory. Docker `/build` extracts the request tar, forwards Dockerfile
options and build arguments to BuildKit, then imports its OCI output into the
same native image store used by `docker run`.

For an explicit remote Buildx builder, use the socket shown by the configured
state directory:

```bash
docker buildx create --name strudel --driver remote \
  "unix:///absolute/path/to/strudel/buildkit/public.sock"
docker buildx build --builder strudel --load -t example/app .
```

The Engine accepts the Docker save archive sent by Buildx `--load` on
`/images/load` and converts it transactionally into the native OCI store.

`/build/prune` remains unsupported; the persistent BuildKit cache is owned by
the dedicated guest and is not silently discarded by the Engine.
