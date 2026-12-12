//! `file.open` and `file.report` (#906, ADR 0091): opening a file tab by path, from the CLI
//! (`workroom open`) or a script, and the app answering.
//!
//! **`file.open`** checks the path, then asks the app to open it: the `file.opened` event, which
//! every Mac that listens hears, and which names the one Mac that is to act (`hostname`,
//! [`choose_mac`]) and the one app there (`app`, the first on that Mac to subscribe), so exactly
//! one does. It then waits for that app's `file.report` and answers
//! with what it said: the tab it opened or focused, or why it couldn't. With `wait` that first
//! reply says `more`, and a last one follows once no file tab shows the file, saying whether it
//! was saved. It is answered from a thread of its own, as `session.hold` is, and its connection
//! closing drops it. Nothing is carried across a hand-off: the CLI reads the hang-up as
//! `WaitInterrupted` (or, before the first reply, as the daemon gone) and never asks again, since
//! that would open the file twice.
//!
//! **Listening apps.** An app says it listens by subscribing to the events with its `hostname`
//! (and its `app`, an id for the app instance) and a filter that passes `file.opened`
//! (`events.subscribe`, [`FileOpens::listen`]). The daemon
//! keeps them in subscription order and forgets one once its subscription ends. With none that
//! would hear the event, `file.open` is `AppNotListening` at once, rather than wait for an answer
//! nobody will send; with no report within [`ANSWER`], the same. A wait whose answering app stops
//! listening before the file tab closes (its subscription ended, or its connection dropped),
//! checked every [`RECHECK`], is `AppNotListening` too, so `git commit` under `$EDITOR` aborts
//! rather than wait for ever.
//!
//! **`file.report`** is the app's (unstable, for the app only): it answers one request. The first
//! of `opened`, `focused` or `failed` answers it, and a later one is ignored; `closed` ends a wait,
//! and before any of them is taken as `opened` then `closed`. A request the daemon no longer holds
//! (answered, timed out, dropped) is `TargetNotFound`, which the app ignores. The app that answered
//! is the listening subscription on the connection the report came on, else the first listening
//! app on the Mac the event named that is the `app` it named, else the first on that Mac, else
//! the first that hears it: an app sends its reports on the
//! connection it subscribed on.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::events::Filter;
use super::lifecycle::showing_mac;
use super::{ApiError, Call, kind};
use crate::daemon::rpc::SharedWriter;
use crate::terminal::events::name;
use crate::terminal::session::{ClientInfo, ClientKind, KeepaliveState, SessionStore};
use crate::util::{lock_or_recover, recover};

pub const OPEN: &str = "file.open";
pub const REPORT: &str = "file.report";

pub const OPEN_ERRORS: &[&str] = &[
    kind::NOT_FOUND,
    kind::APP_NOT_LISTENING,
    kind::NO_TARGET,
    kind::WAIT_TIMEOUT,
    kind::BUSY,
];

pub const REPORT_ERRORS: &[&str] = &[kind::TARGET_NOT_FOUND];

/// How long `file.open` waits for the app's first report before it is `AppNotListening`.
pub const ANSWER: Duration = Duration::from_secs(15);

/// How often a request checks that an app still listens: before its first report, that some app
/// would hear it; with `wait`, that the one that answered still does.
pub const RECHECK: Duration = Duration::from_millis(200);

/// The most `file.open` requests one daemon holds at once, each a thread; one past it is `Busy`.
pub const MAX_OPENS: usize = 64;

static OPENS: AtomicUsize = AtomicUsize::new(0);

/// What a split asks for, as `session.new` takes it.
const SPLITS: [&str; 2] = ["right", "down"];

/// The states a `file.report` says.
const STATES: [&str; 4] = ["opened", "focused", "closed", "failed"];

/// The kinds a `failed` report may name; any other is taken as `InternalError`.
const REPORTED_KINDS: [&str; 3] = [kind::NO_TARGET, kind::NOT_FOUND, kind::INTERNAL_ERROR];

