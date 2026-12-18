//! Which of a `transcripts` reply's conversations a live program holds right now (#772): each
//! such row's `running`, worked out for every reply (never cached).
//!
//! **Off the reply path.** The work reads the profiles' folders, which a hung mount can stall,
//! and the thread that replies is the scanner's worker or its deadline timer, which must always
//! answer. So it runs on a thread of its own, one at a time ([`annotate`]): a reply waits for it
//! up to [`ANNOTATE_WAIT`], and goes without `running` at all when it takes longer, fails, or an
//! earlier reply's is still running. That thread finishes on its own; the app asks again.
//!
//! - **Claude Code**: each running Claude writes `<profile>/sessions/<pid>.json`, naming its
//!   `pid`, its conversation's `sessionId` and when it started (`startedAt`, ms). A file counts
//!   when its name's pid is its `pid`, its `sessionId` is a UUID, and that pid is alive and
//!   started no later than `startedAt` (plus [`START_SLACK_MS`]), so a pid a dead Claude left for
//!   another process isn't taken for it. When that fails or either time is unknown, a process
//!   named `claude` counts too: Linux's boot time moves with a stepped clock (a paused VM, an
//!   NTP step), so an old process's start can read late, and another Claude that took the pid
//!   rewrites its `<pid>.json` anyway. Stale files (a dead pid) are ignored; nothing in the profile is ever written.
//! - **Codex**: the process that has a thread loaded holds `<CODEX_HOME>/thread-writer-locks/
//!   <thread id>.lock` with an exclusive `flock`. It is probed as Codex's own sweep does
//!   (`codex-rs/rollout/src/writer_lock.rs`), so a probe can never make a writer's acquire fail:
//!   `.coordination.lock` is taken exclusively without waiting (a few tries over
//!   [`COORDINATION_WAIT`]; still busy, nothing is said about that home's rows this reply), then
//!   each thread's lock is tried shared without waiting: refused means held. Nothing is created
//!   or removed. With Codex's managed app-server the lock's holder is that daemon, not the `codex`
//!   the user runs, and it keeps a thread loaded for about a minute after its client quits; so a
//!   held thread is matched to a live `codex` client: by the id a `codex resume <id>` names, else by
//!   home and cwd, only where those hold as many held threads as clients ([`match_codex`]). One
//!   with no client, or in a place where the counts differ, is `running: {}`. A client alone never marks a row whose lock isn't held. A
//!   Codex too old to keep writer locks (no `thread-writer-locks`) gets no `running`.
//! - **Pi and Oh My Pi**: a live owner's OSC 7577 command names its current conversation, even
//!   after a session switch. Outside Workroom the extension holds a read-only, nonblocking
//!   descriptor on the reopened transcript. Oh My Pi takes a lease on a session's first write
//!   ([`omp_lease_held`]). Pi opens its file only for a write and Node can overwrite all of argv
//!   with `pi`: use a visible session argument, else only files in that profile and cwd written
//!   during the process's lifetime. Don't direct the user to a guessed terminal ([`match_pi`]).
//! - **`session`**: the Workroom terminal session the pid runs in, by its ancestry
//!   (`SessionStore::session_of_process`).

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{Program, Roots, is_uuid};
use crate::terminal::process;
use crate::util::flock;

/// The largest Claude sessions file read.
pub const MAX_SESSION_FILE: u64 = 64 << 10;
/// The most Claude sessions files read in one profile.
pub const MAX_SESSION_FILES: usize = 512;
/// How long after its process started a Claude may record `startedAt`: macOS gives a process's
/// start in whole seconds, and Claude records its own a moment after it starts.
pub const START_SLACK_MS: u64 = 5_000;
/// The most Codex thread locks probed in one home.
pub const MAX_LOCK_FILES: usize = 4096;
/// How long a probe tries for Codex's `.coordination.lock` before it gives up on that home.
pub const COORDINATION_WAIT: Duration = Duration::from_millis(200);
const COORDINATION_TRIES: u32 = 5;
/// The most bytes the `running` objects may add to a reply, which its rows were sized without
/// (`MAX_REPLY` leaves this much room).
pub const ROOM: usize = super::MAX_LIMIT * 80;

/// A row's `running`: `{}` held by a process that wasn't found, `{pid}` running in it, and
/// `{pid, session}` in this daemon's terminal session `session`. Never a `session` without a
/// `pid`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Running {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
}

/// One live-looking Claude sessions file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeSession {
    pub pid: u32,
    pub session_id: String,
    /// `startedAt`, wall-clock ms, when the file has one.
    pub started_at: Option<u64>,
}

/// `<pid>.json`'s pid: the name all digits, then `.json`.
fn pid_of_name(name: &str) -> Option<u32> {
    let digits = name.strip_suffix(".json")?;
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok().filter(|pid| *pid > 0)
}

