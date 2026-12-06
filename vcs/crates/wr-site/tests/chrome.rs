//! The site's chrome, checked by what a build writes: every page wears Workroom's own header and
//! footer, loads the design system from `/assets` (never inline: the CSP refuses inline script and
//! style), and applies the reader's light or dark choice before the body paints.
//!
//! The fixture has no `site/assets`, so whether every asset a page names is shipped is checked
//! against the real `site/`, which `test-linux.sh` lacks; there those tests say so and pass.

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

/// A build of `site`, reading a fixture appcast: never the real feed, as these tests run without
/// a network.
fn build(site: &Path) -> wr_site::output::Output {
    let settings = wr_site::Settings {
        appcast: wr_site::Appcast::File(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/appcasts/pre-ahead.xml"),
        ),
    };
    wr_site::build(site, &settings).expect("the site builds")
}

/// Every HTML page a build of `site` writes, by served path, with its text.
fn pages(site: &Path) -> Vec<(String, String)> {
    let output = build(site);
    output
        .paths()
        .filter(|path| path.ends_with(".html"))
        .map(|path| {
            let html = String::from_utf8(output.get(path).unwrap().to_vec()).unwrap();
            (path.to_string(), html)
        })
        .collect()
}

/// The text between the first `open` and the `close` after it.
fn between<'a>(html: &'a str, open: &str, close: &str, page: &str) -> &'a str {
    let start = html
        .find(open)
        .unwrap_or_else(|| panic!("{page} has no {open}"));
    let end = start
        + html[start..]
            .find(close)
            .unwrap_or_else(|| panic!("{page}'s {open} has no {close}"));
    &html[start..end]
}

