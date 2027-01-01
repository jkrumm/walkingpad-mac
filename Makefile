# walkingpad-mac — single-target dev loop.
# Run `make` for the menu, `make up` for everything else.

BINARY        := walkingpad
APP_NAME      := WalkingPad
CMD_DIR       := ./cmd/walkingpad
BIN_DIR       := ./bin
APP_BUNDLE    := $(BIN_DIR)/$(APP_NAME).app
APP_INSTALL   := /Applications/$(APP_NAME).app
PLIST_LABEL   := com.jkrumm.$(BINARY)
PLIST_DST     := $(HOME)/Library/LaunchAgents/$(PLIST_LABEL).plist
LOG_DIR       := $(HOME)/Library/Logs
LOG_OUT       := $(LOG_DIR)/$(BINARY).log
LOG_ERR       := $(LOG_DIR)/$(BINARY).err
HTTP_PORT     := 7706
DATA_DIR      := $(HOME)/Library/Application Support/$(APP_NAME)

# Swift client (apple/): sources the format and lint tiers read, the Xcode slot, the shared Apple tools.
SWIFT_FILES   := apple/WalkingPad apple/WalkingPadViewTests apple/Packages/PadKit/Sources apple/Packages/PadKit/Tests apple/Packages/PadKit/Package.swift
PADKIT        := apple/Packages/PadKit
# The shared Apple tools (slot wrapper, Mac release, Swift standard) come from one pinned basalt-config. Bump: change the
# version, run `$(SWIFT_STANDARD) write` and commit what it writes.
BASALT_CONFIG := bunx --package basalt-config@2.6.1
SWIFT_STANDARD := $(BASALT_CONFIG) basalt-swift-standard
# The pinned SwiftLint and XcodeGen land in .tools/, which CI caches.
SWIFT_TOOL    := XDG_CACHE_HOME="$(CURDIR)/.tools" $(SWIFT_STANDARD) tool
# Every xcodebuild and the signing run in the mini's one Apple slot; bare where there is no factory.
APPLE_SLOT    := $(BASALT_CONFIG) basalt-apple-slot --name walkingpad-mac-apple
# Build jobs cap for every xcodebuild here: the uncapped build starts one swift-frontend per core (12), which peaked the
# walkingpad-mac-apple slot step at ~2.9 GiB. Two jobs at low priority, as iris does; CI (CI set) has a runner of its own.
# swift test is capped at the same job count: uncapped, a cold build peaked the fast step at ~3.1 GiB (~0.9 GiB at two).
SWIFT_JOBS    ?= 2
SPM_CAP       := $(if $(CI),,--jobs $(SWIFT_JOBS))
XCB_NICE      := $(if $(CI),,nice -n 10)
XCB_CAP       := $(if $(CI),,-jobs $(SWIFT_JOBS) IDEBuildOperationMaxNumberOfConcurrentCompileTasks=$(SWIFT_JOBS))
# netrc, not the Keychain: resolving Sparkle's binary download waits on a Keychain prompt nobody answers on the
# headless mini, and holds the Apple slot until it is killed.
XCB           := $(XCB_NICE) xcodebuild -packageAuthorizationProvider netrc $(XCB_CAP)
# The offscreen snapshot harness is an app target of its own, WalkingPadSnapshots (apple/project.yml). CI builds it in
# check-apple so the harness cannot rot; app-release never does. make snapshots builds it into its own derived data and
# runs it; PNGs land in SNAP_DIR.
SNAP_APP      := apple/.dd-snap/Build/Products/Debug/WalkingPadSnapshots.app
SNAP_DIR      ?= apple/.snapshots
# make app-release: the Developer ID signed and notarized menu bar app. It is built where the repo lives and kept under
# the state dir (not in the worktree, which goes away) so make install-macbook can pull it from the mini.
CLIENT_DD     := apple/.dd-release
CLIENT_BUILT  := $(CLIENT_DD)/Build/Products/Release/$(APP_NAME).app
CLIENT_DIR    := $(HOME)/.local/state/$(BINARY)/client
CLIENT_APP    := $(CLIENT_DIR)/$(APP_NAME).app
NOTARIZE      ?= 1
# apple/release.json names the app through this link, so the shared release tool works on CLIENT_APP outside the repo.
CLIENT_LINK   := mkdir -p $(CLIENT_DD) "$(CLIENT_DIR)" && ln -sfn "$(CLIENT_DIR)" $(CLIENT_DD)/client
MAC_RELEASE   := $(BASALT_CONFIG) basalt-mac-release
RELEASE_CONFIG := --config apple/release.json
# Where the release tool reads a credential that is not in the environment (through secrets-run, never a bare op).
APPLE_CREDENTIALS_ITEM ?= op://mini/apple-developer
# The mini's signing keychain, which a reboot leaves locked; passed on only where both files exist.
SIGNING_KEYCHAIN ?= $(HOME)/Library/Keychains/iris-signing.keychain-db
SIGNING_KEYCHAIN_PASS_FILE ?= $(HOME)/.local/state/apple-developer/signing-keychain.pass
SIGNING_ENV    = $(if $(and $(wildcard $(SIGNING_KEYCHAIN)),$(wildcard $(SIGNING_KEYCHAIN_PASS_FILE))),SIGNING_KEYCHAIN="$(SIGNING_KEYCHAIN)" SIGNING_KEYCHAIN_PASS_FILE="$(SIGNING_KEYCHAIN_PASS_FILE)")
RELEASE_ENV    = APPLE_CREDENTIALS_ITEM="$(APPLE_CREDENTIALS_ITEM)"
# A notarization that ran out of time failed on Apple's side, not on these files: the slot must not refuse a second try.
NOTARY_SLOT    = BASALT_APPLE_RERUN=1 $(RELEASE_ENV) $(APPLE_SLOT) $(MAC_RELEASE) notarize $(RELEASE_CONFIG)

