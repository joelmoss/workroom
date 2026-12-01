//! What a build writes: one call per feature, each registering its files with [`Output`]. A new
//! part of the site (the landing page, `/download`, headers, the 404 page) adds one line here and
//! a module of its own.

use std::path::Path;

use crate::Error;
use crate::docs::{self, Docs};
use crate::output::Output;

/// Builds the site whose source is `site` (the repo's `site/` folder): its docs from `site/docs`
/// and its static files from `site/assets`.
pub fn build(site: &Path) -> Result<Output, Error> {
    let mut output = Output::default();
    let docs = Docs::load(&site.join("docs"))?;
    docs::pages::add(&docs, &mut output)?;
    output.add_folder(&site.join("assets"), "assets")?;
    Ok(output)
}
