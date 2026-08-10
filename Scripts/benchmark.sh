#!/bin/sh

set -eu

ENGINE_HOST=${ENGINE_HOST:-unix:///tmp/strudel.sock}
BUILDER=${BUILDER:-strudel}
IMAGE=${IMAGE:-strudel-benchmark:latest}
PULL_IMAGE=${PULL_IMAGE:-alpine:3.20}
ITERATIONS=${ITERATIONS:-3}
COMPOSE_ENABLED=${COMPOSE_ENABLED:-1}
PULL_ENABLED=${PULL_ENABLED:-1}
COMPOSE_FILE=${COMPOSE_FILE:-Benchmarks/compose/compose.yaml}
COMPOSE_PROJECT=${COMPOSE_PROJECT:-strudel-benchmark}

if ! command -v docker >/dev/null 2>&1; then
    echo "benchmark: docker CLI not found" >&2
    exit 1
fi

docker_cmd() {
    DOCKER_HOST="$ENGINE_HOST" docker "$@"
}

time_cmd() {
    label=$1
    shift
    printf '\n=== %s ===\n' "$label"
    /usr/bin/time -l "$@" >/dev/null
}

time_docker() {
    label=$1
    shift
    time_cmd "$label" env DOCKER_HOST="$ENGINE_HOST" docker "$@"
}

cleanup() {
    docker_cmd rm -f "$container_name" >/dev/null 2>&1 || :
    docker_cmd volume rm "$volume_name" >/dev/null 2>&1 || :
    if [ "$COMPOSE_ENABLED" = "1" ]; then
        docker_cmd compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" down -v >/dev/null 2>&1 || :
    fi
}

container_name="strudel-benchmark-$$"
volume_name="strudel-benchmark-volume-$$"
trap cleanup EXIT INT TERM

printf '%s\n' "Strudel benchmark: host=$ENGINE_HOST image=$IMAGE iterations=$ITERATIONS"
printf '%s\n' "Pull image: $PULL_IMAGE enabled=$PULL_ENABLED"
printf '%s\n' "Compose builds the fixture image first; direct lifecycle timings use that warm image."

if [ "$PULL_ENABLED" = "1" ]; then
    time_docker "image pull $PULL_IMAGE" pull "$PULL_IMAGE"
fi

if [ "$COMPOSE_ENABLED" = "1" ]; then
    printf '\n%s\n' '=== Compose path ==='
    printf '%s\n' "Buildx builder: $BUILDER"
    time_cmd "compose up --build" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" up --build -d
    time_cmd "compose ps" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" ps
    time_cmd "compose exec" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" exec -T app true
    time_cmd "compose logs" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" logs --no-color app
    time_cmd "compose down -v" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" down -v
fi

time_docker "Docker API version" version
docker_cmd image inspect "$IMAGE" >/dev/null 2>&1 || {
    echo "benchmark: image '$IMAGE' is not present; run with Compose enabled first or set IMAGE" >&2
    exit 1
}

time_docker "volume create" volume create "$volume_name"
time_docker "container create + native preparation" create \
    --name "$container_name" \
    --label com.strudel.benchmark=true \
    --mount "type=volume,source=$volume_name,target=/data" \
    "$IMAGE" \
    sh -c 'while :; do sleep 1; done'
time_docker "container start + native process launch" start "$container_name"

i=1
while [ "$i" -le "$ITERATIONS" ]; do
    time_docker "container exec round $i" exec "$container_name" true
    i=$((i + 1))
done

time_docker "container logs" logs "$container_name"
time_docker "container stop + native teardown" stop -t 1 "$container_name"
time_docker "container metadata removal" rm "$container_name"
