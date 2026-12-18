//! The Terminal service and its Control frames on one connection: Attach, Input, Resize, List,
//! Kill, Signal, Retag, KillAll and HandOff. `daemon::serve` hands every Terminal and Control
//! envelope here; the frames' payloads are `wr_protocol::terminal`'s.

use std::ffi::{OsStr, OsString};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::daemon::rpc::{self, SharedWriter};
use crate::daemon::transport::Closer;
use crate::terminal::pty::Size;
use crate::terminal::session::{
    ClientIdentity, Found, Recipe, RunSignalError, SessionId, SessionInfo, SessionSpec,
    SessionStore,
};
use crate::terminal::shell;
use wr_protocol::envelope::{Envelope, MAX_ENVELOPE_PAYLOAD, Service};
use wr_protocol::frame::{
    Frame, FrameDecoder, FrameKind, HEADER_SIZE, MAX_PAYLOAD_SIZE, RunSignal,
};
use wr_protocol::terminal::{
    AttachRequest, MAX_WORKROOM_BYTES, SessionDescriptor, decode_resize, decode_retag,
};

/// The session one connection is attached to, if any, and which attachment of it this is.
pub(crate) struct Attachment {
    id: Option<SessionId>,
    /// Identifies THIS attachment, so ending this connection cannot detach a client that has since
    /// taken the session over.
    token: u64,
    /// Ends this connection: a probed client that stops answering is closed with it (ADR 0075).
    closer: Closer,
    /// The environment of the ssh login this connection's `relay` runs in (`FrameKind::Peer`),
    /// which the host-environment sessions it creates are built from (ADR 0074). None until a
    /// `Peer` frame came, and for one that carried none.
    peer: Option<Vec<(OsString, OsString)>>,
    /// A `Peer` frame came: any later one is ignored.
    peer_taken: bool,
}

impl Attachment {
    /// The attachment of the connection `closer` ends, attached to nothing yet.
    pub(crate) fn new(closer: Closer) -> Attachment {
        Attachment {
            id: None,
            token: 0,
            closer,
            peer: None,
            peer_taken: false,
        }
    }

    /// The connection has ended. The session keeps its reader; only the client goes. There is
    /// nothing to stop and nothing to join — which is also why a detached session keeps draining
    /// its pty instead of wedging the shell behind a full output queue.
    ///
    /// `reason` is why it ended, for the log line the client's leaving writes.
    pub(crate) fn end(self, sessions: &SessionStore, reason: &str) {
        if let Some(id) = self.id {
            sessions.detach(id, self.token, reason);
        }
    }
}

