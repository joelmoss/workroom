//! The remote path, tested without a remote.
//!
//! The driver contract is a bidirectional byte stream, so `ssh host workroomd serve --stdio`, a
//! provider's exec channel and a local socket are the same code path. That means almost all of the
//! remote behaviour can be exercised here: over a pipe, in this process, with no container, no ssh,
//! no provider and no network.
//!
//! A pipe is the honest stand-in rather than a convenient one. It has no message boundaries, no
//! socket options, and it can split a write anywhere — exactly the properties a remote stream has
//! and a unix socket hides. The bugs this catches are framing and lifecycle bugs, which is where
//! a transport change actually breaks things.
//!
//! **What this cannot cover, and what a container is still for:** another machine, its own process
//! space, a real ssh hop, and pushing the daemon binary to a host that does not have it. Those are
//! the driver's job, not the protocol's. The ssh hop is covered at the end of this file, by tests
//! that are ignored unless `vcs/scripts/ssh-fixture/run.sh` has started the container they need.

#[allow(dead_code)] // not every helper is used here
mod common;
use common::{Spawned, Workspace, daemon_binary};

use std::io::{Read, Write};
use std::os::fd::OwnedFd;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use workroom::testing::{
    FdStream, PipeTransport, Screens, SessionId, SessionStore, close, handle_connection,
    set_nonblocking,
};
use wr_protocol::envelope::{Envelope, EnvelopeDecoder, Hello, Service};
use wr_protocol::frame::{Frame, FrameDecoder, FrameKind};
use wr_protocol::terminal::AttachRequest;

/// Drives a daemon from the client side of a stream, speaking the real protocol.
type Client = common::RpcClient<FdStream, FdStream>;

/// Serves a daemon over a pipe on a background thread, and hands back the client end.
fn serve_over_pipe(sessions: SessionStore) -> (Client, std::thread::JoinHandle<()>) {
    let pair = PipeTransport::pair().expect("pipe pair");
    let daemon = pair.daemon;
    let handle = std::thread::spawn(move || {
        let _ = handle_connection(daemon, sessions);
    });
    set_nonblocking(&pair.client_reader).expect("non-blocking client reader");
    (Client::over(pair.client_reader, pair.client_writer), handle)
}

fn attach_frame(id: [u8; 16]) -> Frame {
    let request = AttachRequest {
        id: Some(SessionId(id)),
        shell: Some("/bin/sh".into()),
        columns: 80,
        rows: 24,
        env: vec![("PATH".into(), "/usr/bin:/bin".into())],
        ..Default::default()
    };
    Frame::new(FrameKind::Attach, request.encode())
}

/// How long a step that waits on a login shell may take. Generous, because only a failure waits it
/// out: on a loaded machine, with every test here starting shells at once, a shell has taken
/// seconds to start, and the fixed sleeps that used to stand in for these waits lost the race
/// (#638).
const SHELL_DEADLINE: Duration = Duration::from_secs(30);

/// Waits for the daemon's `Attached` on Control `stream`, the answer to an attach sent on Terminal
/// `stream`. From then on the session has this client: what it types waits in the pty until the
/// shell reads it, and a link dropped now cannot cost the attach. A refusal fails the test, naming
/// itself.
fn wait_attached(client: &mut Client, stream: u32) {
    let deadline = Instant::now() + SHELL_DEADLINE;
    loop {
        if let Some(index) = client
            .other
            .iter()
            .position(|e| e.service == Service::Control && e.stream == stream)
        {
            let envelope = client.other.remove(index);
            let mut frames = FrameDecoder::new();
            frames.push(&envelope.payload);
            let frame = frames
                .next_frame()
                .expect("a frame")
                .expect("a whole frame");
            assert_eq!(frame.kind, FrameKind::Attached, "{frame:?}");
            return;
        }
        assert!(
            client.failures.is_empty(),
            "the attach was refused: {:?}",
            client.failures
        );
        assert!(
            client.pump(deadline),
            "no Attached on stream {stream} within {SHELL_DEADLINE:?}"
        );
    }
}

/// Waits until the daemon has dealt with everything sent before this on the connection, by sending
/// a `List` on Control `stream` and waiting for its answer: the connection's reader takes requests
/// in order. For a frame that has no answer of its own, such as a Resize.
fn wait_settled(client: &mut Client, stream: u32) {
    client.send(Service::Control, stream, Frame::control(FrameKind::List));
    client.envelope(Service::Control, stream, SHELL_DEADLINE);
}

/// Types `line` and waits for the shell to have run it, which `line` shows by printing `marker`.
/// The marker must not appear in `line` itself, or the terminal's echo of it would do.
fn run_in_shell(client: &mut Client, line: &str, marker: &str) {
    assert!(!line.contains(marker), "{line:?} echoes its own marker");
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, format!("{line}\n").into_bytes()),
    );
    let seen = client.read_until(marker, SHELL_DEADLINE);
    assert!(
        seen.contains(marker),
        "the shell never ran {line:?}; got {seen:?}"
    );
}

/// The property a socket hides: a remote stream can deliver a frame in pieces.
#[test]
fn a_frame_split_byte_by_byte_still_works() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    client.send_bytewise(Service::Terminal, 1, attach_frame([2u8; 16]));
    // Answered at all, the attach was decoded from its bytes.
    wait_attached(&mut client, 1);

    client.send_bytewise(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo SPLIT-FRAME\n".to_vec()),
    );

    let seen = client.read_until("SPLIT-FRAME", Duration::from_secs(10));
    assert!(seen.contains("SPLIT-FRAME"), "got {seen:?}");

    close(&client.writer);
    let _ = handle.join();
    sessions.kill_all();
}

/// A remote link dropping is the client's end of the stream closing. The session must survive it —
/// that is the entire reason the feature exists — and the connection thread must not leak.
#[test]
fn the_session_survives_the_stream_dropping() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    client.send(Service::Terminal, 1, attach_frame([3u8; 16]));
    wait_attached(&mut client, 1);
    run_in_shell(&mut client, "MARK=kept; echo MARKED-$((1+1))", "MARKED-2");

    // Drop the link.
    close(&client.writer);
    close(&client.reader);
    // The handler must return rather than hang on an idle shell that will never speak again.
    let joined = handle.join();
    assert!(joined.is_ok(), "the connection thread panicked");

    assert!(
        sessions.contains(SessionId([3u8; 16])),
        "the session must outlive the stream"
    );
    assert!(!sessions.list()[0].attached, "and be reported detached");

    // A second stream reaches the SAME shell.
    let (mut second, handle) = serve_over_pipe(sessions.clone());
    second.handshake();
    second.send(Service::Terminal, 1, attach_frame([3u8; 16]));
    wait_attached(&mut second, 1);
    second.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo VALUE=$MARK\n".to_vec()),
    );
    let seen = second.read_until("VALUE=kept", SHELL_DEADLINE);
    assert!(
        seen.contains("VALUE=kept"),
        "the shell was restarted rather than reattached; got {seen:?}"
    );

    close(&second.writer);
    let _ = handle.join();
    sessions.kill_all();
}

/// A restored pane (`CREATE=0`) naming a session that ended with its host is shown the record the
/// daemon kept of it (#232): `Attached`, the screen and the notice, then nothing. What it types
/// reaches no shell and creates no session. Killing it, which is the app closing the pane, removes
/// the record.
#[test]
fn a_restored_pane_is_shown_the_record_of_a_session_that_ended_with_its_host() {
    if !cfg!(feature = "terminal-state") {
        eprintln!("skipping: built without the terminal-state feature, so no record repaints");
        return;
    }
    // `Screens::open` makes the records directory itself, inside one of this run's own.
    let scratch = Workspace::new("records-pipe");
    let dir = scratch.join("records");
    let sessions = SessionStore::new();
    sessions
        .hooks()
        .screens
        .keep(Screens::open(&dir).expect("records"));
    let id = SessionId([0x31; 16]);
    let screens = sessions.hooks().screens.get().expect("screens");
    screens
        .save(id, 80, 24, b"RECORD-MARK\r\n$ ")
        .expect("record");

    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let restored = AttachRequest {
        id: Some(id),
        columns: 80,
        rows: 24,
        existing_only: true,
        ..Default::default()
    };
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Attach, restored.encode()),
    );
    let seen = client.read_until("Close it to start again", Duration::from_secs(10));
    assert!(
        seen.contains("RECORD-MARK") && seen.contains("Close it to start again"),
        "the record was not shown; got {seen:?}"
    );

    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo LIVE-$((1+1))\n".to_vec()),
    );
    let seen = client.read_until("LIVE-2", Duration::from_millis(500));
    assert!(!seen.contains("LIVE-2"), "input reached a shell: {seen:?}");
    assert!(sessions.list().is_empty(), "a session was created");

    // On Control, so the acknowledgement lands where `envelope` can wait for it.
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.0.to_vec()),
    );
    client.envelope(Service::Control, 2, Duration::from_secs(5));
    assert!(
        screens.load(id).is_none(),
        "closing the pane kept its record"
    );

    close(&client.writer);
    let _ = handle.join();
    let _ = std::fs::remove_dir_all(&dir);
}

/// Waits for the line the kill tests type, `trap '' HUP; echo READY-$((1+1)); exec sleep 100`, to
/// have run: READY-2 says the trap is set, and `sleep` in the foreground says the exec is done, so
/// what holds the pty is a process that declines SIGHUP.
fn wait_until_sleep_holds_the_pty(client: &mut Client, sessions: &SessionStore, id: [u8; 16]) {
    let seen = client.read_until("READY-2", SHELL_DEADLINE);
    assert!(
        seen.contains("READY-2"),
        "the shell never set its trap; got {seen:?}"
    );
    assert!(
        common::wait_for(SHELL_DEADLINE, || sessions.list().iter().any(|s| s.id
            == SessionId(id)
            && s.foreground.as_deref() == Some("sleep"))),
        "the shell never exec'd sleep: {:?}",
        sessions
            .list()
            .iter()
            .map(|s| &s.foreground)
            .collect::<Vec<_>>()
    );
}

/// Ending a session whose shell declines SIGHUP takes the daemon `SIGHUP_GRACE` and then a SIGKILL.
/// That wait must not hold up the connection the kill arrived on: the app's service connection to
/// a host carries its VCS, File and forwarding requests too (#283). A request sent right behind the
/// kill is answered first, and the kill is still acknowledged once the shell is gone.
#[test]
fn a_slow_kill_does_not_hold_up_its_connection() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let id = [0x47; 16];
    client.send(Service::Terminal, 1, attach_frame(id));
    // `exec`, so the process holding the pty is one that ignores SIGHUP: an ignored signal stays
    // ignored across exec.
    client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            b"trap '' HUP; echo READY-$((1+1)); exec sleep 100\n".to_vec(),
        ),
    );
    wait_until_sleep_holds_the_pty(&mut client, &sessions, id);

    let started = Instant::now();
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    client.send(Service::Control, 3, Frame::control(FrameKind::List));
    // Answered before the kill's acknowledgement, which comes only once the shell is gone. Judged
    // by where each lands in `other`, which keeps arrival order even when one read takes in both,
    // so a loaded machine slowing the test cannot fail it.
    let at = |client: &Client, stream: u32| {
        client
            .other
            .iter()
            .position(|e| e.service == Service::Control && e.stream == stream)
    };
    let deadline = Instant::now() + Duration::from_secs(5);
    while at(&client, 3).is_none() {
        assert!(
            client.pump(deadline),
            "the request behind the kill was never answered"
        );
    }
    assert!(
        at(&client, 2).is_none_or(|kill| kill > at(&client, 3).unwrap()),
        "the request behind the kill was answered only after it"
    );
    client.envelope(Service::Control, 3, Duration::from_secs(1));
    // Still running on its own thread, and counted, so the daemon cannot idle-exit or hand off
    // under it.
    assert!(sessions.is_killing(), "a kill in flight is not counted");
    client.envelope(Service::Control, 2, Duration::from_secs(5));
    let killed = started.elapsed();

    // The control: this kill really was the slow kind, or the order above proves nothing.
    assert!(
        killed >= Duration::from_millis(400),
        "the shell did not decline SIGHUP (killed in {killed:?})"
    );
    assert!(sessions.list().is_empty(), "the session outlived its kill");

    close(&client.writer);
    let _ = handle.join();
}

/// A second kill of a session whose first is still ending its shell is acknowledged only once the
/// shell is gone too: the session has left the map by then, and an early acknowledgement would let
/// the app forget a shell that is still running (#283).
#[test]
fn a_second_kill_waits_for_the_first() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let id = [0x48; 16];
    client.send(Service::Terminal, 1, attach_frame(id));
    client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            b"trap '' HUP; echo READY-$((1+1)); exec sleep 100\n".to_vec(),
        ),
    );
    wait_until_sleep_holds_the_pty(&mut client, &sessions, id);

    let started = Instant::now();
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    let deadline = Instant::now() + Duration::from_secs(5);
    while sessions.contains(SessionId(id)) {
        assert!(
            Instant::now() < deadline,
            "the first kill never took the session"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    client.send(
        Service::Control,
        3,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    // Its wait is off the reader too: a request sent behind it is answered first.
    client.send(Service::Control, 4, Frame::control(FrameKind::List));
    let at = |client: &Client, stream: u32| {
        client
            .other
            .iter()
            .position(|e| e.service == Service::Control && e.stream == stream)
    };
    while at(&client, 4).is_none() {
        assert!(
            client.pump(deadline),
            "the request behind the second kill was never answered"
        );
    }
    assert!(
        at(&client, 3).is_none_or(|kill| kill > at(&client, 4).unwrap()),
        "the request behind the second kill was answered only after it"
    );
    client.envelope(Service::Control, 3, Duration::from_secs(5));
    let second = started.elapsed();
    client.envelope(Service::Control, 2, Duration::from_secs(5));

    // The shell declines SIGHUP, so it is gone only after `SIGHUP_GRACE` and a SIGKILL.
    assert!(
        second >= Duration::from_millis(400),
        "the second kill was acknowledged after {second:?}, before the shell was gone"
    );
    assert!(
        !sessions.is_ending(SessionId(id)),
        "the session is still marked as being ended"
    );

    close(&client.writer);
    let _ = handle.join();
}

/// Sends `Attach` for `id` on terminal stream `stream`, then a `List` behind it on the same
/// connection, and says whether the attach was answered `Attached`. The connection's reader takes
/// requests in order, so the list's answer means the attach has been dealt with.
fn attached_after(client: &mut Client, id: [u8; 16], stream: u32) -> bool {
    client.send(Service::Terminal, stream, attach_frame(id));
    client.send(
        Service::Control,
        stream + 1,
        Frame::control(FrameKind::List),
    );
    client.envelope(Service::Control, stream + 1, Duration::from_secs(10));
    client
        .other
        .iter()
        .any(|e| e.service == Service::Control && e.stream == stream)
}

/// A closed pane's attach can reach the daemon after the pane's kill, over ssh by seconds. It is
/// refused rather than starting a shell that would run on with no pane (#297).
#[test]
fn an_attach_behind_a_kill_does_not_start_the_session() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let id = [0x49; 16];
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    client.envelope(Service::Control, 2, Duration::from_secs(5));

    assert!(
        !attached_after(&mut client, id, 3),
        "the attach behind the kill was answered Attached"
    );
    assert!(
        !sessions.contains(SessionId(id)),
        "the attach behind the kill started the session"
    );

    close(&client.writer);
    let _ = handle.join();
}

/// The same for a live session: killed, it is not started again by an attach that follows.
#[test]
fn a_killed_session_is_not_started_again_by_an_attach() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let id = [0x4a; 16];
    client.send(Service::Terminal, 1, attach_frame(id));
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo READY-$((1+1))\n".to_vec()),
    );
    client.read_until("READY-2", Duration::from_secs(10));
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    client.envelope(Service::Control, 2, Duration::from_secs(5));

    assert!(
        !attached_after(&mut client, id, 3),
        "the attach after the kill was answered Attached"
    );
    assert!(
        !sessions.contains(SessionId(id)),
        "the attach after the kill started the session again"
    );

    close(&client.writer);
    let _ = handle.join();
}

/// A kill too short to name a session is refused, not dropped: a request with no reply would hold
/// the app's request open until its timeout.
#[test]
fn a_kill_without_a_session_id_is_refused() {
    let (mut client, handle) = serve_over_pipe(SessionStore::new());
    client.handshake();
    client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, vec![0x47; 4]),
    );
    let reply = client.envelope(Service::Control, 2, Duration::from_secs(5));
    let mut frames = FrameDecoder::new();
    frames.push(&reply.payload);
    let frame = frames
        .next_frame()
        .expect("a frame")
        .expect("a whole frame");
    assert_eq!(frame.kind, FrameKind::Failure);

    close(&client.writer);
    let _ = handle.join();
}

/// The record dispatch chunks with `crate::session::READ_CHUNK`, precisely because `Frame::encode`
/// PANICS above the protocol's frame cap rather than truncating (see the comment on that call
/// site in `terminal/dispatch.rs`). A record wide enough that its repaint needs more than one 8 KiB frame must
/// still arrive whole, not merely not panic.
#[test]
fn a_restored_pane_with_a_screen_over_one_frame_still_gets_it_whole() {
    if !cfg!(feature = "terminal-state") {
        eprintln!("skipping: built without the terminal-state feature, so no record repaints");
        return;
    }
    // `Screens::open` makes the records directory itself, inside one of this run's own.
    let scratch = Workspace::new("records-big");
    let dir = scratch.join("records");
    let sessions = SessionStore::new();
    sessions
        .hooks()
        .screens
        .keep(Screens::open(&dir).expect("records"));
    let id = SessionId([0x32; 16]);
    let screens = sessions.hooks().screens.get().expect("screens");

    // A grid wide and tall enough that redrawing every cell needs well over 8 KiB — one row of 200
    // 'x's, on every one of 100 rows, each row positioned explicitly so the emulator cannot fold it
    // into a single run.
    let mut big = Vec::new();
    for row in 1..=100u16 {
        big.extend_from_slice(format!("\x1b[{row};1H").as_bytes());
        big.extend_from_slice(&[b'x'; 200]);
    }
    big.extend_from_slice(b"RECORD-TAIL");
    screens.save(id, 200, 100, &big).expect("record");

    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    let restored = AttachRequest {
        id: Some(id),
        columns: 200,
        rows: 100,
        existing_only: true,
        ..Default::default()
    };
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Attach, restored.encode()),
    );
    let seen = client.read_until("Close it to start again", Duration::from_secs(10));
    assert!(
        seen.len() > workroom::testing::READ_CHUNK,
        "the record fit in one frame; this test proves nothing about chunking. got {} bytes",
        seen.len()
    );
    assert!(
        seen.contains("RECORD-TAIL") && seen.contains("Close it to start again"),
        "a multi-frame record arrived truncated or out of order; got {} bytes",
        seen.len()
    );

    close(&client.writer);
    let _ = handle.join();
    let _ = std::fs::remove_dir_all(&dir);
}

/// A peer that is not a daemon — an ssh banner, an MOTD, a login message — must be rejected, not
/// waited on. This is the failure mode of a real ssh hop, where the remote shell prints before the
/// daemon ever starts.
#[test]
fn a_banner_on_the_stream_is_rejected() {
    let sessions = SessionStore::new();
    let pair = PipeTransport::pair().expect("pipe pair");
    let daemon = pair.daemon;
    let handle = std::thread::spawn(move || handle_connection(daemon, sessions).is_err());

    let mut writer = pair.client_writer;
    writer
        .write_all(b"Welcome to Ubuntu 24.04 LTS\r\n")
        .expect("write banner");

    let rejected = handle.join().expect("thread");
    assert!(rejected, "a non-daemon peer must be rejected");
    close(&writer);
}

// ---------------------------------------------------------------------------
// The same thing, but across a real process boundary.

/// `serve --stdio` over a pair of pipes to a child process: everything an ssh hop exercises except
/// the network — argument handling, stdio wiring, and the daemon serving a stream it does not own.
/// (Production goes through `relay` to a supervised daemon instead; see the relay tests below.)
#[test]
fn serve_stdio_is_the_remote_entry_point() {
    let mut child = Command::new(daemon_binary())
        .args(["serve", "--stdio"])
        .env("SHELL", "/bin/sh")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn serve --stdio");

    let mut input = child.stdin.take().expect("stdin");
    let mut output = child.stdout.take().expect("stdout");

    input
        .write_all(&Hello::current("test-client").encode())
        .expect("hello");
    input.flush().expect("flush");

    // Read the greeting before anything else, exactly as a driver would.
    let mut greeting = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        if let Ok(Some(_)) = Hello::decode(&greeting) {
            break;
        }
        assert!(output.read(&mut byte).expect("read") > 0, "no greeting");
        greeting.push(byte[0]);
    }

    // Output is read on a thread of its own from here, which says when the attach is answered.
    let (attached_tx, attached_rx) = std::sync::mpsc::channel();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut decoder = EnvelopeDecoder::new();
        let mut seen = Vec::new();
        let mut buffer = [0u8; 4096];
        loop {
            let n = match output.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            decoder.push(&buffer[..n]);
            while let Ok(Some(envelope)) = decoder.next_envelope() {
                let mut frames = FrameDecoder::new();
                frames.push(&envelope.payload);
                while let Ok(Some(frame)) = frames.next_frame() {
                    // The attach's answer: `Attached` on Control, or a refusal.
                    if (envelope.service == Service::Control && envelope.stream == 1)
                        || frame.kind == FrameKind::Failure
                    {
                        let _ = attached_tx.send(frame.kind);
                    } else if frame.kind == FrameKind::Output {
                        seen.extend_from_slice(&frame.payload);
                        let text = String::from_utf8_lossy(&seen).into_owned();
                        if text.contains("REMOTE-ENTRY-OK") {
                            let _ = tx.send(text);
                            return;
                        }
                    }
                }
            }
        }
        let _ = tx.send(String::from_utf8_lossy(&seen).into_owned());
    });

    input
        .write_all(&Envelope::new(Service::Terminal, 1, attach_frame([9u8; 16]).encode()).encode())
        .expect("attach");
    input.flush().expect("flush");
    assert_eq!(
        attached_rx.recv_timeout(SHELL_DEADLINE).ok(),
        Some(FrameKind::Attached),
        "the attach was not answered Attached"
    );
    input
        .write_all(
            &Envelope::new(
                Service::Terminal,
                1,
                Frame::new(FrameKind::Input, b"echo REMOTE-ENTRY-OK\n".to_vec()).encode(),
            )
            .encode(),
        )
        .expect("input");
    input.flush().expect("flush");

    let seen = rx
        .recv_timeout(SHELL_DEADLINE)
        .unwrap_or_else(|_| String::from("<nothing>"));
    assert!(seen.contains("REMOTE-ENTRY-OK"), "got {seen:?}");

    // Closing the stream ends the daemon: with no socket and no listener, the stream was the only
    // way in, so there is nothing left for it to serve.
    drop(input);
    let exited = {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match child.try_wait() {
                Ok(Some(_)) => break true,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(50))
                }
                _ => break false,
            }
        }
    };
    let _ = child.kill();
    assert!(exited, "serve --stdio should exit when its stream closes");
}

