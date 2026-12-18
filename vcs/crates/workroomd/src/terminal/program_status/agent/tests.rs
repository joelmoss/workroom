use super::*;
use serde_json::json;

/// A recorded hook input (`testdata/coding-agent-hooks/<program>/<name>.json`).
fn fixture(program: &str, name: &str) -> Value {
    let text = match (program, name) {
        ("claude", "SessionStart") => {
            include_str!(
                "../../../../../../../testdata/coding-agent-hooks/claude/SessionStart.json"
            )
        }
        ("claude", "UserPromptSubmit") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/UserPromptSubmit.json"
        ),
        ("claude", "PreToolUse") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/claude/PreToolUse.json")
        }
        ("claude", "PostToolUse") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse.json")
        }
        ("claude", "PermissionRequest") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest.json"
        ),
        ("claude", "Stop") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/claude/Stop.json")
        }
        ("claude", "SubagentStart") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/SubagentStart.json"
        ),
        ("claude", "PreToolUse-subagent") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PreToolUse-subagent.json"
        ),
        ("claude", "SubagentStop") => {
            include_str!(
                "../../../../../../../testdata/coding-agent-hooks/claude/SubagentStop.json"
            )
        }
        ("claude", "SessionEnd") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/claude/SessionEnd.json")
        }
        ("claude", "PostToolUse-TaskCreate") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse-TaskCreate.json"
        ),
        ("claude", "PostToolUse-TaskUpdate") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse-TaskUpdate.json"
        ),
        ("claude", "PostToolUse-TodoWrite") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse-TodoWrite.json"
        ),
        ("codex", "SessionStart") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/codex/SessionStart.json")
        }
        ("codex", "UserPromptSubmit") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/codex/UserPromptSubmit.json"
        ),
        ("codex", "PreToolUse") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/codex/PreToolUse.json")
        }
        ("codex", "PostToolUse") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/codex/PostToolUse.json")
        }
        ("codex", "PreToolUse-apply_patch") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/codex/PreToolUse-apply_patch.json"
        ),
        ("codex", "PermissionRequest") => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/codex/PermissionRequest.json"
        ),
        ("codex", "Stop") => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/codex/Stop.json")
        }
        _ => panic!("no fixture {program}/{name}"),
    };
    serde_json::from_str(text).expect("a fixture is JSON")
}

/// Applies the fixture `name` of `program` at `now`, as `session.hook` does: by the event its
/// input names.
fn feed(agent: &mut Option<Agent>, program: Program, name: &str, now: u64) -> bool {
    let payload = fixture(program.name(), name);
    let event = payload["hook_event_name"].as_str().unwrap().to_string();
    apply(agent, program, &event, &payload, now)
}

const CLAUDE_SESSION: &str = "4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b";

/// Value: protects=each Claude Code event fills the field the contract gives it, from the recorded
/// inputs (title, prompt cut to one line, the tool and its summary while it runs, cleared at its
/// end and at Stop, ended at SessionEnd); fails_when=an event stops setting or clearing its field,
/// or a field is read from the wrong key; why_new=the reducer is new; seam=none
#[test]
fn each_claude_event_keeps_what_the_contract_says() {
    let mut agent = None;
    assert!(feed(&mut agent, Program::Claude, "SessionStart", 1));
    let kept = agent.clone().unwrap();
    assert_eq!(kept.program, Program::Claude);
    assert_eq!(kept.session_id, CLAUDE_SESSION);
    assert_eq!(
        kept.transcript_path.as_deref(),
        Some("/home/dev/.claude/projects/-work-app/4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b.jsonl")
    );
    assert_eq!(kept.title.as_deref(), Some("Fix the flaky login test"));
    assert_eq!(kept.reported_at, 1);

    feed(&mut agent, Program::Claude, "UserPromptSubmit", 2);
    assert_eq!(
        agent.as_ref().unwrap().prompt.as_deref(),
        Some("The login test fails one run in five. Find out why and fix it."),
        "a line break folds to a space, as a message's does"
    );

    feed(&mut agent, Program::Claude, "PreToolUse", 3);
    let tool = agent.as_ref().unwrap().tool.clone().expect("a tool runs");
    assert_eq!(
        (tool.name.as_str(), tool.summary.as_str(), tool.at),
        ("Bash", "npm test -- login.spec.ts", 3)
    );
    feed(&mut agent, Program::Claude, "PostToolUse", 4);
    assert_eq!(
        agent.as_ref().unwrap().tool,
        None,
        "its PostToolUse ends it"
    );

    feed(&mut agent, Program::Claude, "PreToolUse", 5);
    feed(&mut agent, Program::Claude, "PermissionRequest", 6);
    let kept = agent.clone().unwrap();
    assert_eq!(kept.reported_at, 6, "a permission request is a report");
    assert_eq!(
        kept.tool.as_ref().map(|t| t.at),
        Some(5),
        "and touches no tool"
    );
    feed(&mut agent, Program::Claude, "Stop", 7);
    assert_eq!(
        agent.as_ref().unwrap().tool,
        None,
        "Stop ends the turn's tool"
    );

    feed(&mut agent, Program::Claude, "SessionEnd", 8);
    let kept = agent.clone().unwrap();
    assert!(kept.ended);
    assert!(kept.prompt.is_some(), "the prompt stays");
    assert_eq!(kept.tool, None);
}

