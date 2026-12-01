//! The files a build writes, registered in one place: every feature hands its files to
//! [`Output`], which refuses a path given twice, and [`Output::write_to`] is the only writer.
//!
//! Paths are the served paths without their leading `/`. A page at an extensionless URL is
//! written as `<url>.html` ([`Output::page`]): Cloudflare Pages serves `docs.html` at `/docs`,
//! where `docs/index.html` would first redirect `/docs` to `/docs/`.

use std::collections::BTreeMap;
use std::path::Path;

use crate::Error;

/// Every file of one build, by served path.
#[derive(Default, Debug)]
pub struct Output {
    files: BTreeMap<String, Vec<u8>>,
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
        if self.files.contains_key(&path) {
            return Err(Error::new(format!("{path} is written twice")));
        }
        self.files.insert(path, content.into());
        Ok(())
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

    /// Every served path, sorted.
    pub fn paths(&self) -> impl Iterator<Item = &str> {
        self.files.keys().map(String::as_str)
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
