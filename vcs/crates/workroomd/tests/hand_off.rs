//! Hand-off (#230): a running daemon replaces its own program and keeps every session.
//!
//! Real processes over a real socket, like `attach_survives_detach.rs`, because what these check
//! only exists across `execve`: the same pid still parenting the same shells, a socket that was
//! never unbound, and what dies with a program that fails after the exec.

use std::io::{Read, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};
use wr_protocol::envelope::{Envelope, Hello, Service};
use wr_protocol::frame::{Frame, FrameKind};

#[allow(dead_code)] // not every helper is used here
mod common;
use common::*;

fn type_line(client: &mut Child, line: &str) {
    let stdin = client.stdin.as_mut().expect("stdin");
    stdin.write_all(line.as_bytes()).expect("write");
    stdin.write_all(b"\n").expect("write");
    stdin.flush().expect("flush");
}

fn hand_off(socket: &Path, binary: &Path, force: bool) -> Output {
    let mut command = Command::new(daemon_binary());
    command
        .args(["hand-off", "--socket"])
        .arg(socket)
        .arg("--binary")
        .arg(binary);
    if force {
        command.arg("--force");
    }
    command.output().expect("hand-off")
}

fn alive(pid: i32) -> bool {
    // SAFETY: `kill` takes no pointers, and signal 0 delivers nothing.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// A raw client connection, greeted: the daemon has accepted it and is waiting for requests.
fn greeted(socket: &Path) -> UnixStream {
    let mut stream = UnixStream::connect(socket).expect("connect");
    let hello = Hello {
        protocol_version: 6,
        build: "test".into(),
    };
    stream.write_all(&hello.encode()).expect("greet");
    // The daemon's greeting, read so the connection is still open when it reaches a request.
    let mut greeting = [0u8; 64];
    let _ = stream.read(&mut greeting).expect("greeting");
    stream
}

/// Asks, unforced, for a hand-off to `binary` on an already greeted connection.
fn ask_to_hand_off(stream: &mut UnixStream, binary: &Path) {
    let mut payload = vec![0u8];
    payload.extend_from_slice(std::os::unix::ffi::OsStrExt::as_bytes(binary.as_os_str()));
    let request = Frame::new(FrameKind::HandOff, payload);
    stream
        .write_all(&Envelope::new(Service::Control, 0, request.encode()).encode())
        .expect("request");
}

/// A fake daemon's side of an attach up to the answer: greets, then reads the client's greeting
/// and its whole attach request. The request carries the environment and can be larger than the
/// socket's buffer, so it is read until the client goes quiet: stop early and the client's write
/// blocks until this side closes.
fn greet_an_attach(stream: &mut UnixStream) {
    let hello = Hello {
        protocol_version: 6,
        build: "fake".into(),
    };
    stream.write_all(&hello.encode()).expect("greet");
    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
    let mut request = [0u8; 4096];
    while matches!(stream.read(&mut request), Ok(n) if n > 0) {}
}

/// A fake daemon's answer to an attach it greeted: attached, then `frames`.
fn answer_an_attach(stream: &mut UnixStream, frames: &[Frame]) {
    let attached = Envelope::new(
        Service::Control,
        1,
        Frame::control(FrameKind::Attached).encode(),
    );
    stream.write_all(&attached.encode()).expect("answer");
    for frame in frames {
        let envelope = Envelope::new(Service::Terminal, 1, frame.encode());
        stream.write_all(&envelope.encode()).expect("answer");
    }
}

/// Takes the next attach on a fake daemon's `listener`, attaches it and drops its connection, so
/// that the pane attaches again.
fn attach_then_drop(listener: &UnixListener) {
    let (mut stream, _) = listener.accept().expect("the first attach");
    greet_an_attach(&mut stream);
    answer_an_attach(&mut stream, &[]);
}

/// What an attach that ends by itself says on stderr.
fn said_at_the_end(client: &mut Child) -> String {
    assert!(
        wait_for(Duration::from_secs(20), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the attach never ended"
    );
    let mut said = String::new();
    let mut stderr = client.stderr.take().expect("stderr");
    stderr.read_to_string(&mut said).expect("read stderr");
    said
}

/// Starts a session, prints a marker in it, and returns the shell's pid with the client detached.
fn detached_session(socket: &Path, session: &str, marker: &str) -> i32 {
    let mut client = attach(socket, session);
    std::thread::sleep(Duration::from_millis(400));
    // Split so the pty's echo of the command line never matches: only the output does.
    type_line(
        &mut client,
        &format!(
            "echo \"{}\"\"{}\"; echo \"PID=$$=\"",
            &marker[..3],
            &marker[3..]
        ),
    );
    let mut reader = ClientReader::new(&mut client);
    let seen = reader.read_until("=\r\n", Duration::from_secs(10));
    assert!(
        seen.contains(marker),
        "the shell never answered; got {seen:?}"
    );
    // The last one: the pty's echo of the command line comes first and holds `$$`, not a pid.
    let pid = seen
        .rsplit("PID=")
        .next()
        .and_then(|rest| rest.split('=').next())
        .and_then(|pid| pid.trim().parse::<i32>().ok())
        .unwrap_or_else(|| panic!("no pid in {seen:?}"));
    // Let the shell finish echoing, so none of it reaches the next client as live output.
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

/// Everything the acceptance criteria ask of a successful hand-off, on one session: the same
/// daemon pid, the same shell and its pid, a socket never unbound, a reattaching client repainted,
/// and the shell's exit code still reaching the client, which only the shell's parent can know.
#[test]
fn a_hand_off_keeps_every_shell_its_pid_and_its_exit_code() {
    let workspace = Workspace::new("keeps");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000001";
    let shell = detached_session(&socket, session, "BEFORE-HANDOFF");
    let socket_inode = std::fs::metadata(&socket).expect("socket").ino();

    let output = hand_off(&socket, &daemon_binary(), true);
    assert!(
        output.status.success(),
        "hand-off failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "handed off");

    assert!(
        daemon.try_wait().expect("wait").is_none(),
        "the daemon's pid must survive the hand-off"
    );
    // `bind` makes a new inode, so an unchanged one is a socket that was never unbound.
    assert_eq!(
        std::fs::metadata(&socket).expect("socket").ino(),
        socket_inode
    );
    assert!(alive(shell), "the shell did not survive the hand-off");
    assert!(list_sessions(&socket).contains(session));

    let mut client = attach(&socket, session);
    let mut reader = ClientReader::new(&mut client);
    if has_terminal_state() {
        let seen = reader.read_until("BEFORE-HANDOFF", Duration::from_secs(10));
        assert!(
            seen.contains("BEFORE-HANDOFF"),
            "the new program did not repaint the screen the old one had; got {seen:?}"
        );
    }
    std::thread::sleep(Duration::from_millis(200));
    type_line(&mut client, "echo \"SAME=\"\"$$=\"");
    let seen = reader.read_until(&format!("SAME={shell}="), Duration::from_secs(10));
    assert!(
        seen.contains(&format!("SAME={shell}=")),
        "a different shell answered after the hand-off; got {seen:?}"
    );

    type_line(&mut client, "exit 7");
    assert!(
        wait_for(Duration::from_secs(10), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the client did not exit after its shell did"
    );
    assert_eq!(
        client.try_wait().expect("wait").expect("status").code(),
        Some(7),
        "the shell's exit code did not reach the client through the new program"
    );
}

/// The update from v2.1.0 (#525): a daemon serving `agent.sock` becomes a binary with another
/// file name and keeps its pid, its sessions and its socket, which keeps the old name. Nothing in
/// the hand-off may depend on the binary's name or the socket's.
#[test]
fn a_hand_off_to_a_renamed_binary_keeps_the_old_socket_and_every_shell() {
    let workspace = Workspace::new("renamed");
    let socket = workspace.dir.join("agent.sock");
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-0000000000aa";
    let shell = detached_session(&socket, session, "BEFORE-RENAME");
    let socket_inode = std::fs::metadata(&socket).expect("socket").ino();
    let renamed = workspace.dir.join("renamed-daemon");
    std::fs::copy(daemon_binary(), &renamed).expect("copy");

    let output = hand_off(&socket, &renamed, true);
    assert!(
        output.status.success(),
        "hand-off failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "handed off");
    assert!(
        daemon.try_wait().expect("wait").is_none(),
        "the pid changed"
    );
    let running = Command::new("ps")
        .args(["-o", "comm=", "-p", &daemon.id().to_string()])
        .output()
        .expect("ps");
    assert!(
        String::from_utf8_lossy(&running.stdout).contains("renamed-daemon"),
        "the daemon is not running the renamed binary: {}",
        String::from_utf8_lossy(&running.stdout)
    );
    assert_eq!(
        std::fs::metadata(&socket).expect("socket").ino(),
        socket_inode,
        "the old socket was unbound"
    );
    assert!(alive(shell), "the shell did not survive the hand-off");
    assert!(list_sessions(&socket).contains(session));
}

/// The app asks on every launch, so asking a daemon to become the binary it already is must
/// change nothing.
#[test]
fn the_binary_already_running_is_not_handed_to() {
    let workspace = Workspace::new("current");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let socket_inode = std::fs::metadata(&socket).expect("socket").ino();

    let output = hand_off(&socket, &daemon_binary(), false);
    assert!(output.status.success());
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "current");
    assert_eq!(
        std::fs::metadata(&socket).expect("socket").ino(),
        socket_inode
    );
}

/// An update to the CLI's commands alone (#680): another file, the same daemon build. The daemon
/// says `current` without running it, and nothing about it or its sessions changes.
#[test]
fn a_binary_whose_cli_commands_alone_changed_is_not_handed_to() {
    let workspace = Workspace::new("cli-only");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000020";
    let shell = detached_session(&socket, session, "CLI-ONLY");
    let socket_inode = std::fs::metadata(&socket).expect("socket").ino();
    let cli_only = daemon_script(
        &workspace.dir.join("cli-only-daemon"),
        Some(&stated_daemon_build()),
    );

    let output = hand_off(&socket, &cli_only, false);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "current");
    assert_eq!(daemon_script_runs(&cli_only), "", "the daemon ran it");
    assert!(daemon.try_wait().expect("wait").is_none());
    assert_eq!(
        std::fs::metadata(&socket).expect("socket").ino(),
        socket_inode
    );
    assert!(alive(shell));
    assert!(list_sessions(&socket).contains(session));

    // Forced, the same daemon build is handed to all the same.
    let output = hand_off(&socket, &cli_only, true);
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        "handed off",
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

/// A change to the daemon (#680), and a binary from before daemon builds were marked: both are
/// another daemon, so each is handed to, and every session is kept.
#[test]
fn a_binary_with_another_daemon_build_or_none_is_handed_to_and_keeps_every_session() {
    let workspace = Workspace::new("daemon-change");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000021";
    let shell = detached_session(&socket, session, "DAEMON-CHANGE");

    for (name, build) in [
        ("another-daemon", Some(another_daemon_build())),
        ("unmarked-daemon", None),
    ] {
        let binary = daemon_script(&workspace.dir.join(name), build.as_deref());
        let output = hand_off(&socket, &binary, false);
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            "handed off",
            "{name}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            daemon_script_runs(&binary).contains("handoff-check"),
            "{name} was not checked"
        );
        assert!(daemon.try_wait().expect("wait").is_none(), "{name}");
        assert!(alive(shell), "{name}: the shell did not survive");
        assert!(list_sessions(&socket).contains(session), "{name}");
    }
}

/// A binary that cannot start, or starts and cannot restore these sessions, is refused, and the
/// daemon that refused it carries on with its sessions untouched. `/usr/bin/false` stands in for a
/// build that predates hand-off: it exits non-zero on `handoff-check` as such a build does.
#[test]
fn a_binary_that_cannot_restore_is_refused_and_the_daemon_keeps_running() {
    let workspace = Workspace::new("refused");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000002";
    let shell = detached_session(&socket, session, "STILL-HERE");

    let missing = workspace.dir.join("no-such-daemon");
    let not_executable = workspace.dir.join("not-executable");
    std::fs::write(&not_executable, b"not a binary").expect("write");
    let refusals = [
        (missing.clone(), "cannot read"),
        (PathBuf::from("/usr/bin/false"), "cannot restore"),
        // A relative `--binary` is refused before anything is read or spawned.
        (PathBuf::from("workroomd"), "is not an absolute path"),
        // Readable (so `digest` succeeds) but not executable: the check's own spawn fails,
        // distinct from a spawned check that exits non-zero.
        (not_executable.clone(), "could not start"),
        // Not a regular file: reading it to its end would never finish.
        (PathBuf::from("/dev/zero"), "not a regular file"),
    ];
    for (binary, reason) in refusals {
        let output = hand_off(&socket, &binary, true);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(output.status.code(), Some(1), "{binary:?}: {stderr}");
        assert!(stderr.contains(reason), "{binary:?}: {stderr}");
    }

    assert!(daemon.try_wait().expect("wait").is_none());
    assert!(alive(shell));
    let mut client = attach(&socket, session);
    let mut reader = ClientReader::new(&mut client);
    std::thread::sleep(Duration::from_millis(300));
    type_line(&mut client, "echo \"SAME=\"\"$$=\"");
    let seen = reader.read_until(&format!("SAME={shell}="), Duration::from_secs(10));
    assert!(seen.contains(&format!("SAME={shell}=")), "got {seen:?}");
}

/// A check that never answers is not waited out forever: `CHECK_TIMEOUT` (3s) kills it and
/// refuses, distinct from `a_binary_that_cannot_restore_is_refused_and_the_daemon_keeps_running`
/// above, where the check exits quickly and non-zero. `exec sleep` so the check IS the timed-out
/// process (no child of its own left holding the pty/pipe once killed).
#[test]
fn a_check_that_never_finishes_is_refused_after_its_timeout() {
    let workspace = Workspace::new("checktimeout");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000008";
    let shell = detached_session(&socket, session, "STILL-CHECKING");

    let hangs = workspace.dir.join("hangs-forever");
    write_executable(
        &hangs,
        "#!/bin/sh\nif [ \"$1\" = handoff-check ]; then exec sleep 30; fi\nexit 70\n",
    );

    let started = Instant::now();
    let output = hand_off(&socket, &hangs, true);
    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("did not check the sessions within 3s"),
        "{stderr}"
    );
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "the refusal should land soon after the 3s deadline, took {:?}",
        started.elapsed()
    );

    assert!(daemon.try_wait().expect("wait").is_none());
    assert!(alive(shell));
    assert!(list_sessions(&socket).contains(session));
}

/// A check that says far more than a pipe holds (a panic's backtrace, or a hostile binary) is
/// refused on its exit status, promptly, with a bounded reason. Unbounded, it read as a timeout,
/// and repeating it whole overflowed the reply frame, which panics the connection's thread.
#[test]
fn a_check_that_floods_stderr_is_refused_with_a_bounded_reason() {
    let workspace = Workspace::new("loud");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);

    let loud = workspace.dir.join("loud-daemon");
    write_executable(
        &loud,
        "#!/bin/sh
head -c 2000000 /dev/zero | tr '\\0' x >&2
exit 1
",
    );

    let output = hand_off(&socket, &loud, true);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(1),
        "{}",
        &stderr[..stderr.len().min(200)]
    );
    assert!(
        stderr.contains("cannot restore"),
        "{}",
        &stderr[..stderr.len().min(200)]
    );
    assert!(
        stderr.len() < 8192,
        "the reason was not bounded: {} bytes",
        stderr.len()
    );
    assert!(daemon.try_wait().expect("wait").is_none());
    // The same daemon still answers, so the connection that carried the refusal did not panic.
    let again = hand_off(&socket, &daemon_binary(), false);
    assert_eq!(String::from_utf8_lossy(&again.stdout).trim(), "current");
}