/// Handles one Terminal or Control envelope. Returns a reply to send, if any.
///
/// `send` is passed in as well as a reply being returned, because the Attach arm must emit
/// `Attached` BEFORE the session paints the screen behind it — and the painting happens inside
/// `SessionStore::attach`, under the lock that keeps it from being interleaved with live output.
/// `peer` names the connection in the log lines a kill or a hand-off writes.
pub(crate) fn dispatch(
    envelope: &Envelope,
    sessions: &SessionStore,
    attachment: &mut Attachment,
    peer: &str,
    writer: &SharedWriter,
    send: &dyn Fn(&[u8]) -> bool,
) -> Option<Envelope> {
    let mut frames = FrameDecoder::new();
    frames.push(&envelope.payload);
    let frame = frames.next_frame().ok().flatten()?;

    let reply = |frame: Frame| {
        Some(Envelope::new(
            envelope.service,
            envelope.stream,
            frame.encode(),
        ))
    };

    match frame.kind {
        FrameKind::Attach => {
            let request = AttachRequest::decode(&frame.payload)?;
            let id = request.id?;
            // A remote pane's attach asks to be probed, so a client whose Mac has gone stops
            // counting as attached (#593) and has this connection closed, which ends its relay
            // (ADR 0075). Read from the environment the relay forwards whole, so any relay carries
            // it.
            let keepalive = crate::terminal::session::keepalive_requested(&request.env)
                .then(|| Arc::clone(&attachment.closer));
            // A new session must register its first client before its reader starts: a command
            // such as `echo` can exit before attach, taking its output and exit status with it.
            let attach = || {
                send(
                    &Envelope::new(
                        Service::Control,
                        envelope.stream,
                        Frame::control(FrameKind::Attached).encode(),
                    )
                    .encode(),
                )
                .then_some(())
                .ok_or(crate::terminal::session::SessionError::NotFound(
                    id.to_hyphenated(),
                ))?;
                sessions.attach_client(
                    id,
                    Arc::clone(writer),
                    envelope.stream,
                    Size {
                        columns: request.columns,
                        rows: request.rows,
                        x_pixels: request.x_pixels,
                        y_pixels: request.y_pixels,
                    },
                    // Cloned: the losing create of two attaches after it (#826).
                    keepalive.clone(),
                    ClientIdentity {
                        kind: request.client,
                        hostname: request.hostname.clone(),
                        peer: Some(peer.to_string()),
                    },
                )
            };
            // Refused, not created, for a client that asked to attach only to what exists: see
            // `AttachRequest::existing_only`. Before any `Attached`, so the client can tell it
            // apart from a failure on a session it is already showing.
            //
            // Read ONCE, for both this and the choice below: read twice, a session that exited in
            // between would pass the refusal and then be created. With one read, that race ends in
            // `attach()` finding nothing, which the client already takes as "ended".
            let found = sessions.found(id);
            let exists = found == Found::Live;
            let run = crate::terminal::run::is_requested(&request.env);
            // A remote pane's attach carries its tab's resume record from the start (#826): its
            // session gone after a host restart is made again here, under the same id, running the
            // record, rather than shown ended or as its frozen last screen. Never a run, which
            // keeps its stopped tab (ADR 0058), nor under a root daemon, whose sessions never
            // resume (ADR 0082), nor a session that ended under this daemon (`SessionStore::found`:
            // a tab another Mac closed, a terminal API `close`): all are refused as before, and an
            // attach with no record too.
            let resumes = request.resume.is_some()
                && !run
                && found == Found::EndedWithItsDaemon
                && crate::terminal::resume::daemon_accepts_reports();
            if request.existing_only && !exists && !resumes {
                // A session that ended with its host, whose last screen was kept (#232,
                // `crate::terminal::screens`): `Attached`, the screen, and nothing after.
                // `attachment` stays unset, so this connection's input and resizes go nowhere, and
                // the pane shows the screen until its user closes it. Chunked, as
                // `SessionStore::attach` chunks a repaint: `Frame::encode` panics above the frame
                // cap.
                let ended = sessions
                    .hooks()
                    .screens
                    .get()
                    .and_then(|screens| screens.render(id, request.columns, request.rows));
                //
                // A remote pane's connection (`AttachRequest::host_environment`) is then closed, so
                // its `relay` exits: attached to no session, it has no keepalive probe and no
                // service deadline (ADR 0075), and would otherwise last as long as the pane stays
                // open. After its screen it is first told the session ended, so its client holds
                // the screen rather than reading the close as a lost link to attach again.
                let refusal = || {
                    Frame::new(
                        FrameKind::Failure,
                        format!("session ended: {}", id.to_hyphenated()).into_bytes(),
                    )
                };
                let remote = request.host_environment;
                if let Some(screen) = ended {
                    let attached = Frame::control(FrameKind::Attached).encode();
                    if send(&Envelope::new(Service::Control, envelope.stream, attached).encode()) {
                        let mut shown = true;
                        for chunk in screen.chunks(crate::terminal::session::READ_CHUNK) {
                            let output = Frame::new(FrameKind::Output, chunk.to_vec()).encode();
                            let output = Envelope::new(Service::Terminal, envelope.stream, output);
                            if !send(&output.encode()) {
                                shown = false;
                                break;
                            }
                        }
                        if shown && remote {
                            let ended = Envelope::new(
                                Service::Terminal,
                                envelope.stream,
                                refusal().encode(),
                            );
                            send(&ended.encode());
                        }
                    }
                    if remote {
                        (attachment.closer)();
                    }
                    return None;
                }
                if remote {
                    let refused =
                        Envelope::new(envelope.service, envelope.stream, refusal().encode());
                    send(&refused.encode());
                    (attachment.closer)();
                    return None;
                }
                return reply(refusal());
            }
            // Create on first attach, reattach afterwards. One code path, so a client that
            // crashed and came back does not have to know which case it is in.
            let result = if exists {
                attach().map_err(|e| e.to_string())
            } else {
                // Not `<shell>` with no arguments: see `shell::invocation`. Spawning the shell
                // bare cost the login profile and ghostty's shell integration, which showed up in
                // the app as panes stuck on the title the user's own prompt sets.
                // **The session's own variables do not reach the session's shell**, matching what
                // the Swift attach client has always done (`SessionAttachClient.makeRequest`
                // filters the same prefix before sending). Leaking them had two consequences, both
                // real: `workroomd attach` typed inside a pane picked up THAT pane's id and socket
                // from its own environment and attached a second relay to the session it was
                // running in, with the pty fanning output to both; and `run_attach`'s "was I
                // invoked by the app" test — which reads exactly these variables — was true for
                // anything the user typed in a pane, so the usage-instead-of-nested-shell guard
                // could never fire there.
                //
                // A remote pane attached from the Mac is built from this host instead, with only
                // the client's terminal and locale (`host_session`, ADR 0074).
                // A Mac pane's PATH has the app's own CLI already (`WorkroomCLI.panePath`); a host
                // pane's gets the daemon's folder when there is no bin folder (`bin_path`).
                // Its app's "Resume programs after a restart" (#827), from the variables it sent.
                let resume_off = !crate::terminal::resume::turned_on(&request.env);
                let recipe = if request.host_environment {
                    let host = sessions
                        .hooks()
                        .host
                        .session(&request.env, attachment.peer.as_deref());
                    Recipe {
                        run_shell: Some(OsString::from(&host.shell)),
                        environment: host.environment,
                        shell: host.shell,
                        resources: host.resources,
                        commands: host.commands,
                        resume_off,
                    }
                } else {
                    Recipe {
                        environment: request
                            .env
                            .iter()
                            .filter(|(key, _)| {
                                !key.to_string_lossy().starts_with("WORKROOM_SESSION_")
                            })
                            .cloned()
                            .collect(),
                        shell: shell::user_shell(request.shell.clone()),
                        resources: request
                            .resources
                            .clone()
                            .unwrap_or_default()
                            .to_string_lossy()
                            .into_owned(),
                        run_shell: request.shell.clone(),
                        commands: None,
                        resume_off,
                    }
                };
                let created = launch(
                    sessions,
                    Launch {
                        id,
                        recipe,
                        command: request.command.clone().unwrap_or_default(),
                        run,
                        cwd: request.cwd.as_deref(),
                        columns: request.columns,
                        rows: request.rows,
                        metadata: session_metadata(&request.env),
                        resume: request.resume.as_ref(),
                    },
                    |_| attach().map_err(|e| e.to_string()),
                );
                // Two Macs reconnecting after a host restart both found it gone (#826): the one
                // whose create lost the race attaches to the session the other made, which runs
                // the program once, rather than being told it ended.
                match created {
                    Err(_) if sessions.contains(id) => attach().map_err(|e| e.to_string()),
                    created => created,
                }
            };
            match result {
                Ok((_, granted)) => {
                    attachment.id = Some(id);
                    attachment.token = granted;
                    None
                }
                Err(reason) => reply(Frame::new(FrameKind::Failure, reason.into_bytes())),
            }
        }
        FrameKind::Input => {
            let id = attachment.id?;
            // Through the session, not straight at the pty, for two reasons: it writes with
            // `write_all` (the master is non-blocking, so a paste bigger than the pty's input queue
            // short-writes and the tail would be dropped in silence), and typing is also how a
            // client CLAIMS the session's size, which only the session can arbitrate.
            sessions.write_input(id, attachment.token, &frame.payload);
            None
        }
        FrameKind::Resize => {
            let id = attachment.id?;
            if let Some(size) = decode_resize(&frame.payload) {
                // Recorded always, applied only if this client owns the size or nobody does — a
                // background window resizing must not move the pty out from under whoever is
                // typing in another one.
                sessions.resize(id, attachment.token, size);
            }
            None
        }
        FrameKind::List => reply(list_reply(encode_descriptor_list(&sessions.list()))),
        FrameKind::Kill => {
            // Answered, not dropped: a request with no reply holds the app's request open until its
            // timeout.
            let Some(id) = frame.payload.get(..16).and_then(SessionId::from_slice) else {
                return reply(Frame::new(
                    FrameKind::Failure,
                    b"a kill names one 16-byte session id".to_vec(),
                ));
            };
            crate::note!(
                "kill of session {} requested by {}",
                id.to_hyphenated(),
                peer
            );
            kill_off_the_reader(sessions, id, writer, envelope.service, envelope.stream)
        }
        FrameKind::Signal => {
            let (Some(id), Some(signal)) = (
                frame.payload.get(..16).and_then(SessionId::from_slice),
                frame
                    .payload
                    .get(16)
                    .and_then(|byte| RunSignal::from_u8(*byte)),
            ) else {
                return reply(Frame::new(
                    FrameKind::Failure,
                    b"a signal names one 16-byte session id and a run signal".to_vec(),
                ));
            };
            match sessions.signal_run(id, signal) {
                Ok(()) => reply(Frame::control(FrameKind::Acknowledged)),
                Err(RunSignalError::NotFound) => reply(Frame::new(
                    FrameKind::Failure,
                    format!("no session {}", id.to_hyphenated()).into_bytes(),
                )),
                Err(RunSignalError::NotARun) => reply(Frame::new(
                    FrameKind::Failure,
                    format!("not a run session: {}", id.to_hyphenated()).into_bytes(),
                )),
                Err(RunSignalError::Failed(e)) => reply(Frame::new(
                    FrameKind::Failure,
                    format!("could not signal session {}: {e}", id.to_hyphenated()).into_bytes(),
                )),
            }
        }
        FrameKind::Retag => match decode_retag(&frame.payload) {
            Err(why) => reply(Frame::new(FrameKind::Failure, why.as_bytes().to_vec())),
            Ok((id, workroom)) if sessions.set_workroom(id, workroom) => {
                reply(Frame::control(FrameKind::Acknowledged))
            }
            Ok((id, _)) => reply(Frame::new(
                FrameKind::Failure,
                format!("no session {}", id.to_hyphenated()).into_bytes(),
            )),
        },
        // What `relay` knows about this connection: the environment of the ssh login it runs in,
        // held to the login variables (`host_session::login_environment`). Never answered: the
        // relay sends it into the client's stream, which expects no reply.
        FrameKind::Peer => {
            // The first one only: the relay sends one, straight after the greeting, so any later
            // one is the client's own and changes nothing.
            if !attachment.peer_taken {
                attachment.peer_taken = true;
                attachment.peer = crate::terminal::host_session::login_environment(&frame.payload);
            }
            None
        }
        FrameKind::KillAll => {
            crate::note!("kill of every session requested by {}", peer);
            sessions.kill_all();
            reply(Frame::control(FrameKind::Acknowledged))
        }
        // `Acknowledged` with "current" when the binary is this daemon build already (its CLI
        // commands may differ; `handoff::daemon_build`), "handing off"
        // just before the exec (which then ends this connection), and `Failure` with the reason
        // when it refused or the exec failed. See `crate::daemon::handoff`.
        FrameKind::HandOff => {
            let (&force, path) = frame.payload.split_first()?;
            let binary = PathBuf::from(OsStr::from_bytes(path));
            let handing_off = || {
                let frame = Frame::new(FrameKind::Acknowledged, b"handing off".to_vec());
                send(&Envelope::new(envelope.service, envelope.stream, frame.encode()).encode())
            };
            crate::note!(
                "hand-off to {} requested by {}{}",
                binary.display(),
                peer,
                if force != 0 { " (forced)" } else { "" }
            );
            match crate::daemon::handoff::hand_off(sessions, &binary, force != 0, handing_off) {
                Ok(()) => {
                    crate::note!("hand-off not needed: {} is this daemon", binary.display());
                    reply(Frame::new(FrameKind::Acknowledged, b"current".to_vec()))
                }
                Err(reason) => {
                    crate::note!("hand-off refused: {reason}");
                    let mut reason = reason.to_string().into_bytes();
                    reason.truncate(crate::daemon::handoff::MAX_REASON);
                    reply(Frame::new(FrameKind::Failure, reason))
                }
            }
        }
        _ => None,
    }
}

