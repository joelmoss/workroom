//! Sessions: a pty plus the identity a client reattaches by.
//!
//! **Identity is client-minted**, as it already is today — `TerminalPanes.swift` stores a
//! 16-byte UUID per pane and hands it over on attach. The daemon does not invent ids; it only
//! remembers which pty belongs to which one, which is what lets a client that quit and came back
//! find the same shell.
//!
//! **What this deliberately does not do is restore the screen.** A session surviving a detach and
//! a screen being repainted on reattach are separate problems, and the design doc is explicit that
//! `libghostty-vt`'s snapshot replaces the old replay buffer rather than being ported alongside
//! it — so building a ring buffer here would be building something already scheduled for
//! deletion. Reattach therefore resumes the live byte stream; painting what came before is the
//! terminal-state work that follows.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, AtomicUsize};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::daemon::rpc::SharedWriter;
use crate::terminal::images::Transfer;
use crate::terminal::input::InputClassifier;
use crate::terminal::program_status::Store;
use crate::terminal::pty::{Pty, PtyError, Size};
use crate::terminal::shadow::Shadow;
use crate::util::lock_or_recover;

mod attached;
mod freeze;
mod hooks;
mod keepalive;
mod reader;
mod refusals;
mod store;
mod terminate;
mod waits;

pub(crate) use freeze::{HANDOFF_FORMAT_DEADLINE, HANDOFF_IMAGE_DEADLINE};
pub use hooks::Hooks;
pub use keepalive::{
    PROBE as KEEPALIVE_PROBE, VARIABLE as KEEPALIVE_VARIABLE, requested as keepalive_requested,
};
pub use reader::READ_CHUNK;
pub use refusals::refusals_path;
pub use terminate::KILL_EXIT_WAIT;

/// A `waitpid` status as the exit code a shell would report, which is what the `Exited` frame
/// carries.
///
/// The raw status is not that number: it packs the exit code into its high byte, so `exit 7`
/// arrives as 1792. Both ends of this wire already agree on the shell convention —
/// `SessionDaemon.exitCode` produces it and `SessionAttachClient` returns it as its own exit
/// status — so sending the raw value would make the same frame mean a different number depending
/// on which backend served the session, and a caller checking `$? == 7` would silently never
/// match.
pub fn exit_code(status: i32) -> i32 {
    // The low seven bits are the terminating signal, 0 when the process exited normally.
    let signal = status & 0o177;
    if signal == 0 {
        return (status >> 8) & 0xFF;
    }
    // 0o177 means stopped rather than terminated — not an exit at all, so report success rather
    // than inventing a failure for a process that is still there.
    if signal == 0o177 {
        return 0;
    }
    128 + signal
}

/// One attached client.
struct Client {
    writer: SharedWriter,
    stream: u32,
    /// Distinguishes THIS attachment from a later one on the same session. Without it a client
    /// whose connection ends after being superseded detaches the client that replaced it.
    token: u64,
    /// The size this client last advertised. Recorded whether or not it is applied — that is what
    /// lets a client that claims ownership later have its size take effect at once.
    columns: u16,
    rows: u16,
    /// The pixels of that size, zero if the client did not say.
    pixels: (u16, u16),
    /// Per-client, because it holds the tail of an unfinished escape sequence.
    classifier: InputClassifier,
    /// Its images on their way after a repaint, if it has any. Only the reader sends them.
    transfer: Option<Arc<Transfer>>,
    /// Whether it still answers, for a client that asked to be probed (#593, `keepalive`).
    keepalive: Option<keepalive::Keepalive>,
    /// What it said it is, and when it attached, in milliseconds since the epoch (#688).
    identity: ClientIdentity,
    attached_at: u64,
    /// The session it is attached to, which the log line written when it leaves names.
    session: SessionId,
}

/// Who an attaching client said it is (#688), as its attach request put it: what kind of client,
/// and the machine it is on. Both none for a client that said nothing, an older one's.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ClientIdentity {
    pub kind: Option<ClientKind>,
    pub hostname: Option<String>,
    /// Not something it said: who the transport says is on the other end of its connection
    /// (`Transport::peer`, such as `pid 96128`), for the log line written when it leaves. The
    /// terminal API does not list it.
    pub peer: Option<String>,
}

