//! `workroom daemon restart`: a daemon on a throwaway socket started, handed off in place with its
//! sessions kept, or, when it refuses, ended with them and replaced.
//!
//! Every daemon here is one a run of the command started on this test's own socket, so it is no
//! child of this test: once the command exits the daemon belongs to init, which reaps it, as a
//! real daemon's parent does. A daemon that was this test's child would linger as a zombie once
//! signalled. Each one the test learns of is ended when the test ends ([`Ends`]).

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::Duration;

#[allow(dead_code)] // not every helper is used here
mod common;
use common::*;

/// Runs `workroom daemon restart --json --socket <socket>` with `flags` and `env`, in an
/// environment that names no pane or daemon, so nothing reaches a daemon but the test's.
fn restart(socket: &Path, flags: &[&str], env: &[(&str, &str)]) -> Output {
    restart_with(&daemon_binary(), socket, flags, env)
}

/// [`restart`], run from `binary`.
fn restart_with(binary: &Path, socket: &Path, flags: &[&str], env: &[(&str, &str)]) -> Output {
    Command::new(binary)
        .args(["daemon", "restart", "--json", "--socket"])
        .arg(socket)
        .args(flags)
        .env_remove("WORKROOM_PANE")
        .env_remove("WORKROOM_DAEMON")
        .env_remove("WORKROOMD_TEST_REFUSE_HAND_OFF")
        .env("SHELL", "/bin/sh")
        .envs(env.iter().copied())
        .output()
        .expect("run daemon restart")
}

fn envelope(output: &Output) -> serde_json::Value {
    serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
        panic!(
            "not one JSON envelope ({error}): {}\nstderr: {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        )
    })
}

fn pid_of(envelope: &serde_json::Value, key: &str) -> i32 {
    envelope[key]
        .as_i64()
        .unwrap_or_else(|| panic!("no {key}: {envelope}")) as i32
}

