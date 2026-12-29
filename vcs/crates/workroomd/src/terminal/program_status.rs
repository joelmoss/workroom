//! Program status (OSC 7501, #358): what each session's program says it is doing, and the
//! `Service::ProgramStatus` that publishes it to the app.
//!
//! **Why the daemon keeps the records.** A daemon-backed pane's process is the `workroomd attach`
//! relay, which only copies output bytes into the pane, and GhosttyKit's apprt ignores 7501 anyway.
//! So the app's own terminal never sees a report. The shadow terminal does (`vt.rs`): it
//! answers the program's support probe, and hands every report here. The terminal stores nothing;
//! [`Store`] applies the record rules terminal.h gives the embedder, and the service pushes each
//! session's records to every subscribed connection on stream 0, the way File's `watch` pushes
//! changes (`watch.rs`).
//!
//! The pure record rules are [`Store`]; the publisher is [`Hub`]; the requests are [`dispatch`].
//! The wire is pinned by `testdata/program-status/*.json`, which the app's decoder tests share.
//!
//! Methods, as JSON on one envelope per request, each answered `Reply::new(1, …)`:
//!
//! - `subscribe` — `{"available":true}`, then one `status` event per live session, then
//!   `snapshot-complete`, then live events. Without `terminal-state`, `{"available":false,…}`.
//! - `unsubscribe` — `{"ok":true}`.
//! - `seen {session, revision, states?}` — drops the session's `done`/`error` records the app has
//!   shown (as of `revision`), its command result too; `{"ok":true}`, or `unknown_session`.
//! - `clear {session}` — drops every record (the app's "Clear status"); the same replies.
//! - `answer {session, held, decision}` — answers the session's held request (#770,
//!   [`hold`]); `{"ok":true}`, `stale`, `unsupported` or `unknown_session`.
//! - `release {session}` — ends its held request with no decision; `{"ok":true}` or
//!   `unknown_session`. `release {all: true}` ends every session's and drops every Codex Always
//!   allow rule (the Labs switch turning off); `{"ok":true}`.
//! - `transcripts {cwd?, under?, limit?}` — past Claude Code, Codex, Pi and Oh My Pi conversations from their
//!   own transcripts on this machine (#772, [`transcripts`]), scanned one at a time off the
//!   connection's thread and answered within 20 s; `{transcripts, truncated}`, `unsupported`,
//!   `busy` or `unavailable`. Needs no terminal state.
//!
//! A session also keeps one **command result** (#473): how its shell's last long command ended,
//! from OSC 133 rather than from the program. It is sent as one more record, with an `exitCode`
//! no program's record has, so an app that predates it shows a plain finished or failed mark.
//!
//! Each `status` event also carries the session's **resume record** whole (ADR 0082, #824), its
//! command with the arguments, which the app saves in the tab's saved-layout entry. This service
//! is the app's alone, so it is the one place the arguments go: the terminal API lists a record
//! without them. The record is copied into the [`Store`] from the session's resume state as a
//! report changes it or its owner's exit clears it (`Store::set_resume`), and published as any
//! change is.
//!
//! **Time in state** (#762). Each record, the command result and the session as a whole carry a
//! wall-clock `changed_at` in milliseconds: when the record's state, or the session's rolled-up
//! state (a record's state, a record appearing or going, the command result), last changed. The
//! store keeps no clock: a change leaves its stamp pending, and `commit_at` stamps it with the
//! time it is given. A message or progress change keeps the stamp. 0 means not known: a record a
//! daemon that predates the stamps handed off, until the session's next change stamps it.
//!
//! **The coding agent's hook reports** (#765–#767, ADR 0084) are kept beside the records as
//! `agent` ([`agent::Agent`]), from `session.hook`, and sent whole in the `status` event; null
//! until the first. They add detail only: the records stay the source of state. They follow the
//! pane's outermost conversation: a nested run's reports are ignored while it lasts
//! (`Store::hook_from`), and a report that changes nothing but when it came publishes nothing.
//!
//! **The daemon's clock.** Each `status` event ends with `now`, the daemon's wall clock when it
//! was made, which the app measures every stamp against: a host's clock need not agree with the
//! Mac's. A subscriber's sink compares events without it, so a commit that changes nothing
//! visible still costs no write.

pub mod agent;
pub mod hold;
pub mod stopped;
pub mod transcripts;

use std::borrow::Cow;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::daemon::rpc::{self, SharedWriter};
use crate::daemon::transport::Closer;
use crate::terminal::session::{SessionId, SessionStore};
use crate::util::{lock_or_recover, recover};
use wr_protocol::envelope::{Envelope, MAX_ENVELOPE_PAYLOAD, Service};
use wr_protocol::reply::Reply;

/// The Rust half of the plan's constants; `ProgramStatusLimits` is the app's.
pub mod limits {
    use std::time::Duration;

    /// The least time between two status events to one subscriber, past the first after quiet:
    /// an agent streaming `working:msg=…` per token must not cost the app a decode per token.
    pub const PUBLISH_THROTTLE: Duration = Duration::from_millis(50);
    /// Records kept per session: the minimum terminal.h asks every embedder to allow.
    #[cfg(any(test, feature = "terminal-state"))]
    pub const MAX_RECORDS: usize = 64;
    /// The most bytes of a `title` or `message` kept: a tooltip line and a notification body, with
    /// room to spare, and 64 of them stay far under one envelope. A hook's prompt, tool summary
    /// and todo text are cut to it too.
    pub const MAX_TEXT: usize = 512;
    /// How long a shell command runs before its end is a command result (#473): long enough to
    /// switch away over, and longer than the quick commands and typos that would only be noise.
    #[cfg(any(test, feature = "terminal-state"))]
    pub const LONG_COMMAND: Duration = Duration::from_secs(10);
    /// How long a program that never probed (#481) must stay running and in the foreground after
    /// it blocks before it may alert: a `cat` of a recording has exited by then, or the shell's
    /// prompt has dropped the record.
    pub const GRACE: Duration = Duration::from_secs(1);
}

/// The exit status of a command stopped with ^C (128 + SIGINT): the user ended it, so it is
/// neither a pass nor a failure worth a mark.
#[cfg(any(test, feature = "terminal-state"))]
const INTERRUPTED: i32 = 130;

/// The wire id of a command result. It has a space, which `printable` refuses in a report's id,
/// so no program's record can share it.
const COMMAND_ID: &str = "shell command";

/// The wall clock `Store::commit` stamps with in tests: 2026-11-21 12:00:00 UTC.
#[cfg(test)]
pub const TEST_NOW_MS: u64 = 1_795_780_800_000;

/// The wire version of this service, in every reply. Separate from `PROTOCOL_VERSION`, which says
/// whether the service exists at all.
pub const SERVICE_VERSION: u32 = 1;

/// A process group, as `tcgetpgrp` names it. 0 when the foreground could not be read, and never
/// probed for liveness.
pub type Group = libc::pid_t;

/// A process, as `kill` names it. 0 for not known.
pub type Pid = libc::pid_t;

/// What a record says its program is doing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Idle,
    Working,
    Done,
    Blocked,
    Error,
}

impl State {
    /// Working and blocked describe a program that is running; they go when it does.
    fn is_live(self) -> bool {
        matches!(self, State::Working | State::Blocked)
    }
}

/// What a blocked program needs from the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    None,
    Permission,
    Question,
    Auth,
}

/// One report, as libghostty decoded it.
#[cfg(any(test, feature = "terminal-state"))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub id: String,
    pub state: State,
    pub kind: Kind,
    pub progress: i8,
    pub app: String,
    pub title: String,
    pub message: String,
}

/// What the shadow terminal saw during one write, in order. Applied after the write, with the
/// pty's foreground group read once for all of them (`Shadow::write_from_pty`).
#[cfg(any(test, feature = "terminal-state"))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Report(Report),
    /// A CLEAR report: this id and its subtree, or every record for an empty id.
    Clear(String),
    /// OSC 133 PROMPT_START: the shell is back.
    Prompt,
    /// RIS. libghostty sends a CLEAR with an empty id first.
    Reset,
    /// The daemon answered a support probe from the foreground group.
    Probed,
    /// The shell's OSC 133 D closed a command whose C the terminal saw, `ran` after it, with
    /// `line` the title the shell gave the command (empty when it gave none). `exit_code` is the
    /// D's, `None` when it carried none, or when no D came and a prompt closed the command (#691:
    /// `exec zsh`, a shell that replaced the one that ran it).
    Command {
        exit_code: Option<i32>,
        ran: Duration,
        line: String,
    },
}