VERSION       := $(shell ./scripts/build-version.sh)
ROLLBACK_DIR  := $(HOME)/.local/state/$(BINARY)/rollback
ROLLBACK_APP  := $(ROLLBACK_DIR)/$(APP_NAME).app
HEALTH_URL    := http://127.0.0.1:$(HTTP_PORT)/health
LDFLAGS       := -ldflags "-X main.Version=$(VERSION) -s -w"

.DEFAULT_GOAL := help

help: ## (default) print this menu
	@printf "WalkingPad \033[1m%s\033[0m\n\n" "$(VERSION)"
	@awk 'BEGIN {FS = ":.*##"; printf "Targets:\n"} \
	  /^[a-zA-Z_-]+:.*?##/ {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@printf "\n\033[1mNormal flow\033[0m\n"
	@printf "  1. \033[36mmake up\033[0m   — every time you change Go code.\n"
	@printf "                It rebuilds the daemon, swaps /Applications/WalkingPad.app,\n"
	@printf "                kickstarts the LaunchAgent and prints the live version for\n"
	@printf "                confirmation.\n"
	@printf "  2. \033[36mmake logs\033[0m — print the last daemon log lines (bounded).\n"
	@printf "  3. \033[36mmake check-fast\033[0m — Go and Swift checks; \033[36mmake check\033[0m adds the app build.\n"

check: check-fast check-apple ## the full gate (CI runs it): check-fast plus the Xcode build of the app

check-fast: ## the lead's tier, no xcodebuild: gofmt, vet, golangci-lint, go test -race, Swift lint, swift test
	@unformatted=$$(gofmt -l $$(git ls-files '*.go')); \
	  if [ -n "$$unformatted" ]; then echo "gofmt: files need formatting:"; echo "$$unformatted"; exit 1; fi
	go vet ./...
	scripts/docs-images.sh --check
	$(MAKE) --no-print-directory lint
	$(MAKE) --no-print-directory test
	$(MAKE) --no-print-directory lint-swift
	$(MAKE) --no-print-directory test-swift

check-apple: ## xcodegen + xcodebuild of apple/WalkingPad in the Apple slot (one Xcode job on the mini)
	xcodegen="$$($(SWIFT_TOOL) xcodegen)" && cd apple && "$$xcodegen" generate --quiet
	$(APPLE_SLOT) $(XCB) -project apple/WalkingPad.xcodeproj -scheme WalkingPad -configuration Debug \
	  -destination 'platform=macOS' -derivedDataPath apple/.dd CODE_SIGNING_ALLOWED=NO build
	$(if $(CI),$(APPLE_SLOT) $(XCB) -project apple/WalkingPad.xcodeproj -scheme WalkingPadSnapshots -configuration Debug \
	  -destination 'platform=macOS' -derivedDataPath apple/.dd CODE_SIGNING_ALLOWED=NO build)
	@[ -d apple/.dd/Build/Products/Debug/$(APP_NAME).app/Contents/Resources/Metadata.appintents ] \
	  || { echo "check-apple: the app holds no Metadata.appintents: Shortcuts and Siri would not see its actions" >&2; exit 1; }
	$(MAKE) --no-print-directory test-views

test-views: ## the popover, Settings and History in offscreen windows: every control has a name and an identifier, History keeps its place
	xcodegen="$$($(SWIFT_TOOL) xcodegen)" && cd apple && "$$xcodegen" generate --quiet
	$(APPLE_SLOT) $(XCB) -project apple/WalkingPad.xcodeproj -scheme WalkingPadViewTests -configuration Debug \
	  -destination 'platform=macOS' -derivedDataPath apple/.dd CODE_SIGNING_ALLOWED=NO test

