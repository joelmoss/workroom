//! The [`Store`]'s rules under generated event orders (WORK-521). Each case is a random run of
//! what the daemon does to one session's store: terminal reads, hook reports, held requests, the
//! app's `seen` and Clear Status, hand-offs. After every step the store is committed, as
//! production does, and checked against [`World`], which keeps the little each rule needs to know
//! (who probed, which turn stopped, which conversation is followed) apart from the store's own
//! fields.
//!
//! The seed is fixed, so a run tests the same orders every time and can't fail an unrelated
//! change. To look for new ones, give another seed and more cases:
//!
//! ```sh
//! PROPTEST_RNG_SEED=$RANDOM PROPTEST_CASES=100000 cargo test -p workroom --lib properties
//! ```
//!
//! A failure prints a shortened sequence. Write that up as a named test beside the others; no
//! regression file is kept, since one in the crate would change the daemon build
//! (`build/daemon_build.rs`).

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};

use proptest::prelude::*;
use proptest::sample::select;
use proptest::test_runner::{Config, RngSeed, TestCaseError, TestCaseResult, TestRunner};

use super::super::*;

/// The cases a run tests unless `PROPTEST_CASES` says: under 2 s in a debug build, and enough to
/// reach every one of `SITUATIONS`.
const CASES: u32 = 150;

/// The first is the shell's own group, whose unprobed requests never alert.
const GROUPS: [Group; 3] = [10, 20, 30];
const SHELL: Group = GROUPS[0];
/// Each conversation's own process, in `CONVERSATIONS`' order.
const PROCESSES: [Pid; 2] = [100, 200];
const CONVERSATIONS: [&str; 2] = ["first", "second"];
const IDS: [&str; 4] = ["", "a", "a/b", "ab"];
const TOOLS: [&str; 3] = ["Bash", "AskUserQuestion", "McpEvents"];

