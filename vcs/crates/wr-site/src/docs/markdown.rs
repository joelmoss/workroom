//! One page's Markdown, rendered as `site/README.md` says: GitHub-flavoured Markdown with
//! alerts and `<kbd>`, a ` {nightly}` marker at the end of a heading, relative `.md` links between
//! pages, and images with an optional `.dark` twin.
//!
//! It renders with comrak 1.4.0 and the [`options`] below, which give every heading the anchor it
//! had on the old site at codaset.dev, byte for byte. Shipped builds deep-link to those anchors
//! (the Help menu, the host options), and the old URLs redirect here with their fragment, so the
//! anchors must never change: `tests/build.rs` pins them.

use std::sync::LazyLock;

use comrak::nodes::{AstNode, NodeValue};
use comrak::{Anchorizer, Arena, Options};
use regex::Regex;

use super::highlight::Highlighter;
use super::{BASE_PATH, Docs, NIGHTLY_TIP, NIGHTLY_URL, Page};
use crate::contract::{ASIDE, ASIDE_END, OLD_ANCHOR, clean};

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

/// comrak's options, each set here rather than left to comrak's defaults, since they fix the
/// output the anchors and the pages depend on. `<kbd>` is the one raw HTML the contract allows,
/// so raw HTML renders; the pages wrap their source lines, so a line break is no `<br>`.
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

/// One part of a page for the search: the text under a `##` to `####` heading, or the text before
/// the first one.
#[derive(Debug, Clone, PartialEq)]
pub struct Section {
    /// The heading's text; none for the text before the first heading.
    pub heading: Option<String>,
    /// The heading's anchor, so a hit opens the page there.
    pub anchor: Option<String>,
    /// The plain text of its blocks: no markup, code included, whitespace collapsed.
    pub text: String,
}

/// A rendered page.
#[derive(Debug, Clone)]
pub struct Rendered {
    pub html: String,
    /// Every heading, in order.
    pub headings: Vec<Heading>,
    /// The page split at each `##` to `####` heading, for search.
    pub sections: Vec<Section>,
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
    let options = options();
    let arena = Arena::new();
    let root = comrak::parse_document(&arena, &page.body, &options);
    let lines: Vec<&str> = page.body.lines().collect();

