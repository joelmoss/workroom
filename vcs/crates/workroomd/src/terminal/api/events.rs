//! `events.subscribe` (#687): the daemon's events as a stream of replies, on the request's own
//! stream, from a thread of its own, so the connection goes on taking requests. The events and
//! their numbering are `crate::terminal::events`'.
//!
//! The stream starts with the state as it is (one `session` per session, then
//! `snapshot-complete`), or with `resumed` when `since` names a place this daemon still holds, and
//! goes on with live events, each reply's `more` true. It ends only when the caller hangs up, or
//! the daemon goes (a hand-off's included, after which a caller asks the next program with
//! `since`). A snapshot later in a stream says events were dropped: the caller fell further behind
//! than the daemon keeps, and the snapshot replaces what it knew.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{ApiError, Call, Slot, kind, listed, resolve};
use crate::daemon::rpc::SharedWriter;
use crate::daemon::transport::Closer;
use crate::terminal::events::{Cursor, Known, Next, Start, name, session_event};

pub const NAME: &str = "events.subscribe";

/// The most subscriptions held at once: from one connection, and on the whole daemon. Each is a
/// thread, so they are bounded; one past a bound is refused with `Busy` rather than queued, and a
/// retry once one has ended can succeed. Implementation limits, not contract (ADR 0079).
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub connection: usize,
    pub daemon: usize,
}

pub const LIMITS: Limits = Limits {
    connection: 8,
    daemon: 64,
};

/// The daemon's subscriptions, each holding a `Slot` of `LIMITS.daemon` until its thread ends.
static SUBSCRIPTIONS: AtomicUsize = AtomicUsize::new(0);

/// One connection's subscriptions, ended when it closes: a caller that has gone away is sent to by
/// nobody.
pub struct Subscriptions {
    /// Each held subscription's stream, and the flag that ends it.
    held: Vec<(u32, Arc<AtomicBool>)>,
    limits: Limits,
    daemon: &'static AtomicUsize,
    /// The hub they wait on, for closing to wake them: the store's, set by the first.
    hub: Option<Arc<crate::terminal::events::Hub>>,
    /// Ends the connection, which a subscription whose write fails calls: a write fails once its
    /// caller has read nothing for the transport's `WRITE_TIMEOUT`, and may leave part of an
    /// envelope behind it, so the stream can't go on. Its caller sees the connection drop and asks
    /// again with `since`.
    closer: Option<Closer>,
}

impl Default for Subscriptions {
    fn default() -> Subscriptions {
        Subscriptions {
            held: Vec::new(),
            limits: LIMITS,
            daemon: &SUBSCRIPTIONS,
            hub: None,
            closer: None,
        }
    }
}

impl Subscriptions {
    /// A connection's subscriptions, whose failed writes end it with `closer`.
    pub fn closing(closer: Closer) -> Subscriptions {
        let mut subscriptions = Subscriptions::default();
        subscriptions.closer = Some(closer);
        subscriptions
    }

    /// The ended flag of each subscription the connection holds: what tells `file.report` which
    /// listening app answered (#906).
    pub fn flags(&self) -> Vec<Arc<AtomicBool>> {
        self.held.iter().map(|(_, flag)| Arc::clone(flag)).collect()
    }

    /// A connection's subscriptions under `limits`, counted against `daemon`, so a test reaches
    /// each bound with a few and its own counter.
    #[cfg(test)]
    pub fn with(limits: Limits, daemon: &'static AtomicUsize) -> Subscriptions {
        let mut subscriptions = Subscriptions::default();
        subscriptions.limits = limits;
        subscriptions.daemon = daemon;
        subscriptions
    }
}

impl Drop for Subscriptions {
    fn drop(&mut self) {
        for (_, closed) in &self.held {
            closed.store(true, Ordering::SeqCst);
        }
        // Every subscription on the store shares the hub's wake, so each sees its own flag.
        if let Some(hub) = &self.hub {
            hub.wake();
        }
    }
}