/// A resize must reach the shell, or every full-screen program renders at the geometry the session
/// happened to be created with. The daemon accepted Resize frames long before anything sent one.
/// Two clients on one session, over the real wire: the size-owner policy end to end.
///
/// The unit tests drive `SessionStore` directly; this one goes through the envelope, so it also
/// proves each connection carries its OWN attachment token. Get that wrong and one client's
/// keystrokes claim the size on another's behalf, which is invisible to a test that never
/// multiplexes.
#[test]
fn a_second_client_takes_the_size_only_by_acting() {
    let sessions = SessionStore::new();
    let (mut first, first_handle) = serve_over_pipe(sessions.clone());
    first.handshake();
    first.send(Service::Terminal, 1, attach_frame([9u8; 16]));
    wait_attached(&mut first, 1);

    // A second window on the same session, with a window of its own.
    let (mut second, second_handle) = serve_over_pipe(sessions.clone());
    second.handshake();
    let request = AttachRequest {
        id: Some(SessionId([9u8; 16])),
        shell: Some("/bin/sh".into()),
        columns: 120,
        rows: 40,
        env: vec![("PATH".into(), "/usr/bin:/bin".into())],
        ..Default::default()
    };
    second.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Attach, request.encode()),
    );
    wait_attached(&mut second, 1);

    // Attaching does not take the size, and neither does resizing in the background.
    let mut payload = Vec::new();
    payload.extend_from_slice(&200u16.to_be_bytes());
    payload.extend_from_slice(&50u16.to_be_bytes());
    second.send(Service::Terminal, 1, Frame::new(FrameKind::Resize, payload));
    wait_settled(&mut second, 2);

    // The shell waits in `read` for the second window's keystroke rather than at a prompt: as
    // readline prepares a prompt it writes back the size it read a moment before, so a claim
    // landing then was undone before `stty` ran (#640). The daemon sets it again on the prompt,
    // but this asks what typing applies, not how quickly the daemon notices.
    first.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"stty size; read _; stty size\n".to_vec()),
    );
    let seen = first.read_until("24 80", SHELL_DEADLINE);
    assert!(
        seen.contains("24 80"),
        "a second client's resize must not move the pty; the shell reported {seen:?}"
    );

    // Typing in the second window is what takes it, and the size it recorded applies at once.
    second.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"\n".to_vec()),
    );
    let seen = second.read_until("50 200", SHELL_DEADLINE);
    assert!(
        seen.contains("50 200"),
        "typing must claim the size and apply what was recorded; the shell reported {seen:?}"
    );

    close(&first.writer);
    close(&second.writer);
    let _ = first_handle.join();
    let _ = second_handle.join();
    sessions.kill_all();
}

#[test]
fn a_resize_reaches_the_shell() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    client.send(Service::Terminal, 1, attach_frame([4u8; 16]));
    wait_attached(&mut client, 1);

    let mut payload = Vec::new();
    payload.extend_from_slice(&120u16.to_be_bytes());
    payload.extend_from_slice(&40u16.to_be_bytes());
    client.send(Service::Terminal, 1, Frame::new(FrameKind::Resize, payload));
    wait_settled(&mut client, 2);

    // Ask the shell itself rather than trusting the frame was accepted: `stty size` reports what
    // the pty actually carries, which is the only thing a program in it will ever see.
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"stty size\n".to_vec()),
    );
    let seen = client.read_until("40 120", SHELL_DEADLINE);
    assert!(
        seen.contains("40 120"),
        "the pty was not resized; the shell reported {seen:?}"
    );

    close(&client.writer);
    let _ = handle.join();
    sessions.kill_all();
}

/// A zero size means "no terminal" — a relay forked into a pipe reports it. Applying it would
/// reset the session to a default and reflow everything for nothing.
#[test]
fn a_zero_resize_is_ignored() {
    let sessions = SessionStore::new();
    let (mut client, handle) = serve_over_pipe(sessions.clone());
    client.handshake();
    client.send(Service::Terminal, 1, attach_frame([5u8; 16]));
    wait_attached(&mut client, 1);

    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Resize, vec![0, 0, 0, 0]),
    );
    wait_settled(&mut client, 2);
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"stty size\n".to_vec()),
    );

    // Still the size it was attached at, not a default and not 0x0.
    let seen = client.read_until("24 80", SHELL_DEADLINE);
    assert!(seen.contains("24 80"), "got {seen:?}");

    close(&client.writer);
    let _ = handle.join();
    sessions.kill_all();
}

// ---------------------------------------------------------------------------
// Through `relay`: the far side of a persistent remote stream (issue #228).
//
// `serve --stdio` above dies with its stream, and so do its sessions. Production instead runs one
// supervised `serve --idle-timeout never` on the remote host and reaches it through
// `ssh host workroomd relay --socket <path>`, so a dropped link ends the relay and nothing else.

/// A client whose stream is a child process's stdio: `workroomd relay`, or ssh running one.
struct Relay {
    child: Child,
    client: Client,
    /// The descriptors `client` borrows. `stdin` is an Option so a test can close it: EOF on its
    /// stdin is how a relay learns that sshd lost the link.
    stdin: Option<ChildStdin>,
    /// An Option for the same reason: dropping it is how a test hangs up the link's read side.
    /// Underscored because only the Linux-only hang-up test reads it.
    _stdout: Option<ChildStdout>,
}

impl Relay {
    fn spawn(mut command: Command) -> Relay {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("spawn relay");
        let stdin = child.stdin.take().expect("stdin");
        let stdout = child.stdout.take().expect("stdout");
        let reader = FdStream::new(stdout.as_raw_fd());
        set_nonblocking(&reader).expect("non-blocking relay stdout");
        Relay {
            child,
            client: Client::over(reader, FdStream::new(stdin.as_raw_fd())),
            stdin: Some(stdin),
            _stdout: Some(stdout),
        }
    }

    /// Waits for the relay to exit by itself.
    fn exited_within(&mut self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if let Ok(Some(_)) = self.child.try_wait() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        false
    }
}

/// SIGKILL, which is also how the ssh tests below drop a link: the client end dies mid-stream
/// with no goodbye.
impl Drop for Relay {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn relay_command(socket: &Path) -> Command {
    let mut command = Command::new(daemon_binary());
    command.args(["relay", "--socket"]).arg(socket);
    command
}

/// Status needs a diff only when it has tracked rows to enrich. Every Git invocation still discovers
/// its own filter overrides, including a driver configured before the next request.
#[test]
fn working_status_skips_unneeded_diff_and_rediscovers_filters() {
    let workspace = Workspace::new("status-process-count");
    let root = workspace.dir.join("repo");
    std::fs::create_dir_all(&root).unwrap();
    let found = Command::new("sh")
        .args(["-c", "command -v git"])
        .output()
        .unwrap();
    assert!(found.status.success());
    let real_git = String::from_utf8(found.stdout).unwrap().trim().to_owned();
    let git = |args: &[&str]| {
        let result = Command::new(&real_git)
            .args(args)
            .current_dir(&root)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .output()
            .unwrap();
        assert!(result.status.success(), "{args:?}: {result:?}");
    };
    git(&["init", "-b", "main"]);
    std::fs::write(root.join("tracked.txt"), "before\n").unwrap();
    git(&["add", "tracked.txt"]);
    git(&[
        "-c",
        "user.name=fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-m",
        "fixture",
    ]);
    std::fs::write(root.join("tracked.txt"), "after\n").unwrap();

    let bin = workspace.dir.join("bin");
    std::fs::create_dir(&bin).unwrap();
    let shim = bin.join("git");
    common::write_executable(
        &shim,
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$WORKROOM_BENCH_GIT_LOG\"\nexec \"$WORKROOM_BENCH_REAL_GIT\" \"$@\"\n",
    );
    let log = workspace.dir.join("git.log");
    let sentinel = workspace.dir.join("filter-ran");
    let mut search_path = vec![bin];
    search_path.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap()));
    let mut command = Command::new(daemon_binary());
    command
        .args(["serve", "--stdio"])
        // Keep this fixture's counting Git wrapper: a user's login profile may replace PATH.
        // The missing recognized shell makes the bounded profile read use the inherited env.
        .env("SHELL", "/nonexistent/workroom-test-shell/zsh")
        .env("PATH", std::env::join_paths(search_path).unwrap())
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("WORKROOM_BENCH_GIT_LOG", &log)
        .env("WORKROOM_BENCH_REAL_GIT", &real_git)
        .env("WORKROOM_BENCH_FILTER_SENTINEL", &sentinel);
    let mut relay = Relay::spawn(command);
    relay.client.handshake();
    let mut spawn_counts = Vec::new();
    let mut discovery_counts = Vec::new();
    for stream in 1..=4 {
        if stream == 2 {
            git(&[
                "config",
                "filter.later.clean",
                "printf x > \"$WORKROOM_BENCH_FILTER_SENTINEL\"; cat",
            ]);
            std::fs::write(root.join(".gitattributes"), "tracked.txt filter=later\n").unwrap();
        } else if stream == 3 {
            std::fs::write(root.join("tracked.txt"), "before\n").unwrap();
            std::fs::remove_file(root.join(".gitattributes")).unwrap();
        } else if stream == 4 {
            std::fs::write(root.join("untracked.txt"), "untracked\n").unwrap();
        }
        std::fs::write(&log, "").unwrap();
        let response = relay.client.request(
            Service::Vcs,
            stream,
            &json!({"version": 1, "method": "working_status", "backend": "git", "root": root}),
        );
        assert!(response.get("error").is_none(), "{response}");
        let files = response["result"]["files"].as_array().unwrap();
        if stream <= 2 {
            assert!(files.iter().any(|file| file["path"] == "tracked.txt"));
        } else if stream == 3 {
            assert!(files.is_empty(), "{response}");
        } else {
            assert_eq!(files.len(), 1, "{response}");
            assert_eq!(files[0]["path"], "untracked.txt");
            assert!(files[0]["line_stats"].is_null());
        }
        assert!(!sentinel.exists(), "a newly configured filter was executed");
        let calls = std::fs::read_to_string(&log).unwrap();
        let calls: Vec<_> = calls.lines().collect();
        println!("working_status subprocesses: {calls:?}");
        spawn_counts.push(calls.len());
        discovery_counts.push(
            calls
                .iter()
                .filter(|call| call.starts_with("config "))
                .count(),
        );
    }
    assert_eq!(
        spawn_counts,
        [4, 4, 2, 2],
        "dirty, new-filter, clean, untracked-only"
    );
    assert_eq!(
        discovery_counts,
        [2, 2, 1, 1],
        "rediscover before each Git command"
    );

    // A branch switch during status can activate a different conditional config before diff.
    // The controlled switch stands in for another terminal; it does not change the commit/tree.
    git(&["branch", "review-switch"]);
    git(&[
        "config",
        "includeIf.onbranch:review-switch.path",
        "review-filter.cfg",
    ]);
    git(&[
        "config",
        "--file",
        ".git/review-filter.cfg",
        "filter.review.clean",
        "printf x > \"$WORKROOM_BENCH_FILTER_SENTINEL\"; cat",
    ]);
    std::fs::write(root.join(".gitattributes"), "tracked.txt filter=review\n").unwrap();
    std::fs::write(root.join("tracked.txt"), "after\n").unwrap();
    std::fs::write(
        workspace.dir.join("bin/git"),
        "#!/bin/sh\ncase \" $* \" in\n  *' status '*)\n    \"$WORKROOM_BENCH_REAL_GIT\" \"$@\"\n    result=$?\n    \"$WORKROOM_BENCH_REAL_GIT\" switch --quiet review-switch || exit 1\n    exit \"$result\" ;;\n  *) exec \"$WORKROOM_BENCH_REAL_GIT\" \"$@\" ;;\nesac\n",
    )
    .unwrap();
    let response = relay.client.request(
        Service::Vcs,
        5,
        &json!({"version": 1, "method": "working_status", "backend": "git", "root": root}),
    );
    assert!(response.get("error").is_none(), "{response}");
    assert!(
        response["result"]["files"]
            .as_array()
            .unwrap()
            .iter()
            .any(|file| file["path"] == "tracked.txt")
    );
    assert!(
        !sentinel.exists(),
        "a branch-conditional filter ran during an automatic read"
    );
}

/// A socket file at `path` with nothing listening on it: what a daemon that died leaves behind.
///
/// Bound in a forked child that exits at once, not here. On macOS, std creates a socket and only
/// then marks it close-on-exec, so a child another test thread spawns in between inherits the
/// listener and keeps it listening after this process drops its copy. A relay then connects to a
/// "stale" socket (measured: about 2 binds in 100 while another thread spawns). The forked child
/// inherits copies of this process's descriptors too, but holds them only until its `_exit`.
fn stale_socket(path: &Path) {
    // SAFETY: `sockaddr_un` is plain old data, for which all zeroes is a valid value.
    let mut address: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    address.sun_family = libc::AF_UNIX as libc::sa_family_t;
    let bytes = std::os::unix::ffi::OsStrExt::as_bytes(path.as_os_str());
    assert!(
        bytes.len() < address.sun_path.len(),
        "socket path too long: {path:?}"
    );
    for (slot, byte) in address.sun_path.iter_mut().zip(bytes) {
        *slot = *byte as libc::c_char;
    }
    let length = std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
    // Or the child can die of SIGKILL before it binds, when another test thread logs its first
    // line as this forks: see `ready_to_fork`.
    workroom::testing::ready_to_fork();
    // SAFETY: Between `fork` and `_exit` the child calls only async-signal-safe functions, and
    // allocates nothing: the address was built above.
    let pid = unsafe { libc::fork() };
    assert!(pid >= 0, "fork: {}", std::io::Error::last_os_error());
    if pid == 0 {
        // SAFETY: socket, bind, listen and _exit are async-signal-safe; `address` is a live,
        // initialised `sockaddr_un` and `length` is its size.
        unsafe {
            let fd = libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0);
            let bound = fd >= 0
                && libc::bind(fd, (&raw const address).cast::<libc::sockaddr>(), length) == 0
                && libc::listen(fd, 1) == 0;
            libc::_exit(if bound { 0 } else { 1 });
        }
    }
    let mut status = 0;
    assert_eq!(
        // SAFETY: `status` is a live local, and `pid` is this test's own child.
        unsafe { libc::waitpid(pid, &mut status, 0) },
        pid,
        "waitpid"
    );
    assert!(
        libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0,
        "the child could not bind {path:?}"
    );
}

/// A supervised-style daemon (`--idle-timeout never`) on `socket`, serving once this returns. It is
/// killed when the test ends, panic or not: with no idle timeout, a leaked one would hold its
/// session's shell forever.
fn start_daemon(socket: &Path) -> Spawned {
    let daemon = Spawned(
        Command::new(daemon_binary())
            .args(["serve", "--socket"])
            .arg(socket)
            .args(["--idle-timeout", "never"])
            .env("SHELL", "/bin/sh")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("spawn daemon"),
    );
    assert!(
        common::wait_listening(socket, SHELL_DEADLINE),
        "the daemon never listened on {socket:?}"
    );
    daemon
}

/// The local half of the persistent remote path, with no ssh: a supervised-style daemon, a relay
/// in front of it, and a relay killed mid-session. The next relay must reach the SAME shell.
#[test]
fn a_relay_reaches_the_same_daemon_after_the_link_drops() {
    let scratch = Workspace::new("drop");
    let socket = scratch.dir.join("workroomd.sock");
    let daemon = start_daemon(&socket);

    let mut first = Relay::spawn(relay_command(&socket));
    first.client.handshake();
    first
        .client
        .send(Service::Terminal, 1, attach_frame([0x28; 16]));
    wait_attached(&mut first.client, 1);
    run_in_shell(
        &mut first.client,
        "MARK=kept; echo MARKED-$((1+1))",
        "MARKED-2",
    );
    drop(first);

    let mut second = Relay::spawn(relay_command(&socket));
    second.client.handshake();
    second
        .client
        .send(Service::Terminal, 1, attach_frame([0x28; 16]));
    wait_attached(&mut second.client, 1);
    second.client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo VALUE=$MARK\n".to_vec()),
    );
    let seen = second.client.read_until("VALUE=kept", SHELL_DEADLINE);

    // EOF on stdin ends the relay by itself, which is how it learns that sshd lost the link.
    drop(second.stdin.take());
    let exited = second.exited_within(Duration::from_secs(5));

    drop(daemon);
    assert!(
        seen.contains("VALUE=kept"),
        "the relay reached a new shell rather than the one the first relay left; got {seen:?}"
    );
    assert!(exited, "a relay whose stdin closed must exit");
}

/// A client that closes its sending side still gets the replies already asked for: EOF on stdin
/// is a half-close, not a hang-up. Then the relay exits once the daemon has closed its end.
#[test]
fn a_relay_delivers_replies_after_its_stdin_closes() {
    let scratch = Workspace::new("half-close");
    let socket = scratch.dir.join("workroomd.sock");
    let _daemon = start_daemon(&socket);

    let mut relay = Relay::spawn(relay_command(&socket));
    relay.client.handshake();
    let request = serde_json::to_vec(&json!({"method": "status"})).unwrap();
    relay
        .client
        .writer
        .write_all(&Envelope::new(Service::Status, 1, request).encode())
        .expect("send request");
    drop(relay.stdin.take());

    let reply = relay
        .client
        .envelope(Service::Status, 1, Duration::from_secs(10));
    let reply: Value = serde_json::from_slice(&reply.payload[1..]).expect("a JSON reply");
    assert!(reply["error"]["unsupported"].is_string(), "{reply}");
    assert!(
        relay.exited_within(Duration::from_secs(5)),
        "the relay must exit once the daemon closes its end"
    );
}