/// A second hand-off asked while one is still checking a candidate binary waits for it: the daemon
/// stops accepting during a hand-off (`crate::handoff::accepting`), so the second request is taken
/// only once the first is over, here refused. `IN_PROGRESS` still guards one connection asking
/// twice.
#[test]
fn a_second_hand_off_while_one_is_checking_waits_for_it() {
    let workspace = Workspace::new("concurrent");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000007";
    let shell = detached_session(&socket, session, "ONE-AT-A-TIME");

    let slow = workspace.dir.join("slow-checker");
    write_executable(
        &slow,
        "#!/bin/sh\nif [ \"$1\" = handoff-check ]; then sleep 2; exit 1; fi\nexit 70\n",
    );

    let socket_for_first = socket.clone();
    let first = std::thread::spawn(move || hand_off(&socket_for_first, &slow, true));
    // Inside the first request's 2s check.
    std::thread::sleep(Duration::from_millis(300));

    let started = Instant::now();
    let second = hand_off(&socket, &daemon_binary(), true);
    assert!(
        started.elapsed() > Duration::from_secs(1),
        "the second request was answered while the first was still checking"
    );
    assert_eq!(
        String::from_utf8_lossy(&second.stdout).trim(),
        "handed off",
        "{}",
        String::from_utf8_lossy(&second.stderr)
    );

    let first = first.join().expect("first hand-off");
    assert_eq!(first.status.code(), Some(1), "{first:?}");
    assert!(String::from_utf8_lossy(&first.stderr).contains("cannot restore"));

    assert!(daemon.try_wait().expect("wait").is_none());
    assert!(alive(shell));
    assert!(list_sessions(&socket).contains(session));
}