/// One record, as the session keeps it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    id: String,
    state: State,
    kind: Kind,
    progress: i8,
    /// As reported; resolved from the nearest ancestor when serialised.
    app: String,
    title: String,
    message: String,
    /// The foreground group when the report arrived: the program that sent it.
    owner: Group,
    /// The revision that last changed it, which `seen` is gated on.
    updated: u64,
    /// Which time this record blocked, numbered across the session; 0 until it first blocks.
    episode: u64,
    /// Whether the app may alert for it: its sender asked whether the daemon supports the
    /// protocol, or, never having asked, stayed a running program for `GRACE` after it blocked
    /// (`promote_unprobed`). A `cat` of a file full of 7501 does neither.
    notify: bool,
    /// When an unprobed request blocked, for `promote_unprobed`. Never carried: a hand-off's
    /// starts its grace again at the next tick.
    #[serde(skip)]
    blocked_at: Option<Instant>,
    /// When its state last changed, in wall-clock milliseconds (#762); 0 while the change is
    /// waiting for `commit_at` to stamp it. The default reads a hand-off from a daemon that kept
    /// none, which the next commit stamps.
    #[serde(default)]
    changed_at: u64,
}

/// A session's coding agent as the terminal API lists it (`Store::coding_agent`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct CodingAgent {
    pub state: State,
    /// The program that reported, as its record or nearest ancestor names it; empty if none does.
    pub app: String,
    pub message: String,
    /// Whether a record is blocked on the user and may alert (`Record::notify`).
    pub waiting_on_user: bool,
    /// The background work its stopped turn left running ([`stopped`]), which will wake it with
    /// a turn of its own; absent when there is none.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub background_work: Vec<stopped::BackgroundWork>,
}

/// How the shell's last long command ended (#473), kept apart from the records so no program's
/// report, CLEAR or reset touches it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandResult {
    exit_code: i32,
    line: String,
    /// As `Record::updated`.
    updated: u64,
    /// As `Record::changed_at`.
    #[serde(default)]
    changed_at: u64,
}

impl CommandResult {
    fn state(&self) -> State {
        if self.exit_code == 0 {
            State::Done
        } else {
            State::Error
        }
    }
}

/// What `Store` logs once per session.
#[cfg(any(test, feature = "terminal-state"))]
const LOGGED_INVALID: u8 = 1;
#[cfg(any(test, feature = "terminal-state"))]
const LOGGED_EVICTED: u8 = 2;
#[cfg(any(test, feature = "terminal-state"))]
const LOGGED_TITLE: u8 = 4;
#[cfg(any(test, feature = "terminal-state"))]
const LOGGED_MESSAGE: u8 = 8;

/// One session's records and the rules terminal.h gives for them. Pure: no FFI and no clock.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Store {
    /// Oldest update first, which is the eviction order.
    records: Vec<Record>,
    /// Bumped by each `commit` that publishes a change.
    revision: u64,
    /// The last episode handed out.
    episode: u64,
    /// The group of the program run that is reporting, until its prompt, reset or death.
    reporting: Option<Group>,
    /// The group that was foreground when the daemon answered a probe in this run.
    probed: Option<Group>,
    /// The default reads a hand-off from a daemon that kept none.
    #[serde(default)]
    command: Option<CommandResult>,
    /// A run session's state, as its supervisor last wrote it (`crate::terminal::run`):
    /// `running <pid>`, `stopped`, `exited <code>` and so on. None for a shell.
    #[serde(default)]
    run: Option<String>,
    /// Whether the shell has sent an OSC 133 mark (a prompt or a command's end), which is what a
    /// `command_finished` wait needs (#690). Carried by a hand-off, so the next program doesn't
    /// refuse that wait until the shell's next prompt; the default reads one from a daemon that
    /// kept none. Never published: no status event says it.
    #[serde(default)]
    shell_marks: bool,
    /// When the session's rolled-up state last changed, in wall-clock milliseconds (#762): any
    /// record's state, a record appearing or going, the command result. 0 until the first change.
    /// The default reads a hand-off from a daemon that kept none.
    #[serde(default)]
    changed_at: u64,
    /// What the session's coding agent last told its hooks (`session.hook`), absent until the
    /// first report. Carried by a hand-off; the default reads one from a daemon that kept none.
    #[serde(default)]
    agent: Option<agent::Agent>,
    /// The process of the program whose conversation `agent` follows (the hook's nearest
    /// ancestor named as the program is, `terminal::api::hook`), 0 for not known. While it lives,
    /// and the conversation hasn't ended, another conversation's reports (a nested run's) are
    /// ignored; its own process moving to another conversation (`/clear`, `/new`, `/resume`) is
    /// followed.
    /// Carried by a hand-off, which the program outlives; the default reads one from a daemon
    /// that kept none, which any conversation may replace.
    #[serde(default)]
    agent_owner: Pid,
    /// The shell's prompt came back, or the session's program exited, since `agent`'s
    /// conversation was taken up: its program is done with the pane, so another conversation may
    /// replace it. Nothing published changes. Carried by a hand-off.
    #[serde(default)]
    agent_released: bool,
    /// The coding agent's turn stopped (Claude Code's `Stop` hook) and no new one has started:
    /// published as finished whatever its program still reports ([`stopped`]). Carried by a
    /// hand-off; the default reads one from a daemon that kept none.
    #[serde(default)]
    stopped: Option<stopped::Stopped>,
    /// The coding agent's permission request Workroom holds until it is answered (#770), or
    /// none. Never carried: its hook's connection dies with the old program.
    #[serde(skip)]
    held: Option<hold::Held>,
    /// What Always allow allowed for a Codex conversation in this session (`hold::Rule`), never
    /// sent. Carried by a hand-off; the default reads one from a daemon that kept none.
    #[serde(default)]
    rules: Vec<hold::Rule>,
    /// The rolled-up state changed since the last commit, which stamps `changed_at`. Never
    /// carried, as `dirty` isn't.
    #[serde(skip)]
    rolled: bool,
    /// The session's resume record whole (ADR 0082, #824), copied here from its resume state
    /// (`set_resume`) so its status event carries it to the app, which saves it in the tab's
    /// saved-layout entry. Never carried: a hand-off carries the resume state itself, and the
    /// next program copies it again (`restore_resume`).
    #[serde(skip)]
    resume: Option<crate::terminal::resume::Whole>,
    /// The program this session was started to resume has started (#825,
    /// `resume::Outcome::ResumeStarted`): its helper's report was accepted, so the app's toast
    /// says it resumed. Never carried: the next program's app already saw it.
    #[serde(skip)]
    resume_started: bool,
    /// The program this session was started to resume could not start or exited with an error at
    /// once (#825, `resume::Outcome::ResumeFailed`), which the app's toast says. Never carried: a
    /// hand-off comes long after.
    #[serde(skip)]
    resume_failed: bool,
    /// The daemon declined the resume this session was started for (#825): its shell's first
    /// prompt came with no report from its helper, the helper never reported in
    /// `resume::DECLINE_AFTER`, or it could not be prepared at all. The app's toast says the pane
    /// got a new shell, and the tab forgets the record. Never carried: a hand-off comes long after.
    #[serde(skip)]
    resume_declined: bool,
    /// How many OSC 133 prompts the shell has sent, so the reader can tell that a write had one
    /// (`prompts`): the first, before a resume's helper reported, declines it. Never carried.
    #[serde(skip)]
    prompts: u64,
    /// Changed since the last `commit`. Never carried: a hand-off freezes between commits.
    #[serde(skip)]
    dirty: bool,
    /// A record entered blocked since the last `commit`.
    #[serde(skip)]
    blocked: bool,
    #[serde(skip)]
    logged: u8,
}

