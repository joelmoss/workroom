//! How the site is delivered, checked by what a build writes: the `_headers` file (the CSP and the
//! Markdown content type), `404.html`, the old-URL map in `_redirects`, the canonical and Open
//! Graph tags, `sitemap.xml` and `robots.txt`.
//!
//! The fixture site is small and always there; the real `site/` is built too, where `test-linux.sh`
//! has it, so the old-URL map is checked against every real docs page.

use std::path::{Path, PathBuf};

use regex::Regex;
use wr_site::output::Output;

const SITE: &str = "https://workroom.computer";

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

fn build(site: &Path) -> Output {
    let settings = wr_site::Settings {
        appcast: wr_site::Appcast::File(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/appcasts/pre-ahead.xml"),
        ),
    };
    wr_site::build(site, &settings).expect("the site builds")
}

fn text(output: &Output, path: &str) -> String {
    let bytes = output
        .get(path)
        .unwrap_or_else(|| panic!("the build has no {path}"));
    String::from_utf8(bytes.to_vec()).unwrap()
}

/// The rules of `_redirects`, from a build written to disk as a deploy would see it.
fn redirects(output: &Output) -> Vec<(String, String, u16)> {
    let dir = std::env::temp_dir().join(format!(
        "wr-site-delivery-{}-{}",
        std::process::id(),
        std::thread::current()
            .name()
            .unwrap_or("t")
            .replace("::", "-")
    ));
    let _ = std::fs::remove_dir_all(&dir);
    output.write_to(&dir).unwrap();
    let file = std::fs::read_to_string(dir.join("_redirects")).unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    file.lines()
        .map(|line| {
            let mut fields = line.split_whitespace();
            (
                fields.next().unwrap().to_string(),
                fields.next().unwrap().to_string(),
                fields.next().unwrap().parse().unwrap(),
            )
        })
        .collect()
}

/// The indented lines under the `pattern` rule of `_headers`.
fn rules(headers: &str, pattern: &str) -> String {
    let mut lines = headers.lines();
    assert!(
        lines.any(|line| line == pattern),
        "_headers has no {pattern} rule:\n{headers}"
    );
    lines
        .take_while(|line| line.starts_with(char::is_whitespace))
        .collect::<Vec<_>>()
        .join("\n")
}

fn csp(headers: &str) -> String {
    rules(headers, "/*")
        .lines()
        .find_map(|line| line.trim().strip_prefix("Content-Security-Policy:"))
        .expect("a Content-Security-Policy on every path")
        .trim()
        .to_string()
}

fn directive<'a>(csp: &'a str, name: &str) -> Vec<&'a str> {
    csp.split(';')
        .map(str::trim)
        .find_map(|part| part.strip_prefix(name)?.strip_prefix(' '))
        .unwrap_or_else(|| panic!("the CSP has no {name}: {csp}"))
        .split_whitespace()
        .collect()
}

#[test]
fn headers_carry_a_csp_with_no_inline_allowance() {
    let headers = text(&build(&fixture()), "_headers");
    let csp = csp(&headers);
    assert!(!csp.contains("unsafe-inline"), "{csp}");
    assert!(!csp.contains("unsafe-eval"), "{csp}");
    assert_eq!(directive(&csp, "default-src"), ["'self'"]);
    // The site's own scripts, and Cloudflare Web Analytics' beacon.
    assert_eq!(
        directive(&csp, "script-src"),
        ["'self'", "https://static.cloudflareinsights.com"]
    );
    assert_eq!(
        directive(&csp, "connect-src"),
        ["'self'", "https://cloudflareinsights.com"]
    );
    // Fonts, and the SVG masks (CSS `url()` images), from the site itself.
    assert_eq!(directive(&csp, "font-src"), ["'self'"]);
    assert!(directive(&csp, "img-src").contains(&"'self'"));
    assert_eq!(directive(&csp, "style-src"), ["'self'"]);
    assert_eq!(directive(&csp, "object-src"), ["'none'"]);
    assert_eq!(directive(&csp, "frame-ancestors"), ["'none'"]);
}

#[test]
fn headers_serve_markdown_twins_as_markdown() {
    let headers = text(&build(&fixture()), "_headers");
    assert!(
        rules(&headers, "/*.md").contains("Content-Type: text/markdown; charset=utf-8"),
        "{headers}"
    );
}