/// One session to start: its id, what its shell is built from, the command it runs (a run
/// session's, under its supervisor, with `run`), where, at what size, and its metadata.
pub(crate) struct Launch<'a> {
    pub id: SessionId,
    pub recipe: Recipe,
    pub command: OsString,
    pub run: bool,
    pub cwd: Option<&'a OsStr>,
    pub columns: u16,
    pub rows: u16,
    pub metadata: Vec<(String, String)>,
    /// The resume record a recreating attach sent (#825), which an interactive session runs in its
    /// folder (`resume::launch`). A run session never resumes (ADR 0058).
    pub resume: Option<&'a wr_protocol::terminal::ResumeRequest>,
}

/// Starts a session as an attach that creates one does, or the terminal API's `session.new`
/// (#693): its shell invoked from the recipe, a run's command under its supervisor, its pane and
/// daemon named in its environment and the daemon's bin folder first on its PATH; then
/// `register` before its reader starts (`SessionStore::create_then`). The recipe is kept, so a
/// `session.new` from this session builds the next one as this one was built. Why it failed, as
/// the `Failure` an attach is told.
pub(crate) fn launch<T>(
    sessions: &SessionStore,
    launch: Launch<'_>,
    register: impl FnOnce(SessionInfo) -> Result<T, String>,
) -> Result<T, String> {
    let Launch {
        id,
        recipe,
        command,
        run,
        cwd,
        columns,
        rows,
        metadata,
        resume,
    } = launch;
    let mut invocation = shell::invocation(
        &command.to_string_lossy(),
        &recipe.shell,
        &recipe.resources,
        &recipe.environment,
    );
    if run {
        invocation = run_invocation(
            sessions,
            id,
            command,
            recipe.run_shell.clone(),
            invocation.environment,
        )?;
    }
    identify(&mut invocation.environment, id, sessions.socket());
    // Its own resume token (ADR 0082), only for an interactive shell: a run or a one-off command
    // never resumes, and keeps no token another pane forwarded. Nor does a shell whose app turned
    // resume off (#827), which so accepts no reports.
    crate::terminal::resume::give_token(
        &mut invocation.environment,
        invocation.interactive,
        !recipe.resume_off,
    );
    // The daemon's bin folder first on its PATH (#695): its link and hooks made again first,
    // should something have taken them.
    crate::daemon::bin_dir::ensure();
    crate::terminal::bin_path::apply(
        &mut invocation,
        crate::daemon::bin_dir::folders(),
        recipe.commands.as_deref(),
    );
    // What a client sent under these names is another pane's, never this session's launch file.
    invocation.environment.retain(|(key, _)| {
        key != crate::terminal::resume::launch::FILE_VARIABLE
            && key != crate::terminal::resume::launch::HELPER_VARIABLE
    });
    // A resume (#825): the session's own shell runs the record's program in its folder at its
    // first prompt, as its first job. Only for an interactive shell, never a run, never under
    // a root daemon, whose sessions get no token (ADR 0082), and never for a session that ended
    // under this daemon (`SessionStore::found`, #826): those are declined at once, a new shell.
    // Nor for a session whose app turned resume off (#827), whatever record its attach sent.
    let resumed = resume
        .filter(|_| {
            !run && !recipe.resume_off
                && invocation.interactive
                && crate::terminal::resume::daemon_accepts_reports()
        })
        .filter(|_| match sessions.found(id) {
            Found::EndedWithItsDaemon => true,
            Found::EndedHere => {
                crate::note!(
                    "session {}: not resuming: it ended under this daemon",
                    id.to_hyphenated()
                );
                false
            }
            // Another attach made it first, so this create loses to it, and a session that ends
            // before this one is made ended here.
            Found::Live => false,
        })
        .and_then(|resume| resumed(sessions, id, &invocation, resume));
    #[cfg(feature = "test-support")]
    if resumed.is_some() {
        resume_create_pause();
    }
    // Asked to resume and can't: the app is told at once (`resumeDeclined`).
    let declined = resume.is_some() && resumed.is_none();
    let (invocation, record, launch_file) = match resumed {
        Some((prepared, record)) => (prepared.invocation, Some(record), Some(prepared.file)),
        None => (invocation, None, None),
    };
    // It starts in the record's folder, which its shell is left in.
    let resumed_cwd = record
        .as_ref()
        .and_then(|record| record.cwd.clone())
        .map(OsString::from);
    let cwd = resumed_cwd.as_deref().or(cwd);
    // The file its shell starts from, which `exec` replacing the shell changes
    // (`resume::Decline::stands`).
    let shell = record
        .as_ref()
        .and_then(|_| crate::terminal::process::image_of(Path::new(&invocation.program)));
    let mut failure = None;
    let created = sessions.create_then(
        SessionSpec {
            id,
            program: &invocation.program,
            argv0: invocation.arguments.first().map(|a| a.as_os_str()),
            args: &invocation.arguments[1..],
            env: &invocation.environment,
            cwd,
            columns,
            rows,
            metadata: &metadata,
            interactive: invocation.interactive,
        },
        |info| {
            // Before the reader starts, so the session's first status carries the record.
            if let (Some(record), Some(file)) = (record, launch_file.clone()) {
                sessions.resuming(id, record, file, shell);
            } else if declined {
                sessions.resume_declined_at_start(id);
            }
            register(info).map_err(|reason| {
                failure = Some(reason);
                crate::terminal::session::SessionError::NotFound(id.to_hyphenated())
            })
        },
    );
    match created {
        Ok(registered) => {
            sessions.remember_recipe(id, recipe);
            Ok(registered)
        }
        Err(error) => {
            // No session runs to claim it (another attach may have made this id first, whose own
            // file has another name): this call's file alone goes.
            if let Some(file) = &launch_file {
                crate::terminal::resume::launch::discard(file, id);
            }
            Err(failure.unwrap_or_else(|| error.to_string()))
        }
    }
}

