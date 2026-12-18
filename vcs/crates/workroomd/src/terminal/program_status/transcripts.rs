//! Past Claude Code, Codex, pi and oh-my-pi conversations, found in the programs' own transcripts on this
//! machine (#772): the ProgramStatus service's `transcripts`, which the Agents tab's Ended group
//! lists beside the sessions Workroom saw end. On a host the transcripts are the host's, so its
//! daemon lists them and the resume command runs there.
//!
//! **Where.** Claude Code writes each conversation to `<profile>/projects/<cwd, encoded>/<session
//! id>.jsonl`, in the default profile `~/.claude` or the one `CLAUDE_CONFIG_DIR` names; Codex to
//! `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl` (default `~/.codex`). The
//! profiles looked in ([`Roots`]) are the daemon's own variables', the defaults, and every profile
//! Workroom's hooks were installed in (`agent_hooks::recorded_agent_profiles`), so one a variable
//! named only in a login shell is found too. Codex's compressed rollouts (`.jsonl.zst`) and its
//! `archived_sessions` are not read. pi and oh-my-pi write each to `<agent folder>/sessions/<cwd,
//! encoded>/<time>_<session id>.jsonl` (default `~/.pi/agent` and `~/.omp/agent`, or the one
//! `PI_CODING_AGENT_DIR` names, which both read); a session folder chosen some other way (pi's
//! `--session-dir` or `sessionDir` setting) is not looked in, and oh-my-pi's subagents, kept a
//! folder below their conversation's, are not listed. A shared folder is walked once; the
//! session's own records, then its folder and the recorded profiles, decide which program
//! resumes it ([`AgentRoot`]).
//!
//! **Scoped.** A request's paths count as given and as `realpath` resolves them ([`Wanted`]). A
//! scoped request walks only the Claude project folders whose name can be one of them encoded as
//! Claude encodes its cwd ([`claude_folder`]), and Codex's date folders newest first, stopping
//! once it has [`MAX_FILES`] rollouts the cache doesn't already know it doesn't want. pi's session
//! folders are narrowed as Claude's are ([`pi_folder`]) only under pi-only roots. Every folder
//! oh-my-pi can write in is walked and the cwd read from the file decides.
//!
//! **Reading, bounded.** Every candidate is stat'd first (no symlink below a root is followed, a
//! Claude project folder is not recursed into, Codex's tree is read at its fixed depth), sorted
//! newest first, and at most [`MAX_FILES`] of those that can match are looked at. Each is opened
//! `O_NOFOLLOW|O_NONBLOCK` and read only while it is a regular file. Its head is read until its
//! `cwd` is known, line by line, so a filtered request reads little of a file it won't list; a
//! listed file is then read to the end,
//! at most [`MAX_FILE_BYTES`] and the request's [`READ_BUDGET`] in all, counting its messages by
//! bytes (a line holding a user or assistant message's marker, never parsed) and parsing only
//! lines of at most [`MAX_LINE`] that can still add a field. A file that can't be read, isn't
//! UTF-8 JSON lines, or names no UUID-shaped id is skipped silently.
//!
//! **Cached** by path, modification time and size ([`Cache`]), so a refresh rereads only the
//! files that changed. A count cut by the request's budget is not cached, so the next request
//! finishes it.
//!
//! **One at a time.** The daemon's requests go through one [`Scanner`](scanner::Scanner): one
//! scan runs at a time,
//! a request joins the one running or queued for its scope, and each is answered within
//! [`DEADLINE`](scanner::DEADLINE) with what has been found by then, so a stalled mount never leaves the app waiting.
//!
//! **Untrusted.** Transcript text is the program's and the model's. Every string shown is made safe
//! as a record's message is ([`super::sanitize`]); a session id is only ever a UUID, since it goes
//! into a command; a `cwd` must be an absolute path with no control characters; and the profile a
//! resume names is the folder scanned, never anything a file says.
//!
//! **Running.** Each reply, whichever path answers it, says which of its rows a live program holds
//! now (`running`, [`running`]); that is never cached.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};

use memchr::memmem;
use serde::Serialize;
use serde_json::{Value, json};

use super::agent::Program;
use crate::commands::agent_hooks::{self, Profiles};
use crate::util::lock_or_recover;
use wr_protocol::envelope::MAX_ENVELOPE_PAYLOAD;

pub mod running;
pub mod scanner;
pub use scanner::SCANNER;
#[cfg(test)]
use scanner::Scanner;

/// The most transcript files one request looks at, newest first: past it, older conversations are
/// not listed (`truncated`).
pub const MAX_FILES: usize = 2000;
/// The most bytes read of one file. A long Claude conversation is tens of MiB; one past this has
/// its messages counted to here (`messagesCapped`).
pub const MAX_FILE_BYTES: u64 = 64 << 20;
/// The most bytes of files not yet cached that one request reads in all, so a first scan of a
/// large history is bounded too. Past it, a listed file's count stops where it is, uncached.
pub const READ_BUDGET: u64 = 1 << 30;
/// How far into a file its fields (cwd, branch, model, first prompt) are looked for.
pub const HEAD_BYTES: u64 = 8 << 20;
/// The longest line parsed. A longer one (a pasted file, a big tool result) is counted, not parsed.
pub const MAX_LINE: usize = 1 << 20;
/// The conversations a request lists when it names no `limit`, and the most it may name.
pub const DEFAULT_LIMIT: usize = 200;
pub const MAX_LIMIT: usize = 1000;
/// The most bytes of a title, branch or model shown; a first prompt is cut at `limits::MAX_TEXT`.
const MAX_SHORT: usize = 256;
/// The reply's rows stop before they pass one envelope, with room for the wrapper and for the
/// `running` each reply adds to its rows ([`running::ROOM`]).
const MAX_REPLY: usize = MAX_ENVELOPE_PAYLOAD - 4096 - running::ROOM;
/// How much of a file is read at a time.
const CHUNK: usize = 256 << 10;

/// The caps one request runs under: the constants above, or a test's smaller ones.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Caps {
    pub files: usize,
    pub file_bytes: u64,
    pub budget: u64,
    pub reply: usize,
}

impl Caps {
    pub const DAEMON: Caps = Caps {
        files: MAX_FILES,
        file_bytes: MAX_FILE_BYTES,
        budget: READ_BUDGET,
        reply: MAX_REPLY,
    };
}

/// What one request may still read.
struct Budget {
    left: u64,
    file_bytes: u64,
}

/// The user-message markers Codex's prompt starts after, as Codex's own preview strips it.
const CODEX_REQUEST_PREFIX: &str = "## My request for Codex:";

/// Texts Claude Code records as a user message that the user didn't type: a slash command's
/// echo, its output, a shell escape's, an interruption.
const CLAUDE_NOT_PROMPTS: &[&str] = &[
    "<command-",
    "<local-command-",
    "<bash-",
    "<system-reminder>",
    "[Request interrupted",
    "Caveat:",
];

