//! `/`: the landing page, in the site's frame with no sidebar and its section links in the
//! header. Its words and visuals are in `templates/landing.html`, its style in
//! `assets/css/landing.css` and its scripts in `assets/js/landing/`. It reads nothing from the
//! build. It also ships `site/images/` at `/images/`: the social images the pages' Open Graph tags
//! name ([`crate::delivery::SOCIAL_IMAGE`], and the landing page's own).

use std::path::Path;

use askama::Template;

use crate::Error;
use crate::output::Output;
use crate::templates::{Frame, Landing};

const TITLE: &str = "Workroom: the terminal with a worktree for every task";

const DESCRIPTION: &str = "A Mac terminal for running several Claude Code and Codex agents at \
    once. Every task gets its own worktree and terminals that keep running. Free and MIT.";

/// The page's sections the header links to.
const LINKS: &[(&str, &str)] = &[
    ("#how-it-works", "How it works"),
    ("#pricing", "Pricing"),
    ("#faq", "FAQ"),
];

/// Registers the landing page at `/`, and the images under `site/images` at `/images/`.
pub fn add(site: &Path, output: &mut Output) -> Result<(), Error> {
    let page = Landing {
        frame: Frame {
            title: TITLE.to_string(),
            description: DESCRIPTION,
            url: "/".to_string(),
            nav: &[],
            current: "",
            links: LINKS,
        },
    };
    let html = page
        .render()
        .map_err(|error| Error::new(format!("render the landing page: {error}")))?;
    output.page("/", html)?;
    output.add_folder(&site.join("images"), "images")
}