fn alive(pid: i32) -> bool {
    // SAFETY: `kill` takes no pointers, and signal 0 delivers nothing.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// The daemons a test started, each ended with SIGTERM when the test ends, panic or not.
#[derive(Default)]
struct Ends(Vec<i32>);

impl Ends {
    fn add(&mut self, pid: i32) {
        self.0.push(pid);
    }
}

impl Drop for Ends {
    fn drop(&mut self) {
        for pid in &self.0 {
            if alive(*pid) {
                // SAFETY: `kill` takes no pointers; each pid is a daemon this test started.
                unsafe { libc::kill(*pid, libc::SIGTERM) };
            }
        }
    }
}

/// A session on `socket`, detached, and its shell's pid.
fn detached_session(socket: &Path, session: &str) -> i32 {
    detached_session_running(socket, session, "")
}

/// [`detached_session`], its shell first running `prelude`, a shell command line ending in `;` or
/// `&`.
fn detached_session_running(socket: &Path, session: &str, prelude: &str) -> i32 {
    use std::io::Write;
    let mut client = attach(socket, session);
    std::thread::sleep(Duration::from_millis(400));
    let stdin = client.stdin.as_mut().expect("stdin");
    stdin
        .write_all(format!("{prelude} echo \"PID=$$=\"\n").as_bytes())
        .expect("write");
    stdin.flush().expect("flush");
    let mut reader = ClientReader::new(&mut client);
    let seen = reader
        .read_until("=\r\n", Duration::from_secs(10))
        .to_string();
    let pid = seen
        .rsplit("PID=")
        .next()
        .and_then(|rest| rest.split('=').next())
        .and_then(|pid| pid.trim().parse::<i32>().ok())
        .unwrap_or_else(|| panic!("no pid in {seen:?}"));
    reader.drain(Duration::from_millis(200));
    client.kill().expect("kill client");
    client.wait().expect("reap client");
    assert!(
        wait_for(Duration::from_secs(5), || list_sessions(socket)
            .contains("detached")),
        "the session never detached"
    );
    pid
}

/// With nothing listening on the socket, it starts a daemon there and says its pid; a second run
/// then finds it and keeps its (no) sessions with a hand-off in place.
#[test]
fn with_no_daemon_it_starts_one() {
    let workspace = Workspace::new("restart-start");
    let socket = workspace.socket();
    let mut ends = Ends::default();

    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let started = envelope(&output);
    let pid = pid_of(&started, "pid");
    ends.add(pid);
    assert_eq!(started["ok"], true);
    assert_eq!(started["command"], "daemon restart");
    assert_eq!(started["outcome"], "started", "{started}");
    assert!(alive(pid));
    assert!(wait_listening(&socket, Duration::from_secs(1)));

    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let kept = envelope(&output);
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(
        pid_of(&kept, "pid"),
        pid,
        "the peer credential named another pid"
    );
}

/// A daemon with a session is handed off in place: the same pid, the same shell, still listed.
#[test]
fn a_live_daemon_keeps_its_sessions() {
    let workspace = Workspace::new("restart-keep");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let output = restart(&socket, &[], &[]);
    let pid = pid_of(&envelope(&output), "pid");
    ends.add(pid);
    let session = "5b5b5b5b-0000-4000-8000-000000000001";
    let shell = detached_session(&socket, session);

    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let kept = envelope(&output);
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(pid_of(&kept, "pid"), pid);
    assert!(alive(pid), "the daemon's pid must survive");
    assert!(alive(shell), "the shell did not survive the restart");
    assert!(list_sessions(&socket).contains(session));
}

/// The file process `pid` runs, as the kernel has it.
fn executable(pid: i32) -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: `buffer` is writable for the length passed.
        let length =
            unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
        assert!(length > 0, "no path for pid {pid}");
        buffer.truncate(length as usize);
        PathBuf::from(String::from_utf8(buffer).expect("UTF-8 path"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::fs::read_link(format!("/proc/{pid}/exe")).expect("read /proc/<pid>/exe")
    }
}

/// A copy of the binary at `<dir>/copy/workroom`, the name a daemon runs as.
fn copied_binary(dir: &Path) -> PathBuf {
    let folder = dir.join("copy");
    std::fs::create_dir(&folder).expect("make the copy's folder");
    let copy = folder.join("workroom");
    std::fs::copy(daemon_binary(), &copy).expect("copy the binary");
    copy
}

fn canonical(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

/// A restart run from another install keeps the daemon on the program it runs: a separately
/// installed CLI must not swap the app's daemon onto its own build.
#[test]
fn a_restart_keeps_the_daemons_own_program() {
    let workspace = Workspace::new("restart-own");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let theirs = copied_binary(&workspace);
    let pid = pid_of(&envelope(&restart_with(&theirs, &socket, &[], &[])), "pid");
    ends.add(pid);
    assert_eq!(canonical(&executable(pid)), canonical(&theirs));

    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let kept = envelope(&output);
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(pid_of(&kept, "pid"), pid);
    assert_eq!(
        canonical(&executable(pid)),
        canonical(&theirs),
        "the daemon was handed to the restarting binary, not its own"
    );
}

/// A daemon whose program file is gone is handed to the restarting binary instead.
#[test]
fn a_daemon_whose_program_is_gone_takes_the_restarting_binary() {
    let workspace = Workspace::new("restart-gone");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let theirs = copied_binary(&workspace);
    let pid = pid_of(&envelope(&restart_with(&theirs, &socket, &[], &[])), "pid");
    ends.add(pid);
    std::fs::remove_file(&theirs).expect("remove the daemon's program");

    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let kept = envelope(&output);
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(pid_of(&kept, "pid"), pid);
    assert_eq!(canonical(&executable(pid)), canonical(&daemon_binary()));
}

/// A daemon that refuses every hand-off can't keep its sessions: without `--end-sessions` nothing
/// changes and the refusal is `SessionsWouldEnd` (3) with its reason; with it, the daemon and its
/// shell are ended and a new daemon answers on the socket.
#[test]
fn a_daemon_that_refuses_is_ended_only_when_asked() {
    let workspace = Workspace::new("restart-end");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    // The daemon reads the refusal from its environment, which the run that starts it passes on.
    let refusing = [("WORKROOMD_TEST_REFUSE_HAND_OFF", "1")];
    let output = restart(&socket, &[], &refusing);
    let old = pid_of(&envelope(&output), "pid");
    ends.add(old);
    let session = "5b5b5b5b-0000-4000-8000-000000000002";
    let shell = detached_session(&socket, session);

    let output = restart(&socket, &[], &[]);
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    let refused = envelope(&output);
    assert_eq!(refused["ok"], false);
    assert_eq!(refused["command"], "daemon restart");
    assert_eq!(refused["error"]["kind"], "SessionsWouldEnd", "{refused}");
    let details = &refused["error"]["details"];
    assert_eq!(details["reason"], "repository_busy", "{refused}");
    assert_eq!(pid_of(details, "pid"), old);
    assert!(
        details["detail"]
            .as_str()
            .is_some_and(|detail| detail.contains("repository command")),
        "{refused}"
    );
    assert!(
        refused["error"]["message"]
            .as_str()
            .is_some_and(|message| message.contains("--end-sessions")),
        "{refused}"
    );
    assert!(
        alive(old) && alive(shell),
        "a refused restart changed something"
    );
    assert!(list_sessions(&socket).contains(session));

    let output = restart(&socket, &["--end-sessions"], &[]);
    if !cfg!(target_os = "macos") {
        // A remote host's daemon is never ended from here: the app restarts it by reconnecting.
        assert_eq!(output.status.code(), Some(3), "{output:?}");
        let refused = envelope(&output);
        assert_eq!(refused["error"]["kind"], "SessionsWouldEnd", "{refused}");
        assert!(
            refused["error"]["message"]
                .as_str()
                .is_some_and(|message| message.contains("restart it from the Workroom app")),
            "{refused}"
        );
        assert!(
            alive(old) && alive(shell),
            "a refused restart changed something"
        );
        assert!(list_sessions(&socket).contains(session));
        return;
    }
    assert!(output.status.success(), "{output:?}");
    let ended = envelope(&output);
    assert_eq!(ended["outcome"], "ended_sessions", "{ended}");
    let new = pid_of(&ended, "pid");
    ends.add(new);
    assert_eq!(pid_of(&ended, "previous_pid"), old);
    assert_ne!(new, old);
    assert!(!alive(old), "the old daemon is still running");
    assert!(
        wait_for(Duration::from_secs(5), || !alive(shell)),
        "the old daemon's shell is still running"
    );
    assert!(alive(new));
    assert!(!list_sessions(&socket).contains(session));
    // The app opens each pane again under its own id: an id that ended with its daemon is no id a
    // client asked to kill, so the new daemon's refusals (`workroomd.refused`) don't hold it back.
    let _again = attach(&socket, session);
    assert!(
        wait_for(Duration::from_secs(10), || list_sessions(&socket)
            .contains(session)),
        "the session could not be made again under its id"
    );

    // The new daemon takes hand-offs, so `--end-sessions` keeps its sessions: it only allows
    // ending them.
    let output = restart(&socket, &["--end-sessions"], &[]);
    assert!(output.status.success(), "{output:?}");
    let kept = envelope(&output);
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(pid_of(&kept, "pid"), new);
}

/// The app starts a daemon the moment the old one is gone: its connection or a pane's relay
/// reconnects, and single-instance lets that one take the lock. `--end-sessions` must take that
/// daemon as the new one rather than wait for the lock to come free, which it never does.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "--end-sessions ends a daemon only on a Mac"
)]
fn ending_sessions_takes_a_daemon_something_else_started_first() {
    let workspace = Workspace::new("restart-race");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let refusing = [("WORKROOMD_TEST_REFUSE_HAND_OFF", "1")];
    let old = pid_of(&envelope(&restart(&socket, &[], &refusing)), "pid");
    ends.add(old);
    // Something its session left that ignores SIGHUP, as a dev server can: the restart gives it
    // its grace before it starts a daemon, which is the window the app's own start lands in.
    let _shell = detached_session_running(
        &socket,
        "5b5b5b5b-0000-4000-8000-000000000005",
        "trap '' HUP; sleep 30 &",
    );

    // As the app does: start one as soon as nothing answers.
    let racer = {
        let socket = socket.clone();
        std::thread::spawn(move || {
            assert!(
                wait_for(Duration::from_secs(10), || !alive(old)),
                "the old daemon was never ended"
            );
            envelope(&restart(&socket, &[], &[]))
        })
    };
    let output = restart(&socket, &["--end-sessions"], &[]);
    let raced = racer.join().expect("the racer");
    assert!(output.status.success(), "{output:?}");
    let ended = envelope(&output);
    assert_eq!(ended["outcome"], "ended_sessions", "{ended}");
    let new = pid_of(&ended, "pid");
    ends.add(new);
    ends.add(pid_of(&raced, "pid"));
    assert_eq!(pid_of(&ended, "previous_pid"), old);
    assert_eq!(
        pid_of(&raced, "pid"),
        new,
        "both runs must name the one daemon that answers: {raced}"
    );
    assert!(alive(new) && !alive(old));
}

