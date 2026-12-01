//! The docs: one `site/docs` folder's nav, pages and images, as `site/README.md` describes
//! them. [`markdown`] renders a page, and [`pages`] writes every page of the site's docs.
//!
//! Every page and image the build writes is one the folder lists, never a path built from a link,
//! so nothing outside the folder reaches the site.

pub mod highlight;
pub mod llms;
pub mod markdown;
pub mod pages;
pub mod search;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use crate::Error;
use crate::contract::{self, yaml};

/// Where the docs are served.
pub const BASE_PATH: &str = "/docs";

/// Where a page's "Edit on GitHub" link leads, before the page's name.
pub const EDIT_URL: &str = "https://github.com/joelmoss/workroom/edit/master/site/docs/pages";

/// Where a Nightly badge leads: the rolling `nightly` release, which each Nightly build replaces.
pub const NIGHTLY_URL: &str = "https://github.com/joelmoss/workroom/releases/tag/nightly";

/// A Nightly badge's tooltip.
pub const NIGHTLY_TIP: &str =
    "Only in Nightly builds so far: the newest features, before they reach a release.";

/// The site's own address, for the absolute URLs of `llms.txt`.
pub const SITE_URL: &str = "https://workroom.computer";

/// The URL of a page, from its name: its path under `pages/` without `.md`.
pub fn url(name: &str) -> String {
    if name == "index" {
        BASE_PATH.to_string()
    } else {
        format!("{BASE_PATH}/{name}")
    }
}

/// One group of the sidebar.
#[derive(Debug, Clone)]
pub struct NavGroup {
    pub title: String,
    pub entries: Vec<NavEntry>,
}

/// One page in the sidebar: its title there, and its name.
#[derive(Debug, Clone)]
pub struct NavEntry {
    pub title: String,
    pub page: String,
}

/// One Markdown page: its front matter and its body.
#[derive(Debug, Clone)]
pub struct Page {
    /// Its path under `pages/` without `.md`: `index`, or `<group>/<page>`.
    pub name: String,
    pub title: String,
    pub description: String,
    /// The whole page ships only in Nightly builds (`nightly: true`).
    pub nightly: bool,
    /// The Markdown after the front matter.
    pub body: String,
    /// The day (`YYYY-MM-DD`) the page's content last changed in git, or none without history.
    pub last_updated: Option<String>,
}

impl Page {
    pub fn url(&self) -> String {
        url(&self.name)
    }

    pub fn edit_url(&self) -> String {
        format!("{EDIT_URL}/{}.md", self.name)
    }
}

/// One docs folder.
#[derive(Debug)]
pub struct Docs {
    pub root: PathBuf,
    pub nav: Vec<NavGroup>,
    /// Every page, `index` first, then in nav order.
    pub pages: Vec<Page>,
    /// Every image under `images/`, by its path there.
    pub images: BTreeMap<String, PathBuf>,
}

impl Docs {
    /// Reads the docs under `root`: `nav.yml`, `pages/index.md` and every page the nav lists,
    /// and the images.
    pub fn load(root: &Path) -> Result<Docs, Error> {
        let nav_path = root.join("nav.yml");
        let nav_src = std::fs::read_to_string(&nav_path)
            .map_err(|error| Error::new(format!("read {}: {error}", nav_path.display())))?;
        let groups = yaml::list(&nav_src).map_err(|why| Error::new(format!("nav.yml: {why}")))?;
        let mut nav = Vec::new();
        for group in &groups {
            let title = contract::text(group, "title")
                .ok_or_else(|| Error::new("nav.yml: a group has no title"))?;
            let Some(yaml::Value::List(entries)) = group.get("pages") else {
                return Err(Error::new(format!("nav.yml: group {title:?} has no pages")));
            };
            let entries = entries
                .iter()
                .map(|entry| {
                    match (
                        contract::text(entry, "title"),
                        contract::text(entry, "page"),
                    ) {
                        (Some(title), Some(page)) => Ok(NavEntry {
                            title: title.to_string(),
                            page: page.to_string(),
                        }),
                        _ => Err(Error::new(format!(
                            "nav.yml: an entry of {title:?} needs a title and a page"
                        ))),
                    }
                })
                .collect::<Result<_, _>>()?;
            nav.push(NavGroup {
                title: title.to_string(),
                entries,
            });
        }

        let names = std::iter::once("index".to_string()).chain(
            nav.iter()
                .flat_map(|group| group.entries.iter().map(|e| e.page.clone())),
        );
        let pages = names
            .map(|name| read_page(root, &name))
            .collect::<Result<_, _>>()?;

        let mut images = BTreeMap::new();
        collect_images(&root.join("images"), "", &mut images)?;
        Ok(Docs {
            root: root.to_path_buf(),
            nav,
            pages,
            images,
        })
    }