/// A client as the daemon's log names it: `pane client 12 on mac-a (pid 96128)`, with each part
/// it has.
fn describe_client(token: u64, identity: &ClientIdentity) -> String {
    let kind = identity.kind.map_or("client", |kind| kind.name());
    let mut text = if identity.kind.is_some() {
        format!("{kind} client {token}")
    } else {
        format!("client {token}")
    };
    if let Some(hostname) = &identity.hostname {
        text.push_str(&format!(" on {hostname}"));
    }
    if let Some(peer) = &identity.peer {
        text.push_str(&format!(" ({peer})"));
    }
    text
}

pub use wr_protocol::terminal::ClientKind;

/// One attached client as the terminal API lists it (`Described::clients`, #688).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClientInfo {
    /// The attachment's token: unique among this daemon's clients, and across a hand-off
    /// (`SessionStore::adopt_all`).
    pub id: u64,
    pub identity: ClientIdentity,
    /// When it attached, in milliseconds since the epoch.
    pub attached_at: u64,
    /// The size it last advertised, 0 by 0 when it has none.
    pub columns: u16,
    pub rows: u16,
    /// Whether the pty follows its size (ADR 0042).
    pub owns_size: bool,
    pub keepalive: KeepaliveState,
}

/// Where a client's keepalive stands (#593, #688): never probed, because it didn't ask; answering
/// its probes; one or more missed; or stale, missing enough that it no longer counts as attached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeepaliveState {
    Off,
    Answering,
    Late,
    Stale,
}

impl KeepaliveState {
    pub const ALL: [KeepaliveState; 4] = [
        KeepaliveState::Off,
        KeepaliveState::Answering,
        KeepaliveState::Late,
        KeepaliveState::Stale,
    ];

    pub fn name(self) -> &'static str {
        match self {
            KeepaliveState::Off => "off",
            KeepaliveState::Answering => "answering",
            KeepaliveState::Late => "late",
            KeepaliveState::Stale => "stale",
        }
    }
}

impl Client {
    /// This client as the terminal API lists it, `owner` being the session's size owner.
    fn info(&self, owner: Option<u64>) -> ClientInfo {
        ClientInfo {
            id: self.token,
            identity: self.identity.clone(),
            attached_at: self.attached_at,
            columns: self.columns,
            rows: self.rows,
            owns_size: owner == Some(self.token),
            keepalive: self
                .keepalive
                .as_ref()
                .map_or(KeepaliveState::Off, keepalive::Keepalive::state),
        }
    }

    /// This client as the daemon's log names it (`describe_client`).
    fn describe(&self) -> String {
        describe_client(self.token, &self.identity)
    }

    /// Whether it has stopped answering its probes, and so no longer counts as attached.
    fn is_stale(&self) -> bool {
        self.keepalive
            .as_ref()
            .is_some_and(keepalive::Keepalive::is_stale)
    }

    /// Whether this client is allowed to own the size. A client that has not advertised one yet
    /// cannot: a relay forked into a pipe rather than a terminal reports 0x0, and letting that own
    /// would resize every other viewer's pty to nothing.
    fn may_own(&self) -> bool {
        self.columns > 0 && self.rows > 0
    }
}

/// Every client attached to a session, and which of them the pty follows.
///
/// **The size-owner policy, from the design doc.** Two clients will not agree on a window size and
/// last-write-wins makes the pty thrash, so exactly one of them owns it at a time. Ownership is
/// claimed by ACTING — typing, or clicking — never by merely attaching, resizing in the background,
/// or having a terminal answer a query. See `crate::terminal::input`.
#[derive(Default)]
struct Attached {
    clients: Vec<Client>,
    /// The token of the client whose size the pty follows, if any.
    owner: Option<u64>,
    /// Whether the screen changed since its record was last taken (`changed_screens`): set by the
    /// reader on output and by `apply_size` on a resize, so an idle session is not rewritten to
    /// disk every tick. Here, under the lock both of them already take.
    changed: bool,
    /// The terminal API's waits on this session (#690, `crate::terminal::wait`). Here, under the
    /// lock the reader takes around every read, so a session with none pays one `is_empty` per
    /// read, and one added is told of every byte read after it, and no byte before.
    waiters: waits::Waiters,
    /// The last size `apply_size` set and the one it replaced, while the shell may still write the
    /// old one back (`attached::keep_applied_size`, #640).
    applied: Option<Applied>,
}