impl Store {
    /// One event from the terminal, sent while `owner` was in the foreground.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn apply(&mut self, event: Event, owner: Group) {
        if matches!(event, Event::Prompt | Event::Command { .. }) {
            self.shell_marks = true;
        }
        if matches!(event, Event::Prompt) {
            self.prompts += 1;
        }
        match event {
            Event::Report(report) => self.report(report, owner),
            Event::Clear(id) => self.clear(&id),
            Event::Prompt => self.drop_on_prompt(),
            Event::Reset => self.reset(),
            Event::Probed => self.probed = Some(owner),
            Event::Command {
                exit_code,
                ran,
                line,
            } => {
                // A command with no exit code has no result to show.
                if let Some(exit_code) = exit_code {
                    self.command_ended(exit_code, ran, &line, owner);
                }
            }
        }
    }

    /// A long command's end replaces the command result; a quick one or a ^C leaves it alone.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn command_ended(&mut self, exit_code: i32, ran: Duration, line: &str, owner: Group) {
        if exit_code == INTERRUPTED || ran < limits::LONG_COMMAND {
            return;
        }
        let line = self.sanitized(line, LOGGED_TITLE, owner);
        self.command = Some(CommandResult {
            exit_code,
            line,
            updated: self.revision + 1,
            changed_at: 0,
        });
        self.dirty = true;
        self.rolled = true;
    }

    /// One read's events, in order, except that a probe counts only after the reports read with
    /// it. A prober has to read the daemon's answer before it can report, so a probe and a report
    /// in one read were printed by something that never read it, which must not alert. A prompt
    /// or reset after the probe ends that run, and the probe with it. `now` is when the read
    /// arrived: it starts the grace of each new unprobed request (`promote_unprobed`, #481).
    ///
    /// shortcut: a replay whose probe and report land in different reads still alerts (a `cat` of
    /// a recorded Claude session: a macOS pty read is at most 1 KiB, and a screen paint separates
    /// them); the probe rule keeps no clock, and telling those apart needs one or the pty's input
    /// queue, if replays ever matter.
    ///
    /// Returns the coding agent's states (`coding_agent`) as the read's events left it, in order,
    /// when it had more than one event: a state reported and replaced within the read is in it,
    /// for the terminal API's waits (#690), which the store's state after the read no longer
    /// shows. Empty for a read of one event or none, whose state after is all there was.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn apply_read(&mut self, events: Vec<Event>, owner: Group, now: Instant) -> Vec<State> {
        let mut probed = false;
        let mut passed: Vec<State> = Vec::new();
        let several = events.len() > 1;
        for event in events {
            match event {
                Event::Probed => probed = true,
                Event::Prompt | Event::Reset => {
                    probed = false;
                    self.apply(event, owner);
                }
                event => self.apply(event, owner),
            }
            if several
                && let Some(agent) = self.coding_agent()
                && passed.last() != Some(&agent.state)
            {
                passed.push(agent.state);
            }
        }
        if probed {
            self.probed = Some(owner);
        }
        for record in self.unprobed_requests() {
            record.blocked_at.get_or_insert(now);
        }
        passed
    }

    /// Lets each unprobed request alert once `GRACE` has passed since it blocked and its sender
    /// is still `eligible`: alive, in the foreground, and not the shell itself (#481). One the
    /// tick meets without a start (handed off) starts its grace now.
    pub fn promote_unprobed(&mut self, now: Instant, eligible: impl Fn(Group) -> bool) {
        let revision = self.revision + 1;
        let mut promoted = false;
        for record in self.unprobed_requests() {
            let since = *record.blocked_at.get_or_insert(now);
            if now.duration_since(since) >= limits::GRACE
                && record.owner > 0
                && eligible(record.owner)
            {
                record.notify = true;
                record.updated = revision;
                promoted = true;
            }
        }
        self.dirty |= promoted;
    }

    /// Whether the shell has sent an OSC 133 mark, here or before a hand-off.
    pub fn shell_marks(&self) -> bool {
        self.shell_marks
    }

    /// Whether `promote_unprobed` has anything to look at, before the tick reads the pty.
    pub fn has_unprobed_request(&self) -> bool {
        self.records
            .iter()
            .any(|r| r.state == State::Blocked && !r.notify)
    }

    fn unprobed_requests(&mut self) -> impl Iterator<Item = &mut Record> {
        self.records
            .iter_mut()
            .filter(|r| r.state == State::Blocked && !r.notify)
    }

    /// Replaces the report's record completely (terminal.h: a value it leaves out is gone).
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn report(&mut self, report: Report, owner: Group) {
        if !printable(&report.id) || !printable(&report.app) {
            self.log_once(
                LOGGED_INVALID,
                "a report whose id or app is not printable ASCII was dropped",
                owner,
            );
            return;
        }
        let title = self.sanitized(&report.title, LOGGED_TITLE, owner);
        let message = self.sanitized(&report.message, LOGGED_MESSAGE, owner);
        if self.reporting.replace(owner).is_none() {
            self.dirty = true;
        }
        let previous = self
            .records
            .iter()
            .position(|r| r.id == report.id)
            .map(|index| self.records.remove(index));
        let was_blocked = previous.as_ref().map(|p| p.state) == Some(State::Blocked);
        let episode = if report.state == State::Blocked && !was_blocked {
            self.episode += 1;
            self.blocked = true;
            self.episode
        } else {
            previous.as_ref().map_or(0, |p| p.episode)
        };
        // The same request from the same sender, sent again: it keeps its grace and promotion.
        let again = previous
            .as_ref()
            .filter(|p| was_blocked && report.state == State::Blocked && p.owner == owner);
        // Time in state: a report in the state its record was already in keeps the stamp; a new
        // record or a new state waits for the commit's.
        let changed_at = match &previous {
            Some(p) if p.state == report.state => p.changed_at,
            _ => {
                self.rolled = true;
                0
            }
        };
        let mut record = Record {
            id: report.id,
            state: report.state,
            kind: report.kind,
            progress: report.progress,
            app: report.app,
            title,
            message,
            owner,
            updated: self.revision + 1,
            episode,
            notify: self.probed == Some(owner) || again.is_some_and(|p| p.notify),
            blocked_at: again.and_then(|p| p.blocked_at),
            changed_at,
        };
        match &previous {
            // Progress alone is not worth an event: the app shows none of it.
            Some(p) if p.same_apart_from_progress(&record) => record.updated = p.updated,
            _ => self.dirty = true,
        }
        if let Some(stopped) = &mut self.stopped {
            // A stopped turn's background work reporting: the daemon follows it to its CLEAR.
            if let Some(work) = stopped.background.iter_mut().find(|w| w.id == record.id) {
                work.tracked = true;
            }
            // Claude Code's own report after the `Stop` hook: the stop took. It sends one only
            // once every `Stop` hook has let it stop, so after Workroom's own.
            if record.id == stopped::ROOT && !stopped.confirmed {
                stopped.confirmed = true;
                stopped.revision = self.revision + 1;
                self.dirty = true;
                self.rolled = true;
            }
        }
        if previous.is_none() && self.records.len() >= limits::MAX_RECORDS {
            self.records.remove(0);
            self.log_once(
                LOGGED_EVICTED,
                "a record over the cap evicted the oldest",
                owner,
            );
        }
        self.records.push(record);
    }

    /// Removes `id` and every record beneath it (`a` takes `a/b`, not `ab`); an empty id removes
    /// every record.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn clear(&mut self, id: &str) {
        // Every record gone (Claude Code CLEARs them all as it exits, so does a reset): so is
        // the turn it stopped.
        if id.is_empty() {
            self.forget_stop();
        }
        self.retain(|r| {
            !(id.is_empty()
                || r.id
                    .strip_prefix(id)
                    .is_some_and(|rest| rest.is_empty() || rest.starts_with('/')))
        });
    }

    /// RIS: the records are gone already (libghostty CLEARs first); so is the run that sent them.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn reset(&mut self) {
        self.end_run();
    }

    /// A new shell prompt: the program that reported has finished. `done` and `error` stay until
    /// the user has seen them.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn drop_on_prompt(&mut self) {
        self.retain(|r| !(r.state.is_live() || r.state == State::Idle));
        self.end_run();
        self.agent_released = true;
        self.forget_stop();
    }

    /// The session's program exited.
    pub fn drop_on_exit(&mut self) {
        self.retain(|r| !r.state.is_live());
        self.agent_released = true;
        self.forget_stop();
    }

    /// The stopped turn is no longer the agent's last word: published again as its records say.
    fn forget_stop(&mut self) {
        if self.stopped.take().is_some() {
            self.dirty = true;
            self.rolled = true;
        }
    }

    /// Drops working and blocked records whose sender's group no longer exists, and forgets the
    /// reporting and probing groups once theirs is gone. A group that only left the foreground
    /// (^Z, `sudo`, an editor) still exists, so nothing goes.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn drop_dead_owners(&mut self, alive: impl Fn(Group) -> bool) {
        self.retain(|r| !r.state.is_live() || alive(r.owner));
        if self.reporting.is_some_and(|group| !alive(group)) {
            self.reporting = None;
            self.dirty = true;
        }
        if self.probed.is_some_and(|group| !alive(group)) {
            self.probed = None;
        }
    }

    /// Whether `drop_dead_owners` has anything to look at. A run that cleared its records on exit
    /// (Claude Code does) still holds `reporting` until a prompt, which a shell without OSC 133
    /// never sends.
    #[cfg(any(test, feature = "terminal-state"))]
    pub fn has_live(&self) -> bool {
        self.reporting.is_some()
            || self.probed.is_some()
            || self.records.iter().any(|r| r.state.is_live())
    }

    /// The app showed the session as of `revision`: its `done`/`error` records (those in `states`)
    /// from then or before go. One that changed after is newer than what was seen, and stays.
    pub fn seen(&mut self, revision: u64, states: &[State]) {
        self.retain(|r| {
            let seen = matches!(r.state, State::Done | State::Error) && states.contains(&r.state);
            !(seen && r.updated <= revision)
        });
        // The finished turn a stop shows goes as a `done` record would.
        if let Some(stopped) = &mut self.stopped
            && stopped.confirmed
            && !stopped.seen
            && states.contains(&State::Done)
            && stopped.revision <= revision
        {
            stopped.seen = true;
            self.dirty = true;
            self.rolled = true;
        }
        if self
            .command
            .as_ref()
            .is_some_and(|c| states.contains(&c.state()) && c.updated <= revision)
        {
            self.command = None;
            self.dirty = true;
            self.rolled = true;
        }
    }

    /// What the terminal API reports of the session's coding agent (#683): its newest record
    /// waiting on the user, else its newest record; `None` with no record. The command result is
    /// the shell's, not a program's, so it never counts.
    pub fn coding_agent(&self) -> Option<CodingAgent> {
        let waiting = |r: &&Record| r.state == State::Blocked && r.notify;
        // A held request needs the user whatever the records say (#770): Codex reports nothing
        // while its hook holds one.
        if let Some(held) = &self.held {
            let app = self
                .agent_record()
                .map(|record| self.app_of(&record).to_string())
                .filter(|app| !app.is_empty())
                .unwrap_or_else(|| held.program.name().to_string());
            return Some(CodingAgent {
                state: State::Blocked,
                app,
                message: held.summary.clone(),
                waiting_on_user: true,
                background_work: self.background_work(),
            });
        }
        let record = self.agent_record()?;
        Some(CodingAgent {
            state: record.state,
            app: self.app_of(&record).to_string(),
            message: record.message.clone(),
            waiting_on_user: self.records.iter().any(|r| waiting(&r)),
            background_work: self.background_work(),
        })
    }

    /// The record `coding_agent` reports: the newest waiting on the user, else the newest, as
    /// published (`published`).
    fn agent_record(&self) -> Option<Record> {
        let records = self.published();
        records
            .iter()
            .rev()
            .find(|r| r.state == State::Blocked && r.notify)
            .or_else(|| records.last())
            .cloned()
    }

    /// The records as the app and the terminal API see them. While a turn is stopped
    /// ([`stopped`]), its program's root record still `working` is published `done` (`idle`,
    /// once the app has seen it), and its background work's own `working` records are not
    /// published: they are listed as `background_work`, and they aren't the agent working. Any
    /// other state its program reports is published as it is.
    fn published(&self) -> Cow<'_, [Record]> {
        let Some(stopped) = self.stopped.as_ref().filter(|stopped| stopped.confirmed) else {
            return Cow::Borrowed(&self.records);
        };
        Cow::Owned(
            self.records
                .iter()
                .filter_map(|r| {
                    if r.state != State::Working {
                        Some(r.clone())
                    } else if r.id == stopped::ROOT {
                        // Seen, it is what the program is: idle at its prompt, which shows no
                        // mark, while the terminal API still lists the agent and its work.
                        Some(Record {
                            state: if stopped.seen {
                                State::Idle
                            } else {
                                State::Done
                            },
                            progress: -1,
                            message: String::new(),
                            updated: r.updated.max(stopped.revision),
                            changed_at: stopped.at,
                            ..r.clone()
                        })
                    } else if stopped.background.iter().any(|w| w.id == r.id) {
                        None
                    } else {
                        Some(r.clone())
                    }
                })
                .collect(),
        )
    }

    /// The background work a stopped turn left running, as far as the daemon knows: what it
    /// follows, while its record is there, and what it can't, as the stop named it.
    fn background_work(&self) -> Vec<stopped::BackgroundWork> {
        let Some(stopped) = self.stopped.as_ref().filter(|stopped| stopped.confirmed) else {
            return Vec::new();
        };
        stopped
            .background
            .iter()
            .filter(|w| !w.tracked || self.records.iter().any(|r| r.id == w.id))
            .map(|w| stopped::BackgroundWork {
                id: w.id.clone(),
                kind: w.kind.clone(),
                description: w.description.clone(),
                since: stopped.at,
                tracked: w.tracked,
            })
            .collect()
    }

    /// The process group that sent the report `coding_agent` gives, when the foreground could be
    /// read as it arrived: so a prompt (#692) can tell the program that reported, still running in
    /// the foreground, from a `done` its crashed program left over the shell.
    pub fn coding_agent_owner(&self) -> Option<Group> {
        self.agent_record()
            .map(|record| record.owner)
            .filter(|owner| *owner > 0)
    }

    /// The process group of the program run that has reported a status, whatever its records
    /// are now (#692): set by any report, kept when the app's `seen` drops the `done` it left, and
    /// gone with the run (its prompt, a reset, the group's death, Clear Status). Carried by a
    /// hand-off, as the whole store is. `None` when no run is reporting, or its group was unknown.
    pub fn reporting_group(&self) -> Option<Group> {
        self.reporting.filter(|group| *group > 0)
    }

    /// The app's "Clear status": every record, the command result, and `reporting`. Not
    /// `probed`: that names the program, which is still running and asked once, so its later
    /// requests still notify.
    pub fn clear_all(&mut self) {
        self.retain(|_| false);
        if self.command.take().is_some() {
            self.dirty = true;
            self.rolled = true;
        }
        if self.reporting.take().is_some() {
            self.dirty = true;
        }
        self.forget_stop();
    }

    /// A run session's state changed (#522).
    pub fn set_run(&mut self, run: String) {
        if self.run.as_ref() != Some(&run) {
            self.run = Some(run);
            self.dirty = true;
        }
    }

    /// The session's resume record is now `resume` (#824): published when it changed. Nothing
    /// else touches it, so the app's Clear status, a reset and the program's exit leave it.
    pub fn set_resume(&mut self, resume: Option<crate::terminal::resume::Whole>) {
        if self.resume != resume {
            self.resume = resume;
            self.dirty = true;
        }
    }

    /// The program this session resumes has started (#825): published once.
    pub fn set_resume_started(&mut self) {
        if !self.resume_started {
            self.resume_started = true;
            self.dirty = true;
        }
    }

    /// The program this session resumed failed at once (#825): published once.
    pub fn set_resume_failed(&mut self) {
        if !self.resume_failed {
            self.resume_failed = true;
            self.dirty = true;
        }
    }

    /// The resume this session was started for was declined (#825): its seeded record goes (the
    /// session's record is now `resume`, what any program reported meanwhile), published once.
    pub fn set_resume_declined(&mut self, resume: Option<crate::terminal::resume::Whole>) {
        self.set_resume(resume);
        if !self.resume_declined {
            self.resume_declined = true;
            self.dirty = true;
        }
    }

    /// How many OSC 133 prompts the shell has sent (`Event::Prompt`).
    pub fn prompts(&self) -> u64 {
        self.prompts
    }

    /// A hand-off's next program has the record its resume state carried (#824), unpublished:
    /// the app already has it, and a new subscriber's snapshot carries it.
    pub fn restore_resume(&mut self, resume: Option<crate::terminal::resume::Whole>) {
        self.resume = resume;
    }

    /// [`Store::hook_from`] from a program whose process isn't known, which any conversation
    /// may replace.
    #[cfg(test)]
    pub fn hook(
        &mut self,
        program: agent::Program,
        event: &str,
        payload: &Value,
        now_ms: u64,
    ) -> bool {
        self.hook_from(program, event, payload, now_ms, 0, |_| true)
    }

    /// One hook report from the session's coding agent (`session.hook`): `event` its
    /// `hook_event_name`, `payload` its input, `now_ms` when it arrived, `reporter` the process of
    /// the program that sent it (0 for not known), `alive` whether a process is still there.
    /// Whether it changed what is published: an event the agent data follows ([`agent::apply`])
    /// that changed more than when the last report came. Any other publishes nothing.
    ///
    /// **The outermost conversation.** Another conversation's report ([`agent::foreign`]) is
    /// ignored while the kept one lasts: until its `SessionEnd`, its program's process goes, or
    /// the shell's prompt comes back (OSC 133) or the session's program exits
    /// (`agent_released`). So a `claude -p` or `codex exec` the agent runs through its shell, or
    /// a script's, reporting into the same pane, never wipes the outer conversation's data. The
    /// kept program's own process reporting another conversation (`/clear`, Codex's `/new`, a
    /// `/resume`) is followed: it is the same program, moved on. With the kept program's process
    /// not known, any conversation replaces it, as the newest report is all there is to go on.
    pub fn hook_from(
        &mut self,
        program: agent::Program,
        event: &str,
        payload: &Value,
        now_ms: u64,
        reporter: Pid,
        alive: impl Fn(Pid) -> bool,
    ) -> bool {
        let foreign = agent::foreign(self.agent.as_ref(), program, payload);
        let owner = self.agent_owner;
        let follows =
            !foreign || self.agent_released || owner == 0 || owner == reporter || !alive(owner);
        let mut changed = false;
        if follows {
            let before = self.agent.clone();
            if agent::apply(&mut self.agent, program, event, payload, now_ms) {
                // A conversation taken up: another, or the same one started again after its end.
                let fresh = match (&before, &self.agent) {
                    (Some(before), Some(after)) => {
                        before.program != after.program
                            || before.session_id != after.session_id
                            || (before.ended && !after.ended)
                    }
                    _ => true,
                };
                if fresh {
                    self.agent_owner = reporter;
                    self.agent_released = false;
                    // Another conversation taken up: what Always allow allowed for the last
                    // one ends with it.
                    if let Some(agent) = &self.agent {
                        hold::keep_only(&mut self.rules, &agent.session_id);
                    }
                } else if owner == 0 {
                    self.agent_owner = reporter;
                }
                changed = !agent::same_apart_from_time(before.as_ref(), self.agent.as_ref());
                if fresh {
                    // Another conversation: the stopped turn was the last one's.
                    changed |= self.stopped.is_some();
                    self.forget_stop();
                }
            }
            if program == agent::Program::Claude {
                changed |= self.follow_turn(event, payload, now_ms);
            }
        }
        self.dirty |= changed;
        // A conversation's Always allow ends with it, and doesn't outlive the program that was
        // asked: Codex sends no `SessionEnd`, so its `SessionStart` (a resume of the same
        // conversation) ends them too. Whichever conversation it is, followed or not.
        if matches!(event, "SessionEnd" | "SessionStart")
            && let Some(conversation) = payload.get("session_id").and_then(Value::as_str)
        {
            hold::forget(&mut self.rules, conversation);
        }
        // The held tool ran, or ran and failed: the terminal answered it, so the hold has nothing
        // left to decide. Whichever conversation reported: a nested run's request is held as the
        // outer's is.
        if matches!(event, "PostToolUse" | "PostToolUseFailure")
            && self
                .held
                .as_ref()
                .is_some_and(|held| hold::ran(held, payload))
        {
            self.end_hold(None, None);
        }
        changed
    }

    /// Claude Code's turn as its hooks report it ([`stopped`]): a `Stop` naming background work
    /// stops it, once Claude Code's own report confirms it (`report`); a new turn of the main
    /// agent ([`stopped::reopens`]) starts again; its conversation's end forgets it. Whether that
    /// changed what is published.
    fn follow_turn(&mut self, event: &str, payload: &Value, now_ms: u64) -> bool {
        let stop = event == "Stop";
        if !stop && event != "SessionEnd" && !stopped::reopens(event, payload) {
            return false;
        }
        let before = (self.published().into_owned(), self.background_work());
        if stop {
            let mut background = stopped::background(payload);
            for work in &mut background {
                work.tracked = self.records.iter().any(|r| r.id == work.id)
                    // Followed already, and gone since: it ended, which the filter shows.
                    || self.stopped.as_ref().is_some_and(|stopped| {
                        stopped.background.iter().any(|w| w.id == work.id && w.tracked)
                    });
            }
            match &mut self.stopped {
                // No background work: Claude Code reports the turn's end itself (`done`).
                _ if background.is_empty() => self.stopped = None,
                // The same turn stopping again (a `Stop` hook of the user's own refused the last
                // stop, then this one): what it waits on may have changed.
                Some(stopped) => {
                    stopped.background = background;
                    if !stopped.confirmed {
                        stopped.at = now_ms;
                    }
                }
                // Not shown until Claude Code's own report confirms it: a `Stop` hook of the
                // user's own may refuse this stop, and the turn goes on.
                None => {
                    self.stopped = Some(stopped::Stopped {
                        at: now_ms,
                        revision: 0,
                        confirmed: false,
                        seen: false,
                        background,
                    });
                }
            }
        } else {
            self.stopped = None;
        }
        // Only what the app or the terminal API would see differently is a change: a stop with
        // nothing still working to show finished, or the work it waits on unchanged, is not.
        let changed = before != (self.published().into_owned(), self.background_work());
        self.rolled |= changed;
        changed
    }

    /// Whether a Codex Always allow in this session allows `payload`'s request without holding.
    pub fn allowed_by_rule(&self, payload: &Value) -> bool {
        hold::allowed(&self.rules, payload)
    }

    /// Workroom stops answering (`release {all: true}`, the Labs switch turning off): the held
    /// request ends with no decision, and every Codex Always allow goes, so none is allowed
    /// unseen while nothing in Workroom shows it.
    pub fn release_all(&mut self) {
        self.end_hold(None, None);
        self.rules.clear();
    }

    /// How many Codex Always allow rules the session keeps.
    #[cfg(test)]
    pub fn rule_count(&self) -> usize {
        self.rules.len()
    }

    /// Holds `held` (#770). A request already held is released with no decision: the newer one
    /// is the newest evidence of what the program is asking, and the older one's prompt is the
    /// program's own again.
    pub fn hold(&mut self, mut held: hold::Held) {
        self.end_hold(None, None);
        // A nested run doesn't own the pane's prompt, so neither focus nor the outer program's
        // blocked record can answer it. Focus never can, even if the outer conversation later
        // ends. A record can then: once the pane follows the nested conversation, one leaving
        // blocked ends this request with no decision (`commit_at`).
        let outer = self.speaks_for(&held);
        held.saw_blocked = outer && self.records.iter().any(|r| r.state == State::Blocked);
        held.release_on_focus &= outer;
        self.held = Some(held);
        self.dirty = true;
        self.rolled = true;
        self.blocked = true;
    }

    /// Whether the pane's records speak for `held`: it is the conversation the agent data
    /// follows, or either names none. The program that reports program status in the pane is the
    /// outer one, so its blocked record says nothing of a nested run's request, nor its leaving
    /// blocked that the terminal answered it.
    fn speaks_for(&self, held: &hold::Held) -> bool {
        match (&held.session_id, &self.agent) {
            (Some(asked), Some(agent)) if !agent.session_id.is_empty() => {
                *asked == agent.session_id
            }
            _ => true,
        }
    }

    /// The request held now, if any.
    pub fn held(&self) -> Option<&hold::Held> {
        self.held.as_ref()
    }

    /// Ends the held request with `outcome` (none: no decision), if it is the one `id` names (any
    /// with `None`). Whether this ended it: false when none is held, it is another, or it had
    /// already ended (its hook's connection closed), which a later answer is `stale` for.
    pub fn end_hold(&mut self, id: Option<&str>, outcome: hold::Outcome) -> bool {
        if !self
            .held
            .as_ref()
            .is_some_and(|held| id.is_none_or(|id| held.id == id))
        {
            return false;
        }
        let held = self.held.take().expect("a held request");
        self.dirty = true;
        self.rolled = true;
        held.slot.finish(outcome)
    }

    /// Focus can move again before the request reaches us. Never release a later hold, or a
    /// prompt this pane cannot show.
    fn release_for_terminal(&mut self, id: &str) -> Result<(), &'static str> {
        let held = self.held.as_ref().filter(|h| h.id == id).ok_or("stale")?;
        if !held.release_on_focus || !self.speaks_for(held) {
            return Err("unsupported");
        }
        self.end_hold(Some(id), None).then_some(()).ok_or("stale")
    }

    /// The app's answer to the request `id` (the ProgramStatus service's `answer`): the
    /// program's decision handed to the hook, and for a Codex Always allow a rule kept.
    /// `stale` when `id` is no longer held; `unsupported` for an answer it doesn't offer, which
    /// leaves it held.
    pub fn answer(&mut self, id: &str, answer: hold::Answer) -> Result<(), &'static str> {
        let held = self
            .held
            .as_ref()
            .filter(|held| held.id == id)
            .ok_or("stale")?;
        let (decision, rule) = hold::decision(held, answer)?;
        if !self.end_hold(Some(id), Some(decision)) {
            return Err("stale");
        }
        if let Some(rule) = rule {
            hold::keep(&mut self.rules, rule);
        }
        Ok(())
    }

    /// What the session's coding agent last told its hooks, if it has.
    pub fn agent(&self) -> Option<&agent::Agent> {
        self.agent.as_ref()
    }

    /// When the session's rolled-up state last changed, in wall-clock milliseconds; 0 for never.
    pub fn changed_at(&self) -> u64 {
        self.changed_at
    }

    /// Takes the changes since the last commit as one revision, stamping what changed state with
    /// `now_ms`, the wall clock in milliseconds (`util::unix_millis`). `Some(blocked)` when there
    /// is one to publish, `blocked` when a record entered blocked, which skips the throttle.
    pub fn commit_at(&mut self, now_ms: u64) -> Option<bool> {
        // A held request the program asks in the terminal too leaves blocked once the terminal
        // answers it (Claude Code: blocked for the whole hold, working once answered). One held
        // while the program was still working waits for it to block first.
        let any_blocked = self.records.iter().any(|r| r.state == State::Blocked)
            && self.held.as_ref().is_some_and(|held| self.speaks_for(held));
        let answered = match &mut self.held {
            Some(held) if any_blocked => {
                held.saw_blocked = true;
                false
            }
            Some(held) => held.saw_blocked,
            None => false,
        };
        if answered {
            self.end_hold(None, None);
        }
        if !std::mem::take(&mut self.dirty) {
            return None;
        }
        self.revision += 1;
        let pending = |stamp: &mut u64| {
            if *stamp == 0 {
                *stamp = now_ms;
            }
        };
        for record in &mut self.records {
            pending(&mut record.changed_at);
        }
        if let Some(command) = &mut self.command {
            pending(&mut command.changed_at);
        }
        if std::mem::take(&mut self.rolled) {
            self.changed_at = now_ms;
        }
        Some(std::mem::take(&mut self.blocked))
    }

    /// [`Store::commit_at`] at a fixed time, for a test that doesn't look at the stamps.
    #[cfg(test)]
    pub fn commit(&mut self) -> Option<bool> {
        self.commit_at(TEST_NOW_MS)
    }

    /// The `status` event for this store, made at `now_ms` (the daemon's wall clock, in
    /// milliseconds).
    pub fn event(&self, boot: SessionId, session: SessionId, now_ms: u64) -> Vec<u8> {
        let published = self.published();
        let mut records: Vec<WireRecord> = published
            .iter()
            .map(|r| WireRecord {
                id: &r.id,
                state: r.state,
                kind: r.kind,
                progress: r.progress,
                app: self.app_of(r),
                title: &r.title,
                message: &r.message,
                episode: r.episode,
                notify: r.notify,
                changed_at: r.changed_at,
                exit_code: None,
            })
            .collect();
        // Among the records by when it changed, so the app's latest finished or failed mark is
        // the latest whichever reported it. An older app shows it as a program's record.
        if let Some(command) = &self.command {
            let at = published
                .iter()
                .position(|r| r.updated > command.updated)
                .unwrap_or(records.len());
            records.insert(
                at,
                WireRecord {
                    id: COMMAND_ID,
                    state: command.state(),
                    kind: Kind::None,
                    progress: -1,
                    app: "",
                    title: "",
                    message: &command.line,
                    episode: 0,
                    notify: false,
                    changed_at: command.changed_at,
                    exit_code: Some(command.exit_code),
                },
            );
        }
        serde_json::to_vec(&StatusEvent {
            event: "status",
            boot: boot.to_hyphenated(),
            session: session.to_hyphenated(),
            revision: self.revision,
            reporting: self.reporting.is_some(),
            records,
            run: self.run.as_deref(),
            resume: self.resume.as_ref().map(|resume| WireResume {
                argv: &resume.argv,
                cwd: resume.cwd.as_deref(),
                reported_at: resume.reported_at_ms,
            }),
            resume_started: self.resume_started,
            resume_failed: self.resume_failed,
            resume_declined: self.resume_declined,
            changed_at: self.changed_at,
            agent: self.agent.as_ref(),
            held: self.held.as_ref().map(hold::WireHeld::from),
            background_work: self.background_work(),
            now: now_ms,
        })
        .expect("a status event serializes")
    }

    /// The record's own app, or its nearest ancestor's: `a/b` looks at `a`, then the root.
    fn app_of<'a>(&'a self, record: &'a Record) -> &'a str {
        let mut id = record.id.as_str();
        let mut app = record.app.as_str();
        while app.is_empty() && !id.is_empty() {
            id = id.rsplit_once('/').map_or("", |(parent, _)| parent);
            app = self
                .records
                .iter()
                .find(|r| r.id == id)
                .map_or("", |r| r.app.as_str());
        }
        app
    }

    #[cfg(any(test, feature = "terminal-state"))]
    fn end_run(&mut self) {
        if self.reporting.take().is_some() {
            self.dirty = true;
        }
        self.probed = None;
    }

    fn retain(&mut self, keep: impl FnMut(&Record) -> bool) {
        let before = self.records.len();
        self.records.retain(keep);
        if self.records.len() != before {
            self.dirty = true;
            self.rolled = true;
        }
    }

    /// `text` safe to show outside the terminal: invisible formatting characters dropped, controls
    /// and line breaks folded to spaces, at most `MAX_TEXT` bytes on a character boundary.
    #[cfg(any(test, feature = "terminal-state"))]
    fn sanitized(&mut self, text: &str, kind: u8, owner: Group) -> String {
        let (out, cut) = sanitize(text, limits::MAX_TEXT);
        if cut {
            self.log_once(kind, "a title or message over the cap was truncated", owner);
        }
        out
    }

    #[cfg(any(test, feature = "terminal-state"))]
    fn log_once(&mut self, kind: u8, what: &str, owner: Group) {
        if self.logged & kind == 0 {
            self.logged |= kind;
            crate::note!("program status: {what} (process group {owner})");
        }
    }
}