/// The places one program's transcripts are looked for.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Roots {
    /// Claude profiles, each with whether it is the default (`~/.claude`).
    pub claude: Vec<(PathBuf, bool)>,
    /// Codex homes, each with whether it is the default (`~/.codex`).
    pub codex: Vec<(PathBuf, bool)>,
    /// pi agent folders, each with whether it is the default (`~/.pi/agent`).
    pub pi: Vec<(PathBuf, bool)>,
    /// oh-my-pi agent folders, each with whether it is the default (`~/.omp/agent`).
    pub omp: Vec<(PathBuf, bool)>,
    /// Both programs read this override. Keep it apart from their own profile records.
    agent_dir: Option<PathBuf>,
}

impl Roots {
    /// The roots under `home`: `claude_config_dir`'s and the default, then each `recorded`, and
    /// the same for Codex, each once. A relative variable is ignored, as Claude and Codex would
    /// read it against a cwd the daemon doesn't share. pi's and oh-my-pi's are their defaults and
    /// each `recorded`; [`Roots::with_agent_dir`] adds the one their variable names.
    pub fn new(
        home: &Path,
        claude_config_dir: Option<PathBuf>,
        codex_home: Option<PathBuf>,
        recorded: Profiles,
    ) -> Roots {
        let list = Roots::list;
        Roots {
            pi: list(None, Program::Pi.default_profile(home), recorded.pi),
            omp: list(None, Program::Omp.default_profile(home), recorded.omp),
            agent_dir: None,
            claude: list(
                claude_config_dir,
                Program::Claude.default_profile(home),
                recorded.claude,
            ),
            codex: list(
                codex_home,
                Program::Codex.default_profile(home),
                recorded.codex,
            ),
        }
    }

    /// One program's roots: `named`, then `default`, then each of `recorded`, each once and only
    /// when absolute, with whether it is `default`.
    fn list(
        named: Option<PathBuf>,
        default: PathBuf,
        recorded: Vec<PathBuf>,
    ) -> Vec<(PathBuf, bool)> {
        let mut out: Vec<(PathBuf, bool)> = Vec::new();
        for path in named
            .into_iter()
            .chain([default.clone()])
            .chain(recorded)
            .filter(|path| path.is_absolute())
        {
            if !out.iter().any(|(seen, _)| *seen == path) {
                let is_default = path == default;
                out.push((path, is_default));
            }
        }
        out
    }

    /// Include the shared folder `PI_CODING_AGENT_DIR` names; a relative one is ignored.
    pub fn with_agent_dir(mut self, agent_dir: Option<PathBuf>) -> Roots {
        self.agent_dir = agent_dir.filter(|path| path.is_absolute());
        self
    }

    /// Group aliases before narrowing by folder name, even when only `sessions` is linked.
    fn agent_roots(&self) -> HashMap<PathBuf, AgentRoot<'_>> {
        let mut roots = HashMap::<_, AgentRoot<'_>>::new();
        let sessions = |profile: &Path| std::fs::canonicalize(profile.join("sessions")).ok();
        if let Some(named) = &self.agent_dir
            && let Some(dir) = sessions(named)
        {
            roots.entry(dir).or_default().named = Some(named);
        }
        for (program, profiles) in [(Program::Pi, &self.pi), (Program::Omp, &self.omp)] {
            for profile in profiles {
                let Some(dir) = sessions(&profile.0) else {
                    continue;
                };
                let root = roots.entry(dir).or_default();
                let slot = if program == Program::Pi {
                    &mut root.pi
                } else {
                    &mut root.omp
                };
                slot.get_or_insert(profile);
            }
        }
        roots
    }

    /// The roots of this process: `HOME`, `CLAUDE_CONFIG_DIR`, `CODEX_HOME` and
    /// `PI_CODING_AGENT_DIR`, and the hooks' records under `HOME`. None without an absolute `HOME`.
    pub fn from_env() -> Option<Roots> {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .filter(|home| home.is_absolute())?;
        let var = |name: &str| std::env::var_os(name).map(PathBuf::from);
        Some(
            Roots::new(
                &home,
                var(Program::Claude.variable()),
                var(Program::Codex.variable()),
                agent_hooks::recorded_agent_profiles(&home),
            )
            .with_agent_dir(var(Program::Pi.variable())),
        )
    }
}

/// The profiles pointing at one real `sessions` tree. The override alone is evidence for
/// neither program; defaults and hook records are specific to one of them.
#[derive(Clone, Copy, Default)]
struct AgentRoot<'a> {
    named: Option<&'a Path>,
    pi: Option<&'a (PathBuf, bool)>,
    omp: Option<&'a (PathBuf, bool)>,
}

impl<'a> AgentRoot<'a> {
    fn pi_only(self) -> bool {
        self.named.is_none() && self.omp.is_none()
    }

    /// In a shared tree, use the file's own evidence before guessing. Only oh-my-pi has
    /// home-relative and temp-relative folders. Both use `--…--` for absolute paths, so
    /// prefer oh-my-pi there only if it alone has the profile recorded.
    fn resume(self, path: &Path, writer: Option<Program>) -> (Program, Option<&'a Path>) {
        let program = if self.pi_only() {
            Program::Pi
        } else if self.named.is_none() && self.pi.is_none() {
            Program::Omp
        } else if let Some(writer) = writer {
            writer
        } else if self.omp.is_some() && self.pi.is_none()
            || path.parent().and_then(Path::file_name).is_some_and(|name| {
                let name = name.as_encoded_bytes();
                !name.starts_with(b"--") || !name.ends_with(b"--")
            })
        {
            Program::Omp
        } else {
            Program::Pi
        };
        let own = if program == Program::Pi {
            self.pi
        } else {
            self.omp
        };
        let profile = match own {
            Some((path, true)) if self.named.is_none_or(|named| named == path) => None,
            _ => self.named.or_else(|| own.map(|(path, _)| path.as_path())),
        };
        (program, profile)
    }
}

/// Which conversations a request wants, by the `cwd` each transcript records.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Scope {
    /// Every one.
    All,
    /// Those whose cwd is this path.
    Cwd(String),
    /// Those whose cwd is one of these paths or inside one.
    Under(Vec<String>),
}

/// Whether `cwd` is `path` or inside it.
fn is_under(cwd: &str, path: &str) -> bool {
    cwd == path
        || (cwd.starts_with(path)
            && (path.ends_with('/') || cwd.as_bytes().get(path.len()) == Some(&b'/')))
}

/// A scope as a scan matches it: each path as the request gave it and, when it exists and
/// resolves elsewhere, as `realpath` resolves it, so a workroom reached through a link matches
/// what Claude or Codex recorded either way. Resolved on the scan's thread, never a connection's,
/// since a stalled mount can hang `realpath` too.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct Wanted {
    all: bool,
    /// The cwds wanted exactly.
    exact: Vec<String>,
    /// The paths whose own cwd, or one inside them, is wanted.
    under: Vec<String>,
}

