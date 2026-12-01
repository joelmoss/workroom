//! What a build writes: one call per feature, each registering its files with [`Output`]. A new
//! part of the site (the landing page, `/download`, headers, the 404 page) adds one line here and
//! a module of its own.

use std::path::Path;

use crate::delivery;
use crate::docs::{self, Docs};
use crate::download;
use crate::landing;
use crate::output::Output;
use crate::{Error, Settings};

/// Builds the site whose source is `site` (the repo's `site/` folder): its docs from `site/docs`
/// and its static files from `site/assets`. `settings` says where the build reads what is not in
/// the repo (the release appcast).
pub fn build(site: &Path, settings: &Settings) -> Result<Output, Error> {
    let mut output = Output::default();
    let docs = Docs::load(&site.join("docs"))?;
    docs::pages::add(&docs, &mut output)?;
    docs::search::add(&docs, &mut output)?;
    docs::llms::add(&docs, &mut output)?;
    output.add_folder(&site.join("assets"), "assets")?;
    // Read once: `/download` and the landing page name the same release.
    let release = download::latest(&settings.appcast.read()?)?;
    download::add(&release, &mut output)?;
    landing::add(site, &release, &mut output)?;
    delivery::add_headers(&mut output)?;
    delivery::add_not_found(&mut output)?;
    // After every page: the sitemap lists what the build wrote, and every old URL must land on it.
    delivery::add_search_files(&mut output)?;
    delivery::check_old_urls(&docs, &output)?;
    Ok(output)
}
