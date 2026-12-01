//! The site's HTML templates: askama templates under the crate's `templates/` folder, compiled
//! into the generator and checked when it builds, with HTML escaping on by default. Each page
//! template extends `layout.html`, which holds the header, the docs sidebar and the search dialog;
//! a template's data is the struct beside it here.

use askama::Template;

use crate::docs::markdown::Heading;
use crate::docs::{self, NavGroup};

/// What every page's frame needs.
pub struct Frame<'a> {
    /// The `<title>`.
    pub title: String,
    pub description: &'a str,
    /// The page's URL, for its Markdown twin's `<link rel="alternate">`.
    pub url: String,
    /// The sidebar.
    pub nav: &'a [NavGroup],
    /// The name of the page the sidebar marks as current.
    pub current: &'a str,
}

impl Frame<'_> {
    /// The URL of the page called `name`.
    pub fn page_url(&self, name: &str) -> String {
        docs::url(name)
    }
}

/// The 404 page.
#[derive(Template)]
#[template(path = "not_found.html")]
pub struct NotFound<'a> {
    pub frame: Frame<'a>,
}

/// One of the docs home's three ways in.
pub struct Card {
    pub url: String,
    pub title: String,
    pub blurb: &'static str,
}

/// The docs home: the introduction from `pages/index.md`, a large search box, three ways in, and
/// every section of the nav.
#[derive(Template)]
#[template(path = "docs_home.html")]
pub struct DocsHome<'a> {
    pub frame: Frame<'a>,
    pub heading: &'a str,
    pub html: &'a str,
    pub cards: Vec<Card>,
}

/// The landing page at `/`: the site's frame with no sidebar, and the release `/download` offers.
#[derive(Template)]
#[template(path = "landing.html")]
pub struct Landing<'a> {
    pub frame: Frame<'a>,
    pub repo_url: &'a str,
    /// `3.2.0`: in a sentence, "Version 3.2.0" reads better than "v3.2.0".
    pub version: &'a str,
    /// `release` or `prerelease`.
    pub release_kind: &'a str,
}

/// A link to the page before or after this one.
pub struct PagerLink {
    pub url: String,
    pub title: String,
}

/// The day a page last changed, as a machine-readable day and as the reader sees it.
pub struct Updated {
    pub day: String,
    pub long: String,
}

/// A docs page: breadcrumbs, title, the rendered Markdown, its page actions and Previous/Next,
/// with "On this page" beside it.
#[derive(Template)]
#[template(path = "docs_page.html")]
pub struct DocsPage<'a> {
    pub frame: Frame<'a>,
    pub heading: &'a str,
    pub group: Option<&'a str>,
    pub nightly: bool,
    pub badge: String,
    pub html: &'a str,
    pub markdown_url: String,
    pub edit_url: String,
    pub last_updated: Option<Updated>,
    pub previous: Option<PagerLink>,
    pub next: Option<PagerLink>,
    pub toc: Vec<&'a Heading>,
}