/// Value: protects=Codex's events, with a null transcript path, fill the same fields, and its
/// `apply_patch` summarises as the file it edits; fails_when=a null `transcript_path` is kept as
/// text, or the patch's path isn't found; why_new=Codex's shapes differ from Claude's; seam=none
#[test]
fn codex_events_keep_the_same_fields() {
    let mut agent = None;
    feed(&mut agent, Program::Codex, "SessionStart", 1);
    feed(&mut agent, Program::Codex, "UserPromptSubmit", 2);
    feed(&mut agent, Program::Codex, "PreToolUse", 3);
    let kept = agent.clone().unwrap();
    assert_eq!(kept.program, Program::Codex);
    assert_eq!(kept.session_id, "019a5c7e-2b1d-7c40-9e3f-5a6b7c8d9e0f");
    assert_eq!(kept.transcript_path, None);
    assert_eq!(kept.title, None);
    assert_eq!(
        kept.prompt.as_deref(),
        Some("Add a --verbose flag to the build script")
    );
    assert_eq!(
        kept.tool.as_ref().map(|t| t.summary.as_str()),
        Some("rg -n verbose scripts/build.sh")
    );
    feed(&mut agent, Program::Codex, "PostToolUse", 4);
    assert_eq!(agent.as_ref().unwrap().tool, None);
    feed(&mut agent, Program::Codex, "PreToolUse-apply_patch", 5);
    assert_eq!(
        agent
            .as_ref()
            .unwrap()
            .tool
            .as_ref()
            .map(|t| t.summary.as_str()),
        Some("scripts/build.sh")
    );
    feed(&mut agent, Program::Codex, "PermissionRequest", 6);
    feed(&mut agent, Program::Codex, "Stop", 7);
    assert_eq!(agent.as_ref().unwrap().tool, None);
}

/// Value: protects=an event the data doesn't follow changes nothing, not even the report time,
/// and makes no agent; fails_when=apply treats every event as a report; why_new=`session.hook`
/// answers ok for unknown events, so the reducer is what ignores them; seam=none
#[test]
fn an_unknown_event_changes_nothing() {
    let mut agent = None;
    assert!(!apply(
        &mut agent,
        Program::Claude,
        "Notification",
        &json!({"session_id": "s", "message": "Claude needs your permission"}),
        1,
    ));
    assert_eq!(agent, None);
    feed(&mut agent, Program::Claude, "SessionStart", 2);
    let before = agent.clone();
    assert!(!apply(
        &mut agent,
        Program::Claude,
        "PreCompact",
        &json!({}),
        3
    ));
    assert_eq!(agent, before);
}

