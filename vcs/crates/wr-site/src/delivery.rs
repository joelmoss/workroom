//! How the built site is delivered: the `_headers` file Cloudflare Pages applies (the content
//! security policy, and the Markdown content type), `sitemap.xml` and `robots.txt` for search
//! engines, and the old-URL map that keeps every `codaset.dev/workroom` and `codaset.app/workroom`
//! link working, checked against what the build writes.

use std::collections::BTreeSet;

use askama::Template;

use crate::docs::{Docs, SITE_URL};
use crate::output::Output;
use crate::templates::{Frame, NotFound};
use crate::{Error, docs};

/// Where the social image is served: an Open Graph image is fetched by absolute URL. The file
/// ships with the landing page (`images/workroom-social.png`).
pub const SOCIAL_IMAGE: &str = "/images/workroom-social.png";

/// The content security policy, with no `'unsafe-inline'`: every script and style is a file under
/// `/assets`, and the pages carry no inline code (`tests/chrome.rs` holds them to it).
///
/// - Scripts, styles, fonts and images, which include the SVGs the stylesheets use as CSS masks,
///   come from the site itself. Images may also be `data:` URIs.
/// - Cloudflare Web Analytics injects its beacon into every HTML page and reports from it, so its
///   two origins are allowed for scripts and for connections.
/// - The landing page loads PostHog (`assets/js/landing/posthog.js`): its scripts come from its
///   assets host, and it reports to its ingestion host and fetches its config from both. The
///   project is in PostHog's EU cloud, so these are the EU hosts. Nothing
///   else is allowed. One policy covers every path: Cloudflare Pages joins the headers of every
///   rule that matches, and two policies would both apply, each refusing what the other allows.
const CSP: &str = "default-src 'self'; \
    script-src 'self' https://static.cloudflareinsights.com https://eu-assets.i.posthog.com; \
    style-src 'self'; \
    img-src 'self' data:; \
    font-src 'self'; \
    connect-src 'self' https://cloudflareinsights.com https://eu.i.posthog.com \
    https://eu-assets.i.posthog.com; \
    object-src 'none'; \
    base-uri 'self'; \
    form-action 'self'; \
    frame-ancestors 'none'";

/// The `_headers` file's text.
fn headers() -> String {
    format!(
        "/*\n  \
           Content-Security-Policy: {CSP}\n  \
           X-Content-Type-Options: nosniff\n  \
           Referrer-Policy: strict-origin-when-cross-origin\n  \
           Permissions-Policy: camera=(), microphone=(), geolocation=()\n\
         /*.md\n  \
           Content-Type: text/markdown; charset=utf-8\n"
    )
}

/// Registers `_headers`.
pub fn add_headers(output: &mut Output) -> Result<(), Error> {
    output.add("_headers", headers())
}

/// Registers `404.html`, which Cloudflare Pages serves with a 404 status for any path the site
/// doesn't have. It has no sidebar, and no canonical URL: it is not a page to index.
pub fn add_not_found(output: &mut Output) -> Result<(), Error> {
    let page = NotFound {
        frame: Frame {
            title: "Page not found · Workroom".to_string(),
            description: "There is no page at this address.",
            url: "/404".to_string(),
            nav: &[],
            current: "",
            links: &[],
        },
    }
    .render()
    .map_err(|error| Error::new(format!("render the 404 page: {error}")))?;
    output.add("404.html", page)
}

/// Registers `sitemap.xml`, listing every HTML page the build has so far but the 404 page, and
/// `robots.txt`. It reads the output, so it is added after every page is.
pub fn add_search_files(output: &mut Output) -> Result<(), Error> {
    let urls: BTreeSet<String> = output
        .paths()
        .filter(|path| path.ends_with(".html") && *path != "404.html")
        .map(|path| match path.strip_suffix(".html").unwrap_or(path) {
            "index" => format!("{SITE_URL}/"),
            page => format!("{SITE_URL}/{page}"),
        })
        .collect();
    let mut sitemap = String::from(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n",
    );
    for url in &urls {
        sitemap.push_str(&format!("  <url><loc>{url}</loc></url>\n"));
    }
    sitemap.push_str("</urlset>\n");
    output.add("sitemap.xml", sitemap)?;
    output.add(
        "robots.txt",
        format!("User-agent: *\nAllow: /\n\nSitemap: {SITE_URL}/sitemap.xml\n"),
    )
}

/// The old-URL map: each path the site had under `/workroom` on `codaset.dev` and `codaset.app`,
/// with the path it has now. Those hosts redirect every old URL straight to its new one, in one
/// permanent hop, so the site serves no rule for them; the map is data the build checks
/// ([`check_old_urls`]). It holds the landing page, the download, and every docs page, its
/// Markdown twin, the search index, `llms.txt` and each image.
pub fn old_urls(docs: &Docs) -> Vec<(String, String)> {
    const OLD: &str = "/workroom";
    let mut map = vec![
        (OLD.to_string(), "/".to_string()),
        (format!("{OLD}/download"), "/download".to_string()),
    ];
    for page in &docs.pages {
        let new = page.url();
        map.push((format!("{OLD}{new}"), new.clone()));
        map.push((format!("{OLD}{new}.md"), format!("{new}.md")));
    }
    for fixed in ["llms.txt", "search.json"] {
        let new = format!("{}/{fixed}", docs::BASE_PATH);
        map.push((format!("{OLD}{new}"), new));
    }
    for image in docs.images.keys() {
        let new = format!("{}/images/{image}", docs::BASE_PATH);
        map.push((format!("{OLD}{new}"), new));
    }
    map
}

/// Fails, naming each one, when an old URL's new path is neither a file of `output` (a page is
/// `<path>.html`, `/` is `index.html`) nor one of its redirects. It reads the output, so it runs
/// after every page and redirect is added.
pub fn check_old_urls(docs: &Docs, output: &Output) -> Result<(), Error> {
    let served = |url: &str| match url.trim_start_matches('/') {
        "" => output.get("index.html").is_some(),
        path => {
            output.get(path).is_some()
                || output.get(&format!("{path}.html")).is_some()
                || output.redirects().iter().any(|rule| rule.from == url)
        }
    };
    let lost: Vec<String> = old_urls(docs)
        .into_iter()
        .filter(|(_, new)| !served(new))
        .map(|(old, new)| format!("  {old} -> {new}"))
        .collect();
    if lost.is_empty() {
        Ok(())
    } else {
        Err(Error::new(format!(
            "the old-URL map sends these old URLs to paths the site doesn't serve:\n{}",
            lost.join("\n")
        )))
    }
}