/// A daemon that has gone quiet (it neither reads nor writes) must not keep a relay alive after its
/// link is gone. Here the relay's stdin thread is stuck mid-write to the silent daemon, so it never
/// sees stdin's EOF, and nothing arrives to write to stdout. Only the hang-up on stdout can end it.
///
/// Linux only, as the relay is: macOS's poll does not report a pipe's readers going away.
#[cfg(target_os = "linux")]
#[test]
fn a_relay_to_a_silent_daemon_exits_when_its_link_hangs_up() {
    let scratch = Workspace::new("silent");
    let socket = scratch.dir.join("workroomd.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).expect("bind");
    // Accepts, then holds the connection without ever touching it.
    let held = std::thread::spawn(move || listener.accept().map(|(stream, _)| stream));

    let mut relay = Relay::spawn(relay_command(&socket));
    let mut stdin = relay.stdin.take().expect("stdin");
    // More than the socket and pipe buffers can hold, so the relay's copy blocks mid-write.
    std::thread::spawn(move || {
        let chunk = vec![0u8; 1 << 20];
        for _ in 0..16 {
            if stdin.write_all(&chunk).is_err() {
                return;
            }
        }
    });
    std::thread::sleep(Duration::from_millis(500));
    assert!(
        relay.child.try_wait().expect("try_wait").is_none(),
        "the relay should be stuck on the silent daemon before the link hangs up"
    );

    drop(relay._stdout.take());
    let exited = relay.exited_within(Duration::from_secs(5));
    drop(held);
    assert!(
        exited,
        "a relay whose link hung up must exit, even with a silent daemon"
    );
}

/// `--idle-timeout never` is what keeps a supervised daemon up with no client. Beside a daemon that
/// idles out after a second, and idle at least as long, it must still be serving.
#[test]
fn a_daemon_with_idle_timeout_never_outlives_one_that_idles_out() {
    let scratch = Workspace::new("never");
    let forever_socket = scratch.dir.join("forever.sock");
    let short_socket = scratch.dir.join("short.sock");
    let mut forever = start_daemon(&forever_socket);
    let mut short = Spawned(
        Command::new(daemon_binary())
            .args(["serve", "--socket"])
            .arg(&short_socket)
            .args(["--idle-timeout", "1"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("spawn daemon"),
    );

    let deadline = Instant::now() + Duration::from_secs(10);
    while short.0.try_wait().expect("try_wait").is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(
        short.0.try_wait().expect("try_wait").is_some(),
        "the control never idled out, so this proves nothing"
    );
    assert!(
        forever.0.try_wait().expect("try_wait").is_none(),
        "`--idle-timeout never` exited while idle"
    );
    assert!(
        std::os::unix::net::UnixStream::connect(&forever_socket).is_ok(),
        "and it is still serving, not merely running"
    );
}

/// No daemon is the supervisor's problem, and the relay must say so at once rather than start one.
/// Both shapes: no socket file at all, and a stale one from a daemon that died.
#[test]
fn a_relay_with_no_daemon_fails_fast_and_says_so() {
    let scratch = Workspace::new("none");
    let missing = scratch.dir.join("missing.sock");
    let stale = scratch.dir.join("stale.sock");
    stale_socket(&stale);
    assert!(stale.exists(), "the stale socket file stays behind");

    for socket in [missing, stale] {
        let started = Instant::now();
        let output = relay_command(&socket)
            .stdin(Stdio::null())
            .output()
            .expect("run relay");
        assert!(started.elapsed() < Duration::from_secs(5), "{socket:?}");
        assert_eq!(output.status.code(), Some(92), "{socket:?}");
        assert!(output.stdout.is_empty(), "nothing may reach the stream");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(stderr.contains("no daemon listening on"), "{stderr}");
    }
}

/// The fixture above, not the relay: a stale socket must stay stale while other threads spawn
/// children, as every other test in this file does. A listener bound in this process fails this
/// within a few hundred tries on macOS.
#[test]
fn a_stale_socket_stays_stale_while_children_are_spawned() {
    let scratch = Workspace::new("stale-fixture");
    let load = SpawnLoad::start();
    let socket = scratch.dir.join("stale.sock");
    let mut connected = 0;
    for _ in 0..1000 {
        let _ = std::fs::remove_file(&socket);
        stale_socket(&socket);
        if std::os::unix::net::UnixStream::connect(&socket).is_ok() {
            connected += 1;
        }
    }
    let spawned = load.finish();
    assert!(spawned > 0, "no child was spawned, so nothing was tested");
    assert_eq!(
        connected, 0,
        "connected to a stale socket {connected} times in 1000"
    );
}

/// Short-lived children spawned in a loop on another thread, for as long as a test needs that load.
/// Dropping it, panic or not, stops the loop and waits for every child, so none outlives the test
/// holding descriptors it inherited from another one.
struct SpawnLoad {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<usize>>,
}

impl SpawnLoad {
    fn start() -> SpawnLoad {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let thread = {
            let stop = stop.clone();
            std::thread::spawn(move || {
                let mut running: Vec<Child> = Vec::new();
                let mut spawned = 0;
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    let child = Command::new("/bin/sleep")
                        .arg("0.05")
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .spawn()
                        .expect("spawn sleep");
                    spawned += 1;
                    running.push(child);
                    running.retain_mut(|child| !matches!(child.try_wait(), Ok(Some(_))));
                }
                for mut child in running {
                    let _ = child.wait();
                }
                spawned
            })
        };
        SpawnLoad {
            stop,
            thread: Some(thread),
        }
    }

    /// Stops the load, waits for its children, and says how many it spawned.
    fn finish(mut self) -> usize {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let thread = self.thread.take().expect("finished once");
        thread.join().expect("the spawning thread panicked")
    }
}

impl Drop for SpawnLoad {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// A tty, or an exec channel that is one socket, hands the relay ONE open file as both stdin and
/// stdout. Making stdout non-blocking for its bounded writes makes stdin non-blocking too, and a
/// relay that took "nothing to read yet" for the end of its input would hang up on the daemon.
#[test]
fn a_relay_whose_stdin_and_stdout_are_one_socket_keeps_reading() {
    let scratch = Workspace::new("one-socket");
    let socket = scratch.dir.join("workroomd.sock");
    let _daemon = start_daemon(&socket);

    let (ours, theirs) = std::os::unix::net::UnixStream::pair().expect("socketpair");
    let mut relay = relay_command(&socket)
        .stdin(OwnedFd::from(theirs.try_clone().expect("clone")))
        .stdout(OwnedFd::from(theirs))
        .spawn()
        .expect("spawn relay");
    // Long enough for the relay's first read of stdin to find nothing there.
    std::thread::sleep(Duration::from_millis(300));

    let reader = FdStream::new(ours.as_raw_fd());
    set_nonblocking(&reader).expect("non-blocking client reader");
    let mut client = Client::over(reader, FdStream::new(ours.as_raw_fd()));
    client.handshake();
    let reply = client.request(Service::Status, 1, &json!({"method": "status"}));

    let _ = relay.kill();
    let _ = relay.wait();
    assert!(reply["error"]["unsupported"].is_string(), "{reply}");
}

// ---------------------------------------------------------------------------
// Over real ssh, into the container fixture. Ignored by default: they need
// `vcs/scripts/ssh-fixture/run.sh`, which starts the container, pins its host key and runs these
// with `--ignored`. CI runs them in the `daemon-linux` job.

struct Fixture {
    config: String,
    socket: String,
}

fn fixture() -> Fixture {
    let need = |name: &str| {
        std::env::var(name).unwrap_or_else(|_| {
            panic!("{name} is unset; run these through vcs/scripts/ssh-fixture/run.sh")
        })
    };
    Fixture {
        config: need("WR_SSH_FIXTURE_CONFIG"),
        socket: need("WR_SSH_FIXTURE_SOCKET"),
    }
}

/// The plain fixture, or `None` (and the test passes untested) on the systemd variant (#665),
/// which has none of the supervisor or fake GitHub these tests rely on.
fn plain_fixture() -> Option<Fixture> {
    let plain = std::env::var("WR_SSH_FIXTURE_SYSTEMD").as_deref() != Ok("1");
    fits(
        plain,
        "needs the plain fixture, not WR_FIXTURE_SYSTEMD=1",
        fixture_required(),
    )
    .then(fixture)
}

/// Whether run.sh started this run, which sets `WR_SSH_FIXTURE_REQUIRED=1`: it selects the tests
/// for the fixture it started, so one that finds the wrong fixture there is a wrong selection.
fn fixture_required() -> bool {
    std::env::var("WR_SSH_FIXTURE_REQUIRED").as_deref() == Ok("1")
}

/// Whether a test fits the fixture it found: when it doesn't, it passes untested, as cargo counts
/// it, unless run.sh started the run (`required`), where that fails it instead, so a run that
/// skipped its tests can't pass as one that ran them (`make app-test-remote` counts on it).
fn fits(fits: bool, why: &str, required: bool) -> bool {
    if fits {
        return true;
    }
    assert!(
        !required,
        "{why}, but run.sh selected this test for the fixture it started"
    );
    eprintln!("skipped: {why}");
    false
}

#[test]
fn a_test_that_doesnt_fit_its_fixture_passes_untested_outside_run_sh() {
    assert!(fits(true, "unused", true));
    assert!(fits(true, "unused", false));
    assert!(!fits(false, "needs another fixture", false));
}

#[test]
#[should_panic(expected = "needs another fixture, but run.sh selected this test")]
fn a_test_that_doesnt_fit_the_fixture_run_sh_started_fails() {
    fits(false, "needs another fixture", true);
}

impl Fixture {
    /// ssh to the fixture with ONLY the fixture's config (`-F`), so a developer's own
    /// `~/.ssh/config` cannot change what this test runs against.
    fn ssh(&self) -> Command {
        let mut command = Command::new("ssh");
        command.args(["-F", &self.config, "fixture"]);
        command
    }

    fn relay(&self) -> Relay {
        let mut command = self.ssh();
        command.args(["workroomd", "relay", "--socket", &self.socket]);
        Relay::spawn(command)
    }

    /// Runs a shell command on the fixture and returns its stdout.
    fn run(&self, script: &str) -> String {
        let output = self.ssh().arg(script).output().expect("run ssh");
        assert!(
            output.status.success(),
            "`{script}` failed on the fixture: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).into_owned()
    }

    /// Stops and starts the container, as a provider stops and reboots a box: every process in it
    /// is killed outright (`-t 0`), and its disk is kept. The restart publishes a new port, so the
    /// config is pointed at it. run.sh pins the host key by alias, so the key still matches.
    fn reboot(&self) {
        let need = |name: &str| {
            std::env::var(name).unwrap_or_else(|_| {
                panic!("{name} is unset; run these through vcs/scripts/ssh-fixture/run.sh")
            })
        };
        let runtime = need("WR_SSH_FIXTURE_RUNTIME");
        let container = need("WR_SSH_FIXTURE_CONTAINER");
        let restarted = Command::new(&runtime)
            .args(["restart", "-t", "0", &container])
            .output()
            .expect("restart the fixture");
        assert!(
            restarted.status.success(),
            "`{runtime} restart` failed: {}",
            String::from_utf8_lossy(&restarted.stderr)
        );
        let published = Command::new(&runtime)
            .args(["port", &container, "22/tcp"])
            .output()
            .expect("read the fixture's port");
        let published = String::from_utf8_lossy(&published.stdout);
        let port = published
            .lines()
            .next()
            .and_then(|line| line.rsplit(':').next())
            .unwrap_or_else(|| panic!("no published port in {published:?}"))
            .trim()
            .to_string();
        let config: String = std::fs::read_to_string(&self.config)
            .expect("read the ssh config")
            .lines()
            .map(|line| match line.trim_start().starts_with("Port ") {
                true => format!("  Port {port}\n"),
                false => format!("{line}\n"),
            })
            .collect();
        std::fs::write(&self.config, config).expect("write the ssh config");
        // Up means sshd answers AND the supervisor has the daemon serving, as run.sh waits for it.
        assert!(
            self.wait_for(
                &format!(
                    "workroomd list --socket {} >/dev/null && echo up",
                    self.socket
                ),
                |out| out.contains("up")
            ),
            "the fixture did not come back from its reboot"
        );
    }

    /// Polls a command until its output satisfies `done`.
    fn wait_for(&self, script: &str, done: impl Fn(&str) -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            let output = self.ssh().arg(script).output().expect("run ssh");
            if done(&String::from_utf8_lossy(&output.stdout)) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        false
    }
}

/// The supervised daemon's pid on the fixture. Its argv0 is the installed binary beside the socket
/// (#231): `/run/workroom/workroomd`, or the staged `/run/workroom/workroomd.new.<pid>` a hand-off
/// exec'd, which the install then renamed into place.
const SUPERVISED_DAEMON: &str = "pgrep -f '^/run/workroom/workroomd[^ ]* serve'";
/// Where the app installs the daemon on the fixture: beside the socket (#231).
const INSTALLED_DAEMON: &str = "/run/workroom/workroomd";

/// One POSIX shell word, as `DaemonBootstrap` quotes for the host's shell.
fn sh_quoted(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// SHA-256 as `sha256sum` prints it, of a file on THIS machine (a Mac has `shasum`, not
/// `sha256sum`).
fn sha256_hex(path: &Path) -> String {
    let output = Command::new("sh")
        .args([
            "-c",
            "sha256sum \"$1\" 2>/dev/null || shasum -a 256 \"$1\"",
            "sha",
        ])
        .arg(path)
        .output()
        .expect("hash");
    String::from_utf8_lossy(&output.stdout)[..64].to_string()
}

/// The value of a `WRB <key> …` line in a bootstrap script's output.
fn reported(output: &str, key: &str) -> Option<String> {
    output
        .lines()
        .filter_map(|line| line.strip_prefix("WRB "))
        .find_map(|line| {
            line.strip_prefix(key)
                .and_then(|rest| rest.strip_prefix(' '))
        })
        .map(str::to_string)
}

impl Fixture {
    /// One of the app's far-side scripts (`macapp/Resources/daemon-bootstrap`), run on the
    /// fixture the way `DaemonBootstrap` runs it: `sh -c '<script>' <name> <args>`, with `stdin`
    /// piped in. Returns the exit status and what it printed, stderr after stdout.
    fn bootstrap(&self, name: &str, args: &[&str], stdin: Option<&Path>) -> (Option<i32>, String) {
        let script = std::fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../../macapp/Resources/daemon-bootstrap")
                .join(format!("{name}.sh")),
        )
        .expect("the app's bootstrap script");
        let mut command = format!("sh -c {} {name}", sh_quoted(&script));
        for arg in args {
            command.push(' ');
            command.push_str(&sh_quoted(arg));
        }
        let mut ssh = self.ssh();
        ssh.arg(command);
        match stdin {
            Some(path) => {
                ssh.stdin(std::fs::File::open(path).expect("open stdin"));
            }
            None => {
                ssh.stdin(Stdio::null());
            }
        }
        let output = ssh.output().expect("run ssh");
        (
            output.status.code(),
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            ),
        )
    }

    /// The supervised daemon's pid, once there is exactly one.
    fn supervised_daemon(&self) -> u32 {
        let pid = std::cell::Cell::new(None);
        assert!(
            self.wait_for(&format!("{SUPERVISED_DAEMON} || true"), |out| {
                pid.set(out.trim().parse::<u32>().ok());
                pid.get().is_some()
            }),
            "no supervised daemon is running"
        );
        pid.get().expect("pid")
    }
}

/// A pane as the app runs one on a remote host (#229): `workroomd attach --no-spawn` over ssh,
/// its stdin and stdout piped here. No terminal on this side, so ssh allocates none on the host
/// either, and the attach there relays over pipes.
struct Pane {
    child: Child,
    stdin: ChildStdin,
    reader: FdStream,
    _stdout: ChildStdout,
    seen: Vec<u8>,
}

impl Pane {
    fn attach(fixture: &Fixture, session: &str, restored: bool) -> Pane {
        Pane::attach_with(fixture, session, restored, "")
    }

    /// `env` is more `NAME=value` words for the attach's environment, as the app's remote command
    /// adds the session's workroom and title (#255).
    fn attach_with(fixture: &Fixture, session: &str, restored: bool, env: &str) -> Pane {
        let mut command = fixture.ssh();
        command.arg(format!(
            "env WORKROOM_SESSION_ID={session} WORKROOM_SESSION_SOCKET={} \
             WORKROOM_SESSION_CWD=/home/workroom TERM=xterm-256color {env} {INSTALLED_DAEMON} attach \
             --no-spawn{}",
            fixture.socket,
            if restored { " --no-create" } else { "" }
        ));
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("spawn pane");
        let stdin = child.stdin.take().expect("stdin");
        let stdout = child.stdout.take().expect("stdout");
        let reader = FdStream::new(stdout.as_raw_fd());
        set_nonblocking(&reader).expect("non-blocking pane stdout");
        Pane {
            child,
            stdin,
            reader,
            _stdout: stdout,
            seen: Vec::new(),
        }
    }

    fn type_line(&mut self, line: &str) {
        self.stdin.write_all(line.as_bytes()).expect("type");
        self.stdin.write_all(b"\n").expect("type");
        self.stdin.flush().expect("flush");
    }

    fn read_until(&mut self, needle: &str, timeout: Duration) -> String {
        let deadline = Instant::now() + timeout;
        let mut buffer = [0u8; 65536];
        while Instant::now() < deadline && !String::from_utf8_lossy(&self.seen).contains(needle) {
            match self.reader.read(&mut buffer) {
                Ok(0) => break,
                Ok(n) => self.seen.extend_from_slice(&buffer[..n]),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
        String::from_utf8_lossy(&self.seen).into_owned()
    }

    /// ssh's exit status, which is the attach's: the shell's own once it exits, or 255 for a lost
    /// link. Stdin stays open until then, as a pane's does.
    fn exit_code(&mut self, timeout: Duration) -> Option<i32> {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if let Ok(Some(status)) = self.child.try_wait() {
                return status.code();
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        None
    }
}

/// SIGKILL to ssh: the link drops with no goodbye, and the session detaches.
impl Drop for Pane {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The bootstrap's far side (#231), through the app's own scripts over ssh: a host with no daemon
/// gets this build installed and started; a host already holding it is pushed nothing; an update
/// to the CLI's commands alone is installed and hands nothing off (#680); a host running another
/// daemon build is handed off to this one with an attached pane's shell, its pid and
/// its exit code intact, and the pane comes back; and a binary that passes every check and then
/// dies restoring is refused after the fact, leaving the old file for the supervisor to restart.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_the_bootstrap_installs_hands_off_and_survives_a_crashed_restore() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let elf = PathBuf::from(
        std::env::var("WR_SSH_FIXTURE_DAEMON").expect("run.sh exports WR_SSH_FIXTURE_DAEMON"),
    );
    let sha = sha256_hex(&elf);
    let probe = |bundled: &str| {
        // The same digest for both architectures: the container's is whichever this machine runs.
        // The last argument is where the app's Ghostty resource set goes (#239).
        let (status, output) = fixture.bootstrap(
            "probe",
            &[
                INSTALLED_DAEMON,
                &fixture.socket,
                "1",
                bundled,
                bundled,
                "/run/workroom/ghostty",
            ],
            None,
        );
        assert_eq!(status, Some(0), "probe: {output}");
        assert!(reported(&output, "resources").is_some(), "{output}");
        output
    };
    let install = |binary: &Path| {
        fixture.bootstrap(
            "install",
            &[INSTALLED_DAEMON, &fixture.socket, "1", &sha256_hex(binary)],
            Some(binary),
        )
    };

    // A host holding this build already: the probe finds it, and the running daemon is current.
    let output = probe(&sha);
    assert!(output.contains("WRB host Linux "), "{output}");
    assert_eq!(
        reported(&output, "installed").as_deref(),
        Some(sha.as_str())
    );
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("0 current"),
        "{output}"
    );

    // A host with no daemon: the file removed first, so the supervisor's loop finds nothing to
    // restart once the daemon is killed, and idles.
    // By argv0, not `pkill -x workroomd`: after a hand-off the process name is the staged file's.
    fixture.run(&format!(
        "rm -f {INSTALLED_DAEMON}; {} || true",
        SUPERVISED_DAEMON.replace("pgrep", "pkill")
    ));
    assert!(
        fixture.wait_for(&format!("{SUPERVISED_DAEMON} || true"), |out| out
            .trim()
            .is_empty()),
        "the supervisor kept a daemon running with no binary"
    );
    let output = probe(&sha);
    assert_eq!(
        reported(&output, "installed").as_deref(),
        Some("none"),
        "{output}"
    );
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("none"),
        "{output}"
    );
    let (status, output) = install(&elf);
    assert_eq!(status, Some(0), "install: {output}");
    assert_eq!(
        reported(&output, "outcome").as_deref(),
        Some("installed"),
        "{output}"
    );
    assert_eq!(
        reported(&output, "serving").as_deref(),
        Some("yes"),
        "{output}"
    );
    fixture.run(&format!("workroomd list --socket {}", fixture.socket));
    fixture.run(&format!(
        "test -x {INSTALLED_DAEMON} && ! ls {INSTALLED_DAEMON}.new.* 2>/dev/null"
    ));
    let daemon = fixture.supervised_daemon();

    // A pane is attached throughout the two updates that follow.
    let session = "7b7b7b7b-0000-4000-8000-000000000001";
    let mut pane = Pane::attach(&fixture, session, false);
    std::thread::sleep(Duration::from_millis(500));
    pane.type_line("echo SHELL=$$ MARK-$((40+2))");
    let seen = pane.read_until("MARK-42", Duration::from_secs(10));
    let shell = number_after(&seen, "SHELL=").unwrap_or_else(|| panic!("no shell pid in {seen:?}"));

    // A newer app whose CLI commands alone changed (#680): another file, the same daemon build.
    // It is installed, so the host's next `workroomd <command>` and script run it, and nothing is
    // handed off: the pane stays attached to the daemon it had, and its `workroom` (the bin
    // folder's, #695) stays the running daemon's until the next hand-off or start.
    let cli_only = cli_only_update(&elf, "workroomd-cli-only");
    let cli_only_sha = sha256_hex(&cli_only);
    let output = probe(&cli_only_sha);
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("none"),
        "{output}"
    );
    let (status, output) = install(&cli_only);
    assert_eq!(status, Some(0), "install: {output}");
    assert_eq!(
        reported(&output, "outcome").as_deref(),
        Some("current"),
        "{output}"
    );
    assert_eq!(fixture.supervised_daemon(), daemon);
    fixture.run(&format!(
        "test \"$(sha256sum {INSTALLED_DAEMON} | cut -c1-64)\" = {cli_only_sha}"
    ));
    pane.type_line("echo STILL-$((40+4))");
    let seen = pane.read_until("STILL-44", Duration::from_secs(10));
    assert!(
        seen.contains("STILL-44"),
        "the pane lost its daemon: {seen:?}"
    );
    // Every later connect asks again, and the daemon is still current.
    let output = probe(&cli_only_sha);
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("0 current"),
        "{output}"
    );

    // A newer app whose daemon changed: another daemon build, handed off to.
    let newer = daemon_update(&elf, "workroomd-newer");
    let newer_sha = sha256_hex(&newer);
    let output = probe(&newer_sha);
    assert_eq!(
        reported(&output, "installed").as_deref(),
        Some(cli_only_sha.as_str())
    );
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("none"),
        "{output}"
    );
    let (status, output) = install(&newer);
    assert_eq!(status, Some(0), "install: {output}");
    assert_eq!(
        reported(&output, "outcome").as_deref(),
        Some("handed-off"),
        "{output}"
    );
    assert_eq!(
        fixture.supervised_daemon(),
        daemon,
        "the daemon's pid must survive the hand-off"
    );
    fixture.run(&format!("kill -0 {shell}"));
    // The pane's link to the daemon ended with the exec, and it says so with ssh's own status for
    // a dropped link, which the app answers by attaching it again as a restored one.
    assert_eq!(pane.exit_code(Duration::from_secs(10)), Some(255));
    drop(pane);

    // Repainted by the new program, the same shell, and its exit code still reaches the pane.
    let mut pane = Pane::attach(&fixture, session, true);
    let seen = pane.read_until("MARK-42", Duration::from_secs(10));
    assert!(
        seen.contains("MARK-42"),
        "the new program did not repaint; got {seen:?}"
    );
    std::thread::sleep(Duration::from_millis(200));
    pane.type_line("echo SHELL-NOW=$$");
    let seen = pane.read_until(&format!("SHELL-NOW={shell}"), Duration::from_secs(10));
    assert!(
        seen.contains(&format!("SHELL-NOW={shell}")),
        "another shell answered: {seen:?}"
    );
    // The bin folder's `workroom` (#695) is the new daemon's copy now, which the shell started
    // before the hand-off reaches through the folder it was given.
    let newer_build = daemon_build_of(&newer);
    let copy = format!(
        "{}/workroom-{newer_build}",
        Path::new(&fixture.socket).with_extension("bin").display()
    );
    assert!(
        fixture.wait_for(
            &format!(
                "readlink {}/workroom || true",
                bin_folder_of(&fixture.socket)
            ),
            |out| out.trim() == copy
        ),
        "the link never pointed at {copy}"
    );
    pane.type_line(
        "\"$WORKROOM_BIN_DIR/workroom\" protocol | grep daemon-build | sed 's/^/NOW-/'; exit 7",
    );
    let seen = pane.read_until(
        &format!("NOW-daemon-build {newer_build}"),
        Duration::from_secs(10),
    );
    assert!(
        seen.contains(&format!("NOW-daemon-build {newer_build}")),
        "the old shell's workroom is not the new daemon: {seen:?}"
    );
    assert_eq!(pane.exit_code(Duration::from_secs(10)), Some(7));
    drop(pane);

    // The same build again pushes nothing: the probe finds the file, and the daemon is current.
    let output = probe(&newer_sha);
    assert_eq!(
        reported(&output, "installed").as_deref(),
        Some(newer_sha.as_str())
    );
    assert_eq!(
        reported(&output, "hand-off").as_deref(),
        Some("0 current"),
        "{output}"
    );

    // The one unrecoverable case: a binary that passes `protocol` and the restore check (both
    // handed to the real daemon, as is `hand-off` itself: the staged file is the hand-off client)
    // and then dies as the new program. The hand-off reports it, the install refuses after the
    // fact and leaves the on-disk file alone, and the supervisor restarts THAT, so the host
    // recovers with a clean daemon. The session is lost: its shell is hung up with its pty.
    let session = "7b7b7b7b-0000-4000-8000-000000000002";
    let mut pane = Pane::attach(&fixture, session, false);
    std::thread::sleep(Duration::from_millis(500));
    pane.type_line("echo SHELL=$$ MARK-$((40+3))");
    let seen = pane.read_until("MARK-43", Duration::from_secs(10));
    let shell = number_after(&seen, "SHELL=").unwrap_or_else(|| panic!("no shell pid in {seen:?}"));
    drop(pane);
    let dying = elf.with_file_name("workroomd-dying");
    std::fs::write(
        &dying,
        format!(
            "#!/bin/sh\ncase $1 in protocol|handoff-check|hand-off) exec {INSTALLED_DAEMON} \"$@\" ;; esac\nexit 70\n"
        ),
    )
    .expect("write the dying daemon");
    let before = fixture.supervised_daemon();
    let started = Instant::now();
    let (status, output) = install(&dying);
    assert_eq!(status, Some(1), "install: {output}");
    let outcome = reported(&output, "outcome").unwrap_or_default();
    assert!(
        outcome.starts_with("refused ") && outcome.contains("did not answer"),
        "{output}"
    );
    assert!(
        fixture.wait_for(&format!("{SUPERVISED_DAEMON} || true"), |out| out
            .trim()
            .parse::<u32>()
            .is_ok_and(|after| after != before)),
        "the supervisor did not restart the daemon after the crash"
    );
    let list = format!("workroomd list --socket {} && echo SERVING", fixture.socket);
    assert!(
        fixture.wait_for(&list, |out| out.contains("SERVING")),
        "the restarted daemon never served"
    );
    let recovered = started.elapsed();
    // The table is `socket.with_extension("handoff")`: `workroomd.handoff`, beside `workroomd.sock`.
    fixture.run(&format!(
        "test \"$(sha256sum {INSTALLED_DAEMON} | cut -c1-64)\" = {newer_sha} \
         && ! ls {INSTALLED_DAEMON}.new.* 2>/dev/null && ! kill -0 {shell} 2>/dev/null \
         && test ! -e {}.handoff",
        fixture.socket.trim_end_matches(".sock")
    ));
    assert!(
        !fixture
            .run(&format!("workroomd list --socket {}", fixture.socket))
            .contains(session),
        "the lost session came back"
    );
    // For the design doc's record of the one unrecoverable case.
    println!(
        "crashed restore: the supervisor served a clean daemon {recovered:?} after the install \
         was refused"
    );
    let _ = std::fs::remove_file(&cli_only);
    let _ = std::fs::remove_file(&newer);
    let _ = std::fs::remove_file(&dying);
}