/// A test's pause between a resume's launch file and its create (`WORKROOMD_TEST_RESUME_PAUSE_MS`),
/// so two attaches that found the same session gone both make their file before either creates,
/// and the one that loses is seen to discard its own (#826). Only a build with `test-support`
/// reads it.
#[cfg(feature = "test-support")]
fn resume_create_pause() {
    if let Some(millis) = std::env::var("WORKROOMD_TEST_RESUME_PAUSE_MS")
        .ok()
        .and_then(|millis| millis.parse().ok())
    {
        std::thread::sleep(std::time::Duration::from_millis(millis));
    }
}

/// Session `id`'s own shell, `invocation`, told of the launch file that resumes `resume`
/// (`resume::launch::prepare`), and the record its status starts with; `None`, logged by program
/// alone, when it can't: the session then starts as it would have, a new shell (ADR 0082: a
/// reported folder that is gone means no resume).
fn resumed(
    sessions: &SessionStore,
    id: SessionId,
    invocation: &shell::Invocation,
    resume: &wr_protocol::terminal::ResumeRequest,
) -> Option<(
    crate::terminal::resume::launch::Prepared,
    crate::terminal::resume::Whole,
)> {
    use crate::terminal::resume::launch;
    let record = launch::Launch {
        argv: resume.argv.clone(),
        cwd: resume.cwd.clone(),
        reported_at_ms: resume.reported_at_ms,
    };
    let program = crate::terminal::resume::program_name(&record.argv);
    let prepared = sessions
        .socket()
        .ok_or_else(|| std::io::Error::other("this daemon serves no socket"))
        .and_then(|socket| {
            let helper = resume_helper(crate::daemon::bin_dir::folders())?;
            launch::prepare(
                invocation,
                crate::terminal::bin_path::hooked(invocation, crate::daemon::bin_dir::folders()),
                &record,
                &launch::dir_beside(socket),
                id,
                &helper,
                |session| sessions.contains(session),
            )
        });
    match prepared {
        Ok(prepared) => {
            crate::note!("session {}: resuming {program}", id.to_hyphenated());
            Some((
                prepared,
                crate::terminal::resume::Whole {
                    argv: record.argv,
                    cwd: Some(record.cwd),
                    reported_at_ms: record.reported_at_ms,
                },
            ))
        }
        Err(error) => {
            crate::note!(
                "session {}: not resuming {program}: {error}",
                id.to_hyphenated()
            );
            None
        }
    }
}

