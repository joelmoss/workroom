//! `workroom daemon restart`: replaces the session daemon's process, keeping its terminal sessions
//! when it can.
//!
//! A daemon can get into a state only a new process cures (a request count that wrapped and
//! refused every request, say), and a person had no way to replace it. This does, in order:
//!
//! 1. **Nothing listening** on the socket: a daemon is started there (`started`), but only when
//!    the path is absent or a socket and the daemon's lock beside it is free ([`vacancy`]). Any
//!    other entry there is refused untouched. A held lock is a daemon that can't be reached: it
//!    goes on to step 3 when the one process serving the socket is found ([`holder`]).
//! 2. **Keep the sessions**: a forced hand-off (`crate::daemon::handoff`) to the program the
//!    daemon already runs, or to this binary only when that file is gone ([`hand_off_binary`]),
//!    which replaces the program in place with `execve`, so the pid and every shell stay
//!    (`kept_sessions`). Refusals that pass (a repository command running, a session ending) are
//!    retried for [`RETRY_FOR`].
//! 3. **End the sessions**, only with `--end-sessions`, only on a Mac ([`ENDS_SESSIONS`]) and
//!    only when step 2 can't keep them:
//!    SIGTERM, then SIGKILL, to the pid the socket's peer credential names and, when that does
//!    not greet, whose command line serves the socket; or, when nothing can connect, the one
//!    process whose command line serves it while its lock is held. Never one found by name
//!    alone. Then a new daemon (`ended_sessions`). Without the flag it fails with
//!    `SessionsWouldEnd`, saying why.
//!
//! The daemon's own kill ends what a session left running outside its shell (`terminate`'s
//! descendant sweep and a run session's `sweep_run_session`); a signal death does neither. So
//! before the signal this records the daemon's descendants and what is in its run sessions, and
//! once it is gone, ends what of them is still the same process ([`left_behind`]).

use std::io::ErrorKind;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::json;

use super::kind::{CliError, Kind};
use super::{Args, Context, Outcome};
use crate::cli::hand_off::{Answer, request_hand_off};
use crate::daemon::handoff::HandOffError;
use crate::terminal::api::{DAEMON_VARIABLE, PANE_VARIABLE};
use wr_protocol::envelope::MIN_HANDOFF_VERSION;

/// The envelope's command, for success and failure alike.
const COMMAND: &str = "daemon restart";

/// How long refusals that can pass are retried before the sessions are said not to be kept.
const RETRY_FOR: Duration = Duration::from_secs(5);
/// The first wait between two attempts; each wait after doubles, up to [`MAX_BACKOFF`].
const FIRST_BACKOFF: Duration = Duration::from_millis(100);
const MAX_BACKOFF: Duration = Duration::from_secs(1);
/// How long a daemon gets to greet.
const GREETING_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a started daemon gets to greet.
const START_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the old daemon gets to exit on SIGTERM, and then on SIGKILL.
const TERM_GRACE: Duration = Duration::from_secs(3);
const KILL_GRACE: Duration = Duration::from_secs(2);
/// How long the old daemon's single-instance lock gets to come free once it is gone.
const LOCK_GRACE: Duration = Duration::from_secs(3);
/// How long what the old daemon's sessions left running gets to exit on SIGHUP before SIGKILL, as
/// `terminate` and `sweep_run_session` give it.
const LEFT_BEHIND_GRACE: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(20);
/// The size of a unix socket's address (`sun_path`), its closing NUL included.
#[cfg(target_os = "linux")]
const SUN_PATH_LIMIT: usize = 108;
#[cfg(not(target_os = "linux"))]
const SUN_PATH_LIMIT: usize = 104;

/// `daemon restart`'s flags.
pub(super) const RESTART_FLAGS: &[super::Flag] = &[
    super::Flag {
        name: "end-sessions",
        usage: "If the daemon can't keep its terminal sessions, end them and restart it anyway",
        ..super::Flag::BOOL
    },
    super::Flag {
        name: "socket",
        usage: "The daemon's socket (defaults to the daemon of this terminal, else this Mac's)",
        ..super::Flag::VALUE
    },
];

/// What happened, as the success envelope carries it.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "outcome", rename_all = "snake_case")]
pub(super) enum Restarted {
    /// No daemon was running; one was started.
    Started { pid: i32 },
    /// The daemon's program was replaced in place: the same pid, every session kept.
    KeptSessions { pid: i32 },
    /// The daemon was ended, with its sessions, and a new one started.
    EndedSessions { pid: i32, previous_pid: i32 },
}