impl Wanted {
    fn of(scope: &Scope) -> Wanted {
        let forms = |path: &String| {
            let mut out = vec![path.clone()];
            if let Some(real) = std::fs::canonicalize(path)
                .ok()
                .and_then(|real| real.to_str().map(|real| trimmed(real).to_owned()))
                .filter(|real| real != path)
            {
                out.push(real);
            }
            out
        };
        match scope {
            Scope::All => Wanted {
                all: true,
                ..Wanted::default()
            },
            Scope::Cwd(path) => Wanted {
                exact: forms(path),
                ..Wanted::default()
            },
            Scope::Under(paths) => Wanted {
                under: paths.iter().flat_map(forms).collect(),
                ..Wanted::default()
            },
        }
    }

    fn matches(&self, cwd: &str) -> bool {
        self.all
            || self.exact.iter().any(|path| path == cwd)
            || self.under.iter().any(|path| is_under(cwd, path))
    }

    /// Whether the Claude project folder named `name` can hold a conversation this wants: a
    /// superset, since Claude's encoding is lossy and the cwd read from the file decides.
    fn claude_folder(&self, name: &str) -> bool {
        if self.all || self.under.iter().any(|path| path == "/") {
            return true;
        }
        // Folders named by an older Claude, which replaced fewer characters, compare alike.
        let name = claude_folder(name);
        self.exact
            .iter()
            .any(|path| folder_may_hold(&name, &claude_folder(path), false))
            || self
                .under
                .iter()
                .any(|path| folder_may_hold(&name, &claude_folder(path), true))
    }
}

impl Wanted {
    /// Whether pi's session folder named `name` can hold a conversation this wants: a superset,
    /// since pi's encoding is lossy too and the cwd read from the file decides.
    fn pi_folder(&self, name: &str) -> bool {
        if self.all || self.under.iter().any(|path| path == "/") {
            return true;
        }
        self.exact.iter().any(|path| name == pi_folder(path))
            || self.under.iter().any(|path| {
                let folder = pi_folder(path);
                // A cwd inside `path` continues its encoding with the `-` of a `/`.
                let inside = &folder[..folder.len() - 1];
                name == folder || name.starts_with(inside)
            })
    }
}

/// The folder pi keeps a cwd's conversations in, below `<agent folder>/sessions/`: the cwd
/// without its leading `/`, each `/`, `\` and `:` replaced by `-`, between `--` and `--`
/// (`/work/my.app` is `--work-my.app--`), as pi's session format documents.
fn pi_folder(cwd: &str) -> String {
    let inner: String = cwd
        .strip_prefix('/')
        .unwrap_or(cwd)
        .chars()
        .map(|c| {
            if matches!(c, '/' | '\\' | ':') {
                '-'
            } else {
                c
            }
        })
        .collect();
    format!("--{inner}--")
}

/// The longest project folder name Claude Code writes whole; a longer one is cut to this many
/// characters and given `-<hash>`.
const CLAUDE_FOLDER_MAX: usize = 200;

/// The folder Claude Code keeps a cwd's conversations in, below `<profile>/projects/`: every
/// character but an ASCII letter or digit replaced by `-`, one for each UTF-16 unit, as Claude
/// Code's `cwd.replace(/[^a-zA-Z0-9]/g, "-")` does (`/work/my.app` is `-work-my-app`). Past
/// [`CLAUDE_FOLDER_MAX`] it is cut there and a hash of the cwd follows, which [`folder_may_hold`]
/// matches by the cut prefix rather than by reproducing.
fn claude_folder(cwd: &str) -> String {
    let mut out = String::with_capacity(cwd.len());
    for c in cwd.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c);
        } else {
            for _ in 0..c.len_utf16() {
                out.push('-');
            }
        }
    }
    out
}

/// Whether the folder named `name` (as [`claude_folder`] normalizes it) can be that of the cwd
/// encoded as `encoded`, or, `under`, of one inside it.
fn folder_may_hold(name: &str, encoded: &str, under: bool) -> bool {
    let (name, encoded) = (name.as_bytes(), encoded.as_bytes());
    if name.len() > CLAUDE_FOLDER_MAX {
        // Cut and hashed: the first CLAUDE_FOLDER_MAX characters are the cwd's.
        let head = &name[..CLAUDE_FOLDER_MAX];
        return if encoded.len() > CLAUDE_FOLDER_MAX || (under && encoded.len() == CLAUDE_FOLDER_MAX)
        {
            encoded.starts_with(head)
        } else {
            under && head.starts_with(encoded) && head[encoded.len()] == b'-'
        };
    }
    if under {
        name.starts_with(encoded) && name.get(encoded.len()).is_none_or(|b| *b == b'-')
    } else {
        name == encoded
    }
}

/// A request: `{cwd?, under?, limit?}`, at most one of `cwd` and `under`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    pub scope: Scope,
    pub limit: usize,
}

impl Request {
    /// `request`'s fields, or `None` for one that isn't a well-formed `transcripts`.
    pub fn parse(request: &Value) -> Option<Request> {
        let path = |value: &Value| {
            value
                .as_str()
                .filter(|path| path.starts_with('/'))
                .map(|path| trimmed(path).to_owned())
        };
        let scope = match (request.get("cwd"), request.get("under")) {
            (None, None) => Scope::All,
            (Some(cwd), None) => Scope::Cwd(path(cwd)?),
            (None, Some(Value::Array(paths))) => {
                Scope::Under(paths.iter().map(path).collect::<Option<Vec<_>>>()?)
            }
            _ => return None,
        };
        let limit = match request.get("limit") {
            None => DEFAULT_LIMIT,
            Some(limit) => usize::try_from(limit.as_u64()?).ok()?.clamp(1, MAX_LIMIT),
        };
        Some(Request { scope, limit })
    }
}

/// A path without its trailing slashes, `/` itself kept.
fn trimmed(path: &str) -> &str {
    let out = path.trim_end_matches('/');
    if out.is_empty() { "/" } else { out }
}

/// The command that resumes a conversation, in its `cwd`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Resume {
    pub argv: Vec<String>,
    /// Variables to set for it: the profile, when it isn't the default.
    pub env: BTreeMap<String, String>,
}