/// What a read of the terminal carries.
#[derive(Debug, Clone)]
enum Seq {
    Report {
        id: &'static str,
        state: State,
        message: &'static str,
        progress: i8,
    },
    /// As many records with ids of their own, to reach the cap.
    Flood(usize),
    Clear(&'static str),
    Prompt,
    /// RIS, which libghostty sends as a CLEAR of everything, then the reset.
    Reset,
    Probe,
    Command {
        exit_code: i32,
        ran: Duration,
    },
}

/// A coding agent's hook event.
#[derive(Debug, Clone)]
enum Hook {
    SessionStart,
    SessionEnd,
    Prompt,
    Tool,
    SubagentTool,
    ToolRan(&'static str),
    ToolFailed(&'static str),
    /// Naming this background work.
    Stop(Vec<&'static str>),
    SubagentStop,
    Permission,
}

/// Which process sent a hook report.
#[derive(Debug, Clone, Copy)]
enum From {
    Own,
    /// The other conversation's: one program moving between the two (`/clear`).
    Other,
    Unknown,
}

#[derive(Debug, Clone)]
enum Step {
    Read {
        owner: Group,
        /// Its sender had exited by the time the daemon read what it wrote.
        gone: bool,
        events: Vec<Seq>,
    },
    /// The screens' tick, with this group in the foreground.
    Tick(Group),
    GroupDies(Group),
    ProcessDies(Pid),
    ProgramExits,
    Seen {
        behind: u64,
        states: Vec<State>,
    },
    ClearStatus,
    Hook {
        hook: Hook,
        conversation: usize,
        from: From,
    },
    Hold {
        conversation: usize,
        tool: &'static str,
    },
    /// To the request held now, or to an earlier one.
    Answer {
        stale: bool,
        answer: hold::Answer,
    },
    /// Focus gives the prompt back to the terminal.
    Focus {
        stale: bool,
    },
    /// The hook's connection closed: its slot ends before the store hears of it, which is with
    /// the `Deadline` step (`api::hold`'s `Holds` and `end`).
    HookCloses,
    /// The thread answering the hook takes its request from the store: its deadline came, or it
    /// saw the slot end.
    Deadline {
        stale: bool,
    },
    ReleaseAll,
    HandOff,
}

/// Every situation the generated orders must reach, so that a rule can't pass for never having
/// been tried.
const SITUATIONS: &[&str] = &[
    // 1. Probe and report.
    "a probe in the report's own read",
    "a probe read before the report",
    "a probe from another group",
    "a probe a prompt or reset ended",
    // 2. Requests.
    "blocked again after leaving blocked",
    "a request repeated",
    "a request the tick met too early",
    "a request promoted",
    "a request whose sender could not alert",
    // 3. Endings.
    "a prompt dropped a live record",
    "a prompt kept a finish",
    "an exit dropped a live record",
    "an exit kept a finish",
    "a dead owner lost a record",
    "a sender gone before its report was read",
    "a reset with records",
    "a clear took a subtree and left its neighbour",
    "the cap evicted a record",
    // 4. Seen.
    "seen took a finish",
    "seen came before a newer finish",
    "seen took a command result",
    "seen came before a newer command result",
    // 5. Stopped turns.
    "a stop confirmed",
    "a stop refused",
    "a subagent's tool in a stopped turn",
    "a stopped turn begun again",
    "background work ended before the stop was confirmed",
    "background work ended in a stopped turn",
    "a stopped turn seen",
    // 6. Held requests.
    "a request answered",
    "an answer after its hook closed",
    "a stale answer",
    "an answer not offered",
    "a held request replaced",
    "a held tool ran",
    "a held request released",
    "a held request answered in the terminal",
    // 7. Nested runs.
    "a nested report ignored",
    "a conversation taken up after the last ended",
    "a conversation taken up after the last's process died",
    "a conversation taken up after a prompt or exit",
    "a program moved to another conversation",
    "a nested request held",
    // 8. Hand-off.
    "a hand-off compared",
    "a change after a hand-off compared",
    "a hand-off in a stopped turn",
    "a hand-off with a request held",
    "a hand-off with an unprobed request",
];

fn state() -> impl Strategy<Value = State> {
    select(vec![
        State::Working,
        State::Blocked,
        State::Done,
        State::Error,
        State::Idle,
    ])
}

fn seq() -> impl Strategy<Value = Seq> {
    prop_oneof![
        12 => (select(&IDS[..]), state(), select(vec!["", "one"]), select(vec![-1i8, 40]))
            .prop_map(|(id, state, message, progress)| Seq::Report { id, state, message, progress }),
        3 => Just(Seq::Probe),
        2 => select(&IDS[..]).prop_map(Seq::Clear),
        2 => Just(Seq::Prompt),
        1 => Just(Seq::Reset),
        2 => (select(vec![0, 1, INTERRUPTED]), select(vec![Duration::ZERO, limits::LONG_COMMAND]))
            .prop_map(|(exit_code, ran)| Seq::Command { exit_code, ran }),
    ]
}

fn hook() -> impl Strategy<Value = Hook> {
    let tool = || select(&TOOLS[..]);
    prop_oneof![
        2 => Just(Hook::SessionStart),
        1 => Just(Hook::SessionEnd),
        2 => Just(Hook::Prompt),
        1 => Just(Hook::Tool),
        2 => Just(Hook::SubagentTool),
        2 => tool().prop_map(Hook::ToolRan),
        1 => tool().prop_map(Hook::ToolFailed),
        6 => prop::sample::subsequence(&IDS[1..], 0..=3).prop_map(Hook::Stop),
        1 => Just(Hook::SubagentStop),
        1 => Just(Hook::Permission),
    ]
}

fn step() -> impl Strategy<Value = Step> {
    let group = || select(&GROUPS[..]);
    let conversation = || prop_oneof![3 => Just(0usize), 1 => Just(1usize)];
    let stale = || prop::bool::weighted(0.25);
    let answer = prop_oneof![
        3 => Just(hold::Answer::Allow),
        1 => Just(hold::Answer::Always),
        1 => Just(hold::Answer::Deny),
        1 => select(vec![0usize, 9]).prop_map(hold::Answer::Option),
    ];
    let states = select(vec![
        vec![State::Done, State::Error],
        vec![State::Done],
        vec![State::Error],
        // The app never asks for these; the store refuses them all the same.
        vec![State::Working, State::Blocked, State::Idle, State::Done],
    ]);
    let from = prop_oneof![6 => Just(From::Own), 1 => Just(From::Other), 1 => Just(From::Unknown)];
    prop_oneof![
        24 => (group(), prop::bool::weighted(0.1), prop::collection::vec(seq(), 0..5))
            .prop_map(|(owner, gone, events)| Step::Read { owner, gone, events }),
        1 => (group(), 60usize..70).prop_map(|(owner, count)| Step::Read {
            owner,
            gone: false,
            events: vec![Seq::Flood(count)],
        }),
        6 => group().prop_map(Step::Tick),
        2 => group().prop_map(Step::GroupDies),
        1 => select(&PROCESSES[..]).prop_map(Step::ProcessDies),
        1 => Just(Step::ProgramExits),
        5 => (0u64..4, states).prop_map(|(behind, states)| Step::Seen { behind, states }),
        1 => Just(Step::ClearStatus),
        16 => (hook(), conversation(), from)
            .prop_map(|(hook, conversation, from)| Step::Hook { hook, conversation, from }),
        6 => (conversation(), select(&TOOLS[..]))
            .prop_map(|(conversation, tool)| Step::Hold { conversation, tool }),
        4 => (stale(), answer).prop_map(|(stale, answer)| Step::Answer { stale, answer }),
        1 => stale().prop_map(|stale| Step::Focus { stale }),
        2 => Just(Step::HookCloses),
        1 => stale().prop_map(|stale| Step::Deadline { stale }),
        1 => Just(Step::ReleaseAll),
        3 => Just(Step::HandOff),
    ]
}

/// Each step, and how long after the last it came, in milliseconds.
fn steps() -> impl Strategy<Value = Vec<(u64, Step)>> {
    let wait = prop_oneof![4 => Just(1u64), 2 => Just(400u64), 1 => Just(1_000u64)];
    prop::collection::vec((wait, step()), 1..60)
}

/// A record as the rules need it, kept by id while it exists.
#[derive(Debug, Clone)]
struct Kept {
    state: State,
    owner: Group,
    episode: u64,
    /// When its state last changed.
    stamp: u64,
    /// For a request: whether it may alert, and when its grace started.
    alerts: bool,
    since: Option<u64>,
    message: String,
    /// The revision of the last report that said something new. Later than what [`World::shown`]
    /// has when a read changed the record and changed it back.
    changed: u64,
}

/// The background work a `Stop` named.
#[derive(Debug, Clone, PartialEq)]
struct Work {
    /// When the turn stopped.
    at: u64,
    /// Each id, and whether a record of its own has been seen.
    named: Vec<(&'static str, bool)>,
}

impl Work {
    fn names(&self, id: &str) -> bool {
        self.named.iter().any(|(named, _)| *named == id)
    }
}

/// The followed coding agent's turn.
#[derive(Debug, Clone, PartialEq)]
enum Turn {
    Running,
    /// Its `Stop` named this work, and nothing has confirmed it.
    Stopping(Work),
    /// Confirmed, in this revision once it is committed.
    Stopped {
        work: Work,
        revision: Option<u64>,
        seen: bool,
    },
}

/// The conversation the pane follows.
#[derive(Debug, Clone)]
struct Followed {
    conversation: usize,
    process: Pid,
    ended: bool,
    released: bool,
}

struct Request {
    id: String,
    slot: Arc<hold::Slot>,
    conversation: usize,
    tool: &'static str,
    /// It was the followed conversation's when it was held, or none was followed.
    own: bool,
    /// Since it was held, the pane has followed another conversation than its own, or taken up
    /// its own where it had been a nested run's. The pane's records may then end it or not.
    ///
    /// For the nested run's (`Store::hold`): once the outer has gone and the nested one is taken
    /// up, a blocked record leaving ends it. Left so (WORK-521): it takes a nested run that
    /// outlives its parent with a request held, and costs that one request its answer from the
    /// app. The program then asks in the terminal, or refuses it where it can't (`codex exec`).
    ///
    /// For the followed conversation's own: once the pane follows another, its blocked record no
    /// longer speaks for the request, which ends as if answered. Left so too: it takes a nested
    /// run first reporting during the wait while the daemon's word on who owns the pane is out of
    /// date (^Z then `fg`, or a crash and resume), and the terminal's prompt still works.
    moved: bool,
    /// Its hook's connection closed, which ended it with no decision though the store holds it.
    closed: bool,
    /// The program asked in the terminal too, since it was held.
    saw_blocked: bool,
    /// How it ended, once the store has let it go.
    ended: Option<hold::Outcome>,
}

/// One session as the test knows it, beside the store under test.
struct World<'a> {
    store: Store,
    /// The store a hand-off left behind, given the same steps as the one restored from it.
    twin: Option<Store>,
    reached: &'a RefCell<BTreeSet<&'static str>>,
    start: Instant,
    now: u64,
    dead_groups: BTreeSet<Group>,
    dead_processes: BTreeSet<Pid>,
    records: BTreeMap<String, Kept>,
    /// The highest episode handed out.
    episode: u64,
    probed: Option<Group>,
    turn: Turn,
    followed: Option<Followed>,
    requests: Vec<Request>,
    /// Which of `requests` is held now.
    held: Option<usize>,
    /// The last event published, as [`visible`] leaves it.
    published: Value,
    /// Each record published, and the revision that last changed how it is.
    shown: BTreeMap<String, (Value, u64)>,
}

fn session() -> SessionId {
    SessionId::from_slice(&[7; 16]).unwrap()
}

fn wire(store: &Store) -> String {
    String::from_utf8(store.event(session(), session(), TEST_NOW_MS)).unwrap()
}

/// `store`'s event, less what may change without being published: the clock, a record's progress
/// and place, and when the coding agent last reported.
fn visible(store: &Store) -> Value {
    let mut event: Value = serde_json::from_str(&wire(store)).unwrap();
    event.as_object_mut().unwrap().remove("now");
    if let Some(agent) = event["agent"].as_object_mut() {
        agent.remove("reportedAt");
    }
    let records = event["records"].as_array_mut().unwrap();
    for record in records.iter_mut() {
        record.as_object_mut().unwrap().remove("progress");
    }
    records.sort_by_key(|record| record["id"].as_str().unwrap().to_string());
    event
}

fn events(seqs: &[Seq]) -> Vec<Event> {
    let report = |id: String, state, message: &str, progress| {
        Event::Report(Report {
            app: if id.is_empty() { "claude-code" } else { "" }.into(),
            id,
            state,
            kind: Kind::None,
            progress,
            title: String::new(),
            message: message.into(),
        })
    };
    let mut events = Vec::new();
    for seq in seqs {
        match seq {
            Seq::Report {
                id,
                state,
                message,
                progress,
            } => events.push(report((*id).into(), *state, message, *progress)),
            Seq::Flood(count) => events
                .extend((0..*count).map(|n| report(format!("flood-{n}"), State::Working, "", -1))),
            Seq::Clear(id) => events.push(Event::Clear((*id).into())),
            Seq::Prompt => events.push(Event::Prompt),
            Seq::Reset => events.extend([Event::Clear(String::new()), Event::Reset]),
            Seq::Probe => events.push(Event::Probed),
            Seq::Command { exit_code, ran } => events.push(Event::Command {
                exit_code: Some(*exit_code),
                ran: *ran,
                line: "make".into(),
            }),
        }
    }
    events
}

fn tool_input(tool: &str) -> Value {
    match tool {
        "AskUserQuestion" => json!({"questions": [
            {"question": "Which?", "options": [{"label": "red"}, {"label": "blue"}]}
        ]}),
        _ => json!({"command": "make"}),
    }
}

/// A hook's event name and input.
fn hook_input(hook: &Hook, conversation: usize) -> (&'static str, Value) {
    let mut input = json!({"session_id": CONVERSATIONS[conversation]});
    let event = match hook {
        Hook::SessionStart => "SessionStart",
        Hook::SessionEnd => "SessionEnd",
        Hook::Prompt => {
            input["prompt"] = json!("go");
            "UserPromptSubmit"
        }
        Hook::Tool | Hook::SubagentTool | Hook::Permission => {
            input["tool_name"] = json!("Bash");
            input["tool_input"] = tool_input("Bash");
            if matches!(hook, Hook::SubagentTool) {
                input["agent_id"] = json!("a");
            }
            if matches!(hook, Hook::Permission) {
                "PermissionRequest"
            } else {
                "PreToolUse"
            }
        }
        Hook::ToolRan(tool) | Hook::ToolFailed(tool) => {
            input["tool_name"] = json!(tool);
            input["tool_input"] = tool_input(tool);
            if matches!(hook, Hook::ToolRan(_)) {
                "PostToolUse"
            } else {
                "PostToolUseFailure"
            }
        }
        Hook::Stop(work) => {
            let tasks: Vec<Value> = work
                .iter()
                .map(|id| json!({"id": id, "type": "shell", "status": "running"}))
                .collect();
            input["background_tasks"] = json!(tasks);
            "Stop"
        }
        Hook::SubagentStop => {
            input["agent_id"] = json!("a");
            "SubagentStop"
        }
    };
    (event, input)
}

fn is_finish(state: State) -> bool {
    matches!(state, State::Done | State::Error)
}

impl<'a> World<'a> {
    fn new(reached: &'a RefCell<BTreeSet<&'static str>>) -> World<'a> {
        let store = Store::default();
        World {
            published: visible(&store),
            store,
            twin: None,
            reached,
            start: Instant::now(),
            now: 1,
            dead_groups: BTreeSet::new(),
            dead_processes: BTreeSet::new(),
            records: BTreeMap::new(),
            episode: 0,
            probed: None,
            turn: Turn::Running,
            followed: None,
            requests: Vec::new(),
            held: None,
            shown: BTreeMap::new(),
        }
    }

    fn reach(&self, situation: &'static str) {
        debug_assert!(SITUATIONS.contains(&situation), "{situation} is not listed");
        self.reached.borrow_mut().insert(situation);
    }

    fn reach_if(&self, reached: bool, situation: &'static str) {
        if reached {
            self.reach(situation);
        }
    }

    fn instant(&self) -> Instant {
        self.start + Duration::from_millis(self.now)
    }

    /// Whether `conversation` is the one the pane follows, or it follows none.
    fn speaks(&self, conversation: usize) -> bool {
        self.followed
            .as_ref()
            .is_none_or(|followed| followed.conversation == conversation)
    }

    fn process(&self, conversation: usize, from: From) -> Pid {
        match from {
            From::Own => PROCESSES[conversation],
            From::Other => PROCESSES[1 - conversation],
            From::Unknown => 0,
        }
    }

    /// The id a step names: the request held now, or one that no longer is.
    fn request_id(&self, stale: bool) -> String {
        let at = if stale {
            (0..self.requests.len()).rfind(|at| Some(*at) != self.held)
        } else {
            self.held
        };
        at.map_or_else(|| "none".into(), |at| self.requests[at].id.clone())
    }

    /// Does `step` to `store`, as the daemon would, without committing it.
    fn drive(&self, store: &mut Store, step: &Step) -> Result<(), &'static str> {
        let alive = |group: Group| !self.dead_groups.contains(&group);
        match step {
            Step::Read {
                owner,
                events: seqs,
                ..
            } => {
                store.apply_read(events(seqs), *owner, self.instant());
                if store.has_live() {
                    store.drop_dead_owners(alive);
                }
            }
            Step::Tick(foreground) => store.promote_unprobed(self.instant(), |group| {
                alive(group) && group == *foreground && group != SHELL
            }),
            Step::GroupDies(_) | Step::ProcessDies(_) | Step::HandOff => {}
            Step::ProgramExits => store.drop_on_exit(),
            Step::Seen { behind, states } => {
                store.seen(store.revision.saturating_sub(*behind), states);
            }
            Step::ClearStatus => store.clear_all(),
            Step::Hook {
                hook,
                conversation,
                from,
            } => {
                let (event, input) = hook_input(hook, *conversation);
                store.hook_from(
                    agent::Program::Claude,
                    event,
                    &input,
                    self.now,
                    self.process(*conversation, *from),
                    |pid| !self.dead_processes.contains(&pid),
                );
            }
            Step::Hold { conversation, tool } => {
                let input = json!({
                    "session_id": CONVERSATIONS[*conversation],
                    "tool_name": tool,
                    "tool_input": tool_input(tool),
                });
                let id = format!("request-{}", self.requests.len());
                let held =
                    hold::request(agent::Program::Claude, &input, id, self.now, self.now + 1);
                store.hold(held.expect("a request that names its tool"));
            }
            Step::Answer { stale, answer } => {
                return store.answer(&self.request_id(*stale), *answer);
            }
            Step::Focus { stale } => {
                return store.release_for_terminal(&self.request_id(*stale));
            }
            Step::HookCloses => {
                if let Some(held) = store.held() {
                    held.slot.finish(None);
                }
            }
            Step::Deadline { stale } => {
                let ended = store.end_hold(Some(&self.request_id(*stale)), None);
                return ended.then_some(()).ok_or("stale");
            }
            Step::ReleaseAll => store.release_all(),
        }
        Ok(())
    }

    fn step(&mut self, wait: u64, step: &Step) -> TestCaseResult {
        self.now += wait;
        match step {
            // A process that sends something is there, unless it went before it was read.
            Step::Read { owner, gone, .. } => {
                if *gone {
                    self.dead_groups.insert(*owner);
                } else {
                    self.dead_groups.remove(owner);
                }
            }
            Step::Hook {
                conversation, from, ..
            } => {
                let process = self.process(*conversation, *from);
                self.dead_processes.remove(&process);
            }
            Step::GroupDies(group) => {
                self.dead_groups.insert(*group);
            }
            Step::ProcessDies(process) => {
                self.dead_processes.insert(*process);
            }
            Step::HandOff => return self.hand_off(),
            _ => {}
        }

        let before = self.store.clone();
        let mut store = std::mem::take(&mut self.store);
        let done = self.drive(&mut store, step);
        self.store = store;
        let mut twin = self.twin.take();
        if let Some(twin) = &mut twin {
            prop_assert_eq!(
                self.drive(twin, step),
                done,
                "a hand-off changed the answer"
            );
        }

        // What the step did, and whether it blocked anything.
        let mut blocked = false;
        // How it ended the request held before it, if it did.
        let mut ended: Option<&'static str> = None;
        let was_held = self.held;
        let closed = was_held.is_some_and(|at| self.requests[at].closed);
        match step {
            Step::Read { owner, events, .. } => {
                blocked = self.after_read(&before, *owner, events)?;
            }
            Step::Tick(foreground) => self.after_tick(*foreground),
            Step::ProgramExits => self.after_exit(&before)?,
            Step::Seen { behind, states } => self.after_seen(&before, *behind, states)?,
            Step::ClearStatus => {
                prop_assert!(self.store.records.is_empty(), "Clear Status left a record");
                prop_assert!(self.store.command.is_none(), "Clear Status left a result");
                self.turn = Turn::Running;
            }
            Step::Hook {
                hook,
                conversation,
                from,
            } => {
                self.after_hook(&before, hook, *conversation, *from)?;
                if let (Some(at), Hook::ToolRan(tool) | Hook::ToolFailed(tool)) = (was_held, hook)
                    && self.requests[at].conversation == *conversation
                    && self.requests[at].tool == *tool
                {
                    self.reach("a held tool ran");
                    ended = Some("no decision");
                }
            }
            Step::Hold { conversation, tool } => {
                blocked = true;
                if was_held.is_some() {
                    self.reach("a held request replaced");
                    ended = Some("no decision");
                }
                let own = self.speaks(*conversation);
                self.reach_if(!own, "a nested request held");
                let held = self.store.held().expect("the request just held");
                self.requests.push(Request {
                    id: held.id.clone(),
                    slot: Arc::clone(&held.slot),
                    conversation: *conversation,
                    tool,
                    own,
                    moved: false,
                    closed: false,
                    saw_blocked: false,
                    ended: None,
                });
                self.held = Some(self.requests.len() - 1);
            }
            Step::Answer { stale, answer } => {
                let expected = self.expected_answer(*stale, *answer);
                if expected.is_ok() && closed {
                    prop_assert_eq!(done, Err("stale"), "an answer nobody waits for");
                    self.reach("an answer after its hook closed");
                    ended = Some("no decision");
                } else {
                    prop_assert_eq!(done, expected, "the wrong reply to an answer");
                    match done {
                        Ok(()) => {
                            self.reach("a request answered");
                            ended = Some("a decision");
                        }
                        Err("stale") => {
                            let earlier = *stale && self.request_id(true) != "none";
                            self.reach_if(earlier, "a stale answer");
                        }
                        Err(_) => self.reach("an answer not offered"),
                    }
                }
            }
            Step::Focus { stale } => {
                let held = was_held.filter(|_| !stale).map(|at| &self.requests[at]);
                let expected = match held {
                    None => Err("stale"),
                    Some(r) if r.tool == "McpEvents" && r.own && self.speaks(r.conversation) => {
                        Ok(())
                    }
                    Some(_) => Err("unsupported"),
                };
                ended = expected.is_ok().then_some("no decision");
                let expected = if closed {
                    expected.and(Err("stale"))
                } else {
                    expected
                };
                prop_assert_eq!(done, expected, "the wrong reply to a focus");
            }
            Step::HookCloses => {
                if let Some(at) = was_held {
                    self.requests[at].closed = true;
                }
            }
            Step::Deadline { stale } => {
                let named = !stale && was_held.is_some();
                prop_assert_eq!(done.is_ok(), named && !closed, "a deadline");
                ended = named.then_some("no decision");
            }
            Step::ReleaseAll => ended = was_held.map(|_| "no decision"),
            Step::GroupDies(_) | Step::ProcessDies(_) | Step::HandOff => {}
        }
        self.reach_if(
            ended.is_some()
                && matches!(
                    step,
                    Step::Focus { .. } | Step::Deadline { .. } | Step::ReleaseAll
                ),
            "a held request released",
        );
        if done.is_err() && ended.is_none() {
            prop_assert_eq!(
                &self.store,
                &before,
                "a refused answer or release changed the store"
            );
        }

        // These have checked which records they left. No other step may take one.
        let ids: BTreeSet<&str> = self.store.records.iter().map(|r| r.id.as_str()).collect();
        if matches!(
            step,
            Step::Read { .. } | Step::ProgramExits | Step::Seen { .. } | Step::ClearStatus
        ) {
            self.records.retain(|id, _| ids.contains(id.as_str()));
        } else {
            let kept: BTreeSet<&str> = self.records.keys().map(String::as_str).collect();
            prop_assert_eq!(&ids, &kept, "a record came or went");
        }

        let committed = self.store.commit_at(self.now);
        self.after_commit(&before, committed, blocked)?;
        self.check_requests(was_held, ended)?;
        self.check_records()?;
        self.check_turn()?;
        if let Some(mut twin) = twin {
            prop_assert_eq!(
                twin.commit_at(self.now),
                committed,
                "a hand-off changed what is published"
            );
            prop_assert_eq!(
                wire(&twin),
                wire(&self.store),
                "a hand-off changed the event"
            );
            self.reach_if(committed.is_some(), "a change after a hand-off compared");
            self.twin = Some(twin);
        }
        Ok(())
    }

    /// Follows a read event by event on a copy of the store, checking what each may do, then that
    /// the read as a whole came to the same. Whether a record entered blocked.
    fn after_read(
        &mut self,
        before: &Store,
        owner: Group,
        seqs: &[Seq],
    ) -> Result<bool, TestCaseError> {
        let events = events(seqs);
        let mut store = before.clone();
        let mut blocked = false;
        // A probe in this read counts from the next.
        let mut probing = false;
        // The last clear took every record and there were some: a reset starts with one.
        let mut cleared = false;
        let mut reported = BTreeSet::new();
        for event in events {
            let had: Vec<Record> = store.records.clone();
            store.apply(event.clone(), owner);
            let has = |id: &str| store.records.iter().any(|r| r.id == id);
            let ids = || -> Vec<&str> { store.records.iter().map(|r| r.id.as_str()).collect() };
            match event {
                Event::Report(report) => {
                    let evicted =
                        had.len() == limits::MAX_RECORDS && !had.iter().any(|r| r.id == report.id);
                    self.reach_if(evicted, "the cap evicted a record");
                    let mut expected: Vec<&str> = had
                        .iter()
                        .skip(usize::from(evicted))
                        .map(|r| r.id.as_str())
                        .filter(|id| *id != report.id)
                        .collect();
                    expected.push(&report.id);
                    prop_assert_eq!(ids(), expected, "a report changed another record");
                    reported.insert(report.id.clone());
                    blocked |= self.after_report(&report, owner, probing);
                    let made = store.records.last().expect("the record just reported");
                    prop_assert_eq!(
                        (made.state, &made.message, made.progress),
                        (report.state, &report.message, report.progress)
                    );
                    prop_assert_eq!(made.episode, self.records[&report.id].episode, "episode");
                }
                Event::Clear(id) => {
                    let under = format!("{id}/");
                    let goes = |r: &Record| id.is_empty() || r.id == id || r.id.starts_with(&under);
                    for record in &had {
                        prop_assert_eq!(has(&record.id), !goes(record), "clear {:?}", &id);
                    }
                    self.reach_if(
                        id == "a" && had.iter().any(|r| r.id == "a/b") && has("ab"),
                        "a clear took a subtree and left its neighbour",
                    );
                    // A clear of everything ends the stop too, so shows nothing of its work.
                    for record in had.iter().filter(|r| !id.is_empty() && goes(r)) {
                        match &self.turn {
                            Turn::Stopping(work) if work.names(&record.id) => {
                                self.reach("background work ended before the stop was confirmed");
                            }
                            Turn::Stopped { work, .. } if work.names(&record.id) => {
                                self.reach("background work ended in a stopped turn");
                            }
                            _ => {}
                        }
                    }
                    cleared = id.is_empty() && !had.is_empty();
                    if id.is_empty() {
                        self.turn = Turn::Running;
                    }
                }
                Event::Prompt => {
                    for record in &had {
                        let kept = is_finish(record.state);
                        prop_assert_eq!(has(&record.id), kept, "a prompt and {:?}", record);
                        self.reach_if(kept, "a prompt kept a finish");
                        self.reach_if(record.state.is_live(), "a prompt dropped a live record");
                    }
                    self.reach_if(
                        self.probed.is_some() || probing,
                        "a probe a prompt or reset ended",
                    );
                    probing = false;
                    self.probed = None;
                    self.turn = Turn::Running;
                    self.release_conversation();
                }
                Event::Reset => {
                    self.reach_if(cleared, "a reset with records");
                    self.reach_if(
                        self.probed.is_some() || probing,
                        "a probe a prompt or reset ended",
                    );
                    probing = false;
                    self.probed = None;
                }
                Event::Probed => probing = true,
                Event::Command { .. } => {
                    prop_assert_eq!(&store.records, &had, "a command changed a record");
                }
            }
            self.records.retain(|id, _| has(id));
        }
        if probing {
            self.probed = Some(owner);
        }
        for kept in self.records.values_mut() {
            if kept.state == State::Blocked && !kept.alerts {
                kept.since.get_or_insert(self.now);
            }
        }

        // Then the read's check on whose programs are gone.
        let gone = |r: &Record| {
            matches!(r.state, State::Working | State::Blocked)
                && self.dead_groups.contains(&r.owner)
        };
        let expected: Vec<&str> = store
            .records
            .iter()
            .filter(|r| !gone(r))
            .map(|r| r.id.as_str())
            .collect();
        self.reach_if(
            expected.len() < store.records.len(),
            "a dead owner lost a record",
        );
        self.reach_if(
            store
                .records
                .iter()
                .any(|r| reported.contains(&r.id) && gone(r)),
            "a sender gone before its report was read",
        );
        let ids: Vec<&str> = self.store.records.iter().map(|r| r.id.as_str()).collect();
        prop_assert_eq!(&ids, &expected, "the read kept the wrong records");
        self.records.retain(|id, _| ids.contains(&id.as_str()));
        if self
            .probed
            .is_some_and(|group| self.dead_groups.contains(&group))
        {
            self.probed = None;
        }
        Ok(blocked)
    }

    /// Keeps `report`'s record. Whether it entered blocked.
    fn after_report(&mut self, report: &Report, owner: Group, probing: bool) -> bool {
        let previous = self.records.remove(&report.id);
        let request = report.state == State::Blocked;
        let was_request = previous.as_ref().is_some_and(|p| p.state == State::Blocked);
        let entered = request && !was_request;
        if entered {
            self.episode += 1;
            self.reach_if(
                previous.as_ref().is_some_and(|p| p.episode > 0),
                "blocked again after leaving blocked",
            );
        }
        let same = previous
            .as_ref()
            .filter(|p| request && was_request && p.owner == owner);
        self.reach_if(same.is_some(), "a request repeated");
        let probed = self.probed == Some(owner);
        if request {
            self.reach_if(probed, "a probe read before the report");
            self.reach_if(probing && !probed, "a probe in the report's own read");
            self.reach_if(
                self.probed.is_some() && !probed,
                "a probe from another group",
            );
        }
        let alerts = probed || same.is_some_and(|p| p.alerts);
        let kept = Kept {
            message: report.message.clone(),
            changed: previous
                .as_ref()
                .filter(|p| {
                    (p.state, &p.message, p.alerts) == (report.state, &report.message, alerts)
                })
                .map_or(self.store.revision + 1, |p| p.changed),
            state: report.state,
            owner,
            episode: if entered {
                self.episode
            } else {
                previous.as_ref().map_or(0, |p| p.episode)
            },
            stamp: previous
                .as_ref()
                .filter(|p| p.state == report.state)
                .map_or(self.now, |p| p.stamp),
            alerts,
            since: same.and_then(|p| p.since),
        };
        self.records.insert(report.id.clone(), kept);
        if let Turn::Stopping(work) | Turn::Stopped { work, .. } = &mut self.turn {
            for (id, tracked) in &mut work.named {
                *tracked |= *id == report.id;
            }
        }
        if report.id.is_empty()
            && let Turn::Stopping(work) = &self.turn
        {
            self.reach("a stop confirmed");
            self.turn = Turn::Stopped {
                work: work.clone(),
                revision: None,
                seen: false,
            };
        }
        entered
    }

    fn after_tick(&mut self, foreground: Group) {
        let reached = self.reached;
        for kept in self.records.values_mut() {
            if kept.state != State::Blocked || kept.alerts {
                continue;
            }
            let since = *kept.since.get_or_insert(self.now);
            let waited = Duration::from_millis(self.now - since) >= limits::GRACE;
            let eligible = kept.owner == foreground
                && foreground != SHELL
                && !self.dead_groups.contains(&foreground);
            kept.alerts = waited && eligible;
            reached.borrow_mut().insert(match (waited, eligible) {
                (true, true) => "a request promoted",
                (true, false) => "a request whose sender could not alert",
                (false, _) => "a request the tick met too early",
            });
        }
    }

    fn after_exit(&mut self, before: &Store) -> TestCaseResult {
        for record in &before.records {
            let kept = !matches!(record.state, State::Working | State::Blocked);
            let has = self.store.records.iter().any(|r| r.id == record.id);
            prop_assert_eq!(has, kept, "the program's exit and {:?}", record);
            self.reach_if(!kept, "an exit dropped a live record");
            self.reach_if(is_finish(record.state), "an exit kept a finish");
        }
        self.turn = Turn::Running;
        self.release_conversation();
        Ok(())
    }

    fn release_conversation(&mut self) {
        if let Some(followed) = &mut self.followed {
            followed.released = true;
        }
    }

    /// `seen` takes exactly the finishes the app had been shown.
    fn after_seen(&mut self, before: &Store, behind: u64, states: &[State]) -> TestCaseResult {
        let revision = before.revision.saturating_sub(behind);
        for record in &before.records {
            let asked = is_finish(record.state) && states.contains(&record.state);
            let shown = asked && self.shown[&record.id].1 <= revision;
            let has = self.store.records.iter().any(|r| r.id == record.id);
            // Changed and changed back since: nothing the app hasn't shown, and safe to keep.
            if !(shown && self.records[&record.id].changed > revision) {
                prop_assert_eq!(has, !(asked && shown), "seen {} and {:?}", revision, record);
            }
            self.reach_if(asked && shown && !has, "seen took a finish");
            self.reach_if(asked && !shown, "seen came before a newer finish");
        }
        if let Some(command) = &before.command {
            let asked = states.contains(&command.state());
            let shown = self.shown[COMMAND_ID].1 <= revision;
            let has = self.store.command.is_some();
            prop_assert_eq!(
                has,
                !(asked && shown),
                "seen {} and {:?}",
                revision,
                command
            );
            self.reach_if(asked && shown, "seen took a command result");
            self.reach_if(asked && !shown, "seen came before a newer command result");
        }
        if let Turn::Stopped {
            revision: Some(confirmed),
            seen,
            ..
        } = &mut self.turn
            && *confirmed <= revision
            && states.contains(&State::Done)
        {
            *seen = true;
            self.reach("a stopped turn seen");
        }
        Ok(())
    }

    fn after_hook(
        &mut self,
        before: &Store,
        hook: &Hook,
        conversation: usize,
        from: From,
    ) -> TestCaseResult {
        let process = self.process(conversation, from);
        if let Some(followed) = &self.followed
            && followed.conversation != conversation
        {
            let died = self.dead_processes.contains(&followed.process);
            if followed.ended {
                self.reach("a conversation taken up after the last ended");
            } else if followed.released {
                self.reach("a conversation taken up after a prompt or exit");
            } else if followed.process == process && process != 0 {
                self.reach("a program moved to another conversation");
            } else if died {
                self.reach("a conversation taken up after the last's process died");
            } else if followed.process != 0 {
                self.reach("a nested report ignored");
                prop_assert_eq!(&self.store.agent, &before.agent, "a nested run took over");
                prop_assert_eq!(&self.store.stopped, &before.stopped, "a nested run's turn");
                return Ok(());
            }
        }
        let agent = self.store.agent().expect("a followed report");
        prop_assert_eq!(&agent.session_id, CONVERSATIONS[conversation]);

        let taken_up = self.followed.as_ref().is_none_or(|followed| {
            followed.conversation != conversation
                || (followed.ended && matches!(hook, Hook::SessionStart))
        });
        if taken_up {
            self.followed = Some(Followed {
                conversation,
                process,
                ended: false,
                released: false,
            });
            self.turn = Turn::Running;
        }
        let followed = self.followed.as_mut().expect("the one just followed");
        if followed.process == 0 {
            followed.process = process;
        }
        followed.ended |= matches!(hook, Hook::SessionEnd);

        let turn = std::mem::replace(&mut self.turn, Turn::Running);
        self.turn = match (hook, turn) {
            // Claude Code reports the end of a turn that left no work itself.
            (Hook::Stop(work), _) if work.is_empty() => Turn::Running,
            (Hook::Stop(ids), turn) => {
                let (at, before) = match &turn {
                    Turn::Stopped { work, .. } => (work.at, &work.named[..]),
                    Turn::Stopping(work) => (self.now, &work.named[..]),
                    Turn::Running => (self.now, &[][..]),
                };
                // Its record is there, or has gone since an earlier stop of this turn.
                let tracked = |id: &'static str| {
                    self.records.contains_key(id) || before.contains(&(id, true))
                };
                let work = Work {
                    at,
                    named: ids.iter().map(|id| (*id, tracked(id))).collect(),
                };
                self.reach_if(matches!(turn, Turn::Stopping(_)), "a stop refused");
                match turn {
                    Turn::Stopped { revision, seen, .. } => Turn::Stopped {
                        work,
                        revision,
                        seen,
                    },
                    Turn::Running | Turn::Stopping(_) => Turn::Stopping(work),
                }
            }
            (Hook::Prompt | Hook::Tool | Hook::Permission | Hook::SessionEnd, turn) => {
                self.reach_if(
                    matches!(turn, Turn::Stopped { .. }) && !matches!(hook, Hook::SessionEnd),
                    "a stopped turn begun again",
                );
                Turn::Running
            }
            (Hook::SubagentTool, turn @ Turn::Stopped { .. }) => {
                self.reach("a subagent's tool in a stopped turn");
                turn
            }
            (_, turn) => turn,
        };
        Ok(())
    }

