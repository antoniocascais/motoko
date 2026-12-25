# Recipes use `set -o pipefail` (bash-only); CI runners default /bin/sh to dash.
SHELL       := /bin/bash

APP_NAME    := motoko
VERSION     ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
DIST_DIR    := dist

# Every image comes from the pin file so Dependabot sees it. Fails closed: the
# role must appear exactly once and be digest-pinned, rather than `docker run`
# an empty or floating image.
PINS        := build/pins/Dockerfile
pin          = $(or $(shell awk -v r='$(1)' 'tolower($$1)=="from" && tolower($$3)=="as" && $$4==r {n++; ref=$$2} END {if (n==1 && ref ~ /@sha256:[0-9a-f]{64}$$/) print ref}' $(PINS)),$(error role '$(1)' in $(PINS) is missing, duplicated, or not pinned by @sha256 digest))

GO_IMAGE    := $(call pin,go)
LINT_IMAGE  := $(call pin,lint)
TRIVY_IMAGE := $(call pin,trivy)
# Matches the golden image's apt (2.6, gpgv, no gnupg), so apt behaves as it
# does during the bake.
APT_IMAGE   := $(call pin,apt)
# debian:12-slim ships no CA certificates; the host's bundle is mounted read-only.
CA_BUNDLE   ?= /etc/ssl/certs/ca-certificates.crt
CACHE_DIR   := .cache

COVERAGE_MIN := 80

DOCKER_RUN  := docker run --rm \
	--user $(shell id -u):$(shell id -g) \
	--read-only \
	--tmpfs /tmp:rw,exec \
	-v $(CURDIR):/src \
	-v $(CURDIR)/$(CACHE_DIR)/go-build:/tmp/go-build \
	-v $(CURDIR)/$(CACHE_DIR)/go-mod:/tmp/go-mod \
	-e HOME=/tmp \
	-e GOTOOLCHAIN=local \
	-e GOPATH=/tmp \
	-e GOCACHE=/tmp/go-build \
	-e GOMODCACHE=/tmp/go-mod \
	-w /src

LDFLAGS := -ldflags "-X main.version=$(VERSION)"

# The DB is deliberately unpinned: a CVE published upstream can turn an
# unrelated PR red. Accept a finding in .trivyignore with an expiry and reason.
TRIVY_RUN   := docker run --rm \
	--user $(shell id -u):$(shell id -g) \
	--read-only \
	--tmpfs /tmp:rw \
	-v $(CURDIR)/$(CACHE_DIR)/trivy:/trivy-cache \
	-e HOME=/tmp \
	-e TRIVY_CACHE_DIR=/trivy-cache
# Vulnerabilities: only fixable HIGH/CRITICAL. Secrets have no fixed version, so
# they gate at every severity.
TRIVY_VULN_FLAGS   := --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 --skip-version-check
TRIVY_SECRET_FLAGS := --scanners secret --secret-config /trivy-secret.yaml --severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL --exit-code 1 --skip-version-check
# Trivy looks for the default ignore file relative to the container cwd, not the
# scanned path, so mount it and pass it explicitly. Absent file = no ignores.
TRIVY_IGNORE_MOUNT := $(if $(wildcard .trivyignore),-v $(CURDIR)/.trivyignore:/trivyignore:ro)
TRIVY_IGNORE_FLAG  := $(if $(wildcard .trivyignore),--ignorefile /trivyignore)
SCAN_SRC    := $(CACHE_DIR)/scan-src
SCAN_BIN    ?= $(DIST_DIR)/$(APP_NAME)

.PHONY: build test test-apt lint scan scan-fs scan-bin tidy clean help

## build: Compile the binary to dist/
build:
	@mkdir -p $(DIST_DIR) $(CACHE_DIR)/go-build $(CACHE_DIR)/go-mod
	$(DOCKER_RUN) $(GO_IMAGE) go build -buildvcs=false $(LDFLAGS) -o $(DIST_DIR)/$(APP_NAME) .

## test: Run all tests; fail if coverage below $(COVERAGE_MIN)%
test:
	@mkdir -p $(CACHE_DIR)/go-build $(CACHE_DIR)/go-mod
	$(DOCKER_RUN) $(GO_IMAGE) go test ./... -v -count=1 -coverprofile=$(CACHE_DIR)/coverage.out
	@set -e -o pipefail; \
		cov=$$($(DOCKER_RUN) $(GO_IMAGE) go tool cover -func=$(CACHE_DIR)/coverage.out | awk '/^total:/ {print $$3}' | tr -d '%'); \
		if [ -z "$$cov" ]; then echo "ERROR: could not parse coverage from $(CACHE_DIR)/coverage.out" >&2; exit 2; fi; \
		awk -v c="$$cov" -v m="$(COVERAGE_MIN)" 'BEGIN { if (c+0 < m+0) { printf "FAIL: coverage %s%% < %s%% required\n", c, m; exit 1 } printf "OK: coverage %s%% >= %s%%\n", c, m }'