/// More than one session, and a hand-off right after a hand-off: both shells survive together,
/// the adopted program is the same daemon build (so an unforced ask says `current`), and it
/// survives being handed off to itself again — exercising the `--handoff` argument-stripping
/// branch of `exec()` and `Pty::adopt` on a pty this process already adopted once.
#[test]
fn a_hand_off_carries_every_session_and_survives_a_second_one() {
    let workspace = Workspace::new("chained");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session_a = "4a4a4a4a-0000-4000-8000-000000000005";
    let session_b = "4a4a4a4a-0000-4000-8000-000000000006";
    let shell_a = detached_session(&socket, session_a, "FIRST-SESSION");
    let shell_b = detached_session(&socket, session_b, "SECOND-SESSION");

    let output = hand_off(&socket, &daemon_binary(), true);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "handed off");
    assert!(daemon.try_wait().expect("wait").is_none());

    // The adopted program is this daemon build, so asking it to become the binary it already is
    // (unforced) says `current` rather than handing off again.
    let output = hand_off(&socket, &daemon_binary(), false);
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "current");

    let output = hand_off(&socket, &daemon_binary(), true);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "handed off");
    assert!(daemon.try_wait().expect("wait").is_none());

    for (session, shell) in [(session_a, shell_a), (session_b, shell_b)] {
        assert!(alive(shell), "session {session} did not survive");
        let mut client = attach(&socket, session);
        let mut reader = ClientReader::new(&mut client);
        std::thread::sleep(Duration::from_millis(200));
        type_line(&mut client, "echo \"SAME=\"\"$$=\"");
        let seen = reader.read_until(&format!("SAME={shell}="), Duration::from_secs(10));
        assert!(
            seen.contains(&format!("SAME={shell}=")),
            "session {session}: a different shell answered after two hand-offs; got {seen:?}"
        );
    }
}