    fn expected_answer(&self, stale: bool, answer: hold::Answer) -> Result<(), &'static str> {
        use hold::Answer::{Allow, Always, Deny, Option};
        let held = self.held.filter(|_| !stale).ok_or("stale")?;
        let question = self.requests[held].tool == "AskUserQuestion";
        match answer {
            Deny => Ok(()),
            Allow if !question => Ok(()),
            Option(0) if question => Ok(()),
            // Nothing here comes with suggestions, so Always allow is never offered.
            Allow | Always | Option(_) => Err("unsupported"),
        }
    }

    /// What a commit published, against the last.
    fn after_commit(
        &mut self,
        before: &Store,
        committed: Option<bool>,
        blocked: bool,
    ) -> TestCaseResult {
        let now = visible(&self.store);
        match committed {
            None => {
                prop_assert_eq!(self.store.revision, before.revision);
                prop_assert_eq!(&now, &self.published, "a change was not published");
                prop_assert!(!blocked, "a request was not published");
            }
            Some(said) => {
                prop_assert_eq!(self.store.revision, before.revision + 1);
                prop_assert_eq!(said, blocked, "whether a request skips the throttle");
            }
        }
        let revision = self.store.revision;
        let mut shown = BTreeMap::new();
        for record in now["records"].as_array().unwrap() {
            let id = record["id"].as_str().unwrap();
            // An ancestor's report can change the app it inherits, which is no news of its own.
            let mut record = record.clone();
            record.as_object_mut().unwrap().remove("app");
            let since = match self.shown.get(id) {
                Some((was, since)) if *was == record => *since,
                _ => revision,
            };
            shown.insert(id.to_string(), (record, since));
        }
        self.shown = shown;
        self.published = now;
        if let Turn::Stopped {
            revision: confirmed @ None,
            ..
        } = &mut self.turn
        {
            *confirmed = Some(revision);
        }
        Ok(())
    }

