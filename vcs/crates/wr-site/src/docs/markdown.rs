//! One page's Markdown, rendered as `site/docs/README.md` says: GitHub-flavoured Markdown with
//! alerts and `<kbd>`, a ` {nightly}` marker at the end of a heading, relative `.md` links between
//! pages, and images with an optional `.dark` twin.
//!
//! A port of Codaset's `WorkroomDocs::Page`, which rendered with commonmarker 2.10.1: that gem is
//! comrak 0.56.0, so [`options`] is commonmarker's defaults with Codaset's overrides, and every
//! heading's anchor comes out byte for byte as it did on codaset.dev. Shipped builds deep-link
//! to those anchors (the Help menu, the host options), so they must never change.

use std::sync::LazyLock;

use comrak::nodes::{AstNode, NodeValue};
use comrak::{Anchorizer, Arena, Options};
use regex::Regex;

use super::{BASE_PATH, Docs, NIGHTLY_TIP, NIGHTLY_URL, Page};
use crate::contract::clean;

/// A heading's ` {nightly}` marker.
const NIGHTLY: &str = " {nightly}";
static FENCE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^ {0,3}(```|~~~)").expect("FENCE"));
static ATX_HEADING: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^ {0,3}#{1,6}\s").expect("ATX_HEADING"));
static LINK: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(!?)\[([^\]]*)\]\(([^)\s]+)((?:\s+"[^"]*")?)\)"#).expect("LINK")
});
static SCHEME: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(?i)[a-z][a-z0-9+.-]*:").expect("SCHEME"));

/// comrak's options: commonmarker 2.10.1's defaults, with what Codaset set over them. `<kbd>` is
/// the one raw HTML the contract allows, so raw HTML renders; the pages wrap their source lines,
/// so a line break is no `<br>`.
pub fn options() -> Options<'static> {
    let mut options = Options::default();
    options.parse.smart = false;
    options.render.r#unsafe = true;
    options.render.hardbreaks = false;
    options.render.github_pre_lang = true;
    options.render.width = 80;
    options.render.escaped_char_spans = true;
    options.extension.strikethrough = true;
    options.extension.table = true;
    options.extension.autolink = true;
    options.extension.tasklist = true;
    options.extension.header_id_prefix = Some(String::new());
    options.extension.shortcodes = true;
    options.extension.alerts = true;
    options
}

/// One heading of a page.
#[derive(Debug, Clone, PartialEq)]
pub struct Heading {
    /// Its anchor.
    pub id: String,
    /// Its text, without markup or its Nightly marker.
    pub text: String,
    /// 1 to 6.
    pub level: u8,
    /// It ended with ` {nightly}`.
    pub nightly: bool,
}

/// A rendered page.
#[derive(Debug, Clone)]
pub struct Rendered {
    pub html: String,
    /// Every heading, in order.
    pub headings: Vec<Heading>,
}

impl Rendered {
    /// The "On this page" list: every `##` and `###` heading.
    pub fn toc(&self) -> impl Iterator<Item = &Heading> {
        self.headings
            .iter()
            .filter(|heading| matches!(heading.level, 2 | 3))
    }
}

/// What a relative link or image path in a page points at.
#[derive(Debug, PartialEq)]
enum Target {
    /// Another page, by name, and an anchor on it.
    Page(String, Option<String>),
    /// An image, by its path under `images/`.
    Image(String),
}

/// Renders `page`'s Markdown to HTML.
pub fn render(docs: &Docs, page: &Page) -> Rendered {
    let (markdown, flags) = strip_nightly_markers(&page.body);
    let options = options();
    let arena = Arena::new();
    let root = comrak::parse_document(&arena, &markdown, &options);

    // The anchors the HTML formatter gives each heading: the same anchorizer, over the same text,
    // in the same order.
    let mut anchorizer = Anchorizer::new();
    let mut headings = Vec::new();
    let mut flags = flags.into_iter();
    let nodes: Vec<_> = root.descendants().collect();
    for node in nodes {
        let value = node.data().value.clone();
        match value {
            NodeValue::Heading(heading) => {
                let text = node.collect_text();
                let nightly = flags.next().unwrap_or(false);
                headings.push(Heading {
                    id: anchorizer.anchorize(&text),
                    text,
                    level: heading.level,
                    nightly,
                });
                // Text the formatter doesn't count for the anchor; it lands before the heading's
                // own anchor link, as Codaset's did.
                if nightly {
                    let badge = arena.alloc(AstNode::from(NodeValue::HtmlInline(badge())));
                    node.append(badge);
                }
            }
            NodeValue::Link(link) => {
                if let Some(Target::Page(name, anchor)) = target(&page.name, &link.url)
                    && let NodeValue::Link(link) = &mut node.data_mut().value
                {
                    link.url = page_href(&name, anchor.as_deref(), "");
                }
            }
            NodeValue::Image(image) => {
                if let Some(Target::Image(path)) = target(&page.name, &image.url) {
                    let alt = node.collect_text();
                    let html = image_html(docs, &path, &alt, &image.title);
                    let replacement = arena.alloc(AstNode::from(NodeValue::HtmlInline(html)));
                    node.insert_after(replacement);
                    node.detach();
                }
            }
            _ => {}
        }
    }

    let mut html = String::new();
    comrak::format_html(root, &options, &mut html).expect("HTML into a String");
    // Wide tables scroll inside the page rather than widening it.
    let html = html
        .replace("<table>", "<div class=\"table-scroll\"><table>")
        .replace("</table>", "</table></div>");
    Rendered { html, headings }
}