/// A size `apply_size` set, kept for a moment in case the shell undoes it.
///
/// Readline reads the pty's size and writes the same value back each time it prepares for a
/// prompt (`set_winsize` in its `rltty.c`), so bash does this, and on macOS `/bin/sh` too. A
/// resize that lands between that read and that write is undone by the shell itself, and the
/// master is never told. The reader checks for exactly that, the replaced size back, on the
/// output that follows, which is the prompt readline was preparing.
#[derive(Clone, Copy)]
struct Applied {
    size: Size,
    replaced: Size,
    at: Instant,
}

impl Attached {
    /// A new session's: nobody attached yet, and a screen no record has been taken of.
    fn unrecorded() -> Attached {
        Attached {
            changed: true,
            ..Attached::default()
        }
    }

    fn client(&mut self, token: u64) -> Option<&mut Client> {
        self.clients.iter_mut().find(|client| client.token == token)
    }

    /// Every client as the terminal API lists it (#688).
    fn listed(&self) -> Vec<ClientInfo> {
        self.clients
            .iter()
            .map(|client| client.info(self.owner))
            .collect()
    }

    /// The size the pty should be at, or none if nobody owns it.
    fn owned_size(&self) -> Option<Size> {
        let owner = self.owner?;
        self.clients
            .iter()
            .find(|client| client.token == owner)
            .filter(|client| client.may_own())
            .map(|client| Size {
                columns: client.columns,
                rows: client.rows,
                x_pixels: client.pixels.0,
                y_pixels: client.pixels.1,
            })
    }

    /// Gives `token` the size, if it is allowed to have it. Returns the size to apply.
    fn claim(&mut self, token: u64) -> Option<Size> {
        let eligible = self.client(token).is_some_and(|client| client.may_own());
        if !eligible {
            return None;
        }
        self.owner = Some(token);
        self.owned_size()
    }
}

/// Where the reader is sending output, captured so the write can happen outside the lock.
struct Target {
    writer: SharedWriter,
    stream: u32,
    token: u64,
    /// Where this client's output takes an `images::ABORT`, when its transfer has just been
    /// stopped part way through a load.
    abort_at: Option<usize>,
}

/// Hands out attachment tokens. Process-wide and monotonic; the value means nothing but "later".
static NEXT_TOKEN: AtomicU64 = AtomicU64::new(1);

/// Numbers every session this process holds, so two sessions under one id are never mistaken for
/// each other (`SessionStore::still_holds`). A pointer would not do: the allocator reuses a freed
/// session's address for the next one.
static NEXT_SESSION: AtomicU64 = AtomicU64::new(1);

/// Held for reading while a session that has left the store is still being ended (`terminate`),
/// and for writing by a hand-off (`SessionStore::frozen`). A termination runs outside the store
/// lock, so without this an exec could land in its grace period: the SIGKILL sweep would never
/// run, and a descendant that ignores SIGHUP would outlive its session.
static TERMINATING: std::sync::RwLock<()> = std::sync::RwLock::new(());

/// The pty, the shadow and the attachments of one session — everything an operation needs, lifted
/// out of the store so no store lock is held while any of them is touched.
type SessionParts = (Arc<Pty>, Arc<Mutex<Shadow>>, Arc<Mutex<Attached>>);

/// What a client said about a session (`Session::metadata`), as key and value pairs.
type Metadata = Vec<(String, String)>;

/// The metadata key for when a session was created, in milliseconds since the epoch, which orders
/// sessions the app's layout does not name (#255). A hand-off carries it, so it never resets.
pub const CREATED_KEY: &str = "created";

/// The client-minted session id, as the wire carries it.
pub use wr_protocol::terminal::SessionId;