/// What a subscription is sent: events of one session, of one scope and of some types.
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct Filter {
    /// A session's id, hyphenated.
    pub(super) session: Option<String>,
    /// A scope, as a session's `scope` is: `{kind, id}`.
    pub(super) scope: Option<Value>,
    /// Live event names; every one when `None`.
    pub(super) types: Option<Vec<String>>,
}

impl Filter {
    /// Whether an event about a session (its `session` and `scope`), named `event`, is sent.
    /// `snapshot` events (a snapshot's sessions) are sent whatever `types` names, and
    /// `session.moved` to a scope it leaves (`previous_scope`) as to the one it joins.
    ///
    /// `file.opened` is no session's: it is scoped by its caller, `by` for `session` and its
    /// `workroom` for the scope, and one from no session, or from one with no scope, passes
    /// every subscriber.
    pub(super) fn passes(&self, event: &Value, snapshot: bool) -> bool {
        let file = event["event"] == name::FILE_OPENED;
        let session = self.session.as_ref().is_none_or(|id| {
            if file {
                event["by"].is_null() || event["by"] == *id.as_str()
            } else {
                event["session"] == *id.as_str()
            }
        });
        let scope = self.scope.as_ref().is_none_or(|scope| {
            if file {
                event["workroom"].is_null() || scope["id"] == event["workroom"]
            } else {
                event["scope"] == *scope
                    || (event["event"] == name::MOVED && event["previous_scope"] == *scope)
            }
        });
        let named = snapshot
            || self.types.as_ref().is_none_or(|types| {
                event["event"]
                    .as_str()
                    .is_some_and(|name| types.iter().any(|wanted| wanted == name))
            });
        session && scope && named
    }
}

pub fn input() -> Value {
    json!({
        "type": "object",
        "properties": {
            "workroom": {
                "type": "string",
                "description": "Only the sessions of this workroom (a session's `scope.id`). By \
                                default, the caller's scope: the caller's workroom's sessions, or \
                                every session when the request comes from no session, or from \
                                one with no scope. Not with `all`.",
            },
            "all": {
                "type": "boolean",
                "default": false,
                "description": "`true`: every session's events, whatever the caller's scope.",
            },
            "session": {
                "type": "string",
                "description": "Only this session's events: a target, as `session.resolve` takes \
                                it, resolved once as the subscription starts.",
            },
            "types": {
                "type": "array",
                "items": {"type": "string", "enum": name::LIVE},
                "description": "Only live events of these types; every type when left out. A \
                                snapshot's sessions, `snapshot-complete` and `resumed` are always \
                                sent.",
            },
            "hostname": {
                "type": "string",
                "description": "Nightly only. The Mac the subscriber is on, which the Workroom app sends: a \
                                subscription with it whose `types` include `file.opened` (or \
                                that names no `types`) is a listening app, which `file.open` \
                                asks to open files, until the subscription ends. Since revision \
                                4.",
            },
            "app": {
                "type": "string",
                "description": "Nightly only. With `hostname`: an opaque id for the app instance \
                                subscribing, which the Workroom app sends as its bundle id. Of \
                                the listening apps on the Mac a `file.opened` names, the first to \
                                subscribe opens the file, and the event's `app` names it, so two \
                                apps on one Mac (Release and Nightly) don't both act. Since \
                                revision 4.",
            },
            "since": {
                "type": "object",
                "required": ["boot", "revision"],
                "description": "Resume after the last event the caller had: its `boot` and \
                                `revision`. Answered `resumed`, then every event after it that \
                                the filters pass, when this daemon still holds them (a hand-off \
                                keeps them); else a snapshot whose `snapshot-complete` says \
                                `gap`.",
                "properties": {
                    "boot": {"type": "string"},
                    "revision": {"type": "integer", "minimum": 0},
                },
            },
        },
    })
}

