//! Find in Workroom. Git chooses the lines. A bounded reader computes highlights and a separate
//! worker owns the child, so a silent git cannot prevent a flush, cancellation or timeout.
use super::{FileError, Request, has_git_component, listing_environment, root_of, unsupported};
use crate::daemon::rpc::{self, Permit, SharedWriter};
use crate::daemon::transport::Closer;
use crate::exec;
use crate::util::lock_or_recover;
use crate::vcs::watch::Sink;
use regex_automata::{Input, meta, util::syntax};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fmt::Write;
use std::io::{self, BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

pub const MAX_SEARCHES: usize = 4;
const MAX_QUERY_BYTES: usize = 1024;
const MAX_GLOBS: usize = 32;
const MAX_LINE_BYTES: usize = 64 * 1024;
const MAX_PATH_BYTES: usize = 4096;
const PREVIEW_BYTES: usize = 240;
const PREVIEW_LEAD_BYTES: usize = 40;
const MAX_RANGES: usize = 64;

#[derive(Clone, Copy)]
struct Limits {
    max_matches: usize,
    batch_bytes: usize,
    first_flush: Duration,
    flush_interval: Duration,
    deadline: Duration,
}

impl Limits {
    const PRODUCTION: Self = Self {
        max_matches: 5_000,
        batch_bytes: 512 * 1024,
        first_flush: Duration::from_millis(16),
        flush_interval: Duration::from_millis(50),
        deadline: Duration::from_secs(60),
    };
}

fn subscription(request: &Request) -> Result<u64, FileError> {
    if request.version < 9 {
        return Err(unsupported("search needs file service version 9"));
    }
    request
        .subscription
        .ok_or_else(|| unsupported("missing subscription"))
}

pub(super) fn start(request: &Request, searches: &Searches) -> Result<Value, FileError> {
    let id = subscription(request)?;
    let text = request.query.as_deref().unwrap_or_default();
    if text.is_empty() || text.len() > MAX_QUERY_BYTES || text.contains(['\0', '\n', '\r']) {
        return Err(unsupported("invalid search query"));
    }
    let root = root_of(request)?;
    if !root.is_dir() {
        return Err(FileError::NotFound(format!(
            "{} is not a directory",
            root.display()
        )));
    }
    let query = Query {
        text: text.into(),
        case_sensitive: request.case_sensitive.unwrap_or_default(),
        whole_word: request.whole_word.unwrap_or_default(),
        regex: request.regex.unwrap_or_default(),
        include_ignored: request.include_ignored.unwrap_or_default(),
        pathspecs: pathspecs(request.globs.as_deref().unwrap_or_default())?,
    };
    let matcher = Matcher::new(&query)?;
    let permit = Permit::acquire()
        .ok_or_else(|| FileError::LockContention("too many requests in flight".into()))?;
    searches.start(
        id,
        root,
        search_command(&query),
        matcher,
        Limits::PRODUCTION,
        permit,
    )?;
    Ok(json!({"subscription": id}))
}

pub(super) fn cancel(request: &Request, searches: &Searches) -> Result<Value, FileError> {
    let id = subscription(request)?;
    searches.cancel(id);
    Ok(json!({"subscription": id}))
}

struct Query {
    text: String,
    case_sensitive: bool,
    whole_word: bool,
    regex: bool,
    include_ignored: bool,
    pathspecs: Vec<String>,
}

fn pathspecs(globs: &[String]) -> Result<Vec<String>, FileError> {
    let mut specs = Vec::with_capacity(2 * globs.len().min(MAX_GLOBS));
    for (index, glob) in globs.iter().enumerate() {
        let invalid = || FileError::InvalidPattern(format!("Invalid file pattern: {glob}"));
        if index >= MAX_GLOBS || glob.len() > 256 || glob.contains(['\0', '\n', '\r']) {
            return Err(invalid());
        }
        let trimmed = glob.trim();
        let (magic, pattern) = match trimmed.strip_prefix('!') {
            Some(pattern) => (":(glob,exclude)", pattern),
            None => (":(glob)", trimmed),
        };
        let pattern = pattern.strip_prefix("./").unwrap_or(pattern);
        if pattern.is_empty() || pattern.starts_with('/') || pattern.split('/').any(|p| p == "..") {
            return Err(invalid());
        }
        let mut spec = String::from(magic);
        if !pattern.contains('/') {
            spec.push_str("**/");
        }
        spec.push_str(pattern);
        if pattern.ends_with('/') {
            spec.push_str("**");
        }
        // A name alone doesn't match the contents of a directory with that name.
        let descendants = format!("{spec}/**");
        specs.push(spec);
        specs.push(descendants);
    }
    Ok(specs)
}

fn search_command(query: &Query) -> (&'static str, Vec<String>) {
    let mut args: Vec<String> = [
        "-c",
        "core.fsmonitor=",
        "-c",
        "grep.fallbackToNoIndex=false",
        "grep",
        "--no-color",
        "--no-recurse-submodules",
        "-I",
        "-z",
        "-n",
        "--column",
        "--untracked",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    if query.include_ignored {
        args.push("--no-exclude-standard".into());
    }
    if !query.case_sensitive {
        args.push("-i".into());
    }
    if query.whole_word {
        args.push("-w".into());
    }
    args.push(if query.regex { "-E" } else { "-F" }.into());
    args.extend(["-e".into(), query.text.clone(), "--".into()]);
    args.extend_from_slice(&query.pathspecs);
    ("git", args)
}

struct Matcher {
    regex: meta::Regex,
    whole_word: bool,
}

impl Matcher {
    fn new(query: &Query) -> Result<Self, FileError> {
        // The listing environment sets LC_ALL=C: even a non-ASCII literal matches bytes, and
        // folding case must never turn one accented character into another.
        let mut pattern = String::with_capacity(query.text.len());
        for byte in query.text.bytes() {
            if byte.is_ascii() {
                if !query.regex && br"\.+*?()|[]{}^$#&-~".contains(&byte) {
                    pattern.push('\\');
                }
                pattern.push(char::from(byte));
            } else {
                write!(pattern, "\\x{byte:02X}").unwrap();
            }
        }
        let regex = meta::Builder::new()
            .syntax(
                syntax::Config::new()
                    .unicode(false)
                    .utf8(false)
                    .case_insensitive(!query.case_sensitive),
            )
            .configure(meta::Config::new().utf8_empty(false))
            .build(&pattern)
            .map_err(|error| {
                let detail = error.to_string();
                FileError::InvalidPattern(format!(
                    "Invalid regular expression: {}",
                    detail.lines().next().unwrap_or_default()
                ))
            })?;
        Ok(Self {
            regex,
            whole_word: query.whole_word,
        })
    }

    fn ranges(&self, line: &[u8]) -> Vec<(usize, usize)> {
        let word = |b: &u8| b.is_ascii_alphanumeric() || *b == b'_';
        let mut ranges = Vec::new();
        let mut at = 0;
        while at < line.len() && ranges.len() < MAX_RANGES {
            let Some(hit) = self.regex.search(&Input::new(line).span(at..line.len())) else {
                break;
            };
            let (start, end) = (hit.start(), hit.end());
            if start == end
                || (self.whole_word
                    && (line[..start].last().is_some_and(word) || line.get(end).is_some_and(word)))
            {
                at = start + 1;
            } else {
                ranges.push((start, end));
                at = end;
            }
        }
        ranges
    }
}

#[derive(Serialize)]
struct SearchResults<'a> {
    event: &'static str,
    subscription: u64,
    files: &'a [SearchFile],
}

#[derive(Serialize)]
struct SearchFile {
    path: String,
    matches: Vec<SearchMatch>,
}

#[derive(Serialize)]
struct SearchMatch {
    line: u64,
    column: Option<u32>,
    length: Option<u32>,
    text: String,
    ranges: Vec<[u32; 2]>,
    cut_start: bool,
    cut_end: bool,
}

#[derive(Serialize)]
struct SearchEnded {
    event: &'static str,
    subscription: u64,
    reason: &'static str,
    message: Option<String>,
}

fn utf16_map(bytes: &[u8]) -> (String, Vec<u32>) {
    let mut text = String::with_capacity(bytes.len());
    let mut map = Vec::with_capacity(bytes.len() + 1);
    let mut offset = 0;
    for chunk in bytes.utf8_chunks() {
        text.push_str(chunk.valid());
        for ch in chunk.valid().chars() {
            map.extend(std::iter::repeat_n(offset, ch.len_utf8()));
            offset += ch.len_utf16() as u32;
        }
        if !chunk.invalid().is_empty() {
            text.push('\u{fffd}');
            map.extend(std::iter::repeat_n(offset, chunk.invalid().len()));
            offset += 1;
        }
    }
    map.push(offset);
    (text, map)
}

fn preview(
    raw: &[u8],
    truncated: bool,
    git_column: usize,
    ranges: &[(usize, usize)],
) -> SearchMatch {
    let anchor = ranges
        .first()
        .map_or(git_column.saturating_sub(1), |r| r.0)
        .min(raw.len());
    let lead = raw
        .iter()
        .take_while(|&&b| b == b' ' || b == b'\t')
        .count()
        .min(anchor);
    let mut start = lead.max(anchor.saturating_sub(PREVIEW_LEAD_BYTES));
    while start < anchor && raw[start] & 0xc0 == 0x80 {
        start += 1;
    }
    let mut end = raw.len().min(start + PREVIEW_BYTES);
    while end > start && end < raw.len() && raw[end] & 0xc0 == 0x80 {
        end -= 1;
    }
    let (text, map) = utf16_map(&raw[start..end]);
    // Count only the prefix and the first hit outside the window. A very long line need not
    // allocate a UTF-16 map (or a second string) for all 64 KiB.
    let units = |bytes: &[u8]| -> u32 {
        bytes
            .utf8_chunks()
            .map(|c| c.valid().encode_utf16().count() as u32 + u32::from(!c.invalid().is_empty()))
            .sum()
    };
    let column = (git_column <= raw.len()).then(|| units(&raw[..anchor]) + 1);
    let length = ranges.first().map(|&(a, b)| units(&raw[a..b]));
    let ranges = ranges
        .iter()
        .filter_map(|&(a, b)| {
            let a = map[a.clamp(start, end) - start];
            let b = map[b.clamp(start, end) - start];
            (a < b).then_some([a, b])
        })
        .collect();
    SearchMatch {
        line: 0,
        column,
        length,
        text,
        ranges,
        cut_start: start > lead,
        cut_end: end < raw.len() || truncated,
    }
}

/// Read through the delimiter even on overflow, keeping the next field aligned. None means EOF.
fn field(
    input: &mut impl BufRead,
    delimiter: u8,
    cap: usize,
    bytes: &mut Vec<u8>,
) -> io::Result<Option<bool>> {
    bytes.clear();
    let mut truncated = false;
    loop {
        let buffer = input.fill_buf()?;
        if buffer.is_empty() {
            return Ok(None);
        }
        let index = memchr::memchr(delimiter, buffer);
        let count = index.unwrap_or(buffer.len());
        let keep = count.min(cap - bytes.len());
        bytes.extend_from_slice(&buffer[..keep]);
        truncated |= keep != count;
        input.consume(count + usize::from(index.is_some()));
        if index.is_some() {
            return Ok(Some(truncated));
        }
    }
}

fn read_records(
    mut reader: impl BufRead,
    matcher: Matcher,
    tx: mpsc::SyncSender<(String, SearchMatch)>,
) -> io::Result<()> {
    let mut path = Vec::new();
    let mut bytes = Vec::new();
    while let Some(too_long) = field(&mut reader, 0, MAX_PATH_BYTES, &mut path)? {
        let mut number = || -> io::Result<Option<u64>> {
            if field(&mut reader, 0, 20, &mut bytes)? != Some(false) {
                return Ok(None);
            }
            Ok(std::str::from_utf8(&bytes)
                .ok()
                .and_then(|s| s.parse().ok()))
        };
        let line = number()?;
        let column = number()?;
        let Some(truncated) = field(&mut reader, b'\n', MAX_LINE_BYTES, &mut bytes)? else {
            break;
        };
        let (Ok(path), Some(line), Some(column)) = (std::str::from_utf8(&path), line, column)
        else {
            continue;
        };
        if too_long || exec::relative(path).is_err() || has_git_component(Path::new(path)) {
            continue;
        }
        let raw = bytes.strip_suffix(b"\r").unwrap_or(&bytes);
        let mut result = preview(raw, truncated, column as usize, &matcher.ranges(raw));
        result.line = line;
        if tx.send((path.to_owned(), result)).is_err() {
            break;
        }
    }
    Ok(())
}

#[derive(Default)]
struct Control {
    cancelled: AtomicBool,
    pid: Mutex<Option<i32>>,
}

impl Control {
    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        let guard = lock_or_recover(&self.pid);
        if let Some(pid) = *guard {
            // SAFETY: the child leads this group. The worker clears pid under this same lock
            // before reaping, so cancellation cannot signal a reused pid.
            unsafe { libc::kill(-pid, libc::SIGKILL) };
        }
    }

    fn cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
}

