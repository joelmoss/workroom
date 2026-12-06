//! Writes the docs: every page as HTML at its URL (`/docs`, `/docs/<group>/<page>`) with its
//! Markdown twin beside it (`/docs.md`, `/docs/<group>/<page>.md`), and every image under
//! `/docs/images/`.

use askama::Template;

use super::markdown::{self, Rendered};
use super::{BASE_PATH, Docs, Page};
use crate::Error;
use crate::output::Output;
use crate::templates::{Card, DocsHome, DocsPage, Frame, PagerLink, Updated};

/// The docs home's three ways in.
const CARDS: &[(&str, &str)] = &[
    (
        "get-started/install",
        "Download the app, or install the CLI on its own.",
    ),
    (
        "get-started/your-first-workroom",
        "From adding a project to a merged pull request, in ten minutes.",
    ),
    (
        "guides/prepare-a-project",
        "Scripts, local files and a run command, so every workroom is ready.",
    ),
];

/// Registers every docs page, twin and image with `output`.
pub fn add(docs: &Docs, output: &mut Output) -> Result<(), Error> {
    for page in &docs.pages {
        let rendered = markdown::render(docs, page);
        let html = if page.name == "index" {
            home(docs, page, &rendered)
        } else {
            show(docs, page, &rendered)
        }
        .map_err(|error| Error::new(format!("render pages/{}.md: {error}", page.name)))?;
        let url = page.url();
        output.page(&url, html)?;
        output.add(
            format!("{}.md", url.trim_start_matches('/')),
            markdown::twin(page),
        )?;
    }
    for (path, file) in &docs.images {
        let content = std::fs::read(file)
            .map_err(|error| Error::new(format!("read {}: {error}", file.display())))?;
        output.add(
            format!("{}/images/{path}", BASE_PATH.trim_start_matches('/')),
            content,
        )?;
    }
    Ok(())
}

fn frame<'a>(docs: &'a Docs, page: &'a Page, title: String) -> Frame<'a> {
    Frame {
        title,
        description: &page.description,
        url: page.url(),
        nav: &docs.nav,
        current: &page.name,
        links: &[],
    }
}

fn home(docs: &Docs, page: &Page, rendered: &Rendered) -> askama::Result<String> {
    let cards = CARDS
        .iter()
        .filter_map(|(name, blurb)| {
            docs.entries()
                .find(|(_, entry)| entry.page == *name)
                .map(|(_, entry)| Card {
                    url: super::url(name),
                    title: entry.title.clone(),
                    blurb,
                })
        })
        .collect();
    DocsHome {
        frame: frame(docs, page, "Workroom docs".to_string()),
        heading: &page.title,
        html: &rendered.html,
        cards,
    }
    .render()
}

fn show(docs: &Docs, page: &Page, rendered: &Rendered) -> askama::Result<String> {
    let pager = |step| {
        docs.neighbour(&page.name, step).map(|entry| PagerLink {
            url: super::url(&entry.page),
            title: entry.title.clone(),
        })
    };
    DocsPage {
        frame: frame(docs, page, format!("{} · Workroom docs", page.title)),
        heading: &page.title,
        group: docs.group_of(&page.name),
        nightly: page.nightly,
        badge: markdown::badge(),
        html: &rendered.html,
        markdown_url: format!("{}.md", page.url()),
        edit_url: page.edit_url(),
        last_updated: page.last_updated.as_ref().map(|day| Updated {
            day: day.clone(),
            long: super::long_date(day),
        }),
        previous: pager(-1),
        next: pager(1),
        toc: rendered.toc().collect(),
    }
    .render()
}