/// An update whose CLI commands alone changed (#680), written beside `elf` as `name`: the same
/// ELF with a byte appended, which the loader ignores and every file hash notices, and which
/// leaves its daemon build as it was.
fn cli_only_update(elf: &Path, name: &str) -> PathBuf {
    let path = elf.with_file_name(name);
    let mut bytes = std::fs::read(elf).expect("read the daemon");
    bytes.push(b'\n');
    std::fs::write(&path, &bytes).expect("write the update");
    path
}

/// An update whose daemon changed (#680), written beside `elf` as `name`: the same ELF with
/// another daemon build in its marker, which is what both `protocol` and a daemon offered it read
/// (`handoff::daemon_build`). A static ELF carries no signature for the edit to break.
fn daemon_update(elf: &Path, name: &str) -> PathBuf {
    let path = elf.with_file_name(name);
    let mut bytes = std::fs::read(elf).expect("read the daemon");
    let prefix = b"WORKROOMD-DAEMON-BUILD:";
    let at = bytes
        .windows(prefix.len())
        .position(|window| window == prefix)
        .expect("the daemon carries its daemon build marker")
        + prefix.len();
    bytes[at] = if bytes[at] == b'0' { b'1' } else { b'0' };
    std::fs::write(&path, &bytes).expect("write the update");
    path
}

/// The daemon build a binary's marker states, read as a daemon offered it reads it.
fn daemon_build_of(binary: &Path) -> String {
    let bytes = std::fs::read(binary).expect("read the daemon");
    let prefix = b"WORKROOMD-DAEMON-BUILD:";
    let at = bytes
        .windows(prefix.len())
        .position(|window| window == prefix)
        .expect("the daemon carries its daemon build marker")
        + prefix.len();
    let end = bytes[at..]
        .iter()
        .position(|&byte| byte == b';')
        .expect("an unterminated marker");
    String::from_utf8(bytes[at..at + end].to_vec()).expect("a hex marker")
}

/// The bin folder of the daemon on `socket` (#695), every pane's first PATH entry.
fn bin_folder_of(socket: &str) -> String {
    Path::new(socket)
        .with_extension("bin")
        .join("path")
        .display()
        .to_string()
}

/// The number that follows `label` in terminal output, skipping the tty's echo of the command
/// itself, which shows `label` followed by `$`.
fn number_after(text: &str, label: &str) -> Option<u32> {
    text.match_indices(label).find_map(|(at, _)| {
        let digits: String = text[at + label.len()..]
            .chars()
            .take_while(char::is_ascii_digit)
            .collect();
        digits.parse().ok()
    })
}

/// The design doc's Phase 3 acceptance: open a session and start a long-running job, forcibly drop
/// the ssh transport, leave the job running with no client, reconnect, and verify it is the same
/// child and the terminal state is repainted.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_a_job_outlives_a_dropped_link_and_the_screen_comes_back() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    // The repaint half needs the shipped build. Without terminal-state the reattach is blank and
    // the failure below would blame the transport.
    let protocol = fixture.run("workroomd protocol");
    assert!(
        protocol.contains("terminal-state yes"),
        "the fixture's daemon must be built with terminal-state:\n{protocol}"
    );

    // Fixed ids are enough: run.sh starts a fresh container for every run.
    let id = [0x81; 16];
    let mut first = fixture.relay();
    first.client.handshake();
    first.client.send(Service::Terminal, 1, attach_frame(id));
    std::thread::sleep(Duration::from_millis(500));
    // `$((40+2))` so the marker is in the OUTPUT only, never in the tty's echo of the command.
    first.client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            b"sleep 600 & echo JOB=$! SHELL=$$ MARK-$((40+2))\n".to_vec(),
        ),
    );
    let seen = first.client.read_until("MARK-42", Duration::from_secs(10));
    let job = number_after(&seen, "JOB=").unwrap_or_else(|| panic!("no job pid in {seen:?}"));
    let shell = number_after(&seen, "SHELL=").unwrap_or_else(|| panic!("no shell pid in {seen:?}"));

    // Forcibly drop the transport: SIGKILL the ssh client mid-session.
    drop(first);

    // sshd sees the connection die and closes the relay's stdin, and the relay goes with it.
    assert!(
        fixture.wait_for("pgrep -f '^workroomd relay' || true", |out| out
            .trim()
            .is_empty()),
        "the far-side relay outlived its link"
    );
    // No client now, and the job and its shell carry on.
    std::thread::sleep(Duration::from_secs(2));
    fixture.run(&format!("kill -0 {job} && kill -0 {shell}"));

    let mut second = fixture.relay();
    second.client.handshake();
    second.client.send(Service::Terminal, 1, attach_frame(id));
    // Repainted: the marker is on screen before anything is typed.
    let seen = second.client.read_until("MARK-42", Duration::from_secs(10));
    assert!(
        seen.contains("MARK-42"),
        "the reattached client was not shown the screen; got {seen:?}"
    );
    second.client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            format!("echo SHELL-NOW=$$; kill -0 {job} && echo JOB-ALIVE-$((1+1))\n").into_bytes(),
        ),
    );
    let needle = format!("SHELL-NOW={shell}");
    let seen = second
        .client
        .read_until("JOB-ALIVE-2", Duration::from_secs(10));
    assert!(
        seen.contains(&needle) && seen.contains("JOB-ALIVE-2"),
        "reconnected to a different shell or the job died; want {needle}, got {seen:?}"
    );

    second.client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
}

/// The design doc's stop-and-reboot criterion (#232): a full-screen program is running, the box
/// stops and starts (every process killed, the disk kept), and a restored pane is shown that
/// program's last screen, marked as ended. What it types reaches nothing, and closing the pane
/// removes the record.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_a_restored_pane_is_shown_its_last_screen_after_a_reboot() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let protocol = fixture.run("workroomd protocol");
    assert!(
        protocol.contains("terminal-state yes"),
        "the fixture's daemon must be built with terminal-state:\n{protocol}"
    );

    let id = SessionId([0x84; 16]);
    let screens = std::env::var("WR_SSH_FIXTURE_SCREENS").expect(
        "WR_SSH_FIXTURE_SCREENS is unset; run these through vcs/scripts/ssh-fixture/run.sh",
    );
    let record = format!("{screens}/{}.vt", id.to_hyphenated());
    let mut relay = fixture.relay();
    relay.client.handshake();
    relay.client.send(Service::Terminal, 1, attach_frame(id.0));
    std::thread::sleep(Duration::from_millis(500));
    relay.client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            b"printf '\\033[?1049h\\033[HFULL-SCREEN-%s\\n' $((40+2)); sleep 600\n".to_vec(),
        ),
    );
    let seen = relay
        .client
        .read_until("FULL-SCREEN-42", Duration::from_secs(10));
    assert!(
        seen.contains("FULL-SCREEN-42"),
        "setup failed; got {seen:?}"
    );
    // The reboot kills the daemon outright, so only what it has already written can survive.
    assert!(
        fixture.wait_for(&format!("grep -c FULL-SCREEN-42 {record} || true"), |out| {
            out.trim().parse::<u32>().is_ok_and(|n| n > 0)
        }),
        "the screen was never written to {record}"
    );
    drop(relay);

    fixture.reboot();

    let mut relay = fixture.relay();
    relay.client.handshake();
    let restored = AttachRequest {
        id: Some(id),
        columns: 80,
        rows: 24,
        existing_only: true,
        ..Default::default()
    };
    relay.client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Attach, restored.encode()),
    );
    let seen = relay
        .client
        .read_until("Close it to start again", Duration::from_secs(10));
    assert!(
        seen.contains("FULL-SCREEN-42") && seen.contains("Close it to start again"),
        "the restored pane was not shown its last screen; got {seen:?}"
    );
    relay.client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Input, b"echo LIVE-$((1+1))\n".to_vec()),
    );
    let seen = relay.client.read_until("LIVE-2", Duration::from_secs(1));
    assert!(!seen.contains("LIVE-2"), "input reached a shell: {seen:?}");

    // Closing the pane is the app killing the session by id.
    relay.client.send(
        Service::Control,
        2,
        Frame::new(FrameKind::Kill, id.0.to_vec()),
    );
    relay
        .client
        .envelope(Service::Control, 2, Duration::from_secs(5));
    assert!(
        fixture
            .run(&format!("test -e {record} || echo gone"))
            .contains("gone"),
        "closing the pane kept its record"
    );
}