/// The helper a resuming session's shell runs by path (`resume::launch::HELPER_VARIABLE`): the
/// `workroom` link in the daemon's bin folder (`bin_dir`), which every hand-off re-points at a
/// build of its own, so a shell still waiting to run it (a startup file asking for a passphrase)
/// when another daemon build takes over runs that one, not a copy whose daemon is gone and whose
/// file the next daemon removed (`own_copy::keep_now`'s sweep). That daemon, which carries the
/// waiting resume on (`Carried`'s `waiting`), is a build with `resume-launch` too. A daemon with
/// no bin folder (none serving a socket, or one whose folder could not be made) names its own file
/// instead, by a path any process can run (`own_copy::binary_path`).
fn resume_helper(folders: Option<&crate::daemon::bin_dir::Folders>) -> std::io::Result<PathBuf> {
    match folders {
        Some(folders) => Ok(folders.bin.join(crate::daemon::bin_dir::LINK)),
        None => crate::daemon::own_copy::binary_path(),
    }
}

/// What a run session's pty runs (#522): this binary's `run-supervisor` around `command`, writing
/// to the status file the store names for `id`. `environment` is what a command session would get
/// (`shell::invocation`): the client's, with the shell integration's variables. `SHELL` is the one
/// the client asked for, which `run-supervisor` runs the command in.
fn run_invocation(
    sessions: &SessionStore,
    id: SessionId,
    command: OsString,
    shell: Option<OsString>,
    mut environment: Vec<(OsString, OsString)>,
) -> Result<shell::Invocation, String> {
    if command.is_empty() {
        return Err(format!("run session {} has no command", id.to_hyphenated()));
    }
    let Some(status) = sessions.hooks().runs.status_path(id) else {
        return Err("this daemon keeps no run sessions: it serves no socket".to_string());
    };
    // A file left by an earlier session under this id must not be read as this one's, nor its log.
    let _ = std::fs::remove_file(crate::terminal::run::transitions_file(&status));
    let _ = std::fs::remove_file(&status);
    // The daemon's own copy (`own_copy`), not the file it was started from, which an update may
    // have moved or replaced with something that is no daemon.
    let binary = crate::daemon::own_copy::binary()
        .map_err(|e| format!("could not find this daemon's own binary: {e}"))?;
    if let Some(shell) = shell.filter(|shell| !shell.is_empty()) {
        environment.retain(|(key, _)| key != "SHELL");
        environment.push((OsString::from("SHELL"), shell));
    }
    Ok(shell::Invocation {
        program: binary.into_os_string(),
        arguments: [
            OsString::from("workroomd"),
            OsString::from("run-supervisor"),
            OsString::from("--status"),
            status.into_os_string(),
            OsString::from("--"),
            command,
        ]
        .into(),
        environment,
        interactive: false,
    })
}

