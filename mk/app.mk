# --- macOS app (macapp/) ---
#
# App recipes run inside macapp/ and need its toolchain on PATH (xcodegen via Homebrew). The
# Xcode build also runs project.yml phases — a non-fatal swift-format lint and embedding the one
# `workroom` binary (macapp/Scripts/build-daemon.sh).

# The Debug product is "Workroom Dev" (distinct bundle id + name) so it runs alongside the
# installed release "Workroom" without conflict — see macapp/project.yml.
APP_PROJECT := WorkroomApp.xcodeproj
APP_NAME    := Workroom Dev
APP_BUNDLE  := DerivedData/Build/Products/Debug/$(APP_NAME).app
APP_XCODEBUILD := xcodebuild -project $(APP_PROJECT) -scheme WorkroomApp -configuration Debug \
  -derivedDataPath DerivedData -clonedSourcePackagesDirPath DerivedData/SourcePackages
APP_UITEST_XCODEBUILD := xcodebuild -project $(APP_PROJECT) -scheme WorkroomAppUITests \
  -configuration Debug -derivedDataPath DerivedData -clonedSourcePackagesDirPath DerivedData/SourcePackages

# Each workroom of this repo builds its own Debug identity, so several can build, test and run the
# dev app at once. Everything a running "Workroom Dev" owns is keyed by its bundle id — preferences,
# its session helper's socket (and so which workroomd it hands off to), its saved session, and what
# LaunchServices and XCUITest treat as "that app is already running" — so two workrooms building one
# id shared all of it. A workroom (a linked git worktree) gets
# `com.developwithstyle.workroom.dev.wr-<name>-<hash>`; the project's own checkout keeps the plain
# id, so its preferences, TCC grants and sessions are unchanged. Computed once, from
# macapp/Scripts/dev-identity.sh; `make … APP_DEV_ID_SUFFIX=` forces the plain id. Xcode-driven
# builds (⌘R/⌘U) don't go through here and always build the plain id. `make app-identity` prints it.
# See docs/designs/parallel-workroom-testing.md.
ifeq ($(origin APP_DEV_ID_SUFFIX),undefined)
APP_DEV_ID_SUFFIX := $(shell sh macapp/Scripts/dev-identity.sh 2>/dev/null)
endif
# Appended to every xcodebuild that BUILDS the app; project.yml appends it to the Debug bundle id.
APP_ID_FLAGS := WORKROOM_DEV_ID_SUFFIX=$(APP_DEV_ID_SUFFIX)

# $(call gui_lock,shared|exclusive,<what>) prefixes a command so it runs holding this Mac's GUI
# session (macapp/Scripts/gui-lock.py). Workrooms no longer share an app identity, but they still
# share the screen: XCUITest drives the real pointer and keyboard, and a hosted unit run boots the
# app, window and all. So XCUITest takes it exclusively and unit runs share it — any number of
# workrooms' unit runs at once, UI-test runs one at a time with nothing else on screen, and a run
# that has to wait says who it is waiting for. Only test EXECUTION is locked; builds never wait.
# `WR_GUI_LOCK=off` skips it (a run inside a VM, or when you know the screen is free).
gui_lock = $(if $(filter off 0 no false,$(WR_GUI_LOCK)),,python3 "$(CURDIR)/macapp/Scripts/gui-lock.py" $(1) --label "$(2) $(CURDIR)" --)

# The targets that build, test or delete this checkout's macapp/DerivedData run one at a time per
# checkout: two at once corrupt it, and the second run's codesign failure ("different Team IDs",
# "bundle format unrecognized") reads as a code bug. Their recipe lines run through
# macapp/Scripts/checkout-lock-shell, which holds this checkout's lock (gui-lock.py checkout) and
# says who it is waiting for. Other workrooms never wait on it, and a make a locked line starts in
# this checkout doesn't wait on its parent. Targets that only call `$(MAKE) app-test` (red-proof,
# the benchmarks) are left off, since the inner run takes the lock.
CHECKOUT_LOCKED_TARGETS := app-build app-run app-test app-uitest app-uitest-vm app-generate \
  app-lsp app-clean
$(CHECKOUT_LOCKED_TARGETS): SHELL := $(CURDIR)/macapp/Scripts/checkout-lock-shell
$(CHECKOUT_LOCKED_TARGETS): export WR_CHECKOUT_LOCK_LABEL = $@