impl Record {
    #[cfg(any(test, feature = "terminal-state"))]
    fn same_apart_from_progress(&self, other: &Record) -> bool {
        self.state == other.state
            && self.kind == other.kind
            && self.app == other.app
            && self.title == other.title
            && self.message == other.message
            && self.episode == other.episode
            && self.notify == other.notify
    }
}

/// An id or app is a key, not text: printable ASCII only (`/` included, for ids).
#[cfg(any(test, feature = "terminal-state"))]
fn printable(text: &str) -> bool {
    text.bytes().all(|b| (0x21..=0x7E).contains(&b))
}

/// `text` safe to show outside the terminal, as a record's title and message are: invisible
/// formatting characters dropped, controls and line breaks folded to spaces, at most `max` bytes
/// on a character boundary. Also whether it was cut.
pub(crate) fn sanitize(text: &str, max: usize) -> (String, bool) {
    sanitize_keeping(text, max, false)
}

/// [`sanitize`], keeping line feeds and tabs: for a held request's `detail` (#770), a script or a
/// patch that folded onto one line would read as something else (`echo ok` then `rm -rf ~` as
/// one command). Every other control character, carriage return included, is still a space, and
/// what the user cannot see still goes.
pub(crate) fn sanitize_lines(text: &str, max: usize) -> (String, bool) {
    sanitize_keeping(text, max, true)
}