/// Tells a new session's shell which pane it is and which daemon holds it (#684, the terminal
/// API's identity): `WORKROOM_PANE` is the session's id and `WORKROOM_DAEMON` this daemon's socket.
/// Whatever the attach client forwarded under those names goes first: it is the pane the client
/// was typed in, never this one. A daemon serving no socket names none.
fn identify(environment: &mut Vec<(OsString, OsString)>, id: SessionId, socket: Option<&Path>) {
    use crate::terminal::api::{DAEMON_VARIABLE, PANE_VARIABLE};
    environment.retain(|(key, _)| key != PANE_VARIABLE && key != DAEMON_VARIABLE);
    environment.push((PANE_VARIABLE.into(), id.to_hyphenated().into()));
    if let Some(socket) = socket {
        environment.push((DAEMON_VARIABLE.into(), socket.as_os_str().to_owned()));
    }
}

/// Wraps an encoded session list in the frame to send, refusing one that is too big.
///
/// A `Sessions` reply grows with the session count and each session's cwd, and unlike output it
/// goes out as ONE frame. `Frame::encode` panics past the cap rather than truncating — and even if
/// it did not, a client that sees a declared length over the cap fails its decoder permanently, so
/// an over-long list would not merely fail, it would poison every later frame on that connection.
/// Answer with the failure the app already knows how to show instead.
///
/// The frame then goes out inside an envelope, whose own cap `Envelope::encode` asserts, and the
/// frame's header counts against it. So the limit is the smaller of the frame cap and what an
/// envelope leaves room for (#246).
fn list_reply(payload: Vec<u8>) -> Frame {
    let cap = MAX_PAYLOAD_SIZE.min(MAX_ENVELOPE_PAYLOAD - HEADER_SIZE);
    if payload.len() > cap {
        return Frame::new(
            FrameKind::Failure,
            format!(
                "session list of {} bytes exceeds the {cap}-byte reply cap",
                payload.len()
            )
            .into_bytes(),
        );
    }
    Frame::new(FrameKind::Sessions, payload)
}