/// Run from one of the daemon's own terminals, as a person does when the daemon is stuck, the
/// command outlives the hang-up that ending its own terminal sends it, and starts the new daemon.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "--end-sessions ends a daemon only on a Mac"
)]
fn ending_sessions_from_one_of_its_terminals_still_starts_a_new_daemon() {
    use std::io::Write;
    let workspace = Workspace::new("restart-self");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let refusing = [("WORKROOMD_TEST_REFUSE_HAND_OFF", "1")];
    let output = restart(&socket, &[], &refusing);
    let old = pid_of(&envelope(&output), "pid");
    ends.add(old);
    let session = "5b5b5b5b-0000-4000-8000-000000000004";
    let shell = detached_session(&socket, session);

    let out = workspace.dir.join("out.json");
    let mut client = attach(&socket, session);
    std::thread::sleep(Duration::from_millis(300));
    let line = format!(
        "'{}' daemon restart --end-sessions --json --socket '{}' > '{}' 2>&1\n",
        daemon_binary().display(),
        socket.display(),
        out.display()
    );
    let stdin = client.stdin.as_mut().expect("stdin");
    stdin.write_all(line.as_bytes()).expect("write");
    stdin.flush().expect("flush");
    let mut ended = serde_json::Value::Null;
    assert!(
        wait_for(Duration::from_secs(30), || {
            ended = std::fs::read(&out)
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or(serde_json::Value::Null);
            !ended.is_null()
        }),
        "the command never finished: {:?}",
        std::fs::read_to_string(&out)
    );
    assert_eq!(ended["outcome"], "ended_sessions", "{ended}");
    let new = pid_of(&ended, "pid");
    ends.add(new);
    assert_eq!(pid_of(&ended, "previous_pid"), old);
    assert!(!alive(old) && alive(new), "{ended}");
    assert!(
        wait_for(Duration::from_secs(5), || !alive(shell)),
        "the terminal's shell is still running"
    );
    assert!(wait_listening(&socket, Duration::from_secs(1)));
}