pub fn open_input() -> Value {
    let position =
        |description: &str| json!({"type": "integer", "minimum": 1, "description": description});
    json!({
        "type": "object",
        "required": ["path"],
        "properties": {
            "path": {
                "type": "string",
                "description": "The file's absolute path on the daemon's machine; `workroom open` \
                                resolves a relative one against its folder. A folder is refused. \
                                A path that doesn't exist, in a folder that does, opens as a new \
                                file, which its first save creates; one whose folder doesn't \
                                exist is `NotFound`.",
            },
            "line": position("The line to put the caret on, from 1. Past the file's end, its end."),
            "column": position("The caret's column on `line`, from 1. Only with `line`."),
            "split": {
                "type": "string",
                "enum": SPLITS,
                "description": "Open the file tab as a split beside the caller's pane, on its \
                                right or below it, rather than as a tab in its tab strip.",
            },
            "wait": {
                "type": "boolean",
                "default": false,
                "description": "Answer again, last, once no file tab shows the file, saying \
                                whether it was saved: what `$EDITOR` needs. The first reply then \
                                says `more`.",
            },
            "timeout_ms": {
                "type": "integer",
                "minimum": 0,
                "description": "With `wait` only: end the wait with `WaitTimeout` once this many \
                                milliseconds have passed since the request.",
            },
        },
    })
}

pub fn open_output() -> Value {
    let text_or_null =
        |description: &str| json!({"type": ["string", "null"], "description": description});
    let position_or_null =
        |description: &str| json!({"type": ["integer", "null"], "description": description});
    json!({
        "type": "object",
        "required": ["request", "path", "line", "column", "workroom", "tab", "new_file", "caller"],
        "properties": {
            "request": {
                "type": "string",
                "description": "The request's id, as its `file.opened` event names it.",
            },
            "path": {
                "type": "string",
                "description": "The file's path as opened: its real path, links (one at the file \
                                itself too) and `..` resolved; for a new file, its folder's real \
                                path and its own name as given.",
            },
            "line": position_or_null("The line asked for; null when none was."),
            "column": position_or_null("The column asked for; null when none was."),
            "workroom": text_or_null(
                "The scope id of the root or workroom the app opened the file tab in, as a \
                 session's `scope.id` names a workroom; null for none, such as a standalone \
                 terminal's."
            ),
            "tab": {
                "type": "string",
                "enum": ["opened", "focused"],
                "description": "`opened`: a new file tab. `focused`: a file tab already showed \
                                the file, and was focused and moved to the position instead.",
            },
            "new_file": {
                "type": "boolean",
                "description": "Whether nothing was at the path, so the tab is a new file, which \
                                its first save creates.",
            },
            "caller": super::caller_schema(),
            "saved": {
                "type": "boolean",
                "description": "With `wait`, the last reply only, once no file tab shows the \
                                file: whether it was saved since it opened. False when it was \
                                closed without saving (Don't Save).",
            },
        },
    })
}

pub fn open_params_example() -> Value {
    json!({
        "path": "/Users/you/workrooms/swift-meadow/.git/COMMIT_EDITMSG",
        "line": 1,
        "wait": true,
        "timeout_ms": 3_600_000,
    })
}

pub fn open_result_example() -> Value {
    json!({
        "request": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
        "path": "/Users/you/workrooms/swift-meadow/.git/COMMIT_EDITMSG",
        "line": 1,
        "column": null,
        "workroom": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e",
        "tab": "opened",
        "new_file": false,
        "caller": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
        "saved": true,
    })
}

pub fn report_input() -> Value {
    json!({
        "type": "object",
        "required": ["request", "state"],
        "properties": {
            "request": {
                "type": "string",
                "description": "The `request` of the `file.opened` event answered.",
            },
            "state": {
                "type": "string",
                "enum": STATES,
                "description": "`opened`: a new file tab shows the file. `focused`: one that \
                                already did was focused. `failed`: it couldn't be opened, as \
                                `error` says. `closed`: no file tab shows it any more, which ends \
                                a `wait`; before any of the others, taken as `opened` then \
                                `closed`. The first of `opened`, `focused` and `failed` answers \
                                the request; a later one is ignored.",
            },
            "workroom": {
                "type": ["string", "null"],
                "description": "With `opened` and `focused`: the scope id of the root or \
                                workroom the tab opened in, null for none.",
            },
            "saved": {
                "type": "boolean",
                "default": false,
                "description": "With `closed`: whether the file was saved since it opened.",
            },
            "error": {
                "type": "object",
                "required": ["kind", "message"],
                "description": "With `failed`: why, as the request's error. Another `kind` is \
                                taken as `InternalError`.",
                "properties": {
                    "kind": {"type": "string", "enum": REPORTED_KINDS},
                    "message": {"type": "string"},
                },
            },
        },
    })
}

pub fn report_output() -> Value {
    json!({
        "type": "object",
        "description": "Nothing: `{}`. The report was taken, or ignored as a later one.",
        "properties": {},
    })
}