# Extra xcodebuild build-setting overrides, appended to app-build/app-test. Empty locally so
# ⌘R-style automatic signing is used; CI sets this to ad-hoc / no-team signing because hosted
# runners have no signing cert or DEVELOPMENT_TEAM (e.g.
# `make app-test APP_SIGN_FLAGS="CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM="`).
APP_SIGN_FLAGS ?=

# Extra xcodebuild options for app-test. Parallel execution by default: the suite is dominated by a
# few slow integration classes (Markdown WebView renders, real git repos), so spreading classes
# across worker processes cuts the run ~40% (48s -> ~29s). Each worker gets its own host-app process
# but they share one UserDefaults domain, so a test mutating a `Defaults` key another class reads
# would race — override with `make app-test APP_TEST_FLAGS=` to bisect a suspected parallel-only
# failure. Test dirs are already UUID-scoped under NSTemporaryDirectory, so those don't collide.
# This and APP_UITEST_FLAGS reach only the TEST step (`test-without-building`); an option that
# changes what gets built, such as `-enableCodeCoverage YES`, has to reach the build step too, and
# APP_SIGN_FLAGS is what reaches it.
#
# One worker per core: left to itself xcodebuild started 7 on a 10-core Mac, and the run's wall
# time is the heaviest worker's share of the classes plus the fixed launch cost, not the longest
# class. With 10 workers (and APP_TEST_DIAGNOSTICS below) the test phase went 83s -> 42s, measured
# 2026-10-18 on 3365 tests. `hw.ncpu` so a smaller CI runner is not oversubscribed.
APP_TEST_FLAGS ?= -parallel-testing-enabled YES -parallel-testing-worker-count $(shell sysctl -n hw.ncpu)
# Native menu tracking needs foreground focus; normal unit tests continue to share the GUI (their
# host can't activate: `AppEnvironment.prohibitsActivation`).
APP_TEST_GUI_MODE ?= shared
# A unit test that hangs fails after 5 minutes, naming itself, rather than holding the run (and CI's
# `app` job) until something kills it, with no clue which test it was. Apart from APP_TEST_FLAGS so a
# serial `APP_TEST_FLAGS=` run keeps it.
APP_TEST_TIMEOUTS ?= -test-timeouts-enabled YES -default-test-execution-time-allowance 300
# After the last test, testmanagerd spends ~10.5s (measured) collecting a system log archive into
# the result bundle (256 MB unpacked for a 26-test run), whatever the outcome; the test host itself
# exits within 20ms. The unit tests are diagnosed from the bundle's own records, so skip it.
APP_TEST_DIAGNOSTICS ?= -collect-test-diagnostics never
# A unit test that fails is run once more, and passes the run if the retry passes: a few timing
# tests (TitleLayoutBenchmarkTests, CreationFlowTests) fail now and then under the full parallel
# load and pass alone, and each one used to cost a rerun of the suite to rule out a real failure.
# A real failure fails both runs. The summary names every test that passed only on its retry as
# `FLAKY`, so a flake stays visible (Scripts/test-summary.sh). `APP_TEST_RETRY=` turns it off.
APP_TEST_RETRY ?= -retry-tests-on-failure -test-iterations 2

# Extra xcodebuild options for app-uitest. Skips the 3 most expensive/flaky cases by default (each
# does a real quit+relaunch or a hard timing budget): a routine `make app-uitest` was paying ~4-5
# min for tests that are only load-bearing right before a release. CI runs only the nightly UI-test
# workflow (nightly-uitests.yml), on this same selection unless dispatched with another.
# The isolation guard the REST of this suite depends on (no session read or write without a seeded
# path) has its decision logic pinned by unit tests, in `SessionStoreTests` (`forEnvironment`); the
# launch wiring that feeds it is covered only by the skipped `SessionRestoreUITests`. Run the full suite
# (pre-release, or after touching any of these) with `make app-uitest APP_UITEST_FLAGS=`.
# EngineBumpSmokeUITests (about 11 minutes, stress loops) is skipped too: it compares the app before
# and after a libghostty bump (QA-libghostty.md §N), so it runs on a bump, not every night.
APP_UITEST_FLAGS ?= -skip-testing:WorkroomAppUITests/SessionRestoreUITests -skip-testing:WorkroomAppUITests/HistoryStressUITests/testLargeHistoryStaysInteractive -skip-testing:WorkroomAppUITests/WindowDragUITests/testDraggingWorkroomTabReordersTwoChips -skip-testing:WorkroomAppUITests/EngineBumpSmokeUITests