/// The sessions file `name` holding `bytes`, when it names its own pid and a UUID conversation.
pub fn parse_claude_session(name: &str, bytes: &[u8]) -> Option<ClaudeSession> {
    let pid = pid_of_name(name)?;
    if bytes.len() as u64 > MAX_SESSION_FILE {
        return None;
    }
    let value: Value = serde_json::from_slice(bytes).ok()?;
    if value.get("pid")?.as_u64()? != u64::from(pid) {
        return None;
    }
    let session_id = value.get("sessionId")?.as_str()?;
    if !is_uuid(session_id) {
        return None;
    }
    Some(ClaudeSession {
        pid,
        session_id: session_id.to_ascii_lowercase(),
        started_at: value.get("startedAt").and_then(Value::as_u64),
    })
}

/// A regular file's bytes, at most `max`: opened `O_NOFOLLOW|O_NONBLOCK`, `None` for anything
/// else or anything longer.
fn read_small(path: &Path, max: u64) -> Option<Vec<u8>> {
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > max {
        return None;
    }
    let mut bytes = Vec::new();
    file.take(max + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= max).then_some(bytes)
}

/// The sessions files in Claude profile `profile` that parse ([`parse_claude_session`]).
pub fn read_claude_sessions(profile: &Path) -> Vec<ClaudeSession> {
    let Ok(entries) = std::fs::read_dir(profile.join("sessions")) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            pid_of_name(&name)?;
            Some((name, entry.path()))
        })
        .take(MAX_SESSION_FILES)
        .filter_map(|(name, path)| {
            parse_claude_session(&name, &read_small(&path, MAX_SESSION_FILE)?)
        })
        .collect()
}

/// What is known of a live process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Alive {
    /// When it started, wall-clock ms, when that can be had.
    pub started_ms: Option<u64>,
    /// Its executable is named `claude`.
    pub named_claude: bool,
}

/// The conversations `sessions` say are running, by id, with their pid: those whose pid `alive`
/// finds, started no later than the file's `startedAt` (plus the slack), or, with either time
/// unknown, named `claude`.
pub fn claude_running(
    sessions: &[ClaudeSession],
    alive: &dyn Fn(u32) -> Option<Alive>,
) -> HashMap<String, u32> {
    let mut out = HashMap::new();
    for session in sessions {
        let Some(process) = alive(session.pid) else {
            continue;
        };
        // The time first; the name when it fails or is unknown, since a stepped clock (a paused
        // VM, an NTP step) moves Linux's boot time and with it every old process's start. A pid
        // another Claude took in this profile rewrites its `<pid>.json` anyway.
        let in_time = match (process.started_ms, session.started_at) {
            (Some(started), Some(recorded)) => started <= recorded.saturating_add(START_SLACK_MS),
            _ => false,
        };
        let same = in_time || process.named_claude;
        if same {
            out.insert(session.session_id.clone(), session.pid);
        }
    }
    out
}

/// What a probe of one Codex home's writer locks found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Locks {
    /// Nothing can be said: the coordination lock stayed busy, or couldn't be opened.
    Unknown,
    /// The threads whose lock is held now (none when there is no lock folder or coordination
    /// file).
    Held(HashSet<String>),
}

fn open_existing(path: &Path) -> std::io::Result<File> {
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
}

/// The held locks in Codex home `home`'s `thread-writer-locks`.
pub fn probe_locks(home: &Path) -> Locks {
    probe_lock_dir(
        &home.join("thread-writer-locks"),
        COORDINATION_TRIES,
        COORDINATION_WAIT / COORDINATION_TRIES,
    )
}

/// [`probe_locks`] on folder `dir`, trying for its coordination lock `tries` times, `pause`
/// apart.
pub fn probe_lock_dir(dir: &Path, tries: u32, pause: Duration) -> Locks {
    let coordination = match open_existing(&dir.join(".coordination.lock")) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Locks::Held(HashSet::new());
        }
        Err(_) => return Locks::Unknown,
    };
    if !coordination.metadata().is_ok_and(|m| m.is_file()) {
        return Locks::Unknown;
    }
    let mut taken = false;
    for attempt in 0..tries.max(1) {
        if attempt > 0 {
            std::thread::sleep(pause);
        }
        if flock(&coordination, libc::LOCK_EX | libc::LOCK_NB).is_ok() {
            taken = true;
            break;
        }
    }
    if !taken {
        return Locks::Unknown;
    }
    // Under the coordination lock no writer is acquiring, so only flock probes happen here.
    let mut held = HashSet::new();
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten().take(MAX_LOCK_FILES) {
            let Ok(name) = entry.file_name().into_string() else {
                continue;
            };
            let Some(id) = name.strip_suffix(".lock").filter(|id| is_uuid(id)) else {
                continue;
            };
            let Ok(lock) = open_existing(&entry.path()) else {
                continue;
            };
            if !lock.metadata().is_ok_and(|m| m.is_file()) {
                continue;
            }
            match flock(&lock, libc::LOCK_SH | libc::LOCK_NB) {
                Ok(()) => {
                    let _ = flock(&lock, libc::LOCK_UN);
                }
                Err(error) if error.raw_os_error() == Some(libc::EWOULDBLOCK) => {
                    held.insert(id.to_ascii_lowercase());
                }
                Err(_) => {}
            }
        }
    }
    let _ = flock(&coordination, libc::LOCK_UN);
    Locks::Held(held)
}