pub fn report_params_example() -> Value {
    json!({
        "request": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
        "state": "opened",
        "workroom": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e",
    })
}

pub fn report_result_example() -> Value {
    json!({})
}

/// The `file.opened` event's fields in `events.subscribe`'s output schema.
pub fn event_properties() -> Value {
    let text_or_null =
        |description: &str| json!({"type": ["string", "null"], "description": description});
    json!({
        "request": {
            "type": "string",
            "description": "Nightly only. `file.opened`: the request's id, which the app's `file.report` names.",
        },
        "path": {
            "type": "string",
            "description": "Nightly only. `file.opened`: the file's absolute path on the daemon's machine, its \
                            folder's links followed and its name as given.",
        },
        "real": text_or_null(
            "Nightly only. `file.opened`: where the file really is, a link at its name followed too; null \
             for a new file. The app opens a link that leads out of its working tree here."
        ),
        "line": {
            "type": ["integer", "null"],
            "description": "Nightly only. `file.opened`: the line to put the caret on, null for none.",
        },
        "column": {
            "type": ["integer", "null"],
            "description": "Nightly only. `file.opened`: its column, null for none.",
        },
        "split": {
            "type": ["string", "null"],
            "enum": ["right", "down", null],
            "description": "Nightly only. `file.opened`: open it as a split beside the caller's pane; null for \
                            a tab.",
        },
        "wait": {
            "type": "boolean",
            "description": "Nightly only. `file.opened`: whether the caller waits for the tab to close, so the \
                            app reports `closed`, and comes to the front.",
        },
        "new_file": {
            "type": "boolean",
            "description": "Nightly only. `file.opened`: nothing is at the path, so it opens as a new file.",
        },
        "by": text_or_null(
            "Nightly only. `file.opened`: the id of the session the request came from, null for none."
        ),
        "workroom": text_or_null(
            "Nightly only. `file.opened`: the scope id of the caller's session, null for none. The event goes \
             to the subscribers of that scope, or to every subscriber when it is null."
        ),
        "hostname": text_or_null(
            "Nightly only. `file.opened`: the Mac that is to open the tab, as its app's subscription named it: \
             the one showing the caller's pane, else the first attached to the caller's \
             workroom, else the first app listening, each only when an app listens there. \
             Every other Mac does nothing."
        ),
        "app": text_or_null(
            "Nightly only. `file.opened`: which app on that Mac opens the tab, as its \
             subscription's `app` named it: the first on the Mac to subscribe; null when it named \
             none. Every other app does nothing, so with two apps on one Mac only one acts."
        ),
    })
}

/// A `file.opened`, as an example in `events.subscribe`'s output schema.
pub fn event_example() -> Value {
    json!({
        "event": name::FILE_OPENED,
        "boot": "9b2f6c1e-3d4a-4f5b-8c6d-7e8f9a0b1c2d",
        "revision": 47,
        "request": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
        "path": "/Users/you/workrooms/swift-meadow/src/app.ts",
        "real": "/Users/you/workrooms/swift-meadow/src/app.ts",
        "line": 42,
        "column": 7,
        "split": "right",
        "wait": false,
        "new_file": false,
        "by": "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11",
        "workroom": "4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e",
        "hostname": "joels-macbook.local",
        "app": "com.developwithstyle.workroom",
    })
}

/// One daemon's file opens: the apps listening, and the requests waiting on them. The store's
/// (`Hooks::file_opens`).
#[derive(Default)]
pub struct FileOpens {
    state: Mutex<State>,
    /// Woken by every report, and by a connection that drops its requests.
    changed: Condvar,
}

#[derive(Default)]
struct State {
    /// In subscription order.
    listeners: Vec<Listener>,
    /// By request id.
    pending: HashMap<String, Pending>,
}

/// An app listening for `file.opened`: its subscription's hostname, app and filter, and the flag
/// that says the subscription has ended.
struct Listener {
    hostname: String,
    /// The app instance it said it is (`events.subscribe`'s `app`), when it said one.
    app: Option<String>,
    filter: Filter,
    ended: Arc<AtomicBool>,
}

/// An app that would hear an event: its Mac and the app it said it is.
#[derive(Debug, Clone, PartialEq)]
struct Hearer {
    hostname: String,
    app: Option<String>,
}

impl Listener {
    fn hears(&self, event: &Value) -> bool {
        !self.ended.load(Ordering::SeqCst) && self.filter.passes(event, false)
    }
}