pub fn output() -> Value {
    let text_or_null =
        |description: &str| json!({"type": ["string", "null"], "description": description});
    let mut names: Vec<&str> = vec![
        name::SESSION,
        name::SNAPSHOT_COMPLETE,
        name::RESUMED,
        name::PLACE,
    ];
    names.extend(name::LIVE);
    let session = super::session_schema();
    let client_identity = super::client_identity_schema();
    let mut schema = json!({
        "type": "object",
        "required": ["event", "boot", "revision"],
        "description": "One event. Every one has `event`, `boot` and `revision`; the others are \
                        those its `event` carries, as each field says. Callers ignore an `event` \
                        they don't know: later revisions add more.",
        "examples": [
            {
                "event": name::PLACE,
                "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
                "revision": 1800,
            },
            {
                "event": name::MOVED,
                "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
                "revision": 43,
                "session": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
                "scope": {"kind": "workroom", "id": "7d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6"},
                "previous_scope": {"kind": "workroom", "id": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},
            },
            {
                "event": name::CLIENT_ATTACHED,
                "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
                "revision": 44,
                "session": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
                "scope": {"kind": "workroom", "id": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},
                "client": {
                    "id": 7,
                    "kind": "pane",
                    "hostname": "joels-macbook.local",
                    "attached_at_ms": 1_763_700_000_000_u64,
                },
            },
            {
                "event": name::INPUT,
                "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
                "revision": 45,
                "session": "c0ffee00-1111-4222-8333-44445555beef",
                "scope": {"kind": "workroom", "id": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},
                "sender": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
                "bytes": 14,
            },
            {
                "event": name::LABELLED,
                "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
                "revision": 46,
                "session": "c0ffee00-1111-4222-8333-44445555beef",
                "scope": {"kind": "workroom", "id": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},
                "label": "dev server",
            },
            super::file::event_example(),
        ],
        "properties": {
            "event": {
                "type": "string",
                "enum": names,
                "description": "`session`: one session as it is, in a snapshot. \
                                `snapshot-complete`: the snapshot's end; live events follow. \
                                `resumed`: the subscription went on after `since`; live events \
                                follow. `place`: where a filtered stream stands, once the events \
                                its filters skip have moved it on, at most once a second; a \
                                caller resumes from it, and `workroom events` never prints it. \
                                `session.created`, `session.ended`, \
                                `session.program_status` (its coding agent's state, program or \
                                waiting on the user changed, or its message did while it isn't \
                                working), `session.run_state` (each transition of a run, \
                                passing ones included), `session.moved` (tagged with another \
                                scope, sent to the subscribers of both), `client.attached` and \
                                `client.detached` (a client attached to the session, or left \
                                it; a session's end is its clients' too, with no \
                                `client.detached` each), `session.input` (`terminal.send` \
                                typed into it, from the session `sender` names) and \
                                `session.labelled` (given another label, by `session.label` or \
                                by a tab renamed in the app) and `file.opened` (`file.open` asked \
                                the app to open a file tab; no session's, so it has no `session` \
                                or `scope`, and is scoped by its `by` and `workroom`): live \
                                events.",
            },
            "boot": {
                "type": "string",
                "description": "Names this daemon's numbering of events: kept across a \
                                hand-off, new when the daemon starts afresh.",
            },
            "revision": {
                "type": "integer",
                "description": "The event's place in its boot's numbering, daemon-wide, from 1: \
                                each live event's is higher than any before it, but a filtered \
                                stream skips those it doesn't pass, so it is not consecutive. A \
                                snapshot's sessions and its `snapshot-complete` have the revision \
                                the snapshot was taken at, `resumed` the one it resumed after, \
                                `place` the one the stream has reached. Not the reply's \
                                `revision`, the API's own, which it sits inside.",
            },
            "session": {
                "type": "string",
                "description": "The session's id: every event but `snapshot-complete`, \
                                `resumed`, `place` and `file.opened`.",
            },
            "scope": {
                "type": ["object", "null"],
                "description": "The session's scope, as `session.list` gives it; for \
                                `session.moved`, the one it moved to.",
            },
            "previous_scope": {
                "type": ["object", "null"],
                "description": "`session.moved`: the scope it moved from.",
            },
            "label": text_or_null(
                "`session` and `session.created`: as `session.list` gives it; \
                 `session.labelled`: the label it was given, null when it was cleared."
            ),
            "title": text_or_null("`session` and `session.created`: as `session.list` gives it."),
            "run": {
                "type": "boolean",
                "description": "`session` and `session.created`: whether it is a run session.",
            },
            "cwd": text_or_null("`session` and `session.created`: as `session.list` gives it."),
            "coding_agent": {
                "type": ["object", "null"],
                "description": "`session`, `session.created` and `session.program_status`: as \
                                `session.list` gives it.",
                "properties": session["properties"]["coding_agent"]["properties"],
            },
            "run_state": {
                "type": ["string", "null"],
                "enum": run_states(),
                "description": "`session` and `session.created`: the run's state, null before \
                                its first or for a session that isn't a run; \
                                `session.run_state`: the state it moved to.",
            },
            "exit_code": {
                "type": ["integer", "null"],
                "description": "`session` and `session.run_state`: the run's exit code, when it \
                                exited; `session.ended`: the shell's, when the daemon saw it.",
            },
            "clients": {
                "type": "array",
                "items": super::client_identity_schema(),
                "description": "`session` and `session.created`: the clients attached to it, in \
                                the order they attached, as `client.attached` gave each. Their \
                                size, size owner and keepalive change with no event, so only \
                                `session.list` with `clients` has them.",
            },
            "opened": super::lifecycle::opened_schema(),
            "closed": {
                "type": "boolean",
                "description": "`session.ended`: whether `session.close` (`workroom close`) \
                                ended it, so the app closes its tab or split; false for a \
                                session that ended any other way, whose pane stays.",
            },
            "client": {
                "description": "`client.attached` and `client.detached`: the client, as it \
                                attached.",
                "type": "object",
                "required": client_identity["required"],
                "properties": client_identity["properties"],
            },
            "sessions": {
                "type": "array",
                "items": {"type": "string"},
                "description": "`snapshot-complete`: the ids of the snapshot's sessions.",
            },
            "sender": {
                "type": ["string", "null"],
                "description": "`session.input`: the id of the session the send came from, the \
                                caller as `terminal.send` found it; null for a send from no \
                                session. The session itself when it was sent to with \
                                `allow_self`.",
            },
            "bytes": {
                "type": "integer",
                "description": "`session.input`: how many bytes the send typed, its bracketed \
                                paste's markers included. Never the text.",
            },
            "reason": {
                "type": "string",
                "enum": ["subscribed", "lagged", "gap"],
                "description": "`snapshot-complete`: why the snapshot was sent. `subscribed`: \
                                the subscription started. `lagged`: the caller fell further \
                                behind than the daemon keeps, and events it was never sent were \
                                dropped. `gap`: `since` named a place this daemon doesn't hold \
                                (another boot's, or older than it keeps). After either of the \
                                last two, the snapshot replaces what the caller knew.",
            },
        },
    });
    if let (Some(properties), Value::Object(file)) = (
        schema["properties"].as_object_mut(),
        super::file::event_properties(),
    ) {
        properties.extend(file);
    }
    schema
}