/// A `codex` the user runs, that may have a thread loaded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexClient {
    pub pid: u32,
    /// Its `CODEX_HOME`, canonical where it resolves.
    pub home: PathBuf,
    /// The folder it works in (its `-C`, else its cwd), canonical where it resolves.
    pub cwd: PathBuf,
    /// The thread it resumes, when its arguments name one (`codex resume <id>`).
    pub resumes: Option<String>,
    /// When it started, in any unit that orders processes; zero when unknown.
    pub started: u64,
}

/// Codex's options that take a value as the next word.
const CODEX_VALUE_OPTIONS: &[&str] = &[
    "-m",
    "--model",
    "-c",
    "--config",
    "-p",
    "--profile",
    "-C",
    "--cd",
    "-s",
    "--sandbox",
    "-a",
    "--ask-for-approval",
    "-i",
    "--image",
    "--add-dir",
    "--enable",
    "--disable",
    "--local-provider",
    "--output-schema",
    "-o",
    "--output-last-message",
    "--color",
    "--remote",
];

/// Codex's subcommands that never hold a conversation the user sees.
const CODEX_NOT_CLIENTS: &[&str] = &[
    "app-server",
    "exec-server",
    "mcp-server",
    "mcp",
    "login",
    "logout",
    "completion",
    "apply",
    "a",
    "sandbox",
    "debug",
    "cloud",
    "cloud-tasks",
    "features",
    "help",
    "responses-api-proxy",
    "stdio-to-uds",
    "generate-ts",
    "generate-json-schema",
    "update",
    "doctor",
];

#[derive(Debug, PartialEq, Eq)]
struct CodexArguments {
    resumes: Option<String>,
    cd: Option<String>,
    interactive: bool,
}

/// What a `codex`'s arguments (the words after its program) say: `None` when it runs a
/// subcommand that holds no conversation ([`CODEX_NOT_CLIENTS`]), else the thread `codex
/// resume <id>` (or `codex exec resume <id>`) names, and its `-C`/`--cd` folder. A `fork`'s id
/// is the thread it copies, not the one it runs, so it names none.
fn codex_arguments(words: &[String]) -> Option<CodexArguments> {
    let mut parsed = CodexArguments {
        resumes: None,
        cd: None,
        interactive: true,
    };
    let mut first = true;
    let mut after_resume = false;
    let mut words = words.iter();
    while let Some(word) = words.next() {
        if word == "--" {
            break;
        }
        if let Some((option, value)) = word.split_once('=').filter(|_| word.starts_with("--")) {
            if option == "--cd" {
                parsed.cd = Some(value.to_string());
            }
            continue;
        }
        if CODEX_VALUE_OPTIONS.contains(&word.as_str()) {
            let value = words.next();
            if word == "-C" || word == "--cd" {
                parsed.cd = value.cloned();
            }
            continue;
        }
        if word.starts_with('-') && word.len() > 1 {
            continue;
        }
        if first {
            if CODEX_NOT_CLIENTS.contains(&word.as_str()) {
                return None;
            }
            parsed.interactive = !matches!(word.as_str(), "exec" | "e" | "review");
            first = false;
        }
        if after_resume && is_uuid(word) {
            parsed.resumes = Some(word.to_ascii_lowercase());
        }
        after_resume = word == "resume";
    }
    Some(parsed)
}

/// `codex exec` rejects a request that reaches its client instead of prompting. Use the same
/// option parsing as thread discovery so an option value or a prompt isn't a subcommand.
pub(crate) fn noninteractive_codex(pid: i32) -> bool {
    use crate::terminal::process;
    let Some(argv) = process::arguments(pid) else {
        return false;
    };
    let Some(at) = process::program_index(&argv, &|path| process::names_a_file(pid, path)) else {
        return false;
    };
    codex_arguments(&argv[at + 1..]).is_some_and(|args| !args.interactive)
}

