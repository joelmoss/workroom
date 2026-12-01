//! `make site-preview`: builds the site into a folder of its own under the system's temp folder,
//! serves it on 127.0.0.1, and rebuilds it whenever a file under `site/` changes. URLs resolve as
//! Cloudflare Pages resolves them ([`resolve`]), so a link that works here works there.
//!
//! Each rebuild goes into a fresh folder beside the last, and the server switches to it only once
//! it is written, so a page never loads half built. A build that fails is reported and the last
//! good one stays up. The only folders this removes are the builds it made itself.

use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use notify::{RecursiveMode, Watcher};

use crate::{Appcast, Error, Settings};

/// The file a request for `url` serves from the build in `root`, as Cloudflare Pages picks it:
/// the file itself, else `<url>.html`, else `<url>/index.html`. None for a path that leaves the
/// build or names nothing in it.
pub fn resolve(root: &Path, url: &str) -> Option<PathBuf> {
    let path = url.split(['?', '#']).next().unwrap_or_default();
    let path = percent_decode(path)?;
    let mut relative = PathBuf::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => return None,
            part if part.contains('\\') => return None,
            part => relative.push(part),
        }
    }
    let base = root.join(&relative);
    let mut candidates = vec![base.clone()];
    if !relative.as_os_str().is_empty() {
        candidates
            .push(base.with_file_name(format!("{}.html", base.file_name()?.to_string_lossy())));
    }
    candidates.push(base.join("index.html"));
    candidates.into_iter().find(|candidate| candidate.is_file())
}

/// The `Content-Type` a file is served with: Markdown as `text/markdown`, as the site serves it.
pub fn content_type(path: &Path) -> &'static str {
    match path
        .extension()
        .map(|extension| extension.to_string_lossy().to_lowercase())
        .as_deref()
    {
        Some("html") => "text/html; charset=utf-8",
        Some("md") => "text/markdown; charset=utf-8",
        Some("txt") => "text/plain; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js") => "text/javascript; charset=utf-8",
        Some("json") => "application/json",
        Some("xml") => "application/xml",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("woff2") => "font/woff2",
        Some("mp4") => "video/mp4",
        Some("webm") => "video/webm",
        _ => "application/octet-stream",
    }
}