/// One past conversation, as the reply lists it, camelCased: "program", "sessionId", "cwd",
/// "branch", "model", "title", "messages", "messagesCapped", "firstPrompt", "updatedAt",
/// "transcriptPath", "configDir", "codexHome", "agentDir" and "resume" (its "argv" and "env").
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Transcript {
    pub program: Program,
    pub session_id: String,
    pub cwd: String,
    pub branch: Option<String>,
    pub model: Option<String>,
    /// Claude's title for it: the user's (`/rename`), else its own summary. Null from Codex.
    /// pi's and oh-my-pi's name for the session, when it has one.
    pub title: Option<String>,
    /// Lines recording a user or an assistant message, as each program writes them: for Claude,
    /// tool results and each part of a reply count.
    pub messages: u64,
    /// The count stopped short of the end: the file is past `MAX_FILE_BYTES`, or this request's
    /// `READ_BUDGET` ran out (a later request finishes it).
    pub messages_capped: bool,
    pub first_prompt: Option<String>,
    /// The file's modification time, wall-clock ms.
    pub updated_at: u64,
    pub transcript_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub config_dir: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codex_home: Option<String>,
    /// pi's or oh-my-pi's agent folder it was found under, when that isn't the default.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_dir: Option<String>,
    pub resume: Resume,
}

/// What reading one file found.
#[derive(Debug, Clone, Default)]
struct Found {
    session_id: Option<String>,
    /// Only file evidence is cached, never which program the current roots suggest.
    writer: Option<Program>,
    /// `Some(None)` once the cwd is known to be missing or unusable.
    cwd: Option<Option<String>>,
    branch: Option<String>,
    model: Option<String>,
    title: Option<String>,
    /// Claude's user-given title, which wins over its own.
    custom_title: bool,
    first_prompt: Option<String>,
    /// Claude: the first slash command run alone, the first prompt when there is no other.
    first_command: Option<String>,
    /// Codex: the first `session_meta` was seen. pi and oh-my-pi: the session's header was.
    meta_seen: bool,
    /// Codex: a sub-agent's thread, which isn't resumed on its own.
    subagent: bool,
    messages: u64,
    /// Read to the end (or to `MAX_FILE_BYTES`), so `messages` is the whole count.
    whole: bool,
    capped: bool,
    /// Stopped by the request's budget, so not to be cached.
    budget_cut: bool,
}

/// The modification time (ns) and size a cache entry was read at.
type Stamp = (i128, u64);

/// Files read, by path, at the stamp they were read at.
pub struct Cache {
    entries: Mutex<HashMap<PathBuf, (Stamp, Found)>>,
    /// Files opened, for tests to see what a request reread.
    opened: AtomicU64,
    /// Files stat'd by the walk, for tests to see where it stopped.
    statted: AtomicU64,
}

impl Default for Cache {
    fn default() -> Self {
        Self::new()
    }
}

impl Cache {
    pub fn new() -> Cache {
        Cache {
            entries: Mutex::new(HashMap::new()),
            opened: AtomicU64::new(0),
            statted: AtomicU64::new(0),
        }
    }

    /// How many files this cache's requests have opened.
    #[cfg(test)]
    pub fn opened(&self) -> u64 {
        self.opened.load(Ordering::Relaxed)
    }

    /// How many files this cache's requests' walks have stat'd.
    #[cfg(test)]
    pub fn statted(&self) -> u64 {
        self.statted.load(Ordering::Relaxed)
    }
}

/// Whether `entries` hold `candidate`, unchanged, as one `wanted` won't list: a cwd it doesn't
/// want, or read whole and no conversation of its own (no messages, a Codex sub-agent's). Such a
/// file costs no read, so it doesn't count against the request's file cap.
fn known_unwanted(
    entries: &HashMap<PathBuf, (Stamp, Found)>,
    candidate: &Candidate<'_>,
    wanted: &Wanted,
) -> bool {
    entries.get(&candidate.path).is_some_and(|(stamp, found)| {
        *stamp == candidate.stamp
            && (unwanted(found, wanted) || (found.whole && (found.subagent || found.messages == 0)))
    })
}

/// Whether `found`'s cwd is known and isn't one `wanted` wants.
fn unwanted(found: &Found, wanted: &Wanted) -> bool {
    found
        .cwd
        .as_ref()
        .is_some_and(|cwd| !cwd.as_deref().is_some_and(|cwd| wanted.matches(cwd)))
}

/// What a scan tells its caller as it goes: each row once it is in the reply (the [`Scanner`](scanner::Scanner)
/// answers a request past its deadline with those), and each file just before it is opened (a
/// test's stall).
#[derive(Default)]
pub struct Hooks<'a> {
    pub row: Option<&'a mut dyn FnMut(&Value)>,
    pub reading: Option<&'a dyn Fn(&Path)>,
}

/// The daemon's one cache.
pub static CACHE: LazyLock<Cache> = LazyLock::new(Cache::new);

/// A transcript file found by the walk.
struct Candidate<'a> {
    source: Source<'a>,
    path: PathBuf,
    stamp: Stamp,
}