/// A held Codex thread among the reply's rows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexRow {
    /// Its index in the reply.
    pub index: usize,
    pub id: String,
    /// Its home and cwd, canonical where they resolve.
    pub home: PathBuf,
    pub cwd: PathBuf,
    pub updated_at: u64,
}

/// Which client each held row is running in: a client resuming a thread by id has that one, or
/// none when it isn't held among `rows`. The rest are paired per home and cwd, newest row to
/// newest client, only where that place has as many held rows left as clients without an id;
/// elsewhere the rows are held by a process that wasn't found (`None`), as is any row left
/// over. `rows` are the held ones only.
pub fn match_codex(rows: &[CodexRow], clients: &[CodexClient]) -> HashMap<usize, Option<u32>> {
    let mut out: HashMap<usize, Option<u32>> = rows.iter().map(|row| (row.index, None)).collect();
    // A client that names its thread has that one or none: it never joins the cwd pool.
    for client in clients {
        let Some(id) = &client.resumes else { continue };
        if let Some(row) = rows.iter().find(|row| row.id == *id)
            && out.get(&row.index) == Some(&None)
        {
            out.insert(row.index, Some(client.pid));
        }
    }
    type Place = (PathBuf, PathBuf);
    let mut pools: HashMap<Place, (Vec<&CodexRow>, Vec<&CodexClient>)> = HashMap::new();
    for row in rows.iter().filter(|row| out.get(&row.index) == Some(&None)) {
        let place = (row.home.clone(), row.cwd.clone());
        pools.entry(place).or_default().0.push(row);
    }
    for client in clients.iter().filter(|client| client.resumes.is_none()) {
        if let Some(pool) = pools.get_mut(&(client.home.clone(), client.cwd.clone())) {
            pool.1.push(client);
        }
    }
    // Only when a place's held threads and clients are as many is the pairing safe: a thread
    // the app-server keeps loaded after its client quit would otherwise take another's client.
    for (mut left, mut free) in pools.into_values() {
        if left.len() != free.len() {
            continue;
        }
        left.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then(a.index.cmp(&b.index)));
        free.sort_by(|a, b| b.started.cmp(&a.started).then(b.pid.cmp(&a.pid)));
        for (row, client) in left.into_iter().zip(free) {
            out.insert(row.index, Some(client.pid));
        }
    }
    out
}

/// The command, direct or under Node/Bun (including the resolved npm entry point). Pi's
/// `process.title = "pi"` also leaves `pi` alone in argv, without the script or its flags.
fn pi_command(argv: &[String]) -> Option<(Program, &[String])> {
    // A reported script need not still exist (an upgrade may have moved it).
    let at = process::program_index(argv, &|_| true)?;
    if at != 0 && !matches!(Path::new(&argv[0]).file_name()?.to_str()?, "node" | "bun") {
        return None;
    }
    let path = Path::new(&argv[at]);
    let program = match path.file_name()?.to_str()? {
        "pi" | "pi-rpc" => Program::Pi,
        "omp" => Program::Omp,
        "cli.js" | "cli.ts" if at > 0 => {
            let path = &argv[at];
            if path.contains("/@oh-my-pi/pi-coding-agent/") {
                Program::Omp
            } else if path.contains("/@earendil-works/pi-coding-agent/")
                || path.contains("/@mariozechner/pi-coding-agent/")
            {
                Program::Pi
            } else {
                return None;
            }
        }
        _ => return None,
    };
    Some((program, &argv[at + 1..]))
}

/// The selector in an authenticated OSC 7577 command. Pi's `getResumeArgs` puts its
/// directory overrides first, then `--session`; omp's `buildResumeArgv` puts `--restore`
/// immediately after its launcher. Neither searches later flags or prompt text.
pub(crate) fn reported(argv: &[String]) -> Option<(Program, String)> {
    let (program, args) = pi_command(argv)?;
    let mut words = args.iter().map(String::as_str);
    loop {
        match (program, words.next()?) {
            (Program::Pi, "--agent-dir" | "--session-dir") => {
                words.next()?;
            }
            (Program::Pi, "--session") | (Program::Omp, "--restore") => {
                let session = words.next()?;
                return (is_uuid(session) || Path::new(session).is_absolute())
                    .then(|| (program, session.to_owned()));
            }
            _ => return None,
        }
    }
}

/// `FileSessionStorage.claimSession` in omp 19.4.8 uses `file-lock.ts`'s `<id>.lock`
/// sidecar, shared across profiles. These files are *never removed*. F_GETLK observes
/// Linux's OFD write lock and Darwin's flock without taking a lock, even transiently:
/// a concurrent claim that lost to our probe would fork the conversation.
fn omp_lease_held(path: &Path) -> bool {
    use std::os::fd::AsRawFd;
    let Ok(file) = open_existing(path) else {
        return false;
    };
    if !file.metadata().is_ok_and(|m| m.is_file()) {
        return false;
    }
    // SAFETY: flock consists of integer fields. Zero start and length cover the whole file.
    let mut lock: libc::flock = unsafe { std::mem::zeroed() };
    lock.l_type = libc::F_RDLCK as _;
    // SAFETY: the descriptor and the initialized, writable flock are live throughout fcntl.
    let result = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &raw mut lock) };
    result == 0 && lock.l_type == libc::F_WRLCK as libc::c_short
}

