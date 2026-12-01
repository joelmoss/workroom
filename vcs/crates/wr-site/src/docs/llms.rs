//! `/docs/llms.txt` (<https://llmstxt.org>): every page in nav order, each linking to its Markdown
//! twin, for the language models that read the docs.

use super::{Docs, SITE_URL};
use crate::Error;
use crate::output::Output;

/// Registers `docs/llms.txt` with `output`.
pub fn add(docs: &Docs, output: &mut Output) -> Result<(), Error> {
    let home = docs
        .page("index")
        .ok_or_else(|| Error::new("the docs have no index page"))?;
    let mut lines = vec![
        "# Workroom".to_string(),
        String::new(),
        format!("> {}", home.description),
        String::new(),
        format!("- [{}]({SITE_URL}{}.md)", home.title, home.url()),
        String::new(),
    ];
    for group in &docs.nav {
        lines.push(format!("## {}", group.title));
        lines.push(String::new());
        for entry in &group.entries {
            let page = docs.page(&entry.page).ok_or_else(|| {
                Error::new(format!("the nav lists a missing page {}", entry.page))
            })?;
            lines.push(format!(
                "- [{}]({SITE_URL}{}.md): {}",
                page.title,
                page.url(),
                page.description
            ));
        }
        lines.push(String::new());
    }
    output.add("docs/llms.txt", lines.join("\n"))
}
