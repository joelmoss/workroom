//! The files a build writes, registered in one place: every feature hands its files to
//! [`Output`], which refuses a path given twice, and [`Output::write_to`] is the only writer.
//!
//! Paths are the served paths without their leading `/`. A page at an extensionless URL is
//! written as `<url>.html` ([`Output::page`]): Cloudflare Pages serves `docs.html` at `/docs`,
//! where `docs/index.html` would first redirect `/docs` to `/docs/`.
//!
//! Redirects are registered the same way ([`Output::redirect`]) and written as the one `_redirects`
//! file Cloudflare Pages reads, which no producer writes by hand.

use std::collections::BTreeMap;
use std::path::Path;

use crate::Error;

/// Every file of one build, by served path.
#[derive(Default, Debug)]
pub struct Output {
    files: BTreeMap<String, Vec<u8>>,
    redirects: Vec<Redirect>,
}

/// The file Cloudflare Pages reads redirect rules from.
const REDIRECTS_FILE: &str = "_redirects";

/// One redirect rule: `from` (an absolute path) goes to `to` (an absolute path or an https URL).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Redirect {
    pub from: String,
    pub to: String,
    pub status: u16,
}

impl Output {
    /// Registers the file served at `path` (no leading `/`). A path registered twice is a bug in
    /// the generator, so it fails the build rather than letting one feature overwrite another.
    pub fn add(
        &mut self,
        path: impl Into<String>,
        content: impl Into<Vec<u8>>,
    ) -> Result<(), Error> {
        let path = path.into();
        if path.is_empty()
            || path.starts_with('/')
            || path
                .split('/')
                .any(|part| part.is_empty() || part == "." || part == "..")
        {
            return Err(Error::new(format!("{path:?} is not a served path")));
        }
        if path == REDIRECTS_FILE {
            return Err(Error::new(format!(
                "{path} is written from the registered redirects, not added as a file"
            )));
        }
        if self.files.contains_key(&path) {
            return Err(Error::new(format!("{path} is written twice")));
        }
        self.files.insert(path, content.into());
        Ok(())
    }

    /// Registers a redirect rule. A path redirected twice is a bug in the generator, so it fails
    /// the build, as a file written twice does. Rules are written in registration order, which is
    /// the order Cloudflare applies them in.
    pub fn redirect(&mut self, from: &str, to: &str, status: u16) -> Result<(), Error> {
        let plain = |text: &str| !text.chars().any(|c| c.is_whitespace() || c.is_control());
        if !from.starts_with('/') || !plain(from) {
            return Err(Error::new(format!("{from:?} is not a redirectable path")));
        }
        if !(to.starts_with('/') || to.starts_with("https://")) || !plain(to) {
            return Err(Error::new(format!("{from} cannot redirect to {to:?}")));
        }
        if !matches!(status, 301 | 302 | 303 | 307 | 308) {
            return Err(Error::new(format!("{status} is not a redirect status")));
        }
        if self.redirects.iter().any(|rule| rule.from == from) {
            return Err(Error::new(format!("{from} is redirected twice")));
        }
        self.redirects.push(Redirect {
            from: from.to_string(),
            to: to.to_string(),
            status,
        });
        Ok(())
    }

    /// The redirect rules, in registration order.
    pub fn redirects(&self) -> &[Redirect] {
        &self.redirects
    }

    /// The `_redirects` file's text, or `None` when nothing is redirected.
    fn redirects_file(&self) -> Option<String> {
        if self.redirects.is_empty() {
            return None;
        }
        Some(
            self.redirects
                .iter()
                .map(|rule| format!("{} {} {}\n", rule.from, rule.to, rule.status))
                .collect(),
        )
    }

    /// Registers the HTML page served at `url`, an absolute, extensionless URL such as `/docs` or
    /// `/docs/guides/review`; `/` is `index.html`.
    pub fn page(&mut self, url: &str, html: impl Into<Vec<u8>>) -> Result<(), Error> {
        self.add(page_path(url), html)
    }