type LiveReport = crate::terminal::resume::OwnerReport<(Program, String)>;

enum PiTarget {
    /// The program's current report, or an explicit path opened by Pi.
    Exact(Program, String),
    /// Only corroborates a held lease. An omp launcher's argv can outlive a session switch.
    OmpLaunch(String),
    /// Pi's id lookup is local: a hit in another project prompts to *fork* it.
    Local {
        agent_dir: PathBuf,
        cwd: PathBuf,
        id: Option<String>,
        started_ms: Option<u64>,
    },
}

fn pi_target(
    program: Program,
    args: &[String],
    cwd: &str,
    home: &str,
    env: &dyn Fn(&str) -> Option<String>,
    started_ms: Option<u64>,
) -> Option<PiTarget> {
    let mut session = None;
    let mut profile = None;
    let mut words = args.iter().map(String::as_str);
    while let Some(word) = words.next() {
        match word {
            "--" => break,
            "--no-session" | "--export" | "--help" | "-h" | "--version" | "-v"
            | "--list-models" | "--fork" => return None,
            "--agent-dir" => profile = Some(words.next()?.to_owned()),
            "--session" | "--session-id" => session = Some(words.next()?),
            "--restore" | "--resume" | "-r" if program == Program::Omp => {
                session = Some(words.next()?);
            }
            "--session-dir" => return None,
            // Values can themselves look like a session flag.
            "--system-prompt"
            | "--append-system-prompt"
            | "--name"
            | "-n"
            | "--extension"
            | "-e"
            | "--model"
            | "--provider"
            | "--api-key"
            | "--theme"
            | "--skill"
            | "--prompt-template" => {
                words.next()?;
            }
            _ => {}
        }
    }
    let resolve = |value: &str| match Path::new(value).strip_prefix("~") {
        Ok(rest) => Path::new(home).join(rest),
        Err(_) => Path::new(cwd).join(value),
    };
    if let Some(value) = session
        && !is_uuid(value)
    {
        if !value.contains('/') && !value.ends_with(".jsonl") {
            return None;
        }
        let path = canonical(&resolve(value))
            .into_os_string()
            .into_string()
            .ok()?;
        return Some(if program == Program::Omp {
            PiTarget::OmpLaunch(path)
        } else {
            PiTarget::Exact(program, path)
        });
    }
    if program == Program::Omp {
        return Some(PiTarget::OmpLaunch(session?.into()));
    }
    if env("PI_CODING_AGENT_SESSION_DIR").is_some_and(|value| !value.is_empty()) {
        return None;
    }
    let agent_dir = profile
        .or_else(|| env(program.variable()))
        .filter(|dir| !dir.is_empty())
        .map(|dir| resolve(&dir))
        .unwrap_or_else(|| program.default_profile(Path::new(home)));
    Some(PiTarget::Local {
        agent_dir: canonical(&agent_dir),
        cwd: PathBuf::from(cwd),
        id: session.map(str::to_owned),
        started_ms,
    })
}

fn text<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key)?.as_str()
}

impl PiTarget {
    fn matches(&self, row: &Value, default: &Path) -> bool {
        let program = text(row, "program");
        let id = text(row, "sessionId");
        let names = |owner: Program, selector: &str| {
            program == Some(owner.name())
                && (id == Some(selector) || text(row, "transcriptPath") == Some(selector))
        };
        match self {
            Self::Exact(owner, selector) => names(*owner, selector),
            Self::OmpLaunch(selector) => names(Program::Omp, selector),
            Self::Local {
                agent_dir,
                cwd,
                id: selected,
                started_ms,
            } => {
                if program != Some("pi") || text(row, "cwd").map(Path::new) != Some(cwd) {
                    return false;
                }
                let current = match selected {
                    Some(selected) => id == Some(selected),
                    None => started_ms.is_some_and(|started| {
                        row.get("updatedAt")
                            .and_then(Value::as_u64)
                            .is_some_and(|updated| updated >= started)
                    }),
                };
                let dir = text(row, "agentDir").map_or(default, Path::new);
                current && (dir == agent_dir || canonical(dir) == *agent_dir)
            }
        }
    }
}

