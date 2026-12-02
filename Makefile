ODIN    ?= /opt/odin/dev-2026-09/odin
OUT     := bin/webos_server
SRC     := src

# Release flags. Bounds checking and asserts are deliberately left enabled
# (both are on by default): this is a network-facing server parsing attacker
# controlled frames, where a bounds panic is a crash but an unchecked overflow
# is a memory-corruption bug.
RELEASE_FLAGS := -o:speed -vet -strict-style
DEBUG_FLAGS   := -o:none -debug -vet -strict-style

.PHONY: all build debug run test test-integration test-recovery check check-toolchain clean install-service deploy fmt

all: build

check-toolchain:
	./scripts/toolchain_check.sh "$(ODIN)"

build: check-toolchain
	@mkdir -p bin
	$(ODIN) build $(SRC) -out:$(OUT) $(RELEASE_FLAGS)
	@echo "built $(OUT)"

debug: check-toolchain
	@mkdir -p bin
	$(ODIN) build $(SRC) -out:$(OUT) $(DEBUG_FLAGS)

# Type-check without emitting a binary.
check: check-toolchain
	$(ODIN) check $(SRC) -vet -strict-style

test: check-toolchain
	$(ODIN) test $(SRC)

# Drives a real WebSocket client against a private instance on its own port
# and data directory. Needs a build first; never touches the live service.
test-integration: build
	./tests/run.sh

test-recovery: build
	python3 tests/recovery_tests.py
	python3 tests/archive_tests.py
	python3 tests/offsite_tests.py

run: build
	./$(OUT)

clean:
	rm -rf bin

# Direct copying can leave a half-installed production boundary. Deploy through
# the transactional release script instead.
install-service:
	@echo "service files are installed atomically by scripts/deploy_vps.sh" >&2
	@exit 1

deploy:
	./scripts/deploy_vps.sh