    /// Each held request ends once, for a reason, and keeps how it ended. `ended` is how the step
    /// ended the one held before it, if it did; the terminal answering is worked out here.
    fn check_requests(
        &mut self,
        was_held: Option<usize>,
        ended: Option<&'static str>,
    ) -> TestCaseResult {
        let asking = self.records.values().any(|r| r.state == State::Blocked);
        if let Some(at) = was_held.filter(|_| ended.is_some()) {
            let outcome = self.requests[at].slot.outcome();
            let said = match &outcome {
                Some(Some(_)) => Some("a decision"),
                Some(None) => Some("no decision"),
                None => None,
            };
            prop_assert_eq!(said, ended, "how {} ended", &self.requests[at].id);
            self.requests[at].ended = outcome;
            if self.held == Some(at) {
                self.held = None;
            }
        }
        if let Some(at) = self.held {
            let speaks = self.speaks(self.requests[at].conversation);
            let request = &mut self.requests[at];
            let answered = request.own && request.saw_blocked && !asking;
            request.moved |= request.own != speaks;
            request.saw_blocked |= asking;
            let gone = self.store.held().is_none_or(|held| held.id != request.id);
            if !request.moved {
                prop_assert_eq!(gone, answered, "{} and the terminal", &request.id);
            }
            let expected: Option<hold::Outcome> = (gone || request.closed).then_some(None);
            prop_assert_eq!(&request.slot.outcome(), &expected, "only the app decides");
            if gone {
                let moved = request.moved;
                request.ended = expected;
                self.held = None;
                self.reach_if(!moved, "a held request answered in the terminal");
            }
        }
        for request in &self.requests {
            if request.ended.is_some() {
                // The thread answering the hook ends it last, whatever ended it (`api::hold`).
                prop_assert!(!request.slot.finish(None), "{} ended twice", &request.id);
                prop_assert_eq!(&request.slot.outcome(), &request.ended, "another outcome");
            }
        }
        prop_assert_eq!(
            self.store.held().map(|held| held.id.as_str()),
            self.held.map(|at| self.requests[at].id.as_str()),
            "the request held"
        );
        Ok(())
    }

