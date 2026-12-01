//! What the docs pages offer beyond their text, checked by the output folder alone: highlighted
//! code, the search index, `llms.txt`, the copy buttons and each page's "Last updated".

use std::path::{Path, PathBuf};

use regex::Regex;

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/site")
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
            .map(|attempt| parent.join(format!("wr-site-features-{name}-{pid}-{attempt}")))
            .find(|dir| !dir.exists())
            .expect("a free name");
        // Never the real feed: these tests run without a network.
        let settings = wr_site::Settings {
            appcast: wr_site::Appcast::File(
                Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/appcasts/pre-ahead.xml"),
            ),
        };
        let output = wr_site::build(site, &settings).expect("the site builds");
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
}

impl Drop for Built {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// Code is highlighted at build time into classes, never colours: the CSP refuses inline styles,
/// and the stylesheet owns the colours.
#[test]
fn code_is_highlighted_into_classes_without_colours() {
    let built = Built::new(&fixture(), "highlight");
    let page = built.read("docs/guides/code.html");
    assert!(!page.contains(" style="), "an inline style:\n{page}");
    let block = Regex::new(r#"(?s)<pre lang="sh" class="highlight"><code>(.*?)</code></pre>"#)
        .unwrap()
        .captures(&page)
        .unwrap_or_else(|| panic!("no highlighted sh block:\n{page}"))[1]
        .to_string();
    assert!(
        Regex::new(r#"<span class="hl-[a-z .-]+">"#)
            .unwrap()
            .is_match(&block),
        "no classes in:\n{block}"
    );
    assert!(block.contains("workroom"), "{block}");
    assert!(
        page.contains(r#"<span class="hl-string"#) || page.contains("hl-string"),
        "the JSON has strings:\n{page}"
    );
    // A language the docs have no grammar for stays plain, and is escaped.
    assert!(
        page.contains(r#"<pre lang="text" class="highlight"><code>plain &lt;text&gt; stays plain"#),
        "{page}"
    );
}

#[test]
fn the_search_index_holds_a_section_per_heading() {
    let built = Built::new(&fixture(), "search");
    let index: serde_json::Value =
        serde_json::from_str(&built.read("docs/search.json")).expect("search.json is JSON");
    let sections = index.as_array().expect("an array");
    let find = |url: &str| {
        sections
            .iter()
            .find(|section| section["url"] == url)
            .unwrap_or_else(|| panic!("no section {url} in {index}"))
    };
    let intro = find("/docs/guides/code");
    assert_eq!(intro["page"], "Code");
    assert!(intro["heading"].is_null());
    assert_eq!(intro["text"], "Press ⌘ K to search.");
    let run = find("/docs/guides/code#run-a-command");
    assert_eq!(run["heading"], "Run a command");
    assert_eq!(
        run["text"],
        "Use the workroom command: workroom list --json # every workroom"
    );
    assert_eq!(
        find("/docs/guides/code#set-a-key")["text"],
        "{ \"name\": \"demo\", \"count\": 3 } plain <text> stays plain"
    );
    assert_eq!(
        find("/docs/guides/code#per-host")["text"],
        "Host Where boxd the cloud"
    );
    // The docs home's own text, before its first heading, is a section of its own.
    assert_eq!(find("/docs")["page"], "Fixture docs");
}

#[test]
fn llms_txt_lists_every_page_in_nav_order() {
    let built = Built::new(&fixture(), "llms");
    assert_eq!(
        built.read("docs/llms.txt"),
        "# Workroom\n\n> A small docs folder for the generator's tests.\n\n\
         - [Fixture docs](https://workroom.computer/docs.md)\n\n\
         ## Guides\n\n\
         - [Headings](https://workroom.computer/docs/guides/headings.md): Every kind of heading text the docs write.\n\
         - [Code](https://workroom.computer/docs/guides/code.md): Code blocks, and the sections the search reads.\n"
    );
}

#[test]
fn a_page_offers_copy_buttons_and_its_scripts() {
    let built = Built::new(&fixture(), "copy");
    let page = built.read("docs/guides/code.html");
    assert!(
        page.contains(r#"data-docs-copy-page="/docs/guides/code.md""#),
        "{page}"
    );
    for script in ["/assets/docs-search.js", "/assets/docs-page.js"] {
        assert!(
            page.contains(&format!(
                r#"<script type="module" src="{script}"></script>"#
            )),
            "no {script}:\n{page}"
        );
    }
    // No inline script: the CSP refuses it.
    assert!(
        !Regex::new(r"<script[^>]*>[^<]").unwrap().is_match(&page),
        "{page}"
    );
}

/// The scripts the pages load, and what they import, are in the real site's `assets/`.
#[test]
fn the_real_site_ships_the_scripts_its_pages_load() {
    let site = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site");
    if !site.join("docs/nav.yml").is_file() {
        eprintln!("no {}, so the real site isn't built here", site.display());
        return;
    }
    let built = Built::new(&site, "scripts");
    for path in [
        "assets/docs-search.js",
        "assets/docs-search-index.js",
        "assets/docs-page.js",
        "assets/vendor/minisearch/index.js",
        "assets/vendor/minisearch/LICENSE.txt",
        "docs/search.json",
        "docs/llms.txt",
    ] {
        assert!(built.exists(path), "no {path}");
    }
    // Every page of the real docs has its sections in the index.
    let index: serde_json::Value = serde_json::from_str(&built.read("docs/search.json")).unwrap();
    assert!(
        index
            .as_array()
            .unwrap()
            .iter()
            .any(|section| section["url"] == "/docs/remote/boxd#start-from-a-snapshot"),
        "no boxd snapshot section"
    );
}

fn copy_folder(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let path = entry.unwrap().path();
        let target = to.join(path.file_name().unwrap());
        if path.is_dir() {
            copy_folder(&path, &target);
        } else {
            std::fs::copy(&path, &target).unwrap();
        }
    }
}

fn git(dir: &Path, date: &str, args: &[&str]) {
    let status = std::process::Command::new("git")
        .args(["-c", "user.name=Test", "-c", "user.email=test@example.com"])
        .args(["-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .env("GIT_COMMITTER_DATE", date)
        .env("GIT_AUTHOR_DATE", date)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_SYSTEM", "/dev/null")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .status()
        .expect("git runs");
    assert!(status.success(), "git {args:?}");
}

/// A page's date is when its content last changed in git, through a rename and not counting a
/// commit that only moved it. Without history there is no date, and no "Last updated".
#[test]
fn a_page_says_when_it_last_changed_in_git() {
    let base = std::env::temp_dir().join(format!("wr-site-updated-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let site = base.join("site");
    copy_folder(&fixture(), &site);

    let without_history = Built::new(&site, "no-history");
    assert!(
        !without_history
            .read("docs/guides/code.html")
            .contains("Last updated"),
        "a date without any history"
    );

    git(&base, "2026-03-04T10:00:00Z", &["init", "-q"]);
    git(&base, "2026-03-04T10:00:00Z", &["add", "."]);
    git(
        &base,
        "2026-03-04T10:00:00Z",
        &["commit", "-q", "-m", "first"],
    );
    let edited = site.join("docs/pages/guides/code.md");
    let text = std::fs::read_to_string(&edited).unwrap();
    std::fs::write(&edited, text.replace("Press", "Hold")).unwrap();
    git(
        &base,
        "2026-05-06T10:00:00Z",
        &["commit", "-q", "-a", "-m", "edit"],
    );
    // A pure move of every page, later: it changes no content.
    git(
        &base,
        "2026-08-09T10:00:00Z",
        &["mv", "site/docs", "site/moved"],
    );
    git(
        &base,
        "2026-08-09T10:00:00Z",
        &["commit", "-q", "-m", "move"],
    );
    git(
        &base,
        "2026-09-10T10:00:00Z",
        &["mv", "site/moved", "site/docs"],
    );
    git(
        &base,
        "2026-09-10T10:00:00Z",
        &["commit", "-q", "-m", "move back"],
    );

    let built = Built::new(&site, "history");
    let page = built.read("docs/guides/code.html");
    assert!(
        page.contains(r#"Last updated <time datetime="2026-05-06">6 May 2026</time>"#),
        "{page}"
    );
    let headings = built.read("docs/guides/headings.html");
    assert!(
        headings.contains(r#"<time datetime="2026-03-04">4 March 2026</time>"#),
        "{headings}"
    );
    let _ = std::fs::remove_dir_all(&base);
}