pub struct Searches {
    sink: Sink,
    active: Arc<Mutex<HashMap<u64, Arc<Control>>>>,
}

impl Searches {
    pub fn new(writer: SharedWriter, closer: Closer) -> Self {
        Self {
            sink: Sink::new(writer, closer),
            active: Arc::default(),
        }
    }

    fn start(
        &self,
        id: u64,
        root: PathBuf,
        command: (&'static str, Vec<String>),
        matcher: Matcher,
        limits: Limits,
        permit: Permit,
    ) -> Result<(), FileError> {
        let active = Arc::clone(&self.active);
        let control = Arc::new(Control::default());
        {
            let mut entries = lock_or_recover(&active);
            if entries.contains_key(&id) {
                return Err(unsupported("subscription id already in use"));
            }
            if entries.len() >= MAX_SEARCHES {
                return Err(FileError::Busy(format!(
                    "search limit of {MAX_SEARCHES} reached"
                )));
            }
            entries.insert(id, Arc::clone(&control));
        }
        let sink = self.sink.clone();
        let spawned = thread::Builder::new().spawn(move || {
            let _permit = permit;
            let search = Search {
                id,
                sink,
                control,
                limits,
            };
            search.run(root, command, matcher);
            let mut entries = lock_or_recover(&active);
            if entries
                .get(&id)
                .is_some_and(|c| Arc::ptr_eq(c, &search.control))
            {
                entries.remove(&id);
            }
        });
        if let Err(error) = spawned {
            self.cancel(id);
            return Err(error.into());
        }
        Ok(())
    }

    fn cancel(&self, id: u64) {
        let removed = lock_or_recover(&self.active).remove(&id);
        if let Some(control) = removed {
            control.cancel();
        }
    }
}

impl Drop for Searches {
    fn drop(&mut self) {
        for (_, control) in lock_or_recover(&self.active).drain() {
            control.cancel();
        }
    }
}

struct Search {
    id: u64,
    sink: Sink,
    control: Arc<Control>,
    limits: Limits,
}

impl Search {
    fn ended(&self, reason: &'static str, message: Option<String>) {
        if !self.control.cancelled() {
            self.sink.send(&SearchEnded {
                event: "search_ended",
                subscription: self.id,
                reason,
                message,
            });
        }
    }