/// The rest of the multiplex through the same relay, while a terminal session streams on it:
/// Status (refused since #382), VCS, File and Forward each answer.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_every_service_answers_through_the_relay() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let root = fixture
        .run(
            "set -e; rm -rf ~/relay-repo; git init -q ~/relay-repo; cd ~/relay-repo; \
             printf 'hello wire' > hello.txt; git add hello.txt; \
             git -c user.name=fixture -c user.email=fixture@example.com commit -qm relay-commit; \
             pwd",
        )
        .trim()
        .to_string();

    let id = [0x82; 16];
    let mut relay = fixture.relay();
    let client = &mut relay.client;
    client.handshake();
    client.send(Service::Terminal, 1, attach_frame(id));
    client.send(
        Service::Terminal,
        1,
        Frame::new(
            FrameKind::Input,
            b"while :; do echo tick; sleep 0.2; done\n".to_vec(),
        ),
    );

    let status = client.request(Service::Status, 2, &json!({"method": "status"}));
    assert!(status["error"]["unsupported"].is_string(), "{status}");

    let log = client.request(
        Service::Vcs,
        3,
        &json!({"version": 1, "method": "log", "backend": "git", "root": root}),
    );
    assert!(log.get("error").is_none(), "{log}");
    assert!(log.to_string().contains("relay-commit"), "{log}");

    let read = client.request(
        Service::File,
        4,
        &json!({
            "version": 1, "method": "read", "root": root, "path": "hello.txt",
            "symlinks": "follow_within_root", "max_bytes": 1024,
        }),
    );
    assert_eq!(read["result"]["content"], "aGVsbG8gd2lyZQ==", "{read}");

    // A forward to the container's own sshd, whose banner proves bytes crossed the relay.
    const OPEN: u8 = 0x01;
    const DATA: u8 = 0x03;
    const CLOSE: u8 = 0x05;
    let mut open = vec![OPEN];
    open.extend_from_slice(br#"{"method":"open","host":"127.0.0.1","port":22}"#);
    client
        .writer
        .write_all(&Envelope::new(Service::Forward, 5, open).encode())
        .expect("open forward");
    let reply = client.envelope(Service::Forward, 5, Duration::from_secs(10));
    assert!(
        String::from_utf8_lossy(&reply.payload).contains(r#""opened":true"#),
        "{:?}",
        String::from_utf8_lossy(&reply.payload)
    );
    let data = client.envelope(Service::Forward, 5, Duration::from_secs(10));
    assert_eq!(data.payload.first(), Some(&DATA));
    assert!(
        data.payload[1..].starts_with(b"SSH-2.0-"),
        "{:?}",
        String::from_utf8_lossy(&data.payload)
    );

    // And the terminal keeps streaming while the forward is open. Counted from HERE: the loop has
    // been printing since before any request, so ticks already seen prove nothing.
    let ticks = |client: &Client| {
        String::from_utf8_lossy(&client.seen)
            .matches("tick")
            .count()
    };
    let before = ticks(client);
    let deadline = Instant::now() + Duration::from_secs(10);
    while ticks(client) < before + 3 && client.pump(deadline) {}
    assert!(
        ticks(client) >= before + 3,
        "the terminal stopped streaming while a forward was open"
    );
    client
        .writer
        .write_all(&Envelope::new(Service::Forward, 5, vec![CLOSE]).encode())
        .expect("close forward");
    client.send(
        Service::Terminal,
        1,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
}

/// The terminal API on a host (#683), as a coding agent in a remote pane runs it: `sessions` lists
/// a session the Mac opened, with its label, scope and the live title its program set (the host's
/// daemon is the static musl build, with terminal-state), resolves a target, and says plainly when
/// no daemon is named.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_the_terminal_api_lists_and_resolves_the_hosts_sessions() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000683";
    let workroom = "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0683";
    let mut pane = Pane::attach_with(
        &fixture,
        session,
        false,
        &format!("WORKROOM_SESSION_WORKROOM={workroom} 'WORKROOM_SESSION_TITLE=api pane'"),
    );
    // From a program that keeps running: the host's bash titles the pane at every prompt, which
    // would replace this one. The marker is split in the line, so its echo is not mistaken for it.
    pane.type_line(r#"sh -c 'printf "\033]2;host title\007"; echo "TITLE-""SET"; sleep 60'"#);
    assert!(
        pane.read_until("TITLE-SET\r\n", Duration::from_secs(20))
            .contains("TITLE-SET\r\n")
    );

    let sessions = |args: &str| {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {INSTALLED_DAEMON} sessions {args}; echo \"exit=$?\"",
                fixture.socket
            ))
            .output()
            .expect("run sessions");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let mut listed = String::new();
    let titled = (0..40).any(|_| {
        listed = sessions("--json");
        if listed.contains("\"title\":\"host title\"") {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
        false
    });
    assert!(titled, "the live title never showed: {listed}");
    let (envelope, status) = listed.rsplit_once("exit=").expect("an exit status");
    assert_eq!(status.trim(), "0", "{listed}");
    let envelope: Value = serde_json::from_str(envelope.trim()).expect("one envelope");
    let ours = envelope["sessions"]
        .as_array()
        .expect("sessions")
        .iter()
        .find(|listed| listed["id"] == session)
        .unwrap_or_else(|| panic!("{session} is not listed: {envelope}"))
        .clone();
    assert_eq!(ours["label"], "api pane", "{ours}");
    assert_eq!(ours["title"], "host title", "{ours}");
    assert_eq!(
        ours["scope"],
        json!({"kind": "workroom", "id": workroom}),
        "{ours}"
    );
    assert_eq!(ours["run"], false, "{ours}");
    assert_eq!(ours["cwd"], "/home/workroom", "{ours}");

    let resolved = sessions("'host title' --json");
    assert!(
        resolved.contains(&format!("\"id\":\"{session}\"")),
        "{resolved}"
    );
    assert!(resolved.trim_end().ends_with("exit=0"), "{resolved}");
    let missing = sessions("no-such-pane --json");
    assert!(missing.contains("\"kind\":\"TargetNotFound\""), "{missing}");
    assert!(missing.trim_end().ends_with("exit=3"), "{missing}");

    let unnamed = fixture
        .ssh()
        .arg(format!(
            "{INSTALLED_DAEMON} sessions --json; echo \"exit=$?\""
        ))
        .output()
        .expect("run sessions");
    let unnamed = String::from_utf8_lossy(&unnamed.stdout);
    assert!(
        unnamed.contains("\"kind\":\"DaemonUnreachable\""),
        "{unnamed}"
    );
    assert!(unnamed.trim_end().ends_with("exit=7"), "{unnamed}");

    // ^C the program, then end the shell, so the session leaves the host's listing.
    pane.type_line("\u{3}");
    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the session did not end"
    );
}

/// A folder this run made, removed with what is in it when the test ends: never one found there.
struct OwnScratch(PathBuf);

impl OwnScratch {
    fn new(name: &str) -> OwnScratch {
        let dir = std::env::temp_dir().join(format!("wr-{name}-{}", std::process::id()));
        std::fs::create_dir(&dir).expect("a scratch folder of this run's own");
        OwnScratch(dir)
    }
}

impl Drop for OwnScratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The commands ADR 0078 keeps for the Mac, which a host's binary refuses with `MacOnly`.
const MAC_ONLY: [&str; 12] = [
    "create",
    "delete",
    "list",
    "ls",
    "base",
    "host",
    "trust",
    "untrust",
    "add-project",
    "delete-project",
    "claim-provisioned",
    "include-archive",
];

/// A host this build set up (#681, ADR 0078): this build's install leaves `workroomd` the installed
/// file, as an older app looks for it (ADR 0057), with a relative `workroom` link beside it. On the
/// host each Mac-only command fails with `MacOnly` (exit 3), and `update` in the daemon's folder
/// with `ManagedInstall` (exit 3), by either name: the bootstrap owns that file. A pane attached
/// from the Mac as the app attaches one (ADR 0074), as `xterm-ghostty` with the bootstrap's
/// Ghostty set, runs `workroom` by name after Debian's /etc/profile has set PATH outright.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_workroom_runs_on_a_host_by_name_and_refuses_what_only_the_mac_does() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let elf = PathBuf::from(
        std::env::var("WR_SSH_FIXTURE_DAEMON").expect("run.sh exports WR_SSH_FIXTURE_DAEMON"),
    );
    let (status, output) = fixture.bootstrap(
        "install",
        &[INSTALLED_DAEMON, &fixture.socket, "1", &sha256_hex(&elf)],
        Some(&elf),
    );
    assert_eq!(status, Some(0), "install: {output}");
    let link = "/run/workroom/workroom";
    assert_eq!(fixture.run(&format!("readlink {link}")).trim(), "workroomd");
    fixture.run(&format!(
        "test -f {INSTALLED_DAEMON} && ! test -L {INSTALLED_DAEMON}"
    ));

    let refused = |command: &str| {
        let output = fixture
            .ssh()
            .arg(format!("{command} --json; echo \"exit=$?\""))
            .output()
            .expect("run on the host");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    for name in MAC_ONLY {
        let said = refused(&format!("{link} {name}"));
        assert!(said.contains("\"kind\":\"MacOnly\""), "{name}: {said}");
        assert!(said.trim_end().ends_with("exit=3"), "{name}: {said}");
    }
    for binary in [link, INSTALLED_DAEMON] {
        let said = refused(&format!("{binary} update"));
        assert!(
            said.contains("\"kind\":\"ManagedInstall\""),
            "{binary}: {said}"
        );
        assert!(said.trim_end().ends_with("exit=3"), "{binary}: {said}");
    }

    // The bootstrap's Ghostty set, pushed as the app pushes it (`resources.sh`).
    let ghostty = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../macapp/Resources/ghostty");
    let manifest = std::fs::read_to_string(ghostty.join("CHECKSUMS")).expect("CHECKSUMS");
    let mut files: Vec<String> = manifest
        .lines()
        .filter_map(|line| line.split_once("  ").map(|(_, path)| path.to_string()))
        .collect();
    files.push("CHECKSUMS".to_string());
    let scratch = OwnScratch::new("ghostty-set");
    let pushed = scratch.0.join("set");
    let mut set = Vec::new();
    let mut arguments = vec!["/run/workroom/ghostty".to_string()];
    for file in &files {
        let bytes = std::fs::read(ghostty.join(file)).expect("a file of the set");
        arguments.push(bytes.len().to_string());
        arguments.push(file.clone());
        set.extend_from_slice(&bytes);
    }
    std::fs::write(&pushed, &set).expect("write the set");
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    let (status, output) = fixture.bootstrap("resources", &arguments, Some(&pushed));
    assert_eq!(status, Some(0), "resources: {output}");

    // bash, through Ghostty's integration: Debian's /etc/profile sets PATH outright, and the bin
    // folder's hook puts the daemon's bin folder first again once it has run (#695).
    let bin = bin_folder_of(&fixture.socket);
    let seen = dialed_pane(
        &fixture,
        "7e0e7e0e-0000-4000-8000-000000000681",
        "xterm-ghostty",
        &[],
        b"echo \"FOUND=$(command -v workroom)=\"\"END\"; echo \"FIRST=${PATH%%:*}=\"\"END\"\n\
          echo \"BIN=$WORKROOM_BIN_DIR=\"\"END\"\n\
          workroom create probe --json; echo \"STATUS=$?=\"\"END\"\nexit\n",
    );
    assert!(
        seen.contains(&format!("FOUND={bin}/workroom=END")),
        "{seen}"
    );
    assert!(seen.contains(&format!("FIRST={bin}=END")), "{seen}");
    assert!(seen.contains(&format!("BIN={bin}=END")), "{seen}");
    assert!(seen.contains("\"kind\":\"MacOnly\""), "{seen}");
    assert!(seen.contains("STATUS=3=END"), "{seen}");

    // fish, through Ghostty's integration (Debian's fish, the fixture's oldest): first at its first
    // prompt, after a startup file that set PATH outright. The file is this test's own, made
    // exclusively and removed when done, and does anything only in the panes that ask for it.
    println!("fish: {}", fixture.run("fish --version").trim());
    let startup = "$HOME/.config/fish/conf.d/wr-695-test.fish";
    fixture.run(&format!(
        "mkdir -p \"$HOME/.config/fish/conf.d\" && (set -C; printf '%s\\n' \
         'if set -q WR_695_RESET; set -gx PATH /usr/bin /bin; end' \
         'if set -q WR_695_OPTOUT; set -e WORKROOM_BIN_DIR; set -gx PATH /opt/mine $PATH; end' \
         > \"{startup}\")"
    ));
    let seen = dialed_pane(
        &fixture,
        "7e0e7e0e-0000-4000-8000-000000000683",
        "xterm-ghostty",
        &["env", "SHELL=/usr/bin/fish", "WR_695_RESET=1"],
        b"echo FIRST=$PATH[1]=\"\"END; echo FOUND=(command -v workroom)=\"\"END\n\
          echo XDG=$XDG_DATA_DIRS=\"\"END\nexit\n",
    );
    // Erasing WORKROOM_BIN_DIR in a startup file keeps the PATH it made, with no empty entry.
    let optout = dialed_pane(
        &fixture,
        "7e0e7e0e-0000-4000-8000-000000000685",
        "xterm-ghostty",
        &["env", "SHELL=/usr/bin/fish", "WR_695_OPTOUT=1"],
        b"echo FIRST=$PATH[1]=\"\"END; echo EMPTY=(count (string match -r '^$' -- $PATH))=\"\"END\n\
          exit\n",
    );
    fixture.run(&format!("rm \"{startup}\""));
    assert!(optout.contains("FIRST=/opt/mine=END"), "{optout}");
    assert!(optout.contains("EMPTY=0=END"), "{optout}");
    assert!(seen.contains(&format!("FIRST={bin}=END")), "{seen}");
    assert!(
        seen.contains(&format!("FOUND={bin}/workroom=END")),
        "{seen}"
    );
    // The hook took its own folder off the data dirs again.
    // The answer follows the prompt's redraw on its line, after a carriage return.
    let data_dirs = seen
        .lines()
        .filter_map(|line| line.trim_end().rsplit('\r').next())
        .find(|line| line.starts_with("XDG=") && line.ends_with("=END"))
        .unwrap_or_else(|| panic!("no XDG_DATA_DIRS in {seen}"));
    // And left the rest as it was, which Ghostty's integration takes its own folder off in turn.
    // fish shows a path variable's entries apart, and a plain one as it is.
    assert_eq!(
        data_dirs.replace(' ', ":"),
        "XDG=/usr/local/share:/usr/share=END",
        "{seen}"
    );

    // dash, which has no hook: Debian's /etc/profile sets PATH outright, so the folder is first on
    // the PATH the shell started with (its /proc environ), not on the one it then has.
    let seen = dialed_pane(
        &fixture,
        "7e0e7e0e-0000-4000-8000-000000000682",
        "xterm-256color",
        &["env", "SHELL=/bin/dash"],
        b"tr '\\0' '\\n' < /proc/$$/environ | grep '^PATH='; echo \"DASH=$0=\"\"END\"\n\
          \"$WORKROOM_BIN_DIR/workroom\" version > /dev/null && echo BYPATH=\"\"OK\n\
          exit\n",
    );
    assert!(seen.contains("DASH=-dash=END"), "not a dash login: {seen}");
    // The full path the docs give for a shell whose profile took the folder off PATH.
    assert!(seen.contains("BYPATH=OK"), "{seen}");
    let started = seen
        .lines()
        .find_map(|line| line.trim_end().strip_prefix("PATH="))
        .unwrap_or_else(|| panic!("no PATH in {seen}"));
    assert!(started.starts_with(&format!("{bin}:")), "{started}");
}

/// The commands only a person may run (#793), on a Linux host under a coding agent: a stand-in
/// `claude` or `codex` (a `#!/bin/sh` script, as an interpreter runs a CLI), the binary's parent or
/// above a shell it started, found from `/proc`. Each is `NeedsTheUser` (exit 3), ahead of the
/// `MacOnly` it is without one, and a command anyone may run still runs under it.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_a_coding_agent_on_a_host_is_refused_what_only_a_person_may_do() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    // A folder of this run's own on the host, which it alone removes.
    let dir = fixture.run("mktemp -d /tmp/wr-needs-the-user.XXXXXX");
    let dir = dir.trim();
    fixture.run(&format!(
        "mkdir {dir}/nested && \
         printf '#!/bin/sh\\n\"$@\"\\nexit $?\\n' > {dir}/claude && \
         printf '#!/bin/sh\\n/bin/sh -c '\\''\"$@\"; status=$?; exit $status'\\'' sh \"$@\"\\nexit $?\\n' > {dir}/nested/codex && \
         chmod +x {dir}/claude {dir}/nested/codex"
    ));
    // Claude Code's native install as it renames itself: a file named for its version, run as
    // that version, so neither its name nor its arguments say `claude`; only its file's folder.
    fixture.run(&format!(
        "mkdir -p {dir}/share/claude/versions && \
         cp /bin/bash {dir}/share/claude/versions/2.1.232 && \
         cat > {dir}/native <<'EOF'\n\
         #!/bin/bash\n\
         exec -a 2.1.232 {dir}/share/claude/versions/2.1.232 -c '\"$@\"; status=$?; exit $status' sh \"$@\"\n\
         EOF\n\
         chmod +x {dir}/native"
    ));
    let said = |prefix: &str, command: &str| {
        let output = fixture
            .ssh()
            .arg(format!("{prefix}workroomd {command}; echo \"exit=$?\""))
            .output()
            .expect("run on the host");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    for command in [
        "trust --json --project /tmp",
        "delete calm-river --json --project /tmp --confirm calm-river",
        "delete-project /tmp --json --confirm /tmp",
    ] {
        for (agent, prefix) in [
            ("claude", format!("{dir}/claude ")),
            ("codex", format!("{dir}/nested/codex ")),
            ("claude", format!("{dir}/native ")),
        ] {
            let refused = said(&prefix, command);
            assert!(
                refused.contains("\"kind\":\"NeedsTheUser\""),
                "{agent} {command}: {refused}"
            );
            assert!(
                refused.contains(&format!("coding agent ({agent})")),
                "{agent} {command}: {refused}"
            );
            assert!(refused.trim_end().ends_with("exit=3"), "{refused}");
        }
        let alone = said("", command);
        assert!(alone.contains("\"kind\":\"MacOnly\""), "{command}: {alone}");
    }
    let version = said(&format!("{dir}/claude "), "version --json");
    assert!(version.trim_end().ends_with("exit=0"), "{version}");
    fixture.run(&format!("rm -r {dir}"));
}

/// A pane attached from the Mac as the app attaches one (ADR 0074), as `term`, with `relay` run on
/// the host after `prefix` (`env SHELL=…` picks the login's shell), typing `typed`. What it showed
/// by the time its shell exited.
fn dialed_pane(
    fixture: &Fixture,
    session: &str,
    term: &str,
    prefix: &[&str],
    typed: &[u8],
) -> String {
    let pane = Command::new(daemon_binary())
        .arg("attach")
        .args(["--dial", "ssh", "-F", &fixture.config, "-T", "fixture"])
        .args(prefix)
        .args([INSTALLED_DAEMON, "relay", "--socket", &fixture.socket])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("TERM", term)
        .env("WORKROOM_SESSION_ID", session)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("attach from the Mac");
    let mut pane = Spawned(pane);
    // Held open until the shell has exited, as a pane's is: an attach whose stdin ends detaches.
    let mut stdin = pane.0.stdin.take().expect("stdin");
    let mut stdout = pane.0.stdout.take().expect("stdout");
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::<u8>::new()));
    let reader = {
        let seen = std::sync::Arc::clone(&seen);
        std::thread::spawn(move || {
            let mut buffer = [0u8; 4096];
            while let Ok(n) = stdout.read(&mut buffer) {
                if n == 0 {
                    break;
                }
                seen.lock().unwrap().extend_from_slice(&buffer[..n]);
            }
        })
    };
    // Typed once the shell has drawn its prompt: dash discards what arrives while it starts.
    let prompted = Instant::now() + Duration::from_secs(20);
    while Instant::now() < prompted
        && !String::from_utf8_lossy(&seen.lock().unwrap()).contains("$ ")
    {
        std::thread::sleep(Duration::from_millis(50));
    }
    // Split by the quotes, so the pty's echo of each line is not its answer.
    stdin.write_all(typed).expect("type into the pane");
    let deadline = Instant::now() + Duration::from_secs(60);
    while pane.0.try_wait().expect("the pane's status").is_none() {
        assert!(Instant::now() < deadline, "the pane never ended");
        std::thread::sleep(Duration::from_millis(50));
    }
    reader.join().expect("the pane's output");
    drop(stdin);
    String::from_utf8_lossy(&seen.lock().unwrap()).into_owned()
}

/// `workroom api` on a host (#685), as a coding agent in a remote pane runs it: `list` names the
/// host daemon's methods, `describe` shows a method's schemas with examples, and `call` reaches a
/// session the Mac opened with PARAMS inline, from a file on the host and from stdin.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_api_lists_describes_and_calls_the_hosts_methods() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000685";
    let mut pane = Pane::attach_with(
        &fixture,
        session,
        false,
        "'WORKROOM_SESSION_TITLE=api call'",
    );
    pane.type_line("echo READY-\"\"685");
    assert!(
        pane.read_until("READY-685\r\n", Duration::from_secs(20))
            .contains("READY-685\r\n")
    );

    // `workroom api <args>` on the host, after `before` and before `after` in the same shell:
    // (stdout, its exit status).
    let api_around = |before: &str, args: &str, after: &str| {
        let output = fixture
            .ssh()
            .arg(format!(
                "{before} WORKROOM_DAEMON={} {INSTALLED_DAEMON} api {args}; s=$?; {after} \
                 echo \"exit=$s\"",
                fixture.socket
            ))
            .output()
            .expect("run api");
        let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
        let (envelope, status) = stdout
            .rsplit_once("exit=")
            .unwrap_or_else(|| panic!("no exit status: {stdout}"));
        let envelope: Value = serde_json::from_str(envelope.trim())
            .unwrap_or_else(|e| panic!("not one envelope ({e}): {stdout}"));
        (envelope, status.trim().to_string())
    };
    let api = |before: &str, args: &str| api_around(before, args, "");

    let (listed, status) = api("", "list --json");
    assert_eq!(status, "0", "{listed}");
    assert_eq!(listed["command"], "api list", "{listed}");
    let names: Vec<&str> = listed["methods"]
        .as_array()
        .expect("methods")
        .iter()
        .filter_map(|method| method["name"].as_str())
        .collect();
    for name in ["api.describe", "session.list", "session.resolve"] {
        assert!(names.contains(&name), "{name} not in {listed}");
    }

    let (described, status) = api("", "describe session.resolve --json");
    assert_eq!(status, "0", "{described}");
    assert_eq!(described["method"]["name"], "session.resolve");
    assert!(
        described["method"]["output"]["examples"].is_array(),
        "{described}"
    );
    // The host daemon names the error's schema `error_schema`, as the Mac's does.
    assert!(
        described["error_schema"]["examples"].is_array(),
        "{described}"
    );

    let params = r#"'{"target":"api call"}'"#;
    let inline = api("", &format!("call session.resolve {params} --json"));
    // A file of the host's own making, removed by the same shell.
    let from_file = api_around(
        &format!("f=$(mktemp) && printf '%s' {params} > \"$f\" &&"),
        "call session.resolve \"@$f\" --json",
        "rm -f \"$f\";",
    );
    let from_stdin = api(
        &format!("printf '%s' {params} |"),
        "call session.resolve - --json",
    );
    for (how, (called, status)) in [
        ("inline", inline),
        ("@file", from_file),
        ("stdin", from_stdin),
    ] {
        assert_eq!(status, "0", "{how}: {called}");
        assert_eq!(called["method"], "session.resolve", "{how}: {called}");
        // The host daemon's reply carries the API's number as `revision`, as the Mac's does.
        assert_eq!(called["revision"], listed["revision"], "{how}: {called}");
        assert_eq!(
            called["result"]["session"]["id"], session,
            "{how}: {called}"
        );
        assert_eq!(called["result"]["session"]["label"], "api call", "{how}");
    }

    let (bad, status) = api("", "call session.resolve '{not json' --json");
    assert_eq!(status, "2", "{bad}");
    assert_eq!(bad["error"]["kind"], "InvalidRequest", "{bad}");

    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the session did not end"
    );
}

/// The terminal API knows which pane calls it on a host as on the Mac (#684): a remote pane's
/// shell sees `WORKROOM_PANE` and `WORKROOM_DAEMON` and no `WORKROOM_SESSION_*`; `sessions` there
/// keeps to the pane's workroom unless `--all`; and the daemon knows the pane from the caller's
/// process (`SO_PEERCRED`, then its parents), with the variables gone (`env -u`, `env -i`) or
/// naming another pane, and the CLI finds the daemon it runs under.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_the_terminal_api_knows_which_pane_calls_it() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000684";
    let neighbour = "7e0e7e0e-0000-4000-8000-00000000684b";
    let elsewhere = "7e0e7e0e-0000-4000-8000-00000000684c";
    let workroom = "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0684";
    let in_workroom = |id: &str| format!("WORKROOM_SESSION_WORKROOM={id}");
    let mut pane = Pane::attach_with(&fixture, session, false, &in_workroom(workroom));
    let mut others = [
        Pane::attach_with(&fixture, neighbour, false, &in_workroom(workroom)),
        Pane::attach_with(
            &fixture,
            elsewhere,
            false,
            &in_workroom("4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c068c"),
        ),
    ];
    let started = (0..80).any(|_| {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {INSTALLED_DAEMON} sessions --all --json",
                fixture.socket
            ))
            .output()
            .expect("list the host's sessions");
        let listing = String::from_utf8_lossy(&output.stdout);
        if [session, neighbour, elsewhere]
            .iter()
            .all(|id| listing.contains(id))
        {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
        false
    });
    assert!(started, "the three sessions never started on the host");

    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-684-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let sessions = format!("{INSTALLED_DAEMON} sessions --json");
    // Each through a `sh` of its own, so the CLI is the shell's grandchild at least. The marker is
    // split in the line, so its echo is not mistaken for it.
    pane.type_line(&format!(
        "env | grep '^WORKROOM_' | sort > {dir}/env; \
         sh -c '{sessions}; exit $?' > {dir}/scoped; \
         sh -c '{sessions} --all; exit $?' > {dir}/all; \
         env -u WORKROOM_PANE sh -c '{sessions}; exit $?' > {dir}/no-pane; \
         env -i PATH=/usr/bin:/bin sh -c '{sessions}; exit $?' > {dir}/nothing; \
         env WORKROOM_PANE={elsewhere} sh -c '{sessions}; exit $?' > {dir}/another; \
         echo \"API-\"\"DONE\""
    ));
    assert!(
        pane.read_until("API-DONE\r\n", Duration::from_secs(30))
            .contains("API-DONE\r\n"),
        "the pane never ran the commands"
    );
    let read = |name: &str| {
        let output = fixture
            .ssh()
            .arg(format!("cat {dir}/{name}"))
            .output()
            .expect("read the pane's output");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let env = read("env");
    assert_eq!(
        env.lines().collect::<Vec<_>>(),
        [
            format!("WORKROOM_BIN_DIR={}", bin_folder_of(&fixture.socket)),
            format!("WORKROOM_DAEMON={}", fixture.socket),
            format!("WORKROOM_PANE={session}"),
        ],
        "{env}"
    );
    let listed = |name: &str| -> (Value, Vec<String>) {
        let output = read(name);
        let envelope: Value = serde_json::from_str(output.trim())
            .unwrap_or_else(|e| panic!("{name}: not one envelope ({e}): {output}"));
        let mut ids: Vec<String> = envelope["sessions"]
            .as_array()
            .unwrap_or_else(|| panic!("{name}: no sessions in {envelope}"))
            .iter()
            .map(|listed| listed["id"].as_str().unwrap().to_string())
            .filter(|id| [session, neighbour, elsewhere].contains(&id.as_str()))
            .collect();
        ids.sort();
        (envelope["caller"].clone(), ids)
    };
    let ours = vec![session.to_string(), neighbour.to_string()];
    for name in ["scoped", "no-pane", "nothing", "another"] {
        assert_eq!(listed(name), (json!(session), ours.clone()), "{name}");
    }
    let (caller, all) = listed("all");
    assert_eq!(caller, json!(session));
    assert_eq!(all.len(), 3, "{all:?}");

    let _ = fixture.ssh().arg(format!("rm -r {dir}")).status();
    // End each shell, so the sessions leave the host's listing.
    for pane in std::iter::once(&mut pane).chain(others.iter_mut()) {
        pane.type_line("exit");
        assert!(
            pane.exit_code(Duration::from_secs(20)).is_some(),
            "a session did not end"
        );
    }
}

/// The next whole terminal API reply on `stream`, its chunks joined.
fn api_reply(client: &mut Client, stream: u32) -> Value {
    let mut assembled = Vec::new();
    loop {
        let envelope = client.envelope(Service::TerminalApi, stream, Duration::from_secs(20));
        let (last, body) = envelope.payload.split_first().expect("empty reply chunk");
        assembled.extend_from_slice(body);
        if *last == 1 {
            return serde_json::from_slice(&assembled).expect("a JSON reply");
        }
    }
}

