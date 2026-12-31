//! How the site is delivered, checked by what a build writes: the `_headers` file (the CSP and the
//! Markdown content type), `404.html`, `_redirects`, the canonical and Open Graph tags,
//! `sitemap.xml` and `robots.txt`, and the old-URL map the build checks against its output.
//!
//! The fixture site is small and always there; the real `site/` is built too, where `test-linux.sh`
//! has it, so the old-URL map is checked against every real docs page.

use std::path::{Path, PathBuf};

use regex::Regex;
use wr_site::output::Output;

const SITE: &str = "https://workroom.computer";
/// What the social image shows, for the Open Graph and Twitter alt tags.
const SOCIAL_ALT: &str = "Workroom: an open source development environment and terminal multiplexer, beside a capture of two projects open side by side, a dev server running in one and Claude Code in the other.";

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
    let work = tempfile::Builder::new()
        .prefix("wr-site-delivery-")
        .tempdir()
        .unwrap();
    let dir = work.path().join("out");
    output.write_to(&dir).unwrap();
    let file = std::fs::read_to_string(dir.join("_redirects")).unwrap();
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
    // The site's own scripts, Cloudflare Web Analytics' beacon, and the landing page's PostHog.
    assert_eq!(
        directive(&csp, "script-src"),
        [
            "'self'",
            "https://static.cloudflareinsights.com",
            "https://eu-assets.i.posthog.com"
        ]
    );
    assert_eq!(
        directive(&csp, "connect-src"),
        [
            "'self'",
            "https://cloudflareinsights.com",
            "https://eu.i.posthog.com",
            "https://eu-assets.i.posthog.com"
        ]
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
            r#"<meta property="og:image:width" content="1200">"#.to_string(),
            r#"<meta property="og:image:height" content="630">"#.to_string(),
            format!(r#"<meta property="og:image:alt" content="{SOCIAL_ALT}">"#),
            format!(r#"<meta name="twitter:image:alt" content="{SOCIAL_ALT}">"#),
        ] {
            assert!(html.contains(&tag), "{path} lacks {tag}");
        }
        assert!(html.contains(r#"<meta property="og:title" content=""#));
        assert!(html.contains(r#"<meta property="og:description" content=""#));
    }
}

#[test]
fn the_social_image_tags_state_its_real_size() {
    let png = std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site/images/workroom-social.png"),
    )
    .expect("the social image");
    // A PNG's IHDR holds its width and height, big-endian, after the 8-byte signature.
    let width = u32::from_be_bytes(png[16..20].try_into().unwrap());
    let height = u32::from_be_bytes(png[20..24].try_into().unwrap());
    let html = text(&build(&fixture()), "docs.html");
    assert!(html.contains(&format!(r#"og:image:width" content="{width}""#)));
    assert!(html.contains(&format!(r#"og:image:height" content="{height}""#)));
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

/// The fixture's `redirects.yml` sends a page that is gone to a heading of one that is not.
#[test]
fn a_moved_docs_page_redirects_with_its_markdown_twin() {
    let rules = redirects(&build(&fixture()));
    for (from, to) in [
        ("/docs/guides/old", "/docs/guides/headings#same"),
        ("/docs/guides/old.md", "/docs/guides/headings.md"),
    ] {
        let rule = (from.to_string(), to.to_string(), 301);
        assert!(rules.contains(&rule), "{rule:?} not in {rules:?}");
    }
}

/// Codaset redirects the old URLs straight to their new address, so the site itself serves no
/// `/workroom/...` rule: `/download` and the docs' own moved pages are its only redirects.
#[test]
fn the_site_redirects_only_download_and_moved_docs_pages() {
    let mut sites = vec![fixture()];
    sites.extend(real_site());
    for site in sites {
        let rules = redirects(&build(&site));
        let froms: Vec<&str> = rules
            .iter()
            .map(|(from, _, _)| from.as_str())
            .filter(|from| !from.starts_with("/docs/"))
            .collect();
        assert_eq!(froms, ["/download"], "{}", site.display());
    }
}

#[test]
fn the_old_url_map_sends_each_old_codaset_path_to_its_new_home() {
    let docs = wr_site::docs::Docs::load(&fixture().join("docs")).unwrap();
    let map = wr_site::delivery::old_urls(&docs);
    let to = |from: &str| -> Option<&str> {
        map.iter()
            .find(|(f, _)| f == from)
            .map(|(_, to)| to.as_str())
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

/// Every page of the real docs, and every fixed route, has an old URL in the map, and the map
/// sends it to a URL the build serves.
#[test]
fn every_real_docs_page_has_an_old_url_that_lands_on_a_built_page() {
    let Some(site) = real_site() else { return };
    let output = build(&site);
    let landing = |url: &str| {
        let path = url.trim_start_matches('/');
        match path {
            "" => output.get("index.html").is_some(),
            _ => {
                output.get(path).is_some()
                    || output.get(&format!("{path}.html")).is_some()
                    || output.redirects().iter().any(|rule| rule.from == url)
            }
        }
    };
    let docs = wr_site::docs::Docs::load(&site.join("docs")).unwrap();
    let map = wr_site::delivery::old_urls(&docs);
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
        let (_, to) = map
            .iter()
            .find(|(f, _)| *f == from)
            .unwrap_or_else(|| panic!("{from} is not in the old-URL map"));
        assert!(landing(to), "{from} goes to {to}, which the build lacks");
    }
}

/// The build checks the map itself: an old URL whose new home the output lacks fails it.
#[test]
fn the_old_url_check_names_an_old_url_whose_new_home_is_missing() {
    let docs = wr_site::docs::Docs::load(&fixture().join("docs")).unwrap();
    let mut output = build(&fixture());
    assert!(wr_site::delivery::check_old_urls(&docs, &output).is_ok());

    output = Output::default();
    let error = wr_site::delivery::check_old_urls(&docs, &output).unwrap_err();
    assert!(error.0.contains("/workroom/docs/llms.txt"), "{error}");
    assert!(error.0.contains("/workroom/download"), "{error}");
}