/// Value: protects=subagents come and go with their events, and a tool event with an `agent_id`
/// sets that subagent's tool, never the agent's own; fails_when=a subagent's tool lands on the
/// session's tool, or SubagentStop leaves it listed; why_new=subagents are new; seam=none
#[test]
fn subagents_start_stop_and_run_their_own_tools() {
    let mut agent = None;
    feed(&mut agent, Program::Claude, "SessionStart", 1);
    feed(&mut agent, Program::Claude, "PreToolUse", 2);
    feed(&mut agent, Program::Claude, "SubagentStart", 3);
    feed(&mut agent, Program::Claude, "PreToolUse-subagent", 4);
    let kept = agent.clone().unwrap();
    assert_eq!(kept.subagents.len(), 1);
    let subagent = &kept.subagents[0];
    assert_eq!(
        (subagent.id.as_str(), subagent.kind.as_str()),
        ("a7c3e9f1", "Explore")
    );
    let tool = subagent.tool.as_ref().expect("its tool");
    assert_eq!(
        (tool.name.as_str(), tool.summary.as_str()),
        ("Grep", "waitForURL")
    );
    assert_eq!(
        kept.tool.as_ref().map(|t| t.name.as_str()),
        Some("Bash"),
        "the agent's own tool is its own"
    );

    feed(&mut agent, Program::Claude, "SubagentStop", 5);
    assert!(agent.as_ref().unwrap().subagents.is_empty());

    // A tool event from a subagent whose start was missed adds it.
    feed(&mut agent, Program::Claude, "PreToolUse-subagent", 6);
    assert_eq!(agent.as_ref().unwrap().subagents.len(), 1);
}

/// Value: protects=subagents are capped, so a runaway fan-out can't grow the event without bound;
/// fails_when=SubagentStart adds past MAX_SUBAGENTS; why_new=caps are new; seam=none
#[test]
fn subagents_are_capped() {
    let mut agent = None;
    for at in 0..(MAX_SUBAGENTS as u64 + 5) {
        apply(
            &mut agent,
            Program::Claude,
            "SubagentStart",
            &json!({"session_id": "s", "agent_id": format!("a{at}"), "agent_type": "Explore"}),
            at,
        );
    }
    assert_eq!(agent.unwrap().subagents.len(), MAX_SUBAGENTS);
}

/// Value: protects=parallel tools: a tool's end clears only the tool it ends, matched by its call
/// id; fails_when=any PostToolUse clears the tool; why_new=Claude runs tool calls in parallel;
/// seam=none
#[test]
fn a_tools_end_clears_only_that_tool() {
    let mut agent = None;
    let pre = |id: &str, command: &str| {
        json!({"session_id": "s", "tool_name": "Bash", "tool_use_id": id,
               "tool_input": {"command": command}})
    };
    apply(
        &mut agent,
        Program::Claude,
        "PreToolUse",
        &pre("t1", "ls"),
        1,
    );
    apply(
        &mut agent,
        Program::Claude,
        "PreToolUse",
        &pre("t2", "pwd"),
        2,
    );
    apply(
        &mut agent,
        Program::Claude,
        "PostToolUse",
        &pre("t1", "ls"),
        3,
    );
    assert_eq!(
        agent
            .as_ref()
            .unwrap()
            .tool
            .as_ref()
            .map(|t| t.summary.as_str()),
        Some("pwd"),
        "the first tool's end leaves the second running"
    );
    apply(
        &mut agent,
        Program::Claude,
        "PostToolUseFailure",
        &pre("t2", "pwd"),
        4,
    );
    assert_eq!(agent.as_ref().unwrap().tool, None);
}