## test-apt: Run real apt against Anthropic's repo with the golden image's key, source and pin (needs network)
test-apt:
	@mkdir -p $(CACHE_DIR)/go-build $(CACHE_DIR)/go-mod
	$(DOCKER_RUN) -e CGO_ENABLED=0 $(GO_IMAGE) go test -c -tags apt -o $(CACHE_DIR)/apt.test ./pkg/vm
	docker run --rm \
		--user $(shell id -u):$(shell id -g) \
		--read-only \
		--tmpfs /tmp:rw,exec \
		-v $(CURDIR)/$(CACHE_DIR)/apt.test:/usr/local/bin/apt.test:ro \
		-v $(CA_BUNDLE):/etc/ssl/certs/ca-certificates.crt:ro \
		-e HOME=/tmp \
		-w /tmp \
		$(APT_IMAGE) apt.test -test.v -test.run '^TestApt_'

## lint: Run golangci-lint
lint:
	@mkdir -p $(CACHE_DIR)/go-build $(CACHE_DIR)/go-mod
	$(DOCKER_RUN) $(LINT_IMAGE) golangci-lint run --build-tags apt ./...

## scan: Trivy scan of tracked files (go.mod deps, secrets) and the built binary (Go stdlib)
scan: build scan-fs scan-bin

## scan-fs: Trivy scan of tracked files only (vulnerabilities, then secrets)
scan-fs:
	@mkdir -p $(CACHE_DIR)/trivy
	@# Copy tracked files only, so local results equal CI and untracked notes,
	@# .claude/ and dist/ are never scanned. pipefail: a failed stage must not
	@# leave a partial tree that then scans clean.
	rm -rf $(SCAN_SRC) && mkdir -p $(SCAN_SRC)
	set -eo pipefail; git ls-files -z | while IFS= read -r -d '' f; do if [ -e "$$f" ]; then printf '%s\0' "$$f"; fi; done | tar --null -T - -cf - | tar -xf - -C $(SCAN_SRC)
	$(TRIVY_RUN) $(TRIVY_IGNORE_MOUNT) -v $(CURDIR)/$(SCAN_SRC):/scan:ro $(TRIVY_IMAGE) fs $(TRIVY_VULN_FLAGS) $(TRIVY_IGNORE_FLAG) /scan
	$(TRIVY_RUN) $(TRIVY_IGNORE_MOUNT) -v $(CURDIR)/trivy-secret.yaml:/trivy-secret.yaml:ro -v $(CURDIR)/$(SCAN_SRC):/scan:ro $(TRIVY_IMAGE) fs $(TRIVY_SECRET_FLAGS) $(TRIVY_IGNORE_FLAG) /scan

## scan-bin: Trivy scan of a binary's embedded build info (SCAN_BIN, default dist/motoko)
scan-bin:
	@test -f '$(SCAN_BIN)' || { echo "ERROR: $(SCAN_BIN) not found; run 'make build'" >&2; exit 1; }
	@mkdir -p $(CACHE_DIR)/trivy
	@# go.mod says nothing about the stdlib the binary was compiled with; only
	@# the binary's embedded build info does.
	$(TRIVY_RUN) $(TRIVY_IGNORE_MOUNT) -v $(abspath $(dir $(SCAN_BIN))):/bin-scan:ro $(TRIVY_IMAGE) rootfs $(TRIVY_VULN_FLAGS) $(TRIVY_IGNORE_FLAG) /bin-scan/$(notdir $(SCAN_BIN))

## tidy: Run go mod tidy
tidy:
	@mkdir -p $(CACHE_DIR)/go-build $(CACHE_DIR)/go-mod
	$(DOCKER_RUN) $(GO_IMAGE) go mod tidy

## clean: Remove build artifacts and cache
clean:
	rm -rf $(DIST_DIR) $(CACHE_DIR)

## help: Show available targets
help:
	@echo "Usage: make [target]"
	@echo ""
	@sed -n 's/^## //p' $(MAKEFILE_LIST) | column -t -s ':' | sed 's/^/  /'