/// One session as a hand-off carries it to the next program: what that program needs to adopt it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrozenSession {
    pub id: SessionId,
    pub pid: i32,
    /// The pty master's descriptor number in this process.
    pub master: i32,
    pub columns: u16,
    pub rows: u16,
    /// The screen as VT bytes, as an attaching client is shown it (`Shadow::replay_for`), never a
    /// snapshot: two daemon revisions share no snapshot format, and they do share VT.
    pub screen: Vec<u8>,
    /// The session's metadata (`Session::metadata`), so its workroom survives the hand-off.
    pub metadata: Vec<(String, String)>,
    /// Its program status records (#358): the screen's VT carries none, and a record still
    /// waiting on the user must not vanish because the daemon was replaced.
    pub program_status: Store,
    /// What its shell was built from (`Recipe`, #693), so a `session.new` from it after the
    /// hand-off is built as it was; `None` for one the program had none for, and from a table
    /// before version 5.
    pub recipe: Option<Recipe>,
    /// Its resume state (ADR 0082): the shell keeps its token across the hand-off, so the next
    /// program checks reports with the same one. `None` for a session given no token, and from a
    /// table before version 6.
    pub resume: Option<crate::terminal::resume::Carried>,
}

/// What a client needs to know about a session it is not attached to, for the session list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionInfo {
    pub id: SessionId,
    /// The pty child's pid — the shell, not the foreground program. The app reports it in session
    /// listings and crash diagnostics.
    pub pid: i32,
    pub attached: bool,
    /// The foreground command, resolved at read time rather than stored — a session's foreground
    /// process changes without the daemon being told, so a cached value is wrong more often than
    /// it is right.
    pub foreground: Option<String>,
    pub cwd: Option<String>,
    /// The foreground program's Claude profile (`CLAUDE_CONFIG_DIR`), read at the same time and
    /// for the same reason as `foreground`; the app uses it to tell which Claude account a pane
    /// runs (#480).
    pub claude_profile: Option<String>,
    /// `CODEX_HOME` for a confirmed foreground Codex. Empty means unset, absent means unknown.
    pub codex_profile: Option<String>,
    /// What the client said about the session when it created it (`Session::metadata`).
    pub metadata: Vec<(String, String)>,
}

/// One session as the terminal API lists it (`SessionStore::described`): its `SessionInfo`, and
/// what only its shadow knows. Kept out of `SessionInfo` so the app's session list, which is
/// pinned (ADR 0057), neither changes nor waits on a shadow lock.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Described {
    pub info: SessionInfo,
    /// The title its program last set (OSC 0 or 2), `None` until one does or in a build without
    /// `terminal-state`.
    pub title: Option<String>,
    pub coding_agent: Option<crate::terminal::program_status::CodingAgent>,
    /// Its resume record (ADR 0082), without the command's arguments; `None` when no program has
    /// reported one.
    pub resume: Option<crate::terminal::resume::Redacted>,
    /// Every client attached to it, in the order they attached (#688).
    pub clients: Vec<ClientInfo>,
}

/// What runs in a session's foreground (`SessionStore::foreground`), for a prompt (#692).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Foreground {
    /// Its process group, `None` when it can't be read.
    pub group: Option<libc::pid_t>,
    /// The name a user would know its program by, as the app's pane titles name it.
    pub name: Option<String>,
    /// Whether it is the session's interactive shell itself.
    pub shell: bool,
}

pub struct Session {
    pub id: SessionId,
    /// Shared with the session's reader thread, which outlives any one connection. The `Arc` is
    /// also what keeps the master descriptor open until that thread has finished with it, so
    /// killing a session cannot pull the fd out from under a read in progress.
    pty: Arc<Pty>,
    /// The emulator shadowing this session's screen, so a client that attaches later can be shown
    /// what is on it. Behind its own lock rather than the store's: the reader writes to it on
    /// every read, and holding the whole store for that would serialise every session's output
    /// behind every other session's.
    shadow: Arc<Mutex<Shadow>>,
    /// Every attached client and the size owner among them. Shared with the reader, which
    /// forwards to all of them and to the shadow alone when there are none.
    attached: Arc<Mutex<Attached>>,
    /// This session's number, from `NEXT_SESSION`.
    number: u64,
    /// Which workroom the session belongs to, its first title, and when it was created, as the
    /// client that created it said (`dispatch::session_metadata`), plus `created` from here. Only
    /// two keys ever change after creation: `workroom`, by a `Retag` frame
    /// (`SessionStore::set_workroom`), and `title`, the session's label, by the terminal API's
    /// `session.label` (`SessionStore::set_label`, #694), which the app sends when its tab is
    /// renamed.
    metadata: Vec<(String, String)>,
    /// `SessionSpec::interactive`.
    interactive: bool,
    /// What its programs reported about resuming them (ADR 0082), `None` for a session given no
    /// token: a run or one-off command, or one from a daemon running as root. Shared with the
    /// reader, which feeds it every read under the attachment lock (`read_session`).
    resume: crate::terminal::resume::SharedResume,
}