    /// Every record is as the reports since say it must be.
    fn check_records(&self) -> TestCaseResult {
        let records = &self.store.records;
        prop_assert!(records.len() <= limits::MAX_RECORDS);
        let ids: BTreeSet<&str> = records.iter().map(|r| r.id.as_str()).collect();
        prop_assert_eq!(ids.len(), records.len(), "an id twice");
        let episodes: Vec<u64> = records
            .iter()
            .map(|r| r.episode)
            .filter(|e| *e > 0)
            .collect();
        let distinct: BTreeSet<u64> = episodes.iter().copied().collect();
        prop_assert_eq!(distinct.len(), episodes.len(), "an episode twice");
        for record in records {
            let kept = &self.records[&record.id];
            prop_assert_eq!(record.state, kept.state);
            prop_assert_eq!(record.episode, kept.episode, "the episode of {:?}", record);
            prop_assert_eq!(record.changed_at, kept.stamp, "the stamp of {:?}", record);
            if record.state == State::Blocked {
                prop_assert_eq!(record.notify, kept.alerts, "whether {:?} alerts", record);
            }
        }
        Ok(())
    }

    /// What is published of a stopped turn.
    fn check_turn(&self) -> TestCaseResult {
        let published = self.store.published();
        let Turn::Stopped { work, seen, .. } = &self.turn else {
            prop_assert_eq!(
                &*published,
                &self.store.records[..],
                "no stop was confirmed"
            );
            prop_assert!(self.store.background_work().is_empty());
            return Ok(());
        };
        for record in &self.store.records {
            let shown = published.iter().find(|r| r.id == record.id);
            // The root finished when the turn stopped. Any other is as its program reports it.
            let expected = match record.state {
                State::Working if record.id.is_empty() && *seen => Some((State::Idle, work.at)),
                State::Working if record.id.is_empty() => Some((State::Done, work.at)),
                State::Working if work.names(&record.id) => None,
                state => Some((state, record.changed_at)),
            };
            let shown = shown.map(|r| (r.state, r.changed_at));
            prop_assert_eq!(shown, expected, "stopped, {:?}", record);
        }
        let listed: Vec<(String, bool, u64)> = self
            .store
            .background_work()
            .into_iter()
            .map(|listed| (listed.id, listed.tracked, listed.since))
            .collect();
        // Work that never had a record is listed on the stop's word alone.
        let expected: Vec<(String, bool, u64)> = work
            .named
            .iter()
            .filter(|(id, tracked)| !tracked || self.records.contains_key(*id))
            .map(|(id, tracked)| (id.to_string(), *tracked, work.at))
            .collect();
        prop_assert_eq!(listed, expected, "the background work listed");
        Ok(())
    }

