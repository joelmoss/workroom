# Repo-wide dev tasks, namespaced: `app-*` = the macOS app under macapp/ (Xcode-based), `vcs-*` =
# the Rust workspace under vcs/, which builds the `workroom` binary (its contract suite is
# `contract-test`), `docs-*` = the docs site under site/docs/, `actions-*` = the GitHub Actions
# under .github/, `notices*` = the third-party notices under third-party/. Run `make` with no
# target to list them. Each area's targets live in mk/<area>.mk, included below.
# Homebrew's dirs are a fallback for a shell that lacks them, so they go last: the caller's PATH
# order wins, and a version manager's tools (mise's zig, shellcheck) come before any Homebrew copy
# of the same tool.
export PATH := $(PATH):/opt/homebrew/bin:/usr/local/bin
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)

.DEFAULT_GOAL := help

help: ## List available targets
	@grep -hE '^[a-z][a-zA-Z0-9_-]*:.*## ' $(MAKEFILE_LIST) \
	  | awk 'BEGIN{FS=":.*## "}{printf "  \033[36m%-13s\033[0m %s\n", $$1, $$2}'

# Named, not globbed: `help` lists targets in MAKEFILE_LIST order, so this order is the listing's.
include mk/docs.mk mk/actions.mk mk/vcs.mk mk/notices.mk mk/app.mk

# Plain `make` and `make help` list the benchmarks, but CI's build and test targets never
# parse their recipes. That lets a benchmark change skip unrelated jobs.
ifneq ($(filter help app-bench-%,$(or $(MAKECMDGOALS),help)),)
include mk/benchmarks.mk
endif

tools-check: ## Compare this machine's tools with the versions the repo pins (read-only)
	@python3 scripts/ci/tools_check.py

# CI's cheap gates, in the order CI's jobs fail most often, each run even when an earlier one
# fails, then a summary. CI tests the PR merged with master, so a branch behind origin/master is
# called out first: rebase it onto origin/master, or a gate that depends on master (the docs'
# Nightly markers, which compare against the latest stable tag) passes here and fails there. A
# merge commit on the branch fails the run: PRs land by rebase-merge, which GitHub refuses for a
# branch holding one (#832 had to be flattened and force-pushed). vcs-lint-linux needs a
# container runtime (CONTRIBUTING.md). The VM UI tests and the full app-test are not in it, nor is
# app-test-remote (Docker, Apple's `container` and the GUI test host): run that one by hand after a
# daemon, bootstrap, CLI or remote-host change.
PRE_PUSH_GATES := app-test-scripts ci-scripts-test docs-check docs-site-check site-js-test vcs-lint vcs-lint-linux vcs-test \
  notices-check app-lint app-package-test
pre-push: ## Run CI's cheap gates before a push (says when the branch is behind origin/master or a newer libgit2 is out; fails on a merge commit)
	@git fetch origin master --quiet 2>/dev/null || echo "pre-push: couldn't fetch origin/master"
	@behind=$$(git rev-list --count HEAD..origin/master 2>/dev/null || echo 0); \
	if [ "$$behind" -gt 0 ]; then \
	  echo "pre-push: $$behind commit(s) behind origin/master. CI tests the merge: rebase onto origin/master first (git rebase origin/master)."; \
	fi; \
	merges=$$(git rev-list --merges --count origin/master..HEAD 2>/dev/null || echo 0); \
	failed=""; \
	if [ "$$merges" -gt 0 ]; then \
	  echo "pre-push: $$merges merge commit(s) on this branch; a PR here lands by rebase-merge, which refuses them. Rebase instead: git rebase origin/master."; \
	  failed=" merge-commits"; \
	fi; \
	latest=$$(macapp/Scripts/vendor-libgit2.sh --latest 2>/dev/null) \
	  || latest="newer: couldn't check for a newer libgit2 release (no network?)"; \
	printf '%s\n' "$$latest" | sed -n 's/^newer: /pre-push: /p'; \
	for gate in $(PRE_PUSH_GATES); do \
	  echo "== make $$gate"; \
	  $(MAKE) --no-print-directory $$gate || failed="$$failed $$gate"; \
	done; \
	if [ -n "$$failed" ]; then echo "pre-push: FAILED:$$failed"; exit 1; fi; \
	echo "pre-push: every gate passed"

# Every target is a task, not a file, and every one has the `## ` line `help` lists, so the phony
# list is read the same way and a new target can't be left off it.
.PHONY: $(shell sed -nE 's/^([a-z][a-zA-Z0-9_-]*):.*\#\# .*/\1/p' $(MAKEFILE_LIST))

# `make print-VAR` prints VAR as make has it, for the tests that pin a value
# (macapp/Scripts/test-invariants_test.sh, scripts/ci/): they ask make rather than grep the file
# that sets it, so moving the line between files breaks none of them. Not listed by `help`.
print-%:
	@:$(info $($*))