/// A request waiting on its app.
struct Pending {
    event: Value,
    first: Option<First>,
    /// Whether it was saved, once the app reported `closed`.
    closed: Option<bool>,
    /// The ended flag of the subscription that answered.
    answerer: Option<Arc<AtomicBool>>,
}

/// What the app's first report said.
#[derive(Clone)]
enum First {
    Shown { tab: &'static str, workroom: Value },
    Failed(ApiError),
}

impl FileOpens {
    fn lock(&self) -> MutexGuard<'_, State> {
        lock_or_recover(&self.state)
    }

    /// An app listens from now on, until `ended` is set: the subscription on `hostname`, from the
    /// app instance `app` when it named one, whose filter is `filter` (`events.subscribe`).
    pub(super) fn listen(
        &self,
        hostname: String,
        app: Option<String>,
        filter: Filter,
        ended: Arc<AtomicBool>,
    ) {
        let mut state = self.lock();
        state
            .listeners
            .retain(|listener| !listener.ended.load(Ordering::SeqCst));
        state.listeners.push(Listener {
            hostname,
            app,
            filter,
            ended,
        });
    }

    /// The apps that would hear `event`, in the order they subscribed.
    fn hearing(&self, event: &Value) -> Vec<Hearer> {
        hearing(&self.lock(), event)
            .map(|listener| Hearer {
                hostname: listener.hostname.clone(),
                app: listener.app.clone(),
            })
            .collect()
    }

    fn wake(&self) {
        self.changed.notify_all();
    }
}

fn hearing<'a>(state: &'a State, event: &'a Value) -> impl Iterator<Item = &'a Listener> {
    state
        .listeners
        .iter()
        .filter(|listener| listener.hears(event))
}

/// The Mac and app to act on a `file.opened`, among `hearing` (in subscription order): the Mac
/// [`choose_mac`] picks, and of the apps there the first that subscribed. None when none hears it.
fn choose(
    caller: Option<&[ClientInfo]>,
    scope: &[ClientInfo],
    hearing: &[Hearer],
) -> Option<Hearer> {
    let macs: Vec<String> = hearing
        .iter()
        .map(|hearer| hearer.hostname.clone())
        .collect();
    let mac = choose_mac(caller, scope, &macs)?;
    hearing
        .iter()
        .find(|hearer| hearer.hostname == mac)
        .cloned()
}

/// One connection's `file.open` requests, each dropped when it closes: nobody is left to answer.
#[derive(Default)]
pub struct Opens {
    held: Vec<Arc<AtomicBool>>,
    registry: Option<Arc<FileOpens>>,
}

impl Drop for Opens {
    fn drop(&mut self) {
        for dropped in &self.held {
            dropped.store(true, Ordering::SeqCst);
        }
        if let Some(registry) = &self.registry {
            registry.wake();
        }
    }
}

/// A `file.open`'s parameters, checked.
#[derive(Debug, Clone, PartialEq)]
pub struct Asked {
    pub path: String,
    /// Where `path` really is, a link at its name followed: set once the path is checked, and
    /// None for a new file.
    pub real: Option<String>,
    pub line: Option<u64>,
    pub column: Option<u64>,
    pub split: Option<&'static str>,
    pub wait: bool,
    pub timeout: Option<Duration>,
}

/// The parameters of `params`, or why they are refused. No I/O: run on the connection's reader.
fn asked(params: &Value) -> Result<Asked, ApiError> {
    let path = match params.get("path") {
        Some(Value::String(path)) if !path.contains('\0') && Path::new(path).is_absolute() => {
            path.clone()
        }
        _ => {
            return Err(ApiError::invalid(format!(
                "{OPEN} needs `path`, an absolute path"
            )));
        }
    };
    let position = |key: &str| match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .filter(|number| *number >= 1)
            .map(Some)
            .ok_or_else(|| ApiError::invalid(format!("{OPEN}'s `{key}` is a whole number from 1"))),
    };
    let (line, column) = (position("line")?, position("column")?);
    if column.is_some() && line.is_none() {
        return Err(ApiError::invalid(format!(
            "{OPEN}'s `column` goes only with `line`"
        )));
    }
    let split = match params.get("split") {
        None | Some(Value::Null) => None,
        Some(Value::String(split)) => Some(
            SPLITS
                .into_iter()
                .find(|known| known == split)
                .ok_or_else(|| ApiError::invalid(format!("{OPEN}'s `split` is right or down")))?,
        ),
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{OPEN}'s `split` is right or down"
            )));
        }
    };
    let wait = match params.get("wait") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(wait)) => *wait,
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{OPEN}'s `wait` is true or false"
            )));
        }
    };
    let timeout = match params.get("timeout_ms") {
        None | Some(Value::Null) => None,
        Some(_) if !wait => {
            return Err(ApiError::invalid(format!(
                "{OPEN}'s `timeout_ms` goes only with `wait`"
            )));
        }
        Some(millis) => Some(Duration::from_millis(millis.as_u64().ok_or_else(|| {
            ApiError::invalid(format!("{OPEN}'s `timeout_ms` is a whole number from 0"))
        })?)),
    };
    Ok(Asked {
        path,
        real: None,
        line,
        column,
        split,
        wait,
        timeout,
    })
}

