.PHONY: kit-test-one app-test-repeat config-pull content-import app-icon app-generate app-build app-check-plist app-build-release app-test app-test-ci app-test-one app-test-ipad app-sim-info app-sim-boot ci-app-tools app-devcontent app-devfixture app-uitestfixture app-run kit-test kit-lint

# Any installed iOS 27 simulator works (`xcrun simctl list devices available`).
SIM ?= iPhone 17
# Several runtimes can be installed (an iPhone 17 also exists on iOS 26.5), so pin the OS:
# the newest installed iOS 27 runtime unless overridden (`make app-test SIM_OS=27.1`).
SIM_OS ?= $(shell xcrun simctl list runtimes | grep -o 'iOS 27\.[0-9.]*' | cut -d' ' -f2 | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
APP_DEST := platform=iOS Simulator,name=$(SIM),OS=$(SIM_OS)
IPAD_SIM ?= iPad Pro 13-inch (M5)
IPAD_DEST := platform=iOS Simulator,name=$(IPAD_SIM),OS=$(SIM_OS)
APP_DERIVED := build/DerivedData
# Deployment-specific identifiers (Apple team, API host, AWS bucket names, ...) are GitHub Actions
# variables on this repo, never committed. `make config-pull` writes the gitignored
# App/Config/Local.xcconfig and infra/envs/prod/backend.hcl from them (see docs/release.md). Each
# variable can be overridden by an env var of the same name (CI, offline).
CONFIG_PULL := scripts/config-pull.sh
# $(call mwp_var,NAME): env, else GitHub variable NAME; empty if neither is available. Expanded
# lazily, only by the targets that use it.
mwp_var = $(shell $(CONFIG_PULL) get $(1))

config-pull:
	@$(CONFIG_PULL) pull

# Simulator builds are signed ad hoc (no team needed): unsigned apps get no Keychain access
# (errSecMissingEntitlement), so the device id and sync credentials could not be stored.
SIM_SIGNING := CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual

# XcodeGen regenerates the (ignored) project, so the pinned package versions live in
# App/Package.resolved and are copied in. After changing a package, run
# `xcodebuild -resolvePackageDependencies` and copy the project's Package.resolved back.
APP_RESOLVED := MagicWoodsPlayer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
app-generate:
	xcodegen generate
	@mkdir -p $(dir $(APP_RESOLVED)) && cp App/Package.resolved $(APP_RESOLVED)

app-build: app-generate
	xcodebuild build -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(APP_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING)
	@$(MAKE) --no-print-directory app-check-plist

# Siri ("play <story> on Magic Woods", App/Sources/Siri): the usage string, the intent and its media
# category (KEY=TEXT: the value must contain TEXT), and multiple scenes, without which UIKit never
# asks the app for its intent handler. Without these Siri never reaches the app.
VOICE_PLIST_KEYS := NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription NSSiriUsageDescription INIntentsSupported=INPlayMediaIntent INSupportedMediaCategories=INMediaCategoryGeneral UIApplicationSceneManifest:UIApplicationSupportsMultipleScenes=true

# The built Debug Info.plist must carry the pinned API hosts (pairing refuses everything without),
# ATS NSAllowsLocalNetworking (the local harness is plain http on 127.0.0.1), and the microphone
# and speech recognition usage strings (voice search would crash at the first tap without them),
# the Siri keys and multiple scenes.
app-check-plist:
	@scripts/check-plist-keys.sh "$(APP_DERIVED)/Build/Products/Debug-iphonesimulator/MagicWoodsPlayer.app/Info.plist" $(VOICE_PLIST_KEYS)
	@v=$$(/usr/libexec/PlistBuddy -c 'Print :MWPAllowedAPIHosts' "$(APP_DERIVED)/Build/Products/Debug-iphonesimulator/MagicWoodsPlayer.app/Info.plist" 2>&1) || { echo "MWPAllowedAPIHosts missing from built Debug Info.plist: $$v" >&2; exit 1; }; \
	case "$$v" in *127.0.0.1*) ;; *) echo "Debug MWPAllowedAPIHosts lacks 127.0.0.1: '$$v'" >&2; exit 1;; esac
	@v=$$(/usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity:NSAllowsLocalNetworking' "$(APP_DERIVED)/Build/Products/Debug-iphonesimulator/MagicWoodsPlayer.app/Info.plist" 2>&1); \
	[ "$$v" = true ] || { echo "Debug Info.plist lacks NSAllowsLocalNetworking: $$v" >&2; exit 1; }

# Release build for the simulator (unsigned). Fails if the app bundles DevContent or
# UITestContent, or links the DEBUG-only DevContentEndpointProvider or fake speech recogniser.
# APP_STORE=1 (use it before any App Store build, not TestFlight) also fails while the app carries
# Settings.bundle, the Cast diagnostics page (#156).
# RELEASE_REQUIRE_HOSTS=1 (use it before TestFlight; see infra/README.md) also fails when the
# built app's MWPAllowedAPIHosts is empty, i.e. it would refuse every pairing link. Off by
# default so CI, which has no API host, still builds. With it on, `make config-pull` runs first
# (the host comes from App/Config/Local.xcconfig).
RELEASE_REQUIRE_HOSTS ?= 0
APP_RELEASE_PRODUCT := $(APP_DERIVED)/Build/Products/Release-iphonesimulator/MagicWoodsPlayer.app
app-build-release: app-generate $(if $(filter 1,$(RELEASE_REQUIRE_HOSTS)),config-pull)
	xcodebuild build -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -configuration Release -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO $(RELEASE_FLAGS)
	@test -d "$(APP_RELEASE_PRODUCT)" || { echo "$(APP_RELEASE_PRODUCT) missing: the Release build produced no app" >&2; exit 1; }
	@found=$$(find "$(APP_RELEASE_PRODUCT)" -name DevContent -o -name UITestContent); \
	if [ -n "$$found" ]; then echo "Release app bundles dev content: $$found" >&2; exit 1; fi
	@if grep -q DevContentEndpointProvider "$(APP_RELEASE_PRODUCT)/MagicWoodsPlayer"; then \
		echo "Release app links DevContentEndpointProvider" >&2; exit 1; fi
	@if grep -q -e DebugFakeSpeechRecognizer -e FakeSpeechHold -e RouteDebugLog -e nowplaying.routes.invoked -e SeedFavourites -e SeedProfiles -e KidModeOneFingerHold -e KidModeAskToLeave -e LowDiskSpace -e NoAutoDownload -e FixtureLinkLog -e ShowFirstRunJoin -e FakeFamilies -e FakeFamilyAOffline -e SeedFamilyOwner -e DebugFakeFamilyProtocol "$(APP_RELEASE_PRODUCT)/MagicWoodsPlayer"; then \
		echo "Release app links DEBUG-only test hooks (fake speech recogniser, route probe, seed or kid-mode arguments)" >&2; exit 1; fi
	@scripts/check-plist-keys.sh "$(APP_RELEASE_PRODUCT)/Info.plist" $(VOICE_PLIST_KEYS)
	@if [ "$(APP_STORE)" = 1 ] && [ -e "$(APP_RELEASE_PRODUCT)/Settings.bundle" ]; then \
		echo "Release app carries Settings.bundle (the Cast diagnostics page, internal TestFlight only): remove it before an App Store build (#156)" >&2; exit 1; fi
	@if /usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity' "$(APP_RELEASE_PRODUCT)/Info.plist" >/dev/null 2>&1; then \
		echo "Release Info.plist carries NSAppTransportSecurity (Debug only)" >&2; exit 1; fi
	@if [ "$(RELEASE_REQUIRE_HOSTS)" = 1 ]; then scripts/check-release-hosts.sh "$(APP_RELEASE_PRODUCT)/Info.plist"; fi
	@echo "Release app is free of DevContent, UITestContent, DevContentEndpointProvider, the fake speech recogniser and ATS exceptions"

# Extra xcodebuild arguments for app-test (e.g. APP_TEST_FLAGS='-parallel-testing-enabled NO').
APP_TEST_FLAGS ?=
app-test: app-generate app-uitestfixture app-sim-info
	xcodebuild test -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(APP_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING) $(APP_TEST_FLAGS)

# CI: the UI tests with one retry of a failed test (the accessibility audit's "Contrast failed"
# flake; a test must fail twice to fail the run, assertions are unchanged) and a result bundle
# (build/app-test.xcresult) for the failure artifact. xcodebuild refuses an existing bundle path.
app-test-ci: app-sim-boot
	rm -rf build/app-test.xcresult
	$(MAKE) app-test APP_TEST_FLAGS="-retry-tests-on-failure -test-iterations 2 -resultBundlePath build/app-test.xcresult"

# The simulator the app targets resolve to (SIM, SIM_OS: override either), and what is installed.
# Fails early with a clear message when no iOS 27 runtime exists (SIM_OS empty).
app-sim-info:
	@test -n "$(SIM_OS)" || { echo "No iOS 27 simulator runtime installed (xcrun simctl list runtimes); set SIM_OS" >&2; exit 2; }
	@echo "Destination: $(APP_DEST)"
	@xcrun simctl list devices available | grep -E -- '^-- iOS|$(SIM)' || true
	@xcrun simctl list devices available | grep -q -F "$(SIM) (" || { echo "No available simulator named '$(SIM)': set SIM" >&2; exit 2; }

# Boots the simulator the tests target and waits until it has finished booting. On the hosted
# runner a cold simulator made the first UI test fail to start ("Timed out waiting for AX loaded
# notification", "Failed to launch") before any test ran; xcodebuild then found it already up.
app-sim-boot: app-sim-info
	@udid=$$(xcrun simctl list devices available | awk -v hdr="-- iOS $(SIM_OS) --" -v name="$(SIM)" \
		'$$0==hdr{on=1;next} /^-- /{on=0} on && index($$0,"    " name " (")==1 {match($$0,/\([0-9A-F-]{36}\)/); print substr($$0,RSTART+1,RLENGTH-2); exit}'); \
	test -n "$$udid" || { echo "No '$(SIM)' on iOS $(SIM_OS) to boot" >&2; exit 2; }; \
	echo "Booting $(SIM) (iOS $(SIM_OS)) $$udid"; \
	xcrun simctl bootstatus "$$udid" -b

# Tools the app targets need that the hosted macOS runner lacks (XcodeGen; ffmpeg for the UI test
# fixture). uv comes from astral-sh/setup-uv in CI. Idempotent.
ci-app-tools:
	HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install xcodegen ffmpeg

# One UI test class or method: make app-test-one ONLY=SmokeTests/testSelectListenPlayNext
app-test-one: app-generate app-uitestfixture
	@test -n "$(ONLY)" || { echo "usage: make app-test-one ONLY=<Class>[/<method>]" >&2; exit 2; }
	xcodebuild test -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(APP_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING) -only-testing:MagicWoodsPlayerUITests/$(ONLY)

# The same test(s) N times in a row, whatever the outcome (xcodebuild -test-iterations, no retry),
# to measure a flake: make app-test-repeat ONLY=SmokeTests/testSearchFindsStoryAndPlaysIt N=10
# (ONLY may list several tests, space separated, quoted).
# Prints the passed and failed runs of each test (full log: build/app-test-repeat.log).
N ?= 10
app-test-repeat: app-generate app-uitestfixture app-sim-info
	@test -n "$(ONLY)" || { echo "usage: make app-test-repeat ONLY=<Class>[/<method>] [N=10]" >&2; exit 2; }
	mkdir -p build && rm -rf build/app-test-repeat.xcresult
	set -o pipefail; xcodebuild test -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(APP_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING) $(foreach t,$(ONLY),-only-testing:MagicWoodsPlayerUITests/$(t)) $(if $(filter-out 1,$(N)),-test-iterations $(N)) -resultBundlePath build/app-test-repeat.xcresult 2>&1 | tee build/app-test-repeat.log | grep -E "^Test [Cc]ase .* (passed|failed)|\*\* TEST" || true
	@grep -oE "^Test [Cc]ase .*\]' (passed|failed)" build/app-test-repeat.log | sed -E "s/^Test [Cc]ase '-\[[A-Za-z.]+ //; s/\]' / /" | sort | uniq -c
	@echo "passed: $$(grep -cE "^Test [Cc]ase .* passed" build/app-test-repeat.log)  failed: $$(grep -cE "^Test [Cc]ase .* failed" build/app-test-repeat.log)  (of $(N) per test)"

# The mini player UI tests on an iPad simulator (the split layout's floating card):
#   make app-test-ipad [IPAD_SIM="iPad Air 11-inch (M4)"] [SIM_OS=27.2]
# The rest of the suite drives the iPhone tab bar, so app-test stays on SIM.
IPAD_TESTS := SmokeTests/testMiniPlayerStaysOnAPushedCollection SmokeTests/testLastRowClearsTheMiniPlayerCardOnIPad SmokeTests/testMiniPlayerCardStaysClearOfTheSidebarOnIPad SmokeTests/testShowSidebarInANarrowWindowOnIPad SmokeTests/testKidModeAccessibilityAudit SmokeTests/testKidModeStartsFromFamilyAndLeavesOnlyWithTheHold SmokeTests/testKidModeOneFingerHoldDoesNotLeave SmokeTests/testKidModeTwoFingersLeave SmokeTests/testKidModeTwoFingersHeldShortOrBrokenDoNotLeave SmokeTests/testListenerEditorAccessibilityAudit
app-test-ipad: app-generate app-uitestfixture
	xcodebuild test -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(IPAD_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING) $(APP_TEST_FLAGS) $(addprefix -only-testing:MagicWoodsPlayerUITests/,$(IPAD_TESTS))

# Copy built content (`make content-build` output in content/) into the Debug app's DevContent.
app-devcontent:
	@test -f "$(CONTENT_DIR)/catalog.json" || { echo "$(CONTENT_DIR)/catalog.json missing: run 'make content-build' first" >&2; exit 2; }
	rsync -a --delete --exclude README.md --exclude metadata.example.yaml --exclude 'metadata.yaml' "$(CONTENT_DIR)/" App/Resources/DevContent/

# Install and launch the Debug build on a simulator (by UDID, from `xcrun simctl list`).
#   make app-run SIM_ID=<udid> [FRESH=1] [ARGS="-SeedProfiles -SeedHistory -StartScreen home"]
# FRESH=1 uninstalls first (empty family store). DEBUG launch arguments: App/Sources/DebugLaunch.swift.
APP_BUNDLE_ID := com.stormkiln.magicwoodsplayer
APP_PRODUCT := $(APP_DERIVED)/Build/Products/Debug-iphonesimulator/MagicWoodsPlayer.app
app-run:
	@test -n "$(SIM_ID)" || { echo "usage: make app-run SIM_ID=<simulator udid> [FRESH=1] [ARGS=...]" >&2; exit 2; }
	@test -d "$(APP_PRODUCT)" || { echo "$(APP_PRODUCT) missing: run 'make app-build' first" >&2; exit 2; }
	xcrun simctl boot "$(SIM_ID)" 2>/dev/null || true
	$(if $(FRESH),xcrun simctl uninstall "$(SIM_ID)" $(APP_BUNDLE_ID) || true)
	xcrun simctl install "$(SIM_ID)" "$(APP_PRODUCT)"
	xcrun simctl launch --terminate-running-process "$(SIM_ID)" $(APP_BUNDLE_ID) $(ARGS)

# Generate a silent dev library (2 collections, placeholder covers) into DevContent.
# Needs ffmpeg, ImageMagick and uv. See scripts/make-devcontent.sh.
app-devfixture:
	scripts/make-devcontent.sh

app-uitestfixture:
	scripts/make-uitestcontent.sh

# Redraw the app icon (1024x1024, no alpha) with CoreGraphics. Deterministic: rerunning gives the
# same PNG. See scripts/make-app-icon.swift.
APP_ICON := App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png
app-icon:
	swift scripts/make-app-icon.swift $(APP_ICON)

kit-test:
	cd Packages/MWPKit && swift test

# One MWPKit test suite or test: make kit-test-one ONLY=CastResumeStateTests (a regex on the test id)
kit-test-one:
	@test -n "$(ONLY)" || { echo "usage: make kit-test-one ONLY=<Suite>[/<test>]" >&2; exit 2; }
	cd Packages/MWPKit && swift test --filter '$(ONLY)'

kit-lint:
	swift format lint -r --strict Packages/MWPKit

.PHONY: cast-diag-capture cast-diag-capture-raw

# Cast diagnostics from a plugged-in, trusted iPhone (docs/testing/cast.md, "Diagnostics runs"):
#   make cast-diag-capture OUT=$HOME/Desktop/cast-0b-NO.log      only the app's `cast-diag` lines
#   make cast-diag-capture-raw OUT=$HOME/Desktop/cast-0a.log     the whole device syslog (run 0a)
# A leading `~/` in OUT is turned into $HOME (zsh leaves it alone after `OUT=`).
# Start the app from the Home Screen, not from Xcode (a debugger keeps it from being suspended).
# Ctrl-C stops the capture. idevicesyslog (brew install libimobiledevice) overwrites OUT. The
# syslog relay prints neither subsystem nor category, so every diagnostics line starts with
# `cast-diag`, which `-m` keeps (the app's own `cast` lines are in the raw capture).
CAST_DIAG_OUT = $(patsubst ~/%,$(HOME)/%,$(OUT))

cast-diag-capture:
	@test -n "$(OUT)" || { echo "usage: make cast-diag-capture OUT=<file>" >&2; exit 2; }
	@command -v idevicesyslog >/dev/null || { echo "idevicesyslog missing: brew install libimobiledevice" >&2; exit 2; }
	idevicesyslog --no-colors -p MagicWoodsPlayer -m cast-diag -o "$(CAST_DIAG_OUT)"

cast-diag-capture-raw:
	@test -n "$(OUT)" || { echo "usage: make cast-diag-capture-raw OUT=<file>" >&2; exit 2; }
	@command -v idevicesyslog >/dev/null || { echo "idevicesyslog missing: brew install libimobiledevice" >&2; exit 2; }
	idevicesyslog --no-colors -o "$(CAST_DIAG_OUT)"

.PHONY: core-test core-lint core-frozen-guard

# Suites that open a frozen old-release schema (`Pre*Schema.swift` in the test target). Those
# declare their own `@Model` classes with the live models' names (ProfileRecord, ...), so they
# run in a `swift test` process of their own: with both in one process, a live ProfileRecord was
# seen without its `kind` (NSUnknownKeyException, CI run 49038222033). Test targets only: the app
# registers one set of models.
CORE_FROZEN_SCHEMA_SUITES := SwiftDataMigrationTests
CORE_TESTS := Packages/MWPCore/Tests/MWPCoreTests
CORE_FROZEN_RE := $(shell echo '$(CORE_FROZEN_SCHEMA_SUITES)' | tr ' ' '|')

core-test: core-frozen-guard
	cd Packages/MWPCore && swift test --skip '$(CORE_FROZEN_SCHEMA_SUITES)'
	cd Packages/MWPCore && swift test --filter '$(CORE_FROZEN_SCHEMA_SUITES)'

# Keeps the split honest: a `@Model` in a test only belongs in a frozen `Pre*Schema.swift`, and
# those types are only used by the suites run apart (their file is named after the suite).
core-frozen-guard:
	@bad=$$(grep -lE '^[[:space:]]*@Model[[:space:]]' $(CORE_TESTS)/*.swift | grep -v '/Pre[A-Za-z]*Schema\.swift$$'); \
	if [ -n "$$bad" ]; then echo "@Model outside a Pre*Schema.swift test file: $$bad"; exit 1; fi
	@bad=$$(grep -lE 'Pre[A-Za-z]*Schema' $(CORE_TESTS)/*.swift \
	  | grep -vE '/Pre[A-Za-z]*Schema\.swift$$' | grep -vE '/($(CORE_FROZEN_RE))\.swift$$'); \
	if [ -n "$$bad" ]; then echo "Pre*Schema used outside a suite in CORE_FROZEN_SCHEMA_SUITES: $$bad"; exit 1; fi

core-lint:
	swift format lint -r --strict Packages/MWPCore

.PHONY: backend-sync backend-test backend-lint backend-lock

backend-sync:
	cd backend && uv sync --locked

backend-test:
	cd backend && uv run --locked pytest -q

backend-lint:
	cd backend && uv run --locked ruff check . && uv run --locked ruff format --check .

# Re-resolve backend/uv.lock after editing backend/pyproject.toml (talks to PyPI only).
backend-lock:
	cd backend && uv lock

.PHONY: family-create family-pair-code family-families family-devices family-revoke

# The pairing QR embeds the sync API URL. Use MWP_API_URL if set, else read it from Terraform
# state (needs AWS_PROFILE and backend.hcl), else the MWP_API_URL GitHub Actions variable. Lazy:
# only family-create and family-pair-code expand it (it is deliberately not exported globally).
MWP_API_URL ?= $(shell terraform -chdir=infra/envs/prod output -raw api_url 2>/dev/null || $(CONFIG_PULL) get MWP_API_URL)

family-create:
	cd backend && MWP_API_URL="$(MWP_API_URL)" uv run --locked mwp-admin family-create

family-pair-code:
	@test -n "$(FAMILY)" || { echo "usage: make family-pair-code FAMILY=<family-id>" >&2; exit 2; }
	cd backend && MWP_API_URL="$(MWP_API_URL)" uv run --locked mwp-admin pair-code --family "$(FAMILY)"

family-families:
	cd backend && uv run --locked mwp-admin families

family-devices:
	@test -n "$(FAMILY)" || { echo "usage: make family-devices FAMILY=<family-id>" >&2; exit 2; }
	cd backend && uv run --locked mwp-admin devices --family "$(FAMILY)"

family-revoke:
	@test -n "$(FAMILY)" && test -n "$(DEVICE)" || { echo "usage: make family-revoke FAMILY=<family-id> DEVICE=<device-id>" >&2; exit 2; }
	cd backend && uv run --locked mwp-admin revoke --family "$(FAMILY)" --device "$(DEVICE)"

# Per-family audio keys (docs/design/family-invite-and-audio-keys.md). The admin CLI is the only
# writer of the CDN key-value store, so these need AWS_PROFILE (and `make backend-sync`, which
# installs awscrt). Nothing secret is printed. Issue a key: make family-audio-key FAMILY=<id>.
# An interrupted issue: RESUME=1 to finish it, ABORT=1 to undo it (only `=1` counts; never ABORT
# while another issue or RESUME for the family may still be running). SETTLE is the wait, in
# seconds, for the other edges when the family already has devices.
.PHONY: family-audio-key family-audio-status family-audio-reconcile family-audio-retire-previous

SETTLE ?= 60

family-audio-key:
	@test -n "$(FAMILY)" || { echo "usage: make family-audio-key FAMILY=<family-id> [RESUME=1|ABORT=1] [SETTLE=60]" >&2; exit 2; }
	cd backend && uv run --locked mwp-admin audio-key --family "$(FAMILY)" --settle "$(SETTLE)" $(if $(filter 1,$(RESUME)),--resume) $(if $(filter 1,$(ABORT)),--abort)

# Which key each device has, then the reconcile check. Exits non-zero unless every device has its
# family's current key and the KVS matches what families record.
family-audio-status:
	cd backend && uv run --locked mwp-admin audio-status $(if $(FAMILY),--family "$(FAMILY)")

# KVS names that no family records (orphans), ids a family tracks that nothing refers to (stale),
# and ids recorded but absent. DELETE_ORPHANS=1 deletes orphans; CLEAN_STALE=1 deletes the names
# of stale ids and forgets them. Both are refused while any key issue is pending.
family-audio-reconcile:
	cd backend && uv run --locked mwp-admin audio-reconcile $(if $(filter 1,$(DELETE_ORPHANS)),--delete-orphans) $(if $(filter 1,$(CLEAN_STALE)),--clean-stale)

family-audio-retire-previous:
	@test -n "$(FAMILY)" || { echo "usage: make family-audio-retire-previous FAMILY=<family-id>" >&2; exit 2; }
	cd backend && uv run --locked mwp-admin audio-retire-previous --family "$(FAMILY)"

.PHONY: backend-local local-guard family-create-local family-pair-code-local local-dump e2e-local app-test-e2e

# Local backend (moto + API adapter on :8787 + key-checking CDN on :8788). Foreground; Ctrl-C stops.
# CDN_ROOT=<dir> overrides the served directory (default App/Resources/DevContent).
backend-local:
	scripts/backend-local.sh

# Only the fake credentials and the loopback endpoint (see scripts/backend-local.sh); MWP_LOCAL=1
# makes mwp-admin refuse to run unless every AWS endpoint is loopback.
LOCAL_ENV = env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE -u AWS_SESSION_TOKEN \
	-u AWS_ENDPOINT_URL_DYNAMODB -u AWS_ENDPOINT_URL_SSM -u AWS_IGNORE_CONFIGURED_ENDPOINT_URLS \
	AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
	AWS_ENDPOINT_URL=http://127.0.0.1:5005 AWS_ACCESS_KEY_ID=local AWS_SECRET_ACCESS_KEY=local \
	AWS_DEFAULT_REGION=us-east-1 MWP_TABLE=mwp-sync MWP_LOCAL=1

local-guard:
	@curl -fs -o /dev/null http://127.0.0.1:5005/moto-api/ || { echo "local backend is not running: start 'make backend-local' in another terminal" >&2; exit 2; }

family-create-local: local-guard
	cd backend && $(LOCAL_ENV) MWP_API_URL=http://127.0.0.1:8787 uv run --locked mwp-admin family-create $(ARGS)

family-pair-code-local: local-guard
	@test -n "$(FAMILY)" || { echo "usage: make family-pair-code-local FAMILY=<family-id>" >&2; exit 2; }
	cd backend && $(LOCAL_ENV) MWP_API_URL=http://127.0.0.1:8787 uv run --locked mwp-admin pair-code --family "$(FAMILY)" $(ARGS)

# Local issue and status: no KVS and no edge to wait for; the local CDN reads the table.
.PHONY: family-audio-key-local family-audio-status-local

family-audio-key-local: local-guard
	@test -n "$(FAMILY)" || { echo "usage: make family-audio-key-local FAMILY=<family-id> [RESUME=1|ABORT=1]" >&2; exit 2; }
	cd backend && $(LOCAL_ENV) uv run --locked mwp-admin audio-key --family "$(FAMILY)" $(if $(filter 1,$(RESUME)),--resume) $(if $(filter 1,$(ABORT)),--abort)

family-audio-status-local: local-guard
	cd backend && $(LOCAL_ENV) uv run --locked mwp-admin audio-status $(if $(FAMILY),--family "$(FAMILY)")

local-dump: local-guard
	@test -n "$(FAMILY)" || { echo "usage: make local-dump FAMILY=<family-id>" >&2; exit 2; }
	cd backend && $(LOCAL_ENV) uv run --locked mwp-admin dump --family "$(FAMILY)"

# End to end: backend-local + a family + the SyncEndToEndTests UI tests (two devices) + a check of
# the server's state. Needs a booted-or-bootable iOS 27 simulator. See scripts/e2e-local.sh.
e2e-local:
	scripts/e2e-local.sh

# One SyncEndToEndTests method (ONLY=testDevice1PairsPlaysAndSyncs). Env for the tests goes in
# TEST_RUNNER_<NAME> (MWP_E2E=1, MWP_PAIR_LINK=...); e2e-local sets them.
app-test-e2e: app-generate app-uitestfixture
	@test -n "$(ONLY)" || { echo "usage: make app-test-e2e ONLY=<test method>" >&2; exit 2; }
	xcodebuild test -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -destination '$(APP_DEST)' -derivedDataPath $(APP_DERIVED) -onlyUsePackageVersionsFromResolvedFile $(SIM_SIGNING) -only-testing:MagicWoodsPlayerUITests/SyncEndToEndTests/$(ONLY)

.PHONY: content-build content-sync

content-build:
	dir="$$(cd "$(CONTENT_DIR)" && pwd)" && cd backend && uv run --locked python -m mwp.content build "$$dir"

# MWP_BUCKET and MWP_DISTRIBUTION default to env, else the GitHub Actions variables of the same name
# (lazy: only content-sync expands them).
MWP_BUCKET ?= $(call mwp_var,MWP_BUCKET)
MWP_DISTRIBUTION ?= $(call mwp_var,MWP_DISTRIBUTION)

content-sync:
	@test -n "$(MWP_BUCKET)" || { echo "MWP_BUCKET is empty: set it, or authenticate gh so it can read the Actions variable (usage: make content-sync [MWP_BUCKET=<bucket>] [MWP_DISTRIBUTION=<cloudfront-id>])" >&2; exit 2; }
	dir="$$(cd "$(CONTENT_DIR)" && pwd)" && cd backend && MWP_BUCKET="$(MWP_BUCKET)" MWP_DISTRIBUTION="$(MWP_DISTRIBUTION)" uv run --locked python -m mwp.content sync "$$dir"

.PHONY: backend-package infra-fmt infra-validate infra-test infra-lint infra-plan infra-apply infra-guard infra-output infra-plan-cdn-candidate infra-apply-cdn-candidate cdn-function-test cdn-check kvs-writer-check

# Pin the region so every aws/terraform call agrees (override: make AWS_REGION=...).
export AWS_REGION ?= us-east-1
export AWS_DEFAULT_REGION ?= $(AWS_REGION)

LAMBDA_DIR := backend/dist/lambda
# mwp-sync reserves 1 execution and AWS keeps 10 unreserved, so the floor is 11. A quota of
# exactly 11 is ambiguous (unreserved-floor rounding), so require 101 (the first sensible quota
# above the default 10).
MIN_LAMBDA_CONCURRENCY := 101

# Lambda bundle: runtime deps for linux/arm64 (no dev deps) plus the mwp package.
backend-package:
	rm -rf $(LAMBDA_DIR) $(LAMBDA_DIR).zip
	mkdir -p $(LAMBDA_DIR)
	cd backend && uv export --locked --no-dev --no-hashes --no-emit-project --quiet -o dist/requirements.txt
	cd backend && uv pip install --quiet --target dist/lambda --python-platform aarch64-manylinux2014 --python-version 3.13 --only-binary=:all: -r dist/requirements.txt
	cp -R backend/src/mwp $(LAMBDA_DIR)/mwp
	find $(LAMBDA_DIR) -name __pycache__ -type d -prune -exec rm -rf {} +

infra-fmt:
	terraform fmt -recursive infra

# Offline: no AWS credentials or state backend needed.
infra-validate:
	terraform fmt -check -recursive infra
	terraform -chdir=infra/envs/prod init -backend=false -input=false
	terraform -chdir=infra/envs/prod validate

infra-test:
	node --test infra/modules/audio-cdn/*.test.mjs

# Offline: the CDN and KVS check scripts (their tests run in `make backend-test`).
infra-lint:
	uv run --quiet --project backend --locked ruff check --config backend/pyproject.toml scripts/cdn_function_test.py scripts/cdn_check.py scripts/kvs_writer_check.py
	uv run --quiet --project backend --locked ruff format --check --config backend/pyproject.toml scripts/cdn_function_test.py scripts/cdn_check.py scripts/kvs_writer_check.py

infra-guard:
	@test -n "$(AWS_PROFILE)" || { echo "AWS_PROFILE is not set (export AWS_PROFILE=<profile>)" >&2; exit 2; }
	@test -f infra/envs/prod/backend.hcl || { echo "infra/envs/prod/backend.hcl missing: copy backend.hcl.example and fill it in" >&2; exit 2; }
	@limit=$$(aws lambda get-account-settings --region "$(AWS_REGION)" --query AccountLimit.ConcurrentExecutions --output text) || { echo "could not read the Lambda concurrency quota in $(AWS_REGION) (check AWS_PROFILE credentials)" >&2; exit 2; }; \
	case "$$limit" in \
		""|*[!0-9]*) echo "Lambda concurrency quota is not a number ('$$limit'); refusing to continue." >&2; exit 2;; \
	esac; \
	if [ "$$limit" -lt $(MIN_LAMBDA_CONCURRENCY) ]; then \
		echo "Lambda concurrent executions quota in $(AWS_REGION) is $$limit; need >= $(MIN_LAMBDA_CONCURRENCY)." >&2; \
		echo "mwp-sync reserves 1 and AWS keeps 10 unreserved (floor 11), but a quota of exactly 11 is ambiguous, so 101 is required." >&2; \
		echo "Request an increase: Service Quotas > AWS Lambda > Concurrent executions (see infra/README.md)." >&2; \
		exit 2; \
	fi

infra-plan: infra-guard backend-package
	terraform -chdir=infra/envs/prod init -backend-config=backend.hcl -input=false
	terraform -chdir=infra/envs/prod plan

infra-apply: infra-guard backend-package
	terraform -chdir=infra/envs/prod init -backend-config=backend.hcl -input=false
	terraform -chdir=infra/envs/prod apply

# Terraform outputs (api_url, cdn_domain, distribution_id, bucket_name, table_name).
infra-output:
	terraform -chdir=infra/envs/prod output

# The candidate viewer function and its test-only KeyValueStore (dummy fixture values), applied on
# their own, before `make infra-apply`, so function.js is proved at the edge first. Terraform adds
# what these depend on (the two test keys); nothing the distribution uses is in the target list.
CDN_CANDIDATE_TARGETS := -target=module.audio_cdn.aws_cloudfront_key_value_store.test \
	-target=module.audio_cdn.aws_cloudfrontkeyvaluestore_key.test_legacy \
	-target=module.audio_cdn.aws_cloudfrontkeyvaluestore_key.test_family \
	-target=module.audio_cdn.aws_cloudfront_function.candidate

infra-plan-cdn-candidate: infra-guard
	terraform -chdir=infra/envs/prod init -backend-config=backend.hcl -input=false
	terraform -chdir=infra/envs/prod plan $(CDN_CANDIDATE_TARGETS)

infra-apply-cdn-candidate: infra-guard
	terraform -chdir=infra/envs/prod init -backend-config=backend.hcl -input=false
	terraform -chdir=infra/envs/prod apply $(CDN_CANDIDATE_TARGETS)

# TestFunction events against the candidate (needs AWS_PROFILE and the candidate applied). Prints
# pass/fail or a status plus ComputeUtilization per event, never FunctionOutput, FunctionSummary,
# logs or raw errors. Dummy keys only.
cdn-function-test:
	@uv run --quiet --project backend --locked python -I scripts/cdn_function_test.py

# After `make infra-apply`: HEAD catalog.json on the real distribution. The real legacy key (read
# from SSM, never printed) must give 200; both dummy fixture keys and a junk key must give 403.
# Prints the four statuses only.
cdn-check:
	@uv run --quiet --project backend --locked python -I scripts/cdn_check.py

# The real KVS writer (mwp.edgekeys.KvsEdgeKeys) against the TEST store mwp-audio-keys-test only
# (any other store is refused; the live store is never touched): put, list, delete, delete again,
# a stale-ETag put, cleanup. Needs AWS_PROFILE. Prints `ok|FAIL <step>: <outcome>` lines of class
# names, AWS error codes and HTTP statuses only.
kvs-writer-check:
	@uv run --quiet --project backend --locked python -I scripts/kvs_writer_check.py

# Import downloaded season zips (<SRC>/<n> - <Collection>/Season <N> - <Title>.zip) into
# $(CONTENT_DIR) and write metadata.yaml if missing. Example: make content-import SRC="~/Downloads/Magic Woods"
CONTENT_DIR ?= content
content-import:
	@test -n "$(SRC)" || { echo "usage: make content-import SRC=<download folder> [CONTENT_DIR=content]"; exit 2; }
	python3 -I scripts/import-content.py "$(SRC)" "$(CONTENT_DIR)"

.PHONY: content-patreon content-patreon-test

# Descriptions, artwork and missing stories from the patron's Patreon feeds (content/README.md,
# "Patreon import"). A dry run by default: it reads the feeds, caches cover images outside
# $(CONTENT_DIR) and prints the plan. `make content-patreon APPLY=1` writes. FORCE=1 also replaces
# hand-written metadata. PATREON_OVERRIDES and PATREON_CACHE override the default paths.
PATREON_FEEDS ?= ~/.config/hopalopter/patreon-feed.url
content-patreon:
	uv run --quiet --project backend --locked python -I scripts/patreon-import.py "$(CONTENT_DIR)" --feeds "$(PATREON_FEEDS)" $(if $(APPLY),--apply) $(if $(FORCE),--force) $(if $(PATREON_OVERRIDES),--overrides "$(PATREON_OVERRIDES)") $(if $(PATREON_CACHE),--cache-dir "$(PATREON_CACHE)")

# Offline tests of scripts/patreon-import.py (fixture feeds, fake downloads).
content-patreon-test:
	uv run --quiet --project backend --locked pytest -q scripts/tests/test_patreon_import.py

.PHONY: yoto-login content-yoto content-yoto-test

# One Yoto playlist per season (content/README.md, "Yoto cards"). `make yoto-login` once, then a dry
# run by default; `make content-yoto SEASON=<season id>|all APPLY=1` uploads. FORCE=1 also updates
# playlists that are up to date.
yoto-login:
	uv run --quiet --project backend --locked python -I scripts/yoto-sync.py login

content-yoto:
	uv run --quiet --project backend --locked python -I scripts/yoto-sync.py sync "$(CONTENT_DIR)" $(if $(SEASON),--season "$(SEASON)") $(if $(APPLY),--apply) $(if $(FORCE),--force)

# Offline tests of scripts/yoto-sync.py (a fake Yoto API).
content-yoto-test:
	uv run --quiet --project backend --locked pytest -q scripts/tests/test_yoto_sync.py

.PHONY: app-testflight-check app-testflight-preflight app-archive app-testflight-upload app-testflight app-testflight-status testflight-tester testflight-test testflight-lint

# TestFlight (docs/release.md). Team, bundle id and API host come from App/Config/*.xcconfig; the
# archive and upload authenticate with an App Store Connect API key from env ASC_KEY_ID,
# ASC_ISSUER_ID and ASC_KEY_PATH (the .p8 stays outside the repo). The build number must grow
# with every upload: by default it is the commit count, so upload from main (or pass
# BUILD_NUMBER=...). app-testflight-preflight refuses a build number App Store Connect already has.
TESTFLIGHT := scripts/testflight.sh
ARCHIVE_PATH := build/MagicWoodsPlayer.xcarchive
EXPORT_OPTIONS := build/ExportOptions.plist
EXPORT_PATH := build/export
BUILD_NUMBER ?= $(shell git rev-list --count HEAD)
MARKETING_VERSION = $(shell $(TESTFLIGHT) marketing-version)
# Name of the bundle id in the developer portal (letters, digits, spaces).
BUNDLE_NAME ?= Magic Woods Player
ASC_AUTH = $(if $(and $(ASC_KEY_PATH),$(ASC_KEY_ID),$(ASC_ISSUER_ID)),-authenticationKeyPath "$$($(TESTFLIGHT) key-path)" -authenticationKeyID "$(ASC_KEY_ID)" -authenticationKeyIssuerID "$(ASC_ISSUER_ID)",)
# scripts/asc.py runs in the backend's locked environment (it has `cryptography` for ES256).
ASC := uv run --quiet --project backend --locked python scripts/asc.py
# app-testflight-status: BUILD defaults to BUILD_NUMBER, WAIT_MINUTES to 20.
BUILD ?= $(BUILD_NUMBER)
WAIT_MINUTES ?= 20
PENDING_EXIT ?= 2

# Config sanity (after `make config-pull`): team, bundle id, API host, icon, privacy manifest, ASC env, key outside the repo.
app-testflight-check: config-pull
	@BUILD_NUMBER=$(BUILD_NUMBER) $(TESTFLIGHT) check upload

# Refuses unless the tree is clean and HEAD is on origin/main (ALLOW_BRANCH=1 lifts only the main
# requirement, e.g. to rehearse from a branch). Registers the bundle id if missing; stops with
# instructions if the App Store Connect app record is missing; refuses a build number App Store
# Connect already has.
app-testflight-preflight:
	$(ASC) preflight --bundle-id "$$($(TESTFLIGHT) bundle-id)" --name "$(BUNDLE_NAME)" --version "$(MARKETING_VERSION)" --build "$(BUILD_NUMBER)" $(if $(ALLOW_BRANCH),--allow-branch)

# Signed Release archive for devices. Afterwards the archived app must carry the API host, the
# build number and no dev content.
app-archive: config-pull app-generate
	@BUILD_NUMBER=$(BUILD_NUMBER) $(TESTFLIGHT) check archive
	rm -rf $(ARCHIVE_PATH)
	xcodebuild archive -project MagicWoodsPlayer.xcodeproj -scheme MagicWoodsPlayer -configuration Release -destination 'generic/platform=iOS' -derivedDataPath $(APP_DERIVED) -archivePath $(ARCHIVE_PATH) -quiet -allowProvisioningUpdates $(ASC_AUTH) -onlyUsePackageVersionsFromResolvedFile DEVELOPMENT_TEAM=$$($(TESTFLIGHT) team) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER)
	@set -e; app="$(ARCHIVE_PATH)/Products/Applications/MagicWoodsPlayer.app"; \
	test -d "$$app" || { echo "No MagicWoodsPlayer.app in the archive" >&2; exit 1; }; \
	found=$$(find "$$app" -name DevContent -o -name UITestContent); \
	if [ -n "$$found" ]; then echo "Archive bundles dev content: $$found" >&2; exit 1; fi; \
	scripts/check-release-hosts.sh "$$app/Info.plist" || exit 1; \
	scripts/check-plist-keys.sh "$$app/Info.plist" $(VOICE_PLIST_KEYS) || exit 1; \
	scripts/check-entitlements.sh "$$app" com.apple.developer.carplay-audio com.apple.developer.siri || exit 1; \
	v=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$$app/Info.plist"); \
	[ "$$v" = "$(BUILD_NUMBER)" ] || { echo "Archive CFBundleVersion is '$$v', expected $(BUILD_NUMBER)" >&2; exit 1; }
	@echo "Archived $(MARKETING_VERSION) ($(BUILD_NUMBER)) to $(ARCHIVE_PATH)"

# Export + upload the archive (destination upload: xcodebuild sends it to App Store Connect). The
# build number reported is the archive's own CFBundleVersion, not whatever BUILD_NUMBER is now.
app-testflight-upload:
	@test -d $(ARCHIVE_PATH) || { echo "$(ARCHIVE_PATH) missing: run 'make app-archive' first" >&2; exit 2; }
	$(TESTFLIGHT) export-options $(EXPORT_OPTIONS)
	xcodebuild -exportArchive -archivePath $(ARCHIVE_PATH) -exportOptionsPlist $(EXPORT_OPTIONS) -exportPath $(EXPORT_PATH) -allowProvisioningUpdates $(ASC_AUTH)
	@set -e; plist="$(ARCHIVE_PATH)/Products/Applications/MagicWoodsPlayer.app/Info.plist"; \
	v=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$$plist"); \
	m=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$$plist"); \
	echo "Uploaded $$m ($$v). Apple processes it (10-30 min); follow it with:"; \
	echo "  make app-testflight-status BUILD=$$v"

# The steps run in order inside one recipe, so `make -j` cannot run the archive before the checks.
app-testflight:
	$(MAKE) app-testflight-check BUILD_NUMBER=$(BUILD_NUMBER) && $(MAKE) app-testflight-preflight BUILD_NUMBER=$(BUILD_NUMBER) && $(MAKE) app-archive BUILD_NUMBER=$(BUILD_NUMBER) && $(MAKE) app-testflight-upload BUILD_NUMBER=$(BUILD_NUMBER)

# Wait (read-only) for Apple to process a build: exit 0 VALID, 1 FAILED/INVALID, 2 still processing.
app-testflight-status:
	$(ASC) status --bundle-id "$$($(TESTFLIGHT) bundle-id)" --version "$(MARKETING_VERSION)" --build "$(BUILD)" --wait-minutes "$(WAIT_MINUTES)" --pending-exit-code "$(PENDING_EXIT)"

# An internal TestFlight group (every build) and, with EMAIL, one tester for it:
#   make testflight-tester GROUP="Second family" [EMAIL=... FIRST=... LAST=...]
# Run it once to invite them to the team (Customer Support, this app only), and again after they
# accept, to add them to the group. CANCEL=1 EMAIL=... withdraws a pending invitation. Addresses are passed in, never stored; output masks them.
testflight-tester:
	@test -n "$(GROUP)" || { echo 'usage: make testflight-tester GROUP="<name>" [EMAIL=... FIRST=... LAST=...]' >&2; exit 2; }
	@$(ASC) tester --bundle-id "$$($(TESTFLIGHT) bundle-id)" --group "$(GROUP)" $(if $(EMAIL),--email "$(EMAIL)" $(if $(CANCEL),--cancel,--first "$(FIRST)" --last "$(LAST)"),)

# Offline tests of scripts/asc.py (recorded responses, no network) in the backend's environment.
testflight-test:
	uv run --quiet --project backend --locked pytest -q scripts/tests

testflight-lint:
	uv run --quiet --project backend --locked ruff check --config backend/pyproject.toml scripts/asc.py scripts/import-content.py scripts/patreon-import.py scripts/yoto-sync.py scripts/tests
	uv run --quiet --project backend --locked ruff format --check --config backend/pyproject.toml scripts/asc.py scripts/import-content.py scripts/patreon-import.py scripts/yoto-sync.py scripts/tests