impl Restarted {
    fn human(&self) -> String {
        match self {
            Restarted::Started { pid } => {
                format!("No session daemon was running; started one (pid {pid}).\n")
            }
            Restarted::KeptSessions { pid } => format!(
                "Restarted the session daemon (pid {pid}); its terminal sessions kept running.\n"
            ),
            Restarted::EndedSessions { pid, previous_pid } => format!(
                "Restarted the session daemon (pid {pid}, was {previous_pid}); its terminal \
                 sessions ended.\n"
            ),
        }
    }
}

/// Why the sessions can't be kept: `SessionsWouldEnd`'s `details.reason`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Reason {
    RepositoryBusy,
    FilesystemStuck,
    SessionsBusy,
    HandOffInProgress,
    PredatesHandOff,
    Unresponsive,
    Failed,
}

impl Reason {
    pub(super) fn code(self) -> &'static str {
        match self {
            Reason::RepositoryBusy => "repository_busy",
            Reason::FilesystemStuck => "filesystem_stuck",
            Reason::SessionsBusy => "sessions_busy",
            Reason::HandOffInProgress => "hand_off_in_progress",
            Reason::PredatesHandOff => "predates_hand_off",
            Reason::Unresponsive => "unresponsive",
            Reason::Failed => "failed",
        }
    }

    /// Whether a refusal for this reason can pass, so the hand-off is worth asking for again.
    fn passes(self) -> bool {
        matches!(
            self,
            Reason::RepositoryBusy
                | Reason::FilesystemStuck
                | Reason::SessionsBusy
                | Reason::HandOffInProgress
        )
    }
}

/// How the daemon refused a hand-off, from its words (the `Failure` frame carries only text).
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Refusal {
    /// The binary offered is older than the daemon's own build.
    Older,
    /// Any other refusal, and why.
    Other(Reason),
}

/// [`Refusal`] for a `HandOffError`'s text, as a daemon sends it.
pub(super) fn refusal(text: &str) -> Refusal {
    let is = |error: HandOffError| text == error.to_string();
    if is(HandOffError::RepositoryBusy) {
        Refusal::Other(Reason::RepositoryBusy)
    } else if is(HandOffError::FilesystemStuck) {
        Refusal::Other(Reason::FilesystemStuck)
    } else if is(HandOffError::SessionsBusy) || is(HandOffError::SessionEnding) {
        Refusal::Other(Reason::SessionsBusy)
    } else if is(HandOffError::InProgress) {
        Refusal::Other(Reason::HandOffInProgress)
    } else if text.contains(", older than this daemon's build ") {
        Refusal::Older
    } else {
        Refusal::Other(Reason::Failed)
    }
}

/// Why the sessions can't be kept, in words, and the daemon's own.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Kept {
    pub(super) reason: Reason,
    pub(super) detail: String,
}

/// Whether `--end-sessions` may end a daemon here: only on a Mac. Off it the daemon is a remote
/// host's, run under a container's entrypoint or a provider's supervisor, or started by the app
/// over ssh with flags of its own, none of which a daemon this command starts would have; the app
/// restarts it by reconnecting the host. Keeping the sessions with a hand-off works everywhere.
const ENDS_SESSIONS: bool = cfg!(target_os = "macos");

/// `SessionsWouldEnd`, for the daemon `pid` that can't keep its sessions because of `kept`. What it
/// says to do next: pass `--end-sessions` where that can end it (`can_end`), else restart it from
/// the Workroom app.
pub(super) fn sessions_would_end(pid: i32, kept: &Kept, can_end: bool) -> CliError {
    let why = match kept.reason {
        Reason::RepositoryBusy => "a repository command or a send is still running in it",
        Reason::FilesystemStuck => "a filesystem operation is stuck on a mount",
        Reason::SessionsBusy => "a session is being ended or repainted",
        Reason::HandOffInProgress => "another restart of it is in progress",
        Reason::PredatesHandOff => "it is too old to hand its sessions to a new program",
        Reason::Unresponsive => "it does not answer",
        Reason::Failed => "handing its sessions to a new program failed",
    };
    let next = if can_end {
        "Pass --end-sessions to restart it and end them"
    } else {
        "On this host it is not ended from here, even with --end-sessions: restart it from the \
         Workroom app, which reconnects the host"
    };
    let mut error = CliError::new(
        Kind::SessionsWouldEnd,
        format!(
            "the session daemon (pid {pid}) can't keep its terminal sessions across a restart: \
             {why} ({}). {next}",
            kept.detail
        ),
    );
    error.details = Some(Box::new(json!({
        "reason": kept.reason.code(),
        "detail": kept.detail,
        "pid": pid,
    })));
    error
}

