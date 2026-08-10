#!/bin/sh

set -eu

ENGINE_HOST=${ENGINE_HOST:-unix:///tmp/strudel.sock}
BUILDER=${BUILDER:-strudel}
IMAGE=${IMAGE:-strudel-benchmark:latest}
PULL_IMAGE=${PULL_IMAGE:-alpine:3.20}
ITERATIONS=${ITERATIONS:-3}
WARM_PULL_ITERATIONS=${WARM_PULL_ITERATIONS:-3}
COMPOSE_ENABLED=${COMPOSE_ENABLED:-1}
PULL_ENABLED=${PULL_ENABLED:-1}
COMPOSE_FILE=${COMPOSE_FILE:-Benchmarks/compose/compose.yaml}
COMPOSE_PROJECT=${COMPOSE_PROJECT:-strudel-benchmark}
COMPOSE_SCALE=${COMPOSE_SCALE:-1}
STATS_ENABLED=${STATS_ENABLED:-1}
WARM_BUILD_ENABLED=${WARM_BUILD_ENABLED:-1}
CACHE_BUILD_ENABLED=${CACHE_BUILD_ENABLED:-1}
CACHE_BUILD_ITERATIONS=${CACHE_BUILD_ITERATIONS:-3}
CACHE_BUILD_CONTEXT=${CACHE_BUILD_CONTEXT:-Benchmarks/cache}
CACHE_BUILD_DOCKERFILE=${CACHE_BUILD_DOCKERFILE:-Benchmarks/cache/Dockerfile}
CACHE_BUILD_TAG=${CACHE_BUILD_TAG:-strudel-cache-benchmark:latest}
RESULTS_FILE=${RESULTS_FILE:-}

if [ -n "$RESULTS_FILE" ] && [ ! -e "$RESULTS_FILE" ]; then
    mkdir -p "$(dirname "$RESULTS_FILE")"
    printf '%s\n' 'timestamp,operation,wall_seconds,client_max_rss_bytes' > "$RESULTS_FILE"
fi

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
    timing_file=$(mktemp "${TMPDIR:-/tmp}/strudel-benchmark-time.XXXXXX")
    /usr/bin/time -l "$@" >/dev/null 2>"$timing_file"
    real=$(awk '$2 == "real" {print $1; exit}' "$timing_file")
    rss=$(awk '/maximum resident set size/ {print $1; exit}' "$timing_file")
    printf 'wall=%ss client_max_rss=%s bytes\n' "${real:-unknown}" "${rss:-unknown}"
    if [ -n "$RESULTS_FILE" ]; then
        printf '%s,%s,%s,%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$label" "${real:-}" "${rss:-}" >> "$RESULTS_FILE"
    fi
    rm -f "$timing_file"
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
    i=1
    while [ "$i" -le "$WARM_PULL_ITERATIONS" ]; do
        time_docker "image pull warm round $i $PULL_IMAGE" pull "$PULL_IMAGE"
        i=$((i + 1))
    done
fi

if [ "$COMPOSE_ENABLED" = "1" ]; then
    printf '\n%s\n' '=== Compose path ==='
    printf '%s\n' "Buildx builder: $BUILDER"
    time_cmd "compose up --build scale=$COMPOSE_SCALE" env \
        DOCKER_HOST="$ENGINE_HOST" \
        BUILDX_BUILDER="$BUILDER" \
        docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" up --build --scale app="$COMPOSE_SCALE" -d
    if [ "$WARM_BUILD_ENABLED" = "1" ]; then
        time_cmd "compose build warm cache" env \
            DOCKER_HOST="$ENGINE_HOST" \
            BUILDX_BUILDER="$BUILDER" \
            docker compose -f "$COMPOSE_FILE" -p "$COMPOSE_PROJECT" build --quiet
    fi
    if [ "$CACHE_BUILD_ENABLED" = "1" ]; then
        printf '\n%s\n' '=== BuildKit cache-mount path ==='
        i=1
        while [ "$i" -le "$CACHE_BUILD_ITERATIONS" ]; do
            cache_output="/tmp/strudel-buildkit-cache-$$-$i.tar"
            time_cmd "buildkit cache-mount build round $i" env \
                DOCKER_HOST="$ENGINE_HOST" \
                BUILDX_BUILDER="$BUILDER" \
                docker buildx build \
                    --builder "$BUILDER" \
                    --progress quiet \
                    --file "$CACHE_BUILD_DOCKERFILE" \
                    --build-arg "CACHE_ROUND=$i" \
                    --tag "$CACHE_BUILD_TAG" \
                    --output "type=oci,dest=$cache_output" \
                    "$CACHE_BUILD_CONTEXT"
            rm -f "$cache_output"
            i=$((i + 1))
        done
        time_cmd "buildkit cache disk usage" env \
            DOCKER_HOST="$ENGINE_HOST" \
            BUILDX_BUILDER="$BUILDER" \
            docker buildx du
    fi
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
    --memory 128m \
    --cpus 0.5 \
    --read-only \
    --tmpfs /run:size=8m,noexec \
    --mount "type=volume,source=$volume_name,target=/data" \
    "$IMAGE" \
    sh -c 'while :; do sleep 1; done'
time_docker "container start + native process launch" start "$container_name"
time_docker "container inspect resources" inspect "$container_name"
if [ "$STATS_ENABLED" = "1" ]; then
    time_docker "container stats snapshot" stats --no-stream "$container_name" || printf '%s\n' 'stats snapshot unavailable; continuing benchmark'
fi

i=1
while [ "$i" -le "$ITERATIONS" ]; do
    time_docker "container exec round $i" exec "$container_name" true
    i=$((i + 1))
done

time_docker "container logs tail + timestamps" logs --tail 1 --timestamps "$container_name"
time_docker "container stop + native teardown" stop -t 1 "$container_name"
time_docker "container metadata removal" rm "$container_name"
