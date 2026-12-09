//! `workroomd hand-off` and `workroomd handoff-check`: replacing a running daemon with a new build.
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use super::{DAEMON_UNAVAILABLE, flag, handshake};
use crate::daemon::handoff;
use crate::daemon::serve;
use wr_protocol::envelope::{Envelope, EnvelopeDecoder, MIN_HANDOFF_VERSION, Service};
use wr_protocol::frame::{Frame, FrameDecoder, FrameKind};

/// `hand-off`'s exit status when the daemon was never asked, because it predates the request. It
/// keeps running, and a client talks to it over the versioned envelope.
const PREDATES_HAND_OFF: u8 = 3;

pub fn run_hand_off(args: &[String]) -> ExitCode {
    let (Some(socket), Some(binary)) = (
        flag(args, "--socket").map(PathBuf::from),
        flag(args, "--binary").map(PathBuf::from),
    ) else {
        eprintln!("error: hand-off needs --socket <path> and --binary <path>");
        return ExitCode::FAILURE;
    };
    let Some(mut stream) = serve::connect(&socket) else {
        eprintln!("error: no daemon listening on {}", socket.display());
        return ExitCode::from(DAEMON_UNAVAILABLE);
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let Ok(version) = handshake(&mut stream) else {
        return ExitCode::from(DAEMON_UNAVAILABLE);
    };
    if version < MIN_HANDOFF_VERSION {
        eprintln!("the daemon predates hand-off (protocol {version}), so it keeps running");
        return ExitCode::from(PREDATES_HAND_OFF);
    }
    // Longer than `list`: the daemon answers once the new binary has checked every session, and it
    // may first wait out a running repository command (`handoff::QUIET_TIMEOUT`).
    let force = args.iter().any(|a| a == "--force");
    match request_hand_off(
        &mut stream,
        &socket,
        &binary,
        force,
        Duration::from_secs(30),
    ) {
        Answer::Current => {
            println!("current");
            ExitCode::SUCCESS
        }
        Answer::HandedOff => {
            println!("handed off");
            ExitCode::SUCCESS
        }
        Answer::Refused(reason) => {
            eprintln!("error: {reason}");
            ExitCode::FAILURE
        }
        Answer::Unsent => ExitCode::FAILURE,
        Answer::Unanswered => {
            eprintln!("error: the daemon closed without answering");
            ExitCode::FAILURE
        }
        Answer::NewProgramSilent => {
            eprintln!("error: the new daemon did not answer, so its sessions may be lost");
            ExitCode::FAILURE
        }
    }
}

/// How a daemon answered a hand-off request ([`request_hand_off`]).
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Answer {
    /// The binary is this daemon build already, so nothing was replaced (never when forced).
    Current,
    /// The program was replaced, and the new one greets on the same socket.
    HandedOff,
    /// The daemon refused, or the exec failed, in these words (a `HandOffError`'s text). Nothing
    /// changed.
    Refused(String),
    /// The request could not be written.
    Unsent,
    /// The daemon closed the connection, or went quiet for the whole timeout, without a word.
    Unanswered,
    /// It said it was handing off, but no program greeted on the socket afterwards: its sessions
    /// may be lost.
    NewProgramSilent,
}

/// Asks the daemon on `stream`, already greeted and at least `MIN_HANDOFF_VERSION`, to replace
/// its program with `binary` (`force` even when that is this daemon build), and waits up to
/// `timeout` for its answer. After "handing off", the program on `socket` must greet a new
/// connection within ten seconds.
pub(crate) fn request_hand_off(
    stream: &mut std::os::unix::net::UnixStream,
    socket: &std::path::Path,
    binary: &std::path::Path,
    force: bool,
    timeout: Duration,
) -> Answer {
    let mut payload = vec![u8::from(force)];
    payload.extend_from_slice(std::os::unix::ffi::OsStrExt::as_bytes(binary.as_os_str()));
    let request = Frame::new(FrameKind::HandOff, payload);
    if stream
        .write_all(&Envelope::new(Service::Control, 0, request.encode()).encode())
        .is_err()
    {
        return Answer::Unsent;
    }
    let _ = stream.set_read_timeout(Some(timeout));
    let mut decoder = EnvelopeDecoder::new();
    let mut buffer = [0u8; 8192];
    let mut handing_off = false;
    loop {
        while let Ok(Some(envelope)) = decoder.next_envelope() {
            let mut frames = FrameDecoder::new();
            frames.push(&envelope.payload);
            while let Ok(Some(frame)) = frames.next_frame() {
                match frame.kind {
                    FrameKind::Acknowledged if frame.payload == b"current" => {
                        return Answer::Current;
                    }
                    FrameKind::Acknowledged => handing_off = true,
                    FrameKind::Failure => {
                        return Answer::Refused(String::from_utf8_lossy(&frame.payload).into());
                    }
                    _ => {}
                }
            }
        }
        match stream.read(&mut buffer) {
            Ok(0) | Err(_) => break,
            Ok(n) => decoder.push(&buffer[..n]),
        }
    }
    if !handing_off {
        return Answer::Unanswered;
    }
    // The exec closed that connection. The socket was never unbound, so this connects at once and
    // the new program greets it as soon as it has adopted every session.
    let answered = serve::connect(socket).is_some_and(|mut stream| {
        let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
        handshake(&mut stream).is_ok()
    });
    if answered {
        Answer::HandedOff
    } else {
        Answer::NewProgramSilent
    }
}

/// `workroomd handoff-check <table>`: whether a hand-off table parses, and how many entries it has.
pub fn run_handoff_check(args: &[String]) -> ExitCode {
    match args.get(1) {
        Some(table) => match handoff::check_table(std::path::Path::new(table)) {
            Ok(count) => {
                println!("ok {count}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("error: {e}");
                ExitCode::FAILURE
            }
        },
        None => {
            eprintln!("error: handoff-check needs <table>");
            ExitCode::FAILURE
        }
    }
}