/// The page as Markdown, for its `.md` twin: its title as a heading, its description, then its
/// body with Nightly markers written out. A relative link becomes the site path of what it points
/// at, another page's Markdown twin or an image, since the served URLs don't mirror the folders
/// (`pages/index.md` is `/docs.md`). Code blocks are left as they are.
pub fn twin(page: &Page) -> String {
    let body = map_prose_lines(&page.body, |line| {
        let line = match line
            .strip_suffix('\n')
            .unwrap_or(line)
            .strip_suffix(NIGHTLY)
        {
            Some(heading) if ATX_HEADING.is_match(line) => format!("{heading} (Nightly only)\n"),
            _ => line.to_string(),
        };
        LINK.replace_all(&line, |found: &regex::Captures| {
            let href = &found[3];
            let href = match target(&page.name, href) {
                Some(Target::Page(name, anchor)) => page_href(&name, anchor.as_deref(), ".md"),
                Some(Target::Image(path)) => format!("{BASE_PATH}/images/{path}"),
                None => href.to_string(),
            };
            format!("{}[{}]({href}{})", &found[1], &found[2], &found[4])
        })
        .into_owned()
    });
    let note = if page.nightly {
        "This page describes a feature only in Nightly builds.\n\n"
    } else {
        ""
    };
    format!(
        "# {}\n\n> {}\n\n{note}{}\n",
        page.title,
        page.description,
        body.trim()
    )
}

/// Removes each heading's ` {nightly}` marker before parsing, so it never reaches the anchor,
/// and returns which headings had one, in document order.
fn strip_nightly_markers(markdown: &str) -> (String, Vec<bool>) {
    let mut flags = Vec::new();
    let text = map_prose_lines(markdown, |line| {
        if !ATX_HEADING.is_match(line) {
            return line.to_string();
        }
        let chomped = line.strip_suffix('\n').unwrap_or(line);
        match chomped.strip_suffix(NIGHTLY) {
            Some(heading) => {
                flags.push(true);
                format!("{heading}\n")
            }
            None => {
                flags.push(false);
                line.to_string()
            }
        }
    });
    (text, flags)
}

/// The Markdown with each line outside a fenced code block replaced by `prose`'s result. Each
/// line keeps its `\n`.
fn map_prose_lines(markdown: &str, mut prose: impl FnMut(&str) -> String) -> String {
    let mut fence: Option<String> = None;
    let mut out = String::with_capacity(markdown.len());
    for line in markdown.split_inclusive('\n') {
        if let Some(found) = FENCE.captures(line) {
            // A fence opens a code block and only the same fence closes it.
            let marker = found[1].to_string();
            match &fence {
                None => fence = Some(marker),
                Some(open) if *open == marker => fence = None,
                Some(_) => {}
            }
            out.push_str(line);
        } else if fence.is_some() {
            out.push_str(line);
        } else {
            out.push_str(&prose(line));
        }
    }
    out
}

/// What a relative link or image path in page `name` points at, or None for anything else: a URL,
/// an anchor on this page, a path outside the docs folder.
fn target(name: &str, href: &str) -> Option<Target> {
    if href.starts_with(['#', '/']) || SCHEME.is_match(href) {
        return None;
    }
    let (file, anchor) = match href.split_once('#') {
        Some((file, anchor)) => (file, (!anchor.is_empty()).then(|| anchor.to_string())),
        None => (href, None),
    };
    let dir = match name.rsplit_once('/') {
        Some((group, _)) => format!("pages/{group}"),
        None => "pages".to_string(),
    };
    let path = clean(&format!("{dir}/{file}"));
    if path.starts_with("..") {
        return None;
    }
    if let Some(page) = path
        .strip_prefix("pages/")
        .and_then(|rest| rest.strip_suffix(".md"))
    {
        Some(Target::Page(page.to_string(), anchor))
    } else {
        path.strip_prefix("images/")
            .map(|image| Target::Image(image.to_string()))
    }
}

/// The site URL of page `name`, with `suffix` (`.md` for its twin) and an anchor.
fn page_href(name: &str, anchor: Option<&str>, suffix: &str) -> String {
    let mut href = format!("{}{suffix}", super::url(name));
    if let Some(anchor) = anchor {
        href.push('#');
        href.push_str(anchor);
    }
    href
}

/// The `<img>` for an image of the docs, lazily loaded. With a `.dark` twin beside it, two images
/// rather than `<picture>`: `<picture>` follows only the OS setting, and the site's own
/// light/dark choice must win over it. The stylesheet shows one of the pair.
fn image_html(docs: &Docs, path: &str, alt: &str, title: &str) -> String {
    let img = |src: &str, class: Option<&str>| {
        let mut html = String::from("<img src=\"");
        comrak::html::escape_href(&mut html, &format!("{BASE_PATH}/images/{src}"), false)
            .expect("into a String");
        html.push_str("\" alt=\"");
        comrak::html::escape(&mut html, alt).expect("into a String");
        html.push('"');
        if !title.is_empty() {
            html.push_str(" title=\"");
            comrak::html::escape(&mut html, title).expect("into a String");
            html.push('"');
        }
        html.push_str(" loading=\"lazy\"");
        if let Some(class) = class {
            html.push_str(&format!(" class=\"{class}\""));
        }
        html.push_str(" />");
        html
    };
    let dark = match path.rsplit_once('.') {
        Some((stem, extension)) => format!("{stem}.dark.{extension}"),
        None => format!("{path}.dark"),
    };
    if docs.has_image(&dark) {
        format!(
            "{}{}",
            img(path, Some("light-only")),
            img(&dark, Some("dark-only"))
        )
    } else {
        img(path, None)
    }
}

/// The badge a Nightly heading carries.
pub fn badge() -> String {
    format!(
        "<a class=\"nightly-badge\" href=\"{NIGHTLY_URL}\"><span>Nightly</span><span \
         class=\"nightly-tip\" role=\"tooltip\">{NIGHTLY_TIP}</span></a>"
    )
}