/// A run session's server that left its supervisor's process group outlives a daemon killed by a
/// signal, which skips the daemon's own sweep (`sweep_run_session`); `--end-sessions` ends it as
/// that sweep would.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "--end-sessions ends a daemon only on a Mac"
)]
fn ending_sessions_ends_what_they_left_running() {
    let workspace = Workspace::new("restart-left");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let refusing = [("WORKROOMD_TEST_REFUSE_HAND_OFF", "1")];
    let output = restart(&socket, &[], &refusing);
    let old = pid_of(&envelope(&output), "pid");
    ends.add(old);
    let session = "5b5b5b5b-0000-4000-8000-000000000003";
    // A `bin/dev`-style launcher that forks its server into a process group of its own and exits,
    // as `run_session.rs`'s sweep tests start one: the server ignores INT, HUP and TERM, is no
    // process's descendant once the launcher has gone, and stays only a member of the run's
    // session, which the pty's hang-up never reaches.
    let mut client = attach_with_env(
        &socket,
        session,
        &[],
        &[
            ("WORKROOM_SESSION_RUN", "1"),
            (
                "WORKROOM_SESSION_COMMAND",
                "set -m; (trap '' INT HUP TERM; exec sleep 300) & echo leaf=$!",
            ),
        ],
    );
    let mut reader = ClientReader::new(&mut client);
    let seen = reader
        .read_until("leaf=", Duration::from_secs(10))
        .to_string();
    reader.drain(Duration::from_millis(300));
    let left: i32 = reader
        .read_until("\n", Duration::ZERO)
        .split("leaf=")
        .nth(1)
        .and_then(|rest| rest.split_whitespace().next())
        .and_then(|pid| pid.parse().ok())
        .unwrap_or_else(|| panic!("no leaf pid in {seen:?}"));
    assert!(alive(left));

    let output = restart(&socket, &["--end-sessions"], &[]);
    assert!(output.status.success(), "{output:?}");
    let ended = envelope(&output);
    assert_eq!(ended["outcome"], "ended_sessions", "{ended}");
    ends.add(pid_of(&ended, "pid"));
    let gone = wait_for(Duration::from_secs(5), || !alive(left));
    if !gone {
        // SAFETY: `kill` takes no pointers; `left` is the process this test started.
        unsafe { libc::kill(left, libc::SIGKILL) };
    }
    assert!(gone, "what the session left running outlived the restart");
}

