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

BuildKit remains an explicit capability boundary. The repository contains the
typed BuildKit VM state machine and Unix transport bridge, but does not contain
a Linux BuildKit guest/kernel artifact or a BuildKit image handoff adapter.
Until those are provisioned, `/build` and `/build/prune` return Docker-compatible
`501 Not Implemented` errors; the daemon does not report a build as successful.