fn run_states() -> Vec<Value> {
    crate::terminal::wait::RunState::ALL
        .iter()
        .map(|state| json!(state.name()))
        .chain([Value::Null])
        .collect()
}

pub const ERRORS: &[&str] = &[
    kind::TARGET_NOT_FOUND,
    kind::TARGET_AMBIGUOUS,
    kind::BUSY,
    kind::INTERNAL_ERROR,
];

pub fn params_example() -> Value {
    json!({"types": ["session.program_status", "session.run_state"]})
}

pub fn result_example() -> Value {
    json!({
        "event": name::PROGRAM_STATUS,
        "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
        "revision": 42,
        "session": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
        "scope": {"kind": "workroom", "id": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},
        "coding_agent": {
            "state": "blocked",
            "app": "claude",
            "message": "Allow `npm test`?",
            "waiting_on_user": true,
        },
    })
}

/// Starts the subscription `params` asks for, answering on `stream` now when it is refused, else
/// from its own thread, for as long as the caller listens.
pub fn start(subscriptions: &mut Subscriptions, call: &Call, writer: &SharedWriter, stream: u32) {
    let send = {
        let writer = Arc::clone(writer);
        move |result: Result<Value, ApiError>, more: bool| {
            super::send(&writer, stream, super::reply(result, more))
        }
    };
    let Asked {
        filter,
        start: begin,
        hostname,
        app,
    } = match parse(call) {
        Ok(parsed) => parsed,
        Err(error) => {
            send(Err(error), false);
            return;
        }
    };
    let listening = hostname.filter(|_| {
        filter
            .types
            .as_ref()
            .is_none_or(|types| types.iter().any(|wanted| wanted == name::FILE_OPENED))
    });
    let listener_filter = filter.clone();
    subscriptions
        .held
        .retain(|(_, closed)| !closed.load(Ordering::SeqCst));
    if subscriptions.held.len() >= subscriptions.limits.connection {
        send(
            Err(busy(subscriptions.held.len(), "this connection")),
            false,
        );
        return;
    }
    let Some(slot) = Slot::acquire_from(subscriptions.daemon, subscriptions.limits.daemon) else {
        send(Err(busy(subscriptions.limits.daemon, "this daemon")), false);
        return;
    };
    let hub = Arc::clone(&call.sessions.hooks().events);
    subscriptions.hub.get_or_insert_with(|| Arc::clone(&hub));
    let closed = Arc::new(AtomicBool::new(false));
    let sessions = call.sessions.clone();
    let ended = Arc::clone(&closed);
    let closer = subscriptions.closer.clone();
    let spawned = std::thread::Builder::new()
        .name("terminal events".into())
        .spawn(move || {
            let _slot = slot;
            let mut cursor = Cursor::new(begin);
            let mut place = Place::default();
            loop {
                let closed = || ended.load(Ordering::SeqCst);
                let sent = match hub.next_until(&mut cursor, &closed, place.due()) {
                    Next::Closed => return,
                    Next::Idle => {
                        place.sent(cursor.sent());
                        send(
                            Ok(json!({
                                "event": name::PLACE,
                                "boot": place.boot,
                                "revision": cursor.sent(),
                            })),
                            true,
                        )
                    }
                    Next::Resumed { boot, revision } => {
                        place.told(&boot, revision);
                        send(
                            Ok(json!({"event": name::RESUMED, "boot": boot, "revision": revision})),
                            true,
                        )
                    }
                    Next::Snapshot {
                        boot,
                        revision,
                        sessions: known,
                        reason,
                    } => {
                        place.told(&boot, revision);
                        snapshot(&sessions, &filter, known, &boot, revision, reason)
                            .into_iter()
                            .all(|event| send(Ok(event), true))
                    }
                    Next::Events(events) => {
                        let sent = events
                            .iter()
                            .filter(|event| filter.passes(&event.json, false))
                            .all(|event| send(Ok(event.json.clone()), true));
                        let last_told = events
                            .iter()
                            .rev()
                            .find(|event| filter.passes(&event.json, false))
                            .map(|event| event.revision);
                        place.passed(last_told, cursor.sent());
                        sent
                    }
                };
                // A caller that hung up, or stopped reading, ends it, and its connection with it.
                if !sent {
                    ended.store(true, Ordering::SeqCst);
                    if let Some(close) = &closer {
                        crate::note!(
                            "terminal API: an events subscriber stopped reading; closing it"
                        );
                        close();
                    }
                    return;
                }
            }
        });
    match spawned {
        Ok(_) => {
            if let Some(hostname) = listening {
                call.sessions.hooks().file_opens.listen(
                    hostname,
                    app,
                    listener_filter,
                    Arc::clone(&closed),
                );
            }
            subscriptions.held.push((stream, closed));
        }
        Err(error) => {
            crate::note!("terminal API: no thread for an events subscription: {error}");
            let writer = Arc::clone(writer);
            super::send(
                &writer,
                stream,
                super::reply(
                    Err(ApiError::new(
                        kind::INTERNAL_ERROR,
                        format!(
                            "the daemon could not start a thread for the subscription: {error}"
                        ),
                    )),
                    false,
                ),
            );
        }
    }
}