fn sanitize_keeping(text: &str, max: usize, lines: bool) -> (String, bool) {
    let mut out = String::with_capacity(text.len().min(max));
    for c in text.chars().filter(|c| !invisible(*c)) {
        let kept = lines && matches!(c, '\n' | '\t');
        let c = if !kept && (c.is_control() || matches!(c, '\u{2028}' | '\u{2029}')) {
            ' '
        } else {
            c
        };
        if out.len() + c.len_utf8() > max {
            return (out, true);
        }
        out.push(c);
    }
    (out, false)
}

/// Unicode's `Cf` (format) characters as of 15.1, which include every direction override, plus the
/// whole tag block: text the user cannot see that can reorder or hide what they can.
fn invisible(c: char) -> bool {
    matches!(c as u32,
        0x00AD | 0x0600..=0x0605 | 0x061C | 0x06DD | 0x070F | 0x0890..=0x0891 | 0x08E2
        | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F
        | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F
        | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0000..=0xE007F)
}

/// Whether any process is left in `group`. A zombie counts until it is reaped (macOS answers EPERM
/// for one, Linux success), which the shell does at once; an unknown group always counts, and so
/// does 1, for which `kill(-1, …)` would mean every process.
pub fn group_alive(group: Group) -> bool {
    if group <= 1 {
        return true;
    }
    // SAFETY: `kill` takes no pointers, and signal 0 only checks that the group exists.
    let rc = unsafe { libc::kill(-group, 0) };
    rc == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

#[derive(Serialize)]
struct StatusEvent<'a> {
    event: &'static str,
    boot: String,
    session: String,
    revision: u64,
    reporting: bool,
    records: Vec<WireRecord<'a>>,
    /// Only on a run session (#522): what its supervisor last wrote. An app that predates it
    /// ignores it.
    #[serde(skip_serializing_if = "Option::is_none")]
    run: Option<&'a str>,
    /// The session's resume record (#824), null for none: always sent, so the app can tell a
    /// record cleared from a daemon that predates them, which sends no `resume` at all. An app
    /// that predates it ignores it.
    resume: Option<WireResume<'a>>,
    /// Only once the program the session was started to resume (#825) has started, its helper's
    /// report accepted, and from then on: the app says "Resumed". An app that predates it ignores
    /// it.
    #[serde(rename = "resumeStarted", skip_serializing_if = "std::ops::Not::not")]
    resume_started: bool,
    /// Only once the program the session was started to resume (#825) could not start, or exited
    /// with an error within 5 s of starting, and from then on: the app says "Couldn't resume". An
    /// app that predates it ignores it.
    #[serde(rename = "resumeFailed", skip_serializing_if = "std::ops::Not::not")]
    resume_failed: bool,
    /// Only once the daemon declined the resume the session was started for (#825), and from then
    /// on: the app says the pane got a new shell, and forgets the record. An app that predates it
    /// ignores it.
    #[serde(rename = "resumeDeclined", skip_serializing_if = "std::ops::Not::not")]
    resume_declined: bool,
    /// When the session's rolled-up state last changed, in wall-clock milliseconds (#762); 0 for
    /// never, or not known. An app that predates it ignores it.
    #[serde(rename = "changedAt")]
    changed_at: u64,
    /// What the session's coding agent last told its hooks (ADR 0084), null for nothing yet:
    /// always sent, as `resume` is. An app that predates it ignores it.
    agent: Option<&'a agent::Agent>,
    /// The coding agent's permission request Workroom holds (#770), null for none: always sent,
    /// as `agent` is. While one is held the session needs the user, whatever its records say. An
    /// app that predates it ignores it.
    held: Option<hold::WireHeld<'a>>,
    /// The background work the coding agent's stopped turn left running ([`stopped`]), which
    /// will wake it; only when there is some. Its `records` show the turn finished meanwhile. An
    /// app that predates it ignores it.
    #[serde(rename = "backgroundWork", skip_serializing_if = "Vec::is_empty")]
    background_work: Vec<stopped::BackgroundWork>,
    /// The daemon's wall clock when the event was made, in milliseconds (#762): what the app
    /// measures `changedAt` and the agent's times against, since the host's clock need not agree
    /// with the Mac's. Always last, so a subscriber's sink can tell two events apart but for it
    /// (`without_now`). An app that predates it ignores it.
    now: u64,
}

