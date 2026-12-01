//! The site build, checked by what it writes: the generator runs over a small fixture site and
//! over the real `site/`, and these tests read the output folder only.
//!
//! `test-linux.sh` runs the test binaries in a container that holds `vcs/` alone, so with no
//! `site/` the real-site tests say so and pass; the fixture lives in the crate.

use std::path::{Path, PathBuf};

use regex::Regex;

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/site")
}

fn real_site() -> Option<PathBuf> {
    let site = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site");
    if site.join("docs/nav.yml").is_file() {
        Some(site)
    } else {
        eprintln!("no {}, so the real site isn't built here", site.display());
        None
    }
}

/// A build of `site`, written to a folder of the test's own and read back from it.
struct Built {
    dir: PathBuf,
}

impl Built {
    fn new(site: &Path, name: &str) -> Built {
        let parent = std::env::temp_dir();
        let pid = std::process::id();
        let dir = (0u32..)
            .map(|attempt| parent.join(format!("wr-site-{name}-{pid}-{attempt}")))
            .find(|dir| !dir.exists())
            .expect("a free name");
        // Never the real feed: these tests run without a network (`tests/download.rs` reads
        // appcasts).
        let settings = wr_site::Settings {
            appcast: wr_site::Appcast::File(
                Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/appcasts/pre-ahead.xml"),
            ),
        };
        let output = wr_site::build(site, &settings).expect("the site builds");
        // `write_to` creates the folder itself, and fails if it exists.
        output.write_to(&dir).expect("the build is written");
        Built { dir }
    }

    fn read(&self, path: &str) -> String {
        std::fs::read_to_string(self.dir.join(path))
            .unwrap_or_else(|error| panic!("read {path}: {error}"))
    }

    fn exists(&self, path: &str) -> bool {
        self.dir.join(path).is_file()
    }