pub(super) fn run(context: &Context, args: &Args) -> Outcome {
    match args.positional.split_first() {
        Some((sub, rest)) if sub == "restart" => {
            if let Some(extra) = rest.first() {
                return Outcome::Usage(CliError::internal(format!(
                    "unknown command {extra:?} for \"workroom daemon restart\""
                )));
            }
        }
        // `daemon` alone, or with no subcommand it knows, is its help, as cobra shows it.
        _ => return Outcome::Printed(super::command_help("daemon")),
    }
    let restarted = socket(context, args)
        .and_then(|socket| restart(context, Path::new(&socket), args.is_set("end-sessions")));
    match restarted {
        Ok(restarted) if context.json => {
            Outcome::Success(super::envelope::success(COMMAND, &restarted))
        }
        Ok(restarted) => Outcome::Printed(restarted.human()),
        Err(error) => Outcome::FailedIn(COMMAND, error),
    }
}

/// The daemon's socket: `--socket`, else the daemon of the terminal this runs in
/// (`WORKROOM_DAEMON`, or the daemon above), else this Mac's own, where the app keeps it.
fn socket(context: &Context, args: &Args) -> Result<String, CliError> {
    if let Some(socket) = args.value("socket").filter(|socket| !socket.is_empty()) {
        return Ok(socket.to_string());
    }
    let named = context
        .env(DAEMON_VARIABLE)
        .filter(|path| !path.is_empty())
        .or_else(context.daemon_above);
    if let Some(named) = named {
        return Ok(named);
    }
    super::terminal_api::local_socket(context)?.ok_or_else(|| {
        unreachable(format!(
            "no daemon to restart: {DAEMON_VARIABLE} names none, this process does not run \
             under a Workroom daemon, and only a Mac has a daemon of its own; pass --socket"
        ))
    })
}

fn unreachable(message: String) -> CliError {
    CliError::new(Kind::DaemonUnreachable, message)
}

/// What a connection to the socket found.
enum Found {
    /// Nothing could connect: nothing is there, or nothing accepts ([`vacancy`] tells which).
    Nobody,
    /// A daemon, which greeted: its pid and protocol version, and the connection.
    Daemon {
        pid: i32,
        version: u16,
        stream: UnixStream,
    },
    /// Something listens, as process `pid`, but never greeted as a daemon does.
    Silent { pid: Option<i32> },
    /// Something listens that is no daemon.
    NotADaemon,
}

fn find(socket: &Path) -> Found {
    let mut stream = match UnixStream::connect(socket) {
        Ok(stream) => stream,
        Err(_) => return Found::Nobody,
    };
    // The peer credential the kernel recorded at connect: the listening process, whatever it says.
    let pid = crate::daemon::transport::peer_pid(&stream).filter(|pid| *pid > 0);
    let _ = stream.set_read_timeout(Some(GREETING_TIMEOUT));
    let _ = stream.set_write_timeout(Some(GREETING_TIMEOUT));
    match crate::cli::handshake(&mut stream) {
        Ok(version) => match pid {
            Some(pid) => Found::Daemon {
                pid,
                version,
                stream,
            },
            None => Found::Silent { pid: None },
        },
        Err(crate::cli::HandshakeError::Closed) => Found::Silent { pid },
        Err(crate::cli::HandshakeError::NotADaemon) => Found::NotADaemon,
    }
}

fn restart(context: &Context, socket: &Path, end_sessions: bool) -> Result<Restarted, CliError> {
    let found = match find(socket) {
        Found::Nobody => match vacancy(socket)? {
            Vacancy::Free => return start(context, socket).map(|pid| Restarted::Started { pid }),
            // A daemon takes the lock before it binds, so one just starting greets shortly.
            Vacancy::Held => match greets_within(socket, START_TIMEOUT) {
                Found::Nobody if vacancy(socket)? == Vacancy::Free => {
                    return start(context, socket).map(|pid| Restarted::Started { pid });
                }
                found => found,
            },
        },
        found => found,
    };
    let (pid, kept) = match found {
        // The lock is held, and still nothing can connect: a daemon too stuck to accept.
        Found::Nobody => {
            let pid = holder(socket)?;
            let kept = Kept {
                reason: Reason::Unresponsive,
                detail: format!(
                    "it holds {} but nothing can connect to its socket",
                    socket.with_extension("lock").display()
                ),
            };
            (pid, kept)
        }
        Found::NotADaemon => {
            return Err(unreachable(format!(
                "the process on {} is not a Workroom daemon, so it is left alone",
                socket.display()
            )));
        }
        Found::Silent { pid: None } => {
            return Err(unreachable(format!(
                "the process on {} does not answer, and which process it is can't be told, so \
                 it is left alone",
                socket.display()
            )));
        }
        Found::Silent { pid: Some(pid) } => {
            // No greeting proves nothing about who listens, so the process must also be serving
            // this socket by its own command line before it may be ended.
            if !serves(pid, socket) {
                return Err(unreachable(format!(
                    "the process on {} (pid {pid}) does not answer, and is no Workroom daemon \
                     serving it, so it is left alone",
                    socket.display()
                )));
            }
            let kept = Kept {
                reason: Reason::Unresponsive,
                detail: format!("it did not greet within {}s", GREETING_TIMEOUT.as_secs()),
            };
            (pid, kept)
        }
        Found::Daemon {
            pid,
            version,
            stream,
        } => match keep_sessions(socket, pid, version, stream) {
            Ok(()) => return Ok(Restarted::KeptSessions { pid }),
            Err(kept) => (pid, kept),
        },
    };
    if !end_sessions || !ENDS_SESSIONS {
        return Err(sessions_would_end(pid, &kept, ENDS_SESSIONS));
    }
    let new = match end(socket, pid)? {
        Lock::Free => start(context, socket)?,
        Lock::Taken(new) => new,
    };
    Ok(Restarted::EndedSessions {
        pid: new,
        previous_pid: pid,
    })
}