/// A `status` event but for its trailing `now`: what two events that say the same thing share.
fn without_now(event: &[u8]) -> &[u8] {
    const NOW: &[u8] = b",\"now\":";
    event
        .windows(NOW.len())
        .rposition(|window| window == NOW)
        .map_or(event, |at| &event[..at])
}

/// A resume record on the wire (#824): the command whole, for the app to save. Only here, on the
/// app's own service: the terminal API lists a record without its arguments.
#[derive(Serialize)]
struct WireResume<'a> {
    argv: &'a [String],
    cwd: Option<&'a str>,
    /// Milliseconds since the Unix epoch.
    #[serde(rename = "reportedAt")]
    reported_at: u64,
}

#[derive(Serialize)]
struct WireRecord<'a> {
    id: &'a str,
    state: State,
    kind: Kind,
    progress: i8,
    app: &'a str,
    title: &'a str,
    message: &'a str,
    episode: u64,
    notify: bool,
    /// When this record's state last changed, in wall-clock milliseconds (#762); 0 for not known.
    #[serde(rename = "changedAt")]
    changed_at: u64,
    /// Only on the command result (#473): what tells the app the shell reported it.
    #[serde(rename = "exitCode", skip_serializing_if = "Option::is_none")]
    exit_code: Option<i32>,
}