# Stops every running copy of THIS build's identity first (Scripts/stop-dev-app.sh), and its
# persisted session helpers, whose panes come back empty. By bundle id, never by process name: every
# workroom's dev app, unit-test host and XCUITest app is called "Workroom Dev", and the
# `pkill -x "Workroom Dev"` this used to be killed all of them. Stop and relaunch both wait out a
# UI-test run in progress anywhere on this Mac, which a new window taking focus would otherwise
# break — together, so the wait never leaves the app down, and giving up on it leaves it running.
#
# app-run and app-test first sweep up deleted workrooms' dev daemons and socket dirs (app-orphans),
# quietly: it prints only what it stopped or removed, and never fails the run.
app-run: app-build ## Build (Debug) and launch this checkout's dev app, replacing any running copy of it
	sh macapp/Scripts/sweep-dev-orphans.sh --quiet
	cd macapp && $(call gui_lock,shared,app-run) \
	  sh -c 'sh Scripts/stop-dev-app.sh "$$1" && echo "Launching $$1" && open "$$1"' app-run \
	  "$(APP_BUNDLE)"

app-sidebar-gallery: app-build ## Launch the dev app on a throwaway fixture whose sidebar shows every kind of row in every state
	cd macapp && $(call gui_lock,shared,app-run) \
	  sh -c 'sh Scripts/stop-dev-app.sh "$$1" && echo "Launching $$1 (sidebar gallery)" && open "$$1" --args \
	    -WorkroomUITestFixture 1 -WorkroomUITestSidebarGallery 1 \
	    -WorkroomUITestIsolatePreferences 1 -ApplePersistenceIgnoreState YES' app-sidebar-gallery \
	  "$(APP_BUNDLE)"

app-run-exedev-fresh: app-build ## Launch the dev app as a user exe.dev has never seen (rm -rf ~/.workroom-exedev-fresh to start over)
	cd macapp && $(call gui_lock,shared,app-run) \
	  sh Scripts/exedev-fresh-user.sh "$(APP_BUNDLE)"

app-run-boxd-fresh: app-build ## Launch the dev app as a user boxd has never seen (rm -rf ~/.workroom-boxd-fresh to start over)
	cd macapp && $(call gui_lock,shared,app-run) \
	  sh Scripts/boxd-fresh-user.sh "$(APP_BUNDLE)"

# A deleted workroom's dev build leaves its `workroomd serve` (and its shells) running, and its
# /tmp/workroom-<uid>-<dev id> socket dir behind. This stops the daemons whose Workroom Dev.app is
# gone and removes the dev socket dirs nothing serves; never a live bundle's daemon, nor a release
# or Nightly one (macapp/Scripts/sweep-dev-orphans.sh).
app-orphans: ## Stop deleted workrooms' dev daemons and remove their unserved /tmp socket dirs
	sh macapp/Scripts/sweep-dev-orphans.sh

app-build: ## Build the app (Debug)
	cd macapp && xcodegen generate && $(APP_XCODEBUILD) build $(APP_SIGN_FLAGS) $(APP_ID_FLAGS)

# $(call test_summary,<scheme>) runs after a test step and prints that run's counts and failures from
# its .xcresult (Scripts/test-summary.sh), keeping the test step's exit status. The stamp, touched
# just before the step, keeps a previous run's bundle from being reported as this one's.
test_summary = status=$$?; sh Scripts/test-summary.sh DerivedData/Logs/Test $(1) DerivedData/.$(1).test-stamp; exit $$status