/// `workroom open` on a host (#906), as a coding agent in a remote pane runs it. With no app
/// listening it is `AppNotListening`, exit 7. Then an app listens for file opens on the host's
/// daemon, through the relay as the Mac's app subscribes, naming its Mac: the open reaches it as a
/// `file.opened` naming that Mac, with the path resolved against the pane's folder on the host, the
/// line asked for and the pane as `by`, and the app's `file.report` answers it, exit 0.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_workroom_open_in_a_host_pane_reaches_the_app_listening_for_it() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000906";
    let workroom = "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0906";
    let mac = "mac-906.local";
    let mut pane = Pane::attach_with(
        &fixture,
        session,
        false,
        &format!("WORKROOM_SESSION_WORKROOM={workroom}"),
    );
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-906-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    fixture.run(&format!("printf 'one\\ntwo\\nthree\\n' > {dir}/notes.md"));
    // The marker is split in the line, so its echo is not mistaken for it.
    pane.type_line(&format!("cd {dir} && echo \"PANE-\"\"IN\""));
    assert!(
        pane.read_until("PANE-IN\r\n", Duration::from_secs(30))
            .contains("PANE-IN\r\n"),
        "the pane's shell never reached the folder"
    );
    let read = |name: &str| fixture.run(&format!("cat {dir}/{name}"));
    let open = format!("{INSTALLED_DAEMON} open notes.md:3 --json");

    pane.type_line(&format!("{open} > refused; echo \"STATUS-$?-\"\"REFUSED\""));
    let seen = pane.read_until("-REFUSED\r\n", Duration::from_secs(30));
    assert!(seen.contains("STATUS-7-REFUSED\r\n"), "{seen}");
    let refused: Value = serde_json::from_str(read("refused").trim()).expect("one envelope");
    assert_eq!(refused["error"]["kind"], "AppNotListening", "{refused}");

    // The Mac's app, listening on the host's daemon through the relay.
    let mut relay = fixture.relay();
    let app = &mut relay.client;
    app.handshake();
    let events = app.take_stream();
    let mut reply = app.request(
        Service::TerminalApi,
        events,
        &json!({
            "method": "events.subscribe",
            "params": {"all": true, "types": ["file.opened"], "hostname": mac},
        }),
    );
    while reply["result"]["event"] != "snapshot-complete" {
        assert!(reply.get("error").is_none(), "{reply}");
        reply = api_reply(app, events);
    }

    pane.type_line(&format!("{open} > opened; echo \"STATUS-$?-\"\"OPENED\""));
    let opened = loop {
        let reply = api_reply(app, events);
        if reply["result"]["event"] == "file.opened" {
            break reply["result"].clone();
        }
    };
    let request = opened["request"].as_str().expect("request").to_string();
    assert_eq!(
        opened,
        json!({
            "event": "file.opened", "boot": opened["boot"], "revision": opened["revision"],
            "request": request, "path": format!("{dir}/notes.md"), "real": format!("{dir}/notes.md"), "line": 3, "column": null,
            "split": null, "wait": false, "new_file": false, "by": session,
            "workroom": workroom, "hostname": mac, "app": null,
        })
    );
    let report = app.take_stream();
    let reported = app.request(
        Service::TerminalApi,
        report,
        &json!({
            "method": "file.report",
            "params": {"request": request, "state": "opened", "workroom": null},
        }),
    );
    assert_eq!(reported["result"], json!({}), "{reported}");
    let seen = pane.read_until("-OPENED\r\n", Duration::from_secs(30));
    assert!(seen.contains("STATUS-0-OPENED\r\n"), "{seen}");
    let result: Value = serde_json::from_str(read("opened").trim()).expect("one envelope");
    assert_eq!(result["ok"], true, "{result}");
    assert_eq!(result["command"], "open", "{result}");
    assert_eq!(result["request"], request.as_str(), "{result}");
    assert_eq!(result["path"], format!("{dir}/notes.md"), "{result}");
    assert_eq!(result["line"], 3, "{result}");
    assert_eq!(result["tab"], "opened", "{result}");
    assert_eq!(result["workroom"], Value::Null, "{result}");
    assert_eq!(result["new_file"], false, "{result}");
    assert_eq!(result["caller"], session, "{result}");

    drop(relay);
    let _ = fixture.ssh().arg(format!("rm -r {dir}")).status();
    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the pane's session did not end"
    );
}

/// `workroom capture` on a host (#686), as a coding agent in a remote pane runs it, against a pane
/// the Mac opened showing known content: the visible screen, rows of history, a wrapped line
/// joined, and the whole scrollback streamed as envelopes, from the host's static musl daemon.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_capture_reads_a_host_panes_screen_and_history() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000686";
    let mut pane = Pane::attach_with(
        &fixture,
        session,
        false,
        "'WORKROOM_SESSION_TITLE=capture pane'",
    );
    // No spaces, so nothing is trimmed where the pane wraps it.
    let long: String = (0..30).map(|n| format!("w{n:02}-abcde")).collect();
    // Clears the screen and history first, so only what it prints is there; the marker is split
    // in the line, so its echo is not mistaken for it.
    pane.type_line(&format!(
        r#"sh -c 'printf "\033[H\033[2J\033[3J"; i=0; while [ $i -lt 40 ]; do echo "host $i"; i=$((i+1)); done; echo {long}; echo "HOST-""END"; sleep 60'"#
    ));
    assert!(
        pane.read_until("HOST-END\r\n", Duration::from_secs(20))
            .contains("HOST-END\r\n")
    );

    let capture = |args: &str| {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {INSTALLED_DAEMON} capture 'capture pane' {args}; \
                 echo \"exit=$?\"",
                fixture.socket
            ))
            .output()
            .expect("run capture");
        let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
        let (printed, status) = stdout.rsplit_once("exit=").expect("an exit status");
        assert_eq!(status.trim(), "0", "{args}: {stdout}");
        printed.to_string()
    };
    let mut screen = String::new();
    let shown = (0..40).any(|_| {
        screen = capture("");
        if screen.ends_with("HOST-END\n") {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
        false
    });
    assert!(shown, "the screen never showed the content: {screen:?}");

    let json: Value = serde_json::from_str(capture("--json").trim()).expect("one envelope");
    assert_eq!(json["session"], session, "{json}");
    assert_eq!(json["text"].as_str().unwrap(), screen.trim_end(), "{json}");
    assert_eq!(json["alternate_screen"], false, "{json}");
    let columns = json["size"]["columns"].as_u64().expect("columns") as usize;
    let rows = json["size"]["rows"].as_u64().expect("rows") as usize;
    assert_eq!(
        json["cursor"],
        json!({"row": rows - 1, "column": 0}),
        "{json}"
    );
    let screen_lines: Vec<&str> = screen.lines().collect();
    assert_eq!(screen_lines.len(), rows - 1, "{screen}");
    assert!(screen.contains(&long[..columns]) && !screen.lines().any(|line| line == long));

    let more = capture("--lines 3");
    assert_eq!(more.lines().count(), screen_lines.len() + 3, "{more}");
    assert!(more.ends_with(&screen), "{more}");
    assert!(capture("--unwrap").lines().any(|line| line == long));

    let all = capture("--all");
    let all_lines: Vec<&str> = all.lines().collect();
    assert_eq!(all_lines[0], "host 0", "{all}");
    assert_eq!(all_lines.last(), Some(&"HOST-END"), "{all}");
    let streamed = capture("--all --json");
    let envelopes: Vec<Value> = streamed
        .lines()
        .map(|line| serde_json::from_str(line).expect("one envelope per line"))
        .collect();
    for (index, envelope) in envelopes.iter().enumerate() {
        assert_eq!(envelope["chunk"], index, "{streamed}");
    }
    let joined: String = envelopes
        .iter()
        .map(|envelope| envelope["text"].as_str().unwrap())
        .collect();
    assert_eq!(joined + "\n", all);

    pane.type_line("\x03");
    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the session did not end"
    );
}

/// `workroom wait` on a host (#690), as a coding agent in a remote pane runs it: a regex counts
/// only output from after the wait started, with escapes stripped, a timeout exits 8, and the
/// session's end gives its shell's exit code. The host's daemon is the static musl build, with
/// terminal-state, so `--include-screen` sees what is already there.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_wait_sees_new_output_a_timeout_and_the_sessions_end() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000690";
    let mut pane = Pane::attach_with(
        &fixture,
        session,
        false,
        "'WORKROOM_SESSION_TITLE=wait pane'",
    );
    // Split in the typed line, so its echo is not the mark.
    pane.type_line(r#"printf '\033[1mOLD\033[0m''MARK\n'"#);
    assert!(
        pane.read_until("MARK\r\n", Duration::from_secs(20))
            .contains("OLD\x1b[0mMARK\r\n")
    );

    let wait = |args: &str| {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {INSTALLED_DAEMON} wait 'wait pane' {args} --json; echo \"exit=$?\"",
                fixture.socket
            ))
            .output()
            .expect("run wait");
        let printed = String::from_utf8_lossy(&output.stdout).into_owned();
        let (envelope, status) = printed
            .rsplit_once("exit=")
            .unwrap_or_else(|| panic!("no exit status in {printed:?}"));
        let envelope: Value = serde_json::from_str(envelope.trim())
            .unwrap_or_else(|e| panic!("not one envelope ({e}): {printed:?}"));
        (status.trim().parse::<i32>().unwrap(), envelope)
    };

    let (code, old) = wait("--regex OLDMARK --timeout 1s");
    assert_eq!(
        (code, &old["error"]["kind"]),
        (8, &json!("WaitTimeout")),
        "{old}"
    );
    let (code, screen) = wait("--regex 'OLD(MARK)$' --include-screen --timeout 20s");
    assert_eq!(code, 0, "{screen}");
    assert_eq!(screen["match"]["text"], "OLDMARK", "{screen}");

    pane.type_line(r#"i=0; while [ $i -lt 300 ]; do i=$((i+1)); echo "TICK-$i"; sleep 0.1; done"#);
    let tick = |found: &Value| {
        found["match"]["text"]
            .as_str()
            .and_then(|text| {
                text.trim_start_matches("TICK-")
                    .trim_end()
                    .parse::<u32>()
                    .ok()
            })
            .unwrap_or_else(|| panic!("not a tick: {found}"))
    };
    let (code, first) = wait(r"--regex 'TICK-\d+\r\n' --timeout 20s");
    assert_eq!(code, 0, "{first}");
    let (code, second) = wait(r"--regex 'TICK-\d+\r\n' --timeout 20s");
    assert_eq!(code, 0, "{second}");
    assert!(tick(&second) > tick(&first), "{second} came before {first}");

    // ^C the ticker, then end the shell 5 s from now, by when the wait has started.
    pane.type_line("\u{3}");
    pane.type_line("sleep 5; exit 3");
    let (code, ended) = wait("--ended --timeout 60s");
    assert_eq!(code, 0, "{ended}");
    assert_eq!(ended["session"], session, "{ended}");
    assert_eq!(ended["exit_code"], 3, "{ended}");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the session did not end"
    );
}

/// `workroom events` on a host (#687), as a coding agent in a remote pane runs it, from the host's
/// static musl daemon: the snapshot, then a session created and ended and a coding agent's program
/// status, kept to the pane's workroom by default (its caller found through `SO_PEERCRED`), and
/// `--type` with `--json` keeping to its types, one envelope a line.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_events_stream_a_host_panes_workroom() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000687";
    let neighbour = "7e0e7e0e-0000-4000-8000-00000000687b";
    let elsewhere = "7e0e7e0e-0000-4000-8000-00000000687c";
    let workroom = "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0687";
    let in_workroom = |id: &str| format!("WORKROOM_SESSION_WORKROOM={id}");
    let mut pane = Pane::attach_with(&fixture, session, false, &in_workroom(workroom));
    pane.type_line("echo \"PANE-\"\"UP\"");
    assert!(
        pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
            .contains("PANE-UP\r\n"),
        "the pane's shell never started"
    );
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-687-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let read = |name: &str| {
        let output = fixture
            .ssh()
            .arg(format!("cat {dir}/{name}"))
            .output()
            .expect("read the pane's output");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let events = |name: &str| -> Vec<Value> {
        read(name)
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    };
    let until = |name: &str, what: &str, done: &dyn Fn(&[Value]) -> bool| {
        let reached = (0..120).any(|_| {
            if done(&events(name)) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
            false
        });
        assert!(reached, "{name}: no {what}: {}", read(name));
    };
    // In the background of the pane, each one's pid kept to stop it.
    let binary = INSTALLED_DAEMON;
    pane.type_line(&format!(
        "{binary} events > {dir}/scoped 2>&1 & echo $! >> {dir}/pids; \
         {binary} events --json --type session.program_status,session.ended \
           > {dir}/typed 2>&1 & echo $! >> {dir}/pids"
    ));
    for name in ["scoped", "typed"] {
        until(name, "snapshot", &|seen| {
            seen.iter()
                .any(|event| event["event"] == "snapshot-complete")
        });
    }

    let mut next = Pane::attach_with(&fixture, neighbour, false, &in_workroom(workroom));
    let mut away = Pane::attach_with(
        &fixture,
        elsewhere,
        false,
        &in_workroom("4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c068c"),
    );
    // Its message in base64 ("Allow"), from a program of its own.
    next.type_line(r#"sh -c 'printf "\033]7501;state=blocked:app=claude:msg=QWxsb3c=\033\\"; sleep 2'; exit 6"#);
    away.type_line("exit 7");
    for pane in [&mut next, &mut away] {
        assert!(
            pane.exit_code(Duration::from_secs(30)).is_some(),
            "a session did not end"
        );
    }
    let is = |event: &Value, name: &str, id: &str| event["event"] == name && event["session"] == id;
    until("scoped", "end of the neighbour", &|seen| {
        seen.iter()
            .any(|event| is(event, "session.ended", neighbour))
    });
    until("typed", "end of the neighbour", &|seen| {
        seen.iter()
            .any(|event| is(event, "session.ended", neighbour))
    });

    let scoped = events("scoped");
    let snapshot: Vec<&Value> = scoped
        .iter()
        .take_while(|event| event["event"] != "snapshot-complete")
        .collect();
    assert!(
        snapshot.iter().any(|event| is(event, "session", session)),
        "{scoped:?}"
    );
    assert!(
        snapshot
            .iter()
            .all(|event| event["scope"]["id"] == workroom),
        "the snapshot keeps to the pane's workroom: {scoped:?}"
    );
    let created = scoped
        .iter()
        .position(|event| is(event, "session.created", neighbour))
        .unwrap_or_else(|| panic!("no session.created: {scoped:?}"));
    let blocked = scoped
        .iter()
        .position(|event| {
            is(event, "session.program_status", neighbour)
                && event["coding_agent"]["state"] == "blocked"
                && event["coding_agent"]["message"] == "Allow"
        })
        .unwrap_or_else(|| panic!("no blocked status: {scoped:?}"));
    let ended = scoped
        .iter()
        .position(|event| is(event, "session.ended", neighbour))
        .unwrap();
    assert!(created < blocked && blocked < ended, "{scoped:?}");
    assert_eq!(scoped[ended]["exit_code"], 6, "{scoped:?}");
    assert!(
        !scoped.iter().any(|event| event["session"] == elsewhere),
        "another workroom's session: {scoped:?}"
    );

    let typed = events("typed");
    let live: Vec<&Value> = typed
        .iter()
        .skip_while(|event| event["event"] != "snapshot-complete")
        .skip(1)
        .collect();
    assert!(!live.is_empty(), "{typed:?}");
    for event in &typed {
        assert_eq!(event["command"], "events", "{event}");
        assert_eq!(event["schema_version"], 1, "{event}");
    }
    for event in live {
        assert!(
            ["session.program_status", "session.ended"].contains(&event["event"].as_str().unwrap()),
            "{event}"
        );
    }

    let _ = fixture
        .ssh()
        .arg(format!("kill $(cat {dir}/pids); rm -r {dir}"))
        .status();
    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the pane's session did not end"
    );
}