#[derive(Serialize)]
struct EndedEvent {
    event: &'static str,
    boot: String,
    session: String,
}

#[derive(Serialize)]
struct SnapshotComplete {
    event: &'static str,
    boot: String,
    sessions: Vec<String>,
}

fn ended_event(boot: SessionId, session: SessionId) -> Vec<u8> {
    serde_json::to_vec(&EndedEvent {
        event: "ended",
        boot: boot.to_hyphenated(),
        session: session.to_hyphenated(),
    })
    .expect("an ended event serializes")
}

fn snapshot_complete(boot: SessionId, sessions: &[SessionId]) -> Vec<u8> {
    serde_json::to_vec(&SnapshotComplete {
        event: "snapshot-complete",
        boot: boot.to_hyphenated(),
        sessions: sessions.iter().map(|s| s.to_hyphenated()).collect(),
    })
    .expect("a snapshot-complete event serializes")
}

/// A fresh v4 uuid naming a session store, so the app can tell a daemon that kept its records
/// (a hand-off) from one that started over. The terminal API's events take one of their own
/// (`events::Hub`).
pub(crate) fn new_boot() -> SessionId {
    let mut bytes = [0u8; 16];
    // Should the system's randomness fail, a zero boot still names one store; the app only
    // compares it with the last one it saw.
    let _ = ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut bytes);
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    SessionId(bytes)
}

/// The publisher one session store shares between its readers and its subscribed connections.
/// Readers only mark a session dirty and wake each subscriber's sink, so a peer that stops reading
/// never stalls a pty.
pub struct Hub {
    boot: Mutex<SessionId>,
    subscribers: Mutex<Vec<Arc<Subscriber>>>,
    /// Probe replies the pty could not take whole, for `workroomd program-status`.
    dropped_replies: AtomicU64,
}

impl Default for Hub {
    fn default() -> Self {
        Hub {
            boot: Mutex::new(new_boot()),
            subscribers: Mutex::new(Vec::new()),
            dropped_replies: AtomicU64::new(0),
        }
    }
}

impl Hub {
    pub fn boot(&self) -> SessionId {
        *lock_or_recover(&self.boot)
    }

    /// The boot a hand-off carried, set before anything is served.
    pub fn set_boot(&self, boot: SessionId) {
        *lock_or_recover(&self.boot) = boot;
    }

    pub fn reply_dropped(&self) {
        self.dropped_replies.fetch_add(1, Ordering::Relaxed);
    }

    /// The session's latest status event, for every subscriber's sink to send when its throttle
    /// allows; `blocked` sends it at once.
    pub fn publish(&self, session: SessionId, event: Vec<u8>, blocked: bool) {
        for subscriber in self.subscribers() {
            let mut queue = subscriber.lock();
            let pending = queue
                .dirty
                .entry(session)
                .or_insert_with(|| (Vec::new(), false));
            pending.0.clone_from(&event);
            pending.1 |= blocked;
            drop(queue);
            subscriber.wake.notify_one();
        }
    }

    /// The session has ended: after its pending status, every subscriber is told.
    pub fn ended(&self, session: SessionId) {
        let event = ended_event(self.boot(), session);
        for subscriber in self.subscribers() {
            subscriber
                .lock()
                .ordered
                .push_back(Item::Ended(session, event.clone()));
            subscriber.wake.notify_one();
        }
    }

    /// A copy of the list, so no subscriber's lock is taken under the list's: `subscribe` holds a
    /// subscriber's lock while it registers.
    fn subscribers(&self) -> Vec<Arc<Subscriber>> {
        lock_or_recover(&self.subscribers).clone()
    }

    fn unregister(&self, subscriber: &Arc<Subscriber>) {
        lock_or_recover(&self.subscribers).retain(|s| !Arc::ptr_eq(s, subscriber));
    }

    /// Whether an app subscribed with `answers` (#770): one that shows held requests and can
    /// answer them, in any session on this daemon.
    pub fn answerers(&self) -> bool {
        lock_or_recover(&self.subscribers)
            .iter()
            .any(|subscriber| subscriber.answers)
    }
}

/// One subscribed connection's queue, drained by its sink thread.
#[derive(Default)]
struct Subscriber {
    queue: Mutex<Queue>,
    wake: Condvar,
    /// It subscribed with `answers`: it answers held requests (#770).
    answers: bool,
}

impl Subscriber {
    #[track_caller]
    fn lock(&self) -> std::sync::MutexGuard<'_, Queue> {
        lock_or_recover(&self.queue)
    }

    fn close(&self) {
        self.lock().closed = true;
        self.wake.notify_one();
    }
}

#[derive(Default)]
struct Queue {
    /// In order, ahead of any live status: the snapshot, its end, and each session's end.
    ordered: VecDeque<Item>,
    /// The latest unsent status event per session, and whether a record entered blocked in it.
    dirty: HashMap<SessionId, (Vec<u8>, bool)>,
    closed: bool,
}

enum Item {
    Status(SessionId, Vec<u8>),
    Ended(SessionId, Vec<u8>),
    Complete(Vec<u8>),
}

/// Throttle, not debounce: the first change after quiet goes at once, later ones at most every
/// `PUBLISH_THROTTLE`, and one entering blocked at once.
#[derive(Default)]
struct Throttle {
    last: Option<Instant>,
}

impl Throttle {
    /// How long a pending change waits before it may go.
    fn wait(&self, now: Instant, blocked: bool) -> Option<Duration> {
        if blocked {
            return None;
        }
        let due = self.last? + limits::PUBLISH_THROTTLE;
        (due > now).then(|| due - now)
    }
}

/// Writes events to one connection, remembering what each session was last sent.
struct Sink {
    writer: SharedWriter,
    closer: Closer,
    sent: HashMap<SessionId, Vec<u8>>,
}

impl Sink {
    /// One event, one final envelope on stream 0 (`[1] + json`, as every reply chunk is). A failed
    /// write closes the connection, so the app reconnects and resubscribes rather than showing
    /// records that never update (`watch.rs`).
    fn send(&self, event: &[u8]) -> bool {
        let mut payload = Vec::with_capacity(event.len() + 1);
        payload.push(1);
        payload.extend_from_slice(event);
        debug_assert!(payload.len() <= MAX_ENVELOPE_PAYLOAD);
        let written = rpc::write(
            &self.writer,
            &Envelope::new(Service::ProgramStatus, 0, payload).encode(),
        );
        if !written {
            (self.closer)();
        }
        written
    }

    /// A status event, unless it says just what the one this session was last sent said: the
    /// same bytes but for when it was made (`now`).
    fn status(&mut self, session: SessionId, event: Vec<u8>) -> bool {
        if self
            .sent
            .get(&session)
            .is_some_and(|sent| without_now(sent) == without_now(&event))
        {
            return true;
        }
        let written = self.send(&event);
        self.sent.insert(session, event);
        written
    }
}

/// The sink thread for one subscription. Ends when the connection drops it or a write fails.
fn run(subscriber: &Subscriber, mut sink: Sink) {
    let mut throttle = Throttle::default();
    let mut queue = subscriber.lock();
    loop {
        if queue.closed {
            return;
        }
        if let Some(item) = queue.ordered.pop_front() {
            let pending = match &item {
                Item::Ended(session, _) => queue.dirty.remove(session),
                _ => None,
            };
            drop(queue);
            let written = match item {
                Item::Status(session, event) => sink.status(session, event),
                Item::Complete(event) => sink.send(&event),
                Item::Ended(session, event) => {
                    let flushed = pending.is_none_or(|(status, _)| sink.status(session, status));
                    sink.sent.remove(&session);
                    flushed && sink.send(&event)
                }
            };
            if !written {
                crate::note!("program status: a subscriber stopped reading; closing it");
                return;
            }
            queue = subscriber.lock();
            continue;
        }
        if queue.dirty.is_empty() {
            queue = recover(subscriber.wake.wait(queue));
            continue;
        }
        let blocked = queue.dirty.values().any(|(_, blocked)| *blocked);
        let now = Instant::now();
        if let Some(wait) = throttle.wait(now, blocked) {
            queue = recover(subscriber.wake.wait_timeout(queue, wait)).0;
            continue;
        }
        let batch = std::mem::take(&mut queue.dirty);
        drop(queue);
        throttle.last = Some(now);
        for (session, (event, _)) in batch {
            if !sink.status(session, event) {
                crate::note!("program status: a subscriber stopped reading; closing it");
                return;
            }
        }
        queue = subscriber.lock();
    }
}