# Built, then run in two steps, so only the run holds the GUI session: a build never waits on
# another workroom's tests, and never makes another workroom's tests wait on it.
#
# `CI` reaches the tests as TEST_RUNNER_CI, as xcodebuild hands a test only that prefix: in CI the
# swap's hand-off test (DaemonHandOffTests) fails without TEST_RUNNER_WR_FORMER_DAEMON rather than
# testing the easy case.
app-test: ## Run the app's unit tests (other workrooms' unit runs can overlap)
	sh macapp/Scripts/sweep-dev-orphans.sh --quiet
	cd macapp && xcodegen generate && \
	  $(APP_XCODEBUILD) -destination 'platform=macOS' build-for-testing $(APP_SIGN_FLAGS) $(APP_ID_FLAGS) && \
	  touch DerivedData/.WorkroomApp.test-stamp && { \
	  TEST_RUNNER_CI="$${CI-}" $(call gui_lock,$(APP_TEST_GUI_MODE),app-test) \
	  $(APP_XCODEBUILD) -destination 'platform=macOS' $(APP_TEST_FLAGS) $(APP_TEST_TIMEOUTS) \
	    $(APP_TEST_DIAGNOSTICS) $(APP_TEST_RETRY) test-without-building; \
	  $(call test_summary,WorkroomApp); }

# Proves a unit test covers a line (macapp/Scripts/red-proof.sh): breaks FILE by replacing PATTERN,
# the exact text, which must occur once, with REPLACE (default: nothing), runs TEST through
# app-test, and restores FILE however the run ends. RED only counts when test-summary.sh reports
# failed tests, so a build error reads INCONCLUSIVE. The variables come from the command line, which
# make exports, so the recipe passes them through the shell and their quotes survive.
red-proof: ## Prove a unit test goes red without a line: FILE= PATTERN= [REPLACE=] TEST=<Class>[/<method>]
	@test -n "$${FILE-}" && test -n "$${PATTERN-}" && test -n "$${TEST-}" || { \
	  echo 'usage: make red-proof FILE=<path> PATTERN=<exact text> [REPLACE=<text>] TEST=<Class>[/<method>]' >&2; \
	  exit 2; }
	@bash macapp/Scripts/red-proof.sh "$$FILE" "$$PATTERN" "$${REPLACE-}" '^Tests: Failed' -- \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/$$TEST"

# Times the Markdown preview end to end on the real MarkdownWebView (MarkdownPreviewBenchmarkTests):
# fresh opens, re-renders, mermaid, a theme switch and WebContent memory. Serial, and it puts a
# window on screen while it runs, since WebKit paints nothing it isn't displaying. Prints a table and
# writes JSON to BENCH_OUT, by default a timestamped file in macapp/DerivedData/Benchmarks.
app-bench-markdown: ## Benchmark the Markdown preview (shows a window while it runs) [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/MarkdownPreviewBenchmarkTests"

app-bench-file-editor: ## Benchmark editing, backups, Find, syntax, inactive tabs, transfers and full vs delta saves
	TEST_RUNNER_WORKROOM_BENCH=1 $(MAKE) app-test APP_TEST_FLAGS="-parallel-testing-enabled NO \
	  -only-testing:WorkroomAppTests/FileEditorBenchmarkTests \
	  -only-testing:WorkroomAppTests/FileEditorMemoryBenchmarkTests \
	  -only-testing:WorkroomAppTests/FileEditorSyntaxBenchmarkTests \
	  -only-testing:WorkroomAppTests/FileEditorDeltaBenchmarkTests \
	  -only-testing:WorkroomAppTests/FileEditorTransferBenchmarkTests"

# FileTabPaintBenchmarkTests mounts the editor in the Debug app test host. The first-paint
# report (including document preparation) goes to BENCH_OUT, by default a timestamped file in
# macapp/DerivedData/Benchmarks. The other operations print their own timings.
app-bench-file-tab: ## Benchmark file tab paint, switching, typing, syntax, save and reload [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/FileTabPaintBenchmarkTests -only-testing:WorkroomAppTests/FileDocumentsIntegrationTests/testLargeFileSaveAndReloadBenchmark -only-testing:WorkroomAppTests/FileDocumentsIntegrationTests/testMarkdownSaveAndReloadParseBenchmark"