/// What is at `path`, by `lstat`: its inode, and what a file or a link holds.
fn entry_at(path: &Path) -> (u64, Vec<u8>) {
    use std::os::unix::fs::MetadataExt;
    let entry = std::fs::symlink_metadata(path)
        .unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    let held = if entry.file_type().is_symlink() {
        std::fs::read_link(path)
            .expect("read link")
            .into_os_string()
            .into_encoded_bytes()
    } else if entry.is_file() {
        std::fs::read(path).expect("read file")
    } else {
        Vec::new()
    };
    (entry.ino(), held)
}

/// A `--socket` that names something other than a socket nothing answers on (a person's file, a
/// FIFO, a symlink, a dangling one, a folder) is refused, `DaemonUnreachable` naming it, and left
/// as it was: no daemon starts there, which would unlink it, and no lock is made beside it.
#[test]
fn a_socket_path_that_is_no_socket_is_left_alone() {
    let workspace = Workspace::new("restart-nonsock");
    let file = workspace.dir.join("notes.sock");
    std::fs::write(&file, "keep").expect("file");
    let fifo = workspace.dir.join("pipe.sock");
    let name = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    // SAFETY: `name` is a NUL-terminated path that lives across the call.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0, "mkfifo");
    let target = workspace.dir.join("target");
    std::fs::write(&target, "kept").expect("target");
    let link = workspace.dir.join("link.sock");
    std::os::unix::fs::symlink(&target, &link).expect("link");
    let dangling = workspace.dir.join("dangling.sock");
    std::os::unix::fs::symlink(workspace.dir.join("nowhere"), &dangling).expect("dangling");
    let folder = workspace.dir.join("folder.sock");
    std::fs::create_dir(&folder).expect("folder");

    for path in [&file, &fifo, &link, &dangling, &folder] {
        let before = entry_at(path);
        for flags in [&[][..], &["--end-sessions"][..]] {
            let output = restart(path, flags, &[]);
            assert_eq!(output.status.code(), Some(7), "{output:?}");
            let refused = envelope(&output);
            assert_eq!(refused["error"]["kind"], "DaemonUnreachable", "{refused}");
            assert!(
                refused["error"]["message"]
                    .as_str()
                    .is_some_and(|message| message.contains(path.to_str().unwrap())),
                "{refused}"
            );
            assert_eq!(entry_at(path), before, "{} was changed", path.display());
            assert!(
                std::fs::symlink_metadata(path.with_extension("lock")).is_err(),
                "a lock was made beside {}",
                path.display()
            );
        }
    }
    assert_eq!(std::fs::read(&target).expect("target"), b"kept");
}