/// `path` as opened, and whether it is a new file: a file's real path, links (a link at the leaf
/// too) and `..` resolved; or for nothing in a folder that exists (a new file, or a link to
/// nothing), its folder's real path and its own name. A folder is refused, and so is a path whose
/// folder doesn't exist (`NotFound`). Something there that can't be looked at (a folder on the
/// way this user can't search) is opened as it is, for the app's read to say why.
fn checked(path: &str) -> Result<(String, Option<String>, bool), ApiError> {
    let given = Path::new(path);
    let missing_folder = || {
        ApiError::new(
            kind::NOT_FOUND,
            format!("{path:?} is in a folder that doesn't exist"),
        )
    };
    let new_file = match std::fs::metadata(given) {
        Ok(metadata) if metadata.is_dir() => {
            return Err(ApiError::invalid(format!(
                "{path:?} is a folder, and {OPEN} opens a file"
            )));
        }
        Ok(_) => false,
        Err(error)
            if error.kind() == std::io::ErrorKind::NotFound
                || error.raw_os_error() == Some(libc::ENOTDIR) =>
        {
            match given.parent() {
                Some(folder) if folder.is_dir() => true,
                _ => return Err(missing_folder()),
            }
        }
        Err(_) => false,
    };
    let (Some(folder), Some(leaf)) = (given.parent(), given.file_name()) else {
        return Err(ApiError::invalid(format!("{path:?} names no file")));
    };
    // The path keeps its name, so a link the working tree holds opens as the tree's own file
    // (one buffer with the Files tree's); `real` says where a file that is there really is, a
    // link at its name followed, so the app opens one that leads out of its tree there.
    let real = (!new_file)
        .then(|| std::fs::canonicalize(given).ok())
        .flatten()
        .map(|real| real.to_string_lossy().into_owned());
    let folder = std::fs::canonicalize(folder).unwrap_or_else(|_| folder.to_path_buf());
    Ok((
        folder.join(leaf).to_string_lossy().into_owned(),
        real,
        new_file,
    ))
}

/// The Mac to open the file tab on, among `listening` (the hostnames of the apps that would hear
/// the event, in subscription order), each step taken only when an app listens there: the one
/// showing the caller's pane (`caller`, its clients); else the first Mac attached to the caller's
/// workroom (`scope`, the clients of every session in its scope: the earliest live pane client
/// among them on a Mac where an app listens); else the first app listening. None when none does.
pub fn choose_mac(
    caller: Option<&[ClientInfo]>,
    scope: &[ClientInfo],
    listening: &[String],
) -> Option<String> {
    let listens = |mac: &String| listening.contains(mac);
    let first_attached = || {
        scope
            .iter()
            .filter(|client| {
                client.identity.kind == Some(ClientKind::Pane)
                    && client.identity.hostname.as_ref().is_some_and(listens)
                    && client.keepalive != KeepaliveState::Stale
            })
            .min_by_key(|client| (client.attached_at, client.id))
            .and_then(|client| client.identity.hostname.clone())
    };
    caller
        .and_then(showing_mac)
        .filter(listens)
        .or_else(first_attached)
        .or_else(|| listening.first().cloned())
}

/// The `file.opened` event of the request `id` for `asked`, its path checked: `new_file`, from
/// the session `by` in `workroom`'s scope, to be opened on `hostname` by the app `app` there.
pub fn event(
    asked: &Asked,
    id: &str,
    new_file: bool,
    by: Option<&str>,
    workroom: Option<&str>,
    hostname: Option<&str>,
    app: Option<&str>,
) -> Value {
    json!({
        "event": name::FILE_OPENED,
        "request": id,
        "path": asked.path,
        "real": asked.real,
        "line": asked.line,
        "column": asked.column,
        "split": asked.split,
        "wait": asked.wait,
        "new_file": new_file,
        "by": by,
        "workroom": workroom,
        "hostname": hostname,
        "app": app,
    })
}

