//! Syntax highlighting of fenced code, done at build time with syntect into CSS classes: a span's
//! class names say what the text is (`hl-string`, `hl-comment`), and the stylesheet colours them
//! from the site's tokens, so a theme change never rebuilds a page. Nothing here writes a colour
//! or a `style` attribute, which the site's CSP would refuse.
//!
//! Only the languages the docs use have a grammar: shell and JSON. Anything else (`text`, a
//! dotfile, a fence with no language) is escaped and left plain.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;
use std::sync::LazyLock;

use comrak::adapters::{SyntaxHighlightMeta, SyntaxHighlighterAdapter};
use syntect::html::{ClassStyle, ClassedHTMLGenerator};
use syntect::parsing::SyntaxSet;
use syntect::util::LinesWithEndings;

/// Prefixes every class, so they can't meet a class of the page's own.
const PREFIX: &str = "hl-";

static SYNTAXES: LazyLock<SyntaxSet> = LazyLock::new(SyntaxSet::load_defaults_newlines);

/// The syntect token of the grammar a fence's language uses, if the docs have one.
fn grammar(lang: &str) -> Option<&'static str> {
    match lang {
        "sh" | "bash" | "shell" | "zsh" => Some("bash"),
        "json" => Some("json"),
        _ => None,
    }
}

/// comrak's code-fence highlighter: `<pre class="highlight">` around the highlighted code.
pub struct Highlighter;

impl SyntaxHighlighterAdapter for Highlighter {
    fn write_highlighted(
        &self,
        output: &mut dyn fmt::Write,
        highlight: &SyntaxHighlightMeta<'_>,
    ) -> fmt::Result {
        let code = highlight.code;
        let syntax = grammar(highlight.lang).and_then(|token| SYNTAXES.find_syntax_by_token(token));
        let Some(syntax) = syntax else {
            return comrak::html::escape(output, code);
        };
        let mut html = ClassedHTMLGenerator::new_with_class_style(
            syntax,
            &SYNTAXES,
            ClassStyle::SpacedPrefixed { prefix: PREFIX },
        );
        for line in LinesWithEndings::from(code) {
            if html
                .parse_html_for_line_which_includes_newline(line)
                .is_err()
            {
                // A line the grammar can't parse: the block is plain rather than half coloured.
                return comrak::html::escape(output, code);
            }
        }
        output.write_str(&html.finalize())
    }

    fn write_pre_tag(
        &self,
        output: &mut dyn fmt::Write,
        _highlight: &SyntaxHighlightMeta<'_>,
        attributes: BTreeMap<&str, Cow<'_, str>>,
    ) -> fmt::Result {
        output.write_str("<pre")?;
        write_attributes(output, attributes)?;
        output.write_str(" class=\"highlight\">")
    }

    fn write_code_tag(
        &self,
        output: &mut dyn fmt::Write,
        _highlight: &SyntaxHighlightMeta<'_>,
        attributes: BTreeMap<&str, Cow<'_, str>>,
    ) -> fmt::Result {
        output.write_str("<code")?;
        write_attributes(output, attributes)?;
        output.write_str(">")
    }
}

/// comrak's own attributes (`lang`, `data-meta`), in the map's (name) order.
fn write_attributes(
    output: &mut dyn fmt::Write,
    attributes: BTreeMap<&str, Cow<'_, str>>,
) -> fmt::Result {
    for (name, value) in attributes {
        write!(output, " {name}=\"")?;
        comrak::html::escape(output, &value)?;
        output.write_str("\"")?;
    }
    Ok(())
}