/// Value: protects=the task tools build the list from PostToolUse alone (TaskCreate's id, then
/// TaskUpdate's status change, a deleted task gone) and TodoWrite replaces it whole;
/// fails_when=a task is added twice, a status change is read from the wrong side, or TodoWrite
/// appends; why_new=#766's todo list is new; seam=none
#[test]
fn the_todo_list_follows_the_task_tools_and_todowrite_replaces_it() {
    let mut agent = None;
    feed(&mut agent, Program::Claude, "SessionStart", 1);
    assert_eq!(
        agent.as_ref().unwrap().todos,
        None,
        "no list until a todo tool"
    );
    // A TaskCreate's PreToolUse has no id yet, and adds nothing.
    apply(
        &mut agent,
        Program::Claude,
        "PreToolUse",
        &json!({"session_id": CLAUDE_SESSION, "tool_name": "TaskCreate",
                "tool_input": {"subject": "Reproduce the flaky login test"}}),
        2,
    );
    assert_eq!(agent.as_ref().unwrap().todos, None);
    feed(&mut agent, Program::Claude, "PostToolUse-TaskCreate", 3);
    let todo = |id: Option<&str>, subject: &str, status: &str, active: Option<&str>| Todo {
        id: id.map(str::to_string),
        subject: subject.into(),
        status: status.into(),
        active_form: active.map(str::to_string),
    };
    assert_eq!(
        agent.as_ref().unwrap().todos.as_ref().unwrap().items,
        [todo(
            Some("1"),
            "Reproduce the flaky login test",
            "pending",
            None
        )]
    );
    feed(&mut agent, Program::Claude, "PostToolUse-TaskUpdate", 4);
    assert_eq!(
        agent.as_ref().unwrap().todos.as_ref().unwrap().items[0].status,
        "in_progress",
        "statusChange's `to`"
    );
    apply(
        &mut agent,
        Program::Claude,
        "PostToolUse",
        &json!({"session_id": CLAUDE_SESSION, "tool_name": "TaskUpdate",
                "tool_input": {"taskId": "1", "status": "deleted"},
                "tool_response": {"statusChange": {"from": "in_progress", "to": "deleted"}}}),
        5,
    );
    assert!(
        agent
            .as_ref()
            .unwrap()
            .todos
            .as_ref()
            .unwrap()
            .items
            .is_empty()
    );

    feed(&mut agent, Program::Claude, "PostToolUse-TaskCreate", 6);
    feed(&mut agent, Program::Claude, "PostToolUse-TodoWrite", 7);
    assert_eq!(
        agent.as_ref().unwrap().todos.as_ref().unwrap().items,
        [
            todo(
                None,
                "Reproduce the flaky login test",
                "completed",
                Some("Reproducing the flaky login test")
            ),
            todo(
                None,
                "Wait for the redirect",
                "in_progress",
                Some("Waiting for the redirect")
            ),
            todo(None, "Run the suite", "pending", Some("Running the suite")),
        ],
        "TodoWrite replaces the list whole"
    );
}

/// Value: protects=a list past the cap keeps its first MAX_TODOS; fails_when=TodoWrite keeps
/// every item; why_new=caps are new; seam=none
#[test]
fn todos_are_capped() {
    let todos: Vec<Value> = (0..MAX_TODOS + 10)
        .map(|i| json!({"content": format!("item {i}"), "status": "pending"}))
        .collect();
    let mut agent = None;
    apply(
        &mut agent,
        Program::Claude,
        "PostToolUse",
        &json!({"session_id": "s", "tool_name": "TodoWrite", "tool_input": {"todos": todos}}),
        1,
    );
    assert_eq!(agent.unwrap().todos.unwrap().items.len(), MAX_TODOS);
}

/// Value: protects=another conversation in the same pane (a new session_id, another program, or a
/// start after an end) starts the data afresh rather than showing the last one's prompt and list;
/// fails_when=the kept data is reused across conversations; why_new=the reducer is new; seam=none
#[test]
fn another_conversation_starts_afresh() {
    let mut agent = None;
    feed(&mut agent, Program::Claude, "UserPromptSubmit", 1);
    feed(&mut agent, Program::Claude, "PostToolUse-TaskCreate", 2);
    apply(
        &mut agent,
        Program::Claude,
        "UserPromptSubmit",
        &json!({"session_id": "another", "prompt": "hello"}),
        3,
    );
    let kept = agent.clone().unwrap();
    assert_eq!(kept.session_id, "another");
    assert_eq!(kept.todos, None);
    assert_eq!(kept.title, None);
    assert_eq!(kept.prompt.as_deref(), Some("hello"));

    feed(&mut agent, Program::Codex, "UserPromptSubmit", 4);
    assert_eq!(agent.as_ref().unwrap().program, Program::Codex);

    feed(&mut agent, Program::Claude, "UserPromptSubmit", 5);
    feed(&mut agent, Program::Claude, "SessionEnd", 6);
    feed(&mut agent, Program::Claude, "SessionStart", 7);
    let kept = agent.unwrap();
    assert!(!kept.ended);
    assert_eq!(
        kept.prompt, None,
        "a start after the end is a new conversation"
    );
}