/// `events.unsubscribe` (#696): ends one of the connection's own subscriptions before the
/// connection does, so a caller that gives up on one (it answered too late, or the caller stopped
/// wanting it) doesn't hold one of the connection's places, and its thread, until it disconnects.
pub const UNSUBSCRIBE_NAME: &str = "events.unsubscribe";

/// Ends the subscription this connection started on `stream`, if it still holds it: its thread
/// stops at its next wake, and its place is free at once. Whether it held one is the reply's
/// `ended`; one that already ended, or never was, is not an error. Replies already on their way on
/// that stream may still arrive after this one; nothing is sent there once its thread has stopped.
pub fn unsubscribe(subscriptions: &mut Subscriptions, call: &Call) -> Result<Value, ApiError> {
    let stream = match call.params.get("stream") {
        Some(Value::Number(number)) => number
            .as_u64()
            .and_then(|stream| u32::try_from(stream).ok())
            .filter(|stream| *stream > 0),
        _ => None,
    }
    .ok_or_else(|| {
        ApiError::invalid(format!(
            "{UNSUBSCRIBE_NAME}'s `stream` is the stream of one of this connection's \
             subscriptions, a whole number from 1"
        ))
    })?;
    let mut ended = false;
    subscriptions.held.retain(|(held, closed)| {
        if *held != stream {
            return !closed.load(Ordering::SeqCst);
        }
        ended = !closed.swap(true, Ordering::SeqCst);
        false
    });
    if ended && let Some(hub) = &subscriptions.hub {
        hub.wake();
    }
    Ok(json!({"stream": stream, "ended": ended}))
}