/// What the CSP allows is what the pages load: nothing but the site's own files. A page that
/// loaded a script, stylesheet or image from elsewhere would break under the policy.
#[test]
fn every_page_loads_only_its_own_scripts_styles_and_images() {
    let load = Regex::new(r#"<(script|link|img|source)\b[^>]*\b(?:src|href)="([^"]*)""#).unwrap();
    let sites = std::iter::once(fixture()).chain(real_site());
    for site in sites {
        let output = build(&site);
        for path in output.paths().filter(|path| path.ends_with(".html")) {
            let html = text(&output, path);
            for tag in load.captures_iter(&html) {
                let whole = tag.get(0).unwrap().as_str();
                // A link out (`rel="alternate"`, a canonical) isn't a load.
                if &tag[1] == "link"
                    && !(whole.contains(r#"rel="stylesheet""#)
                        || whole.contains(r#"rel="preload""#)
                        || whole.contains(r#"rel="icon""#))
                {
                    continue;
                }
                let url = &tag[2];
                assert!(
                    url.starts_with('/') || url.starts_with("data:"),
                    "{path} loads {url} from elsewhere: {whole}"
                );
            }
        }
    }
}

#[test]
fn the_404_page_is_the_sites_frame_with_a_suggestion_script() {
    let output = build(&fixture());
    let page = text(&output, "404.html");
    assert!(page.contains("Page not found"));
    assert!(page.contains(r#"<header class="site-header">"#));
    assert!(page.contains(r#"<footer class="site-footer"#));
    assert!(
        page.contains(r#"<script type="module" src="/assets/js/not-found.js"></script>"#),
        "{page}"
    );
    assert!(page.contains("data-nearest"), "a place for the suggestion");
    assert!(page.contains(r#"<meta name="robots" content="noindex">"#));
    assert!(!page.contains("rel=\"canonical\""));
    // Its suggestions come from the docs' search index.
    assert!(output.get("docs/search.json").is_some());
}

#[test]
fn every_indexable_page_has_a_canonical_url_and_open_graph_tags() {
    let output = build(&fixture());
    for (path, url) in [
        ("docs.html", "/docs"),
        ("docs/guides/code.html", "/docs/guides/code"),
    ] {
        let html = text(&output, path);
        for tag in [
            format!(r#"<link rel="canonical" href="{SITE}{url}">"#),
            format!(r#"<meta property="og:url" content="{SITE}{url}">"#),
            r#"<meta property="og:type" content="website">"#.to_string(),
            r#"<meta property="og:site_name" content="Workroom">"#.to_string(),
            format!(r#"<meta property="og:image" content="{SITE}/images/workroom-social.png">"#),
            r#"<meta name="twitter:card" content="summary_large_image">"#.to_string(),
        ] {
            assert!(html.contains(&tag), "{path} lacks {tag}");
        }
        assert!(html.contains(r#"<meta property="og:title" content=""#));
        assert!(html.contains(r#"<meta property="og:description" content=""#));
    }
}

#[test]
fn the_sitemap_lists_every_page_but_the_404_and_robots_points_at_it() {
    let output = build(&fixture());
    let sitemap = text(&output, "sitemap.xml");
    let urls: Vec<String> = Regex::new(r"<loc>([^<]*)</loc>")
        .unwrap()
        .captures_iter(&sitemap)
        .map(|loc| loc[1].to_string())
        .collect();
    let mut expected: Vec<String> = output
        .paths()
        .filter(|path| path.ends_with(".html") && *path != "404.html")
        .map(|path| match path.strip_suffix(".html").unwrap() {
            "index" => format!("{SITE}/"),
            page => format!("{SITE}/{page}"),
        })
        .collect();
    expected.sort();
    assert!(urls.contains(&format!("{SITE}/docs")));
    assert_eq!(urls, expected);
    let robots = text(&output, "robots.txt");
    assert!(robots.contains("User-agent: *"));
    assert!(robots.contains(&format!("Sitemap: {SITE}/sitemap.xml")));
}

#[test]
fn old_workroom_urls_on_codaset_redirect_to_their_new_home() {
    let output = build(&fixture());
    let rules = redirects(&output);
    let to = |from: &str| -> Option<&str> {
        rules
            .iter()
            .find(|(f, _, _)| f == from)
            .map(|(_, to, status)| {
                assert_eq!(*status, 301, "{from} moves for good");
                to.as_str()
            })
    };
    for (from, new) in [
        ("/workroom", "/"),
        ("/workroom/download", "/download"),
        ("/workroom/docs", "/docs"),
        ("/workroom/docs.md", "/docs.md"),
        ("/workroom/docs/llms.txt", "/docs/llms.txt"),
        ("/workroom/docs/search.json", "/docs/search.json"),
        ("/workroom/docs/guides/code", "/docs/guides/code"),
        ("/workroom/docs/guides/code.md", "/docs/guides/code.md"),
        ("/workroom/docs/images/shot.png", "/docs/images/shot.png"),
        (
            "/workroom/docs/images/shot.dark.png",
            "/docs/images/shot.dark.png",
        ),
    ] {
        assert_eq!(to(from), Some(new), "{from}");
    }
}

/// Every page of the real docs, and every fixed route, answers at its old URL with a redirect to a
/// URL the build writes.
#[test]
fn every_real_docs_page_has_an_old_url_that_lands_on_a_built_page() {
    let Some(site) = real_site() else { return };
    let output = build(&site);
    let rules = redirects(&output);
    let landing = |url: &str| {
        let path = url.trim_start_matches('/');
        output.get(path).is_some()
            || output.get(&format!("{path}.html")).is_some()
            // The landing page and the download redirect belong to other features of the build.
            || url == "/"
            || url == "/download"
    };
    let docs = wr_site::docs::Docs::load(&site.join("docs")).unwrap();
    let mut old = vec!["/workroom".to_string(), "/workroom/download".to_string()];
    for fixed in ["", ".md", "/llms.txt", "/search.json"] {
        old.push(format!("/workroom/docs{fixed}"));
    }
    for page in &docs.pages {
        if page.name != "index" {
            old.push(format!("/workroom/docs/{}", page.name));
            old.push(format!("/workroom/docs/{}.md", page.name));
        }
    }
    for image in docs.images.keys() {
        old.push(format!("/workroom/docs/images/{image}"));
    }
    for from in old {
        let (_, to, status) = rules
            .iter()
            .find(|(f, _, _)| *f == from)
            .unwrap_or_else(|| panic!("{from} has no redirect"));
        assert_eq!(*status, 301, "{from}");
        assert!(landing(to), "{from} goes to {to}, which the build lacks");
    }
}