# Holds the text engine to its budgets (ADR 0087; the spike's THRESHOLDS.md): typing, recolour,
# jumps and scrolling on 1 MB and 8 MB files, ASCII and not, wrap on and off. Fails on a miss. A
# release build, since the budgets were measured in one; run it on an idle Mac, as other work on
# the machine shows up in the numbers. Puts a borderless window far off screen while it runs.
# About a minute. TEXT_ENGINE_FIXTURE=swift_8mb (or swift_1mb, nonascii_1mb, nonascii_8mb) runs
# one fixture, to profile it. The fixtures are the repo's Swift sources at a pinned commit, read
# with git, so every build is measured on the same text.
app-bench-text-engine: ## Hold the text engine to its performance budgets (release; needs an idle Mac)
	TEXT_ENGINE_PERF=1 swift test -c release -Xswiftc -enable-testing \
	  --package-path macapp/Packages/TextEngine \
	  --filter TextEnginePerformanceTests

# Times the real sidebar List with five workrooms per project and 500 notifications (Debug).
app-bench-sidebar: ## Benchmark sidebar scaling (8/16/32/64 projects) [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/SidebarBenchmarkTests/testSidebarScaling"

app-bench-menu: ## Benchmark real main-menu rebuilds (macOS 26+) [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/MenuRebuildBenchmarkTests"


app-bench-feedback: ## Benchmark sound and initial backend probe caller time (plays audio) [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/FeedbackBenchmarkTests"

app-bench-usage: ## Benchmark usage poll placement around a window display [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/UsagePollingBenchmarkTests"

app-bench-restore: ## Benchmark restored hidden panes and first mount [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/SessionRestoreBenchmarkTests"

app-bench-startup-reads: ## Measure owned Claude settings and saved-session reads [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/StartupReadBenchmarkTests"

app-bench-memory: ## Measure three owned terminal renderers visible, hidden and released [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/TerminalMemoryBenchmarkTests"

app-bench-sentry: app-build ## Compare optimized local Sentry SDK arms [BENCH_OUT=new-directory]
	python3 macapp/Scripts/gui-lock.py exclusive --label 'Sentry SDK benchmark' -- \
	  python3 macapp/Benchmarks/Sentry/run.py --verify-chunk \
	  --out "$(or $(BENCH_OUT),$(CURDIR)/macapp/DerivedData/sentry-benchmark-$(shell date +%s))"

app-bench-title: ## Benchmark title layout at 10 updates/s [BENCH_SECONDS=60] [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  TEST_RUNNER_WORKROOM_BENCH_SECONDS="$(BENCH_SECONDS)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/TitleLayoutBenchmarkTests"

app-bench-output-flood: ## Profile a live terminal running yes (owns its child) [BENCH_SECONDS=60] [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  TEST_RUNNER_WORKROOM_BENCH_SECONDS="$(BENCH_SECONDS)" \
	  $(MAKE) app-test APP_TEST_GUI_MODE=exclusive APP_TEST_FLAGS="-only-testing:WorkroomAppTests/OutputFloodBenchmarkTests"

app-bench-status: ## Count status subprocesses at launch, focus and selection [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/StatusSweepBenchmarkTests"

# Times the diff viewer's per-line coloured strings (DiffHighlightBenchmarkTests) on a 2000-line
# new-file diff over a generated Swift source, in the app test host (a Debug build).
app-bench-diff-highlight: ## Benchmark the diff viewer's highlight mapping (app test host) [BENCH_OUT=file.json]
	TEST_RUNNER_WORKROOM_BENCH=1 TEST_RUNNER_WORKROOM_BENCH_OUT="$(BENCH_OUT)" \
	  $(MAKE) app-test APP_TEST_FLAGS="-only-testing:WorkroomAppTests/DiffHighlightBenchmarkTests"

# Times SyntaxHighlighter.spans (SyntaxHighlightingBenchmarkTests) in a release build of the
# package: generated Swift at 70 KB and the 2 MB cap, and Python, whose query is predicate-heavy.
# Prints a table and writes JSON to BENCH_OUT, by default a timestamped file in
# macapp/DerivedData/Benchmarks.
app-bench-highlighting: ## Benchmark syntax highlighting (release build of the package) [BENCH_OUT=file.json]
	WORKROOM_BENCH=1 WORKROOM_BENCH_OUT="$(BENCH_OUT)" swift test -c release \
	  --package-path macapp/Packages/SyntaxHighlighting --filter SyntaxHighlightingBenchmarkTests