/// One connection's side of the service, dropped with it: dropping ends its subscription.
pub struct Connection {
    hub: Arc<Hub>,
    writer: SharedWriter,
    closer: Closer,
    subscriber: Option<Arc<Subscriber>>,
}

impl Connection {
    pub fn new(hub: Arc<Hub>, writer: SharedWriter, closer: Closer) -> Self {
        Connection {
            hub,
            writer,
            closer,
            subscriber: None,
        }
    }

    /// Registers before reading the snapshot, under the new subscriber's own lock: a change that
    /// lands meanwhile waits for the lock, then queues behind `snapshot-complete`. The reply is
    /// written after the lock is released, since a reader publishing a change waits on it and a
    /// peer slow to drain must never stall a pty; only the sink writes events, and it starts after
    /// the reply, so nothing overtakes it.
    ///
    /// `answers` says the app answers held requests (#770), which a hold then waits for.
    fn subscribe(&mut self, sessions: &SessionStore, answers: bool, reply: impl FnOnce(Value)) {
        // The one it replaces goes once this one is registered, so a hold never sees a moment
        // with no app to answer it.
        let previous = self.subscriber.take();
        let subscriber = Arc::new(Subscriber {
            answers,
            ..Subscriber::default()
        });
        let mut queue = subscriber.lock();
        lock_or_recover(&self.hub.subscribers).push(Arc::clone(&subscriber));
        if let Some(previous) = previous {
            self.hub.unregister(&previous);
            previous.close();
        }
        let boot = self.hub.boot();
        let snapshot = sessions.program_status_events();
        let ids: Vec<SessionId> = snapshot.iter().map(|(id, _)| *id).collect();
        for (id, event) in snapshot {
            queue.ordered.push_back(Item::Status(id, event));
        }
        queue
            .ordered
            .push_back(Item::Complete(snapshot_complete(boot, &ids)));
        drop(queue);
        // `droppedReplies` is for `workroomd program-status`; the app ignores it.
        reply(json!({
            "available": true,
            "droppedReplies": self.hub.dropped_replies.load(Ordering::Relaxed),
        }));
        let sink = Sink {
            writer: Arc::clone(&self.writer),
            closer: Arc::clone(&self.closer),
            sent: HashMap::new(),
        };
        let running = Arc::clone(&subscriber);
        if std::thread::Builder::new()
            .spawn(move || run(&running, sink))
            .is_err()
        {
            self.hub.unregister(&subscriber);
            crate::note!("program status: no thread for a subscriber; closing it");
            (self.closer)();
            return;
        }
        crate::note!("program status: subscribed, {} sessions", ids.len());
        self.subscriber = Some(subscriber);
    }

    fn unsubscribe(&mut self) {
        if let Some(subscriber) = self.subscriber.take() {
            self.hub.unregister(&subscriber);
            subscriber.close();
            crate::note!(
                "program status: unsubscribed, {} subscribers left",
                self.hub.subscribers().len()
            );
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.unsubscribe();
    }
}

pub fn dispatch(envelope: &Envelope, sessions: &SessionStore, connection: &mut Connection) {
    // Stream 0 belongs to the daemon's events, never to a request.
    if envelope.stream == 0 {
        return;
    }
    let writer = Arc::clone(&connection.writer);
    let stream = envelope.stream;
    let reply = |result: Result<Value, &str>| {
        crate::daemon::rpc::send(
            &writer,
            Service::ProgramStatus,
            stream,
            json!(Reply::new(SERVICE_VERSION, result)),
        );
    };
    let Ok(request) = serde_json::from_slice::<Value>(&envelope.payload) else {
        return reply(Err("unsupported"));
    };
    match request.get("method").and_then(Value::as_str) {
        Some("subscribe") if !cfg!(feature = "terminal-state") => reply(Ok(json!({
            "available": false,
            "reason": "workroomd was built without terminal-state; build with --features terminal-state",
        }))),
        Some("subscribe") => match request.get("answers") {
            None | Some(Value::Bool(_)) => {
                let answers = request.get("answers") == Some(&Value::Bool(true));
                connection.subscribe(sessions, answers, |result| reply(Ok(result)));
            }
            Some(_) => reply(Err("unsupported")),
        },
        Some("unsubscribe") => {
            connection.unsubscribe();
            reply(Ok(json!({"ok": true})));
        }
        Some(method @ ("seen" | "clear")) => reply(update(method, &request, sessions)),
        Some(method @ ("answer" | "releaseForTerminal")) => {
            reply(handle_hold(method, &request, sessions))
        }
        Some("release") => reply(release(&request, sessions)),
        Some("transcripts") => {
            let Some(parsed) = transcripts::Request::parse(&request) else {
                return reply(Err("unsupported"));
            };
            // A first scan of a long history reads for a while: on the scanner's thread, one
            // scan at a time, so this connection's other requests and events don't wait on it
            // and a hung mount holds one thread, however many ask.
            let writer = Arc::clone(&connection.writer);
            let sessions = sessions.clone();
            transcripts::SCANNER.ask(
                parsed,
                Box::new(move |result| {
                    // Every reply (a scan's, a deadline's) says which rows run now, never cached,
                    // worked out off this thread and waited for briefly.
                    let result = result.map(|mut reply| {
                        let reports = sessions.clone();
                        transcripts::running::annotate(
                            &mut reply,
                            move |pid| {
                                sessions
                                    .session_of_process(i32::try_from(pid).ok()?)
                                    .map(SessionId::to_hyphenated)
                            },
                            move |pid| {
                                reports.with_reported_argv(pid, transcripts::running::reported)
                            },
                        );
                        reply
                    });
                    crate::daemon::rpc::send(
                        &writer,
                        Service::ProgramStatus,
                        stream,
                        json!(Reply::<Value, &str>::new(SERVICE_VERSION, result)),
                    );
                }),
            );
        }
        _ => reply(Err("unsupported")),
    }
}

/// The `session` a request names.
fn session_of(request: &Value) -> Result<SessionId, &'static str> {
    request
        .get("session")
        .and_then(Value::as_str)
        .and_then(|text| wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(text)))
        .ok_or("unsupported")
}

/// `answer` and `releaseForTerminal` both name a specific request. An older daemon refuses
/// the new method rather than ignoring an extra id on the unscoped `release`.
fn handle_hold(
    method: &str,
    request: &Value,
    sessions: &SessionStore,
) -> Result<Value, &'static str> {
    let session = session_of(request)?;
    let held = request
        .get("held")
        .and_then(Value::as_str)
        .ok_or("unsupported")?;
    let decision = match method {
        "releaseForTerminal" => None,
        _ => Some(
            request
                .get("decision")
                .and_then(hold::Answer::parse)
                .ok_or("unsupported")?,
        ),
    };
    let mut answered = Err("stale");
    if !sessions.update_program_status(session, |store| {
        answered = match decision {
            Some(decision) => store.answer(held, decision),
            None => store.release_for_terminal(held),
        };
    }) {
        return Err("unknown_session");
    }
    answered.map(|()| json!({"ok": true}))
}

/// `release {session}` (#770): the session's held request, if any, ends with no decision, so its
/// program's own prompt asks. `release {all: true}` (the Labs switch turning off, no `session`)
/// does so for every session on the daemon and drops every session's Codex Always allow rules.
fn release(request: &Value, sessions: &SessionStore) -> Result<Value, &'static str> {
    if request.get("all").and_then(Value::as_bool) == Some(true) {
        sessions.update_every_program_status(Store::release_all);
        return Ok(json!({"ok": true}));
    }
    let session = session_of(request)?;
    if !sessions.update_program_status(session, |store| {
        store.end_hold(None, None);
    }) {
        return Err("unknown_session");
    }
    Ok(json!({"ok": true}))
}

/// `seen` or `clear` against one session's store.
fn update(method: &str, request: &Value, sessions: &SessionStore) -> Result<Value, &'static str> {
    let session = request
        .get("session")
        .and_then(Value::as_str)
        .and_then(|text| wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(text)))
        .ok_or("unsupported")?;
    // `None` for `clear`; for `seen`, the revision shown and the states it covers.
    let seen = if method == "clear" {
        None
    } else {
        let revision = request
            .get("revision")
            .and_then(Value::as_u64)
            .ok_or("unsupported")?;
        let states = match request.get("states") {
            None => vec![State::Done, State::Error],
            Some(states) => {
                serde_json::from_value::<Vec<State>>(states.clone()).map_err(|_| "unsupported")?
            }
        };
        Some((revision, states))
    };
    let known = sessions.update_program_status(session, |store| match &seen {
        None => store.clear_all(),
        Some((revision, states)) => store.seen(*revision, states),
    });
    if known {
        Ok(json!({"ok": true}))
    } else {
        Err("unknown_session")
    }
}

#[cfg(test)]
mod tests;
