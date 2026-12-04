use serde_json::{Value, json};

use super::super::*;
use super::{MAX_BACKGROUND, background};

fn session() -> SessionId {
    SessionId::from_slice(&[7; 16]).unwrap()
}

/// A recorded hook input (`testdata/coding-agent-hooks/claude/<name>.json`).
fn recorded(name: &str) -> Value {
    let text = match name {
        "Stop-background-shell" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/Stop-background-shell.json"
        ),
        "Stop-background-subagent" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/Stop-background-subagent.json"
        ),
        "UserPromptSubmit-task-notification" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/UserPromptSubmit-task-notification.json"
        ),
        "PreToolUse-background-subagent" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PreToolUse-background-subagent.json"
        ),
        "SubagentStop-after-stop" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/SubagentStop-after-stop.json"
        ),
        "PermissionRequest-background-subagent" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-background-subagent.json"
        ),
        "PostToolUse-background-subagent" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse-background-subagent.json"
        ),
        "PreToolUse" => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/claude/PreToolUse.json")
        }
        _ => include_str!("../../../../../../../testdata/coding-agent-hooks/claude/Stop.json"),
    };
    serde_json::from_str(text).unwrap()
}

const SHELL: &str = "boaggg65n";
const SUBAGENT: &str = "a121b18dcae266529";
const STOPPED_AT: u64 = TEST_NOW_MS - 30_000;

fn osc(store: &mut Store, id: &str, state: State, title: &str, message: &str) {
    store.report(
        Report {
            id: id.into(),
            state,
            kind: Kind::None,
            progress: -1,
            app: if id.is_empty() {
                "claude-code".into()
            } else {
                String::new()
            },
            title: title.into(),
            message: message.into(),
        },
        10,
    );
    store.commit();
}

fn hook(store: &mut Store, event: &str, payload: &Value, at: u64) {
    store.hook(agent::Program::Claude, event, payload, at);
    store.commit();
}

/// The coding agent's state as `sessions` lists it, and the ids of the work it waits on.
fn agent_now(store: &Store) -> (Option<State>, Vec<String>) {
    let agent = store.coding_agent();
    (
        agent.as_ref().map(|agent| agent.state),
        agent
            .map(|agent| agent.background_work.into_iter().map(|w| w.id).collect())
            .unwrap_or_default(),
    )
}

/// The ids and states the app's `status` event carries.
fn wire(store: &Store) -> Vec<(String, String)> {
    let event: Value =
        serde_json::from_slice(&store.event(session(), session(), TEST_NOW_MS)).unwrap();
    event["records"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| {
            (
                r["id"].as_str().unwrap().to_string(),
                r["state"].as_str().unwrap().to_string(),
            )
        })
        .collect()
}

/// Claude Code's turn up to its stop with one background shell, as recorded: root working, the
/// shell's own record, then the `Stop` and the `working` it re-sends, in `stop_first`'s order.
fn shell_turn() -> Store {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    let prompt = json!({"session_id": "4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b", "prompt": "go"});
    hook(&mut store, "UserPromptSubmit", &prompt, STOPPED_AT - 4_000);
    osc(
        &mut store,
        SHELL,
        State::Working,
        "Sleep 20 seconds then echo slept",
        "",
    );
    hook(
        &mut store,
        "Stop",
        &recorded("Stop-background-shell"),
        STOPPED_AT,
    );
    assert_eq!(
        agent_now(&store).0,
        Some(State::Working),
        "a stop nothing confirmed yet"
    );
    osc(&mut store, "", State::Working, "", "1 shell still running");
    store
}