/// Claude and Codex have one profile (absent for the default). An agent root can serve both
/// pi and oh-my-pi, which share a reader but may need different profiles to resume.
#[derive(Clone, Copy)]
enum Source<'a> {
    Claude(Option<&'a Path>),
    Codex(Option<&'a Path>),
    Agent(AgentRoot<'a>),
}

/// Whether `name` is a pi or oh-my-pi session file: `<time>_<session id>.jsonl`.
fn is_pi_session(name: &str) -> bool {
    name.strip_suffix(".jsonl")
        .and_then(|stem| stem.rsplit_once('_'))
        .is_some_and(|(_, id)| is_uuid(id))
}

/// The reply to `request` over `roots`: `{transcripts: [...], truncated}`. The daemon asks
/// through its [`Scanner`](scanner::Scanner).
#[cfg(test)]
pub fn list(request: &Request, roots: &Roots, cache: &Cache) -> Value {
    list_with(request, roots, cache, Caps::DAEMON, Hooks::default())
}

/// [`list`] under `caps`, telling `hooks` as it goes.
pub fn list_with(
    request: &Request,
    roots: &Roots,
    cache: &Cache,
    caps: Caps,
    mut hooks: Hooks<'_>,
) -> Value {
    let wanted = Wanted::of(&request.scope);
    let Walk {
        mut candidates,
        listed,
        more,
    } = walk(roots, &wanted, cache, caps.files);
    // Forget the files no longer there: in the folders this walk listed, or anywhere when it
    // listed every one.
    let present: HashSet<&Path> = candidates.iter().map(|c| c.path.as_path()).collect();
    let everywhere = wanted.all && !more;
    lock_or_recover(&cache.entries).retain(|path, _| {
        present.contains(path.as_path())
            || !(everywhere || path.parent().is_some_and(|dir| listed.contains(dir)))
    });
    drop(present);
    candidates.sort_by(|a, b| b.stamp.0.cmp(&a.stamp.0).then(a.path.cmp(&b.path)));
    let mut truncated = more;
    let mut budget = Budget {
        left: caps.budget,
        file_bytes: caps.file_bytes,
    };
    let mut seen_ids: HashSet<(Program, String)> = HashSet::new();
    let mut rows: Vec<Value> = Vec::new();
    let mut size = 0usize;
    // The candidates looked at: not those the cache already knows this request doesn't want.
    let mut looked = 0usize;
    for candidate in &candidates {
        if rows.len() == request.limit {
            truncated = true;
            break;
        }
        if known_unwanted(&lock_or_recover(&cache.entries), candidate, &wanted) {
            continue;
        }
        if looked == caps.files {
            truncated = true;
            break;
        }
        looked += 1;
        let transcript = match read_candidate(candidate, &wanted, cache, &mut budget, &hooks) {
            Ok(Some(transcript)) => transcript,
            Ok(None) => continue,
            // The rest waits for the next request, which finds what this one read cached.
            Err(OutOfBudget) => {
                truncated = true;
                break;
            }
        };
        if !seen_ids.insert((transcript.program, transcript.session_id.clone())) {
            continue;
        }
        let row = json!(transcript);
        let cost = serde_json::to_vec(&row).map_or(usize::MAX, |bytes| bytes.len() + 1);
        if size + cost > caps.reply {
            truncated = true;
            break;
        }
        size += cost;
        if let Some(row_hook) = hooks.row.as_mut() {
            row_hook(&row);
        }
        rows.push(row);
    }
    json!({"transcripts": rows, "truncated": truncated})
}

/// What the walk found.
struct Walk<'a> {
    candidates: Vec<Candidate<'a>>,
    /// The folders whose files it listed, in which a cached file not found is gone.
    listed: HashSet<PathBuf>,
    /// It stopped with Codex date folders left, so older ones may exist.
    more: bool,
}

/// The candidates under `roots` that `wanted` can want: every Claude project folder that can
/// hold one, and each Codex home's date folders newest first, until `files` of their rollouts
/// aren't known (`cache`) to be unwanted. A root two profiles share (a linked `projects`) is
/// walked once.
fn walk<'a>(roots: &'a Roots, wanted: &Wanted, cache: &Cache, files: usize) -> Walk<'a> {
    let mut out = Walk {
        candidates: Vec::new(),
        listed: HashSet::new(),
        more: false,
    };
    let mut seen_roots: HashSet<PathBuf> = HashSet::new();
    let mut root_of = |profile: &Path, sub: &str| {
        let canonical = std::fs::canonicalize(profile.join(sub)).ok()?;
        (canonical.is_dir() && seen_roots.insert(canonical.clone())).then_some(canonical)
    };
    for (profile, is_default) in &roots.claude {
        let Some(projects) = root_of(profile, "projects") else {
            continue;
        };
        let source = Source::Claude((!is_default).then_some(profile.as_path()));
        for project in dirs(&projects) {
            // A name that isn't UTF-8 can't be compared, so it is kept.
            if project
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| !wanted.claude_folder(name))
            {
                continue;
            }
            let is_session = |name: &str| name.strip_suffix(".jsonl").is_some_and(is_uuid);
            for (path, stamp) in stat_files(&project, is_session, cache) {
                out.candidates.push(Candidate {
                    source,
                    path,
                    stamp,
                });
            }
            out.listed.insert(project);
        }
    }
    let is_rollout = |name: &str| name.starts_with("rollout-") && name.ends_with(".jsonl");
    for (profile, is_default) in &roots.codex {
        let Some(sessions) = root_of(profile, "sessions") else {
            continue;
        };
        let source = Source::Codex((!is_default).then_some(profile.as_path()));
        let mut counted = 0usize;
        let days = newest_first(dirs(&sessions)).into_iter().flat_map(|year| {
            newest_first(dirs(&year))
                .into_iter()
                .flat_map(|month| newest_first(dirs(&month)))
        });
        for day in days {
            if counted >= files {
                out.more = true;
                break;
            }
            let found = stat_files(&day, is_rollout, cache);
            let entries = lock_or_recover(&cache.entries);
            for (path, stamp) in found {
                let candidate = Candidate {
                    source,
                    path,
                    stamp,
                };
                if !known_unwanted(&entries, &candidate, wanted) {
                    counted += 1;
                }
                out.candidates.push(candidate);
            }
            drop(entries);
            out.listed.insert(day);
        }
    }
    // pi and oh-my-pi: one folder per cwd under `sessions`, each conversation a file in it. A
    // conversation's subagents (oh-my-pi) are a folder further down, which is not gone into.
    for (sessions, root) in roots.agent_roots() {
        if seen_roots.contains(&sessions) {
            continue;
        }
        let source = Source::Agent(root);
        for folder in dirs(&sessions) {
            if root.pi_only()
                && folder
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| !wanted.pi_folder(name))
            {
                continue;
            }
            for (path, stamp) in stat_files(&folder, is_pi_session, cache) {
                out.candidates.push(Candidate {
                    source,
                    path,
                    stamp,
                });
            }
            out.listed.insert(folder);
        }
    }
    out
}

/// `dirs` by name, last first: Codex's `YYYY`, `MM` and `DD` folders newest first.
fn newest_first(mut dirs: Vec<PathBuf>) -> Vec<PathBuf> {
    dirs.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
    dirs
}

/// The real folders in `dir`, never a link to one.
fn dirs(dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
        .map(|entry| entry.path())
        .collect()
}

/// The regular files in `dir` whose names `keep`, never a link or a FIFO, with their stamps:
/// only those are stat'd.
fn stat_files(dir: &Path, keep: impl Fn(&str) -> bool, cache: &Cache) -> Vec<(PathBuf, Stamp)> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter(|entry| entry.file_name().to_str().is_some_and(&keep))
        .filter_map(|entry| {
            cache.statted.fetch_add(1, Ordering::Relaxed);
            let metadata = entry.metadata().ok()?;
            metadata
                .file_type()
                .is_file()
                .then(|| (entry.path(), stamp_of(&metadata)))
        })
        .collect()
}

fn stamp_of(metadata: &std::fs::Metadata) -> Stamp {
    let ns = i128::from(metadata.mtime()) * 1_000_000_000 + i128::from(metadata.mtime_nsec());
    (ns, metadata.size())
}