/// Ends `id` on a thread of its own and acknowledges it there, once the shell is gone, counted in
/// `SessionStore::is_killing` meanwhile. A shell that declines SIGHUP holds `SessionStore::kill`
/// for `SIGHUP_GRACE` before the SIGKILL, and one stuck in the kernel holds it in `waitpid` for as
/// long as that lasts. Either, run on the connection's reader, held up every other request on the
/// connection behind it: the app's service connection to a host carries its VCS, File and
/// forwarding traffic as well (#283).
///
/// Only a live session gets a thread, or one another kill is still ending, which this kill waits on
/// so that it too is acknowledged only once the shell is gone. An id the store does not hold costs
/// the removal of a screen record and a refusal kept for `REFUSED_ID_WINDOW`, so it is ended here,
/// and a stream of kills for ids that are not sessions cannot start a thread apiece.
fn kill_off_the_reader(
    sessions: &SessionStore,
    id: SessionId,
    writer: &SharedWriter,
    service: Service,
    stream: u32,
) -> Option<Envelope> {
    let acknowledged = move || {
        Envelope::new(
            service,
            stream,
            Frame::control(FrameKind::Acknowledged).encode(),
        )
    };
    // First, so an attach still on its way cannot start the session after this has looked (#297).
    sessions.refuse(id);
    if sessions.end_if_absent(id) {
        return Some(acknowledged());
    }
    // Counted before the thread starts, so a hand-off read next on this connection already sees it.
    let in_flight = sessions.kill_in_flight();
    let (store, shared) = (sessions.clone(), Arc::clone(writer));
    let spawned = std::thread::Builder::new().spawn(move || {
        let _in_flight = in_flight;
        store.kill(id);
        rpc::write(&shared, &acknowledged().encode());
    });
    if spawned.is_ok() {
        return None;
    }
    // No thread to be had: the kill happens here after all rather than not at all.
    sessions.kill(id);
    Some(acknowledged())
}