pub fn unsubscribe_input() -> Value {
    json!({
        "type": "object",
        "required": ["stream"],
        "properties": {
            "stream": {
                "type": "integer",
                "minimum": 1,
                "description": "The stream this connection sent the `events.subscribe` on, \
                                whose replies it reads.",
            },
        },
    })
}

pub fn unsubscribe_output() -> Value {
    json!({
        "type": "object",
        "required": ["stream", "ended"],
        "properties": {
            "stream": {"type": "integer", "description": "The stream asked about."},
            "ended": {
                "type": "boolean",
                "description": "`true`: this ended the subscription on it. `false`: the \
                                connection held none there, as for one that had already ended.",
            },
        },
    })
}

pub fn unsubscribe_params_example() -> Value {
    json!({"stream": 7})
}

pub fn unsubscribe_result_example() -> Value {
    json!({"stream": 7, "ended": true})
}

/// How often, at most, a filtered stream is sent a `place`.
pub const PLACE_EVERY: Duration = Duration::from_secs(1);

/// Where a subscription's caller last heard it stood, for a `place` once the events its filter
/// skipped have moved it on: so a quiet filtered stream resumes after a hand-off from where it
/// really stands, not from a place the ring has long dropped.
#[derive(Default)]
struct Place {
    boot: String,
    /// The last revision the caller was told, by an event, a snapshot or a `place`.
    told: u64,
    /// The revision the subscription has been handed up to, skipped events included.
    reached: u64,
    /// When the last `place` was sent.
    last: Option<Instant>,
}

impl Place {
    fn told(&mut self, boot: &str, revision: u64) {
        self.boot = boot.to_string();
        (self.told, self.reached) = (revision, revision);
    }

    /// A batch of events up to `reached`, the last of which the caller was sent `told`.
    fn passed(&mut self, told: Option<u64>, reached: u64) {
        if let Some(told) = told {
            self.told = told;
        }
        self.reached = reached;
    }

    fn sent(&mut self, revision: u64) {
        (self.told, self.reached) = (revision, revision);
        self.last = Some(Instant::now());
    }

