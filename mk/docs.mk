# --- Docs site (site/docs/; the format contract is site/README.md) ---

# Rust, on CI's pinned toolchain: the docs checks and the site's generator (vcs/crates/wr-site).
SITE_CARGO = cargo_bin="$$(rustup which --toolchain $(VCS_RUST) cargo)" || { echo "the site needs Rust $(VCS_RUST): rustup toolchain install $(VCS_RUST)" >&2; exit 1; }; \
	export PATH="$$(dirname "$$cargo_bin"):$$PATH"; \
	cargo

# Both are Rust tests, which cargo test also runs in CI's rust job: the CLI pages come from the
# workroom binary's commands (vcs/crates/workroomd/src/commands/docs.rs), and the site's format and
# Nightly markers are checked by the site's generator (vcs/crates/wr-site/tests/contract.rs). The
# Nightly check compares with the latest stable tag, so here a checkout without it fails rather
# than skipping.
DOCS_CARGO = $(SITE_CARGO) test --manifest-path vcs/Cargo.toml -p workroom
SITE_TEST_FLAGS ?= --test contract

docs-check: ## Check site/docs/ (nav, front matter, links, anchors, Nightly markers) and that the generated pages are current
	@$(DOCS_CARGO) --lib commands::docs::
	@export WORKROOM_DOCS_NIGHTLY_CHECK=1; $(SITE_CARGO) test --manifest-path vcs/Cargo.toml -p wr-site $(SITE_TEST_FLAGS)

# CI's docs-site check (scripts/ci/docs_site_check.py) on this branch: what it changes since its
# merge-base with origin/master, committed or not. NO_DOCS=1 stands in for the PR's 'no-docs' label,
# for purely cosmetic changes or internal refactors.
docs-site-check: ## Fail when the branch changes a user-facing settings/defaults/shortcuts file without site/docs/ (NO_DOCS=1 waives)
	@base=$$(git merge-base origin/master HEAD) || { echo "docs-site-check: no merge-base with origin/master (git fetch origin master)" >&2; exit 1; }; \
	paths=$$(git diff --name-only --no-renames "$$base") && untracked=$$(git ls-files --others --exclude-standard) \
	  || { echo "docs-site-check: couldn't list the branch's changes" >&2; exit 1; }; \
	printf '%s\n%s\n' "$$paths" "$$untracked" | sort -u \
	  | PR_LABELS='$(if $(NO_DOCS),["no-docs"],[])' python3 scripts/ci/docs_site_check.py

# Only the two tests that write the pages: the others read them, and would find one missing while it
# is being rewritten. docs-check runs them all.
docs-cli: ## Regenerate site/docs/pages/cli and the generated Reference pages from the workroom binary
	@export WORKROOM_DOCS_UPDATE=1; $(DOCS_CARGO) --lib -- the_cli_reference_pages_are_current the_reference_pages_are_current
	@$(MAKE) --no-print-directory docs-urls

docs-urls: ## Add new docs pages and headings to site/docs/urls.txt, the list of every published URL
	@$(SITE_CARGO) run --quiet --manifest-path vcs/Cargo.toml -p wr-site -- urls "$(CURDIR)/site"

site-js-test: ## Run the site's browser-script tests (site/js-tests/, needs node)
	@node --test site/js-tests/*.test.js

# The generator builds into a folder of its own under the temp folder and serves it on 127.0.0.1;
# an edit under site/ rebuilds it. A change to the generator itself (its templates included) needs
# a restart. SITE_PORT picks another port, for a second checkout's preview.
#
# /download reads the release appcast. The preview uses the fixture appcast, so it needs no network
# and shows no real release; WR_SITE_APPCAST=<url or file> picks another, the real feed included
# (WR_SITE_APPCAST=https://github.com/joelmoss/workroom/releases/download/appcast/appcast.xml).
SITE_PORT ?= 4000
SITE_PREVIEW_APPCAST ?= $(CURDIR)/vcs/crates/wr-site/tests/fixtures/appcasts/pre-ahead.xml
site-preview: ## Serve this checkout's site/ at http://127.0.0.1:4000 and rebuild it on save (SITE_PORT=, WR_SITE_APPCAST=)
	@export WR_SITE_APPCAST="$${WR_SITE_APPCAST:-$(SITE_PREVIEW_APPCAST)}"; $(SITE_CARGO) run --quiet --manifest-path vcs/Cargo.toml -p wr-site -- preview "$(CURDIR)/site" $(SITE_PORT)
