//! The one surface through which the store tells what observes its sessions about each point in a
//! session's life: kept screens (`crate::terminal::screens`), run sessions (`crate::terminal::run`)
//! and program status (`crate::terminal::program_status`). Each observer's state is its own; the
//! store holds them only here, and calls them only through the methods below.

use std::sync::{Arc, Mutex};

use super::{ClientInfo, Described, SessionId, SessionInfo};
use crate::terminal::program_status::{Hub, Store};
use crate::terminal::run::Runs;
use crate::terminal::screens::KeptScreens;
use crate::terminal::shadow::Shadow;
use crate::util::lock_or_recover;

/// What observes a store's sessions.
///
/// **Every hook is a direct call, on the thread that reached that point, never a queue or a
/// channel.** Output and a session's end are reached on the session's reader, which is the only
/// thread that knows where a client's stream stands: the shadow leads the client by one read, and a
/// pty read can end mid-CSI, mid-UTF-8 or inside a string, so anything put into a client's stream
/// between reads must wait for the parser's ground (learning `pty-reads-split-sequences`). An
/// observer that queued its work would act on a stream position it cannot see. The others are
/// reached on a connection's thread (create, attach, resize, signal, kill) or a kill's own thread,
/// and none of them writes to a client's stream.
#[derive(Default)]
pub struct Hooks {
    pub screens: KeptScreens,
    pub runs: Runs,
    /// Publishes each session's program status to subscribed connections (#358). Its boot names
    /// the store.
    pub program_status: Arc<Hub>,
    /// What a remote pane's session attached from the Mac is built from (ADR 0074).
    pub host: crate::terminal::host_session::HostSource,
    /// The terminal API's events (#687): each session created and ended, each news of its coding
    /// agent, each run transition and each client attaching and leaving (#688), numbered, for
    /// `events.subscribe`. Told only with every session lock released, as program status is, but a
    /// client's coming and going, told under the attachment lock that changed it.
    pub events: Arc<crate::terminal::events::Hub>,
    /// The terminal API's file opens (#906): the apps listening for `file.opened`, and each
    /// `file.open` waiting on an app's `file.report`. No session's state: kept here because it is
    /// the store's, one per daemon, as the events are.
    pub file_opens: Arc<crate::terminal::api::FileOpens>,
}

impl Hooks {
    /// A new session is about to take `id`, under the store's lock: it supersedes whatever record
    /// its id had, or a shell that exits before its first record would leave the old one to be
    /// shown as its last screen. Whether there was one; the directory is synced in `created`.
    pub(super) fn creating(&self, id: SessionId) -> bool {
        self.screens
            .get()
            .is_some_and(|screens| screens.remove_unsynced(id))
    }

    /// The new session is in the store, whose lock is still held: its `session.created` is told
    /// now, so a `session.label` (which takes the store's lock, then tells under it) can't set a
    /// label between the session entering the store and the events knowing it, a label the
    /// events would then never tell (#694). `info` is the session as `list` reports it, before its
    /// reader starts. Only the hub's own locks are taken, which never wait on the store's.
    pub(super) fn announce(&self, info: SessionInfo) {
        let id = info.id;
        let listing = crate::terminal::api::session_json(&Described {
            info,
            title: None,
            coding_agent: None,
            resume: None,
            clients: Vec::new(),
        });
        self.events.created(id, listing);
    }

    /// The new session is in the store and the store's lock is released, its creation told
    /// (`announce`). `superseded` is what `creating` said.
    pub(super) fn created(&self, run: bool, superseded: bool) {
        if run {
            self.runs.raise();
        }
        if superseded && let Some(screens) = self.screens.get() {
            let _ = screens.sync();
        }
    }

    /// A session's screen may have changed, or its record is still owed: output, a resize, a
    /// repaint that re-inflated its history, `mark_changed`, or a record left for the next pass.
    pub(super) fn screen_changed(&self) {
        self.screens.raise();
    }