    /// When a `place` is next due: never while the caller knows where it stands, else a
    /// `PLACE_EVERY` after the last.
    fn due(&self) -> Option<Instant> {
        (self.reached > self.told).then(|| {
            self.last
                .map_or_else(Instant::now, |last| last + PLACE_EVERY)
        })
    }
}

fn busy(held: usize, on: &str) -> ApiError {
    ApiError::new(
        kind::BUSY,
        format!(
            "{held} event subscriptions are already held on {on}, the most it holds at once; try \
             again when one has ended"
        ),
    )
}

/// The events the snapshot `known` (as of `revision`) is sent as: each session the filter passes,
/// with what `session.list` says of it now for the fields no event tells (its title and cwd),
/// then `snapshot-complete`. Its label is `session.labelled`'s (#694), as of `revision`, so a
/// subscriber is told a label set after it once, by the event.
fn snapshot(
    sessions: &crate::terminal::session::SessionStore,
    filter: &Filter,
    known: std::collections::BTreeMap<crate::terminal::session::SessionId, Known>,
    boot: &str,
    revision: u64,
    reason: crate::terminal::events::Reason,
) -> Vec<Value> {
    let live = listed(sessions);
    let mut events: Vec<Value> = known
        .into_iter()
        .map(|(id, mut known)| {
            let hyphenated = id.to_hyphenated();
            if let Some(now) = live.iter().find(|session| session["id"] == *hyphenated) {
                for key in ["title", "cwd"] {
                    known.listing[key] = now[key].clone();
                }
            }
            let mut event = session_event(name::SESSION, id, &known);
            event["boot"] = json!(boot);
            event["revision"] = json!(revision);
            event
        })
        .filter(|event| filter.passes(event, true))
        .collect();
    let ids: Vec<Value> = events
        .iter()
        .map(|event| event["session"].clone())
        .collect();
    events.push(json!({
        "event": name::SNAPSHOT_COMPLETE,
        "boot": boot,
        "revision": revision,
        "sessions": ids,
        "reason": reason.name(),
    }));
    events
}

/// What a subscription asks for: its filter, where it starts, and the Mac it says it is on
/// (`hostname`, #906), which makes it a listening app when its filter passes `file.opened`, and
/// the app instance it says it is (`app`).
struct Asked {
    filter: Filter,
    start: Start,
    hostname: Option<String>,
    app: Option<String>,
}