/// A held lock beside a socket nothing can connect to is a daemon too stuck to accept, or one
/// that is just starting: no second daemon is started. When no process can be told to be it,
/// nothing is ended either, `--end-sessions` or not. Once the lock is free, a daemon starts.
#[test]
fn a_held_lock_with_no_daemon_to_name_is_left_alone() {
    use std::os::unix::io::AsRawFd;
    let workspace = Workspace::new("restart-held");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    // A socket file nothing listens on, and its lock held by this test, which serves nothing.
    drop(std::os::unix::net::UnixListener::bind(&socket).expect("bind"));
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(socket.with_extension("lock"))
        .expect("lock file");
    // SAFETY: the descriptor belongs to `lock`, open for the call; flock takes integers.
    let locked = unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    assert_eq!(locked, 0, "take the lock");
    let before = entry_at(&socket);

    for flags in [&[][..], &["--end-sessions"][..]] {
        let output = restart(&socket, flags, &[]);
        assert_eq!(output.status.code(), Some(7), "{output:?}");
        let refused = envelope(&output);
        assert_eq!(refused["error"]["kind"], "DaemonUnreachable", "{refused}");
        assert!(
            refused["error"]["message"]
                .as_str()
                .is_some_and(|message| message.contains("is held")),
            "{refused}"
        );
        assert_eq!(entry_at(&socket), before, "the socket was replaced");
    }

    drop(lock);
    let output = restart(&socket, &[], &[]);
    assert!(output.status.success(), "{output:?}");
    let started = envelope(&output);
    ends.add(pid_of(&started, "pid"));
    assert_eq!(started["outcome"], "started", "{started}");
}

/// A daemon nothing can connect to (its socket gone here; a full listen backlog does the same)
/// still holds its lock: it is the one process serving the socket, so it is named, as a daemon
/// that can't keep its sessions, and ended only with `--end-sessions`, on a Mac.
#[test]
fn a_daemon_nothing_can_connect_to_is_ended_only_when_asked() {
    let workspace = Workspace::new("restart-stuck");
    let socket = workspace.socket();
    let mut ends = Ends::default();
    let old = pid_of(&envelope(&restart(&socket, &[], &[])), "pid");
    ends.add(old);
    std::fs::remove_file(&socket).expect("remove the daemon's socket");

    let output = restart(&socket, &[], &[]);
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    let refused = envelope(&output);
    assert_eq!(refused["error"]["kind"], "SessionsWouldEnd", "{refused}");
    let details = &refused["error"]["details"];
    assert_eq!(details["reason"], "unresponsive", "{refused}");
    assert_eq!(pid_of(details, "pid"), old);
    assert!(alive(old), "a refused restart ended the daemon");

    let output = restart(&socket, &["--end-sessions"], &[]);
    if !cfg!(target_os = "macos") {
        assert_eq!(output.status.code(), Some(3), "{output:?}");
        assert!(alive(old), "a remote host's daemon was ended");
        return;
    }
    assert!(output.status.success(), "{output:?}");
    let ended = envelope(&output);
    assert_eq!(ended["outcome"], "ended_sessions", "{ended}");
    let new = pid_of(&ended, "pid");
    ends.add(new);
    assert_eq!(pid_of(&ended, "previous_pid"), old);
    assert!(!alive(old) && alive(new), "{ended}");
    assert!(wait_listening(&socket, Duration::from_secs(1)));
}