/// Starts the `file.open` `call` asks for: refused at once when its parameters are, or the daemon
/// holds as many as it can; else answered from a thread of its own.
pub fn start(opens: &mut Opens, call: &Call, writer: &SharedWriter, stream: u32) {
    let send = {
        let writer = Arc::clone(writer);
        move |result: Result<Value, ApiError>, more: bool| {
            super::send(&writer, stream, super::reply(result, more))
        }
    };
    let asked = match asked(call.params) {
        Ok(asked) => asked,
        Err(error) => {
            send(Err(error), false);
            return;
        }
    };
    let Some(place) = super::Slot::acquire_from(&OPENS, MAX_OPENS) else {
        send(
            Err(ApiError::new(
                kind::BUSY,
                format!(
                    "{MAX_OPENS} file opens are already waiting on this daemon, the most it \
                     holds at once; try again when one has ended"
                ),
            )),
            false,
        );
        return;
    };
    let registry = Arc::clone(&call.sessions.hooks().file_opens);
    opens.registry.get_or_insert_with(|| Arc::clone(&registry));
    let dropped = Arc::new(AtomicBool::new(false));
    opens
        .held
        .retain(|held| Arc::strong_count(held) > 1 && !held.load(Ordering::SeqCst));
    opens.held.push(Arc::clone(&dropped));
    let sessions = call.sessions.clone();
    let caller = call.caller.clone();
    let spawned = std::thread::Builder::new()
        .name("terminal file open".into())
        .spawn({
            let send = send.clone();
            move || {
                let _place = place;
                open(
                    &sessions,
                    caller.as_deref(),
                    &asked,
                    &dropped,
                    ANSWER,
                    &send,
                );
            }
        });
    if let Err(error) = spawned {
        crate::note!("terminal API: no thread for a file open: {error}");
        send(
            Err(ApiError::new(
                kind::INTERNAL_ERROR,
                format!("the daemon could not start a thread for the open: {error}"),
            )),
            false,
        );
    }
}

