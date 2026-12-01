//! `/`: the landing page, in the site's frame with no sidebar. Its words and scenes are in
//! `templates/landing.html`, its style and motion in `assets/css/landing.css` and
//! `assets/js/landing.js`. All it reads from the build is the release `/download` offers, whose
//! version and channel the page states. It also ships `site/images/` at `/images/`: the social
//! image every page's Open Graph tags name ([`crate::delivery::SOCIAL_IMAGE`]).

use std::path::Path;

use askama::Template;

use crate::download::Release;
use crate::output::Output;
use crate::templates::{Frame, Landing};
use crate::{Error, REPO_URL};

const TITLE: &str = "Workroom — open source development environment and terminal multiplexer";

const DESCRIPTION: &str = "Workroom is an open source development environment and terminal \
    multiplexer for the modern software builder. Fast, native, feature-rich, and persistent - \
    it's designed to be the beating heart of all the software you create. Free and open source.";

/// Registers the landing page at `/`, and the images under `site/images` at `/images/`.
pub fn add(site: &Path, release: &Release, output: &mut Output) -> Result<(), Error> {
    let page = Landing {
        frame: Frame {
            title: TITLE.to_string(),
            description: DESCRIPTION,
            url: "/".to_string(),
            nav: &[],
            current: "",
        },
        repo_url: REPO_URL,
        version: release.version.trim_start_matches('v'),
        release_kind: if release.prerelease {
            "prerelease"
        } else {
            "release"
        },
    };
    let html = page
        .render()
        .map_err(|error| Error::new(format!("render the landing page: {error}")))?;
    output.page("/", html)?;
    output.add_folder(&site.join("images"), "images")
}
