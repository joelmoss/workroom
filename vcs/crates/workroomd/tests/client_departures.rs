//! A pane whose attach ends while its session lives on shows only the terminal's "Process exited",
//! which reads as a daemon crash. So both ends say why: the daemon logs each client that leaves a
//! session, with the session and the reason, and the attach prints why it ended before it does.
//! On 2026-12-03 every pane of a Nightly ended at once, and it took launchd's log to find the
//! `pkill` that ended them.

#[allow(dead_code)] // not every helper is used here
mod common;

use std::io::{Read, Write};
use std::os::unix::process::ExitStatusExt;
use std::time::Duration;

use common::*;

const SESSION: &str = "6f1d2c3b-4a59-4e87-9d10-2b3c4d5e6f70";

/// A daemon spawned as the app spawns one, stderr to /dev/null, so it writes `workroomd.log`.
fn logging_daemon(socket: &std::path::Path) -> Spawned {
    let daemon = Spawned(
        std::process::Command::new(daemon_binary())
            .args(["serve", "--socket"])
            .arg(socket)
            .args(["--idle-timeout", "60"])
            .env("SHELL", "/bin/sh")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .expect("spawn daemon"),
    );
    assert!(wait_listening(socket, Duration::from_secs(5)));
    daemon
}

/// A client attached to `SESSION`, past its shell's first echo, so it is surely registered.
fn attached_client(socket: &std::path::Path, marker: &str) -> (Spawned, ClientReader) {
    let mut client = attach(socket, SESSION);
    std::thread::sleep(Duration::from_millis(400));
    {
        let stdin = client.stdin.as_mut().expect("stdin");
        stdin
            .write_all(format!("echo {marker}\n").as_bytes())
            .expect("write");
        stdin.flush().expect("flush");
    }
    let mut reader = ClientReader::new(&mut client);
    let seen = reader
        .read_until(marker, Duration::from_secs(10))
        .to_string();
    assert!(seen.contains(marker), "the client never attached: {seen:?}");
    (client, reader)
}

fn stderr_of(client: &mut Spawned) -> String {
    let mut said = String::new();
    if let Some(mut stderr) = client.stderr.take() {
        let _ = stderr.read_to_string(&mut said);
    }
    said
}

#[test]
fn the_daemon_logs_a_client_that_leaves_with_its_session_pid_and_reason() {
    let workspace = Workspace::new("departs-logged");
    let socket = workspace.socket();
    let _daemon = logging_daemon(&socket);
    let (mut client, _reader) = attached_client(&socket, "DEPARTS-MARKER");
    let pid = client.id();

    client.kill().expect("kill the client");
    client.wait().expect("reap the client");

    let log_path = socket.with_extension("log");
    // Any of three reasons is right, depending on what the shell was still printing: the daemon's
    // read sees the connection end; a write of the shell's output to the dead client fails first;
    // or that write left output unread in the killed client's socket, so the kernel resets the
    // connection and the daemon's read fails with "Connection reset by peer" (seen on Linux CI).
    let line = format!("(pid {pid}) detached: ");
    let logged = wait_for(Duration::from_secs(5), || {
        std::fs::read_to_string(&log_path).is_ok_and(|log| log.contains(&line))
    });
    let log = std::fs::read_to_string(&log_path).unwrap_or_default();
    assert!(logged, "no departure line for pid {pid}:\n{log}");
    let departure = log
        .lines()
        .find(|logged| logged.contains(&line))
        .expect("the line");
    assert!(
        departure.contains(&format!("session {SESSION}: ")),
        "{departure}"
    );
    assert!(
        departure.contains("detached: its connection ended")
            || departure.contains("detached: a write to it failed")
            || departure
                .contains("detached: reading from its connection failed: Connection reset by peer"),
        "{departure}"
    );
}

#[test]
fn an_attach_ended_by_a_signal_names_it_and_its_sender_and_still_dies_of_it() {
    let workspace = Workspace::new("departs-signal");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let (mut client, _reader) = attached_client(&socket, "SIGNAL-MARKER");

    // SAFETY: a plain kill of the child this test spawned.
    unsafe { libc::kill(client.id() as i32, libc::SIGTERM) };
    let status = client.wait().expect("reap the client");
    let said = stderr_of(&mut client);

    assert_eq!(status.signal(), Some(libc::SIGTERM), "{status:?}: {said}");
    assert!(
        said.contains(&format!(
            "workroomd: killed by signal 15 (SIGTERM) from pid {}",
            std::process::id()
        )),
        "{said}"
    );
}

/// The line is best effort: a pane whose terminal has hung up can't take it, and the signal must
/// still end the attach. An `eprint!` there panicked the reporter, swallowed the signal and left a
/// ghost client holding the session.
#[test]
fn an_attach_whose_stderr_is_gone_still_dies_of_the_signal() {
    let workspace = Workspace::new("departs-hangup");
    let socket = workspace.socket();
    let _daemon = start_daemon(&socket);
    let (mut client, _reader) = attached_client(&socket, "HANGUP-MARKER");
    // Nobody reads its stderr any more, so writing the line fails (EPIPE).
    drop(client.stderr.take());

    // SAFETY: a plain kill of the child this test spawned.
    unsafe { libc::kill(client.id() as i32, libc::SIGHUP) };
    let mut status = None;
    wait_for(Duration::from_secs(5), || {
        status = client.try_wait().expect("wait");
        status.is_some()
    });
    let status = status.expect("the attach outlived SIGHUP");
    assert_eq!(status.signal(), Some(libc::SIGHUP), "{status:?}");
}

#[test]
fn an_attach_whose_daemon_is_gone_says_so() {
    let workspace = Workspace::new("departs-daemon");
    let socket = workspace.socket();
    let mut daemon = start_daemon(&socket);
    let (mut client, _reader) = attached_client(&socket, "DAEMON-MARKER");

    // A daemon that dies outright: its socket file stays, with nothing listening on it.
    daemon.kill().expect("kill the daemon");
    daemon.wait().expect("reap the daemon");

    let mut status = None;
    wait_for(Duration::from_secs(20), || {
        status = client.try_wait().expect("wait");
        status.is_some()
    });
    let said = stderr_of(&mut client);
    assert!(status.is_some(), "the attach outlived its daemon: {said}");
    // A daemon killed outright ends the connection or resets it, depending on what was in flight.
    assert!(
        said.contains("workroomd: the session daemon closed this terminal's connection")
            || said.contains("workroomd: reading from the session daemon failed"),
        "{said}"
    );
    assert!(
        said.contains(", and attaching again failed: nothing is listening on"),
        "{said}"
    );
}