/// What `call`'s params ask for, or why they are refused: bad input first, then a `session` that
/// names no one session.
fn parse(call: &Call) -> Result<Asked, ApiError> {
    let params = call.params;
    let text = |key: &str| match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok(Some(text.clone())),
        Some(_) => Err(ApiError::invalid(format!("{NAME}'s `{key}` is a string"))),
    };
    let workroom = text("workroom")?;
    let target = text("session")?;
    let hostname = text("hostname")?.filter(|hostname| !hostname.is_empty());
    let app = text("app")?.filter(|app| !app.is_empty());
    let all = match params.get("all") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(all)) => *all,
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{NAME}'s `all` is true or false"
            )));
        }
    };
    if all && workroom.is_some() {
        return Err(ApiError::invalid(format!(
            "{NAME} takes `workroom` or `all`, not both"
        )));
    }
    let types = match params.get("types") {
        None | Some(Value::Null) => None,
        Some(Value::Array(types)) => Some(
            types
                .iter()
                .map(|wanted| {
                    wanted
                        .as_str()
                        .filter(|wanted| name::LIVE.contains(wanted))
                        .map(str::to_string)
                        .ok_or_else(|| {
                            ApiError::invalid(format!(
                                "{NAME}'s `types` are each one of {}",
                                name::LIVE.join(", ")
                            ))
                        })
                })
                .collect::<Result<Vec<_>, _>>()?,
        ),
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{NAME}'s `types` is a list of event types"
            )));
        }
    };
    let start = match params.get("since") {
        None | Some(Value::Null) => Start::Fresh,
        Some(since) => match (since["boot"].as_str(), since["revision"].as_u64()) {
            (Some(boot), Some(revision)) => Start::Since {
                boot: boot.to_string(),
                revision,
            },
            _ => {
                return Err(ApiError::invalid(format!(
                    "{NAME}'s `since` is the `boot` and `revision` of an event"
                )));
            }
        },
    };
    let listing = listed(call.sessions);
    let session = match target {
        None => None,
        Some(target) => match resolve(&listing, &target) {
            Ok(session) => session["id"].as_str().map(str::to_string),
            // A session that has ended since the caller last heard from it is no longer here to
            // resolve, but the events it missed are still its: resuming, a full id is taken as
            // it is.
            Err(error) if error.kind == kind::TARGET_NOT_FOUND && start != Start::Fresh => Some(
                wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(&target))
                    .ok_or(error)?
                    .to_hyphenated(),
            ),
            Err(error) => return Err(error),
        },
    };
    let scope = match workroom {
        Some(workroom) => Some(json!({"kind": "workroom", "id": workroom})),
        // A session named is the one wanted, wherever it is: the caller's own scope is only a
        // default, which naming it overrides. A `workroom` named still applies.
        None if all || session.is_some() => None,
        None => call
            .caller
            .as_deref()
            .and_then(|caller| listing.iter().find(|session| session["id"] == caller))
            .map(|session| session["scope"].clone())
            .filter(|scope| !scope.is_null()),
    };
    Ok(Asked {
        filter: Filter {
            session,
            scope,
            types,
        },
        start,
        hostname,
        app,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_filter_passes_its_session_scope_and_types_and_a_snapshot_whatever_its_types() {
        let event = json!({
            "event": name::PROGRAM_STATUS,
            "session": "a",
            "scope": {"kind": "workroom", "id": "wr-1"},
        });
        assert!(Filter::default().passes(&event, false));
        let only = |filter: Filter| filter.passes(&event, false);
        assert!(only(Filter {
            session: Some("a".into()),
            ..Filter::default()
        }));
        assert!(!only(Filter {
            session: Some("b".into()),
            ..Filter::default()
        }));
        assert!(!only(Filter {
            scope: Some(json!({"kind": "workroom", "id": "wr-2"})),
            ..Filter::default()
        }));
        let types = Filter {
            types: Some(vec![name::RUN_STATE.into()]),
            ..Filter::default()
        };
        assert!(!types.passes(&event, false));
        assert!(types.passes(&event, true), "a snapshot's session");
    }

    /// A move reaches the subscribers of the scope it leaves as well as of the one it joins.
    #[test]
    fn a_move_passes_both_its_scopes() {
        let moved = json!({
            "event": name::MOVED,
            "session": "a",
            "scope": {"kind": "workroom", "id": "wr-2"},
            "previous_scope": {"kind": "workroom", "id": "wr-1"},
        });
        let of = |workroom: &str| Filter {
            scope: Some(json!({"kind": "workroom", "id": workroom})),
            ..Filter::default()
        };
        assert!(of("wr-1").passes(&moved, false));
        assert!(of("wr-2").passes(&moved, false));
        assert!(!of("wr-3").passes(&moved, false));
    }

    /// A `place` is due only once skipped events have moved the stream on past what its caller
    /// was told, at once the first time and then at most every `PLACE_EVERY`.
    #[test]
    fn a_place_is_due_only_when_skipped_events_moved_the_stream_on() {
        let mut place = Place::default();
        place.told("boot", 5);
        assert_eq!(place.due(), None);
        place.passed(Some(7), 7);
        assert_eq!(place.due(), None, "told every event");
        place.passed(None, 9);
        assert!(
            place.due().is_some_and(|at| at <= Instant::now()),
            "at once"
        );
        place.sent(9);
        assert_eq!(place.due(), None);
        place.passed(Some(10), 12);
        let due = place.due().expect("due");
        assert!(
            due > Instant::now() + PLACE_EVERY / 2,
            "not twice in a second"
        );
    }
}