/// A named session never joins the cwd pool, even when outside this reply. If several files
/// could belong to one Pi or several Pis to one file, avoid a second Resume but omit the pid.
fn match_pi(
    rows: &[Value],
    default: &Path,
    clients: &[(u32, PiTarget)],
    out: &mut HashMap<usize, Option<u32>>,
) {
    // A second Pi in the project, or omp's restart supervisor with its original argv,
    // must not take a row that already has a current owner.
    for fallback in [false, true] {
        let mut possible = HashMap::new();
        for (pid, target) in clients {
            let weak = matches!(
                target,
                PiTarget::OmpLaunch(_) | PiTarget::Local { id: None, .. }
            );
            if weak != fallback {
                continue;
            }
            let mut matches = rows.iter().enumerate().filter_map(|(index, row)| {
                match target {
                    PiTarget::OmpLaunch(_) if out.get(&index) != Some(&None) => return None,
                    PiTarget::Local { id: None, .. } if out.contains_key(&index) => return None,
                    _ => {}
                }
                target.matches(row, default).then_some(index)
            });
            let Some(first) = matches.next() else {
                continue;
            };
            let mut rest = matches.peekable();
            let unique = rest.peek().is_none();
            for index in std::iter::once(first).chain(rest) {
                possible
                    .entry(index)
                    .and_modify(|owner| *owner = None)
                    .or_insert(unique.then_some(*pid));
            }
        }
        out.extend(possible);
    }
}

/// Resolve symlinks only after releasing the session's resume lock.
fn reported_target(program: Program, report: LiveReport) -> Option<PiTarget> {
    let LiveReport::Command((owner, mut selector)) = report else {
        return None;
    };
    if owner != program {
        return None;
    }
    if Path::new(&selector).is_absolute() {
        selector = canonical(Path::new(&selector))
            .into_os_string()
            .into_string()
            .ok()?;
    }
    Some(PiTarget::Exact(owner, selector))
}

fn find_pi(
    rows: &[Value],
    roots: &Roots,
    table: &[wr_exec::Process],
    resume_of: &dyn Fn(u32) -> Option<LiveReport>,
    out: &mut HashMap<usize, Option<u32>>,
) {
    let Some((default, _)) = roots.pi.iter().find(|(_, default)| *default) else {
        return;
    };
    let mut bases = HashSet::new();
    let has_omp = rows.iter().any(|row| text(row, "program") == Some("omp"));
    if has_omp
        && let Some((agent, _)) = roots.omp.iter().find(|(_, default)| *default)
        && let Some(base) = agent.parent()
    {
        bases.insert(base.to_owned());
    }
    let mut reports = Vec::new();
    let mut clients = Vec::new();
    for entry in table {
        if !matches!(
            entry.name.as_str(),
            "pi" | "pi-rpc" | "omp" | "node" | "bun"
        ) {
            continue;
        }
        let Some(argv) = process::arguments(entry.pid) else {
            continue;
        };
        let Some((program, args)) = pi_command(&argv) else {
            continue;
        };
        let Ok(pid) = u32::try_from(entry.pid) else {
            continue;
        };
        if process::identity(pid).is_none_or(|owner| owner.uid != crate::util::euid()) {
            continue;
        }
        // Check the authenticated owner before requiring the original environment or cwd.
        // The session may have moved, and on macOS some processes hide their environment.
        if let Some(report) = resume_of(pid) {
            if let Some(target) = reported_target(program, report) {
                reports.push((pid, target));
            }
            // A clear means /new has left the old conversation. Don't rediscover it
            // from an earlier write by this same process.
            continue;
        }
        let env = |key: &str| process::environment_variable(entry.pid, key);
        let home = env("HOME").filter(|home| Path::new(home).is_absolute());
        if has_omp
            && program == Program::Omp
            && let Some(home) = &home
        {
            // getSessionOwnersDir uses the base state root, *not* PI_CODING_AGENT_DIR.
            let config = env("PI_CONFIG_DIR").filter(|dir| !dir.is_empty());
            bases.insert(Path::new(home).join(config.as_deref().unwrap_or(".omp")));
            if let Some(state) = env("XDG_STATE_HOME").filter(|dir| Path::new(dir).is_absolute()) {
                bases.insert(Path::new(&state).join("omp"));
            }
        }
        // Even a selected file outside this reply rules out the original argv and cwd.
        // Keep probing leases above: omp can move to another file during a turn.
        if let Some(path) = process::nonblocking_reader(entry.pid, |path| {
            path.extension().is_some_and(|ext| ext == "jsonl")
        }) {
            clients.push((pid, PiTarget::Exact(program, path)));
            continue;
        }
        let Some(home) = home else { continue };
        let Some(cwd) = process::working_directory(entry.pid) else {
            continue;
        };
        let started_ms = if program == Program::Pi {
            wr_exec::started_unix_ms(entry.started)
        } else {
            None
        };
        if let Some(target) = pi_target(program, args, &cwd, &home, &env, started_ms) {
            clients.push((pid, target));
        }
    }

    for base in bases {
        let owners = base.join("run/session-owners");
        if !owners.symlink_metadata().is_ok_and(|m| m.is_dir()) {
            continue;
        }
        for (index, row) in rows.iter().enumerate() {
            if text(row, "program") == Some("omp")
                && let Some(id) = text(row, "sessionId").filter(|id| is_uuid(id))
                && omp_lease_held(&owners.join(format!("{id}.lock")))
            {
                out.insert(index, None);
            }
        }
    }
    match_pi(rows, default, &clients, out);
    // An external reader must not obscure the authenticated owner's terminal link.
    match_pi(rows, default, &reports, out);
}