/// Value: protects=a turn that ended with a background shell running shows finished, listing the
/// shell, once Claude Code's own report after its `Stop` confirms it, and nothing but a new turn
/// shows working again; fails_when=the mark says working while Claude Code sits at
/// its prompt, or the re-sent `working` undoes the stop; why_new=the stuck working mark reported
/// on 2026-11-30, from the recorded trace; seam=testdata/coding-agent-hooks
#[test]
fn a_stopped_turn_with_a_background_shell_is_finished_until_the_next_turn() {
    {
        let mut store = shell_turn();
        assert_eq!(
            agent_now(&store),
            (Some(State::Done), vec![SHELL.to_string()])
        );
        assert_eq!(wire(&store), [("".into(), "done".into())]);
        let work = &store.coding_agent().unwrap().background_work[0];
        assert_eq!(
            (work.kind.as_str(), work.description.as_str(), work.since),
            ("shell", "Sleep 20 seconds then echo slept", STOPPED_AT)
        );
        assert!(work.tracked);

        // Claude Code's own after-stop `SubagentStop` is no turn.
        hook(
            &mut store,
            "SubagentStop",
            &recorded("SubagentStop-after-stop"),
            STOPPED_AT + 1_000,
        );
        assert_eq!(agent_now(&store).0, Some(State::Done));

        // The shell ends: its record goes, and so does it from the list; then Claude Code wakes.
        store.clear(SHELL);
        store.commit();
        assert_eq!(agent_now(&store), (Some(State::Done), vec![]));
        osc(&mut store, "", State::Working, "", "");
        assert_eq!(
            agent_now(&store).0,
            Some(State::Done),
            "working alone isn't a turn"
        );
        hook(
            &mut store,
            "UserPromptSubmit",
            &recorded("UserPromptSubmit-task-notification"),
            STOPPED_AT + 18_000,
        );
        assert_eq!(agent_now(&store), (Some(State::Working), vec![]));
        assert_eq!(wire(&store), [("".into(), "working".into())]);

        // The woken turn ends as any other.
        hook(&mut store, "Stop", &recorded("Stop"), STOPPED_AT + 20_000);
        osc(&mut store, "", State::Done, "", "");
        assert_eq!(agent_now(&store), (Some(State::Done), vec![]));
    }
}

/// Value: protects=a background subagent's own tool calls, which carry its `agent_id`, never
/// count as a turn while the main agent is stopped, and a main-agent tool call does;
/// fails_when=a background subagent's `PreToolUse` shows the session working again;
/// why_new=the recorded subagent trace; seam=testdata/coding-agent-hooks
#[test]
fn only_the_main_agent_reopens_a_stopped_turn() {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    osc(&mut store, SUBAGENT, State::Working, "Sleep 15 seconds", "");
    hook(
        &mut store,
        "Stop",
        &recorded("Stop-background-subagent"),
        STOPPED_AT,
    );
    osc(&mut store, "", State::Working, "", "");
    hook(
        &mut store,
        "PreToolUse",
        &recorded("PreToolUse-background-subagent"),
        STOPPED_AT + 500,
    );
    assert_eq!(
        agent_now(&store),
        (Some(State::Done), vec![SUBAGENT.to_string()])
    );
    let work = &store.coding_agent().unwrap().background_work[0];
    assert_eq!(
        (work.kind.as_str(), work.description.as_str()),
        ("subagent", "Sleep 15 seconds")
    );

    hook(
        &mut store,
        "PreToolUse",
        &recorded("PreToolUse"),
        STOPPED_AT + 1_000,
    );
    assert_eq!(agent_now(&store).0, Some(State::Working));
    assert_eq!(
        wire(&store),
        [
            (SUBAGENT.into(), "working".into()),
            ("".into(), "working".into())
        ],
        "a turn going again shows its work as the program reports it"
    );
}

/// Value: protects=a background subagent asking permission while its turn is stopped needs the
/// user, whether Workroom holds the request or Claude Code asks in its terminal (it reports its
/// root `blocked`, recorded with 2.1.336), and the stop stands once it is answered;
/// fails_when=the stop masks the request, or the subagent's tool events reopen the turn;
/// why_new=a background subagent waiting for permission was thought to send nothing;
/// seam=testdata/coding-agent-hooks
#[test]
fn a_background_subagents_permission_request_needs_the_user_while_the_turn_is_stopped() {
    let mut store = Store::default();
    // Claude Code probes as it starts, so its requests may alert.
    store.apply(Event::Probed, 10);
    osc(&mut store, "", State::Working, "", "");
    osc(&mut store, SUBAGENT, State::Working, "Sleep 15 seconds", "");
    hook(
        &mut store,
        "Stop",
        &recorded("Stop-background-subagent"),
        STOPPED_AT,
    );
    osc(&mut store, "", State::Working, "", "");
    assert_eq!(
        agent_now(&store),
        (Some(State::Done), vec![SUBAGENT.to_string()])
    );

    // Workroom's hook holds it (an app answers): Claude Code waits on the hook, reporting nothing.
    let asked = recorded("PermissionRequest-background-subagent");
    hook(&mut store, "PermissionRequest", &asked, STOPPED_AT + 400);
    store.hold(hold::request(agent::Program::Claude, &asked, "h1".into(), 1, 10).unwrap());
    store.commit();
    let agent = store.coding_agent().unwrap();
    assert_eq!(
        (agent.state, agent.waiting_on_user, agent.message.as_str()),
        (State::Blocked, true, "python3 -c 'print(6*7)'")
    );
    assert_eq!(
        agent.background_work.len(),
        1,
        "the work it waits on stays listed"
    );

    // Nobody answered in Workroom: the hook gives no decision, and Claude Code asks in its
    // terminal, blocking its root record.
    store.end_hold(None, None);
    store.report(
        Report {
            id: String::new(),
            state: State::Blocked,
            kind: Kind::Permission,
            progress: -1,
            app: "claude-code".into(),
            title: String::new(),
            message: "approve Bash: python3 -c 'print(6*7)'".into(),
        },
        10,
    );
    store.commit();
    let agent = store.coding_agent().unwrap();
    assert_eq!((agent.state, agent.waiting_on_user), (State::Blocked, true));
    assert_eq!(wire(&store), [("".into(), "blocked".into())]);

    // Answered in the terminal: the subagent's tool runs, and the turn is still stopped.
    osc(&mut store, "", State::Working, "", "");
    hook(
        &mut store,
        "PostToolUse",
        &recorded("PostToolUse-background-subagent"),
        STOPPED_AT + 9_000,
    );
    assert_eq!(
        agent_now(&store),
        (Some(State::Done), vec![SUBAGENT.to_string()])
    );
}