#[test]
fn every_page_has_the_one_header() {
    for (path, html) in pages(&fixture()) {
        let header = between(&html, r#"<header class="site-header">"#, "</header>", &path);
        for (what, needle) in [
            ("the mark", r#"src="/assets/images/workroom-app-logo.png""#),
            ("the wordmark", "<span>Workroom</span>"),
            ("Docs", r#"href="/docs""#),
            ("search", "data-docs-search-open"),
            ("GitHub", r#"href="https://github.com/joelmoss/workroom""#),
            ("the theme button", "data-site-theme"),
            ("Download", r#"href="/download""#),
        ] {
            assert!(
                header.contains(needle),
                "{path}'s header has no {what}:\n{header}"
            );
        }
        assert!(
            !header.to_lowercase().contains("codaset"),
            "{path}:\n{header}"
        );
    }
}

#[test]
fn every_page_has_the_one_footer_crediting_develop_with_style() {
    for (path, html) in pages(&fixture()) {
        let footer = between(&html, r#"<footer class="site-footer"#, "</footer>", &path);
        for (what, needle) in [
            (
                "the wordmark",
                r#"class="dws" href="https://developwithstyle.com""#,
            ),
            ("the wordmark's style", "<em>style</em>"),
            ("GitHub", r#"href="https://github.com/joelmoss/workroom""#),
            (
                "the licence",
                r#"href="https://github.com/joelmoss/workroom/blob/master/MIT-LICENSE""#,
            ),
        ] {
            assert!(
                footer.contains(needle),
                "{path}'s footer has no {what}:\n{footer}"
            );
        }
        assert!(
            !footer.to_lowercase().contains("codaset"),
            "{path}:\n{footer}"
        );
    }
}

/// The theme script is a file, run as the parser meets it (not deferred, not a module), and
/// before any stylesheet, so a stored Light or Dark is on `<html>` before the first paint.
#[test]
fn every_page_applies_the_theme_before_it_paints_without_inline_code() {
    let theme = r#"<script src="/assets/js/theme.js"></script>"#;
    let script_tag = Regex::new(r"<script\b[^>]*>").unwrap();
    for (path, html) in pages(&fixture()) {
        let head = between(&html, "<head>", "</head>", &path);
        let script = head
            .find(theme)
            .unwrap_or_else(|| panic!("{path} doesn't load the theme in its head:\n{head}"));
        for sheet in ["tokens", "elements", "site"] {
            let link = format!(r#"<link rel="stylesheet" href="/assets/css/{sheet}.css">"#);
            let at = head
                .find(&link)
                .unwrap_or_else(|| panic!("{path} doesn't load {sheet}.css:\n{head}"));
            assert!(script < at, "{path} loads {sheet}.css before the theme");
        }
        assert_no_inline_code(&path, &html, &script_tag);
    }
}

/// The real docs' Markdown can carry raw HTML, so their pages are held to the same rule.
#[test]
fn the_real_sites_pages_have_no_inline_style_or_script() {
    let Some(site) = real_site() else { return };
    let script_tag = Regex::new(r"<script\b[^>]*>").unwrap();
    for (path, html) in pages(&site) {
        assert_no_inline_code(&path, &html, &script_tag);
    }
}

fn assert_no_inline_code(path: &str, html: &str, script_tag: &Regex) {
    assert!(!html.contains("<style"), "{path} has a <style>");
    assert!(!html.contains(" style="), "{path} has a style attribute");
    // The CSP refuses inline event handlers and `javascript:` URLs as it does inline script.
    let handler = Regex::new(r#"(?i)<[a-z][^>]*\son[a-z]+\s*="#).unwrap();
    assert!(
        !handler.is_match(html),
        "{path} has an inline event handler"
    );
    assert!(
        !html.contains("javascript:"),
        "{path} has a javascript: URL"
    );
    for tag in script_tag.find_iter(html) {
        // Structured data is data, not code: the CSP doesn't apply to it.
        if tag.as_str() == r#"<script type="application/ld+json">"# {
            continue;
        }
        assert!(
            tag.as_str().contains(" src="),
            "{path} has an inline {}",
            tag.as_str()
        );
    }
}

/// Docs pages add the docs' own stylesheet, and the script that closes the sidebar groups the
/// reader collapsed runs straight after the sidebar, before it paints.
#[test]
fn docs_pages_load_the_docs_style_and_restore_the_sidebar_before_it_paints() {
    let docs_pages = pages(&fixture())
        .into_iter()
        .filter(|(path, _)| path == "docs.html" || path.starts_with("docs/"));
    for (path, html) in docs_pages {
        let head = between(&html, "<head>", "</head>", &path);
        assert!(
            head.contains(r#"<link rel="stylesheet" href="/assets/css/docs.css">"#),
            "{path}:\n{head}"
        );
        let sidebar_to_main = between(&html, r#"<nav id="docs-sidebar""#, "<main", &path);
        assert!(
            sidebar_to_main.contains(r#"<script src="/assets/js/nav.js"></script>"#),
            "{path}:\n{sidebar_to_main}"
        );
    }
}

/// Every `/assets` URL a page or stylesheet names is in the build: the fonts, the logo, the
/// lit-rooms masks and the scripts.
#[test]
fn the_real_site_ships_every_asset_its_pages_name() {
    let Some(site) = real_site() else { return };
    let output = build(&site);
    let in_html = Regex::new(r##"(?:src|href|poster)="/(assets/[^"#?]+)""##).unwrap();
    let in_css = Regex::new(r#"url\("?(\.\./[^")]+|/assets/[^")]+)"?\)"#).unwrap();
    let mut named = Vec::new();
    for path in output.paths() {
        let Some(content) = output.get(path) else {
            continue; // `_redirects`, which names no assets.
        };
        let text = String::from_utf8_lossy(content).into_owned();
        if path.ends_with(".html") {
            for found in in_html.captures_iter(&text) {
                named.push((path.to_string(), found[1].to_string()));
            }
        } else if path.ends_with(".css") {
            for found in in_css.captures_iter(&text) {
                let url = &found[1];
                let resolved = match url.strip_prefix("../") {
                    // A stylesheet is under assets/css/, so ../ is assets/.
                    Some(rest) => format!("assets/{rest}"),
                    None => url.trim_start_matches('/').to_string(),
                };
                named.push((path.to_string(), resolved));
            }
        }
    }
    for asset in [
        "assets/fonts/InterVariable.woff2",
        "assets/fonts/InterVariable-Italic.woff2",
        "assets/images/lit-rooms.svg",
        "assets/images/lit-rooms-lit.svg",
    ] {
        assert!(
            named.iter().any(|(_, url)| url == asset),
            "nothing names {asset}"
        );
    }
    for (page, asset) in named {
        assert!(
            output.get(&asset).is_some(),
            "{page} names {asset}, which isn't built"
        );
    }
}

/// The design system is Workroom's own: no Codaset name, token or credit in what it ships.
#[test]
fn the_real_sites_design_system_never_names_codaset() {
    let Some(site) = real_site() else { return };
    let output = build(&site);
    for path in output.paths().filter(|path| {
        path.starts_with("assets/") && (path.ends_with(".css") || path.ends_with(".js"))
    }) {
        let text = String::from_utf8_lossy(output.get(path).unwrap()).to_lowercase();
        assert!(!text.contains("codaset"), "{path} names Codaset");
    }
}
