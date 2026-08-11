# Compose/smolvm Docker-host acceptance fixture

`smolvm-compatibility.yaml` is the smallest real-client fixture that covers
the boundary contracts for a Docker Engine running inside a persistent smolvm
guest. Its `compatibility` service tests socket, filesystem, port, build, and
lifecycle forwarding; its short-lived `resolver` service verifies Compose
service-name DNS and east-west HTTP on Docker's in-guest bridge network. Run it
against the forwarded guest daemon, or against a host-side Strudel daemon while
developing the fixture itself.

The build context is `smolvm-compatibility/`. Its image serves a static marker
on TCP port 8080. Compose also mounts `bind-data/` read-only at `/mnt/bind` and
a named volume at `/var/lib/strudel`; the service writes a marker to the named
volume before starting its HTTP server.

## Acceptance run

Run from the repository root. Start the persistent Docker host first; the
Compose root is mirrored at its original absolute guest path, and the fixed VM
port mapping is the second half of the service's published-port path:

```sh
make serve \
  COMPOSE_ROOT="$PWD" \
  PUBLISH_PORTS=18080:18080 \
  SOCKET=/tmp/strudel.sock \
  STATE_DIR=/tmp/strudel-compose-host-state
```

With the guest `dockerd` ready and `/var/run/docker.sock` forwarded to the
client-visible path, run the following in another terminal. The socket path
must be short enough for a Unix-domain socket and must be the same endpoint
used by every command below:

```sh
export DOCKER_HOST="${DOCKER_HOST:-unix:///tmp/strudel.sock}"
export COMPOSE_PROJECT_NAME="strudel-smolvm-compat-$$"
export SMOLVM_COMPOSE_PORT="${SMOLVM_COMPOSE_PORT:-18080}"
# The default is correct because COMPOSE_ROOT mirrors this project directory at
# the same absolute guest path. Override only if the fixture is deliberately
# shared at a different path.
export SMOLVM_COMPOSE_BIND_SOURCE="${SMOLVM_COMPOSE_BIND_SOURCE:-./smolvm-compatibility/bind-data}"
VOLUME_NAME="${COMPOSE_PROJECT_NAME}_smolvm-compatibility-data"
DOCKER_SOCKET_PATH="${DOCKER_HOST#unix://}"
test -S "$DOCKER_SOCKET_PATH"

docker version
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml config
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml up --build -d
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml ps
RESOLVER_ID="$(docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml ps -aq resolver)"
test "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$RESOLVER_ID")" = 'exited 0'
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml exec -T compatibility sh -ec \
  'test "$(cat /mnt/bind/bind-marker)" = bind-ok && test "$(cat /var/lib/strudel/marker)" = volume-ok && printf volume-persisted >/var/lib/strudel/marker'
test "$(docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml port compatibility 8080)" = "0.0.0.0:${SMOLVM_COMPOSE_PORT}"
docker volume inspect "$VOLUME_NAME"
curl --fail "http://127.0.0.1:${SMOLVM_COMPOSE_PORT}/"
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml restart compatibility
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml exec -T compatibility sh -ec \
  'test "$(cat /var/lib/strudel/marker)" = volume-persisted'
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml run --rm resolver
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml stop compatibility
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml rm -f compatibility
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml down -v
! docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1
```

The run is successful only if all of these hold:

* `docker version` and `compose config` reach the same forwarded guest API;
* `up --build` waits for dockerd/BuildKit readiness, builds for the guest
  architecture, and leaves the resulting image in the guest image store;
* the read-only bind marker is visible in the workload guest (the bind source
  must also be visible to dockerd at the path Compose sent);
* the named-volume marker survives a container restart because the guest
  Docker data root is on durable smolvm storage (repeat the run after a guest
  VM/dockerd restart to verify the daemon-recovery half of this contract);
* the guest's all-interface Docker publish is forwarded to a macOS-loopback
  port by smolvm and serves `smolvm-compose-ok`;
* the `resolver` service exits successfully after resolving `compatibility` by
  Compose service name and fetching its marker through Docker's bridge; and
* `stop`, `rm`, and `down -v` complete without leaving the project container
  or named volume behind.

For an additional lifecycle/event check, run this in a second shell before
`up` and leave it attached until the service is stopped:

```sh
docker events --filter "event=die" --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}"
```

The daemon should emit a Docker `die` event when the one-off guest workload
exits. This avoids relying on signal delivery, which is outside the current
native smolvm contract:

```sh
docker compose -f Tests/IntegrationFixtures/compose/smolvm-compatibility.yaml \
  run --rm --no-deps compatibility /bin/sh -ec 'exit 0'
```

## Exact guest compatibility requirements

The fixture is intentionally narrow, but its acceptance result depends on
these durable contracts:

* **Socket forwarding and readiness.** smolvm must publish guest
  `/var/run/docker.sock` at the client path before the daemon advertises
  readiness. `dockerd` must use a stable socket, persist its data root, and
  answer `/_ping`, `/version`, and `/info`; a socket file that exists before
  dockerd is ready is not sufficient. Forwarding must preserve full-duplex
  HTTP/Unix-stream behavior and close/error propagation.
* **Ports at two boundaries.** Compose's `HOST:8080` is interpreted by dockerd
  inside the VM and must bind the guest NIC, because smolvm's forward enters
  through virtio-net. smolvm then exposes that resulting guest HOST port on
  macOS loopback by default, rejects collisions, and tears down the VM mapping
  when the Compose container stops. The guest API socket publication and
  workload port publication are separate mappings.
* **Bind paths and named volumes.** Compose resolves a relative bind source on
  the client before sending `POST /containers/create`; the same absolute path
  (or an explicit, deterministic translation) must exist in the Docker guest.
  The smolvm host mount must preserve read-only mode and source identity. The
  guest Docker data root, including named volumes, must be on persistent
  storage; `down -v` must remove only the declared project volumes. A bind
  source that is absent in the guest must fail clearly rather than silently
  creating an empty directory.
* **Image builds and locality.** dockerd/BuildKit must be ready before
  `up --build`; the build context must reach the guest without path or symlink
  ambiguity, and the result must be loaded/tagged in the same guest image
  store used by `docker create`. Cache/state must survive guest restart on the
  durable data root. The guest architecture must match the fixture's image
  platform (arm64 here).
* **Lifecycle and recovery.** Compose must be able to create, attach/start,
  inspect, exec, log, restart, stop, wait, remove, and remove volumes through
  the forwarded API. The guest VM and dockerd must remain alive across normal
  container transitions; a VM/daemon restart must preserve `/var/lib/docker`
  and reconnect the socket only after readiness. Exit observation must produce
  Docker `die`/wait status and not confuse an explicit stop with a workload
  exit. Recovery must not report containers as running when dockerd lost them.

For this fixture, Docker's ordinary bridge/DNS implementation handles the
`compatibility` → `resolver` service connection once the guest daemon is
healthy. The acceptance run explicitly verifies that service-name DNS and
east-west connectivity rather than inferring them from a single-service check.