/// The session list as a `Sessions` reply carries it (`wr_protocol::terminal`).
///
/// Each session's metadata: the foreground command, under the key the app's own daemon uses for
/// it, so a pane title resolves identically on either backend; then what the client said about the
/// session, which is how the app finds a workroom's sessions (#255). A profile is sent only for
/// its confirmed agent, empty when unset. Its absence leaves attribution unknown (#480, #976).
fn encode_descriptor_list(sessions: &[SessionInfo]) -> Vec<u8> {
    let descriptors: Vec<SessionDescriptor<'_>> = sessions
        .iter()
        .map(|info| SessionDescriptor {
            id: info.id,
            pid: info.pid,
            cwd: info.cwd.as_deref().unwrap_or(""),
            attached: info.attached,
            metadata: info
                .foreground
                .iter()
                .map(|command| ("command", command.as_str()))
                .chain(
                    info.claude_profile
                        .iter()
                        .map(|profile| ("claude_profile", profile.as_str())),
                )
                .chain(
                    info.codex_profile
                        .iter()
                        .map(|profile| ("codex_profile", profile.as_str())),
                )
                .chain(
                    info.metadata
                        .iter()
                        .map(|(key, value)| (key.as_str(), value.as_str())),
                )
                .collect(),
        })
        .collect();
    wr_protocol::terminal::encode_descriptor_list(&descriptors)
}

/// The longest title a session keeps, cut at a character boundary. Every session's metadata goes
/// out in one list reply (`list_reply`), so one long title must not be able to fill it.
const MAX_TITLE_BYTES: usize = 256;

/// What the app said about a session it creates: its workroom and title (and a run session's
/// command, `run::COMMAND_KEY`), from the
/// variables it puts in the attach command's environment (`PersistentSessionService.launchEnvironment`,
/// mapped through `SessionMetadataKey.environmentVariables`), which the attach client forwards with
/// the rest of its environment. Under the keys the app reads them back by (`SessionMetadataKey`).
/// The app's `project` is not kept: nothing reads it, and it would double the list's worst case.
///
/// The shell never sees these (the create path drops `WORKROOM_SESSION_*` from its environment);
/// before #255 they were dropped here too, so a deleted workroom's sessions were never found.
fn session_metadata(env: &[(OsString, OsString)]) -> Vec<(String, String)> {
    let get = |name: &str| {
        env.iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.to_string_lossy().into_owned())
            .filter(|value| !value.is_empty())
    };
    let mut metadata = Vec::new();
    if let Some(workroom) = get("WORKROOM_SESSION_WORKROOM") {
        if workroom.len() > MAX_WORKROOM_BYTES {
            return Vec::new();
        }
        metadata.push(("workroom".to_string(), workroom));
    }
    if let Some(mut title) = get("WORKROOM_SESSION_TITLE") {
        if title.len() > MAX_TITLE_BYTES {
            let mut end = MAX_TITLE_BYTES;
            while !title.is_char_boundary(end) {
                end -= 1;
            }
            title.truncate(end);
        }
        metadata.push(("title".to_string(), title));
    }
    if crate::terminal::run::is_requested(env) {
        metadata.push((
            crate::terminal::run::KIND_KEY.to_string(),
            crate::terminal::run::RUN_KIND.to_string(),
        ));
        // Its command, for another Mac adopting the run to name its tab by (#836).
        if let Some(command) = get("WORKROOM_SESSION_COMMAND")
            .filter(|command| command.len() <= crate::terminal::run::MAX_COMMAND_BYTES)
        {
            metadata.push((crate::terminal::run::COMMAND_KEY.to_string(), command));
        }
    }
    metadata
}

#[cfg(test)]
mod tests;