    // The anchors the HTML formatter gives each heading: the same anchorizer, over the same text,
    // in the same order.
    let mut anchorizer = Anchorizer::new();
    let mut headings = Vec::new();
    let nodes: Vec<_> = root.descendants().collect();
    for node in nodes {
        let value = node.data().value.clone();
        match value {
            NodeValue::Strikethrough(_) => {
                // GitHub-flavoured Markdown strikes through single tildes too, but a page's
                // `~/dev/…` paths are text: only `~~` strikes through.
                let start = node.data().sourcepos.start;
                let double = lines
                    .get(start.line.wrapping_sub(1))
                    .and_then(|line| line.as_bytes().get(start.column.wrapping_sub(1)..))
                    .is_some_and(|rest| rest.starts_with(b"~~"));
                if !double {
                    let tilde = || arena.alloc(AstNode::from(NodeValue::Text("~".into())));
                    node.insert_before(tilde());
                    while let Some(child) = node.first_child() {
                        node.insert_before(child);
                    }
                    node.insert_before(tilde());
                    node.detach();
                }
            }
            NodeValue::Heading(heading) => {
                // The ` {nightly}` marker ends the heading's last text; it is stripped before the
                // anchor is made, so it never reaches the anchor.
                let nightly =
                    node.last_child()
                        .is_some_and(|last| match &mut last.data_mut().value {
                            NodeValue::Text(text) if text.ends_with(NIGHTLY) => {
                                let kept = text.len() - NIGHTLY.len();
                                *text = text[..kept].to_string().into();
                                true
                            }
                            _ => false,
                        });
                let text = node.collect_text();
                headings.push(Heading {
                    id: anchorizer.anchorize(&text),
                    text,
                    level: heading.level,
                    nightly,
                });
                // Text the formatter doesn't count for the anchor; it lands before the heading's
                // own anchor link.
                if nightly {
                    let badge = arena.alloc(AstNode::from(NodeValue::HtmlInline(badge())));
                    node.append(badge);
                }
            }
            NodeValue::HtmlBlock(block) => {
                let comment = block.literal.trim_end();
                let html = if let Some(old) = OLD_ANCHOR.captures(comment) {
                    // An anchor the page used to have: an element with its id, where it was.
                    Some(format!("<span id=\"{}\"></span>\n", &old[1]))
                } else if let Some(aside) = ASIDE.captures(comment) {
                    let mut title = String::new();
                    comrak::html::escape(&mut title, &aside[1]).expect("into a String");
                    Some(format!(
                        "<details class=\"aside\">\n<summary>{title}</summary>\n"
                    ))
                } else {
                    (comment == ASIDE_END).then(|| "</details>\n".to_string())
                };
                if let Some(html) = html
                    && let NodeValue::HtmlBlock(block) = &mut node.data_mut().value
                {
                    block.literal = html;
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

    let sections = sections(root, &headings);

    let mut plugins = comrak::options::Plugins::default();
    plugins.render.codefence_syntax_highlighter = Some(&Highlighter);
    let mut html = String::new();
    comrak::format_html_with_plugins(root, &options, &mut html, &plugins)
        .expect("HTML into a String");
    // Wide tables scroll inside the page rather than widening it.
    let html = html
        .replace("<table>", "<div class=\"table-scroll\"><table>")
        .replace("</table>", "</table></div>");
    Rendered {
        html,
        headings,
        sections,
    }
}

/// The page's top-level blocks grouped under their `##` to `####` headings. A heading's anchor is
/// the one the HTML gives it: `headings` lists every heading in document order, and a top-level
/// heading is found in the document by that same order.
fn sections<'a>(root: &'a AstNode<'a>, headings: &[Heading]) -> Vec<Section> {
    let mut seen: usize = 0;
    let mut sections = vec![Section {
        heading: None,
        anchor: None,
        text: String::new(),
    }];
    for node in root.descendants() {
        let is_heading = matches!(node.data().value, NodeValue::Heading(_));
        if is_heading {
            seen += 1;
        }
        let top_level = node
            .parent()
            .is_some_and(|parent| std::ptr::eq(parent, root));
        if !top_level {
            continue;
        }
        match (&node.data().value, headings.get(seen.wrapping_sub(1))) {
            (NodeValue::Heading(heading), Some(found)) if (2..=4).contains(&heading.level) => {
                sections.push(Section {
                    heading: Some(found.text.trim().to_string()),
                    anchor: Some(found.id.clone()),
                    text: String::new(),
                });
            }
            _ => {
                let text = &mut sections.last_mut().expect("a first section").text;
                plain_text(node, text);
                text.push(' ');
            }
        }
    }
    for section in &mut sections {
        section.text = section
            .text
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
    }
    sections.retain(|section| section.heading.is_some() || !section.text.is_empty());
    sections
}

/// The text a reader sees in `node`, as the search indexes it: raw HTML tags dropped (`<kbd>`'s
/// key stays), code blocks included, and a space between blocks and lines.
fn plain_text<'a>(node: &'a AstNode<'a>, out: &mut String) {
    match &node.data().value {
        NodeValue::Text(text) => out.push_str(text),
        NodeValue::Code(code) => out.push_str(&code.literal),
        NodeValue::CodeBlock(block) => {
            out.push_str(&block.literal);
            out.push(' ');
        }
        NodeValue::SoftBreak | NodeValue::LineBreak => out.push(' '),
        NodeValue::Alert(alert) => {
            // The title the page shows ("Note", "Warning") is part of what a reader sees.
            out.push_str(
                alert
                    .title
                    .as_deref()
                    .unwrap_or_else(|| alert.alert_type.default_title()),
            );
            out.push(' ');
            for child in node.children() {
                plain_text(child, out);
            }
        }
        NodeValue::HtmlInline(_) | NodeValue::HtmlBlock(_) => {}
        value => {
            for child in node.children() {
                plain_text(child, out);
            }
            if value.block() {
                out.push(' ');
            }
        }
    }
}

/// The page as Markdown, for its `.md` twin: its title as a heading, its description, then its
/// body with Nightly markers and asides' titles written out. A relative link becomes the site path
/// of what it points at, another page's Markdown twin or an image, since the served URLs don't
/// mirror the folders (`pages/index.md` is `/docs.md`). Code blocks are left as they are.
pub fn twin(page: &Page) -> String {
    let body = map_prose_lines(&page.body, |line| {
        if let Some(aside) = ASIDE.captures(line.trim_end()) {
            return format!("**{}**\n", &aside[1]);
        }
        if line.trim_end() == ASIDE_END {
            return String::new();
        }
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

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    use super::*;

    fn rendered(body: &str) -> Rendered {
        let docs = Docs {
            root: PathBuf::new(),
            nav: Vec::new(),
            pages: Vec::new(),
            images: BTreeMap::new(),
        };
        let page = Page {
            name: "index".to_string(),
            title: "T".to_string(),
            description: "D".to_string(),
            nightly: false,
            body: body.to_string(),
            last_updated: None,
        };
        render(&docs, &page)
    }

    #[test]
    fn a_nightly_marker_belongs_to_its_own_heading_wherever_that_sits() {
        let out = rendered(
            "## Before\n\n> [!NOTE]\n> ### Inside {nightly}\n\n- ### Listed\n\n## After {nightly}\n\n## Last\n",
        );
        let flagged: Vec<(&str, bool)> = out
            .headings
            .iter()
            .map(|heading| (heading.text.as_str(), heading.nightly))
            .collect();
        assert_eq!(
            flagged,
            [
                ("Before", false),
                ("Inside", true),
                ("Listed", false),
                ("After", true),
                ("Last", false),
            ]
        );
        assert_eq!(out.html.matches("nightly-badge").count(), 2, "{}", out.html);
        assert!(!out.html.contains("{nightly}"), "{}", out.html);
        assert!(out.html.contains("id=\"after\""), "{}", out.html);
    }

    #[test]
    fn an_old_anchor_lands_at_the_heading_below_it_and_changes_nothing_else() {
        let plain = rendered("Text.\n\n<!-- stable -->\n## New {nightly}\n\nMore.\n");
        let out = rendered(
            "Text.\n\n<!-- anchor: old -->\n<!-- anchor: older -->\n<!-- stable -->\n## New \
             {nightly}\n\nMore.\n\n```md\n<!-- anchor: code -->\n```\n",
        );
        let at = |needle: &str| {
            out.html
                .find(needle)
                .unwrap_or_else(|| panic!("no {needle} in {}", out.html))
        };
        assert!(at("Text.") < at("<span id=\"old\"></span>"));
        assert!(at("<span id=\"old\"></span>") < at("<span id=\"older\"></span>"));
        assert!(at("<span id=\"older\"></span>") < at("<h2 id=\"new\">"));
        assert!(!out.html.contains("<span id=\"code\">"), "{}", out.html);
        assert_eq!(out.headings, plain.headings);
        assert_eq!(out.sections[0], plain.sections[0]);
        assert_eq!(out.sections[1].anchor.as_deref(), Some("new"));
    }

    #[test]
    fn an_aside_opens_on_its_title_and_reads_in_place_as_markdown() {
        let body = "## A\n\nText.\n\n<!-- aside: Tom & <co> -->\n\nMore, **bold**.\n\n\
                    <!-- /aside -->\n\nAfter.\n";
        // `<` is refused by the contract, so the marker is left as a comment.
        assert!(!rendered(body).html.contains("<details"));
        let body = body.replace("<co>", "co");
        let out = rendered(&body);
        assert!(
            out.html.contains(
                "<details class=\"aside\">\n<summary>Tom &amp; co</summary>\n<p>More, \
                 <strong>bold</strong>.</p>\n</details>\n<p>After.</p>"
            ),
            "{}",
            out.html
        );
        assert_eq!(out.sections[0].text, "Text. More, bold. After.");
        let page = Page {
            name: "index".to_string(),
            title: "T".to_string(),
            description: "D".to_string(),
            nightly: false,
            body,
            last_updated: None,
        };
        let twin = twin(&page);
        assert!(
            twin.contains("Text.\n\n**Tom & co**\n\nMore, **bold**.\n\n\nAfter."),
            "{twin}"
        );
    }

    #[test]
    fn a_single_tilde_is_text_and_a_double_tilde_strikes_through() {
        let out = rendered(
            "such as **zsh ~/dev/workroom**, **vim ~/dev/workroom/macapp** or **zsh ~**, with \
             your home as **~**, then ~~drop~~ it.\n",
        );
        assert_eq!(out.html.matches("<del>").count(), 1, "{}", out.html);
        assert!(out.html.contains("<del>drop</del>"), "{}", out.html);
    }
}
