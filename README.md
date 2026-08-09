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