/// A daemon that predates hand-off is never sent the request, so it keeps running. A fake daemon
/// that greets as protocol 5 records everything the client sends after its own greeting.
#[test]
fn a_daemon_that_predates_hand_off_is_not_asked() {
    let workspace = Workspace::new("predates");
    let socket = workspace.socket();
    let listener = std::os::unix::net::UnixListener::bind(&socket).expect("bind");
    let recorder = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept");
        let hello = wr_protocol::envelope::Hello {
            protocol_version: 5,
            build: "workroomd old".into(),
        };
        stream.write_all(&hello.encode()).expect("greet");
        let mut received = Vec::new();
        let _ = stream.read_to_end(&mut received);
        received
    });

    let output = hand_off(&socket, &daemon_binary(), true);
    assert_eq!(output.status.code(), Some(3));
    let received = recorder.join().expect("recorder");
    let (greeting, _) = wr_protocol::envelope::Hello::decode(&received)
        .expect("a greeting")
        .expect("a whole greeting");
    let greeting_length = greeting.encode().len();
    assert_eq!(
        received.len(),
        greeting_length,
        "the client sent something after its greeting: {:?}",
        &received[greeting_length..]
    );
}

/// The residual risk, done on purpose: a binary that passes the check and then dies while it
/// restores. This records exactly what is lost.
///
/// - Every session: the dead program held every pty master, so every shell is hung up.
/// - The socket answers nothing: its path is still there, and nothing listens on it.
/// - Nothing else: the next daemon starts clean on the same path, and removes the table the dead
///   program never read (which holds the lost screens).
#[test]
fn a_binary_that_dies_while_restoring_loses_every_session() {
    let workspace = Workspace::new("crash");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000003";
    let shell = detached_session(&socket, session, "LOST-SCREEN");

    // Passes the check by handing it to the real binary, then dies as the new program.
    let dying = workspace.dir.join("dying-daemon");
    write_executable(
        &dying,
        format!(
            "#!/bin/sh\nif [ \"$1\" = handoff-check ] || [ \"$1\" = protocol ]; then exec '{}' \"$@\"; fi\nexit 70\n",
            daemon_binary().display()
        ),
    );

    let output = hand_off(&socket, &dying, false);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("did not answer"), "{stderr}");

    assert!(
        wait_for(Duration::from_secs(5), || matches!(
            daemon.try_wait(),
            Ok(Some(_))
        )),
        "the dead program's process should have exited"
    );
    assert_eq!(
        daemon.try_wait().expect("wait").expect("status").code(),
        Some(70)
    );
    assert!(
        wait_for(Duration::from_secs(5), || !alive(shell)),
        "the shell should have been hung up with its pty"
    );
    assert!(socket.exists(), "the socket's path is left behind");
    assert!(
        std::os::unix::net::UnixStream::connect(&socket).is_err(),
        "nothing should be listening on it"
    );
    let table = socket.with_extension("handoff");
    assert!(table.exists(), "the unread table is left behind");

    let _next = start_daemon(&socket);
    assert!(
        wait_for(Duration::from_secs(5), || {
            std::os::unix::net::UnixStream::connect(&socket).is_ok()
        }),
        "the next daemon should serve the same path"
    );
    assert!(
        wait_for(Duration::from_secs(5), || !table.exists()),
        "the next daemon should remove the dead program's table"
    );
    assert!(
        !list_sessions(&socket).contains(session),
        "the lost session cannot come back"
    );
}

/// A requester that stops waiting calls the hand-off off. The app gives up after a few seconds and
/// goes on to attach its panes, and an exec after that would drop every one of them.
///
/// The binary checks slowly and then dies as the new program, so if the hand-off went ahead the
/// daemon would exit.
#[test]
fn a_hand_off_nobody_is_waiting_for_is_called_off() {
    let workspace = Workspace::new("abandoned");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000004";
    let shell = detached_session(&socket, session, "KEPT-SCREEN");

    let slow = workspace.dir.join("slow-daemon");
    write_executable(
        &slow,
        format!(
            "#!/bin/sh\nif [ \"$1\" = protocol ]; then exec '{0}' \"$@\"; fi\nif [ \"$1\" = handoff-check ]; then sleep 1; exec '{0}' \"$@\"; fi\nexit 70\n",
            daemon_binary().display()
        ),
    );

    let mut stream = greeted(&socket);
    ask_to_hand_off(&mut stream, &slow);
    // Gone while the binary is still checking.
    std::thread::sleep(Duration::from_millis(300));
    drop(stream);

    std::thread::sleep(Duration::from_millis(2500));
    assert!(
        daemon.try_wait().expect("wait").is_none(),
        "the hand-off went ahead with nobody waiting for it"
    );
    assert!(alive(shell));
    assert!(list_sessions(&socket).contains(session));
    assert!(!socket.with_extension("handoff").exists());
}

/// A local pane attached when the exec lands attaches again itself, to its session in the new
/// program (#681): a launch's move the daemon refused for now and the app retried lands while
/// panes are attached, and each used to end with its shell running on. The same shell answers the
/// same client after it, and its exit code still reaches that client.
#[test]
fn a_local_pane_attached_through_a_hand_off_keeps_working() {
    let workspace = Workspace::new("attached-through");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let session = "4a4a4a4a-0000-4000-8000-000000000021";
    let mut client = attach(&socket, session);
    let mut reader = ClientReader::new(&mut client);
    std::thread::sleep(Duration::from_millis(400));
    type_line(&mut client, "echo \"PID=\"\"$$=\"");
    let seen = reader.read_until("=\r\n", Duration::from_secs(10));
    let shell = seen
        .rsplit("PID=")
        .next()
        .and_then(|rest| rest.split('=').next())
        .and_then(|pid| pid.trim().parse::<i32>().ok())
        .unwrap_or_else(|| panic!("no pid in {seen:?}"));
    reader.drain(Duration::from_millis(200));

    let output = hand_off(&socket, &daemon_binary(), true);
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        "handed off",
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        matches!(client.try_wait(), Ok(None)),
        "the pane's attach ended with the hand-off"
    );
    std::thread::sleep(Duration::from_millis(300));
    type_line(&mut client, "echo \"SAME=\"\"$$=\"");
    let seen = reader.read_until(&format!("SAME={shell}="), Duration::from_secs(10));
    assert!(
        seen.contains(&format!("SAME={shell}=")),
        "the pane did not reach its shell after the hand-off; got {seen:?}"
    );
    type_line(&mut client, "exit 7");
    assert!(
        wait_for(Duration::from_secs(10), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the client did not exit after its shell did"
    );
    assert_eq!(
        client.try_wait().expect("wait").expect("status").code(),
        Some(7)
    );
}