    /// Every heading id in the HTML page at `path`, in order.
    fn heading_ids(&self, path: &str) -> Vec<String> {
        let heading = Regex::new(r#"<h[1-6] id="([^"]*)""#).unwrap();
        heading
            .captures_iter(&self.read(path))
            .map(|found| found[1].to_string())
            .collect()
    }
}

impl Drop for Built {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// The fixture is docs the contract accepts, so what these tests build is what a real page can be.
#[test]
fn the_fixture_keeps_the_format_contract() {
    let problems = wr_site::contract::check(&fixture().join("docs"));
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn every_docs_page_is_written_as_html_with_its_markdown_twin() {
    let built = Built::new(&fixture(), "pages");
    for path in [
        "docs.html",
        "docs.md",
        "docs/guides/headings.html",
        "docs/guides/headings.md",
    ] {
        assert!(built.exists(path), "no {path}");
    }
    let page = built.read("docs/guides/headings.html");
    assert!(page.starts_with("<!doctype html>"), "{page}");
    assert!(
        page.contains("<title>Headings · Workroom docs</title>"),
        "{page}"
    );
    assert!(
        page.contains(
            r#"<link rel="alternate" type="text/markdown" href="/docs/guides/headings.md">"#
        ),
        "{page}"
    );
    assert!(
        page.contains(r#"<a href="/docs/guides/headings" aria-current="page">Headings</a>"#),
        "the sidebar marks the current page:\n{page}"
    );
}

/// Shipped builds deep-link to these anchors, so each must come out exactly as Codaset's
/// commonmarker 2.10.1 rendered it. The expected ids were rendered by Codaset's
/// `WorkroomDocs::Page` from this fixture, not derived here.
#[test]
fn heading_anchors_are_byte_identical_to_codasets() {
    let built = Built::new(&fixture(), "anchors");
    assert_eq!(
        built.heading_ids("docs/guides/headings.html"),
        [
            "choose-a-hosts-image-and-size",
            "start-from-a-snapshot",
            "the-workrooms_dir-key",
            "run-r",
            "see-the-cli",
            "ports--forwarding-3000tcp",
            "café-über",
            "same",
            "same-1",
            "deep-one-two----three",
        ]
    );
}

#[test]
fn a_nightly_heading_loses_its_marker_and_gains_a_badge() {
    let built = Built::new(&fixture(), "nightly");
    let page = built.read("docs/guides/headings.html");
    assert!(
        !page.contains("snapshot {nightly}"),
        "a marker reached the page:\n{page}"
    );
    // Inside a code block the marker is the page's text.
    assert!(page.contains("## Not a heading {nightly}"), "{page}");
    assert!(
        page.contains(
            "<h2 id=\"start-from-a-snapshot\">Start from a snapshot<a class=\"nightly-badge\" \
             href=\"https://github.com/joelmoss/workroom/releases/tag/nightly\"><span>Nightly\
             </span>"
        ),
        "{page}"
    );
    // The heading's own anchor link names the heading, not the badge.
    assert!(
        page.contains(
            "</a><a href=\"#start-from-a-snapshot\" aria-label=\"Link to heading 'Start from a \
             snapshot'\""
        ),
        "{page}"
    );
    let twin = built.read("docs/guides/headings.md");
    assert!(
        twin.contains("## Start from a snapshot (Nightly only)\n"),
        "{twin}"
    );
    // Inside a code block the marker is the page's text.
    assert!(twin.contains("## Not a heading {nightly}\n"), "{twin}");
}

#[test]
fn relative_links_and_images_resolve_to_site_urls() {
    let built = Built::new(&fixture(), "links");
    let home = built.read("docs.html");
    for want in [
        r#"<a href="/docs/guides/headings#start-from-a-snapshot">the headings</a>"#,
        r#"<a href="/docs/guides/headings">the same page</a>"#,
        r#"<a href="https://github.com/joelmoss/workroom">GitHub</a>"#,
        r#"<img src="/docs/images/shot.png" alt="A screenshot" loading="lazy" class="light-only" /><img src="/docs/images/shot.dark.png" alt="A screenshot" loading="lazy" class="dark-only" />"#,
        r#"<img src="/docs/images/plain.png" alt="A light-only one" loading="lazy" />"#,
        r#"<div class="table-scroll"><table>"#,
    ] {
        assert!(home.contains(want), "no {want} in:\n{home}");
    }
    let page = built.read("docs/guides/headings.html");
    assert!(
        page.contains(r#"<a href="/docs/guides/headings">the CLI</a>"#),
        "{page}"
    );
    for image in ["shot.png", "shot.dark.png", "plain.png"] {
        assert!(built.exists(&format!("docs/images/{image}")), "no {image}");
    }
}

#[test]
fn the_markdown_twin_is_the_page_with_site_links() {
    let built = Built::new(&fixture(), "twin");
    assert_eq!(
        built.read("docs.md"),
        "# Fixture docs\n\n> A small docs folder for the generator's tests.\n\nRead \
         [the headings](/docs/guides/headings.md#start-from-a-snapshot), or\n[the same \
         page](/docs/guides/headings.md), or [GitHub](https://github.com/joelmoss/workroom).\n\n\n\
         ![A screenshot](/docs/images/shot.png)\n\n![A light-only one](/docs/images/plain.png)\n\n\
         | Key | What |\n| --- | --- |\n| a | b |\n"
    );
}

#[test]
fn the_real_site_builds_with_the_anchors_shipped_builds_link_to() {
    let Some(site) = real_site() else {
        return;
    };
    let built = Built::new(&site, "real");
    for (page, anchor) in [
        ("docs/remote/overview.html", "choose-a-hosts-image-and-size"),
        ("docs/remote/boxd.html", "start-from-a-snapshot"),
    ] {
        assert!(
            built.heading_ids(page).iter().any(|id| id == anchor),
            "{page} has no #{anchor}"
        );
    }
    // Every page the docs hold has its HTML and its twin.
    let pages = site.join("docs/pages");
    let mut walk = vec![pages.clone()];
    while let Some(folder) = walk.pop() {
        for entry in std::fs::read_dir(&folder).expect("read pages") {
            let path = entry.expect("an entry").path();
            if path.is_dir() {
                walk.push(path);
                continue;
            }
            let rel = path.strip_prefix(&pages).unwrap().to_string_lossy();
            let Some(name) = rel.strip_suffix(".md") else {
                continue;
            };
            let served = if name == "index" {
                "docs".to_string()
            } else {
                format!("docs/{name}")
            };
            assert!(built.exists(&format!("{served}.html")), "no {served}.html");
            assert!(built.exists(&format!("{served}.md")), "no {served}.md");
        }
    }
}