/// Sets each running row's `running` in `reply`, `session` from `session_of`, adding at most
/// `room` bytes.
pub fn apply(
    reply: &mut Value,
    running: &HashMap<usize, Option<u32>>,
    session_of: &dyn Fn(u32) -> Option<String>,
    room: usize,
) {
    let Some(rows) = reply.get_mut("transcripts").and_then(Value::as_array_mut) else {
        return;
    };
    let mut indexes: Vec<&usize> = running.keys().collect();
    indexes.sort();
    let mut added = 0usize;
    for index in indexes {
        let Some(row) = rows.get_mut(*index).and_then(Value::as_object_mut) else {
            continue;
        };
        let pid = running[index];
        let value = serde_json::json!(Running {
            pid,
            session: pid.and_then(session_of),
        });
        let cost = value.to_string().len() + r#","running":"#.len();
        if added + cost > room {
            return;
        }
        added += cost;
        row.insert("running".into(), value);
    }
}

/// `path`, canonical where it resolves.
fn canonical(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

/// How long a reply waits for its `running` before it goes without.
pub const ANNOTATE_WAIT: Duration = Duration::from_secs(2);

/// An annotation thread is running: at most one at a time, however many replies ask.
static ANNOTATING: AtomicBool = AtomicBool::new(false);

/// Sets `running` on `reply`'s rows from this machine's live programs, under the daemon's own
/// roots, on a thread of its own ([`off_the_reply_path`]), so a profile on a hung mount never
/// holds the thread that replies. The reply goes without `running` when that thread is still
/// busy with an earlier reply, takes past [`ANNOTATE_WAIT`], or fails.
pub(crate) fn annotate(
    reply: &mut Value,
    session_of: impl Fn(u32) -> Option<String> + Send + 'static,
    resume_of: impl Fn(u32) -> Option<LiveReport> + Send + 'static,
) {
    off_the_reply_path(reply, &ANNOTATING, ANNOTATE_WAIT, move |reply| {
        if let Some(roots) = Roots::from_env() {
            let running = find_running(reply, &roots, &resume_of);
            apply(reply, &running, &session_of, ROOM);
        }
    });
}

/// Runs `work` on a copy of `reply` on a new thread, unless `busy` says one already runs, and
/// keeps its result when it ends within `wait`. Otherwise `reply` is left as it was, and the
/// thread finishes on its own, clearing `busy` as it ends (before it hands its result over, so
/// the next reply finds it free).
fn off_the_reply_path(
    reply: &mut Value,
    busy: &'static AtomicBool,
    wait: Duration,
    work: impl FnOnce(&mut Value) + Send + 'static,
) {
    if busy
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    /// Clears the flag however the thread ends, a panic included.
    struct Free(&'static AtomicBool);
    impl Drop for Free {
        fn drop(&mut self) {
            self.0.store(false, Ordering::Release);
        }
    }
    let (sender, receiver) = std::sync::mpsc::sync_channel(1);
    let mut copy = reply.clone();
    let spawned = std::thread::Builder::new()
        .name("transcripts-running".into())
        .spawn(move || {
            let free = Free(busy);
            let done =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| work(&mut copy))).is_ok();
            drop(free);
            if done {
                let _ = sender.send(copy);
            }
        });
    if spawned.is_err() {
        busy.store(false, Ordering::Release);
        return;
    }
    if let Ok(annotated) = receiver.recv_timeout(wait) {
        *reply = annotated;
    }
}