/// A daemon that dies with a pane attached ends the pane at once, as it always has: nothing
/// listens on the socket, so there is no program to attach again to, and none is started.
#[test]
fn a_local_pane_whose_daemon_dies_ends() {
    let workspace = Workspace::new("attached-dies");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let mut client = attach(&socket, "4a4a4a4a-0000-4000-8000-000000000022");
    let mut reader = ClientReader::new(&mut client);
    std::thread::sleep(Duration::from_millis(400));
    type_line(&mut client, "echo \"UP\"\"-NOW\"");
    assert!(
        reader
            .read_until("UP-NOW", Duration::from_secs(10))
            .contains("UP-NOW")
    );
    daemon.kill().expect("kill the daemon");
    daemon.wait().expect("reap the daemon");
    assert!(
        wait_for(Duration::from_secs(3), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the pane did not end with its daemon"
    );
    assert!(
        UnixStream::connect(&socket).is_err(),
        "the pane started a daemon of its own"
    );
}

/// A pane that connects while a hand-off is under way is not accepted by the program about to be
/// replaced: it waits in the listener's backlog and is attached by the new one.
#[test]
fn a_client_that_connects_during_a_hand_off_is_attached_by_the_new_program() {
    let workspace = Workspace::new("during");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);

    // Checks slowly, then becomes the real daemon.
    let slow = workspace.dir.join("slow-daemon");
    write_executable(
        &slow,
        format!(
            "#!/bin/sh\nif [ \"$1\" = handoff-check ]; then sleep 1; fi\nexec '{}' \"$@\"\n",
            daemon_binary().display()
        ),
    );

    let handing_off = {
        let socket = socket.clone();
        std::thread::spawn(move || hand_off(&socket, &slow, false))
    };
    // Inside the slow check: the old program has stopped accepting.
    std::thread::sleep(Duration::from_millis(400));
    let mut client = attach(&socket, "4a4a4a4a-0000-4000-8000-000000000010");
    let output = handing_off.join().expect("hand-off thread");
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        "handed off",
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut reader = ClientReader::new(&mut client);
    std::thread::sleep(Duration::from_millis(300));
    type_line(&mut client, "echo \"AFTER\"\"-HANDOFF\"");
    let seen = reader.read_until("AFTER-HANDOFF", Duration::from_secs(10));
    assert!(seen.contains("AFTER-HANDOFF"), "got {seen:?}");
    assert!(daemon.try_wait().expect("wait").is_none());
}

/// A daemon that closes before answering an attach is most likely handing off, so the client sends
/// the attach again rather than giving the pane a plain shell. A fake daemon drops the first
/// connection unanswered and answers the second.
#[test]
fn an_attach_the_daemon_drops_unanswered_is_sent_again() {
    let workspace = Workspace::new("resend");
    let socket = workspace.socket();
    let listener = std::os::unix::net::UnixListener::bind(&socket).expect("bind");
    let fake = std::thread::spawn(move || {
        let (mut first, _) = listener.accept().expect("first");
        greet_an_attach(&mut first);
        drop(first);
        let (mut second, _) = listener.accept().expect("second");
        greet_an_attach(&mut second);
        answer_an_attach(
            &mut second,
            &[
                Frame::new(FrameKind::Output, b"ANSWERED-SECOND\r\n".to_vec()),
                Frame::new(FrameKind::Exited, 0i32.to_be_bytes().to_vec()),
            ],
        );
        std::thread::sleep(Duration::from_millis(500));
    });

    let mut client = attach(&socket, "4a4a4a4a-0000-4000-8000-000000000011");
    let mut reader = ClientReader::new(&mut client);
    let seen = reader.read_until("ANSWERED-SECOND", Duration::from_secs(10));
    if !seen.contains("ANSWERED-SECOND") {
        let _ = client.kill();
        let mut stderr = String::new();
        let _ = client
            .stderr
            .take()
            .expect("stderr")
            .read_to_string(&mut stderr);
        panic!("got {seen:?}; the client said {stderr:?}");
    }
    assert!(wait_for(Duration::from_secs(5), || matches!(
        client.try_wait(),
        Ok(Some(_))
    )));
    assert_eq!(
        client.try_wait().expect("wait").expect("status").code(),
        Some(0)
    );
    fake.join().expect("fake daemon");
}

/// The attach resend deadline the two tests below give the client
/// (`WORKROOMD_TEST_ATTACH_RESEND_MS`), in place of its 10 s. 3 s, the floor CODING_STANDARDS.md
/// sets: the first connect, greeting and retry pause must all fit inside it for a second attach.
const RESEND_DEADLINE: Duration = Duration::from_secs(3);

/// A fake daemon on `socket` that greets every attach and closes it unanswered, and the count of
/// attaches it has taken.
fn never_answering(socket: &Path) -> std::sync::Arc<std::sync::atomic::AtomicUsize> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let listener = std::os::unix::net::UnixListener::bind(socket).expect("bind");
    let taken = std::sync::Arc::new(AtomicUsize::new(0));
    let counted = taken.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            counted.fetch_add(1, Ordering::SeqCst);
            greet_an_attach(&mut stream);
        }
    });
    taken
}

/// A daemon that keeps closing attaches unanswered is not retried forever: once the resend
/// deadline is over the pane gets the plain shell every other failed attach gets.
#[test]
fn an_attach_the_daemon_never_answers_falls_back_to_a_shell() {
    let workspace = Workspace::new("unanswered");
    let socket = workspace.socket();
    let taken = never_answering(&socket);

    let started = Instant::now();
    let resend = RESEND_DEADLINE.as_millis().to_string();
    let mut client = attach_with_env(
        &socket,
        "4a4a4a4a-0000-4000-8000-000000000012",
        &[],
        &[("WORKROOMD_TEST_ATTACH_RESEND_MS", &resend)],
    );
    let mut reader = ClientReader::new(&mut client);
    // Buffered until the fallback shell reads it; nothing reads stdin before an attach is answered.
    type_line(&mut client, "echo \"FALLBACK\"-$WORKROOM_SESSION_FALLBACK");
    let seen = reader.read_until("FALLBACK-1", Duration::from_secs(20));
    assert!(seen.contains("FALLBACK-1"), "got {seen:?}");
    assert!(
        started.elapsed() >= RESEND_DEADLINE,
        "gave up after {:?}, before the retry deadline",
        started.elapsed()
    );
    let taken = taken.load(std::sync::atomic::Ordering::SeqCst);
    assert!(taken >= 2, "the attach was sent {taken} times, never again");
}