/// Value: protects=the contract's summary rule: the Bash command, a search's pattern, an edit's or
/// read's path, a fetch's URL, else the tool's name, on one line and cut; fails_when=a tool's
/// summary comes from the wrong field, keeps its line breaks or runs past MAX_TEXT;
/// why_new=the summary rule is new; seam=none
#[test]
fn a_tool_summary_is_one_line_from_the_field_that_says_what_it_does() {
    let cases = [
        (
            "Bash",
            json!({"command": "cargo test\n  --all"}),
            "cargo test   --all",
        ),
        ("Bash", json!({"command": ["git", "status"]}), "git status"),
        (
            "Read",
            json!({"file_path": "/w/a.rs", "limit": 10}),
            "/w/a.rs",
        ),
        (
            "Edit",
            json!({"file_path": "/w/b.rs", "old_string": "x"}),
            "/w/b.rs",
        ),
        (
            "Write",
            json!({"file_path": "/w/c.rs", "content": "y"}),
            "/w/c.rs",
        ),
        (
            "NotebookEdit",
            json!({"notebook_path": "/w/n.ipynb"}),
            "/w/n.ipynb",
        ),
        (
            "Grep",
            json!({"pattern": "fn main", "path": "/w"}),
            "fn main",
        ),
        ("Glob", json!({"pattern": "**/*.rs"}), "**/*.rs"),
        (
            "WebFetch",
            json!({"url": "https://example.com", "prompt": "p"}),
            "https://example.com",
        ),
        (
            "WebSearch",
            json!({"query": "rust serde default"}),
            "rust serde default",
        ),
        ("Task", json!({"description": "d", "prompt": "p"}), "Task"),
        (
            "mcp__github__issue_read",
            json!({}),
            "mcp__github__issue_read",
        ),
        (
            "apply_patch",
            json!({"input": "*** Begin Patch\n*** Add File: new.txt\n+hi\n"}),
            "new.txt",
        ),
    ];
    for (name, input, expected) in cases {
        assert_eq!(summary(name, &input), expected, "{name} {input}");
    }
    let long = "x".repeat(MAX_TEXT * 2);
    assert_eq!(summary("Bash", &json!({"command": long})).len(), MAX_TEXT);
}

/// Value: protects=hook text is sanitised as a program status message is: no direction overrides
/// or escapes reach the app; fails_when=a prompt or title is kept raw; why_new=hook text is new
/// input from outside; seam=none
#[test]
fn hook_text_is_sanitised() {
    let mut agent = None;
    apply(
        &mut agent,
        Program::Claude,
        "UserPromptSubmit",
        &json!({"session_id": "s", "prompt": "a\u{202E}b\u{1b}[31mc", "session_title": "t\u{200B}"}),
        1,
    );
    let kept = agent.unwrap();
    assert_eq!(kept.prompt.as_deref(), Some("ab [31mc"));
    assert_eq!(kept.title.as_deref(), Some("t"));
}

/// Value: protects=the folder an ended conversation resumes in (#772): every event's `cwd`, the
/// latest one kept, sanitised, an empty or missing one leaving the kept folder, and the folder
/// carried by a hand-off's serialization; fails_when=the first cwd sticks, an event without one
/// clears it, control text reaches the app, or a hand-off drops it; why_new=the app resumed in
/// the terminal's start folder; seam=none
#[test]
fn the_latest_cwd_is_kept_and_carried() {
    let mut agent = None;
    feed(&mut agent, Program::Claude, "SessionStart", 1);
    assert_eq!(agent.as_ref().unwrap().cwd.as_deref(), Some("/work/app"));
    let report = |agent: &mut Option<Agent>, payload: Value, at: u64| {
        apply(agent, Program::Claude, "Stop", &payload, at);
    };
    report(
        &mut agent,
        json!({"session_id": CLAUDE_SESSION, "cwd": "/work/app/sub\u{1b}[31m"}),
        2,
    );
    assert_eq!(
        agent.as_ref().unwrap().cwd.as_deref(),
        Some("/work/app/sub [31m")
    );
    report(
        &mut agent,
        json!({"session_id": CLAUDE_SESSION, "cwd": ""}),
        3,
    );
    report(
        &mut agent,
        json!({"session_id": CLAUDE_SESSION, "cwd": 7}),
        4,
    );
    report(&mut agent, json!({"session_id": CLAUDE_SESSION}), 5);
    let kept = agent.clone().unwrap();
    assert_eq!(
        kept.cwd.as_deref(),
        Some("/work/app/sub [31m"),
        "nothing clears it"
    );
    let carried: Agent =
        serde_json::from_value(serde_json::to_value(&kept).unwrap()).expect("it reads back");
    assert_eq!(carried, kept, "a hand-off keeps it");
    // Negative control: a hand-off from a daemon that kept no cwd still reads.
    let older: Agent =
        serde_json::from_value(json!({"program": "claude", "sessionId": CLAUDE_SESSION})).unwrap();
    assert_eq!(older.cwd, None);
    // A new conversation starts without the old one's folder until it reports its own.
    report(&mut agent, json!({"session_id": "another"}), 6);
    assert_eq!(agent.unwrap().cwd, None);
}