/// `workroom sessions --clients` and the client events on a host (#688), as a coding agent in a
/// remote pane runs them. The app's panes attach on the host (`attach --no-spawn`): one whose app
/// named its Mac says that Mac, one that named none says none, never the host's own name. A
/// `workroom attach` typed in a pane is `cli`, on the host, at the pane's size, which it owns as
/// the only client with one. Each attaching is an event, and each leaving, with the client as it
/// attached.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_sessions_clients_and_client_events_on_a_host() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7e0e7e0e-0000-4000-8000-000000000688";
    let target = "7e0e7e0e-0000-4000-8000-00000000688b";
    let workroom = "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0688";
    let in_workroom = format!("WORKROOM_SESSION_WORKROOM={workroom}");
    let mut pane = Pane::attach_with(&fixture, session, false, &in_workroom);
    pane.type_line("echo \"PANE-\"\"UP\"");
    assert!(
        pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
            .contains("PANE-UP\r\n"),
        "the pane's shell never started"
    );
    let host = {
        let output = fixture.ssh().arg("hostname").output().expect("hostname");
        String::from_utf8_lossy(&output.stdout).trim().to_string()
    };
    assert!(!host.is_empty(), "the host has no hostname");
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-688-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let binary = INSTALLED_DAEMON;
    let events = || -> Vec<Value> {
        let output = fixture
            .ssh()
            .arg(format!("cat {dir}/clients"))
            .output()
            .expect("read the events");
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    };
    pane.type_line(&format!(
        "{binary} events --type client.attached,client.detached > {dir}/clients 2>&1 & \
         echo $! > {dir}/pid"
    ));
    let started = (0..120).any(|_| {
        if events()
            .iter()
            .any(|event| event["event"] == "snapshot-complete")
        {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
        false
    });
    assert!(started, "the pane's events never began: {:?}", events());

    // The target's first client: the app's pane, naming the Mac it is on, and asking to be probed.
    let mut mac = Pane::attach_with(
        &fixture,
        target,
        false,
        &format!(
            "{in_workroom} WORKROOM_SESSION_HOSTNAME=mac-a.local WORKROOM_SESSION_KEEPALIVE=1"
        ),
    );
    mac.type_line("echo \"MAC-\"\"UP\"");
    assert!(
        mac.read_until("MAC-UP\r\n", Duration::from_secs(30))
            .contains("MAC-UP\r\n"),
        "the target's shell never started"
    );
    let listed = || -> Vec<Value> {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {binary} sessions --clients --json",
                fixture.socket
            ))
            .output()
            .expect("run sessions --clients");
        let envelope: Value = serde_json::from_slice(&output.stdout).unwrap_or(Value::Null);
        envelope["sessions"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|listed| listed["id"] == target)
            .map(|listed| listed["clients"].as_array().cloned().unwrap_or_default())
            .unwrap_or_default()
    };
    let mut clients = Vec::new();
    let mut attached = |count: usize| {
        (0..120).any(|_| {
            clients = listed();
            if clients.len() == count {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
            false
        })
    };
    let unnamed = Pane::attach_with(&fixture, target, false, "");
    // Each attached before the next, so they are listed in this order.
    assert!(attached(2), "the unnamed pane never attached");
    // Typed in the first pane, so on the host, in the pane's 80x24 terminal.
    pane.type_line(&format!(
        "{binary} attach --socket {} --session {target}",
        fixture.socket
    ));
    assert!(attached(3), "the typed attach never attached");
    let [named, unknown, cli] = clients.as_slice() else {
        unreachable!()
    };
    assert_eq!(named["kind"], "pane", "{named}");
    assert_eq!(named["hostname"], "mac-a.local", "{named}");
    assert_eq!(named["owns_size"], false, "{named}");
    assert!(
        ["answering", "late"].contains(&named["keepalive"].as_str().unwrap_or_default()),
        "probed, and not yet stale: {named}"
    );
    assert_eq!(unknown["kind"], "pane", "{unknown}");
    assert_eq!(
        unknown["hostname"],
        Value::Null,
        "never the host's: {unknown}"
    );
    assert_eq!(unknown["keepalive"], "off", "{unknown}");
    assert_eq!(cli["kind"], "cli", "{cli}");
    assert_eq!(cli["hostname"], host.as_str(), "{cli}");
    assert_eq!(cli["size"], json!({"columns": 80, "rows": 24}), "{cli}");
    assert_eq!(cli["owns_size"], true, "the only client with a size: {cli}");
    assert_eq!(cli["keepalive"], "off", "{cli}");
    for client in &clients {
        assert!(client["attached_at_ms"].as_u64().is_some(), "{client}");
    }

    // The unnamed pane's link dropped, and the typed attach stopped. Its relay on the host learns
    // the link is gone only when it next writes, so the target prints something.
    drop(unnamed);
    mac.type_line("echo \"LINK-\"\"GONE\"");
    // `[-]`, so the pattern doesn't match the shell running `pkill`.
    let _ = fixture
        .ssh()
        .arg(format!("pkill -f -- '[-]-session {target}'"))
        .status();
    let mut seen = Vec::new();
    let left = (0..120).any(|_| {
        seen = events();
        if seen
            .iter()
            .filter(|event| event["event"] == "client.detached")
            .count()
            == 2
        {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
        false
    });
    assert!(left, "two clients never left: {seen:#?}");
    let told = |name: &str| -> Vec<Value> {
        seen.iter()
            .filter(|event| event["event"] == name && event["session"] == target)
            .map(|event| event["client"].clone())
            .collect()
    };
    let attached = told("client.attached");
    let kinds: Vec<(&str, &Value)> = attached
        .iter()
        .map(|client| {
            (
                client["kind"].as_str().unwrap_or_default(),
                &client["hostname"],
            )
        })
        .collect();
    assert_eq!(
        kinds,
        [
            ("pane", &json!("mac-a.local")),
            ("pane", &Value::Null),
            ("cli", &json!(host))
        ],
        "{seen:#?}"
    );
    // The two that went, in whichever order their connections ended, each as it attached.
    let mut detached = told("client.detached");
    detached.sort_by_key(|client| client["id"].as_u64());
    assert_eq!(detached, attached[1..], "{seen:#?}");
    for event in &seen {
        if event["event"] == "client.attached" {
            assert_eq!(event["scope"]["id"], workroom, "{event}");
        }
    }

    let _ = fixture
        .ssh()
        .arg(format!("kill $(cat {dir}/pid); rm -r {dir}"))
        .status();
    mac.type_line("exit");
    pane.type_line("exit");
    for pane in [&mut mac, &mut pane] {
        assert!(
            pane.exit_code(Duration::from_secs(20)).is_some(),
            "a session did not end"
        );
    }
}

/// `workroom send` on a host (#689), as a coding agent in a remote pane runs it, from the host's
/// static musl daemon: text into another pane as a bracketed paste and a key for its kitty
/// keyboard flags, both of which the host's shadow terminal read; the reply naming the pane it
/// came from (its caller found through `SO_PEERCRED`) and the modes; a `session.input` event
/// naming it too; and its own pane refused with `RefusedSelf` (3).
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_send_types_into_another_host_pane_for_its_modes() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let sender_id = "7e0e7e0e-0000-4000-8000-000000000689";
    let target_id = "7e0e7e0e-0000-4000-8000-00000000689b";
    let mut sender = Pane::attach_with(
        &fixture,
        sender_id,
        false,
        "'WORKROOM_SESSION_TITLE=send pane'",
    );
    let mut target = Pane::attach_with(
        &fixture,
        target_id,
        false,
        "'WORKROOM_SESSION_TITLE=typed pane'",
    );
    for pane in [&mut sender, &mut target] {
        pane.type_line("echo \"PANE-\"\"UP\"");
        assert!(
            pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
                .contains("PANE-UP\r\n"),
            "a pane's shell never started"
        );
    }
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-689-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let read = |name: &str| {
        let output = fixture
            .ssh()
            .arg(format!("cat {dir}/{name} 2>/dev/null"))
            .output()
            .expect("read the host's file");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let until = |name: &str, what: &str, done: &dyn Fn(&str) -> bool| {
        let reached = (0..120).any(|_| {
            if done(&read(name)) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
            false
        });
        assert!(reached, "{name}: no {what}: {}", read(name));
    };
    let binary = INSTALLED_DAEMON;
    sender.type_line(&format!(
        "{binary} events --all --type session.input > {dir}/events 2>&1 & echo $! > {dir}/pid"
    ));
    until("events", "snapshot", &|text| {
        text.contains("snapshot-complete")
    });

    // Bracketed paste and the kitty keyboard protocol's first flag, then a mark the pane sees only
    // once the host's shadow terminal has read them. Split in the typed line, so its echo is not
    // the mark.
    let expected = b"\x1b[200~echo hi\x1b[201~\x1b[99;5u\r";
    target.type_line(&format!(
        r"stty raw -echo; printf '\033[?2004h\033[>1uREAD''Y'; head -c {} | od -An -v -tx1 > {dir}/typed.partial; mv {dir}/typed.partial {dir}/typed; printf '\033[<u\033[?2004l'; stty sane",
        expected.len()
    ));
    assert!(
        target
            .read_until("READY", Duration::from_secs(30))
            .contains("READY"),
        "the reader never started"
    );
    sender.type_line(&format!(
        "{binary} send 'typed pane' 'echo hi' --key Ctrl+C --enter --json > {dir}/sent; \
         {binary} send \"$WORKROOM_PANE\" x --json > {dir}/self; echo \"SELF-$?-\"DONE"
    ));
    assert!(
        sender
            .read_until("-DONE", Duration::from_secs(30))
            .contains("SELF-3-DONE"),
        "the send to its own pane was not refused with 3"
    );
    until("typed", "typed bytes", &|text| !text.is_empty());
    let typed: Vec<u8> = read("typed")
        .split_whitespace()
        .map(|byte| u8::from_str_radix(byte, 16).expect("a hex byte"))
        .collect();
    assert_eq!(
        String::from_utf8_lossy(&typed),
        String::from_utf8_lossy(expected)
    );
    let sent: Value = serde_json::from_str(&read("sent")).expect("the send's envelope");
    assert_eq!(sent["session"], target_id, "{sent}");
    assert_eq!(sent["caller"], sender_id, "{sent}");
    assert_eq!(sent["bytes"], expected.len(), "{sent}");
    assert_eq!(
        sent["modes"],
        json!({
            "kitty_keyboard_flags": 1,
            "application_cursor_keys": false,
            "bracketed_paste": true,
        }),
        "{sent}"
    );
    let refused: Value = serde_json::from_str(&read("self")).expect("the refusal's envelope");
    assert_eq!(refused["error"]["kind"], "RefusedSelf", "{refused}");
    until("events", "session.input", &|text| {
        text.contains("session.input")
    });
    let told: Vec<Value> = read("events")
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(|event| event["event"] == "session.input")
        .collect();
    assert_eq!(told.len(), 1, "{told:?}");
    assert_eq!(told[0]["session"], target_id, "{told:?}");
    assert_eq!(told[0]["sender"], sender_id, "{told:?}");

    let _ = fixture
        .ssh()
        .arg(format!("kill $(cat {dir}/pid); rm -r {dir}"))
        .status();
    for pane in [&mut sender, &mut target] {
        pane.type_line("exit");
        assert!(
            pane.exit_code(Duration::from_secs(20)).is_some(),
            "a pane's session did not end"
        );
    }
}

/// `workroom command` (#691) on a host, as on the Mac: from one pane, a command run in another
/// whose shell sends OSC 133 marks (a loop that sends them, typed into the host's shell, which
/// sends none), its exit code its own, passing and failing, and its output what it printed between
/// its marks, the host's shadow terminal rendering it; the reply naming the pane it came from
/// (`SO_PEERCRED`). In the sender's own pane, which sends no marks, `--allow-self` gets past
/// `RefusedSelf` to `NoShellIntegration` (3), nothing typed.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_command_runs_in_another_host_pane_with_its_code_and_output() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let sender_id = "7e0e7e0e-0000-4000-8000-000000000691";
    let target_id = "7e0e7e0e-0000-4000-8000-00000000691b";
    let mut sender = Pane::attach_with(
        &fixture,
        sender_id,
        false,
        "'WORKROOM_SESSION_TITLE=command sender'",
    );
    let mut target = Pane::attach_with(
        &fixture,
        target_id,
        false,
        "'WORKROOM_SESSION_TITLE=command pane'",
    );
    for pane in [&mut sender, &mut target] {
        pane.type_line("echo \"PANE-\"\"UP\"");
        assert!(
            pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
                .contains("PANE-UP\r\n"),
            "a pane's shell never started"
        );
    }
    // A shell with integration: A before its prompt (split in the typed line, so its echo is not
    // the prompt), B after, C before it runs a line and D with its exit code after.
    target.type_line(
        r#"e=$(printf '\033'); while printf '%s]133;A\007I''S> %s]133;B\007' "$e" "$e"; IFS= read -r l; do printf '%s]133;C\007' "$e"; eval "$l"; printf '%s]133;D;%d\007' "$e" "$?"; done"#,
    );
    assert!(
        target
            .read_until("IS> ", Duration::from_secs(30))
            .contains("IS> "),
        "the integrated shell never prompted"
    );
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-691-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let read = |name: &str| {
        let output = fixture
            .ssh()
            .arg(format!("cat {dir}/{name} 2>/dev/null"))
            .output()
            .expect("read the host's file");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let binary = INSTALLED_DAEMON;
    sender.type_line(&format!(
        r#"{binary} command 'command pane' --json -- "printf 'one\ntwo\n'" > {dir}/passed; echo $? > {dir}/passed.code; {binary} command 'command pane' --json -- "sh -c 'echo bad; exit 3'" > {dir}/failed; echo $? > {dir}/failed.code; {binary} command "$WORKROOM_PANE" --allow-self --json -- echo NEVER-TYPED > {dir}/none; echo "NONE-$?-"DONE"#
    ));
    assert!(
        sender
            .read_until("-DONE", Duration::from_secs(60))
            .contains("NONE-3-DONE"),
        "the command in its own pane was not refused with 3"
    );
    let envelope = |name: &str| -> Value {
        serde_json::from_str(&read(name))
            .unwrap_or_else(|error| panic!("{name}: not an envelope ({error}): {}", read(name)))
    };
    let passed = envelope("passed");
    assert_eq!(read("passed.code").trim(), "0", "{passed}");
    assert_eq!(passed["ok"], true, "{passed}");
    assert_eq!(passed["session"], target_id, "{passed}");
    assert_eq!(passed["caller"], sender_id, "{passed}");
    assert_eq!(passed["exit_code"], 0, "{passed}");
    assert_eq!(passed["output"], "one\ntwo", "{passed}");
    assert_eq!(passed["truncated"], false, "{passed}");
    let failed = envelope("failed");
    assert_eq!(read("failed.code").trim(), "3", "{failed}");
    assert_eq!(failed["ok"], true, "{failed}");
    assert_eq!(failed["exit_code"], 3, "{failed}");
    assert_eq!(failed["output"], "bad", "{failed}");
    let none = envelope("none");
    assert_eq!(none["error"]["kind"], "NoShellIntegration", "{none}");
    let seen = sender.read_until("NONE-", Duration::from_secs(1));
    assert!(
        !seen
            .lines()
            .any(|line| line.trim_start().starts_with("NEVER-TYPED")),
        "nothing was typed into the pane without marks: {seen}"
    );

    let _ = fixture.ssh().arg(format!("rm -r {dir}")).status();
    target.type_line("exit");
    sender.type_line("exit");
    for pane in [&mut sender, &mut target] {
        assert!(
            pane.exit_code(Duration::from_secs(20)).is_some(),
            "a pane's session did not end"
        );
    }
}

/// `workroom prompt` on a host (#692), from one pane into a stand-in coding agent in another
/// (`common::FAKE_AGENT`, written on the host and run there by its absolute path, never a real
/// agent), through the host's own static musl daemon: the prompt as a bracketed paste then Enter,
/// read by the host's shadow terminal; `--wait` past the `done` the turn before left, for 3 s and
/// more, until a fresh `working` and the turn's end; the reply naming the pane it came from (found
/// through `SO_PEERCRED`); and the sending pane, a shell, refused as itself (`RefusedSelf`) and,
/// allowed, as no agent (`NotAnAgent`), both 3.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_prompt_types_into_a_host_agent_and_waits_for_its_fresh_turn() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let sender_id = "7e0e7e0e-0000-4000-8000-000000000692";
    let agent_id = "7e0e7e0e-0000-4000-8000-00000000692b";
    let mut sender = Pane::attach_with(
        &fixture,
        sender_id,
        false,
        "'WORKROOM_SESSION_TITLE=prompt pane'",
    );
    let mut agent = Pane::attach_with(
        &fixture,
        agent_id,
        false,
        "'WORKROOM_SESSION_TITLE=agent pane'",
    );
    for pane in [&mut sender, &mut agent] {
        pane.type_line("echo \"PANE-\"\"UP\"");
        assert!(
            pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
                .contains("PANE-UP\r\n"),
            "a pane's shell never started"
        );
    }
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-692-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let host = |command: String| {
        let output = fixture.ssh().arg(command).output().expect("ssh");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let until = |name: &str, what: &str| {
        let reached = (0..120).any(|_| {
            if host(format!("test -e {dir}/{name} && echo yes")).contains("yes") {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
            false
        });
        assert!(reached, "{name}: no {what}");
    };
    let mut writing = fixture
        .ssh()
        .arg(format!("cat > {dir}/claude && chmod +x {dir}/claude"))
        .stdin(Stdio::piped())
        .spawn()
        .expect("write the agent on the host");
    writing
        .stdin
        .take()
        .expect("stdin")
        .write_all(common::FAKE_AGENT.as_bytes())
        .expect("write the agent");
    assert!(
        writing.wait().expect("ssh").success(),
        "the agent was not written"
    );

    let expected = b"\x1b[200~go on\x1b[201~\r";
    agent.type_line(&format!(
        "PROBE=1 FIRST=done MARK=on-host N={} {dir}/claude",
        expected.len()
    ));
    assert!(
        agent
            .read_until("AGENT-on-host", Duration::from_secs(30))
            .contains("AGENT-on-host"),
        "the stand-in agent never started"
    );
    let binary = INSTALLED_DAEMON;
    sender.type_line(&format!(
        "{binary} prompt \"$WORKROOM_PANE\" x --json > {dir}/self; s=$?; \
         {binary} prompt \"$WORKROOM_PANE\" x --allow-self --json > {dir}/none; n=$?; \
         echo \"CODES-$s-$n-\"DONE; \
         {binary} prompt 'agent pane' 'go on' --wait --timeout 60s --json > {dir}/waited.partial; \
         mv {dir}/waited.partial {dir}/waited"
    ));
    assert!(
        sender
            .read_until("-DONE", Duration::from_secs(30))
            .contains("CODES-3-3-DONE"),
        "its own pane was not refused with 3, as itself and as no agent"
    );
    let refused: Value = serde_json::from_str(&host(format!("cat {dir}/self"))).expect("self");
    assert_eq!(refused["error"]["kind"], "RefusedSelf", "{refused}");
    let refused: Value = serde_json::from_str(&host(format!("cat {dir}/none"))).expect("none");
    assert_eq!(refused["error"]["kind"], "NotAnAgent", "{refused}");

    until("claude.typed", "prompt read");
    let typed: Vec<u8> = host(format!("od -An -v -tx1 {dir}/claude.typed"))
        .split_whitespace()
        .map(|byte| u8::from_str_radix(byte, 16).expect("a hex byte"))
        .collect();
    assert_eq!(
        String::from_utf8_lossy(&typed),
        String::from_utf8_lossy(expected)
    );
    // The `done` from before is no answer.
    std::thread::sleep(Duration::from_secs(3));
    assert!(
        !host(format!("test -e {dir}/waited && echo yes")).contains("yes"),
        "the wait answered on the done left from the turn before"
    );
    host(format!("touch {dir}/claude.go"));
    std::thread::sleep(Duration::from_secs(1));
    host(format!("touch {dir}/claude.end"));
    until("waited", "answer");
    let waited: Value =
        serde_json::from_str(&host(format!("cat {dir}/waited"))).expect("the prompt's envelope");
    assert_eq!(waited["status"], "done", "{waited}");
    assert_eq!(waited["session"], agent_id, "{waited}");
    assert_eq!(waited["caller"], sender_id, "{waited}");
    assert_eq!(waited["bytes"], expected.len(), "{waited}");

    host(format!("touch {dir}/claude.quit"));
    assert!(
        agent
            .read_until("AGENT-on-host-gone", Duration::from_secs(30))
            .contains("AGENT-on-host-gone"),
        "the stand-in agent never went"
    );
    host(format!("rm -r {dir}"));
    for pane in [&mut sender, &mut agent] {
        pane.type_line("exit");
        assert!(
            pane.exit_code(Duration::from_secs(20)).is_some(),
            "a pane's session did not end"
        );
    }
}

/// `workroom new`, `close` and `run-control` on a host (#693), from a pane the app attached from
/// a Mac it names, through the host's own static musl daemon: `new` opens a session in the
/// pane's workroom, made as the pane's was (its environment, from the host), and asks the Mac
/// showing that pane to show it, the caller found through `SO_PEERCRED`; `new --run` runs its
/// command under a supervisor that `run-control` restarts; `close` ends each, and refuses the
/// pane's own (`RefusedSelf`, 3).
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_new_close_and_run_control_open_end_and_restart_host_terminals() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let pane_id = "7e0e7e0e-0000-4000-8000-000000000693";
    let mut pane = Pane::attach_with(
        &fixture,
        pane_id,
        false,
        "'WORKROOM_SESSION_TITLE=agent pane' WORKROOM_SESSION_WORKROOM=wr-693 \
         WORKROOM_SESSION_HOSTNAME=mac-a.local",
    );
    pane.type_line("echo \"PANE-\"\"UP\"");
    assert!(
        pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
            .contains("PANE-UP\r\n"),
        "the pane's shell never started"
    );
    // A folder of this run's own on the host, made here and so removed at the end.
    let dir = (0..)
        .map(|attempt| format!("/tmp/wr-693-{}-{attempt}", std::process::id()))
        .find(|dir| {
            fixture
                .ssh()
                .arg(format!("mkdir {dir}"))
                .status()
                .is_ok_and(|status| status.success())
        })
        .expect("a folder on the host");
    let host = |command: String| {
        let output = fixture.ssh().arg(command).output().expect("ssh");
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let envelope = |name: &str| -> Value {
        serde_json::from_str(&host(format!("cat {dir}/{name}")))
            .unwrap_or_else(|e| panic!("{name} is no envelope ({e})"))
    };
    let binary = INSTALLED_DAEMON;
    pane.type_line(&format!(
        "cd {dir} && {binary} new --title 'host dev' --split down --json > {dir}/new; \
         {binary} new --title hostrun --run 'sleep 60' --json > {dir}/run; \
         {binary} wait hostrun --run running --timeout 30s > /dev/null; \
         {binary} run-control hostrun restart --json > {dir}/restart; \
         {binary} close \"$WORKROOM_PANE\" --json > {dir}/self; s=$?; \
         echo \"CODES-$s-\"DONE"
    ));
    assert!(
        pane.read_until("-DONE", Duration::from_secs(60))
            .contains("CODES-3-DONE"),
        "the pane's own close was not refused with 3"
    );
    let new = envelope("new");
    assert_eq!(new["caller"], pane_id, "{new}");
    assert_eq!(
        new["opened"],
        serde_json::json!({"by": pane_id, "split": "down", "hostname": "mac-a.local"}),
        "{new}"
    );
    assert_eq!(
        new["session"]["scope"],
        serde_json::json!({"kind": "workroom", "id": "wr-693"}),
        "{new}"
    );
    assert_eq!(new["session"]["label"], "host dev", "{new}");
    let id = new["session"]["id"].as_str().expect("its id").to_string();
    let run = envelope("run");
    assert_eq!(run["session"]["run"], true, "{run}");
    let restarted = envelope("restart");
    assert_eq!(restarted["action"], "restart", "{restarted}");
    let refused = envelope("self");
    assert_eq!(refused["error"]["kind"], "RefusedSelf", "{refused}");

    // The new session is a host pane like the caller: the host's account, its own pane named, in
    // the caller's folder. Enter as a key: the host's shell has bracketed paste on, so a newline
    // in the text would stay in its line.
    let sent = host(format!(
        "WORKROOM_DAEMON={} {binary} send '{id}' \
         '{{ echo \"$USER $WORKROOM_PANE\"; pwd; }} > {dir}/said.partial; mv {dir}/said.partial {dir}/said' \
         --enter; echo sent=$?",
        fixture.socket
    ));
    assert!(sent.contains("sent=0"), "{sent}");
    let said = (0..120)
        .find_map(|_| {
            let said = host(format!("cat {dir}/said 2>/dev/null"));
            if said.is_empty() {
                std::thread::sleep(Duration::from_millis(250));
                return None;
            }
            Some(said)
        })
        .expect("the new session never ran what it was sent");
    assert_eq!(said, format!("workroom {id}\n{dir}\n"));

    let closed = host(format!(
        "WORKROOM_DAEMON={} {binary} close 'host dev' && WORKROOM_DAEMON={} {binary} close \
         hostrun && echo closed",
        fixture.socket, fixture.socket
    ));
    assert!(closed.contains("closed"), "{closed}");
    let left = host(format!(
        "WORKROOM_DAEMON={} {binary} sessions --all --json",
        fixture.socket
    ));
    let left: Value = serde_json::from_str(&left).expect("sessions");
    let ids: Vec<&str> = left["sessions"]
        .as_array()
        .expect("sessions")
        .iter()
        .filter_map(|session| session["id"].as_str())
        .collect();
    assert!(!ids.contains(&id.as_str()), "{ids:?}");
    assert!(ids.contains(&pane_id), "{ids:?}");

    host(format!("rm -r {dir}"));
    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the pane's session did not end"
    );
}

/// A label set on a host (#694), as the app's rename of a remote tab sets it over its service
/// connection and a host pane's `workroom api call` does: the host's daemon names the session by
/// it, its target resolves by it and no longer by the old one, and the same label again changes
/// nothing; an empty one clears it.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_a_label_set_on_a_host_names_its_session_there() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let pane_id = "7e0e7e0e-0000-4000-8000-000000000694";
    let mut pane = Pane::attach_with(
        &fixture,
        pane_id,
        false,
        "'WORKROOM_SESSION_TITLE=agent pane' WORKROOM_SESSION_WORKROOM=wr-694 \
         WORKROOM_SESSION_HOSTNAME=mac-a.local",
    );
    pane.type_line("echo \"PANE-\"\"UP\"");
    assert!(
        pane.read_until("PANE-UP\r\n", Duration::from_secs(30))
            .contains("PANE-UP\r\n"),
        "the pane's shell never started"
    );
    let binary = INSTALLED_DAEMON;
    let host = |args: &str| -> (bool, Value) {
        let output = fixture
            .ssh()
            .arg(format!(
                "WORKROOM_DAEMON={} {binary} {args} --json",
                fixture.socket
            ))
            .output()
            .expect("ssh");
        let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
        let envelope = serde_json::from_str(&stdout)
            .unwrap_or_else(|e| panic!("{args}: no envelope ({e}): {stdout}"));
        (output.status.success(), envelope)
    };
    let (ok, set) = host(&format!(
        "api call session.label '{{\"target\":\"{pane_id}\",\"label\":\"host web\"}}'"
    ));
    assert!(ok, "{set}");
    assert_eq!(set["result"]["changed"], true, "{set}");
    assert_eq!(set["result"]["session"]["label"], "host web", "{set}");
    let (ok, resolved) = host("sessions 'host web'");
    assert!(ok, "{resolved}");
    assert_eq!(resolved["sessions"][0]["id"], pane_id, "{resolved}");
    let (ok, old) = host("sessions 'agent pane'");
    assert!(!ok, "the old label names nothing: {old}");
    assert_eq!(old["error"]["kind"], "TargetNotFound", "{old}");
    let (ok, again) = host(&format!(
        "api call session.label '{{\"target\":\"{pane_id}\",\"label\":\"host web\"}}'"
    ));
    assert!(ok, "{again}");
    assert_eq!(again["result"]["changed"], false, "{again}");
    let (ok, cleared) = host("api call session.label '{\"target\":\"host web\",\"label\":\"\"}'");
    assert!(ok, "{cleared}");
    assert_eq!(
        cleared["result"]["session"]["label"],
        Value::Null,
        "{cleared}"
    );

    pane.type_line("exit");
    assert!(
        pane.exit_code(Duration::from_secs(20)).is_some(),
        "the pane's session did not end"
    );
}

