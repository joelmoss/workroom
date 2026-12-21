//! Find in Workroom. Git chooses the lines. A bounded reader computes highlights and a separate
//! worker owns the child, so a silent git cannot prevent a flush, cancellation or timeout.
use super::{
    ABANDONED_FILESYSTEM_OPERATIONS, FILESYSTEM_OPERATIONS_BUSY, FILESYSTEM_TIMEOUT, FileError,
    Request, STAT_TIMED_OUT, filesystem_capacity_error, has_git_component, listing_environment,
    root_of, unsupported, with_deadline,
};
use crate::daemon::rpc::{self, Permit, SharedWriter};
use crate::daemon::transport::Closer;
use crate::exec;
use crate::util::lock_or_recover;
use crate::vcs::watch::Sink;
use serde::Serialize;
use serde_json::{Value, json};
use std::cell::RefCell;
use std::collections::HashMap;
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
const LITERAL: &str = ":(literal)";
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

/// Start a search. A refusal that needs no filesystem is the `Err`, on the connection's thread.
/// The root is looked up on the search's own thread under `FILESYSTEM_TIMEOUT`, so a mount that
/// has stopped answering never stalls the connection, and `answer` gets the reply once it has
/// been: `{"subscription"}`, or `NotFound` for a root that is not a directory. The search is
/// registered before that, so a `cancel_search` that follows the reply, or overtakes it, finds it.
pub(super) fn start(
    request: &Request,
    searches: &Searches,
    answer: impl FnOnce(Result<Value, FileError>) + Send + 'static,
) -> Result<(), FileError> {
    let id = subscription(request)?;
    let text = request.query.as_deref().unwrap_or_default();
    if text.is_empty() || text.len() > MAX_QUERY_BYTES || text.contains(['\0', '\n', '\r']) {
        return Err(unsupported("invalid search query"));
    }
    let root = root_of(request)?;
    let query = Query {
        text: text.into(),
        case_sensitive: request.case_sensitive.unwrap_or_default(),
        whole_word: request.whole_word.unwrap_or_default(),
        regex: request.regex.unwrap_or_default(),
        include_ignored: request.include_ignored.unwrap_or_default(),
        pathspecs: pathspecs(request.globs.as_deref().unwrap_or_default())?,
    };
    let matcher = Matcher::new(&query)?;
    if let Some(error) =
        filesystem_capacity_error(&ABANDONED_FILESYSTEM_OPERATIONS, FILESYSTEM_OPERATIONS_BUSY)
    {
        return Err(error);
    }
    let permit = Permit::acquire()
        .ok_or_else(|| FileError::LockContention("too many requests in flight".into()))?;
    let checked = root.clone();
    searches.start_admitted(
        id,
        root,
        search_command(&query),
        matcher,
        Limits::PRODUCTION,
        (permit, move || directory(checked), answer),
    )
}