/// Whether a daemon may be started on `socket`, which nothing answers on. The ownership rule,
/// since starting one unlinks the path (`serve::bind`): this command starts a daemon only when the
/// path is absent, or is a socket, checked with `lstat` and so never followed nor opened, AND
/// `<socket>.lock`, the daemon's single-instance lock, is not held. A free or absent lock proves
/// only that no Workroom daemon owns the path. A socket nothing can connect to with no daemon's
/// lock held beside it is most often a gone daemon's, but could be another program's (a datagram
/// socket, or one this user may not connect to); it is unlinked all the same, as `serve` always
/// has, and that program would lose its address, not data. Anything else there is refused, untouched, with its path named: a mistyped
/// `--socket` can name a person's file, a FIFO, a folder or a symlink, and each would be deleted.
/// A held lock is [`Vacancy::Held`]: a daemon owns the socket, just starting or too stuck to
/// accept, and starting another could only fail to take the lock.
fn vacancy(socket: &Path) -> Result<Vacancy, CliError> {
    absent_or_socket(socket)?;
    let lock = socket.with_extension("lock");
    match lock_state(&lock) {
        Ok(LockState::Free) => Ok(Vacancy::Free),
        Ok(LockState::Held) => Ok(Vacancy::Held),
        Ok(LockState::NotALock) => Err(unreachable(format!(
            "{} is not a daemon's lock file, so it is left alone and no daemon was started on {}",
            lock.display(),
            socket.display()
        ))),
        Err(error) => Err(unreachable(format!(
            "{} can't be looked at ({error}), so no daemon was started on {}",
            lock.display(),
            socket.display()
        ))),
    }
}

/// [`vacancy`]'s first half: `socket` is absent or a socket, by `lstat`; anything else refused.
fn absent_or_socket(socket: &Path) -> Result<(), CliError> {
    use std::os::unix::fs::FileTypeExt;
    match std::fs::symlink_metadata(socket) {
        Ok(entry) if entry.file_type().is_socket() => Ok(()),
        Ok(entry) => {
            let kind = entry.file_type();
            let what = if kind.is_symlink() {
                "a symbolic link"
            } else if kind.is_dir() {
                "a folder"
            } else if kind.is_file() {
                "a file"
            } else if kind.is_fifo() {
                "a FIFO"
            } else {
                "a device"
            };
            Err(unreachable(format!(
                "{} is {what}, not a daemon's socket, so it is left alone and no daemon was \
                 started there; check --socket",
                socket.display()
            )))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(unreachable(format!(
            "{} can't be looked at ({error}), so no daemon was started there",
            socket.display()
        ))),
    }
}

/// Whether a daemon may be started on a socket nothing answers on ([`vacancy`]).
#[derive(Debug, PartialEq, Eq)]
enum Vacancy {
    /// The path is absent or a socket, and its lock is free.
    Free,
    /// Its lock is held: a daemon owns it.
    Held,
}

/// A daemon's single-instance lock file (`serve::acquire_instance_lock`), as seen from outside.
enum LockState {
    /// Not there, or there and taken and let go at once without blocking.
    Free,
    /// Held by another process.
    Held,
    /// Something other than a regular file: a symlink, a FIFO, a folder.
    NotALock,
}

/// What `lock` is. Opened without following a symlink nor blocking on a FIFO, read-only, so it is
/// never made nor changed.
fn lock_state(lock: &Path) -> std::io::Result<LockState> {
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::AsRawFd;
    let file = match std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(lock)
    {
        Ok(file) => file,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(LockState::Free),
        Err(error) if error.raw_os_error() == Some(libc::ELOOP) => return Ok(LockState::NotALock),
        Err(error) => return Err(error),
    };
    if !file.metadata()?.is_file() {
        return Ok(LockState::NotALock);
    }
    // SAFETY: the descriptor belongs to `file`, open for both calls; flock takes integers.
    let taken = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0 };
    if taken {
        // SAFETY: as above.
        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
        Ok(LockState::Free)
    } else {
        Ok(LockState::Held)
    }
}