# Each local package's tests (macapp/Packages), with plain `swift test`: no app host, so no GUI lock.
# CI, nightly and release run it beside `make app-test`. Each package resolves first, up to three
# times: SyntaxHighlighting clones 10 grammars, and a github.com blip would otherwise fail a release
# gate. SwiftPM's build service cannot write under Claude Code's command sandbox, so run it with
# the sandbox off there.
# The packages test concurrently: `swift test` spends 7-15s per package on SPM's own startup and
# build check against <1s of tests in most of them, which serially added up to ~90s. Each package's
# output goes to a log printed when it ends, so the runs don't interleave.
#
# The two packages whose tests take long run them in parallel, each with half the cores: serially
# HostDrivers' took 51.5s and WorkroomGit's 30s, which bounded the whole target at 55s, against
# 12.5s with `--parallel` (measured 2026-11-28, 18 cores). Only those two: `--parallel` in every
# package started 13 packages x one worker per core at once, and on CI's macOS runner that load
# timed out WorkroomSystem's `git init`s (10s) in two tests that pass serially (PR #842).
APP_PACKAGE_PARALLEL := HostDrivers WorkroomGit
APP_PACKAGE_WORKERS := $(shell n=$$(sysctl -n hw.ncpu 2>/dev/null || echo 2); echo $$(( n > 3 ? n / 2 : 2 )))
app-package-test: ## Run the local Swift packages' tests (swift test, no app host or GUI lock)
	@logs="$$(mktemp -d "$${TMPDIR:-/tmp}/app-package-test.XXXXXX")"; pids=; \
	for pkg in macapp/Packages/*/; do \
	  { attempt=1; \
	    until swift package resolve --package-path "$$pkg"; do \
	      if [ "$$attempt" -ge 3 ]; then echo "SPM resolve of $$pkg failed 3 times" >&2; exit 1; fi; \
	      echo "SPM resolve of $$pkg failed; retrying in 15s" >&2; attempt=$$((attempt + 1)); sleep 15; \
	    done; \
	    case " $(APP_PACKAGE_PARALLEL) " in \
	      *" $$(basename "$$pkg") "*) par="--parallel --num-workers $(APP_PACKAGE_WORKERS)" ;; \
	      *) par= ;; \
	    esac; \
	    echo "swift test $$par --package-path $$pkg"; swift test $$par --package-path "$$pkg"; \
	  } > "$$logs/$$(basename "$$pkg")" 2>&1 & pids="$$pids $$!"; \
	done; \
	rc=0; set -- $$pids; for pkg in macapp/Packages/*/; do \
	  wait "$$1" || rc=1; shift; cat "$$logs/$$(basename "$$pkg")"; \
	done; rm -rf "$$logs"; exit $$rc

app-uitest: ## Run the app's UI tests (XCUITest — needs the GUI session; queues behind other runs)
	cd macapp && xcodegen generate && \
	  $(APP_UITEST_XCODEBUILD) -destination 'platform=macOS' build-for-testing $(APP_SIGN_FLAGS) $(APP_ID_FLAGS) && \
	  touch DerivedData/.WorkroomAppUITests.test-stamp && { \
	  $(call gui_lock,exclusive,app-uitest) \
	  $(APP_UITEST_XCODEBUILD) -destination 'platform=macOS' $(APP_UITEST_FLAGS) test-without-building; \
	  $(call test_summary,WorkroomAppUITests); }

# The same build and test selection as app-uitest, but the tests run in Tart macOS guests cloned
# from wr-uitest-base (macapp/Scripts/uitest-vm.sh), so they leave this Mac's screen, pointer and
# keyboard alone and take no GUI lock. A Mac runs at most two macOS guests, so each guest holds one
# of VM_SLOTS slots (gui-lock.py vm-slot), shared by every checkout; the lock fails closed and
# ignores WR_GUI_LOCK=off. VM_SHARDS=2 splits one run's classes across two guests at once.
# Prerequisites and measurements: "UI tests off the host screen" in
# docs/designs/parallel-workroom-testing.md.
VM_SHARDS ?= 1
VM_SLOTS ?= 2
app-uitest-vm: ## Run the UI tests in Tart macOS guests, off this Mac's screen, two at a time [VM_SHARDS=2]
	cd macapp && xcodegen generate && \
	  $(APP_UITEST_XCODEBUILD) -destination 'platform=macOS' build-for-testing $(APP_SIGN_FLAGS) $(APP_ID_FLAGS) && \
	  VM_SHARDS="$(VM_SHARDS)" VM_SLOTS="$(VM_SLOTS)" \
	  bash Scripts/uitest-vm.sh DerivedData/Build/Products $(APP_UITEST_FLAGS)