lint-swift: ## swift format lint, SwiftLint and the check of the shared Swift standard over apple/
	$(SWIFT_STANDARD) check
	swift format lint --strict -r $(SWIFT_FILES)
	swiftlint="$$($(SWIFT_TOOL) swiftlint)" && "$$swiftlint" lint --strict --no-cache --quiet

test-swift: ## swift test of apple/Packages/PadKit (decodes contracts/fixtures)
	cd $(PADKIT) && swift test $(SPM_CAP)

snapshots: ## draw the popover in every state and Settings, light and dark, offscreen into SNAP_DIR (SNAP_LIVE_URL adds the live host, GETs only)
	xcodegen="$$($(SWIFT_TOOL) xcodegen)" && cd apple && "$$xcodegen" generate --quiet
	$(APPLE_SLOT) $(XCB) -project apple/WalkingPad.xcodeproj -scheme WalkingPadSnapshots -configuration Debug \
	  -destination 'platform=macOS' -derivedDataPath apple/.dd-snap CODE_SIGNING_ALLOWED=NO build
	home=$$(mktemp -d) && trap 'rm -r "$$home"' EXIT && \
	  HOME="$$home" CFFIXED_USER_HOME="$$home" $(SNAP_APP)/Contents/MacOS/WalkingPadSnapshots --ui-snapshot "$(SNAP_DIR)"

docs-images: ## redraw the README pictures into docs/images/ (holds the Apple slot); look at them before committing
	scripts/docs-images.sh

app-release: ## Release build of the menu bar app, Developer ID signed, notarized and stapled into CLIENT_APP (NOTARIZE=0 signs only)
	xcodegen="$$($(SWIFT_TOOL) xcodegen)" && cd apple && "$$xcodegen" generate --quiet
	$(APPLE_SLOT) $(XCB) -project apple/WalkingPad.xcodeproj -scheme WalkingPad -configuration Release \
	  -destination 'platform=macOS' -derivedDataPath $(CLIENT_DD) CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
	  MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$$(git rev-list --count HEAD) build
	$(CLIENT_LINK) && rm -rf "$(CLIENT_APP)" && ditto $(CLIENT_BUILT) "$(CLIENT_APP)"
	$(SIGNING_ENV) $(RELEASE_ENV) $(APPLE_SLOT) $(MAC_RELEASE) sign $(RELEASE_CONFIG)
ifneq ($(NOTARIZE),0)
	$(NOTARY_SLOT) || { echo "app-release: with a submission id above, continue with: make app-release-resume ID=<id>" >&2; exit 1; }
endif
	@printf "client built  : \033[1m%s\033[0m  %s\n" "$(VERSION)" "$(CLIENT_APP)"

app-release-resume: ## wait on a submitted notarization and staple it, without a build or a new signature (ID=<submission id>)
	@[ -n "$(ID)" ] || { echo "app-release-resume: give ID=<submission id>" >&2; exit 2; }
	$(CLIENT_LINK)
	$(NOTARY_SLOT) --resume "$(ID)"

app-publish: app-release verify-app ## release the menu bar app into the update feed the host serves; the installed app takes it by itself
	scripts/publish-app.sh "$(CLIENT_APP)"

verify-app: ## check the built menu bar app: Developer ID, Hardened Runtime, stapled, Gatekeeper (NOTARIZE=0: signature only)
	$(CLIENT_LINK)
	$(RELEASE_ENV) $(MAC_RELEASE) verify $(RELEASE_CONFIG) $(if $(filter 0,$(NOTARIZE)),--developer-id,--release)
	@codesign -dvv "$(CLIENT_APP)" 2>&1 | grep -qx 'Identifier=com.jkrumm.walkingpad.client' \
	  || { echo "verify-app: the identifier is not com.jkrumm.walkingpad.client" >&2; exit 1; }

install-macbook: ## first setup of a MacBook only (one approval dialog): later builds arrive by app-publish
	scripts/install-macbook.sh "$(CLIENT_APP)"

test-live: ## PadKit decodes GET /status and /sessions from the live host (reads only)
	cd $(PADKIT) && PADKIT_LIVE_URL=http://127.0.0.1:$(HTTP_PORT) swift test $(SPM_CAP) --filter LiveHostTests

contracts: ## rewrite contracts/fixtures from the API handlers after an intended response change
	go test ./internal/api -run TestContractFixtures -count=1 -update

up: deploy ## rebuild daemon, deploy, reload, verify (the one command for everything)