    /// Restores the store from what a hand-off carries, and goes on with that. The one left
    /// behind goes on beside it where nothing was pending that isn't carried.
    fn hand_off(&mut self) -> TestCaseResult {
        let carried = serde_json::to_vec(&self.store).unwrap();
        let restored: Store = serde_json::from_slice(&carried).unwrap();
        let left = std::mem::replace(&mut self.store, restored);
        let unprobed = left.has_unprobed_request();
        self.reach_if(
            matches!(self.turn, Turn::Stopped { .. }),
            "a hand-off in a stopped turn",
        );
        self.reach_if(unprobed, "a hand-off with an unprobed request");
        self.reach_if(self.held.is_some(), "a hand-off with a request held");
        self.twin = None;
        if self.held.is_none() && !unprobed {
            self.reach("a hand-off compared");
            prop_assert_eq!(wire(&self.store), wire(&left), "the restored event");
            self.twin = Some(left);
        }
        // The request's hook goes with the old program, and a grace starts again.
        self.held = None;
        for kept in self.records.values_mut() {
            kept.since = None;
        }
        prop_assert!(self.store.held().is_none());
        prop_assert_eq!(self.store.commit_at(self.now), None, "a hand-off published");
        self.published = visible(&self.store);
        self.check_records()?;
        self.check_turn()
    }
}

