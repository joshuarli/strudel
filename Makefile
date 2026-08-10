SHELL := /bin/sh

PRODUCT := strudel
CONFIG ?= release
BINARY := .build/$(CONFIG)/$(PRODUCT)

# Override any of these on the command line, for example:
#   make serve KERNEL=/path/to/vmlinux-arm64
APP_SUPPORT ?= $(HOME)/Library/Application Support/strudel
KERNEL ?= $(APP_SUPPORT)/kernels/vmlinux-arm64
STATE_DIR ?= $(HOME)/.strudel
SOCKET ?= /tmp/strudel.sock
ENGINE_HOST ?= unix://$(SOCKET)
BUILDKIT_SOCKET ?= $(STATE_DIR)/buildkit/public.sock
BUILDER ?= strudel
IMAGE ?= strudel-benchmark:latest
PULL_IMAGE ?= alpine:3.20
COMPOSE_ARGS ?= up --build -d
ITERATIONS ?= 3
WARM_PULL_ITERATIONS ?= 3
BENCHMARK_COMPOSE ?= 1
BENCHMARK_PULL ?= 1
COMPOSE_SCALE ?= 1
STATS_ENABLED ?= 1
WARM_BUILD_ENABLED ?= 1
CACHE_BUILD_ENABLED ?= 1
CACHE_BUILD_ITERATIONS ?= 3
NATIVE_BENCHMARK_STATE_DIR ?= $(STATE_DIR)/benchmark-native
PROFILE_DIR ?= .build/profiles
PROFILE_SECONDS ?= 20
PROFILE_TEMPLATE ?= Time Profiler
PROFILE_COMPOSE ?= 0
RESULTS_FILE ?=

.DEFAULT_GOAL := help

.PHONY: help build sign verify test serve run spike env builder compose benchmark benchmark-run benchmark-native profile

help:
	@printf '%s\n' \
		'make build       Build the release binary' \
		'make sign        Build and ad-hoc sign the release binary' \
		'make verify      Verify the signed release binary' \
		'make test        Run the complete Swift test suite' \
		'make serve       Build, sign, and serve Strudel in the foreground' \
		'make env         Print shell exports for Docker and Buildx' \
		'make builder     Register Strudel BuildKit as a remote builder' \
		'make compose     Run Compose with Strudel and the remote builder' \
		'make benchmark   Measure cold/warm pulls, builds, lifecycle, and Compose operations' \
		'make benchmark COMPOSE_SCALE=10  Measure Compose fan-out' \
		'make benchmark-native  Time the direct Containerization baseline' \
		'make profile     Record a Time Profiler or Allocations trace' \
		'make spike       Run the direct Containerization lifecycle proof'

build:
	swift build --configuration $(CONFIG)

sign: build
	codesign --force --sign - --entitlements Strudel.entitlements "$(BINARY)"

verify: sign
	codesign --verify --verbose=2 "$(BINARY)"

test:
	swift test

serve: sign
	@test -f "$(KERNEL)" || { \
		echo "Missing Linux ARM64 kernel: $(KERNEL)" >&2; \
		echo "Set it with: make serve KERNEL=/absolute/path/to/vmlinux-arm64" >&2; \
		exit 1; \
	}
	@printf '%s\n' "Strudel serving on $(ENGINE_HOST)"
	@printf '%s\n' "In another shell: export DOCKER_HOST='$(ENGINE_HOST)' BUILDX_BUILDER='$(BUILDER)'"
	@printf '%s\n' "For Compose builds: make builder STATE_DIR='$(STATE_DIR)' BUILDER='$(BUILDER)'"
	@printf '%s\n' 'Then: docker version'
	@exec "$(BINARY)" \
		--kernel "$(KERNEL)" \
		--socket "$(SOCKET)" \
		--state-dir "$(STATE_DIR)"

run: serve

spike: sign
	@test -f "$(KERNEL)" || { \
		echo "Missing Linux ARM64 kernel: $(KERNEL)" >&2; \
		exit 1; \
	}
	"$(BINARY)" spike --kernel "$(KERNEL)" --state-dir "$(STATE_DIR)/m0"

# Use `eval "$(make env)"` in the shell that will run Docker commands. A make
# recipe cannot export variables back into its parent shell.
env:
	@printf 'export DOCKER_HOST=%s\n' "$(ENGINE_HOST)"
	@printf 'export BUILDX_BUILDER=%s\n' "$(BUILDER)"

builder:
	@if docker buildx inspect "$(BUILDER)" >/dev/null 2>&1; then \
		docker buildx use "$(BUILDER)"; \
	else \
		docker buildx create \
			--name "$(BUILDER)" \
			--driver remote \
			--use \
			"unix://$(BUILDKIT_SOCKET)"; \
	fi

