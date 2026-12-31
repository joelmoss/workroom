//! Every URL the docs have published, so none stops working (`site/README.md`, "Published URLs").
//!
//! `site/docs/urls.txt` lists each page and each heading's anchor. It only grows: [`update`]
//! (`make docs-urls`) adds what is new and keeps the rest. The contract's check fails when it is out
//! of date, and when a URL on it leads nowhere: a page needs a redirect in
//! `site/docs/redirects.yml`, and an anchor an old-anchor line (`<!-- anchor: … -->`) on its page,
//! since a server never sees a fragment and so can't redirect one.

use std::collections::{BTreeMap, BTreeSet};
use std::io::ErrorKind;
use std::path::Path;

use crate::Error;
use crate::contract::{self, yaml};
use crate::docs::{BASE_PATH, url};
use crate::output::Output;

const LIST: &str = "urls.txt";
const REDIRECTS: &str = "redirects.yml";
const HEADER: &str = "\
# Every page and heading anchor the docs have published. `make docs-urls` adds the new ones.
# Never remove one that has reached master: links to it are out there (site/README.md).
";

/// A page that is gone, and where its URL leads now.
#[derive(Debug, PartialEq)]
pub struct Redirect {
    /// The old page's name: its path under `pages/` without `.md`.
    pub from: String,
    /// The name of the page that took its place.
    pub to: String,
    /// The heading of that page to land on. Without one, a link's own anchor carries over.
    pub anchor: Option<String>,
}

/// The redirects of the docs under `dir`; none without a `redirects.yml`.
pub fn redirects(dir: &Path) -> Result<Vec<Redirect>, String> {
    let Some(src) = read(dir, REDIRECTS)? else {
        return Ok(Vec::new());
    };
    yaml::list(&src)
        .map_err(|why| format!("{REDIRECTS}: {why}"))?
        .iter()
        .map(|entry| {
            if let Some(key) = contract::unknown_keys(entry, &["from", "to"]).first() {
                return Err(format!("{REDIRECTS}: {key} is not a key; from and to are"));
            }
            let (Some(from), Some(to)) =
                (contract::text(entry, "from"), contract::text(entry, "to"))
            else {
                return Err(format!("{REDIRECTS}: every redirect needs a from and a to"));
            };
            let (to, anchor) = match to.split_once('#') {
                Some((to, anchor)) => (to, Some(anchor.to_string())),
                None => (to, None),
            };
            Ok(Redirect {
                from: from.to_string(),
                to: to.to_string(),
                anchor,
            })
        })
        .collect()
}

/// Registers each redirect with `output`, for the page and for its Markdown twin.
pub fn add_redirects(dir: &Path, output: &mut Output) -> Result<(), Error> {
    for redirect in redirects(dir).map_err(Error::new)? {
        let (from, to) = (url(&redirect.from), url(&redirect.to));
        let landing = match &redirect.anchor {
            Some(anchor) => format!("{to}#{anchor}"),
            None => to.clone(),
        };
        output.redirect(&from, &landing, 301)?;
        output.redirect(&format!("{from}.md"), &format!("{to}.md"), 301)?;
    }
    Ok(())
}

/// Adds the URLs of the docs under `dir` that its list lacks, and says how many.
pub fn update(dir: &Path) -> Result<usize, String> {
    let mut listed = listed(dir)?.unwrap_or_default();
    let before = listed.len();
    listed.extend(served(&contract::pages(dir, &mut Vec::new())));
    let path = dir.join(LIST);
    std::fs::write(&path, text(&listed))
        .map_err(|error| format!("write {}: {error}", path.display()))?;
    Ok(listed.len() - before)
}