/// Whether `id` is a UUID: 8-4-4-4-12 hex digits.
fn is_uuid(id: &str) -> bool {
    let bytes = id.as_bytes();
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => *b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

/// The request's read budget ran out before a file it had to read.
struct OutOfBudget;

/// `candidate` as a row when it is a conversation `wanted` wants, read or from `cache`.
fn read_candidate(
    candidate: &Candidate<'_>,
    wanted: &Wanted,
    cache: &Cache,
    budget: &mut Budget,
    hooks: &Hooks<'_>,
) -> Result<Option<Transcript>, OutOfBudget> {
    let cached = lock_or_recover(&cache.entries)
        .get(&candidate.path)
        .filter(|(stamp, _)| *stamp == candidate.stamp)
        .map(|(_, found)| found.clone());
    let wants = |found: &Found| {
        found
            .cwd
            .as_ref()
            .is_some_and(|cwd| cwd.as_deref().is_some_and(|cwd| wanted.matches(cwd)))
    };
    let found = match cached {
        // Only its head was read, for a request that didn't want it.
        Some(found) if !found.whole && wants(&found) => None,
        cached => cached,
    };
    let found = match found {
        Some(found) => found,
        None if budget.left == 0 => return Err(OutOfBudget),
        None => {
            if let Some(reading) = hooks.reading {
                reading(&candidate.path);
            }
            let Some(found) = read_file(candidate, wanted, cache, budget) else {
                return Ok(None);
            };
            remember(cache, candidate, &found);
            found
        }
    };
    Ok((found.whole && wants(&found))
        .then(|| transcript(candidate, found))
        .flatten())
}

/// Keeps what reading found, unless the request's budget cut it short.
fn remember(cache: &Cache, candidate: &Candidate<'_>, found: &Found) {
    if !found.budget_cut {
        lock_or_recover(&cache.entries)
            .insert(candidate.path.clone(), (candidate.stamp, found.clone()));
    }
}

/// The row for what reading found, or `None` for no conversation to list.
fn transcript(candidate: &Candidate<'_>, found: Found) -> Option<Transcript> {
    if found.subagent || found.messages == 0 {
        return None;
    }
    let cwd = found.cwd.flatten()?;
    let (program, profile) = match candidate.source {
        Source::Claude(profile) => (Program::Claude, profile),
        Source::Codex(profile) => (Program::Codex, profile),
        Source::Agent(root) => root.resume(&candidate.path, found.writer),
    };
    let session_id = match program {
        // The walk accepted only UUID file names for Claude.
        Program::Claude => candidate.path.file_stem()?.to_str()?.to_owned(),
        Program::Codex | Program::Pi | Program::Omp => found.session_id.filter(|id| is_uuid(id))?,
    };
    let profile = profile.map(|path| path.to_string_lossy().into_owned());
    let resume = match program {
        Program::Claude => "--resume",
        Program::Codex => "resume",
        // Both take a session's id here; oh-my-pi reads it as it reads `--resume <id>`.
        Program::Pi | Program::Omp => "--session",
    };
    let argv = vec![
        program.name().to_owned(),
        resume.to_owned(),
        session_id.clone(),
    ];
    let env = profile
        .iter()
        .map(|path| (program.variable().to_owned(), path.clone()))
        .collect();
    let (config_dir, codex_home, agent_dir) = match program {
        Program::Claude => (profile, None, None),
        Program::Codex => (None, profile, None),
        Program::Pi | Program::Omp => (None, None, profile),
    };
    Some(Transcript {
        program,
        session_id,
        cwd,
        branch: found.branch,
        model: found.model,
        title: found.title,
        messages: found.messages,
        messages_capped: found.capped,
        first_prompt: found.first_prompt.or(found.first_command),
        updated_at: u64::try_from(candidate.stamp.0 / 1_000_000).unwrap_or(0),
        transcript_path: candidate.path.to_string_lossy().into_owned(),
        config_dir,
        codex_home,
        agent_dir,
        resume: Resume { argv, env },
    })
}

/// Reads `candidate` until its cwd is known and, when `wanted` wants that cwd, on to the end,
/// counting.
fn read_file(
    candidate: &Candidate<'_>,
    wanted: &Wanted,
    cache: &Cache,
    budget: &mut Budget,
) -> Option<Found> {
    // Never through a link, and never blocking on a FIFO swapped in since the walk.
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(&candidate.path)
        .ok()?;
    cache.opened.fetch_add(1, Ordering::Relaxed);
    let metadata = file.metadata().ok()?;
    if !metadata.file_type().is_file() {
        return None;
    }
    let len = metadata.len();
    let parser = match candidate.source {
        Source::Claude(_) => Program::Claude,
        Source::Codex(_) => Program::Codex,
        Source::Agent(_) => Program::Pi,
    };
    let mut reader = Reader::scoped(parser, wanted);
    let mut chunk = vec![0u8; CHUNK];
    let mut read = 0u64;
    loop {
        if read >= len {
            break;
        }
        if read >= budget.file_bytes {
            reader.found.capped = true;
            break;
        }
        if budget.left == 0 {
            reader.found.capped = true;
            reader.found.budget_cut = true;
            break;
        }
        let want = (CHUNK as u64)
            .min(budget.file_bytes - read)
            .min(budget.left);
        let n = match read_some(&mut file, &mut chunk[..want as usize]) {
            Some(0) => break,
            Some(n) => n,
            None => return None,
        };
        read += n as u64;
        budget.left = budget.left.saturating_sub(n as u64);
        reader.push(&chunk[..n]);
        // Its cwd is one this request doesn't want: read no further (never `whole`).
        if reader.unwanted() {
            return Some(reader.found);
        }
    }
    reader.finish();
    reader.found.whole = true;
    Some(reader.found)
}

fn read_some(file: &mut File, buffer: &mut [u8]) -> Option<usize> {
    loop {
        match file.read(buffer) {
            Ok(n) => return Some(n),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
}

/// Splits a file's bytes into lines, counts the message lines, and parses the ones that can still
/// add a field.
struct Reader<'w> {
    program: Program,
    /// What the request wants: the line that shows the cwd isn't stops the reading.
    wanted: Option<&'w Wanted>,
    /// The line just ended showed a cwd `wanted` doesn't want, so the rest is left.
    stopped: bool,
    found: Found,
    /// The current line, while it is short enough to parse.
    line: Vec<u8>,
    overlong: bool,
    /// The current line holds a message marker.
    message: bool,
    /// The last few bytes of the current line, for a marker split across chunks.
    tail: Vec<u8>,
    messages: Vec<memmem::Finder<'static>>,
    titles: Vec<memmem::Finder<'static>>,
    longest_marker: usize,
    /// Bytes of the file taken so far, and where the current line started.
    position: u64,
    line_start: u64,
}

const CLAUDE_MESSAGES: &[&str] = &["\"type\":\"user\"", "\"type\":\"assistant\""];
const CLAUDE_TITLES: &[&str] = &["\"type\":\"ai-title\"", "\"type\":\"custom-title\""];
const CODEX_MESSAGES: &[&str] = &[
    "\"type\":\"user_message\"",
    "\"type\":\"agent_message\"",
    "\"type\":\"UserMessage\"",
    "\"type\":\"AgentMessage\"",
];
/// pi and oh-my-pi write a message as an entry holding it, the role its own first field.
const PI_MESSAGES: &[&str] = &["\"role\":\"user\"", "\"role\":\"assistant\""];
/// pi's name for a session; oh-my-pi's title slot and its changes.
const PI_TITLES: &[&str] = &[
    "\"type\":\"session_info\"",
    "\"type\":\"title\"",
    "\"type\":\"title_change\"",
];

impl<'w> Reader<'w> {
    /// A reader that reads on whatever the cwd.
    #[cfg(test)]
    fn new(program: Program) -> Reader<'static> {
        Reader::with(program, None)
    }

    /// A reader that stops at the line showing a cwd `wanted` doesn't want.
    fn scoped(program: Program, wanted: &'w Wanted) -> Reader<'w> {
        Reader::with(program, Some(wanted))
    }

    /// Whether it stopped for a cwd the request doesn't want.
    fn unwanted(&self) -> bool {
        self.stopped
    }

    fn with(program: Program, wanted: Option<&'w Wanted>) -> Reader<'w> {
        let finders = |markers: &[&'static str]| {
            markers
                .iter()
                .map(|marker| memmem::Finder::new(marker.as_bytes()))
                .collect::<Vec<_>>()
        };
        let (messages, titles) = match program {
            Program::Claude => (finders(CLAUDE_MESSAGES), finders(CLAUDE_TITLES)),
            Program::Codex => (finders(CODEX_MESSAGES), Vec::new()),
            Program::Pi | Program::Omp => (finders(PI_MESSAGES), finders(PI_TITLES)),
        };
        let longest_marker = messages
            .iter()
            .chain(&titles)
            .map(|finder| finder.needle().len())
            .max()
            .unwrap_or(0);
        Reader {
            program,
            wanted,
            stopped: false,
            found: Found::default(),
            line: Vec::new(),
            overlong: false,
            message: false,
            tail: Vec::new(),
            messages,
            titles,
            longest_marker,
            position: 0,
            line_start: 0,
        }
    }

    /// The file's next bytes, up to the line that shows a cwd the request doesn't want.
    fn push(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() && !self.stopped {
            let (piece, rest, ends) = match memchr::memchr(b'\n', bytes) {
                Some(at) => (&bytes[..at], &bytes[at + 1..], true),
                None => (bytes, &[][..], false),
            };
            self.add(piece);
            self.position += piece.len() as u64;
            if ends {
                self.end_line();
                self.position += 1;
                self.line_start = self.position;
            }
            bytes = rest;
        }
    }

    /// Adds `piece` to the current line.
    fn add(&mut self, piece: &[u8]) {
        if !self.message {
            // A marker split across reads: the line's last bytes so far, then this piece's first.
            let mut window = self.tail.clone();
            window.extend_from_slice(&piece[..piece.len().min(self.longest_marker)]);
            let hit = |bytes: &[u8]| self.messages.iter().any(|f| f.find(bytes).is_some());
            self.message = hit(&window) || hit(piece);
        }
        let keep = self.longest_marker.saturating_sub(1);
        if piece.len() >= keep {
            self.tail.clear();
            self.tail.extend_from_slice(&piece[piece.len() - keep..]);
        } else {
            self.tail.extend_from_slice(piece);
            let excess = self.tail.len().saturating_sub(keep);
            self.tail.drain(..excess);
        }
        if !self.overlong {
            if self.line.len() + piece.len() > MAX_LINE {
                self.overlong = true;
                self.line = Vec::new();
            } else {
                self.line.extend_from_slice(piece);
            }
        }
    }

    /// The current line ended.
    fn end_line(&mut self) {
        if self.message {
            self.found.messages += 1;
        }
        let line = std::mem::take(&mut self.line);
        let in_head = self.line_start < HEAD_BYTES;
        let titled = !self.titles.is_empty() && self.titles.iter().any(|f| f.find(&line).is_some());
        if !self.overlong
            && !line.is_empty()
            && ((in_head && self.wants_fields()) || titled)
            && let Ok(value) = serde_json::from_slice::<Value>(&line)
        {
            match self.program {
                Program::Claude => self.claude_line(&value),
                Program::Codex => self.codex_line(&value),
                Program::Pi | Program::Omp => self.pi_line(&value),
            }
        }
        self.overlong = false;
        self.message = false;
        self.tail.clear();
        if let Some(wanted) = self.wanted {
            self.stopped = unwanted(&self.found, wanted);
        }
    }

    /// The file ended, perhaps mid-line.
    fn finish(&mut self) {
        if self.position > self.line_start {
            self.end_line();
        }
        if self.found.cwd.is_none() {
            self.found.cwd = Some(None);
        }
    }

    fn wants_fields(&self) -> bool {
        let found = &self.found;
        found.cwd.is_none()
            || found.first_prompt.is_none()
            || found.model.is_none()
            // Only Claude can still supply a branch after the cwd is known.
            || (self.program == Program::Claude && found.branch.is_none())
    }

    fn claude_line(&mut self, value: &Value) {
        let text = |key: &str| value.get(key).and_then(Value::as_str);
        let kind = text("type").unwrap_or_default();
        match kind {
            "custom-title" => {
                if let Some(title) = text("customTitle").and_then(short) {
                    self.found.title = Some(title);
                    self.found.custom_title = true;
                }
                return;
            }
            "ai-title" => {
                if !self.found.custom_title
                    && let Some(title) = text("aiTitle").and_then(short)
                {
                    self.found.title = Some(title);
                }
                return;
            }
            _ => {}
        }
        if self.found.cwd.is_none()
            && let Some(cwd) = text("cwd")
        {
            self.found.cwd = Some(usable_cwd(cwd));
        }
        if self.found.branch.is_none() {
            self.found.branch = text("gitBranch").and_then(short);
        }
        let sidechain = value.get("isSidechain").and_then(Value::as_bool) == Some(true);
        let meta = value.get("isMeta").and_then(Value::as_bool) == Some(true);
        let message = value.get("message");
        match kind {
            "assistant" if self.found.model.is_none() && !sidechain => {
                self.found.model = message
                    .and_then(|m| m.get("model"))
                    .and_then(Value::as_str)
                    .filter(|model| !model.starts_with('<'))
                    .and_then(short);
            }
            "user" if self.found.first_prompt.is_none() && !sidechain && !meta => {
                match message
                    .and_then(|m| m.get("content"))
                    .and_then(claude_prompt)
                {
                    Some(Said::Prompt(text)) => self.found.first_prompt = prompt(&text),
                    Some(Said::Command(text)) if self.found.first_command.is_none() => {
                        self.found.first_command = prompt(&text);
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    fn codex_line(&mut self, value: &Value) {
        let kind = value
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let Some(payload) = value.get("payload") else {
            return;
        };
        fn text<'v>(value: &'v Value, key: &str) -> Option<&'v str> {
            value.get(key).and_then(Value::as_str)
        }
        match kind {
            // The first belongs to this rollout; later ones can be copied from a fork's history.
            "session_meta" if !self.found.meta_seen => {
                self.found.meta_seen = true;
                self.found.session_id = text(payload, "id").map(str::to_owned);
                self.found.cwd = Some(text(payload, "cwd").and_then(usable_cwd));
                self.found.branch = payload
                    .get("git")
                    .and_then(|git| git.get("branch"))
                    .and_then(Value::as_str)
                    .and_then(short);
                // A sub-agent's source is an object naming its parent; the user's own is a word.
                self.found.subagent = payload
                    .get("source")
                    .is_some_and(|source| !source.is_string());
            }
            "turn_context" if self.found.model.is_none() => {
                self.found.model = text(payload, "model").and_then(short);
            }
            "event_msg" if self.found.first_prompt.is_none() => {
                let message = match text(payload, "type") {
                    Some("user_message") => text(payload, "message").map(str::to_owned),
                    Some("item_completed") => payload
                        .get("item")
                        .filter(|item| text(item, "type") == Some("UserMessage"))
                        .and_then(|item| item.get("content"))
                        .and_then(Value::as_array)
                        .map(|parts| {
                            parts
                                .iter()
                                .filter(|part| text(part, "type") == Some("text"))
                                .filter_map(|part| text(part, "text"))
                                .collect::<Vec<_>>()
                                .join("\n")
                        }),
                    _ => None,
                };
                self.found.first_prompt = message
                    .map(|message| match message.find(CODEX_REQUEST_PREFIX) {
                        Some(at) => message[at + CODEX_REQUEST_PREFIX.len()..].to_owned(),
                        None => message,
                    })
                    .and_then(|message| prompt(&message));
            }
            _ => {}
        }
    }

    /// One line of a pi or oh-my-pi session: its header (`session`: the id and cwd, and
    /// oh-my-pi's title), a name or title (pi's `session_info`; oh-my-pi's `title` slot and
    /// `title_change`), a model chosen (`model_change`), or a `message` entry, whose `message`
    /// has the role, an assistant's model and a user's content.
    fn pi_line(&mut self, value: &Value) {
        let text = |key: &str| value.get(key).and_then(Value::as_str);
        match text("type").unwrap_or_default() {
            // The first is this file's own.
            "session" if !self.found.meta_seen => {
                self.found.meta_seen = true;
                self.found.session_id = text("id").map(str::to_owned);
                self.found.cwd = Some(text("cwd").and_then(usable_cwd));
                // Both use version 3 and UUIDv7. These header fields are oh-my-pi's alone.
                if text("title").is_some()
                    || text("titleSource").is_some()
                    || text("origin").is_some()
                    || text("forkTrigger").is_some()
                    || value
                        .get("additionalDirectories")
                        .is_some_and(Value::is_array)
                {
                    self.found.writer = Some(Program::Omp);
                }
                if self.found.title.is_none() {
                    self.found.title = text("title").and_then(short);
                }
            }
            // The latest wins; an empty one takes the name away.
            "session_info" => {
                self.found.writer.get_or_insert(Program::Pi);
                self.found.title = text("name").and_then(short);
            }
            "title" | "title_change" => {
                // Even an empty title slot identifies oh-my-pi.
                self.found.writer = Some(Program::Omp);
                if let Some(title) = text("title").and_then(short) {
                    self.found.title = Some(title);
                }
            }
            "model_change" if self.found.model.is_none() => {
                // pi stores provider and modelId separately; oh-my-pi stores provider/model.
                if let Some(model) = text("modelId") {
                    self.found.writer.get_or_insert(Program::Pi);
                    self.found.model = short(model);
                } else if let Some(model) = text("model") {
                    self.found.writer = Some(Program::Omp);
                    self.found.model = short(model);
                }
            }
            "message" => {
                let Some(message) = value.get("message") else {
                    return;
                };
                match message.get("role").and_then(Value::as_str) {
                    Some("assistant") if self.found.model.is_none() => {
                        self.found.model =
                            message.get("model").and_then(Value::as_str).and_then(short);
                    }
                    Some("user") if self.found.first_prompt.is_none() => {
                        let said = match message.get("content") {
                            Some(Value::String(said)) => Some(said.clone()),
                            Some(Value::Array(parts)) => parts
                                .iter()
                                .filter(|part| {
                                    part.get("type").and_then(Value::as_str) == Some("text")
                                })
                                .find_map(|part| part.get("text").and_then(Value::as_str))
                                .map(str::to_owned),
                            _ => None,
                        };
                        self.found.first_prompt = said.and_then(|said| prompt(&said));
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }
}

/// What a Claude user message says the user did.
enum Said {
    /// Typed a prompt, or a slash command with arguments (`/review the auth module`).
    Prompt(String),
    /// Ran a slash command alone (`/model`): the first prompt only when there is no other.
    Command(String),
}

/// What the user typed in a Claude user message: a string, or its text parts, or the slash command
/// Claude records as `<command-name>`/`<command-args>`; none for a tool result or anything else
/// Claude records for the user.
fn claude_prompt(content: &Value) -> Option<Said> {
    let text = match content {
        Value::String(text) => text.as_str(),
        Value::Array(parts) => {
            if parts
                .iter()
                .any(|part| part.get("type").and_then(Value::as_str) == Some("tool_result"))
            {
                return None;
            }
            parts
                .iter()
                .filter(|part| part.get("type").and_then(Value::as_str) == Some("text"))
                .find_map(|part| part.get("text").and_then(Value::as_str))?
        }
        _ => return None,
    };
    let trimmed = text.trim_start();
    if trimmed.starts_with("<command-") {
        let tag = |name: &str| {
            let open = format!("<{name}>");
            let start = text.find(&open)? + open.len();
            let end = start + text[start..].find(&format!("</{name}>"))?;
            Some(text[start..end].trim())
        };
        let name = tag("command-name").filter(|name| !name.is_empty())?;
        return Some(match tag("command-args").filter(|args| !args.is_empty()) {
            Some(args) => Said::Prompt(format!("{name} {args}")),
            None => Said::Command(name.to_owned()),
        });
    }
    (!CLAUDE_NOT_PROMPTS
        .iter()
        .any(|prefix| trimmed.starts_with(prefix)))
    .then(|| Said::Prompt(text.to_owned()))
}

/// A first prompt to show: made safe, cut at `limits::MAX_TEXT`; none when nothing is left.
fn prompt(text: &str) -> Option<String> {
    let (text, _) = super::sanitize(text.trim(), super::limits::MAX_TEXT);
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

/// A title, branch or model to show: made safe, cut at `MAX_SHORT`; none when empty.
fn short(text: &str) -> Option<String> {
    let (text, _) = super::sanitize(text.trim(), MAX_SHORT);
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

/// `cwd` when it is an absolute path with nothing hidden in it, without its trailing slashes.
fn usable_cwd(cwd: &str) -> Option<String> {
    (cwd.starts_with('/') && !cwd.chars().any(|c| c.is_control()) && cwd.len() <= 4096)
        .then(|| trimmed(cwd).to_owned())
}

#[cfg(test)]
mod tests;
