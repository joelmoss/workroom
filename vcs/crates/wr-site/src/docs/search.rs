//! The docs' search index, `/docs/search.json`: one entry per heading section of every page, so a
//! hit opens the page at the heading that matched. The browser builds a MiniSearch index from it
//! (`site/assets/docs-search.js`); the field names are the ones that script reads.

use serde_json::json;

use super::{Docs, markdown};
use crate::Error;
use crate::output::Output;

/// Registers `docs/search.json` with `output`.
pub fn add(docs: &Docs, output: &mut Output) -> Result<(), Error> {
    let mut entries = Vec::new();
    for page in &docs.pages {
        for section in markdown::render(docs, page).sections {
            let url = match &section.anchor {
                Some(anchor) => format!("{}#{anchor}", page.url()),
                None => page.url(),
            };
            entries.push(json!({
                "url": url,
                "page": page.title,
                "heading": section.heading,
                "text": section.text,
            }));
        }
    }
    let index = serde_json::to_string(&entries)
        .map_err(|error| Error::new(format!("write the search index: {error}")))?;
    output.add("docs/search.json", index)
}