/// The running rows of `reply`, by index, sharing one process snapshot across programs.
fn find_running(
    reply: &Value,
    roots: &Roots,
    resume_of: &dyn Fn(u32) -> Option<LiveReport>,
) -> HashMap<usize, Option<u32>> {
    let mut out = HashMap::new();
    let Some(rows) = reply.get("transcripts").and_then(Value::as_array) else {
        return out;
    };
    if rows
        .iter()
        .any(|row| text(row, "program") == Some("claude"))
    {
        let sessions: Vec<ClaudeSession> = roots
            .claude
            .iter()
            .flat_map(|(profile, _)| read_claude_sessions(profile))
            .collect();
        let live = claude_running(&sessions, &alive);
        for (index, row) in rows.iter().enumerate() {
            if text(row, "program") == Some("claude")
                && let Some(pid) = text(row, "sessionId").and_then(|id| live.get(id).copied())
            {
                out.insert(index, Some(pid));
            }
        }
    }

    let default_home = roots
        .codex
        .iter()
        .find(|(_, is_default)| *is_default)
        .map(|(path, _)| path.clone());
    let mut probed: HashMap<PathBuf, Locks> = HashMap::new();
    let mut held: Vec<CodexRow> = Vec::new();
    for (index, row) in rows.iter().enumerate() {
        if text(row, "program") != Some("codex") {
            continue;
        }
        let (Some(id), Some(cwd)) = (text(row, "sessionId"), text(row, "cwd")) else {
            continue;
        };
        let Some(home) = text(row, "codexHome")
            .map(PathBuf::from)
            .or_else(|| default_home.clone())
        else {
            continue;
        };
        let home = canonical(&home);
        let locks = probed
            .entry(home.clone())
            .or_insert_with(|| probe_locks(&home));
        if let Locks::Held(ids) = locks
            && ids.contains(id)
        {
            held.push(CodexRow {
                index,
                id: id.to_owned(),
                home,
                cwd: canonical(Path::new(cwd)),
                updated_at: row.get("updatedAt").and_then(Value::as_u64).unwrap_or(0),
            });
        }
    }
    let pi = rows
        .iter()
        .any(|row| matches!(text(row, "program"), Some("pi" | "omp")));
    if pi || !held.is_empty() {
        let table = wr_exec::processes();
        if pi {
            find_pi(rows, roots, &table, resume_of, &mut out);
        }
        if !held.is_empty() {
            let clients = codex_clients(&table, default_home.as_deref());
            out.extend(match_codex(&held, &clients));
        }
    }
    out
}

/// What is known of process `pid`, when it is alive.
fn alive(pid: u32) -> Option<Alive> {
    crate::terminal::process::identity(pid)?;
    let raw = i32::try_from(pid).ok()?;
    let started_ms = wr_exec::start_time(raw).and_then(wr_exec::started_unix_ms);
    let named_claude = crate::terminal::process::executable_name(raw).as_deref() == Some("claude");
    Some(Alive {
        started_ms,
        named_claude,
    })
}

/// The live `codex` clients on this machine: processes named `codex` running no subcommand
/// that holds no conversation, and not started by another such `codex`. A client's home is its
/// `CODEX_HOME`, else its `$HOME/.codex`, else `default_home`.
fn codex_clients(table: &[wr_exec::Process], default_home: Option<&Path>) -> Vec<CodexClient> {
    let mut found: Vec<(i32, i32, CodexClient)> = Vec::new();
    for entry in table.iter().filter(|entry| entry.name == "codex") {
        let Some(argv) = process::arguments(entry.pid) else {
            continue;
        };
        let Some(at) =
            process::program_index(&argv, &|path| process::names_a_file(entry.pid, path))
        else {
            continue;
        };
        // The program it runs is `codex` too, not a helper started under another name.
        if Path::new(&argv[at])
            .file_name()
            .and_then(|name| name.to_str())
            != Some("codex")
        {
            continue;
        }
        let Some(args) = codex_arguments(&argv[at + 1..]) else {
            continue;
        };
        let Some(cwd) = process::working_directory(entry.pid) else {
            continue;
        };
        let cwd = match args.cd {
            Some(cd) => Path::new(&cwd).join(cd),
            None => PathBuf::from(cwd),
        };
        let home = process::environment_variable(entry.pid, "CODEX_HOME")
            .filter(|home| Path::new(home).is_absolute())
            .map(PathBuf::from)
            .or_else(|| {
                process::environment_variable(entry.pid, "HOME")
                    .filter(|home| Path::new(home).is_absolute())
                    .map(|home| Path::new(&home).join(".codex"))
            })
            .or_else(|| default_home.map(Path::to_path_buf));
        let Some(home) = home else { continue };
        let Ok(pid) = u32::try_from(entry.pid) else {
            continue;
        };
        found.push((
            entry.pid,
            entry.parent,
            CodexClient {
                pid,
                home: canonical(&home),
                cwd: canonical(&cwd),
                resumes: args.resumes,
                started: entry.started,
            },
        ));
    }
    let pids: HashSet<i32> = found.iter().map(|(pid, _, _)| *pid).collect();
    found
        .into_iter()
        .filter(|(_, parent, _)| !pids.contains(parent))
        .map(|(_, _, client)| client)
        .collect()
}

#[cfg(test)]
mod tests;