/// `NotFound` unless `root` is a directory, looked up as the service's other stats are.
fn directory(root: PathBuf) -> Result<(), FileError> {
    let shown = root.display().to_string();
    let is_dir = with_deadline(
        FILESYSTEM_TIMEOUT,
        STAT_TIMED_OUT,
        &ABANDONED_FILESYSTEM_OPERATIONS,
        move || Ok(root.is_dir()),
    )?;
    if is_dir {
        Ok(())
    } else {
        Err(FileError::NotFound(format!("{shown} is not a directory")))
    }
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

#[cfg_attr(test, derive(Clone))]
struct SearchCommand {
    executable: &'static str,
    args: Vec<String>,
    /// First pathspec, when we need to recover indexed paths matching ignore rules.
    recover_from: Option<usize>,
}

fn search_command(query: &Query) -> SearchCommand {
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
    let recover_from = (!query.include_ignored).then_some(args.len());
    args.extend_from_slice(&query.pathspecs);
    SearchCommand {
        executable: "git",
        args,
        recover_from,
    }
}

/// Finds the highlights in a line git matched; git alone decides which lines match. Both modes
/// match bytes and fold case for ASCII only, as git does under LC_ALL=C.
struct Matcher {
    pattern: Pattern,
    /// The line as the pattern reads it (ASCII-lowercased, or NUL-terminated), reused.
    buffer: RefCell<Vec<u8>>,
    whole_word: bool,
}

enum Pattern {
    /// `-F`: the leftmost occurrence, by memmem over the line (lowercased when folding).
    Literal {
        finder: Box<memchr::memmem::Finder<'static>>,
        fold: bool,
    },
    /// `-E`: the C library's POSIX regcomp/regexec, as git's, so the dialect is the system's POSIX
    /// extended syntax and each match is POSIX's leftmost-longest.
    Posix(Posix),
}

/// A compiled extended regex and the C locale it compiles and runs in (`uselocale`, per call and
/// per thread), so bytes stay bytes whatever the process locale.
struct Posix {
    regex: Box<libc::regex_t>,
    locale: libc::locale_t,
}

// SAFETY: the compiled regex and the locale object are owned by this value alone and hold no
// thread-local state: regexec may run on any thread, and `uselocale` takes a locale object made
// on another one. Not `Sync`: the Matcher's buffer is a `RefCell`, so a matcher is used from one
// thread at a time.
unsafe impl Send for Posix {}

/// Makes `locale` the calling thread's until dropped, then puts back what was there.
struct InLocale(libc::locale_t);

impl InLocale {
    fn enter(locale: libc::locale_t) -> Self {
        // SAFETY: `locale` is a live object from newlocale, freed only when its Matcher drops.
        Self(unsafe { libc::uselocale(locale) })
    }
}

impl Drop for InLocale {
    fn drop(&mut self) {
        // SAFETY: the previous locale, as uselocale returned it (possibly LC_GLOBAL_LOCALE).
        unsafe { libc::uselocale(self.0) };
    }
}

impl Matcher {
    fn new(query: &Query) -> Result<Self, FileError> {
        let pattern = if query.regex {
            Pattern::Posix(Posix::new(&query.text, query.case_sensitive)?)
        } else {
            let fold = !query.case_sensitive;
            let needle = if fold {
                query.text.to_ascii_lowercase()
            } else {
                query.text.clone()
            };
            Pattern::Literal {
                finder: Box::new(memchr::memmem::Finder::new(needle.as_bytes()).into_owned()),
                fold,
            }
        };
        Ok(Self {
            pattern,
            buffer: RefCell::new(Vec::new()),
            whole_word: query.whole_word,
        })
    }

    fn ranges(&self, line: &[u8]) -> Vec<(usize, usize)> {
        let mut buffer = self.buffer.borrow_mut();
        buffer.clear();
        let (line, _in_c) = match &self.pattern {
            Pattern::Literal { fold, .. } => {
                if *fold {
                    buffer.extend(line.iter().map(u8::to_ascii_lowercase));
                }
                (line, None)
            }
            Pattern::Posix(posix) => {
                // regexec reads a C string: the line stops at its first NUL.
                let line = &line[..memchr::memchr(0, line).unwrap_or(line.len())];
                buffer.extend_from_slice(line);
                buffer.push(0);
                (line, Some(InLocale::enter(posix.locale)))
            }
        };
        let word = |b: &u8| b.is_ascii_alphanumeric() || *b == b'_';
        let mut ranges = Vec::new();
        let mut at = 0;
        while at < line.len() && ranges.len() < MAX_RANGES {
            let found = match &self.pattern {
                Pattern::Literal { finder, fold } => {
                    let haystack = if *fold { &buffer[..] } else { line };
                    finder
                        .find(&haystack[at..])
                        .map(|start| (at + start, at + start + finder.needle().len()))
                }
                Pattern::Posix(posix) => posix.find(&buffer, line.len(), at),
            };
            let Some((start, end)) = found else {
                break;
            };
            if start == end
                || (self.whole_word
                    && (line[..start].last().is_some_and(word) || line.get(end).is_some_and(word)))
            {
                at = start + 1;
            } else {
                // One byte per match (e.g. `.`) must not spend four highlight slots on one
                // emoji. Keep the original byte end for the next regex search.
                let left = straddled(line, start).map_or(start, |c| c.0);
                let right = straddled(line, end).map_or(end, |c| c.1);
                if ranges.last() != Some(&(left, right)) {
                    ranges.push((left, right));
                }
                at = end;
            }
        }
        ranges
    }
}

/// libc can expand nested counted repetitions during compilation, before git even starts.
/// Bound that expansion conservatively without trying to interpret platform-specific EREs:
/// count every interval, even in an ambiguous escape or bracket expression. A group interval
/// can repeat everything before it, including the expansions of other intervals.
fn bounded_repetitions(text: &str) -> bool {
    const BUDGET: usize = 4096;
    let mut size = text.len();
    for (offset, _) in text.match_indices('{') {
        let rest = &text[offset + 1..];
        let Some((interval, _)) = rest.split_once('}') else {
            break;
        };
        if !interval.bytes().all(|b| b.is_ascii_digit() || b == b',') {
            continue;
        }
        let bound = interval
            .split(',')
            .filter(|s| !s.is_empty())
            .map(|s| s.parse::<usize>().unwrap_or(usize::MAX))
            .max()
            .unwrap_or(1);
        if offset > 0 && matches!(text.as_bytes()[offset - 1], b')' | b'}') {
            size = size.saturating_mul(bound.saturating_add(1));
        } else {
            size = size.saturating_add(bound);
        }
        if size > BUDGET {
            return false;
        }
    }
    true
}

impl Posix {
    fn new(text: &str, case_sensitive: bool) -> Result<Self, FileError> {
        let invalid = |detail: &str| {
            FileError::InvalidPattern(format!("Invalid regular expression: {detail}"))
        };
        if !bounded_repetitions(text) {
            return Err(invalid("counted repetitions are too large"));
        }
        // `start` refused a NUL in the query, and capped it at MAX_QUERY_BYTES.
        let mut pattern = Vec::with_capacity(text.len() + 1);
        pattern.extend_from_slice(text.as_bytes());
        pattern.push(0);
        // SAFETY: "C" is NUL-terminated and always available; a null base makes a new object.
        let locale = unsafe {
            libc::newlocale(
                libc::LC_CTYPE_MASK | libc::LC_COLLATE_MASK,
                c"C".as_ptr(),
                std::ptr::null_mut(),
            )
        };
        if locale.is_null() {
            return Err(invalid("could not make the C locale"));
        }
        // SAFETY: regcomp fills the zeroed regex_t it is given; it stays boxed (never moved by
        // value) until regfree.
        let mut regex: Box<libc::regex_t> = Box::new(unsafe { std::mem::zeroed() });
        let mut flags = libc::REG_EXTENDED;
        if !case_sensitive {
            flags |= libc::REG_ICASE;
        }
        let mut message = [0u8; 256];
        let status = {
            let _in_c = InLocale::enter(locale);
            // SAFETY: `pattern` is NUL-terminated; regerror writes at most the given size,
            // NUL-terminated, and is only asked about a failed compile.
            unsafe {
                let status = libc::regcomp(&mut *regex, pattern.as_ptr().cast(), flags);
                if status != 0 {
                    libc::regerror(status, &*regex, message.as_mut_ptr().cast(), message.len());
                }
                status
            }
        };
        if status != 0 {
            // SAFETY: no thread is in the locale any more (the guard above has put the old one
            // back), and a failed regcomp leaves nothing to regfree.
            unsafe { libc::freelocale(locale) };
            let message = std::ffi::CStr::from_bytes_until_nul(&message)
                .map(|message| message.to_string_lossy().into_owned())
                .unwrap_or_default();
            return Err(invalid(&message));
        }
        Ok(Self { regex, locale })
    }

    /// With the calling thread in `self.locale`, the leftmost-longest match in `buffer[at..len]`.
    /// REG_NOTBOL keeps `^` at the start of the line. Nonstandard word-boundary extensions
    /// may still treat the search offset as a boundary on Apple and musl.
    fn find(&self, buffer: &[u8], len: usize, at: usize) -> Option<(usize, usize)> {
        // SAFETY: regmatch_t is plain integers.
        let mut found: libc::regmatch_t = unsafe { std::mem::zeroed() };
        let not_bol = if at > 0 { libc::REG_NOTBOL } else { 0 };
        #[cfg(any(target_vendor = "apple", all(target_os = "linux", target_env = "gnu")))]
        let (base, flags) = {
            found.rm_so = at as libc::regoff_t;
            found.rm_eo = len as libc::regoff_t;
            (0, libc::REG_STARTEND | not_bol)
        };
        #[cfg(not(any(target_vendor = "apple", all(target_os = "linux", target_env = "gnu"))))]
        let (base, flags) = {
            let _ = len;
            (at, not_bol)
        };
        // SAFETY: `buffer` is NUL-terminated and `base` is within it, and the regex is compiled.
        let status = unsafe {
            libc::regexec(
                &*self.regex,
                buffer[base..].as_ptr().cast(),
                1,
                &mut found,
                flags,
            )
        };
        if status != 0 {
            return None;
        }
        let start = usize::try_from(found.rm_so).ok()?;
        let end = usize::try_from(found.rm_eo).ok()?;
        Some((base + start, base + end))
    }
}

impl Drop for Posix {
    fn drop(&mut self) {
        // SAFETY: compiled by regcomp in `new` and freed once, here; the locale likewise.
        unsafe {
            libc::regfree(&mut *self.regex);
            libc::freelocale(self.locale);
        }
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

/// The valid UTF-8 character that byte `i` falls inside, past its first byte, as `start..end`.
fn straddled(raw: &[u8], i: usize) -> Option<(usize, usize)> {
    if raw.get(i).is_none_or(|&b| b & 0xc0 != 0x80) {
        return None;
    }
    let start = (i.saturating_sub(3)..i)
        .rev()
        .find(|&s| raw[s] & 0xc0 != 0x80)?;
    let width = match raw[start] {
        0xc0..=0xdf => 2,
        0xe0..=0xef => 3,
        0xf0..=0xf7 => 4,
        _ => return None,
    };
    let end = start + width;
    (end > i && end <= raw.len() && std::str::from_utf8(&raw[start..end]).is_ok())
        .then_some((start, end))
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
    let anchor = straddled(raw, anchor).map_or(anchor, |c| c.0);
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
            // An end inside an invalid run (one U+FFFD) still takes in the whole of it.
            let mut b = b.clamp(start, end) - start;
            while b > 0 && b + 1 < map.len() && map[b] == map[b - 1] {
                b += 1;
            }
            let b = map[b];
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
    matcher: &Matcher,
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

    /// `start_admitted` with nothing to check and no one to answer.
    #[cfg(test)]
    fn start(
        &self,
        id: u64,
        root: PathBuf,
        command: SearchCommand,
        matcher: Matcher,
        limits: Limits,
        permit: Permit,
    ) -> Result<(), FileError> {
        self.start_admitted(
            id,
            root,
            command,
            matcher,
            limits,
            (permit, || Ok(()), |_: Result<Value, FileError>| {}),
        )
    }

    /// Register search `id`, then on its own thread, holding `permit`, run `check`, give `answer`
    /// its outcome and, when it passed and nothing cancelled the search meanwhile, run it. A search
    /// that fails its check is forgotten before it is answered, so it never holds a place another
    /// needs.
    fn start_admitted(
        &self,
        id: u64,
        root: PathBuf,
        command: SearchCommand,
        matcher: Matcher,
        limits: Limits,
        (permit, check, answer): (
            Permit,
            impl FnOnce() -> Result<(), FileError> + Send + 'static,
            impl FnOnce(Result<Value, FileError>) + Send + 'static,
        ),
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
            let forget = || {
                let mut entries = lock_or_recover(&active);
                if entries
                    .get(&id)
                    .is_some_and(|c| Arc::ptr_eq(c, &search.control))
                {
                    entries.remove(&id);
                }
            };
            let checked = check();
            let admitted = checked.is_ok();
            if !admitted {
                forget();
            }
            answer(checked.map(|()| json!({"subscription": id})));
            if admitted && !search.control.cancelled() {
                search.run(root, command, matcher);
            }
            forget();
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
        count: &mut usize,
        indexed: &[String],
    ) -> &'static str {
        let mut due = None;
        let mut bytes = 0;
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
                    // A tracked file can be replaced on disk by a directory. Git's literal
                    // pathspec also matches its descendants; none of those are indexed here.
                    if !indexed.is_empty()
                        && indexed
                            .binary_search_by(|spec| spec[LITERAL.len()..].cmp(&path))
                            .is_err()
                    {
                        continue;
                    }
                    if files.is_empty() {
                        let delay = if *count == 0 {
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
                    *count += 1;
                    if *count >= self.limits.max_matches {
                        return "truncated";
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => return "done",
            }
        }
    }

    fn run(&self, root: PathBuf, command: SearchCommand, matcher: Matcher) {
        let environment = listing_environment();
        let env: Vec<_> = environment
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let mut run = Run {
            search: self,
            root: &root,
            env: &env,
            deadline: Instant::now() + self.limits.deadline,
            count: 0,
        };
        match run.search_files(command, matcher) {
            Ok(()) => self.ended("done", None),
            Err(("gone", _)) => {}
            Err((reason, message)) => self.ended(reason, message),
        }
    }
}

/// All git invocations for a search share a deadline, a match budget and one cancellable child slot.
struct Run<'a> {
    search: &'a Search,
    root: &'a Path,
    env: &'a [(&'a str, &'a str)],
    deadline: Instant,
    count: usize,
}

type Stop = (&'static str, Option<String>);

enum Pass {
    Search,
    List,
    Indexed(usize),
}

impl Run<'_> {
    fn search_files(&mut self, command: SearchCommand, matcher: Matcher) -> Result<(), Stop> {
        let SearchCommand {
            executable,
            mut args,
            recover_from,
        } = command;
        let (matcher, _) = self.pass(executable, &args, matcher, Pass::Search)?;
        // --untracked walks the directory, applying exclusions even to indexed files. Recover
        // just those paths, without searching ignored build trees or reading index blobs. Keep
        // this uncommon second pass off the path to the first result.
        let Some(separator) = recover_from else {
            return Ok(());
        };
        let (_, mut list) =
            super::git_ls_files(&["--cached", "--ignored", "--exclude-standard", "-z", "--"]);
        list.extend(args.drain(separator..));
        let (mut matcher, paths) = self.pass("git", &list, matcher, Pass::List)?;
        args.insert(separator - 1, "--no-exclude-standard".into());
        let base = args.len();
        let mut bytes = 0;
        let mut previous = "";
        for raw in paths.split(|&b| b == 0) {
            let Ok(path) = std::str::from_utf8(raw) else {
                continue;
            };
            if path == previous
                || path.len() > MAX_PATH_BYTES
                || exec::relative(path).is_err()
                || has_git_component(Path::new(path))
            {
                continue;
            }
            previous = path;
            // Stay well below ARG_MAX even with the inherited environment. Literal pathspecs
            // prevent metacharacters in a tracked filename from admitting other ignored files.
            if bytes >= 48 * 1024 {
                (matcher, _) = self.pass("git", &args, matcher, Pass::Indexed(base))?;
                args.truncate(base);
                bytes = 0;
            }
            bytes += path.len() + 20;
            args.push(format!("{LITERAL}{path}"));
        }
        if args.len() > base {
            self.pass("git", &args, matcher, Pass::Indexed(base))?;
        }
        Ok(())
    }

    fn pass(
        &mut self,
        executable: &str,
        args: &[String],
        matcher: Matcher,
        pass: Pass,
    ) -> Result<(Matcher, Vec<u8>), Stop> {
        let listing = matches!(pass, Pass::List);
        let indexed = if let Pass::Indexed(base) = pass {
            &args[base..]
        } else {
            &[]
        };
        use std::io::Read;
        let search = self.search;
        let deadline = self.deadline;
        if search.control.cancelled() {
            return Err(("gone", None));
        }
        if Instant::now() >= deadline {
            return Err(("timed_out", None));
        }
        let mut child = exec::spawn_streaming(self.root, executable, args, self.env)
            .map_err(|error| ("failed", Some(format!("could not start git: {error:?}"))))?;
        *lock_or_recover(&search.control.pid) = Some(child.id() as i32);
        if search.control.cancelled() {
            search.control.cancel();
        }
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
        let reader = thread::spawn(move || -> io::Result<_> {
            let mut paths = Vec::new();
            if listing {
                const CAP: u64 = 4 * 1024 * 1024;
                if stdout.take(CAP + 1).read_to_end(&mut paths)? > CAP as usize {
                    return Err(io::Error::other("Tracked ignore list exceeds 4 MiB"));
                }
            } else {
                read_records(BufReader::with_capacity(64 * 1024, stdout), &matcher, tx)?;
            }
            Ok((matcher, paths))
        });
        let mut files = Vec::new();
        let mut reason = search.collect(rx, &mut files, deadline, &mut self.count, indexed);
        let mut message = None;
        // stdout can close before git exits. Keep the deadline and cancellation live until it
        // really exits; try_wait reaps, so it must run under the same lock as cancel.
        while reason == "done" {
            let mut pid = lock_or_recover(&search.control.pid);
            match child.try_wait() {
                Ok(Some(status)) => {
                    *pid = None;
                    drop(pid);
                    if !status.success() && (listing || status.code() != Some(1)) {
                        reason = "failed";
                        // A descendant may still hold the pipe open after git exits.
                        let _ = drained.recv_timeout(Duration::from_millis(100));
                        let errors = lock_or_recover(&errors);
                        let detail = String::from_utf8_lossy(&errors);
                        let line = detail.lines().next().unwrap_or_default().trim();
                        message = Some(if line.is_empty() {
                            let command = if listing { "ls-files" } else { "grep" };
                            format!("git {command} exited with {status}")
                        } else {
                            line[..line.floor_char_boundary(500)].into()
                        });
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
        let running = lock_or_recover(&search.control.pid).take().is_some();
        if running {
            wr_exec::end_tree(&mut child, libc::SIGKILL, Duration::ZERO);
        }
        if reason == "gone" || !search.flush(&mut files) {
            return Err(("gone", None));
        }
        if running {
            return Err((reason, message));
        }
        // A reader error closes stdout and can make git exit with SIGPIPE. Report the cause.
        let output = reader
            .join()
            .map_err(|_| ("failed", Some("Search reader stopped".into())))?
            .map_err(|e| ("failed", Some(e.to_string())))?;
        if reason != "done" {
            return Err((reason, message));
        }
        Ok(output)
    }
}

#[cfg(test)]
mod tests;