/// Value: protects=a stopped turn the app has shown goes as a seen `done` does, while the work it
/// waits on stays listed; a Claude Code that sends no per-task records keeps the stop's list as
/// the stop named it; fails_when=the finished mark of a stopped turn never clears, or work no
/// record follows drops from the list; why_new=Q7′, the live list; seam=none
#[test]
fn a_seen_stop_is_idle_and_untracked_work_stays_listed() {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    hook(
        &mut store,
        "Stop",
        &recorded("Stop-background-shell"),
        STOPPED_AT,
    );
    osc(&mut store, "", State::Working, "", "1 shell still running");
    let work = &store.coding_agent().unwrap().background_work;
    assert!(!work[0].tracked, "no record with its id came");

    let revision = store.revision;
    store.seen(revision - 1, &[State::Done]);
    assert_eq!(store.commit(), None, "a seen older than the stop leaves it");
    store.seen(revision, &[State::Done]);
    store.commit();
    assert_eq!(wire(&store), [("".into(), "idle".into())], "no mark");
    let id = recorded("Stop-background-shell")["background_tasks"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(
        agent_now(&store),
        (Some(State::Idle), vec![id]),
        "the terminal API still lists the agent and its work"
    );
}

/// Value: protects=a stop a `Stop` hook of the user's own refuses (a "tests must pass" gate)
/// shows nothing: Claude Code sends no report then, and goes on with the same turn, text alone,
/// until its next `Stop`, whose report confirms it; and a shell the daemon followed, gone by
/// then, isn't listed again; fails_when=the mark says finished, with an alert, while Claude Code
/// works on; why_new=Codex's and /code-review's finding, from the recorded gate trace;
/// seam=testdata/coding-agent-hooks
#[test]
fn a_stop_refused_by_a_users_stop_hook_shows_nothing_until_the_real_stop() {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    osc(&mut store, SHELL, State::Working, "Sleep 20 seconds", "");
    let mut stop = recorded("Stop-background-shell");
    hook(&mut store, "Stop", &stop, STOPPED_AT);
    let revision = store.revision;
    store.seen(revision, &[State::Done]);
    store.commit();
    assert_eq!(agent_now(&store), (Some(State::Working), vec![]));
    assert_eq!(
        wire(&store),
        [
            ("".into(), "working".into()),
            (SHELL.into(), "working".into())
        ]
    );

    // The continuation writes text, ends its shell's record meanwhile, and stops for real.
    store.clear(SHELL);
    stop["stop_hook_active"] = json!(true);
    hook(&mut store, "Stop", &stop, STOPPED_AT + 4_000);
    assert_eq!(agent_now(&store).0, Some(State::Working));
    osc(&mut store, "", State::Working, "", "1 shell still running");
    assert_eq!(agent_now(&store), (Some(State::Done), vec![]));
    assert_eq!(
        store.coding_agent().unwrap().state,
        State::Done,
        "a seen before the stop took doesn't hide it"
    );
}

/// Value: protects=a `Stop` that names no background work changes nothing: Claude Code reports
/// the turn's end itself, and a `Stop` hook of the user's own may continue the turn, which must
/// not show finished (nor alert) while it works; fails_when=every `Stop` publishes `done`;
/// why_new=adversarial review finding 1; seam=testdata/coding-agent-hooks
#[test]
fn a_stop_without_background_work_leaves_the_turn_to_the_program() {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    hook(&mut store, "Stop", &recorded("Stop"), STOPPED_AT);
    assert_eq!(agent_now(&store).0, Some(State::Working));
    assert!(store.stopped.is_none());

    // The same turn, continued after stopping with background work, stops again without any.
    let mut store = shell_turn();
    store.clear(SHELL);
    hook(&mut store, "Stop", &recorded("Stop"), STOPPED_AT + 5_000);
    assert!(store.stopped.is_none());
}

/// Value: protects=the stop is Claude Code's alone and ends with its program: a Codex `Stop`
/// changes nothing, and Clear status, the shell's prompt, the program's exit and another
/// conversation each forget it, while a hand-off carries it; fails_when=a stop outlives its
/// program and masks the next one's working, or a hand-off loses it; why_new=Q8 and the stop's
/// lifetime; seam=none
#[test]
fn a_stop_is_claude_codes_and_ends_with_its_program() {
    let mut store = Store::default();
    osc(&mut store, "", State::Working, "", "");
    store.hook(
        agent::Program::Codex,
        "Stop",
        &recorded("Stop-background-shell"),
        STOPPED_AT,
    );
    store.commit();
    assert_eq!(agent_now(&store).0, Some(State::Working));

    let carried: Store =
        serde_json::from_str(&serde_json::to_string(&shell_turn()).unwrap()).unwrap();
    assert_eq!(agent_now(&carried).0, Some(State::Done));

    type Forget = fn(&mut Store);
    let forgets: [(&str, Forget); 4] = [
        ("clear status", Store::clear_all),
        ("clear all", |store| store.clear("")),
        ("prompt", Store::drop_on_prompt),
        ("exit", Store::drop_on_exit),
    ];
    for (what, forget) in forgets {
        let mut store = shell_turn();
        forget(&mut store);
        store.commit();
        assert!(store.stopped.is_none(), "{what}");
    }

    let mut store = shell_turn();
    let mut other = recorded("PreToolUse");
    other["session_id"] = json!("another-conversation");
    other["agent_id"] = json!("a1");
    hook(&mut store, "PreToolUse", &other, STOPPED_AT + 1_000);
    assert!(store.stopped.is_none(), "another conversation");
}

/// Value: protects=only `running` tasks with an id are kept, their text sanitised and the list
/// capped; fails_when=a finished task is listed, or a hook's list grows the event without bound;
/// why_new=the `background_tasks` parser; seam=none
#[test]
fn the_stop_keeps_running_work_only() {
    let mut tasks: Vec<Value> = vec![
        json!({"id": "a", "type": "shell", "status": "completed", "description": "done"}),
        json!({"id": "", "type": "shell", "status": "running", "description": "no id"}),
        json!({"id": "b", "type": "shell", "status": "running", "command": "make\u{202E} test"}),
        json!({"id": "c", "type": "subagent", "agent_type": "Explore"}),
    ];
    let kept = background(&json!({"background_tasks": tasks}));
    let kept: Vec<(&str, &str)> = kept
        .iter()
        .map(|w| (w.id.as_str(), w.description.as_str()))
        .collect();
    assert_eq!(kept, [("b", "make test"), ("c", "Explore")]);

    tasks = (0..MAX_BACKGROUND + 5)
        .map(|i| json!({"id": format!("t{i}"), "status": "running"}))
        .collect();
    assert_eq!(
        background(&json!({"background_tasks": tasks})).len(),
        MAX_BACKGROUND
    );
    assert!(background(&json!({})).is_empty());
}

/// Value: protects=the `status` event of a stopped turn with background work, byte for byte as
/// the app's decoder test reads it: the root `done`, the shell's record left out and listed in
/// `backgroundWork`; fails_when=the field is renamed, reordered or retyped; why_new=the fixture
/// is the cross-language contract; seam=testdata/program-status
#[test]
fn a_stopped_turn_matches_the_shared_fixture() {
    let mut store = shell_turn();
    store.revision = 41;
    osc(&mut store, "", State::Working, "", "1 shell still running");
    let event = store.event(
        wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(
            "6f1c2e0a-3b4d-4e5f-8a9b-0c1d2e3f4a5b",
        ))
        .unwrap(),
        wr_protocol::terminal::parse_session_id(std::ffi::OsStr::new(
            "9d8c7b6a-5f4e-4d3c-8b2a-1f0e9d8c7b6a",
        ))
        .unwrap(),
        TEST_NOW_MS,
    );
    let fixture =
        include_str!("../../../../../../../testdata/program-status/status-background.json");
    assert_eq!(String::from_utf8(event).unwrap(), fixture.trim_end());
}