compose: builder
	DOCKER_HOST="$(ENGINE_HOST)" \
	BUILDX_BUILDER="$(BUILDER)" \
		docker compose $(COMPOSE_ARGS)

benchmark: sign
	$(MAKE) benchmark-run \
		ENGINE_HOST="$(ENGINE_HOST)" \
		STATE_DIR="$(STATE_DIR)" \
		BUILDER="$(BUILDER)" \
		IMAGE="$(IMAGE)" \
		PULL_IMAGE="$(PULL_IMAGE)" \
		ITERATIONS="$(ITERATIONS)" \
		WARM_PULL_ITERATIONS="$(WARM_PULL_ITERATIONS)" \
		BENCHMARK_COMPOSE="$(BENCHMARK_COMPOSE)" \
		BENCHMARK_PULL="$(BENCHMARK_PULL)" \
		COMPOSE_SCALE="$(COMPOSE_SCALE)" \
		STATS_ENABLED="$(STATS_ENABLED)" \
		WARM_BUILD_ENABLED="$(WARM_BUILD_ENABLED)" \
		CACHE_BUILD_ENABLED="$(CACHE_BUILD_ENABLED)" \
		CACHE_BUILD_ITERATIONS="$(CACHE_BUILD_ITERATIONS)" \
		RESULTS_FILE="$(RESULTS_FILE)"

benchmark-run:
	@if [ "$(BENCHMARK_COMPOSE)" = "1" ]; then \
		$(MAKE) builder STATE_DIR="$(STATE_DIR)" BUILDER="$(BUILDER)"; \
	fi
	ENGINE_HOST="$(ENGINE_HOST)" \
	BUILDER="$(BUILDER)" \
	IMAGE="$(IMAGE)" \
	PULL_IMAGE="$(PULL_IMAGE)" \
	ITERATIONS="$(ITERATIONS)" \
	WARM_PULL_ITERATIONS="$(WARM_PULL_ITERATIONS)" \
	COMPOSE_ENABLED="$(BENCHMARK_COMPOSE)" \
	PULL_ENABLED="$(BENCHMARK_PULL)" \
	COMPOSE_SCALE="$(COMPOSE_SCALE)" \
	STATS_ENABLED="$(STATS_ENABLED)" \
	WARM_BUILD_ENABLED="$(WARM_BUILD_ENABLED)" \
	CACHE_BUILD_ENABLED="$(CACHE_BUILD_ENABLED)" \
	CACHE_BUILD_ITERATIONS="$(CACHE_BUILD_ITERATIONS)" \
		RESULTS_FILE="$(RESULTS_FILE)" \
		./Scripts/benchmark.sh

benchmark-native: sign
	@test -f "$(KERNEL)" || { \
		echo "Missing Linux ARM64 kernel: $(KERNEL)" >&2; \
		exit 1; \
	}
	@printf '%s\n' '=== direct Apple Containerization spike ==='
	/usr/bin/time -l "$(BINARY)" spike \
		--kernel "$(KERNEL)" \
		--state-dir "$(NATIVE_BENCHMARK_STATE_DIR)"

profile: sign
	@command -v xcrun >/dev/null 2>&1 || { \
		echo 'profile: xcrun is required on macOS' >&2; \
		exit 1; \
	}
	@profile_pid="$(PID)"; \
	if [ -z "$$profile_pid" ]; then profile_pid="$$(pgrep -n -x $(PRODUCT) || true)"; fi; \
	if [ -z "$$profile_pid" ]; then \
		echo 'profile: start Strudel first with make serve' >&2; \
		exit 1; \
	fi; \
	mkdir -p "$(PROFILE_DIR)"; \
	trace="$(PROFILE_DIR)/$(PRODUCT)-$$(date +%Y%m%d-%H%M%S).trace"; \
	printf '%s\n' "Recording $(PROFILE_TEMPLATE) for $(PROFILE_SECONDS)s in $$trace"; \
	xcrun xctrace --no-prompt record \
		--template "$(PROFILE_TEMPLATE)" \
		--attach "$$profile_pid" \
		--time-limit "$(PROFILE_SECONDS)s" \
		--output "$$trace" & \
	profiler_pid=$$!; \
	sleep 1; \
	benchmark_status=0; \
	$(MAKE) benchmark-run \
		ENGINE_HOST="$(ENGINE_HOST)" \
		STATE_DIR="$(STATE_DIR)" \
		BUILDER="$(BUILDER)" \
		IMAGE="$(IMAGE)" \
		PULL_IMAGE="$(PULL_IMAGE)" \
		BENCHMARK_COMPOSE="$(PROFILE_COMPOSE)" \
		BENCHMARK_PULL="$(BENCHMARK_PULL)" || benchmark_status=$$?; \
	wait "$$profiler_pid" || true; \
	exit "$$benchmark_status"