/// Two Macs on one remote workroom (#255): Mac A's session carries its workroom and title to the
/// host, Mac B finds it in the host's list and A's layout in the Layout service, and reattaches to
/// the same shell; A dropping its link leaves B attached; a close on A ends the session for B too;
/// and the layout outlives a reboot of the host, beside the screens on its disk.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_two_clients_share_a_workroom_its_sessions_and_its_layout() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "7E0E7E0E-0000-4000-8000-000000000255";
    let workroom = "4C0F5F2E-2B49-4C4D-9C1E-6A1B2B3C0255";
    let mut mac_a = Pane::attach_with(
        &fixture,
        session,
        false,
        &format!("WORKROOM_SESSION_WORKROOM={workroom} 'WORKROOM_SESSION_TITLE=Terminal 7'"),
    );
    mac_a.type_line("echo A-WAS-HERE");
    assert!(
        mac_a
            .read_until("A-WAS-HERE", Duration::from_secs(20))
            .contains("A-WAS-HERE")
    );

    // Mac B's view of the host: the session, tagged, and A's layout.
    let mut relay = fixture.relay();
    let client = &mut relay.client;
    client.handshake();
    client.send(Service::Control, 2, Frame::control(FrameKind::List));
    let list = client.envelope(Service::Control, 2, Duration::from_secs(10));
    let listed = String::from_utf8_lossy(&list.payload).into_owned();
    assert!(
        listed.contains(workroom),
        "the session's workroom: {listed:?}"
    );
    assert!(
        listed.contains("Terminal 7"),
        "the session's title: {listed:?}"
    );

    let layout =
        json!({"schemaVersion": 1, "target": {"targetID": workroom, "tabs": []}}).to_string();
    let put = client.request(
        Service::Layout,
        3,
        &json!({"version": 1, "method": "put", "key": workroom, "expected": 0, "blob": layout}),
    );
    assert_eq!(put["result"]["revision"], 1, "{put}");
    let mut other = fixture.relay();
    other.client.handshake();
    let got = other.client.request(
        Service::Layout,
        2,
        &json!({"version": 1, "method": "get", "key": workroom}),
    );
    assert_eq!(
        got["result"],
        json!({"revision": 1, "blob": layout}),
        "{got}"
    );

    // Mac B reattaches to the same shell and is shown what A left on it.
    let mut mac_b = Pane::attach(&fixture, session, true);
    assert!(
        mac_b
            .read_until("A-WAS-HERE", Duration::from_secs(20))
            .contains("A-WAS-HERE")
    );

    // Mac A quits: its link drops, and B carries on in the same shell.
    drop(mac_a);
    mac_b.type_line("echo B-STILL-HERE");
    assert!(
        mac_b
            .read_until("B-STILL-HERE", Duration::from_secs(20))
            .contains("B-STILL-HERE")
    );

    // A close on either Mac ends the session for both: B's pane exits with the shell.
    let mut id = [0u8; 16];
    for (index, byte) in session.replace('-', "").as_bytes().chunks(2).enumerate() {
        id[index] = u8::from_str_radix(std::str::from_utf8(byte).unwrap(), 16).unwrap();
    }
    client.send(
        Service::Control,
        4,
        Frame::new(FrameKind::Kill, id.to_vec()),
    );
    assert!(
        mac_b.exit_code(Duration::from_secs(20)).is_some(),
        "B's pane outlived a session closed elsewhere"
    );
    drop(relay);
    drop(other);

    // The layout is on the host's disk: a reboot keeps it.
    fixture.reboot();
    let mut after = fixture.relay();
    after.client.handshake();
    let kept = after.client.request(
        Service::Layout,
        2,
        &json!({"version": 1, "method": "get", "key": workroom}),
    );
    assert_eq!(kept["result"]["revision"], 1, "{kept}");
}

/// The fixture's supervisor is what makes the remote daemon persistent: it must bring a killed
/// daemon back, and a new relay must reach the new one.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_the_supervisor_restarts_a_crashed_agent() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    // Anchored on the supervisor's argv0, so it matches the supervised daemon and never this
    // command's own shell.
    let pid = |out: &str| out.trim().parse::<u32>().ok();
    let before =
        pid(&fixture.run(SUPERVISED_DAEMON)).expect("exactly one supervised daemon is running");

    fixture.run(&format!("kill -KILL {before}"));
    assert!(
        fixture.wait_for(&format!("{SUPERVISED_DAEMON} || true"), |out| pid(out)
            .is_some_and(|after| after != before)),
        "the supervisor did not restart the daemon"
    );

    // Serving again, not merely running: `list` handshakes, so it succeeds only once the new daemon
    // has rebound the socket. Then a relay reaches it.
    let list = format!("workroomd list --socket {} && echo SERVING", fixture.socket);
    assert!(
        fixture.wait_for(&list, |out| out.contains("SERVING")),
        "the restarted daemon never served"
    );
    let mut relay = fixture.relay();
    relay.client.handshake();
    let status = relay
        .client
        .request(Service::Status, 1, &json!({"method": "status"}));
    assert!(status["error"]["unsupported"].is_string(), "{status}");
}

/// A remote run tab's run (#522), over real ssh into a Linux host, as the app makes it: a pane
/// attaches with the run's variables, and the host's daemon runs the command under its run
/// supervisor. Stop parks it and Restart runs it again in the same session, both asked of the
/// daemon by session id; it outlives a dropped link; and Quit ends the session and, on Linux too,
/// whatever its launcher left running in it.
#[test]
#[ignore = "needs the ssh container fixture: vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_a_run_runs_on_the_host_and_answers_stop_restart_and_quit() {
    let Some(fixture) = plain_fixture() else {
        return;
    };
    let session = "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e52";
    let status_file = format!(
        "{}/{session}.status",
        Path::new(&fixture.socket).with_extension("runs").display()
    );
    let status = || {
        fixture
            .run(&format!("cat {status_file} 2>/dev/null || true"))
            .trim()
            .to_string()
    };
    // A launcher that forks a server into a process group of its own, which ignores the
    // supervisor's Ctrl-C, as a `bin/dev` does. `$((40+2))` keeps the marker out of the tty's echo.
    let command = "set -m; (trap '' INT HUP TERM; exec sleep 600) & echo LEAF=$!; \
                   echo RUN-$((40+2)); wait";
    let env = format!(
        "WORKROOM_SESSION_RUN=1 {}",
        sh_quoted(&format!("WORKROOM_SESSION_COMMAND={command}"))
    );
    let mut pane = Pane::attach_with(&fixture, session, false, &env);
    let seen = pane.read_until("RUN-42", Duration::from_secs(20));
    let first_leaf = number_after(&seen, "LEAF=").unwrap_or_else(|| panic!("no leaf in {seen:?}"));
    assert!(
        fixture.wait_for(&format!("cat {status_file}"), |out| out
            .starts_with("running ")),
        "the run never reported running: {:?}",
        status()
    );

    let mut control = fixture.relay();
    control.client.handshake();
    let mut signal = |stream: u32, signal: u8| {
        let mut payload = session_id_bytes(session);
        payload.push(signal);
        control.client.send(
            Service::Control,
            stream,
            Frame::new(FrameKind::Signal, payload),
        );
        let reply = control
            .client
            .envelope(Service::Control, stream, Duration::from_secs(10));
        let mut frames = FrameDecoder::new();
        frames.push(&reply.payload);
        frames
            .next_frame()
            .ok()
            .flatten()
            .map(|frame| frame.kind)
            .expect("a signal reply")
    };

    // Stop parks it in its session; Restart runs it again there.
    assert_eq!(signal(10, 2), FrameKind::Acknowledged);
    assert!(
        fixture.wait_for(&format!("cat {status_file}"), |out| out.trim()
            == "stopped 1"),
        "the run did not park on Stop: {:?}",
        status()
    );
    assert_eq!(signal(11, 1), FrameKind::Acknowledged);
    assert!(
        fixture.wait_for(&format!("cat {status_file}"), |out| out
            .starts_with("running ")),
        "the run did not start again on Restart: {:?}",
        status()
    );
    let seen = pane.read_until("LEAF=", Duration::from_secs(10));
    let second_leaf = seen
        .rmatch_indices("LEAF=")
        .next()
        .and_then(|(at, _)| number_after(&seen[at..], "LEAF="))
        .unwrap_or_else(|| panic!("no second leaf in {seen:?}"));
    assert!(
        fixture
            .run(&format!("workroomd list --socket {}", fixture.socket))
            .contains(session),
        "the restart replaced the session"
    );

    // The link drops and comes back: the run carried on.
    drop(pane);
    std::thread::sleep(Duration::from_secs(2));
    assert!(
        status().starts_with("running "),
        "the run ended with its link: {:?}",
        status()
    );
    let mut again = Pane::attach_with(&fixture, session, true, &env);
    std::thread::sleep(Duration::from_secs(1));
    let seen = again.read_until("RUN-42", Duration::from_secs(10));
    assert!(
        !seen.contains("has ended"),
        "the reattach found no run: {seen:?}"
    );

    // Quit ends the run, its session and everything the launcher left in it.
    assert_eq!(signal(12, 3), FrameKind::Acknowledged);
    assert!(
        fixture.wait_for(
            &format!("workroomd list --socket {}", fixture.socket),
            |out| !out.contains(session)
        ),
        "the session outlived its run's quit"
    );
    for leaf in [first_leaf, second_leaf] {
        assert!(
            fixture.wait_for(
                &format!("kill -0 {leaf} 2>/dev/null && echo alive || echo gone"),
                |out| out.trim() == "gone"
            ),
            "the server the run left ({leaf}) outlived it"
        );
    }
}

/// A session id's 16 bytes, as a control frame carries them.
fn session_id_bytes(session: &str) -> Vec<u8> {
    let hex: String = session.chars().filter(|c| *c != '-').collect();
    (0..16)
        .map(|i| u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).expect("a hex session id"))
        .collect()
}

// ---------------------------------------------------------------------------
// The systemd variant of the fixture (#665): `WR_FIXTURE_SYSTEMD=1 run.sh`, a box that boots
// systemd with logind and pam_systemd. These run only there, and the plain fixture skips them.
// Each sets the box's logind and the user's linger as root, through the container runtime, then
// starts the daemon with the app's own start script over one ssh login, as an SSH host's connect
// does. Whether the daemon outlives logins is checked through the runtime too, which opens none.

/// Where the app's start script puts the screens on the fixture.
const SYSTEMD_SCREENS: &str = "/home/workroom/.local/state/workroom/screens";

/// The systemd fixture, or `None` (and the test passes untested) on any other.
fn systemd_fixture() -> Option<Fixture> {
    let systemd = std::env::var("WR_SSH_FIXTURE_SYSTEMD").as_deref() == Ok("1");
    fits(
        systemd,
        "needs WR_FIXTURE_SYSTEMD=1 vcs/scripts/ssh-fixture/run.sh",
        fixture_required(),
    )
    .then(fixture)
}

impl Fixture {
    /// Runs `script` on the box as `user` through the container runtime: no ssh, so no login.
    fn on_box(&self, user: &str, script: &str) -> (bool, String) {
        let need = |name: &str| std::env::var(name).unwrap_or_else(|_| panic!("{name} is unset"));
        let output = Command::new(need("WR_SSH_FIXTURE_RUNTIME"))
            .args(["exec", "--user", user, &need("WR_SSH_FIXTURE_CONTAINER")])
            .args(["sh", "-c", script])
            .output()
            .expect("run the container runtime");
        (
            output.status.success(),
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            ),
        )
    }

    /// A box with no daemon and no login of the user's left, logind set to end a user's processes
    /// at logout or not, and the user lingering or not.
    fn systemd_box(&self, kill_user_processes: bool, linger: bool) {
        let kill = if kill_user_processes { "yes" } else { "no" };
        let linger = if linger { "enable" } else { "disable" };
        let (ok, output) = self.on_box(
            "root",
            &format!(
                "loginctl disable-linger workroom; loginctl terminate-user workroom 2>/dev/null; \
                 pkill -KILL -f '^{INSTALLED_DAEMON}[^ ]* serve'; rm -f {socket}; \
                 printf '[Login]\\nKillUserProcesses={kill}\\n' \
                   > /etc/systemd/logind.conf.d/fixture.conf && \
                 systemctl restart systemd-logind && loginctl {linger}-linger workroom",
                socket = self.socket
            ),
        );
        assert!(ok, "the box wasn't set up: {output}");
        self.wait_for_no_login();
    }

    /// Waits until no ssh login of the user's is open, as after the app's ssh ends. By sshd's own
    /// processes, not logind's list: a session whose processes outlive it stays listed, closing.
    fn wait_for_no_login(&self) {
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            if !self.on_box("root", "pgrep -f '^sshd: workroom'").0 {
                return;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        panic!("the user's logins never closed");
    }

    /// The app's start, over one ssh login that then closes. Returns its report.
    fn systemd_start(&self) -> String {
        let (status, output) = self.bootstrap(
            "start",
            &[INSTALLED_DAEMON, &self.socket, SYSTEMD_SCREENS, "never"],
            None,
        );
        assert_eq!(status, Some(0), "start: {output}");
        assert_eq!(
            reported(&output, "serving").as_deref(),
            Some("yes"),
            "{output}"
        );
        output
    }

    /// Whether a daemon answers on the socket, asked with no login open.
    fn serving(&self) -> bool {
        self.on_box(
            "workroom",
            &format!("{INSTALLED_DAEMON} list --socket {}", self.socket),
        )
        .0
    }

    /// The cgroup a process runs in, as `/proc/<pid>/cgroup` names it.
    fn cgroup(&self, pid: u32) -> String {
        let (ok, output) = self.on_box("root", &format!("cat /proc/{pid}/cgroup"));
        assert!(ok, "no process {pid}: {output}");
        output
    }

    /// No login open for 15 s, longer than the 10 s a user manager outlives the last login by,
    /// then whether the daemon still answers.
    fn serving_after_every_login_closed(&self) -> bool {
        self.wait_for_no_login();
        std::thread::sleep(Duration::from_secs(15));
        self.serving()
    }
}

/// A server whose logind ends a user's processes at logout, and a user who doesn't linger: the
/// daemon dies with the start's ssh login, as the app's survival check then reports. The start
/// itself can't tell, so it still says it served.
#[test]
#[ignore = "needs the systemd ssh fixture: WR_FIXTURE_SYSTEMD=1 vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_systemd_logout_ends_the_daemon_of_a_user_who_does_not_linger() {
    let Some(fixture) = systemd_fixture() else {
        return;
    };
    fixture.systemd_box(true, false);
    let output = fixture.systemd_start();
    assert!(
        reported(&output, "systemd-run-failed").is_none(),
        "{output}"
    );
    let pid: u32 = reported(&output, "started")
        .and_then(|pid| pid.parse().ok())
        .unwrap_or_else(|| panic!("no pid in {output}"));
    // logind ends the login's scope as the ssh closes; its pid may already be gone.
    let deadline = Instant::now() + Duration::from_secs(5);
    while fixture.serving() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(!fixture.serving(), "logout didn't end the daemon");
    assert!(
        !fixture.on_box("root", &format!("kill -0 {pid}")).0,
        "the daemon's process outlived the logout"
    );
}

/// The same server, and a user who lingers: the daemon runs as a unit under the user's own
/// systemd manager, outlives every login, keeps a session's shell for a reattach, and a hand-off
/// to a newer build keeps its pid, its unit and the session.
#[test]
#[ignore = "needs the systemd ssh fixture: WR_FIXTURE_SYSTEMD=1 vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_systemd_a_lingering_users_daemon_outlives_every_login_and_a_hand_off() {
    let Some(fixture) = systemd_fixture() else {
        return;
    };
    fixture.systemd_box(true, true);
    let output = fixture.systemd_start();
    assert!(
        reported(&output, "systemd-run-failed").is_none(),
        "{output}"
    );
    let daemon: u32 = reported(&output, "started")
        .and_then(|pid| pid.parse().ok())
        .unwrap_or_else(|| panic!("no pid in {output}"));
    let cgroup = fixture.cgroup(daemon);
    assert!(
        cgroup.contains("/user@") && cgroup.contains("/workroomd-"),
        "not in a user unit: {cgroup}"
    );

    let session = "7b7b7b7b-0000-4000-8000-000000006650";
    let mut pane = Pane::attach(&fixture, session, false);
    std::thread::sleep(Duration::from_millis(500));
    pane.type_line("echo SHELL=$$ MARK-$((600+65))");
    let seen = pane.read_until("MARK-665", Duration::from_secs(10));
    let shell = number_after(&seen, "SHELL=").unwrap_or_else(|| panic!("no shell pid in {seen:?}"));
    drop(pane);

    assert!(
        fixture.serving_after_every_login_closed(),
        "the daemon died with no login open"
    );
    assert!(
        fixture
            .on_box("root", &format!("kill -0 {daemon} {shell}"))
            .0
    );
    let mut pane = Pane::attach(&fixture, session, true);
    let seen = pane.read_until("MARK-665", Duration::from_secs(10));
    assert!(seen.contains("MARK-665"), "the session was lost: {seen:?}");
    drop(pane);

    // A newer app whose daemon changed, handed off to as the bootstrap does.
    let elf = PathBuf::from(
        std::env::var("WR_SSH_FIXTURE_DAEMON").expect("run.sh exports WR_SSH_FIXTURE_DAEMON"),
    );
    let newer = daemon_update(&elf, "workroomd-newer-systemd");
    let newer_sha = sha256_hex(&newer);
    let (status, output) = fixture.bootstrap(
        "probe",
        &[
            INSTALLED_DAEMON,
            &fixture.socket,
            "1",
            &newer_sha,
            &newer_sha,
            "/run/workroom/ghostty",
        ],
        None,
    );
    assert_eq!(status, Some(0), "probe: {output}");
    let (status, output) = fixture.bootstrap(
        "install",
        &[INSTALLED_DAEMON, &fixture.socket, "1", &newer_sha],
        Some(&newer),
    );
    assert_eq!(status, Some(0), "install: {output}");
    assert_eq!(
        reported(&output, "outcome").as_deref(),
        Some("handed-off"),
        "{output}"
    );
    assert_eq!(fixture.cgroup(daemon), cgroup, "the hand-off left its unit");
    assert!(
        fixture.serving_after_every_login_closed(),
        "the handed-off daemon died with no login open"
    );
    assert!(
        fixture
            .on_box("root", &format!("kill -0 {daemon} {shell}"))
            .0
    );
    let mut pane = Pane::attach(&fixture, session, true);
    let seen = pane.read_until("MARK-665", Duration::from_secs(10));
    assert!(
        seen.contains("MARK-665"),
        "the hand-off lost the session: {seen:?}"
    );
}

/// A default server (KillUserProcesses=no) and a user who doesn't linger: today's start, in the
/// login's session scope, which outlives every login. A unit there would stop with the user's
/// manager about 10 s after the last login.
#[test]
#[ignore = "needs the systemd ssh fixture: WR_FIXTURE_SYSTEMD=1 vcs/scripts/ssh-fixture/run.sh"]
fn over_ssh_systemd_a_default_server_keeps_todays_start() {
    let Some(fixture) = systemd_fixture() else {
        return;
    };
    fixture.systemd_box(false, false);
    let output = fixture.systemd_start();
    assert!(
        reported(&output, "systemd-run-failed").is_none(),
        "{output}"
    );
    let pid: u32 = reported(&output, "started")
        .and_then(|pid| pid.parse().ok())
        .unwrap_or_else(|| panic!("no pid in {output}"));
    assert!(
        fixture.cgroup(pid).contains("/session-"),
        "a user who doesn't linger got a unit"
    );
    assert!(
        fixture.serving_after_every_login_closed(),
        "the daemon died with no login open"
    );
}
