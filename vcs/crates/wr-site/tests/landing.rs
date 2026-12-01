//! The landing page at `/`, checked by what a build writes (`index.html`): it wears the shared
//! header and footer, its own calls to action go to `/download` and `/docs`, it states the release
//! `/download` offers, and nothing on it names or links Codaset.

use std::path::{Path, PathBuf};

use wr_site::{Appcast, Settings};

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures")
}

/// The landing page of a build of the fixture site, reading the fixture appcast `appcast`.
fn landing(appcast: &str) -> String {
    let settings = Settings {
        appcast: Appcast::File(fixtures().join("appcasts").join(appcast)),
    };
    let output = wr_site::build(&fixtures().join("site"), &settings).expect("the site builds");
    let page = output.get("index.html").expect("the build writes /");
    String::from_utf8(page.to_vec()).unwrap()
}

/// The text between the first `open` and the `close` after it.
fn between<'a>(html: &'a str, open: &str, close: &str) -> &'a str {
    let start = html.find(open).unwrap_or_else(|| panic!("no {open}"));
    let end = start
        + html[start..]
            .find(close)
            .unwrap_or_else(|| panic!("no {close}"));
    &html[start..end]
}

#[test]
fn the_landing_page_is_at_the_root_in_the_shared_header_and_footer() {
    let html = landing("pre-ahead.xml");
    assert!(html.contains(r#"<header class="site-header">"#), "{html}");
    assert!(html.contains(r#"<footer class="site-footer"#), "{html}");
    assert!(html.contains(r#"<link rel="stylesheet" href="/assets/css/landing.css">"#));
    assert!(html.contains(r#"<script type="module" src="/assets/js/landing.js"></script>"#));
    // A page with no sidebar: the header has no docs menu button.
    assert!(!html.contains("data-docs-sidebar-toggle"));
}

#[test]
fn its_own_calls_to_action_go_to_download_and_the_docs() {
    let html = landing("pre-ahead.xml");
    let main = between(&html, r#"<main id="content""#, "</main>");
    assert!(main.contains(r#"href="/download""#), "{main}");
    assert!(main.contains(r#"href="/docs""#), "{main}");
    assert!(
        main.contains(r#"href="/docs/get-started/install""#),
        "{main}"
    );
    // Links stay on the site: no old `/workroom/docs` path, and no installer URL in place of
    // `/download`.
    assert!(!html.contains("/workroom/docs"));
    assert!(!html.contains(".dmg"));
}

#[test]
fn nothing_on_it_names_codaset() {
    let html = landing("pre-ahead.xml").to_lowercase();
    assert!(!html.contains("codaset"));
}

#[test]
fn it_states_the_release_download_offers() {
    let html = landing("pre-ahead.xml");
    assert!(html.contains("Version 3.3.0-beta.1. Free and"), "{html}");
    assert!(html.contains("Version 3.3.0-beta.1 is the latest prerelease,"));

    let html = landing("stable-ahead.xml");
    assert!(html.contains("Version 3.2.0 is the latest release,"));
}

/// The social image every page's Open Graph tags name ships with the landing page; the fixture
/// site has no images, so this builds the real one.
#[test]
fn it_tells_sharers_where_it_lives_and_ships_their_image() {
    let html = landing("pre-ahead.xml");
    assert!(html.contains(r#"<meta property="og:url" content="https://workroom.computer/">"#));

    let site = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site");
    if !site.join("docs/nav.yml").is_file() {
        eprintln!("no {}, so the real site isn't built here", site.display());
        return;
    }
    let settings = Settings {
        appcast: Appcast::File(fixtures().join("appcasts/pre-ahead.xml")),
    };
    let output = wr_site::build(&site, &settings).expect("the real site builds");
    assert!(output.get("images/workroom-social.png").is_some());
}