/// Every redirect that is wrong, every URL of `pages` the list lacks, and every listed URL that
/// leads nowhere now.
pub(crate) fn check(dir: &Path, pages: &BTreeMap<String, contract::Page>) -> Vec<String> {
    let mut problems = Vec::new();
    let redirects = redirects(dir).unwrap_or_else(|why| {
        problems.push(why);
        Vec::new()
    });
    let mut moved: BTreeMap<String, &Redirect> = BTreeMap::new();
    for redirect in &redirects {
        let Redirect { from, to, anchor } = redirect;
        if from.contains('#') {
            problems.push(format!(
                "{REDIRECTS}: {from:?}: only a page can redirect; keep an old anchor with \
                 <!-- anchor: … --> on its page"
            ));
            continue;
        }
        if pages.contains_key(from) {
            problems.push(format!("{REDIRECTS}: {from:?} is still a page"));
        }
        match (pages.get(to), anchor) {
            (None, _) => problems.push(format!("{REDIRECTS}: {from:?} goes to {to:?}, no page")),
            (Some(page), Some(anchor)) if !page.anchors.contains(anchor) => problems.push(format!(
                "{REDIRECTS}: {from:?} goes to #{anchor}, which no heading of {to:?} has"
            )),
            _ => {}
        }
        if moved.insert(url(from), redirect).is_some() {
            problems.push(format!("{REDIRECTS}: {from:?} is redirected twice"));
        }
    }

    let listed = match listed(dir) {
        Ok(Some(listed)) => listed,
        Ok(None) => {
            problems.push(format!("{LIST} is missing; run `make docs-urls`"));
            return problems;
        }
        Err(why) => {
            problems.push(why);
            return problems;
        }
    };
    for new in served(pages).difference(&listed) {
        problems.push(format!("{LIST} lacks {new}; run `make docs-urls`"));
    }
    // A page that is gone is one problem, not one for each of its anchors.
    let mut gone: BTreeSet<&str> = BTreeSet::new();
    let by_url: BTreeMap<String, &contract::Page> =
        pages.iter().map(|(name, page)| (url(name), page)).collect();
    for old in &listed {
        let (path, anchor) = match old.split_once('#') {
            Some((path, anchor)) => (path, Some(anchor)),
            None => (old.as_str(), None),
        };
        let page = match (by_url.get(path), moved.get(path)) {
            (Some(page), _) => *page,
            (None, Some(redirect)) => match pages.get(&redirect.to) {
                // The redirect's own anchor replaces the link's.
                Some(page) if redirect.anchor.is_none() => page,
                _ => continue,
            },
            (None, None) => {
                if gone.insert(path) {
                    problems.push(format!(
                        "{path} is published but no longer a page: say where it went in {REDIRECTS}"
                    ));
                }
                continue;
            }
        };
        if let Some(anchor) = anchor
            && !page.anchors.contains(anchor)
            && !page.old_anchors.contains(anchor)
        {
            let place = match moved.get(path) {
                Some(redirect) => format!("pages/{}.md, where {path} redirects", redirect.to),
                None => "that page".to_string(),
            };
            problems.push(format!(
                "{old} is published but no longer a heading: put <!-- anchor: {anchor} --> above \
                 the heading that took its place, on {place} (a page `make docs-cli` writes gets it \
                 from its generator, vcs/crates/workroomd/src/commands/docs.rs)"
            ));
        }
    }
    problems
}

/// Every URL `pages` serve: each page, and each of its headings.
fn served(pages: &BTreeMap<String, contract::Page>) -> BTreeSet<String> {
    pages
        .iter()
        .flat_map(|(name, page)| {
            let url = url(name);
            let anchors: Vec<String> = page
                .anchors
                .iter()
                .map(|anchor| format!("{url}#{anchor}"))
                .collect();
            std::iter::once(url).chain(anchors)
        })
        .collect()
}

/// The URLs on the list, or None without one.
fn listed(dir: &Path) -> Result<Option<BTreeSet<String>>, String> {
    let Some(src) = read(dir, LIST)? else {
        return Ok(None);
    };
    src.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(|line| {
            let rest = line.strip_prefix(BASE_PATH);
            if rest.is_some_and(|rest| rest.is_empty() || rest.starts_with(['/', '#'])) {
                Ok(line.to_string())
            } else {
                Err(format!("{LIST}: {line:?} is not a URL of the docs"))
            }
        })
        .collect::<Result<_, _>>()
        .map(Some)
}

fn text(urls: &BTreeSet<String>) -> String {
    let mut text = HEADER.to_string();
    for url in urls {
        text.push_str(url);
        text.push('\n');
    }
    text
}