/// The same, for a restored pane on a remote host (`--no-spawn --no-create`): no shell after the
/// retry deadline, but 255, so the app attaches it again (#232). A shell would be a live one in a
/// pane whose session is gone, hiding its last screen.
#[test]
fn a_restored_remote_attach_the_daemon_never_answers_exits_255() {
    let workspace = Workspace::new("unanswered-restored");
    let socket = workspace.socket();
    let taken = never_answering(&socket);

    let started = Instant::now();
    let resend = RESEND_DEADLINE.as_millis().to_string();
    let mut client = attach_with_env(
        &socket,
        "4a4a4a4a-0000-4000-8000-000000000013",
        &["--no-spawn", "--no-create"],
        &[("WORKROOMD_TEST_ATTACH_RESEND_MS", &resend)],
    );
    let mut reader = ClientReader::new(&mut client);
    type_line(&mut client, "echo \"FALLBACK\"-$WORKROOM_SESSION_FALLBACK");
    assert!(
        wait_for(Duration::from_secs(20), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the attach never gave up"
    );
    assert_eq!(
        client.try_wait().expect("wait").expect("status").code(),
        Some(255)
    );
    assert!(
        started.elapsed() >= RESEND_DEADLINE,
        "gave up after {:?}, before the retry deadline",
        started.elapsed()
    );
    let taken = taken.load(std::sync::atomic::Ordering::SeqCst);
    assert!(taken >= 2, "the attach was sent {taken} times, never again");
    reader.drain(Duration::from_millis(200));
    let seen = reader.read_until("FALLBACK-1", Duration::from_millis(100));
    assert!(
        !seen.contains("FALLBACK-1"),
        "a shell was started: {seen:?}"
    );
}

/// A pane attaching again is tried again when its connection closes before the greeting, as when it
/// closes after. A daemon that dies closes its connections one by one, its listener among them, so
/// a pane can connect to one already on its way out.
#[test]
fn a_pane_attaching_again_outlasts_a_connection_closed_before_the_greeting() {
    let workspace = Workspace::new("again-ungreeted");
    let socket = workspace.socket();
    let listener = UnixListener::bind(&socket).expect("bind");
    let fake = std::thread::spawn(move || {
        attach_then_drop(&listener);
        drop(listener.accept().expect("the second attach"));
        let (mut third, _) = listener.accept().expect("the third attach");
        greet_an_attach(&mut third);
        answer_an_attach(
            &mut third,
            &[Frame::new(FrameKind::Exited, 7i32.to_be_bytes().to_vec())],
        );
        std::thread::sleep(Duration::from_millis(500));
    });

    let mut client = attach(&socket, "4a4a4a4a-0000-4000-8000-000000000023");
    let said = said_at_the_end(&mut client);
    let code = client.wait().expect("wait").code();
    assert_eq!(code, Some(7), "the pane was not attached again: {said}");
    fake.join().expect("fake daemon");
}

/// Something other than a daemon answering a pane that attaches again is not waited out: the pane
/// ends at once and says so. A second try would hang here, as nothing accepts it.
#[test]
fn a_pane_attaching_again_to_no_daemon_ends_at_once() {
    let workspace = Workspace::new("again-banner");
    let socket = workspace.socket();
    let listener = UnixListener::bind(&socket).expect("bind");
    let fake = std::thread::spawn(move || {
        attach_then_drop(&listener);
        let (mut second, _) = listener.accept().expect("the second attach");
        second.write_all(b"Welcome\r\n").expect("write the banner");
        (listener, second)
    });

    let mut client = attach(&socket, "4a4a4a4a-0000-4000-8000-000000000024");
    let said = said_at_the_end(&mut client);
    assert!(
        said.contains("attaching again failed: could not agree a protocol"),
        "{said}"
    );
    drop(fake.join().expect("fake daemon"));
}

/// Connections that keep closing before the greeting are not retried forever: the pane ends once
/// the resend deadline is over.
#[test]
fn a_pane_attaching_again_that_is_never_greeted_gives_up() {
    let workspace = Workspace::new("again-never");
    let socket = workspace.socket();
    let listener = UnixListener::bind(&socket).expect("bind");
    std::thread::spawn(move || {
        attach_then_drop(&listener);
        for stream in listener.incoming() {
            drop(stream);
        }
    });

    let started = Instant::now();
    let resend = RESEND_DEADLINE.as_millis().to_string();
    let mut client = attach_with_env(
        &socket,
        "4a4a4a4a-0000-4000-8000-000000000025",
        &[],
        &[("WORKROOMD_TEST_ATTACH_RESEND_MS", &resend)],
    );
    let said = said_at_the_end(&mut client);
    assert!(
        said.contains("attaching again failed: the session daemon did not answer within"),
        "{said}"
    );
    assert!(
        started.elapsed() >= RESEND_DEADLINE,
        "gave up after {:?}, before the retry deadline",
        started.elapsed()
    );
}

/// A hand-off asked for while another is still checking is refused, not queued. The listener's
/// pause keeps new connections out; this is a connection the daemon had already accepted.
#[test]
fn a_hand_off_asked_for_during_another_is_refused() {
    let workspace = Workspace::new("in-progress");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);

    let slow = workspace.dir.join("slow-checker");
    write_executable(
        &slow,
        "#!/bin/sh\nif [ \"$1\" = handoff-check ]; then sleep 2; exit 1; fi\nexit 70\n",
    );

    // Both greeted before either asks: once one asks, the daemon accepts nobody new.
    let mut first = greeted(&socket);
    let mut second = greeted(&socket);
    ask_to_hand_off(&mut first, &slow);
    // Inside the first request's 2s check.
    std::thread::sleep(Duration::from_millis(300));
    ask_to_hand_off(&mut second, &slow);

    let _ = second.set_read_timeout(Some(Duration::from_secs(1)));
    let mut reply = Vec::new();
    let mut buffer = [0u8; 4096];
    while let Ok(n @ 1..) = second.read(&mut buffer) {
        reply.extend_from_slice(&buffer[..n]);
    }
    let reply = String::from_utf8_lossy(&reply);
    assert!(
        reply.contains("another hand-off is in progress"),
        "got {reply:?}"
    );

    drop(first);
    assert!(daemon.try_wait().expect("wait").is_none());
}