/// Value: protects=the store's rules in whatever order a session's events come: records and the
/// cap, revisions, episodes, alerts, endings, `seen`, stamps, stopped turns, held requests,
/// nested runs and hand-offs; fails_when=an order nobody wrote down breaks one of them, or the
/// generated orders no longer reach a situation listed; why_new=the store's recent bugs were
/// orders (a stop counted before it was confirmed, a hold its failed tool didn't end);
/// seam=none
#[test]
fn every_rule_holds_in_any_order() {
    let mut config = Config {
        failure_persistence: None,
        ..Config::default()
    };
    if matches!(config.rng_seed, RngSeed::Random) {
        config.rng_seed = RngSeed::Fixed(521);
    }
    if std::env::var_os("PROPTEST_CASES").is_none() {
        config.cases = CASES;
    }
    // Only the orders every run tests must reach every situation: a search's may be too few.
    let searching = ["PROPTEST_CASES", "PROPTEST_RNG_SEED"]
        .iter()
        .any(|name| std::env::var_os(name).is_some());
    let reached = RefCell::new(BTreeSet::new());
    let result = TestRunner::new(config).run(&steps(), |steps| {
        let mut world = World::new(&reached);
        for (wait, step) in &steps {
            world.step(*wait, step)?;
        }
        Ok(())
    });
    if let Err(failure) = result {
        panic!("{failure}");
    }
    let reached = reached.into_inner();
    let missed: Vec<_> = SITUATIONS
        .iter()
        .filter(|s| !reached.contains(*s))
        .collect();
    assert!(
        missed.is_empty() || searching,
        "the generated orders never reached: {missed:#?}"
    );
}