/// Value: protects=the agent's wire shape: camelCased, every top-level field present (null for
/// none), a subagent's `type`, and the optional nested fields left out; fails_when=a field is
/// renamed or a skipped one is sent; why_new=the app decodes this; seam=none
#[test]
fn the_agent_serializes_camelcased() {
    let mut agent = None;
    feed(&mut agent, Program::Claude, "SessionStart", 1);
    feed(&mut agent, Program::Claude, "SubagentStart", 2);
    feed(&mut agent, Program::Claude, "PostToolUse-TaskCreate", 3);
    assert_eq!(
        serde_json::to_value(agent.unwrap()).unwrap(),
        json!({
            "program": "claude",
            "sessionId": CLAUDE_SESSION,
            "transcriptPath": "/home/dev/.claude/projects/-work-app/4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b.jsonl",
            "cwd": "/work/app",
            "title": "Fix the flaky login test",
            "prompt": null,
            "tool": null,
            "subagents": [{"id": "a7c3e9f1", "type": "Explore"}],
            "todos": {"items": [{"id": "1", "subject": "Reproduce the flaky login test", "status": "pending"}]},
            "reportedAt": 3,
            "ended": false,
        })
    );
}

// MARK: - pi and oh-my-pi

const PI_SESSION: &str = "0196fdb1-1111-7000-8000-aaaaaaaaaaaa";

/// An event as Workroom's extension for pi and oh-my-pi writes it (`pi-extension/workroom.ts`):
/// a Claude Code hook's input, with `more` beside what every event carries.
fn pi_event(event: &str, more: Value) -> Value {
    let mut payload = json!({
        "hook_event_name": event,
        "session_id": PI_SESSION,
        "transcript_path": "/home/dev/.pi/agent/sessions/--work-app--/2026-12-01_x.jsonl",
        "cwd": "/work/app",
        "session_title": "Fix the flaky login test",
    });
    for (key, value) in more.as_object().unwrap() {
        payload[key] = value.clone();
    }
    payload
}

/// Value: protects=an unwritten Pi session has no resume target; fails_when=the startup
/// path survives exit; why_new=Pi can allocate a path before it writes a file; seam=none
#[test]
fn an_unsaved_session_ends_without_a_resume_target() {
    let mut agent = None;
    for (event, more) in [
        ("SessionStart", json!({})),
        ("SessionEnd", json!({"transcript_path": null})),
    ] {
        apply(&mut agent, Program::Pi, event, &pi_event(event, more), 1);
    }
    let kept = agent.unwrap();
    assert_eq!(kept.session_id, PI_SESSION);
    assert!(kept.ended && kept.transcript_path.is_none());
}