/// What a lost session raises first is why it ended, and a daemon spawned the way the app spawns one
/// (stderr to /dev/null) used to leave no trace of it. Such a daemon now keeps `workroomd.log` beside its
/// socket: each session's start, a shell's own exit with its status, and who asked for a hand-off,
/// written on by the program it is handed to.
#[test]
fn a_daemon_without_a_stderr_logs_its_sessions_beside_its_socket() {
    let workspace = Workspace::new("daemon-log");
    let socket = workspace.socket();
    let log = socket.with_extension("log");
    let _daemon = Spawned(
        Command::new(daemon_binary())
            .args(["serve", "--socket"])
            .arg(&socket)
            .args(["--idle-timeout", "60"])
            .env("SHELL", "/bin/sh")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn daemon"),
    );
    assert!(wait_for(Duration::from_secs(5), || socket.exists()));
    let read = || std::fs::read_to_string(&log).unwrap_or_default();

    let kept = "6a1f0c2e-1b2c-4d3e-8f40-5a6b7c8d9e01";
    let pid = detached_session(&socket, kept, "logged-one");

    let ending = "7b2e1d3f-2c3d-4e4f-9a51-6b7c8d9e0f12";
    let mut client = attach(&socket, ending);
    std::thread::sleep(Duration::from_millis(400));
    type_line(&mut client, "exit 3");
    assert!(
        wait_for(Duration::from_secs(5), || read()
            .contains(&format!("session {ending} ended: "))),
        "no end logged for the session whose shell exited: {}",
        read()
    );
    assert!(read().contains("exited 3"), "{}", read());

    let requester = Command::new(daemon_binary())
        .args(["hand-off", "--socket"])
        .arg(&socket)
        .arg("--binary")
        .arg(daemon_binary())
        .arg("--force")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("hand-off");
    let requester_pid = requester.id();
    let output = requester.wait_with_output().expect("hand-off");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    // Written by the program handed to, so it proves the log outlives the exec.
    assert!(
        wait_for(Duration::from_secs(5), || read()
            .contains(&format!("session {kept} adopted: shell pid {pid}"))),
        "{}",
        read()
    );
    let text = read();
    for expected in [
        format!("session {kept} started: shell pid {pid}"),
        format!("requested by pid {requester_pid} (forced)"),
        format!("carrying {kept}"),
        "as the program handed to".to_string(),
    ] {
        assert!(text.contains(&expected), "no {expected:?} in:\n{text}");
    }
}

/// A stderr someone is reading, such as this harness's pipe or a supervisor's log, stays where it
/// is: the log file is only for a daemon that would otherwise say nothing.
#[test]
fn a_daemon_whose_stderr_is_read_writes_no_log_file() {
    let workspace = Workspace::new("daemon-no-log");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let _ = detached_session(
        &socket,
        "8c3f2e4a-3d4e-4f5a-8b62-7c8d9e0f1a23",
        "unlogged-1",
    );
    assert!(!socket.with_extension("log").exists());
}

/// Asks the daemon at `socket` to kill `session`, which it does not hold, and waits for the answer:
/// the refusal is kept before it is given.
fn kill_absent(socket: &Path, session: &str) {
    let id = wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(session))
        .expect("a session id")
        .0
        .to_vec();
    let mut stream = greeted(socket);
    let request = Frame::new(FrameKind::Kill, id);
    stream
        .write_all(&Envelope::new(Service::Control, 2, request.encode()).encode())
        .expect("kill");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("timeout");
    let mut decoder = wr_protocol::envelope::EnvelopeDecoder::new();
    let mut buffer = [0u8; 4096];
    loop {
        if let Some(envelope) = decoder.next_envelope().expect("envelope") {
            if envelope.service == Service::Control && envelope.stream == 2 {
                let mut frames = wr_protocol::frame::FrameDecoder::new();
                frames.push(&envelope.payload);
                let frame = frames.next_frame().expect("frame").expect("whole frame");
                assert_eq!(
                    frame.kind,
                    FrameKind::Acknowledged,
                    "the kill was not answered"
                );
                return;
            }
            continue;
        }
        let read = stream.read(&mut buffer).expect("the kill's answer");
        assert!(read > 0, "the daemon closed before answering the kill");
        decoder.push(&buffer[..read]);
    }
}

/// What an attach that creates its session says when the daemon refuses it.
fn refused_attach(socket: &Path, session: &str) -> String {
    let mut client = attach(socket, session);
    assert!(
        wait_for(Duration::from_secs(10), || matches!(
            client.try_wait(),
            Ok(Some(_))
        )),
        "the attach was not refused: it is still running"
    );
    let status = client.try_wait().expect("wait").expect("status");
    let mut stderr = String::new();
    let _ = client
        .stderr
        .take()
        .expect("stderr")
        .read_to_string(&mut stderr);
    assert!(!status.success(), "the attach succeeded; stderr {stderr:?}");
    stderr
}