    /// A run session's supervisor was signalled, so it is about to write a new status; the runs
    /// watcher may be asleep on a finished one.
    pub(super) fn run_signalled(&self) {
        self.runs.raise();
    }

    /// The reader removed its session from the store, under `TERMINATING`: its record goes on the
    /// screens thread's next pass, and a run's status file on the runs watcher's.
    pub(super) fn ended(&self, run: bool) {
        self.screens.raise();
        if run {
            self.runs.raise();
        }
    }

    /// A client killed `id`, after it left the store: killing is how the app says its user closed
    /// the pane, and that ends its record too.
    pub(super) fn killed(&self, id: SessionId) {
        if let Some(screens) = self.screens.get() {
            screens.remove(id);
        }
    }

    /// A client killed every session, after they left the store.
    pub(super) fn killed_all(&self) {
        if let Some(screens) = self.screens.get() {
            screens.remove_all();
        }
    }

    /// A killed run session's shell is gone: its status file goes on the runs watcher's next pass.
    pub(super) fn run_killed(&self) {
        self.runs.raise();
    }

    /// The boot a status event names, for an event built under a session's shadow lock.
    pub(super) fn boot(&self) -> SessionId {
        self.program_status.boot()
    }

    /// A read changed `id`'s program status: published, with every session lock released, to the
    /// app's subscribers, and to the terminal API's events as `agent`, its coding agent now.
    pub(super) fn status_changed(&self, id: SessionId, published: Published) {
        let Published {
            event,
            blocked,
            agent,
        } = published;
        self.program_status.publish(id, event, blocked);
        self.events.program_status(id, agent);
    }

    /// A client attached to `id` (#688), under the attachment lock that registered it.
    pub(super) fn client_attached(&self, id: SessionId, client: &ClientInfo) {
        self.events
            .client_attached(id, crate::terminal::api::client_identity_json(client));
    }

    /// The client numbered `client` left its session: it detached, or was dropped for not
    /// reading (#688). Under the attachment lock that removed it.
    pub(super) fn client_detached(&self, client: u64) {
        self.events.client_detached(client);
    }

    /// The session's reader has ended it, with its shell's exit code when it saw one.
    pub(super) fn session_ended(&self, id: SessionId, exit_code: Option<i32>) {
        self.events.ended(id, exit_code);
    }

    /// A program status probe's answer did not fit the pty's input queue.
    pub(super) fn reply_dropped(&self) {
        self.program_status.reply_dropped();
    }

    /// Applies `change` to the session's program status under its shadow lock, and publishes the
    /// result, with the lock released, if it changed anything.
    pub(super) fn change_program_status(
        &self,
        id: SessionId,
        shadow: &Mutex<Shadow>,
        change: impl FnOnce(&mut Store),
    ) {
        let published = {
            let mut shadow = lock_or_recover(shadow);
            shadow.status().and_then(|status| {
                change(status);
                let blocked = status.commit_at(crate::util::unix_millis())?;
                Some(Published::of(status, self.boot(), id, blocked))
            })
        };
        if let Some(published) = published {
            self.status_changed(id, published);
        }
    }

    /// The session's program has exited: its running records go, and every subscriber is told so,
    /// then that the session has ended.
    pub(super) fn program_ended(&self, id: SessionId, shadow: &Mutex<Shadow>) {
        self.change_program_status(id, shadow, Store::drop_on_exit);
        self.program_status.ended(id);
    }
}

/// A committed change to a session's program status, taken under its shadow lock and published
/// once it is released: the app's `status` event, whether a record entered blocked, and the coding
/// agent as the terminal API lists it.
pub(super) struct Published {
    event: Vec<u8>,
    blocked: bool,
    agent: serde_json::Value,
}

impl Published {
    pub(super) fn of(status: &Store, boot: SessionId, id: SessionId, blocked: bool) -> Published {
        Published {
            event: status.event(boot, id, crate::util::unix_millis()),
            blocked,
            agent: serde_json::json!(status.coding_agent()),
        }
    }
}