app-identity: ## Print the bundle id this checkout's Debug build gets (one per workroom)
	@echo "com.developwithstyle.workroom.dev$(APP_DEV_ID_SUFFIX)"

# Where `make app-capture` writes; pass CAPTURE=<path> for another (an agent: its scratchpad).
CAPTURE ?= macapp/DerivedData/app-capture.png

# The dev app as it really looks on screen, translucency included, which a window capture and the
# VM's screenshots don't show (macapp/Scripts/capture-dev-app.sh). It brings this checkout's running
# dev app forward for about a second and takes the front back after, so ask before running it. It
# holds the GUI session exclusively from activation to giving the front back, as `app-uitest` does:
# taking the front mid-run would steal another workroom's UI test's keystrokes.
app-capture: ## Capture this checkout's running dev app as it looks on screen, translucency included (CAPTURE=path)
	$(call gui_lock,exclusive,app-capture) \
	  sh macapp/Scripts/capture-dev-app.sh "com.developwithstyle.workroom.dev$(APP_DEV_ID_SUFFIX)" "$(CAPTURE)"

app-test-supervisor: ## Run the run-command supervisor PTY integration test (real shell + fake server)
	python3 macapp/Tests/run-supervisor/test_supervisor.py
	python3 vcs/scripts/test-parked-supervisor.py

# The opt-in remote-host and container suites, which skip without their fixture or runtime and so
# pass a plain app-test untested (macapp/Scripts/remote-tests.sh): the ssh fixture's Rust and app
# tests, the container classes on Docker and Apple's `container`, and HostDrivers' live test, against
# a Linux workroom built for this Mac's arch (or WR_LINUX_DAEMON=). Fails when a suite ran no test or
# skipped all of them, or when a runtime it needs is down. Not in PRE_PUSH_GATES: it needs Docker,
# `container` and the GUI test host. Not checkout-locked: the app-test runs it starts take the lock.
app-test-remote: ## Run the opt-in remote-host and container suites; fails on one that skipped [REMOTE_SUITES= WR_LINUX_DAEMON=]
	bash macapp/Scripts/remote-tests.sh

app-test-preflight: ## Check Makefile/workflow invariants and benchmark failure safety without building the app
	sh macapp/Scripts/test-invariants_test.sh
	python3 macapp/Scripts/benchmark-safety_test.py