    /// The page called `name`.
    pub fn page(&self, name: &str) -> Option<&Page> {
        self.pages.iter().find(|page| page.name == name)
    }

    /// Every nav entry in order, with its group's title.
    pub fn entries(&self) -> impl Iterator<Item = (&NavGroup, &NavEntry)> {
        self.nav
            .iter()
            .flat_map(|group| group.entries.iter().map(move |entry| (group, entry)))
    }

    /// The nav entry `step` places from page `name` (-1 the previous, 1 the next). The docs
    /// home, which the nav doesn't list, comes before the first entry.
    pub fn neighbour(&self, name: &str, step: isize) -> Option<&NavEntry> {
        let entries: Vec<_> = self.entries().map(|(_, entry)| entry).collect();
        match entries.iter().position(|entry| entry.page == name) {
            None if step > 0 => entries.first().copied(),
            None => None,
            Some(index) => index
                .checked_add_signed(step)
                .and_then(|at| entries.get(at).copied()),
        }
    }

    /// The title of the nav group page `name` is in.
    pub fn group_of(&self, name: &str) -> Option<&str> {
        self.entries()
            .find(|(_, entry)| entry.page == name)
            .map(|(group, _)| group.title.as_str())
    }

    /// Whether `path` (under `images/`) is one of the docs' images.
    pub fn has_image(&self, path: &str) -> bool {
        self.images.contains_key(path)
    }
}

fn read_page(root: &Path, name: &str) -> Result<Page, Error> {
    let path = root.join("pages").join(format!("{name}.md"));
    let src = std::fs::read_to_string(&path)
        .map_err(|error| Error::new(format!("read {}: {error}", path.display())))?
        .replace("\r\n", "\n");
    let (front, body, _) = contract::split_front_matter(&src)
        .ok_or_else(|| Error::new(format!("pages/{name}.md has no front matter")))?;
    let map = yaml::mapping(front)
        .map_err(|why| Error::new(format!("pages/{name}.md: front matter: {why}")))?;
    let field = |key: &str| {
        contract::text(&map, key)
            .map(str::to_string)
            .ok_or_else(|| Error::new(format!("pages/{name}.md: front matter needs a {key}")))
    };
    Ok(Page {
        name: name.to_string(),
        title: field("title")?,
        description: field("description")?,
        nightly: contract::scalar_at(&map, "nightly").is_some_and(|value| value.text == "true"),
        body: body.to_string(),
        last_updated: last_updated(root, name),
    })
}

/// The day the page's file last changed in git, following it through renames. A commit that only
/// moved it (a pure rename) isn't a change to its content, so it doesn't count. None without git
/// or its history: a copy of the docs, or a shallow clone that never saw the page.
fn last_updated(root: &Path, name: &str) -> Option<String> {
    let output = std::process::Command::new("git")
        .args([
            "log",
            "--follow",
            "-1",
            "--diff-filter=AM",
            "--format=%cs",
            "--",
        ])
        .arg(format!("pages/{name}.md"))
        .current_dir(root)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    let day = String::from_utf8(output.stdout).ok()?.trim().to_string();
    (output.status.success() && is_day(&day)).then_some(day)
}

fn is_day(text: &str) -> bool {
    let bytes = text.as_bytes();
    bytes.len() == 10
        && bytes
            .iter()
            .enumerate()
            .all(|(at, byte)| byte.is_ascii_digit() == !matches!(at, 4 | 7))
        && bytes[4] == b'-'
        && bytes[7] == b'-'
}

/// A `YYYY-MM-DD` day as `6 May 2026`.
pub fn long_date(day: &str) -> String {
    const MONTHS: [&str; 12] = [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ];
    let month = day[5..7].parse::<usize>().unwrap_or(0);
    match MONTHS.get(month.wrapping_sub(1)) {
        Some(name) => format!(
            "{} {name} {}",
            day[8..10].parse::<u8>().unwrap_or(0),
            &day[..4]
        ),
        None => day.to_string(),
    }
}

/// Every image file under `dir`: only the contract's image types, and never a symlink.
fn collect_images(
    dir: &Path,
    prefix: &str,
    images: &mut BTreeMap<String, PathBuf>,
) -> Result<(), Error> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Ok(());
    };
    for entry in entries {
        let path = entry
            .map_err(|error| Error::new(format!("read {}: {error}", dir.display())))?
            .path();
        let name = path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        let rel = format!("{prefix}{name}");
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.is_dir() {
            collect_images(&path, &format!("{rel}/"), images)?;
        } else if meta.is_file()
            && path.extension().is_some_and(|extension| {
                contract::IMAGE_TYPES.contains(&extension.to_string_lossy().to_lowercase().as_str())
            })
        {
            images.insert(rel, path);
        }
    }
    Ok(())
}
