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