# Every macapp/Scripts/*_test.sh, found rather than listed, so a new script test cannot be left out.
# test-invariants_test.sh is app-test-preflight's, which runs first as the prerequisite.
# APP_SCRIPT_TESTS_SKIP names tests a caller already runs elsewhere: CI's app-scripts job skips
# daemon-name_test.sh, which ci-actions.yml runs on every change, and build-daemon_test.sh and
# cli-archives_test.sh, which ci-app.yml's build-daemon and cli-archives jobs run.
APP_SCRIPT_TESTS_SKIP ?=
APP_SCRIPT_TESTS := $(sort $(filter-out macapp/Scripts/test-invariants_test.sh $(APP_SCRIPT_TESTS_SKIP),$(wildcard macapp/Scripts/*_test.sh)))

app-test-scripts: app-test-preflight ## Run every macapp/Scripts/*_test.sh, then gui-lock_test.py, vendor-ghostty-themes_test.py, check-main-actor-fs_test.py and check-test-windows_test.py (after app-test-preflight)
	@for script in $(APP_SCRIPT_TESTS); do echo "sh $$script"; sh "$$script" || exit $$?; done
	python3 macapp/Scripts/gui-lock_test.py
	python3 macapp/Scripts/vendor-ghostty-themes_test.py
	python3 macapp/Scripts/check-main-actor-fs_test.py
	python3 macapp/Scripts/check-test-windows_test.py

app-scripts-lint: ## Lint macapp/Scripts/*.sh with shellcheck (needs shellcheck on PATH)
	shellcheck -x -P SCRIPTDIR macapp/Scripts/*.sh

app-generate: ## Force-regenerate the (gitignored) .xcodeproj from project.yml
	cd macapp && xcodegen generate

# SourceKit-LSP reads compile flags through xcode-build-server, which parses the build logs under
# --build_root. The make builds put them in macapp/DerivedData (-derivedDataPath), not Xcode's
# default, so the root is named here. Without it the editor's Swift diagnostics report every package
# import as "No such module" and every sibling-file type as missing. The logs only exist after a
# build, so a fresh checkout or worktree must `make app-build` first or the config carries no flags.
# buildServer.json holds absolute paths and is gitignored: run this once per checkout.
app-lsp: ## Write buildServer.json so SourceKit-LSP resolves the app's packages (after app-build; brew install xcode-build-server)
	@command -v xcode-build-server >/dev/null || { \
	  echo 'xcode-build-server not found: brew install xcode-build-server' >&2; exit 1; }
	@ls macapp/DerivedData/Logs/Build/*.xcactivitylog >/dev/null 2>&1 || { \
	  echo 'no build logs under macapp/DerivedData: run make app-build in this checkout first, then make app-lsp' >&2; exit 1; }
	cd macapp && xcodegen generate
	xcode-build-server config -project macapp/WorkroomApp.xcodeproj -scheme WorkroomApp \
	  --build_root "$(CURDIR)/macapp/DerivedData"

# The Swift that app-format and app-lint cover, relative to macapp/. Each package's manifest, Sources
# and Tests, never its .build: that holds its dependencies' checkouts.
APP_SWIFT_PATHS := WorkroomApp WorkroomAppTests WorkroomAppUITests WorkroomSession Benchmarks $(patsubst macapp/%,%,$(wildcard macapp/Packages/*/Package.swift \
  macapp/Packages/*/Sources macapp/Packages/*/Tests))

app-format: ## Format Swift sources in place (swift-format)
	cd macapp && xcrun swift-format format --in-place --parallel --recursive $(APP_SWIFT_PATHS)

# check-main-actor-fs.py: no synchronous file-system call in the git, inspector and terminal code outside a
# bounded off-main read or its allowlist (docs/macapp-perf-facts.md). swift-format has no custom rules.
app-lint: ## Lint Swift with swift-format (--strict), then check-main-actor-fs.py and check-test-windows.py
	cd macapp && xcrun swift-format lint --strict --parallel --recursive $(APP_SWIFT_PATHS)
	python3 macapp/Scripts/check-main-actor-fs.py
	python3 macapp/Scripts/check-test-windows.py

# A recipe, not prerequisites, so `make -j` can't lint while the format is still rewriting files.
app-check: ## Format Swift in place, then lint it strictly (app-format + app-lint)
	$(MAKE) app-format
	$(MAKE) app-lint

# `app-test-scripts` gates the release because it is the cheap half that catches an ARTIFACT bug
# (the bundled binary's layout, arch and stamp) and needs no keychain and no Xcode build.
#
# `app-test` is deliberately NOT a prerequisite here. It builds Debug, and Debug pins
# `CODE_SIGN_STYLE: Automatic` + `CODE_SIGN_IDENTITY: "Apple Development"` (project.yml). The
# release and nightly runners import a Developer ID certificate ONLY, and pass no APP_SIGN_FLAGS —
# so making it a prerequisite fails provisioning on a fresh runner before anything is archived.
# The xcodebuild suite runs as an explicit gate step in release.yml / nightly.yml instead, with the
# same ad-hoc overrides ci-app.yml uses.
app-release: app-test-scripts ## Build, notarize, staple + package a DMG installer (macapp/Scripts/release.sh)
	cd macapp && Scripts/release.sh

app-icon: ## Regenerate release, dev + nightly AppIcon PNGs (macapp/Scripts/make-icon.swift)
	cd macapp && swift Scripts/make-icon.swift

app-tool-logos: ## Fetch/refresh curated tool-logo assets (macapp/Scripts/fetch-tool-logos.sh)
	cd macapp && Scripts/fetch-tool-logos.sh

app-clean: ## Remove the app's DerivedData + .xcodeproj
	cd macapp && rm -rf DerivedData $(APP_PROJECT)