/// One `file.open`, start to end, sending its replies with `send` (which says whether each went
/// out): the path checked, the app asked, and its reports waited for, the first for at most
/// `answer_within`. Ends early, unanswered, once `dropped` says the connection has gone.
pub fn open(
    sessions: &SessionStore,
    caller: Option<&str>,
    asked: &Asked,
    dropped: &AtomicBool,
    answer_within: Duration,
    send: &dyn Fn(Result<Value, ApiError>, bool) -> bool,
) {
    let started = Instant::now();
    // Bounded as the file service's own calls are: a path on a mount that has stopped answering
    // must not hold this request, or the worker, forever.
    let given = asked.path.clone();
    let (path, real, new_file) = match crate::vcs::file::bounded(move || checked(&given)) {
        Ok(Ok(checked)) => checked,
        Ok(Err(error)) => {
            send(Err(error), false);
            return;
        }
        Err(why) => {
            send(
                Err(ApiError::new(
                    kind::BUSY,
                    format!("{:?} couldn't be looked up: {why}", asked.path),
                )),
                false,
            );
            return;
        }
    };
    // The caller may have gone while the path was looked up: nobody is left to answer.
    if dropped.load(Ordering::SeqCst) {
        return;
    }
    let asked = Asked {
        path,
        real,
        ..asked.clone()
    };
    let described = sessions.described();
    let caller_session = caller.and_then(|caller| {
        described
            .iter()
            .find(|session| session.info.id.to_hyphenated() == caller)
    });
    let workroom_of = |session: &crate::terminal::session::Described| {
        session
            .info
            .metadata
            .iter()
            .find(|(key, _)| key == "workroom")
            .map(|(_, value)| value.clone())
    };
    let workroom = caller_session.and_then(workroom_of);
    // Every session in the caller's scope, or with no scope the caller's own.
    let scope: Vec<ClientInfo> = match (&workroom, caller_session) {
        (Some(workroom), _) => described
            .iter()
            .filter(|session| workroom_of(session).as_ref() == Some(workroom))
            .flat_map(|session| session.clients.iter().cloned())
            .collect(),
        (None, Some(session)) => session.clients.clone(),
        (None, None) => Vec::new(),
    };
    let registry = &sessions.hooks().file_opens;
    let id = crate::terminal::program_status::new_boot().to_hyphenated();
    let mut told = event(
        &asked,
        &id,
        new_file,
        caller,
        workroom.as_deref(),
        None,
        None,
    );
    let listening = registry.hearing(&told);
    let Some(chosen) = choose(
        caller_session.map(|session| session.clients.as_slice()),
        &scope,
        &listening,
    ) else {
        send(
            Err(ApiError::new(
                kind::APP_NOT_LISTENING,
                "no Workroom app is listening to this daemon for file opens: open the Workroom \
                 app, or update it",
            )),
            false,
        );
        return;
    };
    told["hostname"] = json!(chosen.hostname);
    told["app"] = json!(chosen.app);
    // Held before it is told, so a quick app's report finds it.
    registry.lock().pending.insert(
        id.clone(),
        Pending {
            event: told.clone(),
            first: None,
            closed: None,
            answerer: None,
        },
    );
    if !sessions.hooks().events.file_opened(told) {
        registry.lock().pending.remove(&id);
        send(
            Err(ApiError::new(
                kind::BUSY,
                "the daemon is being handed off to its next program; try again when it has been",
            )),
            false,
        );
        return;
    }
    let answer_by = started + answer_within;
    let wait_until = asked
        .timeout
        .and_then(|timeout| started.checked_add(timeout));
    let base = json!({
        "request": id,
        "path": asked.path,
        "line": asked.line,
        "column": asked.column,
        "new_file": new_file,
        "caller": caller,
    });
    // The first reply, once it has been sent: what the last repeats.
    let mut first_sent: Option<Value> = None;
    let mut state = registry.lock();
    loop {
        let now = Instant::now();
        if dropped.load(Ordering::SeqCst) {
            state.pending.remove(&id);
            return;
        }
        let Some(pending) = state.pending.get(&id) else {
            return;
        };
        let (answer, next_check) = match &first_sent {
            None => match &pending.first {
                Some(First::Failed(error)) => (Some((Err(error.clone()), false)), now),
                Some(First::Shown { tab, workroom }) => {
                    let mut reply = base.clone();
                    reply["tab"] = json!(tab);
                    reply["workroom"] = workroom.clone();
                    (Some((Ok(reply), asked.wait)), now)
                }
                // `timeout_ms` counts from the request, so it also bounds the wait for the
                // first report: a slow open, or an app that never answers.
                None if wait_until.is_some_and(|until| now >= until) => (
                    Some((
                        Err(ApiError::new(
                            kind::WAIT_TIMEOUT,
                            format!("no app had opened {} when the timeout passed", asked.path),
                        )),
                        false,
                    )),
                    now,
                ),
                None if now >= answer_by => (
                    Some((
                        Err(ApiError::new(
                            kind::APP_NOT_LISTENING,
                            format!(
                                "no app answered within {}s: the Workroom app listening to this \
                                 daemon may be too old to open files",
                                answer_within.as_secs()
                            ),
                        )),
                        false,
                    )),
                    now,
                ),
                None if hearing(&state, &pending.event).next().is_none() => (
                    Some((
                        Err(ApiError::new(
                            kind::APP_NOT_LISTENING,
                            "the app stopped listening before it opened the file",
                        )),
                        false,
                    )),
                    now,
                ),
                None => {
                    let next = answer_by.min(now + RECHECK);
                    (None, wait_until.map_or(next, |until| until.min(next)))
                }
            },
            Some(first) => {
                let gone = match &pending.answerer {
                    Some(answerer) => answerer.load(Ordering::SeqCst),
                    None => hearing(&state, &pending.event).next().is_none(),
                };
                if let Some(saved) = pending.closed {
                    let mut last = first.clone();
                    last["saved"] = json!(saved);
                    (Some((Ok(last), false)), now)
                } else if wait_until.is_some_and(|until| now >= until) {
                    (
                        Some((
                            Err(ApiError::new(
                                kind::WAIT_TIMEOUT,
                                format!(
                                    "the file tab for {} was still open when the timeout passed",
                                    asked.path
                                ),
                            )),
                            false,
                        )),
                        now,
                    )
                } else if gone {
                    (
                        Some((
                            Err(ApiError::new(
                                kind::APP_NOT_LISTENING,
                                "the app stopped listening before the file tab closed",
                            )),
                            false,
                        )),
                        now,
                    )
                } else {
                    let recheck = now + RECHECK;
                    (None, wait_until.map_or(recheck, |until| until.min(recheck)))
                }
            }
        };
        let Some((result, more)) = answer else {
            let left = next_check.saturating_duration_since(now);
            state = recover(registry.changed.wait_timeout(state, left)).0;
            continue;
        };
        if !more {
            state.pending.remove(&id);
        }
        drop(state);
        if more && let Ok(reply) = &result {
            first_sent = Some(reply.clone());
        }
        let sent = send(result, more);
        if !sent || !more {
            if more {
                registry.lock().pending.remove(&id);
            }
            return;
        }
        state = registry.lock();
    }
}

