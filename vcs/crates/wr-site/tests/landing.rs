//! The landing page at `/`, checked by what a build writes (`index.html`): it wears the shared
//! header, with its own section links, and footer, its own calls to action go to `/download` and
//! `/docs`, and nothing on it names or links Codaset.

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
    // The visuals' kit runs in the head, before any visual's own script.
    let head = between(&html, "<head>", "</head>");
    assert!(head.contains(r#"<script src="/assets/js/landing/kit.js"></script>"#));
    assert!(html.contains(r#"<script src="/assets/js/landing/themes.js"></script>"#));
    // A page with no sidebar: the header has no docs menu button.
    assert!(!html.contains("data-docs-sidebar-toggle"));
}

/// Its header links to its own sections, which are on it; a docs page's header has no such links.
#[test]
fn its_header_links_to_its_sections() {
    let html = landing("pre-ahead.xml");
    let header = between(&html, r#"<header class="site-header">"#, "</header>");
    let main = between(&html, r#"<main id="content""#, "</main>");
    for section in ["how-it-works", "pricing", "faq"] {
        assert!(
            header.contains(&format!(
                r##"<a href="#{section}" class="brand-docs page-link">"##
            )),
            "{header}"
        );
        assert!(
            main.contains(&format!(r#"<section id="{section}""#)),
            "no #{section}"
        );
    }
}

#[test]
fn its_own_calls_to_action_go_to_download_and_the_docs() {
    let html = landing("pre-ahead.xml");
    let main = between(&html, r#"<main id="content""#, "</main>");
    assert!(main.contains(r#"href="/download""#), "{main}");
    assert!(main.contains(r#"href="/docs""#), "{main}");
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

/// The landing page's share image, and the one every other page's Open Graph tags name, ship
/// with it; the fixture site has no images, so this builds the real one.
#[test]
fn it_tells_sharers_where_it_lives_and_ships_their_image() {
    let html = landing("pre-ahead.xml");
    assert!(html.contains(r#"<meta property="og:url" content="https://workroom.computer/">"#));
    assert!(html.contains(
        r#"<meta property="og:image" content="https://workroom.computer/images/og-homepage.jpg">"#
    ));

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
    assert!(output.get("images/og-homepage.jpg").is_some());
}