fn percent_decode(path: &str) -> Option<String> {
    let bytes = path.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        if bytes[at] == b'%' {
            let hex = std::str::from_utf8(bytes.get(at + 1..at + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            at += 3;
        } else {
            out.push(bytes[at]);
            at += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// Builds `site`, serves it at `http://127.0.0.1:<port>` and rebuilds on every change, until the
/// process is stopped.
///
/// The appcast is read once, here: a rebuild on every save must not fetch the feed each time.
pub fn serve(site: &Path, port: u16, settings: &Settings) -> Result<(), Error> {
    let settings = Settings {
        appcast: Appcast::Text(settings.appcast.read()?),
    };
    let workspace = own_temp_dir()?;
    let first = workspace.join("build-0");
    crate::build(site, &settings)?.write_to(&first)?;
    let current = Arc::new(Mutex::new(first));

    let listener = TcpListener::bind(("127.0.0.1", port))
        .map_err(|error| Error::new(format!("listen on 127.0.0.1:{port}: {error}")))?;
    println!(
        "The site is at http://127.0.0.1:{port}/ (built in {})",
        workspace.display()
    );
    println!(
        "It rebuilds when a file under {} changes. Ctrl-C stops it.",
        site.display()
    );

    let (events, changes) = mpsc::channel();
    let mut watcher = notify::recommended_watcher(move |event| {
        let _ = events.send(event);
    })
    .map_err(|error| Error::new(format!("watch {}: {error}", site.display())))?;
    watcher
        .watch(site, RecursiveMode::Recursive)
        .map_err(|error| Error::new(format!("watch {}: {error}", site.display())))?;
    let rebuild_site = site.to_path_buf();
    let rebuild_current = Arc::clone(&current);
    std::thread::spawn(move || {
        rebuild_on_change(
            &rebuild_site,
            &settings,
            &workspace,
            &rebuild_current,
            &changes,
        )
    });

    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let root = current.lock().map(|root| root.clone()).unwrap_or_default();
        std::thread::spawn(move || {
            let _ = respond(stream, &root);
        });
    }
    drop(watcher);
    Ok(())
}

/// A new, empty folder of this process's own: `create_dir` fails on one that already exists.
fn own_temp_dir() -> Result<PathBuf, Error> {
    let parent = std::env::temp_dir();
    let pid = std::process::id();
    for attempt in 0u32..1000 {
        let dir = parent.join(format!("wr-site-preview-{pid}-{attempt}"));
        match std::fs::create_dir(&dir) {
            Ok(()) => return Ok(dir),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(Error::new(format!("create {}: {error}", dir.display()))),
        }
    }
    Err(Error::new("no free preview folder name"))
}

fn rebuild_on_change(
    site: &Path,
    settings: &Settings,
    workspace: &Path,
    current: &Mutex<PathBuf>,
    changes: &mpsc::Receiver<notify::Result<notify::Event>>,
) {
    let mut generation = 0u32;
    let mut retired = None;
    while changes.recv().is_ok() {
        // An editor's save is several events; build once they settle.
        while changes.recv_timeout(Duration::from_millis(150)).is_ok() {}
        generation += 1;
        let next = workspace.join(format!("build-{generation}"));
        match crate::build(site, settings).and_then(|output| output.write_to(&next)) {
            Ok(()) => {
                let previous = current
                    .lock()
                    .map(|mut root| std::mem::replace(&mut *root, next))
                    .ok();
                println!("Rebuilt.");
                if let Some(previous) = previous {
                    retire(&mut retired, previous);
                }
            }
            Err(error) => eprintln!("The site didn't build; still serving the last build: {error}"),
        }
    }
}

/// Keeps `previous`, the build just replaced, for one more rebuild and deletes the one before it:
/// a request thread that took the old root may still be reading from it. Only build folders this
/// loop or `serve` made in the workspace are passed here, never anything else.
fn retire(retired: &mut Option<PathBuf>, previous: PathBuf) {
    if let Some(older) = retired.replace(previous) {
        let _ = std::fs::remove_dir_all(older);
    }
}

fn respond(stream: TcpStream, root: &Path) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request = String::new();
    reader.read_line(&mut request)?;
    // The headers: read and ignored.
    let mut line = String::new();
    while reader.read_line(&mut line)? > 2 {
        line.clear();
    }
    let mut parts = request.split_whitespace();
    let (method, url) = (
        parts.next().unwrap_or_default(),
        parts.next().unwrap_or("/"),
    );
    let mut stream = stream;
    if method != "GET" && method != "HEAD" {
        return write_response(
            &mut stream,
            "405 Method Not Allowed",
            "text/plain",
            b"",
            true,
            &[],
        );
    }
    let extra = headers_for(root, url);
    let head_only = method == "HEAD";
    if let Some((to, status)) = redirect_for(root, url) {
        return stream.write_all(
            format!(
                "HTTP/1.1 {status} Redirect\r\nLocation: {to}\r\nContent-Length: 0\r\nCache-Control: \
                 no-store\r\nConnection: close\r\n\r\n"
            )
            .as_bytes(),
        );
    }
    match resolve(root, url) {
        Some(file) => {
            let body = std::fs::read(&file)?;
            let kind = content_type(&file);
            write_response(&mut stream, "200 OK", kind, &body, head_only, &extra)
        }
        None => match root.join("404.html") {
            page if page.is_file() => {
                let body = std::fs::read(&page)?;
                write_response(
                    &mut stream,
                    "404 Not Found",
                    content_type(&page),
                    &body,
                    head_only,
                    &extra,
                )
            }
            _ => write_response(
                &mut stream,
                "404 Not Found",
                "text/plain; charset=utf-8",
                b"Not found\n",
                head_only,
                &extra,
            ),
        },
    }
}

/// Where the build's `_redirects` (`from to status` per line) sends `url`, as Cloudflare Pages
/// would: exact paths only, which is all the generator writes.
fn redirect_for(root: &Path, url: &str) -> Option<(String, u16)> {
    let path = url.split(['?', '#']).next().unwrap_or(url);
    std::fs::read_to_string(root.join("_redirects"))
        .ok()?
        .lines()
        .find_map(|line| {
            let mut fields = line.split_whitespace();
            let (from, to, status) = (fields.next()?, fields.next()?, fields.next()?);
            (from == path).then(|| Some((to.to_string(), status.parse().ok()?)))?
        })
}

/// The headers the build's `_headers` file gives `url`, as Cloudflare Pages applies it: a line at
/// the margin is a path pattern (`*` matches anything, `/` included), and the indented
/// `Name: value` lines under it apply to every path it matches. Without it, the preview would
/// serve pages the real site's content security policy might refuse.
fn headers_for(root: &Path, url: &str) -> Vec<(String, String)> {
    let path = url.split(['?', '#']).next().unwrap_or(url);
    let Ok(file) = std::fs::read_to_string(root.join("_headers")) else {
        return Vec::new();
    };
    let mut matched = false;
    let mut headers = Vec::new();
    for line in file.lines().filter(|line| !line.trim().is_empty()) {
        if line.starts_with(char::is_whitespace) {
            if let Some((name, value)) = line.split_once(':').filter(|_| matched) {
                headers.push((name.trim().to_string(), value.trim().to_string()));
            }
        } else {
            matched = glob(line.trim(), path);
        }
    }
    headers
}

/// Whether `path` matches `pattern`, where each `*` stands for any run of characters.
fn glob(pattern: &str, path: &str) -> bool {
    let mut parts = pattern.split('*');
    let first = parts.next().unwrap_or_default();
    let Some(mut rest) = path.strip_prefix(first) else {
        return false;
    };
    let tail: Vec<&str> = parts.collect();
    let Some((last, middle)) = tail.split_last() else {
        return rest.is_empty();
    };
    for part in middle {
        match rest.find(part) {
            Some(at) => rest = &rest[at + part.len()..],
            None => return false,
        }
    }
    rest.ends_with(last)
}

fn write_response(
    stream: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &[u8],
    head_only: bool,
    extra: &[(String, String)],
) -> std::io::Result<()> {
    // A `Content-Type` from `_headers` replaces the file's own, as Cloudflare Pages does.
    let content_type = extra
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("content-type"))
        .map_or(content_type, |(_, value)| value.as_str());
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: \
         no-store\r\nConnection: close\r\n",
        body.len()
    )?;
    for (name, value) in extra {
        if !name.eq_ignore_ascii_case("content-type") {
            write!(stream, "{name}: {value}\r\n")?;
        }
    }
    stream.write_all(b"\r\n")?;
    if !head_only {
        stream.write_all(body)?;
    }
    stream.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_replaced_build_stays_for_one_more_rebuild() {
        let workspace = std::env::temp_dir().join(format!("wr-site-retire-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&workspace);
        let builds: Vec<PathBuf> = (0..3)
            .map(|n| workspace.join(format!("build-{n}")))
            .collect();
        for build in &builds {
            std::fs::create_dir_all(build).unwrap();
        }
        let mut retired = None;
        retire(&mut retired, builds[0].clone());
        assert!(builds[0].is_dir(), "the replaced build is still readable");
        retire(&mut retired, builds[1].clone());
        assert!(!builds[0].exists(), "the one before it is gone");
        assert!(builds[1].is_dir());
        assert!(builds[2].is_dir(), "the live build is never touched");
        let _ = std::fs::remove_dir_all(&workspace);
    }

    #[test]
    fn the_previews_redirects_come_from_the_builds_file() {
        let dir = std::env::temp_dir().join(format!("wr-site-redir-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(
            dir.join("_redirects"),
            "/download https://x.test/a.dmg 302\n",
        )
        .unwrap();
        assert_eq!(
            redirect_for(&dir, "/download?x=1"),
            Some(("https://x.test/a.dmg".to_string(), 302))
        );
        assert_eq!(redirect_for(&dir, "/docs"), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_previews_headers_come_from_the_builds_file() {
        let dir = std::env::temp_dir().join(format!("wr-site-headers-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(
            dir.join("_headers"),
            "/*\n  X-All: 1\n/*.md\n  Content-Type: text/markdown; charset=utf-8\n",
        )
        .unwrap();
        let names = |url| {
            headers_for(&dir, url)
                .into_iter()
                .map(|(name, _)| name)
                .collect::<Vec<_>>()
        };
        assert_eq!(names("/docs"), ["X-All"]);
        assert_eq!(names("/docs/a.md?x=1"), ["X-All", "Content-Type"]);
        assert!(glob("/*.md", "/docs.md") && !glob("/*.md", "/docs.mdx"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn urls_resolve_as_cloudflare_pages_resolves_them() {
        let parent = std::env::temp_dir();
        let root = (0u32..)
            .map(|n| parent.join(format!("wr-site-resolve-{}-{n}", std::process::id())))
            .find(|dir| std::fs::create_dir(dir).is_ok())
            .expect("a folder");
        for file in [
            "docs.html",
            "docs.md",
            "docs/guides/a.html",
            "index.html",
            "x/index.html",
        ] {
            let path = root.join(file);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, file).unwrap();
        }
        let got = |url: &str| {
            resolve(&root, url).map(|path| {
                path.strip_prefix(&root)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            })
        };
        assert_eq!(got("/").as_deref(), Some("index.html"));
        assert_eq!(got("/docs").as_deref(), Some("docs.html"));
        assert_eq!(got("/docs?q=1#top").as_deref(), Some("docs.html"));
        assert_eq!(got("/docs.md").as_deref(), Some("docs.md"));
        assert_eq!(got("/docs/guides/a").as_deref(), Some("docs/guides/a.html"));
        assert_eq!(
            got("/docs/guides/%61").as_deref(),
            Some("docs/guides/a.html")
        );
        assert_eq!(got("/x").as_deref(), Some("x/index.html"));
        assert_eq!(got("/docs/../docs"), None);
        assert_eq!(got("/missing"), None);
        assert_eq!(
            content_type(Path::new("a.md")),
            "text/markdown; charset=utf-8"
        );
        let _ = std::fs::remove_dir_all(&root);
    }
}