deploy: ## ship the current build to /Applications and restart the LaunchAgent (refuses mid-walk; FORCE=1 overrides)
	@mkdir -p $(BIN_DIR)
	go build $(LDFLAGS) -o $(BIN_DIR)/$(BINARY) $(CMD_DIR)
	./scripts/build-app-bundle.sh $(BIN_DIR)/$(BINARY) $(VERSION) $(APP_BUNDLE)
	@mkdir -p "$(DATA_DIR)" "$(HOME)/Library/LaunchAgents"
	@if [ ! -f $(PLIST_DST) ]; then \
	  echo "first-run: installing LaunchAgent plist"; \
	  ./scripts/install-launch-agent.sh $(PLIST_DST); \
	  launchctl load -w $(PLIST_DST); \
	fi
	@./scripts/deploy-guard.sh
	@if [ -d $(APP_INSTALL) ]; then \
	  rm -rf $(ROLLBACK_DIR) && mkdir -p $(ROLLBACK_DIR) && ditto $(APP_INSTALL) $(ROLLBACK_APP) \
	    && echo "rollback copy : $(ROLLBACK_APP)"; \
	fi
	rm -rf $(APP_INSTALL)
	cp -R $(APP_BUNDLE) $(APP_INSTALL)
	launchctl kickstart -k gui/$$(id -u)/$(PLIST_LABEL)
	@sleep 1
	@printf "daemon source : \033[1m%s\033[0m\n" "$(VERSION)"
	@printf "daemon live   : %s\n" "$$($(MAKE) --no-print-directory version 2>/dev/null || echo '(no /health response yet — agent may still be booting)')"
	@if ./scripts/app-publish-due.sh; then $(MAKE) --no-print-directory app-publish; fi
	@echo "---"

version: ## print the sha the live daemon reports on /health (exit 1 when it does not answer)
	@v=$$(curl -fsS --max-time 3 $(HEALTH_URL) 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'); \
	  if [ -n "$$v" ]; then echo "$$v"; else echo "walkingpad: no version from $(HEALTH_URL)" >&2; exit 1; fi

rollback: ## reinstall the bundle the last deploy replaced and restart the LaunchAgent (refuses mid-walk; FORCE=1 overrides)
	@[ -d $(ROLLBACK_APP) ] || { echo "rollback: no saved bundle at $(ROLLBACK_APP)" >&2; exit 1; }
	@./scripts/deploy-guard.sh
	rm -rf $(APP_INSTALL)
	ditto $(ROLLBACK_APP) $(APP_INSTALL)
	launchctl kickstart -k gui/$$(id -u)/$(PLIST_LABEL)
	@sleep 1
	@printf "daemon live   : %s\n" "$$($(MAKE) --no-print-directory version 2>/dev/null || echo '(no /health response yet)')"

test: ## run all tests (script tests + Go race)
	./scripts/test-deploy-guard.sh
	./scripts/test-build-app-bundle.sh
	./scripts/test-install-macbook.sh
	./scripts/test-app-publish-due.sh
	./scripts/sparkle-tools.sh --self-test
	go test -race -count=1 ./...
verify: ## probe the running daemon's /health — exit 0 = live and healthy; warns when the Argo sync is off
	@body=$$(curl -fsS http://127.0.0.1:$(HTTP_PORT)/health) \
	  || { echo "walkingpad: NOT live — /health failed" >&2; exit 1; }; \
	  echo "walkingpad: live — /health OK"; \
	  case "$$body" in *'"sync":{"enabled":false'*) \
	    echo "walkingpad: WARNING — Argo sync is off, walks stay local: $$body" >&2 ;; \
	  esac

logs: ## print a bounded tail of the daemon logs in ~/Library/Logs, then exit
	@for f in $(LOG_OUT) $(LOG_ERR); do \
	  printf "\n==> %s <==\n" "$$f"; \
	  if [ -f "$$f" ]; then tail -n 50 "$$f"; else echo "(missing)"; fi; \
	done

scan: ## list nearby WalkingPad BLE devices (dev tool, not the daemon)
	@mkdir -p $(BIN_DIR)
	@go build $(LDFLAGS) -o $(BIN_DIR)/$(BINARY) $(CMD_DIR)
	$(BIN_DIR)/$(BINARY) scan

fmt: ## format Go + Swift, tidy modules
	gofmt -s -w .
	go mod tidy
	swift format --in-place -r $(SWIFT_FILES)

lint: ## run golangci-lint (pre-commit hook also runs this)
	@which golangci-lint > /dev/null || (echo "install: brew install golangci-lint" && exit 1)
	golangci-lint run ./...

clean: ## remove build artifacts
	rm -rf $(BIN_DIR) coverage.out apple/.dd apple/.dd-snap apple/.dd-release apple/.snapshots apple/WalkingPad.xcodeproj $(PADKIT)/.build

.PHONY: help check check-fast check-apple test-views app-release app-release-resume verify-app install-macbook lint-swift test-swift snapshots test-live contracts up deploy version rollback test verify logs scan fmt lint clean