    fn flush(&self, files: &mut Vec<SearchFile>) -> bool {
        if self.control.cancelled() {
            return false;
        }
        if files.is_empty() {
            return true;
        }
        let sent = self.sink.send(&SearchResults {
            event: "search_results",
            subscription: self.id,
            files,
        });
        files.clear();
        sent
    }

    fn collect(
        &self,
        rx: mpsc::Receiver<(String, SearchMatch)>,
        files: &mut Vec<SearchFile>,
        deadline: Instant,
    ) -> &'static str {
        let mut due = None;
        let mut bytes = 0;
        let mut count = 0;
        loop {
            let now = Instant::now();
            if self.control.cancelled() {
                return "gone";
            }
            if now >= deadline {
                return "timed_out";
            }
            // Check the clock even when the queue never empties: recv_timeout(0) still receives.
            if due.is_some_and(|time| now >= time) || bytes >= self.limits.batch_bytes {
                if !self.flush(files) {
                    return "gone";
                }
                bytes = 0;
                due = None;
                continue;
            }
            match rx.recv_timeout(due.unwrap_or(deadline).min(deadline) - now) {
                Ok((path, hit)) => {
                    if files.is_empty() {
                        let delay = if count == 0 {
                            self.limits.first_flush
                        } else {
                            self.limits.flush_interval
                        };
                        due = Some(Instant::now() + delay);
                    }
                    // Count JSON escapes too: filenames can be almost entirely control bytes.
                    bytes += serde_json::to_vec(&hit).unwrap().len() + 1;
                    if files.last().is_none_or(|f| f.path != path) {
                        bytes += rpc::escaped_len(&path) + 32;
                        files.push(SearchFile {
                            path,
                            matches: Vec::new(),
                        });
                    }
                    files.last_mut().unwrap().matches.push(hit);
                    count += 1;
                    if count >= self.limits.max_matches {
                        return "truncated";
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => return "done",
            }
        }
    }

    fn run(&self, root: PathBuf, (executable, args): (&str, Vec<String>), matcher: Matcher) {
        let environment = listing_environment();
        let env: Vec<_> = environment
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let mut child = match exec::spawn_streaming(&root, executable, &args, &env) {
            Ok(child) => child,
            Err(error) => {
                self.ended("failed", Some(format!("could not start git: {error:?}")));
                return;
            }
        };
        *lock_or_recover(&self.control.pid) = Some(child.id() as i32);
        if self.control.cancelled() {
            self.control.cancel();
        }
        let deadline = Instant::now() + self.limits.deadline;
        let stderr = child.stderr.take().unwrap();
        let errors = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&errors);
        let (finished, drained) = mpsc::channel();
        thread::spawn(move || {
            wr_exec::drain_capped(stderr, 64 * 1024, &sink);
            let _ = finished.send(());
        });
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::sync_channel(1024);
        let reader = thread::spawn(move || {
            read_records(BufReader::with_capacity(64 * 1024, stdout), matcher, tx)
        });
        let mut files = Vec::new();
        let mut reason = self.collect(rx, &mut files, deadline);
        let mut message = None;
        // stdout can close before git exits. Keep the deadline and cancellation live until it
        // really exits; try_wait reaps, so it must run under the same lock as cancel.
        while reason == "done" {
            let mut pid = lock_or_recover(&self.control.pid);
            match child.try_wait() {
                Ok(Some(status)) => {
                    *pid = None;
                    drop(pid);
                    if !matches!(status.code(), Some(0 | 1)) {
                        reason = "failed";
                        // A descendant may still hold the pipe open after git exits.
                        let _ = drained.recv_timeout(Duration::from_millis(100));
                        let errors = lock_or_recover(&errors);
                        let detail = String::from_utf8_lossy(&errors);
                        let line = detail.lines().next().unwrap_or_default().trim();
                        message = Some(if line.is_empty() {
                            format!("git grep exited with {status}")
                        } else {
                            line[..line.floor_char_boundary(500)].into()
                        });
                    } else if let Ok(Err(error)) = reader.join() {
                        reason = "failed";
                        message = Some(error.to_string());
                    }
                    break;
                }
                Ok(None) => {
                    drop(pid);
                    if Instant::now() >= deadline {
                        reason = "timed_out";
                    } else {
                        thread::sleep(Duration::from_millis(2));
                    }
                }
                Err(error) => {
                    reason = "failed";
                    message = Some(error.to_string());
                }
            }
        }
        let running = lock_or_recover(&self.control.pid).take().is_some();
        if running {
            wr_exec::end_tree(&mut child, libc::SIGKILL, Duration::ZERO);
        }
        if reason != "gone" && self.flush(&mut files) {
            self.ended(reason, message);
        }
    }
}

#[cfg(test)]
mod tests;