/// Value: protects=each event the extension sends for pi or oh-my-pi fills the field Claude
/// Code's fills (title, prompt, the tool and its summary while it runs, cleared at its end, its
/// failure and at Stop, ended at SessionEnd), under its own program; fails_when=pi's lowercase
/// `bash` loses its command as the summary, a path-taking tool its path, a failed tool stays
/// running, or the program kept is not the one that reported; why_new=pi and oh-my-pi are new
/// programs; seam=none
#[test]
fn each_pi_event_keeps_what_claude_codes_does() {
    fn send(
        agent: &mut Option<Agent>,
        program: Program,
        event: &str,
        more: serde_json::Value,
        now: u64,
    ) -> bool {
        apply(agent, program, event, &pi_event(event, more), now)
    }
    let none = || json!({});
    let ends = |id: &str, name: &str| json!({"tool_name": name, "tool_use_id": id});
    for program in [Program::Pi, Program::Omp] {
        let mut agent = None;
        assert!(send(&mut agent, program, "SessionStart", none(), 1));
        let prompt = json!({"prompt": "make the login test pass"});
        assert!(send(&mut agent, program, "UserPromptSubmit", prompt, 2));
        let bash = json!({
            "tool_name": "bash", "tool_use_id": "call_1",
            "tool_input": {"command": "npm test -- login"},
        });
        assert!(send(&mut agent, program, "PreToolUse", bash, 3));
        let kept = agent.clone().unwrap();
        assert_eq!(kept.program, program);
        assert_eq!(kept.session_id, PI_SESSION);
        assert_eq!(kept.cwd.as_deref(), Some("/work/app"));
        assert_eq!(kept.title.as_deref(), Some("Fix the flaky login test"));
        assert_eq!(kept.prompt.as_deref(), Some("make the login test pass"));
        let tool = kept.tool.unwrap();
        assert_eq!((tool.name.as_str(), tool.at), ("bash", 3));
        assert_eq!(tool.summary, "npm test -- login");

        // Another call's end leaves the running one; its own ends it.
        send(
            &mut agent,
            program,
            "PostToolUse",
            ends("call_0", "bash"),
            4,
        );
        assert!(agent.as_ref().unwrap().tool.is_some());
        send(
            &mut agent,
            program,
            "PostToolUse",
            ends("call_1", "bash"),
            5,
        );
        assert!(agent.as_ref().unwrap().tool.is_none());

        let edit = json!({
            "tool_name": "edit", "tool_use_id": "call_2",
            "tool_input": {"path": "src/login.ts", "oldText": "a", "newText": "b"},
        });
        send(&mut agent, program, "PreToolUse", edit, 6);
        assert_eq!(
            agent.as_ref().unwrap().tool.as_ref().unwrap().summary,
            "src/login.ts"
        );
        let failed = ends("call_2", "edit");
        send(&mut agent, program, "PostToolUseFailure", failed, 7);
        assert!(agent.as_ref().unwrap().tool.is_none());

        let read = json!({"tool_name": "read", "tool_use_id": "call_3", "tool_input": {}});
        send(&mut agent, program, "PreToolUse", read, 8);
        send(&mut agent, program, "Stop", none(), 9);
        assert!(agent.as_ref().unwrap().tool.is_none());
        send(&mut agent, program, "SessionEnd", none(), 10);
        let kept = agent.unwrap();
        assert!(kept.ended);
        assert!(kept.transcript_path.is_some());
        assert_eq!(kept.reported_at, 10);
    }
}

/// Value: protects=the four programs' names read back as themselves, on the wire and in the CLI,
/// only pi and oh-my-pi report through the extension, and only pi's requests are never held;
/// fails_when=a program is added to the enum without its name, a name stops parsing, the wire
/// name differs from the CLI's, Claude Code's, Codex's or oh-my-pi's requests stop being held, or
/// pi, which asks for nothing, is held for; why_new=pi and oh-my-pi are new programs; seam=none
#[test]
fn every_program_is_named_as_it_is_read() {
    assert_eq!(Program::ALL.map(Program::name), Program::NAMES);
    for program in Program::ALL {
        assert_eq!(Program::named(program.name()), Some(program));
        assert_eq!(
            serde_json::to_value(program).unwrap(),
            json!(program.name())
        );
        assert!(Program::NAMES_SAID.contains(program.name()));
        assert_eq!(
            program.extends(),
            matches!(program, Program::Pi | Program::Omp)
        );
        assert_eq!(program.holds(), program != Program::Pi);
    }
    assert_eq!(Program::named("Pi"), None);
    let home = Path::new("/h");
    assert_eq!(Program::Pi.default_profile(home), Path::new("/h/.pi/agent"));
    assert_eq!(
        Program::Omp.default_profile(home),
        Path::new("/h/.omp/agent")
    );
    assert_eq!(Program::Pi.variable(), Program::Omp.variable());
}