/// A pane's kill handled by one program refuses its late attach in the program handed to (#310):
/// otherwise that attach would start a shell nobody can see.
#[test]
fn a_kill_before_a_hand_off_still_refuses_the_late_attach() {
    let workspace = Workspace::new("refused-handoff");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let session = "4c4c4c4c-0000-4000-8000-000000000031";
    kill_absent(&socket, session);

    let output = hand_off(&socket, &daemon_binary(), true);
    assert!(
        output.status.success(),
        "hand-off failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    let stderr = refused_attach(&socket, session);
    assert!(
        stderr.contains("was ended and is not started again"),
        "refused for another reason: {stderr:?}"
    );
    assert!(!list_sessions(&socket).contains(session));
}

/// The same when the program that took the kill idled out and the attach starts a new one.
#[test]
fn a_kill_before_an_idle_exit_still_refuses_the_late_attach() {
    let workspace = Workspace::new("refused-idle");
    let socket = workspace.socket();
    let mut daemon = Command::new(daemon_binary())
        .args(["serve", "--socket"])
        .arg(&socket)
        .args(["--idle-timeout", "2"])
        .env("SHELL", "/bin/sh")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn daemon");
    assert!(
        wait_for(Duration::from_secs(5), || socket.exists()),
        "daemon never bound its socket"
    );
    let session = "4c4c4c4c-0000-4000-8000-000000000032";
    kill_absent(&socket, session);
    assert!(
        wait_for(Duration::from_secs(10), || matches!(
            daemon.try_wait(),
            Ok(Some(_))
        )),
        "the daemon did not idle out"
    );

    let stderr = refused_attach(&socket, session);
    assert!(
        stderr.contains("was ended and is not started again"),
        "refused for another reason: {stderr:?}"
    );
    assert!(!list_sessions(&socket).contains(session));
}

/// The binary under test with another daemon build in its marker, at `path`: what `protocol` and a
/// daemon offered it read (`handoff::daemon_build`), so it is another daemon to hand off to, and a
/// daemon running it keeps a copy under that build. Signed again on macOS, where the edit breaks
/// the linker's ad hoc signature and the kernel would kill it. Returns its daemon build, once it
/// runs: Linux refuses to run a file another process forked meanwhile still has open for writing.
fn another_daemon_binary(path: &Path) -> String {
    let mut bytes = std::fs::read(daemon_binary()).expect("read the daemon");
    let prefix = b"WORKROOMD-DAEMON-BUILD:";
    let at = bytes
        .windows(prefix.len())
        .position(|window| window == prefix)
        .expect("the daemon carries its daemon build marker")
        + prefix.len();
    bytes[at] = if bytes[at] == b'0' { b'1' } else { b'0' };
    std::fs::write(path, &bytes).expect("write the other daemon");
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    if cfg!(target_os = "macos") {
        let signed = Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-"])
            .arg(path)
            .output()
            .expect("codesign");
        assert!(
            signed.status.success(),
            "codesign: {}",
            String::from_utf8_lossy(&signed.stderr)
        );
    }
    let deadline = Instant::now() + Duration::from_secs(10);
    let report = loop {
        match Command::new(path).arg("protocol").output() {
            Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy => {
                assert!(Instant::now() < deadline, "{} stayed busy", path.display());
                std::thread::sleep(Duration::from_millis(20));
            }
            other => break other.expect("protocol"),
        }
    };
    let report = String::from_utf8_lossy(&report.stdout).into_owned();
    let build = report
        .lines()
        .find_map(|line| line.strip_prefix("daemon-build "))
        .unwrap_or_else(|| panic!("no daemon build in {report:?}"))
        .to_string();
    assert_ne!(build, stated_daemon_build());
    build
}

/// After a hand-off the bin folder's `workroom` (#695) is the new program's: a link to its copy,
/// made before the old copy it pointed at is swept. A pane opened before the hand-off reaches it
/// through the PATH and `WORKROOM_BIN_DIR` it already had, which name the same folder.
#[test]
fn after_a_hand_off_the_bin_folders_link_runs_the_new_daemon() {
    let workspace = Workspace::new("bin-dir");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let copies = socket.with_extension("bin");
    let link = copies.join("path").join("workroom");
    let points_at = |build: &str| {
        std::fs::read_link(&link)
            .is_ok_and(|target| target == copies.join(format!("workroom-{build}")))
    };
    let before = stated_daemon_build();
    assert!(
        wait_for(Duration::from_secs(15), || points_at(&before)),
        "the link never pointed at the first copy: {:?}",
        std::fs::read_link(&link)
    );
    let session = "4a4a4a4a-0000-4000-8000-000000000695";
    let mut client = attach(&socket, session);
    let mut reader = ClientReader::new(&mut client);
    std::thread::sleep(Duration::from_millis(400));

    let other = workspace.dir.join("other-daemon");
    let after = another_daemon_binary(&other);
    let output = hand_off(&socket, &other, false);
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        "handed off",
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        wait_for(Duration::from_secs(15), || points_at(&after)),
        "the link never pointed at the new copy: {:?}",
        std::fs::read_link(&link)
    );
    assert!(
        wait_for(Duration::from_secs(10), || !copies
            .join(format!("workroom-{before}"))
            .exists()),
        "the old copy was never swept"
    );

    // Split by the quotes, so the pty's echo of the line is not its answer. By WORKROOM_BIN_DIR,
    // not PATH: a login `sh` keeps the folder first only until its profile runs, and Debian's
    // /etc/profile sets PATH outright.
    type_line(
        &mut client,
        "echo BIN-\"\"DIR=$WORKROOM_BIN_DIR=; \
         \"$WORKROOM_BIN_DIR/workroom\" protocol | grep daemon-build | sed 's/^/NOW-/'",
    );
    let seen = reader.read_until(
        &format!("NOW-daemon-build {after}"),
        Duration::from_secs(10),
    );
    assert!(
        seen.contains(&format!("BIN-DIR={}=", copies.join("path").display())),
        "{seen:?}"
    );
    assert!(
        seen.contains(&format!("NOW-daemon-build {after}")),
        "the old pane's workroom is not the new daemon: {seen:?}"
    );
    let _ = client.kill();
}

/// The build number the app reads out of a binary it never runs (`DaemonBootstrap.buildNumber(in:)`)
/// is in the linked program, not only in its object files, and it is the one `protocol` states. The
/// prefix is there once: the app reads the first, and a second copy ahead of the marker (once from
/// `build_number`'s own parse, on x86_64 Linux) read as build 0.
#[test]
fn the_linked_program_carries_its_build_marker() {
    let binary = daemon_binary();
    let bytes = std::fs::read(&binary).expect("read the daemon");
    let marker = b"WORKROOMD-BUILD:";
    let found: Vec<usize> = bytes
        .windows(marker.len())
        .enumerate()
        .filter(|(_, window)| *window == marker)
        .map(|(at, _)| at)
        .collect();
    assert_eq!(
        found.len(),
        1,
        "the marker's prefix is in the linked program {} times",
        found.len()
    );
    let rest = &bytes[found[0] + marker.len()..];
    let end = rest
        .iter()
        .position(|&byte| byte == b';')
        .expect("an unterminated marker");
    let number = std::str::from_utf8(&rest[..end]).expect("a numeric marker");
    let report = Command::new(&binary)
        .arg("protocol")
        .output()
        .expect("protocol");
    assert!(
        String::from_utf8_lossy(&report.stdout).contains(&format!("build-number {number}\n")),
        "marker {number} is not the build protocol states"
    );
}