/// [`find`] polled until something answers on `socket`, for up to `timeout`; [`Found::Nobody`]
/// when nothing did.
fn greets_within(socket: &Path, timeout: Duration) -> Found {
    let mut found = Found::Nobody;
    wait(timeout, || {
        found = find(socket);
        !matches!(found, Found::Nobody)
    });
    found
}

/// The daemon that holds `socket`'s lock while nothing can connect to it. With no connection
/// there is no peer credential, so the proof is the one process whose command line serves this
/// socket ([`serves`]) while the lock is held; none or several can't be told apart, and nothing
/// is ended.
fn holder(socket: &Path) -> Result<i32, CliError> {
    let own = std::process::id() as i32;
    let serving: Vec<i32> = wr_exec::processes()
        .iter()
        .map(|process| process.pid)
        .filter(|&pid| pid > 0 && pid != own && serves(pid, socket))
        .collect();
    match serving[..] {
        [pid] => Ok(pid),
        _ => Err(unreachable(format!(
            "nothing can connect to {}, yet {} is held: a daemon owns it that can't be reached, \
             and which process it is can't be told, so it is left alone",
            socket.display(),
            socket.with_extension("lock").display()
        ))),
    }
}

/// Whether process `pid`'s command line says it serves `socket` (`<daemon> serve --socket <it>`).
fn serves(pid: i32, socket: &Path) -> bool {
    let Some(served) = crate::terminal::process::arguments(pid)
        .and_then(|argv| super::terminal_api::served_socket(&argv))
    else {
        return false;
    };
    same_file(Path::new(&served), socket)
}

fn same_file(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    if a == b {
        return true;
    }
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        (Ok(a), Ok(b)) => a.dev() == b.dev() && a.ino() == b.ino(),
        _ => false,
    }
}

