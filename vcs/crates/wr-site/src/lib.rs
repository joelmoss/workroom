//! The site's generator (ADR 0085): builds the `site/` folder into static files for
//! workroom.computer, checks the docs' format contract, and serves a preview.
//!
//! The pieces, each a module of its own so that features land beside each other:
//!
//! - [`build()`] is the one list of what a build writes. A feature adds itself there as one call
//!   that registers its files with [`output::Output`].
//! - [`download`] writes `/download` as a redirect to the newest installer in the release appcast.
//! - [`delivery`] is how the site is served: `_headers` (the CSP), the sitemap, `robots.txt` and
//!   the old-URL map (each old `/workroom/...` path and its new home), which the build checks.
//! - [`landing`] writes the landing page at `/`, naming the release `/download` offers.
//! - [`output`] is the single place files are registered: one path, one file, and one writer.
//! - [`docs`] is the docs' model (`nav.yml`, pages and their front matter, images), with
//!   [`docs::markdown`] rendering a page's Markdown and [`docs::pages`] writing the docs pages.
//! - [`templates`] holds the HTML templates (`templates/*.html`, compiled in by askama).
//! - [`contract`] is the docs' format contract (`site/README.md`) and its Nightly check,
//!   which `make docs-check` runs.
//! - [`preview`] serves a build locally and rebuilds it on save (`make site-preview`).

pub mod build;
pub mod contract;
pub mod delivery;
pub mod docs;
pub mod download;
pub mod landing;
pub mod output;
pub mod preview;
pub mod templates;

pub use build::build;
pub use download::Appcast;

/// What a build reads from outside the repo.
#[derive(Clone, Debug, Default)]
pub struct Settings {
    /// Where the release appcast comes from: the real feed unless told otherwise.
    pub appcast: Appcast,
}

impl Settings {
    /// The environment's choice: `WR_SITE_APPCAST` names an appcast https URL or file, for a build
    /// with no network (`make site-preview`, a fork PR's CI).
    pub fn from_env() -> Result<Settings, Error> {
        match std::env::var("WR_SITE_APPCAST") {
            Ok(source) if !source.is_empty() => Ok(Settings {
                appcast: Appcast::from_source(&source)?,
            }),
            _ => Ok(Settings::default()),
        }
    }
}

/// Why a build failed: a page the generator can't read or render, or a file it can't write.
#[derive(Debug)]
pub struct Error(pub String);

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

impl Error {
    pub(crate) fn new(message: impl Into<String>) -> Error {
        Error(message.into())
    }
}

/// The GitHub repository the site, its "Edit on GitHub" links and its Nightly badges point at.
pub const REPO_URL: &str = "https://github.com/joelmoss/workroom";