fn read(dir: &Path, name: &str) -> Result<Option<String>, String> {
    match std::fs::read_to_string(dir.join(name)) {
        Ok(src) => Ok(Some(src.replace("\r\n", "\n"))),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(format!("read {name}: {error}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Site(tempfile::TempDir);

    impl Site {
        /// Two pages, `guides/a` (One, Two) and `guides/b` (Three), with their list written.
        fn new() -> Site {
            let site = Site(tempfile::tempdir().expect("a work folder"));
            site.page("guides/a", "## One\n\n## Two\n");
            site.page("guides/b", "## Three\n");
            assert_eq!(update(site.dir()), Ok(5));
            assert_eq!(site.problems(), [""; 0]);
            site
        }

        fn dir(&self) -> &Path {
            self.0.path()
        }

        fn write(&self, name: &str, content: &str) {
            let path = self.dir().join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, content).unwrap();
        }

        fn page(&self, name: &str, body: &str) {
            let front = "---\ntitle: T\ndescription: D.\n---\n\n";
            self.write(&format!("pages/{name}.md"), &format!("{front}{body}"));
        }

        fn remove(&self, name: &str) {
            std::fs::remove_file(self.dir().join(format!("pages/{name}.md"))).unwrap();
        }

        fn problems(&self) -> Vec<String> {
            check(self.dir(), &contract::pages(self.dir(), &mut Vec::new()))
        }

        /// The one problem there is, which says `want`.
        fn fails(&self, want: &str) {
            let problems = self.problems();
            assert_eq!(problems.len(), 1, "{problems:?}");
            assert!(problems[0].contains(want), "{want:?} not in {problems:?}");
        }
    }

    #[test]
    fn a_renamed_heading_needs_its_new_url_listed_and_its_old_anchor_kept() {
        let site = Site::new();
        site.page("guides/a", "## One\n\n## Second\n");
        let problems = site.problems().join("\n");
        assert!(problems.contains("urls.txt lacks /docs/guides/a#second"));
        assert!(problems.contains("/docs/guides/a#two is published but no longer a heading"));

        // Updating the list never drops the lost anchor, so it can't hide it.
        assert_eq!(update(site.dir()), Ok(1));
        site.fails("put <!-- anchor: two -->");
        site.page("guides/a", "## One\n\n<!-- anchor: two -->\n## Second\n");
        assert_eq!(site.problems(), [""; 0]);
    }

    #[test]
    fn a_removed_page_needs_a_redirect_that_answers_its_anchors() {
        let site = Site::new();
        site.remove("guides/a");
        site.fails("/docs/guides/a is published but no longer a page");

        // Without an anchor of its own, a redirect carries each link's over.
        site.write("redirects.yml", "- from: guides/a\n  to: guides/b\n");
        let problems = site.problems();
        assert_eq!(problems.len(), 2, "{problems:?}");
        assert!(
            problems[0].contains("on pages/guides/b.md, where /docs/guides/a redirects"),
            "{problems:?}"
        );
        site.page(
            "guides/b",
            "<!-- anchor: one -->\n<!-- anchor: two -->\n## Three\n",
        );
        assert_eq!(site.problems(), [""; 0]);

        // With one, every link lands there.
        site.page("guides/b", "## Three\n");
        site.write("redirects.yml", "- from: guides/a\n  to: guides/b#three\n");
        assert_eq!(site.problems(), [""; 0]);
    }

    #[test]
    fn a_redirect_that_leads_nowhere_is_a_problem() {
        let site = Site::new();
        site.remove("guides/a");
        let good = "- from: guides/a\n  to: guides/b#three\n";
        for (redirects, want) in [
            (
                "- from: guides/a\n  to: guides/gone\n".to_string(),
                "no page",
            ),
            (
                "- from: guides/a\n  to: guides/b#gone\n".to_string(),
                "goes to #gone",
            ),
            (format!("{good}{good}"), "redirected twice"),
            (
                format!("{good}- from: guides/b\n  to: guides/b\n"),
                "still a page",
            ),
            (
                format!("{good}- from: guides/b#x\n  to: guides/b\n"),
                "only a page can redirect",
            ),
        ] {
            site.write("redirects.yml", &redirects);
            site.fails(want);
        }
        for (redirects, want) in [
            ("- from: guides/a\n", "needs a from and a to"),
            (
                "- from: guides/a\n  to: guides/b\n  status: x\n",
                "status is not a key",
            ),
        ] {
            site.write("redirects.yml", redirects);
            assert!(site.problems()[0].contains(want), "{:?}", site.problems());
        }
    }

    #[test]
    fn a_missing_or_malformed_list_is_a_problem() {
        let site = Site::new();
        site.write("urls.txt", "guides/a\n");
        site.fails("is not a URL of the docs");
        assert!(update(site.dir()).is_err(), "the list is left to be fixed");
        std::fs::remove_file(site.dir().join("urls.txt")).unwrap();
        site.fails("urls.txt is missing");
    }

    #[test]
    fn a_redirect_covers_the_page_and_its_markdown_twin() {
        let site = Site::new();
        site.write(
            "redirects.yml",
            "- from: guides/old\n  to: guides/b#three\n- from: guides/older\n  to: index\n",
        );
        let mut output = Output::default();
        add_redirects(site.dir(), &mut output).unwrap();
        let rules: Vec<(&str, &str, u16)> = output
            .redirects()
            .iter()
            .map(|rule| (rule.from.as_str(), rule.to.as_str(), rule.status))
            .collect();
        assert_eq!(
            rules,
            [
                ("/docs/guides/old", "/docs/guides/b#three", 301),
                ("/docs/guides/old.md", "/docs/guides/b.md", 301),
                ("/docs/guides/older", "/docs", 301),
                ("/docs/guides/older.md", "/docs.md", 301),
            ]
        );
    }
}
