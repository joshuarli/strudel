SHELL := /bin/sh

PRODUCT := strudel
CONFIG ?= release
BINARY := .build/$(CONFIG)/$(PRODUCT)
STATE_DIR ?= $(HOME)/.strudel
SOCKET ?= /tmp/strudel.sock
ENGINE_HOST ?= unix://$(SOCKET)
COMPOSE_ROOT ?= $(CURDIR)
# Fixed host-to-guest VM mappings, for example:
# make serve PUBLISH_PORTS='18080:18080 15432:15432'
PUBLISH_PORTS ?=
PUBLISH_PORT_ARGUMENTS := $(foreach port,$(PUBLISH_PORTS),--publish-port $(port))
SMOLVM_SDK_ASSETS ?= ../smolvm/sdks/swift/.build-assets
SMOLVM_STAGE_SCRIPT ?= ../smolvm/sdks/swift/scripts/stage-native-sdk.sh
SMOLVM_LIBKRUN_SCRIPT ?= ../smolvm/scripts/build-libkrun-swift-sdk-macos.sh
SMOLVM_LIBRARY := $(SMOLVM_SDK_ASSETS)/lib/libsmolvm_swift_ffi.dylib
SMOLVM_LIBS := $(SMOLVM_SDK_ASSETS)/lib
SMOLVM_AGENT_ROOTFS := $(SMOLVM_SDK_ASSETS)/agent-rootfs
SMOLVM_BOOT_HELPER := $(SMOLVM_SDK_ASSETS)/smolvm-boot

.DEFAULT_GOAL := help

.PHONY: help assets build test serve run spike env

help:
	@printf '%s\n' \
		'make assets      Build and sign the native SmolVMSDK asset bundle' \
		'make build       Build the Strudel release binary' \
		'make test        Run the Swift test suite' \
		'make serve       Run the persistent smolvm Docker host for COMPOSE_ROOT' \
		'make spike       Pull and run a native smolvm SDK smoke workload' \
		'make env         Print Docker client environment exports'

assets:
	"$(SMOLVM_LIBKRUN_SCRIPT)"
	"$(SMOLVM_STAGE_SCRIPT)" "$(SMOLVM_SDK_ASSETS)"

build:
	swift build --configuration $(CONFIG)

test:
	swift test

serve: assets build
	@printf '%s\n' "Strudel Docker host serving on $(ENGINE_HOST)"
	@printf '%s\n' "Compose bind root: $(COMPOSE_ROOT)"
	@printf '%s\n' "VM publish ports: $(PUBLISH_PORTS)"
	@printf '%s\n' "In another shell: export DOCKER_HOST='$(ENGINE_HOST)'"
	@exec "$(BINARY)" \
		--socket "$(SOCKET)" \
		--state-dir "$(STATE_DIR)" \
		--compose-root "$(COMPOSE_ROOT)" \
		$(PUBLISH_PORT_ARGUMENTS) \
		--smolvm-library "$(SMOLVM_LIBRARY)" \
		--smolvm-libs "$(SMOLVM_LIBS)" \
		--smolvm-agent-rootfs "$(SMOLVM_AGENT_ROOTFS)" \
		--smolvm-boot-helper "$(SMOLVM_BOOT_HELPER)"

run: serve

spike: assets build
	"$(BINARY)" spike \
		--state-dir "$(STATE_DIR)/smoke" \
		--smolvm-library "$(SMOLVM_LIBRARY)" \
		--smolvm-libs "$(SMOLVM_LIBS)" \
		--smolvm-agent-rootfs "$(SMOLVM_AGENT_ROOTFS)" \
		--smolvm-boot-helper "$(SMOLVM_BOOT_HELPER)"

# Use `eval "$(make env)"` in the shell that will run Docker commands. A make
# recipe cannot export variables back into its parent shell.
env:
	@printf 'export DOCKER_HOST=%s\n' "$(ENGINE_HOST)"