/// `file.report`: the app answers one request, from a connection whose subscriptions'
/// ended flags are `subscriptions`, to know which app answered.
pub fn report(call: &Call, subscriptions: &[Arc<AtomicBool>]) -> Result<Value, ApiError> {
    report_to(
        &call.sessions.hooks().file_opens,
        call.params,
        subscriptions,
    )
}

/// [`report`] to `registry`, of `params`.
fn report_to(
    registry: &FileOpens,
    params: &Value,
    subscriptions: &[Arc<AtomicBool>],
) -> Result<Value, ApiError> {
    let request = params
        .get("request")
        .and_then(Value::as_str)
        .ok_or_else(|| ApiError::invalid(format!("{REPORT} needs a string `request`")))?;
    let state = params
        .get("state")
        .and_then(Value::as_str)
        .and_then(|state| STATES.into_iter().find(|known| *known == state))
        .ok_or_else(|| {
            ApiError::invalid(format!(
                "{REPORT}'s `state` is one of {}",
                STATES.join(", ")
            ))
        })?;
    let workroom = match params.get("workroom") {
        None | Some(Value::Null) => Value::Null,
        Some(workroom @ Value::String(_)) => workroom.clone(),
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{REPORT}'s `workroom` is a string or null"
            )));
        }
    };
    let saved = match params.get("saved") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(saved)) => *saved,
        Some(_) => {
            return Err(ApiError::invalid(format!(
                "{REPORT}'s `saved` is true or false"
            )));
        }
    };
    let failure = || {
        let error = &params["error"];
        let code = error["kind"].as_str().unwrap_or_default();
        let code = REPORTED_KINDS
            .into_iter()
            .find(|known| *known == code)
            .unwrap_or(kind::INTERNAL_ERROR);
        let message = error["message"]
            .as_str()
            .filter(|message| !message.is_empty())
            .unwrap_or("the app could not open the file");
        ApiError::new(code, message)
    };
    let mut held = registry.lock();
    let State { listeners, pending } = &mut *held;
    let pending = pending.get_mut(request).ok_or_else(|| {
        ApiError::new(
            kind::TARGET_NOT_FOUND,
            format!("no file open {request:?} is waiting: it was answered, timed out or dropped"),
        )
    })?;
    if pending.first.is_none() {
        pending.first = Some(match state {
            "failed" => First::Failed(failure()),
            "focused" => First::Shown {
                tab: "focused",
                workroom,
            },
            _ => First::Shown {
                tab: "opened",
                workroom,
            },
        });
        pending.answerer = answerer(listeners, &pending.event, subscriptions);
    }
    if state == "closed" && matches!(pending.first, Some(First::Shown { .. })) {
        pending.closed = Some(saved);
    }
    drop(held);
    registry.wake();
    Ok(json!({}))
}

/// The ended flag of the subscription that answered `event`: the listening one among
/// `subscriptions` (the reporting connection's), else the first listening on the Mac the event
/// named that is the app it named, else the first on that Mac, else the first that hears it.
fn answerer(
    listeners: &[Listener],
    event: &Value,
    subscriptions: &[Arc<AtomicBool>],
) -> Option<Arc<AtomicBool>> {
    let hearing = || listeners.iter().filter(|listener| listener.hears(event));
    let on_mac = |listener: &&Listener| event["hostname"] == *listener.hostname.as_str();
    hearing()
        .find(|listener| {
            subscriptions
                .iter()
                .any(|flag| Arc::ptr_eq(flag, &listener.ended))
        })
        .or_else(|| {
            hearing().find(|listener| on_mac(listener) && event["app"] == json!(listener.app))
        })
        .or_else(|| hearing().find(on_mac))
        .or_else(|| hearing().next())
        .map(|listener| Arc::clone(&listener.ended))
}

#[cfg(test)]
mod tests;
