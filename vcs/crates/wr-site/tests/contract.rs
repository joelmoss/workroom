//! The real `site/docs/` against its format contract (`site/README.md`) and its Nightly
//! markers: `make docs-check`, and CI's `rust` job.
//!
//! `test-linux.sh` runs the test binaries in a container that holds `vcs/` alone, so with no
//! `site/docs/` these tests say so and pass.

use std::path::{Path, PathBuf};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site/docs")
}

/// Whether `site/docs/` is here to check; says so when it isn't.
fn have_docs() -> bool {
    let present = root().join("nav.yml").is_file();
    if !present {
        eprintln!("no {}, so the docs aren't checked here", root().display());
    }
    present
}

/// Checks every page and the nav, reporting every problem rather than the first.
#[test]
fn the_docs_site_keeps_its_format() {
    if !have_docs() {
        return;
    }
    let problems = wr_site::contract::check(&root());
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

/// Fails when a page, heading or table row added since the latest stable release has no Nightly
/// marker.
///
/// It needs the tags, which a shallow checkout lacks: then it says so and passes, except where
/// `WORKROOM_DOCS_NIGHTLY_CHECK=1` says the checkout has them (CI's `rust` job, `make
/// docs-check`), where their absence fails it.
#[test]
fn whats_new_since_the_stable_release_is_marked_nightly() {
    if !have_docs() {
        return;
    }
    match wr_site::contract::whats_new_since_the_stable_release(&root()) {
        Ok(problems) => assert!(problems.is_empty(), "{}", problems.join("\n")),
        Err(why) => {
            assert!(
                std::env::var_os("WORKROOM_DOCS_NIGHTLY_CHECK").is_none_or(|value| value != "1"),
                "no stable release tag to compare the docs with ({why}); check out with tags \
                 (fetch-depth: 0)"
            );
            eprintln!("no stable release tag to compare the docs with, so not checked: {why}");
        }
    }
}