/// What runs as a pty's foreground process `group`, in a session whose resume state is `resume`:
/// the process that stands for the group (`resume::foreground_process`, the resumed program
/// rather than its helper), and the name a user knows it by (`process::executable_name`). A
/// resumed program that has not yet `execv`d still has its helper's name, and reads as having
/// none. The resume lock is taken alone, with the attachment's released (`Session` lock order).
pub(crate) fn foreground_named(
    group: Option<libc::pid_t>,
    resume: &crate::terminal::resume::SharedResume,
) -> (Option<libc::pid_t>, Option<String>) {
    use crate::terminal::process::executable_name;
    let Some(group) = group else {
        return (None, None);
    };
    let process = crate::terminal::resume::foreground_process(
        resume,
        group,
        crate::terminal::process::identity,
    );
    let name = executable_name(process);
    let name = if process != group && name == executable_name(group) {
        None
    } else {
        name
    };
    (Some(process), name)
}

impl Session {
    pub fn info(&self) -> SessionInfo {
        let (foreground, name) = foreground_named(self.pty.foreground_pgid(), &self.resume);
        SessionInfo {
            id: self.id,
            pid: self.pty.child_pid(),
            // A client that has stopped answering its probes does not count (#593): its Mac is
            // most likely asleep or off the network, and another Mac's list must show the session.
            attached: lock_or_recover(&self.attached)
                .clients
                .iter()
                .any(|client| !client.is_stale()),
            cwd: foreground.and_then(crate::terminal::process::working_directory),
            // Only ask for the confirmed program's own profile, never the shell's or helper's.
            claude_profile: foreground
                .filter(|_| name.as_deref() == Some("claude"))
                .and_then(crate::terminal::process::claude_profile),
            codex_profile: foreground
                .filter(|_| name.as_deref() == Some("codex"))
                .and_then(crate::terminal::process::codex_profile),
            foreground: name,
            metadata: self.metadata.clone(),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    #[error("session {0} already exists")]
    AlreadyExists(String),
    #[error("no session {0}")]
    NotFound(String),
    /// A client asked for this id to be killed a moment ago, so it is not started again: see
    /// `SessionStore::refuse`.
    #[error("session {0} was ended and is not started again")]
    Ended(String),
    #[error(transparent)]
    Pty(#[from] PtyError),
    /// The client could not take its repaint whole, so it was not attached at all.
    ///
    /// A PARTIAL repaint is worse than none: a chunk boundary can fall inside an escape sequence,
    /// so the client's parser is left mid-sequence and the next live output completes it as
    /// garbage. That is the exact failure the chunking comment cites as the reason not to
    /// truncate, and stopping early is truncating. Failing the attach instead means no half-painted
    /// pane and no client left registered on a writer that cannot keep up — the caller gets a
    /// `Failure` frame and can retry from a clean terminal.
    #[error("session {0} could not be repainted")]
    RepaintFailed(String),
    /// The OS could not start the session's reader thread, so the session was ended again at once.
    #[error("session {0} could not start: no thread for its output")]
    ReaderFailed(String),
}

/// Why `SessionStore::signal_run` sent nothing.
#[derive(Debug)]
pub enum RunSignalError {
    NotFound,
    NotARun,
    Failed(std::io::Error),
}

/// A session's screen as `SessionStore::changed_screens` takes it, for its record.
pub struct TakenScreen {
    pub id: SessionId,
    /// Which session under `id` this was, for `SessionStore::still_holds`.
    pub session: u64,
    pub columns: u16,
    pub rows: u16,
    pub record: Vec<u8>,
}

/// Owns every live session. Cheap to clone; all clones share one map.
///
/// # Lock order
///
/// Every lock the terminal code takes, and the one order they nest in: a lock is taken only while
/// holding locks above it on its own branch, never one below it or on another branch. Check an
/// edit that takes a lock against this before anything else.
///
/// ```text
/// Subscriber.queue          a program-status subscription being set up (`Connection::subscribe`)
/// ├─ Hub.subscribers        registering it
/// ├─ Hub.boot
/// └─ (the store map, then each shadow on its own: the snapshot, `program_status_events`)
///
/// TERMINATING               read: `kill`, `kill_all`, `end_if_absent` and a reader's end, through
/// │                         their SIGHUP grace; write: a hand-off's freeze (`frozen_formatting`)
/// ├─ ending                 a second kill waiting for the first, and `Ending` as it drops
/// ├─ Runs.wake              a reader's end raising it (`Hooks::ended`)
/// └─ sessions               the store map
///    ├─ refused             `create_then` checks it; `refuse` takes it alone
///    ├─ ending              `mark_ending` as sessions leave the map, `is_ending`
///    ├─ Runs.wake           `signal_run` (`Hooks::run_signalled`)
///    └─ attached            per session: `list` (`Session::info`), the end of `attach`, the freeze
///       ├─ shadow           per session: `attach`'s repaint, `apply_size`, `send_images`,
///       │                   `send_probes`, a read, a wait starting (`add_waiter`), the screens
///       │                   tick publishing a cleared resume record (`watch_resume_owners`)
///       │  ├─ Hub.boot      a status event built under it (a read, `change_program_status`)
///       │  ├─ Waiter.state  a wait starting: the screen and the shadow's state it starts from
///       │  └─ Transfer      a client's image queues: `send_images` taking the next chunk
///       ├─ resume           per session: a read feeding it reports, the freeze carrying it, and
///       │                   the screens tick reading the record a cleared owner left (#824),
///       │                   each released before the shadow is taken to put the record in the
///       │                   status, and a read whose prompt count changed telling it of the
///       │                   prompt once the shadow is released; `described` and the tick's owner
///       │                   check (`resume::watch_owners`) take it alone, with the map released,
///       │                   and `list` (`Session::info`) and the tick's look at each session
///       │                   (`watch_resume_owners`) under the map with the attachment lock
///       │                   released, as `foreground` takes it alone (`foreground_named`)
///       ├─ Transfer         a read stopping a client's transfer
///       ├─ Waiter.state     a wait starting on a session whose reader has just ended
///       ├─ encoders        the image encoders' sender: `attach` starting a transfer
///       ├─ writer           a connection's writer: `attach`'s repaint
///       ├─ events Hub.state a client attaching or leaving (`Hooks::client_attached`, #688), and
///       │                   a hand-off carrying the events (`Hub::carry`)
///       └─ KeptScreens.work raised on output and on a resize (`Hooks::screen_changed`)
/// ```
///
/// `Runs.wake` and `KeptScreens.work` are `util::Wake`s, the observers' own (`Hooks`): the store
/// reaches them only through a hook, called directly on the thread at that point, so each is taken
/// exactly where it was when the store held them.
///
/// Taken alone, under nothing and with nothing under them: `Hub.subscribers` and each
/// `Subscriber.queue` as a publish takes them (`Hub::publish` copies the list first, and publishes
/// only with every session lock released); the terminal API's `events::Hub.state` as an event is
/// made (`Hooks`, with every session lock released, a reader's end under `TERMINATING`'s read
/// lock) and as a subscriber reads, which take nothing under it, and under a session's attachment
/// lock only as a client arrives or leaves, so the events' clients change in the order the
/// session's do (#688), and as a hand-off carries it under the freeze's locks (`Hub::carry`); a
/// `Waiter.state` as a reader, the runs watcher or a
/// program status change tells it what happened, and as its request waits on it, each with every
/// session lock released; a `Waiter.matcher` by its wait's thread alone, which takes
/// `Waiter.state` under it only to take the queued output and to count each chunk it has
/// matched, never while matching one; a `Transfer` as an encoder looks at it and finishes; a shadow as an encoder copies its pixels, as `compress_shadows` and
/// `promote_unprobed` visit each one after releasing the map, and as the terminal API's
/// `terminal.capture` reads one and `terminal.wait` checks a shell's marks (`SessionStore::shadow`,
/// then the shadow's lock alone). The store map is released before a
/// reader starts (`create_then`), and before `changed_screens` or the keepalive ticker
/// (`keepalive::tick`) takes any session's attachment lock.
/// The forward, layout, watch and rpc locks never nest with these.
///
/// # Poisoned locks
///
/// Every one of these is recovered when a panic poisoned it, through `util::lock_or_recover` (owner
/// decision D5): nothing under them is left half-changed in a way a later holder could misread, and
/// a panic under one must not stop a session draining. None is an exception. The one exception in
/// the daemon is a connection's writer, which every service treats as a closed connection once
/// poisoned: a panic while it was held can leave part of an envelope on the stream, and a frame
/// written after it would be misread by the peer's decoder.
/// What an attach carrying a resume record finds of its id (`SessionStore::found`, #826).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Found {
    /// A live session, which the attach joins: nothing resumes.
    Live,
    /// Gone with its daemon or its host: the record may make it again.
    EndedWithItsDaemon,
    /// Ended under this daemon's boot, on purpose or by its own exit: the record never resumes,
    /// and the attach is answered as it would be without one.
    EndedHere,
}

#[derive(Clone, Default)]
pub struct SessionStore {
    sessions: Arc<Mutex<HashMap<SessionId, Session>>>,
    /// What observes the sessions: kept screens, run sessions and program status. The store calls
    /// them at each point in a session's life (`Hooks`) and holds none of their state itself.
    hooks: Arc<Hooks>,
    /// Kills still running on threads of their own (`serve`'s Kill), whose sessions have already
    /// left the map. See `is_killing`.
    kills_in_flight: Arc<AtomicUsize>,
    /// Sessions out of the map whose shells `kill` or `kill_all` is still ending. A second kill of
    /// one waits on the first, so neither returns before the shell is gone. See `Ending`. Counted,
    /// so a session created again under an id still being ended, and killed, is not unmarked when
    /// the first kill finishes.
    ending: Arc<(Mutex<HashMap<SessionId, usize>>, Condvar)>,
    /// Ids a client asked to kill, and when each refusal ends, which `create_then` refuses until
    /// then (#297). Only ever locked alone or inside the session map's lock, never the other way
    /// round.
    refused: Arc<Mutex<HashMap<SessionId, Instant>>>,
    /// Every id whose session ended under this program: its shell exited, or a client killed it
    /// (or killed the id while nothing held it). A record never resumes one of these (`found`,
    /// #826): only a session that ended with its daemon or its host does. Set where the session
    /// leaves the map, under its lock, and only ever locked alone or inside it. One id per session
    /// ended in the program's life, and none cleared: an id made again and ended again is one
    /// entry.
    ended_here: Arc<Mutex<std::collections::HashSet<SessionId>>>,
    /// Where `refused` is kept for the next program to serve this socket, when this one serves
    /// one (`keep_refusals`).
    refusals: Arc<OnceLock<PathBuf>>,
    /// The socket this store's daemon serves, which every session's shell is told as
    /// `WORKROOM_DAEMON` (#684). Unset for a daemon on stdio, which no pane can reach.
    socket: Arc<OnceLock<PathBuf>>,
    /// The thread that probes the clients that asked for it (#593), started by the first.
    keepalive: Arc<keepalive::Ticker>,
    /// What each live session's shell was built from (`Recipe`), so the terminal API's
    /// `session.new` (#693) builds a new session as its caller's was. Kept apart from the map, by
    /// id, and only for sessions this program created: one a hand-off adopted has none.
    recipes: Arc<Mutex<HashMap<SessionId, Arc<Recipe>>>>,
}

/// What a session's shell was built from, before `shell::invocation` added the shell
/// integration's variables and the daemon its own (#693): the environment, the shell, Ghostty's
/// resources, and the folder a daemon without a bin folder puts after a host pane's PATH.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Recipe {
    pub environment: Vec<(OsString, OsString)>,
    pub shell: String,
    pub resources: String,
    /// The shell a run session's supervisor runs its command in (`dispatch::run_invocation`).
    pub run_shell: Option<OsString>,
    pub commands: Option<PathBuf>,
    /// The app that made the session turned resume off (`resume::SETTING_VARIABLE`, #827), so
    /// neither it nor a session `session.new` builds from it gets a resume token. Off by default,
    /// so a recipe that says nothing of it (the fallback, an older hand-off's) resumes.
    pub resume_off: bool,
}

/// One text of a recipe as a hand-off table carries it: a string, or its bytes when it is no
/// UTF-8, so an environment crosses whole.
fn text_json(text: &OsStr) -> serde_json::Value {
    use std::os::unix::ffi::OsStrExt;
    match text.to_str() {
        Some(text) => serde_json::Value::String(text.to_string()),
        None => serde_json::json!({"bytes": text.as_bytes()}),
    }
}

fn text_of(value: &serde_json::Value) -> Option<OsString> {
    use std::os::unix::ffi::OsStringExt;
    match value {
        serde_json::Value::String(text) => Some(OsString::from(text)),
        value => {
            let bytes = value.get("bytes")?.as_array()?;
            let bytes: Option<Vec<u8>> = bytes
                .iter()
                .map(|byte| byte.as_u64().and_then(|byte| u8::try_from(byte).ok()))
                .collect();
            Some(OsString::from_vec(bytes?))
        }
    }
}

impl Recipe {
    /// As a hand-off table carries it (#693): JSON whose texts are strings, or bytes for none.
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "environment": self
                .environment
                .iter()
                .map(|(key, value)| serde_json::json!([text_json(key), text_json(value)]))
                .collect::<Vec<_>>(),
            "shell": self.shell,
            "resources": self.resources,
            "run_shell": self.run_shell.as_deref().map(text_json),
            "commands": self.commands.as_deref().map(|path| text_json(path.as_os_str())),
            "resume_off": self.resume_off,
        })
    }

    /// What [`Recipe::to_json`] wrote, or none for anything else.
    pub fn from_json(value: &serde_json::Value) -> Option<Recipe> {
        let environment = value["environment"]
            .as_array()?
            .iter()
            .map(|pair| Some((text_of(pair.get(0)?)?, text_of(pair.get(1)?)?)))
            .collect::<Option<Vec<_>>>()?;
        let optional = |key: &str| match &value[key] {
            serde_json::Value::Null => Some(None),
            text => text_of(text).map(Some),
        };
        Some(Recipe {
            environment,
            shell: value["shell"].as_str()?.to_string(),
            resources: value["resources"].as_str()?.to_string(),
            run_shell: optional("run_shell")?,
            commands: optional("commands")?.map(PathBuf::from),
            // Missing from a table an older program wrote: on, as it was.
            resume_off: value["resume_off"].as_bool().unwrap_or(false),
        })
    }
}