/// Replaces daemon `pid`'s program in place, keeping every session: a forced hand-off to the
/// program it runs ([`hand_off_binary`]). Why not, otherwise.
fn keep_sessions(socket: &Path, pid: i32, version: u16, stream: UnixStream) -> Result<(), Kept> {
    if version < MIN_HANDOFF_VERSION {
        return Err(Kept {
            reason: Reason::PredatesHandOff,
            detail: format!(
                "it speaks protocol {version}, and hand-off needs {MIN_HANDOFF_VERSION}"
            ),
        });
    }
    let binary = hand_off_binary(pid)?;
    let started = Instant::now();
    let mut backoff = FIRST_BACKOFF;
    let mut first = Some(stream);
    loop {
        let mut stream = match first.take() {
            Some(stream) => stream,
            None => greeted(socket, pid)?,
        };
        let answer = request_hand_off(
            &mut stream,
            socket,
            &binary,
            true,
            crate::daemon::handoff::APP_TIMEOUT,
        );
        drop(stream);
        let refused = match answer {
            Answer::HandedOff => return Ok(()),
            Answer::Current => {
                return Err(Kept {
                    reason: Reason::Failed,
                    detail: "it said it is current and did not restart".into(),
                });
            }
            Answer::Unsent | Answer::Unanswered => {
                return Err(Kept {
                    reason: Reason::Unresponsive,
                    detail: format!(
                        "it did not answer a restart within {}s",
                        crate::daemon::handoff::APP_TIMEOUT.as_secs()
                    ),
                });
            }
            Answer::NewProgramSilent => {
                return Err(Kept {
                    reason: Reason::Failed,
                    detail: "the new program did not answer, so its sessions may be lost".into(),
                });
            }
            Answer::Refused(text) => match refusal(&text) {
                Refusal::Older => (Reason::Failed, text),
                Refusal::Other(reason) => (reason, text),
            },
        };
        let (reason, detail) = refused;
        if !reason.passes() || started.elapsed() + backoff >= RETRY_FOR {
            return Err(Kept { reason, detail });
        }
        std::thread::sleep(backoff);
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

/// The program daemon `pid` is handed to: the file it runs, as the kernel has it, when that is
/// still a regular file, so a restart replaces the process and not whose build it runs: a
/// separately installed CLI run from another terminal must not swap the app's daemon onto its own
/// build. This binary only
/// when the daemon's file is gone (deleted or replaced on Linux, where `/proc` then names no file).
fn hand_off_binary(pid: i32) -> Result<PathBuf, Kept> {
    if let Some(own) = crate::terminal::process::executable_path(pid)
        .map(PathBuf::from)
        .filter(|own| own.is_file())
    {
        return Ok(own);
    }
    std::env::current_exe().map_err(|error| Kept {
        reason: Reason::Failed,
        detail: format!("neither its program nor this binary can be found: {error}"),
    })
}

/// A new greeted connection to the daemon on `socket`, which must still be process `pid`.
fn greeted(socket: &Path, pid: i32) -> Result<UnixStream, Kept> {
    match find(socket) {
        Found::Daemon {
            pid: now, stream, ..
        } if now == pid => Ok(stream),
        _ => Err(Kept {
            reason: Reason::Unresponsive,
            detail: "it stopped answering while it was asked to restart".into(),
        }),
    }
}

/// Ends daemon `pid`, its sessions with it: SIGTERM, then SIGKILL, then what its sessions left
/// running ([`left_behind`]), then waits for its single-instance lock to come free so a new
/// daemon may take it, or for a new daemon that took it first.
fn end(socket: &Path, pid: i32) -> Result<Lock, CliError> {
    let Some(identity) = crate::terminal::process::identity(pid as u32) else {
        // Already gone (or a zombie, which is gone in all but its entry).
        return wait_for_lock(socket, pid);
    };
    // A command run from one of its terminals is hung up with it; it must live to start the next.
    // Only until then: an ignored SIGHUP would pass to the daemon it starts.
    let own = std::process::id() as i32;
    let _hang_ups = wr_exec::ancestry(own)
        .contains(&pid)
        .then(HangUpsIgnored::new);
    let left = left_behind(pid, own);
    // SAFETY: `kill` takes no pointers; `pid` is the socket's peer, or the one process serving it
    // while its lock is held (`holder`), and still the process recorded.
    unsafe { libc::kill(pid, libc::SIGTERM) };
    if !wait(TERM_GRACE, || gone(pid, identity.start)) {
        if !gone(pid, identity.start) {
            // SAFETY: as above; `gone` just compared its start time, so the pid is not reused.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        if !wait(KILL_GRACE, || gone(pid, identity.start)) {
            return Err(unreachable(format!(
                "the session daemon (pid {pid}) did not exit on SIGTERM or SIGKILL, so no new \
                 one was started"
            )));
        }
    }
    end_left_behind(&left);
    wait_for_lock(socket, pid)
}

/// What became of the single-instance lock once the old daemon was gone.
#[derive(Debug, PartialEq, Eq)]
enum Lock {
    /// Free: this command starts the new daemon.
    Free,
    /// Held by a new daemon, this pid, which already answers on the socket. Something else
    /// started it the moment the old one was gone: the app reconnecting, or a pane's relay
    /// opening its terminal again. Single-instance lets only one in, so it is the new daemon.
    Taken(i32),
}

/// SIGHUP ignored while this lives, then what it was before.
struct HangUpsIgnored(libc::sighandler_t);

impl HangUpsIgnored {
    fn new() -> HangUpsIgnored {
        // SAFETY: plain integers; the previous disposition is kept to put back.
        HangUpsIgnored(unsafe { libc::signal(libc::SIGHUP, libc::SIG_IGN) })
    }
}

impl Drop for HangUpsIgnored {
    fn drop(&mut self) {
        if self.0 != libc::SIG_ERR {
            // SAFETY: plain integers; the disposition `signal` returned in `new`.
            unsafe { libc::signal(libc::SIGHUP, self.0) };
        }
    }
}

/// Whether process `pid`, which started at `start`, has gone: no such process, a zombie, or
/// another process that has its pid now.
fn gone(pid: i32, start: u64) -> bool {
    // SAFETY: `kill` takes no pointers, and signal 0 delivers nothing.
    if unsafe { libc::kill(pid, 0) } != 0
        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
    {
        return true;
    }
    crate::terminal::process::identity(pid as u32).is_none_or(|now| now.start != start)
}

/// What daemon `pid`'s sessions may leave running when it dies by a signal, recorded before it is
/// signalled so a later signal reaches only the same processes. What the daemon's own kill ends:
/// every descendant (`terminate`), and every process in a run session (`sweep_run_session`), the
/// session its supervisor leads, which a server its launcher forked into a group of its own stays
/// in after its parent is gone. Never this process.
fn left_behind(pid: i32, own: i32) -> Vec<wr_exec::Descendant> {
    let mut left = wr_exec::descendants(&[pid]);
    let leaders: Vec<i32> = left
        .iter()
        .map(|process| process.pid)
        .filter(|&leader| is_run_supervisor(pid, leader))
        .collect();
    for leader in leaders {
        for member in wr_exec::session_members(leader) {
            if !left.iter().any(|known| known.pid == member.pid) {
                left.push(member);
            }
        }
    }
    left.retain(|process| process.pid != own && process.pid != pid);
    left
}

/// Whether process `leader` is a run session's supervisor in daemon `daemon`: the daemon's own
/// child, leading a session of its own, that runs `run-supervisor` (`terminal::dispatch`).
fn is_run_supervisor(daemon: i32, leader: i32) -> bool {
    // SAFETY: `getsid` takes no pointers.
    let leads = unsafe { libc::getsid(leader) } == leader;
    leads
        && crate::terminal::process::identity(leader as u32)
            .is_some_and(|identity| identity.parent == daemon as u32)
        && crate::terminal::process::arguments(leader)
            .is_some_and(|argv| argv.iter().any(|argument| argument == "run-supervisor"))
}

/// SIGHUP to what of `left` is still running, as a terminal closing sends it, then SIGKILL to
/// what still is after [`LEFT_BEHIND_GRACE`]: what the daemon's own kill would have ended.
fn end_left_behind(left: &[wr_exec::Descendant]) {
    let running: Vec<&wr_exec::Descendant> = left.iter().filter(|p| p.is_running()).collect();
    if running.is_empty() {
        return;
    }
    for process in &running {
        // SAFETY: `kill` takes no pointers; `is_running` compared the start time just now.
        unsafe { libc::kill(process.pid, libc::SIGHUP) };
    }
    wait(LEFT_BEHIND_GRACE, || {
        !running.iter().any(|p| p.is_running())
    });
    wr_exec::kill_recorded(left);
}

/// Waits until the single-instance lock beside `socket` (`serve::acquire_instance_lock`) is free:
/// taken without blocking and let go at once. A lock file that isn't there is free. A lock held by
/// a daemon other than `old` that greets on `socket` is [`Lock::Taken`].
fn wait_for_lock(socket: &Path, old: i32) -> Result<Lock, CliError> {
    let path = socket.with_extension("lock");
    let free = || matches!(lock_state(&path), Ok(LockState::Free));
    let mut lock = None;
    let settled = wait(LOCK_GRACE, || {
        if free() {
            lock = Some(Lock::Free);
        } else if let Found::Daemon { pid, .. } = find(socket)
            && pid != old
        {
            lock = Some(Lock::Taken(pid));
        }
        lock.is_some()
    });
    if let (true, Some(lock)) = (settled, lock) {
        Ok(lock)
    } else {
        Err(unreachable(format!(
            "the old session daemon is gone, but {} is still locked, so no new one was started",
            path.display()
        )))
    }
}

/// Starts a daemon on `socket`, as the app does, and returns its pid once it greets.
fn start(context: &Context, socket: &Path) -> Result<i32, CliError> {
    // The daemon unlinks what is at the path before it binds: only ever a socket ([`vacancy`]).
    absent_or_socket(socket)?;
    // A daemon given a longer path can't bind it, and would only fail out of sight.
    if socket.as_os_str().len() >= SUN_PATH_LIMIT {
        return Err(unreachable(format!(
            "no daemon could be started on {}: the path is longer than a socket's can be \
             ({} bytes)",
            socket.display(),
            SUN_PATH_LIMIT - 1
        )));
    }
    if let Some(folder) = socket.parent()
        && !folder.as_os_str().is_empty()
        && !folder.exists()
    {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(folder)
            .map_err(|error| {
                unreachable(format!(
                    "no daemon could be started on {}: its folder can't be made: {error}",
                    socket.display()
                ))
            })?;
    }
    let binary = std::env::current_exe().map_err(|error| {
        unreachable(format!(
            "no daemon could be started: this binary can't be found: {error}"
        ))
    })?;
    // From a terminal, only what a login has, as `new` starts one (#693): that terminal's own
    // variables must not become every later session's. The app's environment otherwise, as the
    // app starts its daemon with its own.
    let in_a_pane = context
        .env(PANE_VARIABLE)
        .is_some_and(|pane| !pane.is_empty());
    let environment =
        in_a_pane.then(|| super::terminal_api::daemon_environment(std::env::vars_os()));
    crate::daemon::serve::spawn_daemon_with(&binary, socket, environment.as_deref()).map_err(
        |error| {
            unreachable(format!(
                "no daemon could be started on {}: {error}",
                socket.display()
            ))
        },
    )?;
    let mut pid = None;
    wait(START_TIMEOUT, || {
        if let Found::Daemon { pid: found, .. } = find(socket) {
            pid = Some(found);
        }
        pid.is_some()
    });
    pid.ok_or_else(|| {
        unreachable(format!(
            "the daemon started on {} did not answer within {}s",
            socket.display(),
            START_TIMEOUT.as_secs()
        ))
    })
}

/// Polls `condition` until it holds, for up to `timeout`; whether it did.
fn wait(timeout: Duration, mut condition: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        if condition() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(POLL);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_refusal_maps_to_its_reason() {
        let other = |error: HandOffError| refusal(&error.to_string());
        assert_eq!(
            other(HandOffError::RepositoryBusy),
            Refusal::Other(Reason::RepositoryBusy)
        );
        assert_eq!(
            other(HandOffError::FilesystemStuck),
            Refusal::Other(Reason::FilesystemStuck)
        );
        assert_eq!(
            other(HandOffError::SessionsBusy),
            Refusal::Other(Reason::SessionsBusy)
        );
        assert_eq!(
            other(HandOffError::SessionEnding),
            Refusal::Other(Reason::SessionsBusy)
        );
        assert_eq!(
            other(HandOffError::InProgress),
            Refusal::Other(Reason::HandOffInProgress)
        );
        assert_eq!(
            other(HandOffError::Older {
                binary: "/x/workroom".into(),
                theirs: 3,
                ours: 4,
            }),
            Refusal::Older
        );
        assert_eq!(
            other(HandOffError::NoTerminalState),
            Refusal::Other(Reason::Failed)
        );
        assert_eq!(refusal("something newer"), Refusal::Other(Reason::Failed));
    }

    #[test]
    fn only_refusals_that_can_pass_are_retried() {
        for reason in [
            Reason::RepositoryBusy,
            Reason::FilesystemStuck,
            Reason::SessionsBusy,
            Reason::HandOffInProgress,
        ] {
            assert!(reason.passes(), "{reason:?}");
        }
        for reason in [
            Reason::PredatesHandOff,
            Reason::Unresponsive,
            Reason::Failed,
        ] {
            assert!(!reason.passes(), "{reason:?}");
        }
    }

    #[test]
    fn each_outcome_is_the_contracts_json() {
        let encode = |restarted: &Restarted| super::super::envelope::encode(restarted, false);
        assert_eq!(
            encode(&Restarted::Started { pid: 7 }),
            r#"{"outcome":"started","pid":7}"#
        );
        assert_eq!(
            encode(&Restarted::KeptSessions { pid: 7 }),
            r#"{"outcome":"kept_sessions","pid":7}"#
        );
        assert_eq!(
            encode(&Restarted::EndedSessions {
                pid: 8,
                previous_pid: 7
            }),
            r#"{"outcome":"ended_sessions","pid":8,"previous_pid":7}"#
        );
    }

    #[test]
    fn sessions_would_end_carries_its_reason_detail_and_pid() {
        let error = sessions_would_end(
            42,
            &Kept {
                reason: Reason::RepositoryBusy,
                detail: "busy".into(),
            },
            true,
        );
        assert_eq!(error.kind, Kind::SessionsWouldEnd);
        assert_eq!(error.kind.exit_code(), 3);
        assert!(
            error.message.contains("--end-sessions"),
            "{}",
            error.message
        );
        assert_eq!(
            error.details.as_deref(),
            Some(&json!({"reason": "repository_busy", "detail": "busy", "pid": 42}))
        );
        let envelope = super::super::envelope::failure(Some(COMMAND), &error);
        assert!(
            envelope.contains(r#""details":{"detail":"busy","pid":42,"reason":"repository_busy"}"#),
            "{envelope}"
        );
    }

    /// Off a Mac `--end-sessions` can't end the daemon, so the error sends the person to the app
    /// instead, with the same kind and details.
    #[test]
    fn sessions_would_end_off_a_mac_sends_to_the_app() {
        let kept = Kept {
            reason: Reason::Unresponsive,
            detail: "silent".into(),
        };
        let error = sessions_would_end(42, &kept, false);
        assert_eq!(error.kind, Kind::SessionsWouldEnd);
        assert!(
            error.message.contains("restart it from the Workroom app"),
            "{}",
            error.message
        );
        assert!(
            !error.message.contains("Pass --end-sessions"),
            "{}",
            error.message
        );
        assert_eq!(
            error.details.as_deref(),
            Some(&json!({"reason": "unresponsive", "detail": "silent", "pid": 42}))
        );
    }

    #[test]
    fn every_reason_has_its_contract_code() {
        let codes: Vec<&str> = [
            Reason::RepositoryBusy,
            Reason::FilesystemStuck,
            Reason::SessionsBusy,
            Reason::HandOffInProgress,
            Reason::PredatesHandOff,
            Reason::Unresponsive,
            Reason::Failed,
        ]
        .iter()
        .map(|reason| reason.code())
        .collect();
        assert_eq!(
            codes,
            [
                "repository_busy",
                "filesystem_stuck",
                "sessions_busy",
                "hand_off_in_progress",
                "predates_hand_off",
                "unresponsive",
                "failed"
            ]
        );
    }
}