    /// Copies every file under `from` (a folder of the source) to the same paths under `to`. A
    /// missing folder adds nothing; dotfiles and symlinks are never copied.
    pub fn add_folder(&mut self, from: &Path, to: &str) -> Result<(), Error> {
        let Ok(entries) = std::fs::read_dir(from) else {
            return Ok(());
        };
        let mut entries: Vec<_> = entries
            .map(|entry| entry.map(|entry| entry.path()))
            .collect::<Result<_, _>>()
            .map_err(|error| Error::new(format!("read {}: {error}", from.display())))?;
        entries.sort();
        for path in entries {
            let name = path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            if name.starts_with('.') {
                continue;
            }
            let served = format!("{to}/{name}");
            let kind = std::fs::symlink_metadata(&path)
                .map_err(|error| Error::new(format!("stat {}: {error}", path.display())))?
                .file_type();
            if kind.is_dir() {
                self.add_folder(&path, &served)?;
            } else if kind.is_file() {
                let content = std::fs::read(&path)
                    .map_err(|error| Error::new(format!("read {}: {error}", path.display())))?;
                self.add(served, content)?;
            }
        }
        Ok(())
    }

    /// The file served at `path`, if the build has one.
    pub fn get(&self, path: &str) -> Option<&[u8]> {
        self.files.get(path).map(Vec::as_slice)
    }

    /// Every served path, sorted, with `_redirects` when there are redirects.
    pub fn paths(&self) -> impl Iterator<Item = &str> {
        let mut paths: Vec<&str> = self.files.keys().map(String::as_str).collect();
        if !self.redirects.is_empty() {
            paths.push(REDIRECTS_FILE);
            paths.sort_unstable();
        }
        paths.into_iter()
    }

    /// Writes every file under `dir`, which must not exist yet: a build never writes into, or
    /// clears, a folder it did not make.
    pub fn write_to(&self, dir: &Path) -> Result<(), Error> {
        std::fs::create_dir(dir)
            .map_err(|error| Error::new(format!("create {}: {error}", dir.display())))?;
        for (path, content) in &self.files {
            let file = dir.join(path);
            if let Some(parent) = file.parent() {
                std::fs::create_dir_all(parent)
                    .map_err(|error| Error::new(format!("create {}: {error}", parent.display())))?;
            }
            std::fs::write(&file, content)
                .map_err(|error| Error::new(format!("write {}: {error}", file.display())))?;
        }
        if let Some(redirects) = self.redirects_file() {
            let file = dir.join(REDIRECTS_FILE);
            std::fs::write(&file, redirects)
                .map_err(|error| Error::new(format!("write {}: {error}", file.display())))?;
        }
        Ok(())
    }
}

/// The file an extensionless page URL is written to.
pub fn page_path(url: &str) -> String {
    match url.trim_start_matches('/') {
        "" => "index.html".to_string(),
        path => format!("{path}.html"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redirects_are_written_in_order_to_one_file() {
        let mut output = Output::default();
        output.redirect("/b", "/docs", 301).unwrap();
        output
            .redirect("/a", "https://example.test/x", 302)
            .unwrap();
        let dir = std::env::temp_dir().join(format!("wr-site-redirects-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        output.write_to(&dir).unwrap();
        let written = std::fs::read_to_string(dir.join("_redirects")).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(written, "/b /docs 301\n/a https://example.test/x 302\n");
        assert!(output.paths().any(|path| path == "_redirects"));
    }

    #[test]
    fn a_site_without_redirects_writes_no_file() {
        assert!(!Output::default().paths().any(|path| path == "_redirects"));
    }

    #[test]
    fn bad_rules_and_repeats_fail_the_build() {
        let mut output = Output::default();
        output.redirect("/a", "/b", 302).unwrap();
        for (from, to, status) in [
            ("/a", "/c", 302),
            ("a", "/c", 302),
            ("/x y", "/c", 302),
            ("/x", "http://example.test", 302),
            ("/x", "/c d", 302),
            ("/x", "/c", 200),
        ] {
            assert!(output.redirect(from, to, status).is_err(), "{from} {to}");
        }
        assert!(output.add("_redirects", "x").is_err());
    }
}