/// Sessions marked as being ended in `SessionStore::ending` until dropped, panics included.
struct Ending<'a> {
    store: &'a SessionStore,
    ids: Vec<SessionId>,
}

/// How a session's pty should be started. Grouped into one struct because the list is long enough
/// that positional arguments stop being readable, and every field is required.
pub struct SessionSpec<'a> {
    pub id: SessionId,
    pub program: &'a OsStr,
    /// What the child sees as `argv[0]`. `None` repeats `program`, which is the ordinary
    /// convention; a login shell needs its own name prefixed with `-` here instead.
    pub argv0: Option<&'a OsStr>,
    pub args: &'a [OsString],
    pub env: &'a [(OsString, OsString)],
    pub cwd: Option<&'a OsStr>,
    pub columns: u16,
    pub rows: u16,
    /// The client's metadata for the session (`Session::metadata`); `created` is added here.
    pub metadata: &'a [(String, String)],
    /// The program is an interactive shell, not a run command: a report it sends itself is never
    /// a program waiting on the user (#481).
    pub interactive: bool,
}

/// Tries `attempt` until it gives a value or `deadline` passes.
fn until<T>(deadline: Instant, mut attempt: impl FnMut() -> Option<T>) -> Option<T> {
    loop {
        if let Some(value) = attempt() {
            return Some(value);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[cfg(test)]
mod tests;
