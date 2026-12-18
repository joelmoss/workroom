use super::*;
use crate::terminal::program_status::{Event, Kind as RecordKind, Report, State, Store};

/// A recorded hook input (`testdata/coding-agent-hooks/<program>/<name>.json`).
fn input(name: &str) -> Value {
    let text = match name {
        "bash" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-Bash.json"
        ),
        "edit" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-Edit.json"
        ),
        "touch" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-touch.json"
        ),
        "question" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-AskUserQuestion.json"
        ),
        "question-ran" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUse-AskUserQuestion.json"
        ),
        "no-suggestions" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest.json"
        ),
        "codex" => {
            include_str!(
                "../../../../../../../testdata/coding-agent-hooks/codex/PermissionRequest.json"
            )
        }
        "codex-start" => {
            include_str!("../../../../../../../testdata/coding-agent-hooks/codex/SessionStart.json")
        }
        // Constructed from spike 3's Bash payload's shape, not recorded: Claude's prefix and
        // `domain:` rules, and an exact rule for a command over two lines.
        "prefix" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-Bash-prefix-constructed.json"
        ),
        "domain" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-WebFetch-domain-constructed.json"
        ),
        "exact" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PermissionRequest-Bash-exact-constructed.json"
        ),
        // `bash`'s command as Claude Code reports it failing: Claude Code's documented
        // `PostToolUseFailure` input (`tool_input`, `tool_use_id`, `error`, `is_interrupt`).
        "bash-failed" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/claude/PostToolUseFailure-Bash-constructed.json"
        ),
        // As Workroom's extension writes an approval oh-my-pi asks for: constructed from oh-my-pi
        // 19.4.9's `tool_approval_requested` event and its dialog's text for `bash`, not recorded.
        "omp" => include_str!(
            "../../../../../../../testdata/coding-agent-hooks/omp/PermissionRequest-bash-constructed.json"
        ),
        _ => unreachable!("no fixture {name}"),
    };
    serde_json::from_str(text).expect("a fixture")
}

const NOW: u64 = 1_795_780_800_000;

fn held(program: Program, name: &str) -> Held {
    request(
        program,
        &input(name),
        format!("h-{name}"),
        NOW,
        NOW + 595_000,
    )
    .expect("a request")
}

fn blocked() -> Event {
    Event::Report(Report {
        id: String::new(),
        state: State::Blocked,
        kind: RecordKind::Permission,
        progress: -1,
        app: "claude-code".into(),
        title: String::new(),
        message: String::new(),
    })
}

fn working() -> Event {
    Event::Report(Report {
        state: State::Working,
        kind: RecordKind::None,
        ..match blocked() {
            Event::Report(report) => report,
            _ => unreachable!(),
        }
    })
}

fn event(store: &Store) -> Value {
    let boot = crate::terminal::session::SessionId([1; 16]);
    serde_json::from_slice(&store.event(boot, boot, NOW)).unwrap()
}

/// Value: protects=the third button says what it does, from Claude's own suggestions: addRules
/// is Always allow, setMode acceptEdits (with or without addDirectories) Allow all edits, none or
/// any other shape nothing, and Codex always Always allow; fails_when=Always allow is offered for
/// a shape whose decision would widen what was asked, or Allow all edits is called Always allow;
/// why_new=#770; seam=testdata/coding-agent-hooks (spike 3's payloads)
#[test]
fn always_allow_is_labelled_by_what_it_does() {
    assert_eq!(
        held(Program::Claude, "bash").always_label,
        Some(ALWAYS_ALLOW)
    );
    assert_eq!(
        held(Program::Claude, "edit").always_label,
        Some(ALLOW_ALL_EDITS)
    );
    assert_eq!(
        held(Program::Claude, "touch").always_label,
        Some(ALLOW_ALL_EDITS)
    );
    assert_eq!(held(Program::Claude, "no-suggestions").always_label, None);
    assert_eq!(held(Program::Claude, "question").always_label, None);
    assert_eq!(
        held(Program::Codex, "codex").always_label,
        Some(ALWAYS_ALLOW)
    );

    // Shapes the spike never saw are not offered.
    let label = |suggestions: &[Value]| always(suggestions, "Bash", &json!({"command": "ls"}));
    let rule = json!({"toolName": "Bash", "ruleContent": "ls"});
    let deny_rules = [json!({"type": "addRules", "rules": [rule], "behavior": "deny"})];
    assert_eq!(label(&deny_rules), None);
    let mixed = [
        json!({"type": "addRules", "rules": [rule], "behavior": "allow"}),
        json!({"type": "setMode", "mode": "acceptEdits"}),
    ];
    assert_eq!(label(&mixed), None);
    assert_eq!(
        label(&[json!({"type": "setMode", "mode": "bypassPermissions"})]),
        None
    );
    assert_eq!(
        label(&[json!({"type": "addDirectories", "directories": []})]),
        None
    );
    assert_eq!(
        label(&[json!({"type": "addRules", "rules": [], "behavior": "allow"})]),
        None,
        "rules that allow nothing are no Always allow"
    );
    assert_eq!(
        label(&[
            json!({"type": "addRules", "rules": [{"ruleContent": "ls"}], "behavior": "allow"})
        ]),
        None,
        "a rule naming no tool"
    );
}

/// Value: protects=Always allow never suggests it covers less than it does: `alwaysScope` is null
/// only when every rule is exactly this request (Claude's Bash rule that is the command), and
/// otherwise the rules as Claude writes them: a prefix (`Bash(git commit:*)`), a `domain:`, a
/// whole tool, another tool's rule, a command with a `*`; Allow all edits covers every edit this
/// session, with the directories it adds; Codex's own rule is exact; a list too long for the cap
/// is counted, never cut silently; fails_when=a wider rule is shown as plain Always allow, the
/// scope drops a rule unsaid, or an exact rule gets a scope; why_new=#770 review item 1;
/// seam=testdata/coding-agent-hooks (the prefix, domain and exact fixtures are constructed from
/// spike 3's payload shapes)
#[test]
fn always_allow_says_what_it_covers() {
    let scope = |name: &str| held(Program::Claude, name).always_scope;
    assert_eq!(scope("bash"), None, "the recorded exact-command rule");
    assert_eq!(scope("exact"), None, "an exact rule over two lines");
    assert_eq!(scope("prefix").as_deref(), Some("Bash(git commit:*)"));
    let domain = held(Program::Claude, "domain");
    assert_eq!(domain.always_label, Some(ALWAYS_ALLOW));
    assert_eq!(
        domain.always_scope.as_deref(),
        Some("WebFetch(domain:example.com)")
    );
    assert_eq!(scope("edit").as_deref(), Some(EVERY_EDIT));
    assert_eq!(
        scope("touch").as_deref(),
        Some("every edit this session; access to /work/app")
    );
    assert_eq!(held(Program::Codex, "codex").always_scope, None);
    assert_eq!(held(Program::Claude, "question").always_scope, None);

    let rules = |rules: Value| {
        always(
            &[json!({"type": "addRules", "rules": rules, "behavior": "allow"})],
            "Bash",
            &json!({"command": "rm -rf build/*"}),
        )
        .map(|(_, scope)| scope)
    };
    assert_eq!(
        rules(json!([{"toolName": "Bash", "ruleContent": "rm -rf build/*"}])),
        Some(Some("Bash(rm -rf build/*)".into())),
        "a `*` may be read as a pattern"
    );
    assert_eq!(
        rules(json!([{"toolName": "Bash"}])),
        Some(Some("Bash".into())),
        "a whole tool"
    );
    assert_eq!(
        rules(json!([
            {"toolName": "Bash", "ruleContent": "rm -rf build/*"},
            {"toolName": "Read", "ruleContent": "/work/**"},
        ])),
        Some(Some("Bash(rm -rf build/*), Read(/work/**)".into()))
    );
    let exact_and_wider = always(
        &[json!({"type": "addRules", "behavior": "allow", "rules": [
            {"toolName": "Bash", "ruleContent": "ls"},
            {"toolName": "Bash", "ruleContent": "ls:*"},
        ]})],
        "Bash",
        &json!({"command": "ls"}),
    );
    assert_eq!(
        exact_and_wider,
        Some((ALWAYS_ALLOW, Some("Bash(ls), Bash(ls:*)".into())))
    );
    assert_eq!(
        always(
            &[json!({"type": "addRules", "behavior": "allow", "rules": [
                {"toolName": "Bash", "ruleContent": "ls"},
            ]})],
            "Edit",
            &json!({"command": "ls"}),
        ),
        Some((ALWAYS_ALLOW, Some("Bash(ls)".into()))),
        "a rule for another tool than the request's"
    );

    // Too many rules for the cap: the rest counted, never dropped unsaid.
    let many: Vec<Value> = (0..200)
        .map(|n| json!({"toolName": "Bash", "ruleContent": format!("command-number-{n}:*")}))
        .collect();
    let (_, shown) = always(
        &[json!({"type": "addRules", "behavior": "allow", "rules": many})],
        "Bash",
        &json!({"command": "ls"}),
    )
    .unwrap();
    let shown = shown.unwrap();
    assert!(shown.len() <= MAX_SCOPE, "{}", shown.len());
    let listed = shown.matches("Bash(").count();
    assert!(
        shown.ends_with(&format!(", and {} more", 200 - listed)),
        "{shown}"
    );
    // One rule too long alone is cut, and says so.
    let long = always(
        &[json!({"type": "addRules", "behavior": "allow", "rules": [
            {"toolName": "Bash", "ruleContent": format!("{}:*", "x".repeat(MAX_SCOPE))},
        ]})],
        "Bash",
        &json!({"command": "ls"}),
    )
    .unwrap()
    .1
    .unwrap();
    assert!(
        long.ends_with('…') && long.len() <= MAX_SCOPE,
        "{}",
        long.len()
    );
}

/// Value: protects=a held request carries its full text for the app to show: a Bash command whole
/// with its line breaks (the summary folds them), up to 16 KiB and flagged when cut on a
/// character boundary; an edit's path and strings; a write's content; a patch; another tool's
/// input as JSON; none for a question; invisible characters still dropped; fails_when=a long
/// command shows only its first 512 bytes with no sign it was cut, a script reads as one line,
/// an edit shows only its path, or a cut splits a character; why_new=#770 review item 2;
/// seam=testdata/coding-agent-hooks
#[test]
fn a_held_request_carries_its_full_text() {
    let exact = held(Program::Claude, "exact");
    assert_eq!(
        exact.detail,
        Some(Detail {
            text: "npm ci &&\n  npm test -- --reporter=dot".into(),
            truncated: false
        })
    );
    assert!(!exact.summary.contains('\n'), "the summary stays one line");
    assert_eq!(
        held(Program::Claude, "edit").detail.unwrap().text,
        "/work/app/edit-me.txt\n\nReplace:\nhi\n\nWith:\nbye"
    );
    assert_eq!(held(Program::Claude, "question").detail, None);
    let fetch = held(Program::Claude, "domain").detail.unwrap().text;
    assert!(
        fetch.contains("\"prompt\": \"What does the API's login endpoint return?\""),
        "{fetch}"
    );

    let long = format!("echo {}\u{202e}", "é".repeat(MAX_DETAIL));
    let cut = detail("Bash", &json!({"command": long})).unwrap();
    assert!(cut.truncated);
    assert!(cut.text.len() <= MAX_DETAIL && cut.text.len() > MAX_DETAIL - 2);
    assert!(cut.text.starts_with("echo é"));
    let bidi = detail_text(
        "Bash",
        json!({"command": "echo ok\u{202e}\r\nrm -rf ~\x07"}),
    );
    assert_eq!(bidi, "echo ok \nrm -rf ~ ");
    assert_eq!(
        detail_text(
            "Write",
            json!({"file_path": "/work/a.txt", "content": "one\ntwo"})
        ),
        "/work/a.txt\n\none\ntwo"
    );
    let patch = "*** Begin Patch\n*** Update File: a.rs\n@@\n-old\n+new\n*** End Patch";
    assert_eq!(detail_text("apply_patch", json!({"input": patch})), patch);
    assert_eq!(
        detail_text(
            "local_shell",
            json!({"command": ["git", "push", "--force"]})
        ),
        "git push --force"
    );
    assert_eq!(detail("mcp__db__query", &json!({})), None);
}

fn detail_text(tool: &str, input: Value) -> String {
    detail(tool, &input).expect("a detail").text
}

/// Value: protects=a PostToolUse is matched by digest of each field the held input has, whatever
/// order its keys arrive in, and a field added (a question's `answers`) still matches while one
/// changed doesn't; fails_when=key order or an added field stops the held tool's end releasing
/// its hold, or a changed field releases it; why_new=#770 review item 6; seam=none
#[test]
fn a_post_tool_use_is_matched_by_digest() {
    let payload = json!({
        "tool_name": "Edit", "session_id": "s",
        "tool_input": {"file_path": "/a", "old_string": "x", "new_string": "y"},
    });
    let held = request(Program::Claude, &payload, "h".into(), NOW, NOW + 1).unwrap();
    let reordered: Value = serde_json::from_str(
        r#"{"tool_name":"Edit","session_id":"s","tool_input":{"new_string":"y","old_string":"x","file_path":"/a","replace_all":false}}"#,
    )
    .unwrap();
    assert!(ran(&held, &reordered));
    let mut changed = reordered.clone();
    changed["tool_input"]["new_string"] = json!("z");
    assert!(!ran(&held, &changed));
    let mut missing = reordered.clone();
    missing["tool_input"]
        .as_object_mut()
        .unwrap()
        .remove("file_path");
    assert!(!ran(&held, &missing));
}

/// Value: protects=each answer builds the decision the program reads: allow, deny with a message,
/// Claude's Always allow as its own suggestions for this session only, Codex's as a plain allow
/// and a rule, a question's option as the input with `answers`; and answers it doesn't offer are
/// refused; fails_when=Always allow sends `localSettings` (written to the user's file), a
/// question is answered with a sanitised label, or an option is accepted on a permission;
/// why_new=#770; seam=testdata/coding-agent-hooks
#[test]
fn each_answer_builds_the_programs_decision() {
    let bash = held(Program::Claude, "bash");
    assert_eq!(
        decision(&bash, Answer::Allow).unwrap(),
        (json!({"behavior": "allow"}), None)
    );
    assert_eq!(
        decision(&bash, Answer::Deny).unwrap().0,
        json!({"behavior": "deny", "message": DENIED})
    );
    assert_eq!(
        decision(&bash, Answer::Always).unwrap(),
        (
            json!({"behavior": "allow", "updatedPermissions": [{
                "type": "addRules",
                "rules": [{"toolName": "Bash", "ruleContent": "python3 -c 'print(41+1)'"}],
                "behavior": "allow",
                "destination": "session",
            }]}),
            None
        )
    );
    assert_eq!(decision(&bash, Answer::Option(0)), Err("unsupported"));
    let plain = held(Program::Claude, "no-suggestions");
    assert_eq!(decision(&plain, Answer::Always), Err("unsupported"));

    let codex = held(Program::Codex, "codex");
    let (allowed, rule) = decision(&codex, Answer::Always).unwrap();
    assert_eq!(allowed, json!({"behavior": "allow"}));
    assert_eq!(rule, Rule::of(&input("codex")));

    let question = held(Program::Claude, "question");
    assert_eq!(question.kind, Kind::Question);
    assert!(question.answerable);
    assert_eq!(question.summary, "Which colour should the button be?");
    assert_eq!(question.options.len(), 3);
    assert_eq!(question.options[2].label, "Blue");
    let (answered, _) = decision(&question, Answer::Option(2)).unwrap();
    let mut expected = input("question")["tool_input"].clone();
    expected["answers"] = json!({"Which colour should the button be?": "Blue"});
    assert_eq!(
        answered,
        json!({"behavior": "allow", "updatedInput": expected})
    );
    assert_eq!(decision(&question, Answer::Option(3)), Err("unsupported"));
    assert_eq!(decision(&question, Answer::Allow), Err("unsupported"));
    assert_eq!(decision(&question, Answer::Always), Err("unsupported"));
    assert!(decision(&question, Answer::Deny).is_ok());

    assert_eq!(Answer::parse(&json!("allow")), Some(Answer::Allow));
    assert_eq!(
        Answer::parse(&json!({"option": 1})),
        Some(Answer::Option(1))
    );
    assert_eq!(Answer::parse(&json!({"option": -1})), None);
    assert_eq!(Answer::parse(&json!("yes")), None);
}

/// Value: protects=several questions or a multiple choice are held for the terminal to answer,
/// with no option Workroom could send; fails_when=Workroom answers only the first of several
/// questions, or one choice of a multiSelect; why_new=#770; seam=none
#[test]
fn several_questions_or_a_multiple_choice_are_not_answerable() {
    let mut several = input("question");
    let first = several["tool_input"]["questions"][0].clone();
    several["tool_input"]["questions"] = json!([first.clone(), first.clone()]);
    let held = request(Program::Claude, &several, "h".into(), NOW, NOW + 1).unwrap();
    assert!(!held.answerable);
    assert_eq!(
        held.options.len(),
        3,
        "the first question's options are shown"
    );
    assert_eq!(decision(&held, Answer::Option(0)), Err("unsupported"));

    let mut multiple = input("question");
    multiple["tool_input"]["questions"][0]["multiSelect"] = json!(true);
    let held = request(Program::Claude, &multiple, "h".into(), NOW, NOW + 1).unwrap();
    assert!(!held.answerable);
}

/// Value: protects=a held request is in the status event and makes its session need the user,
/// whatever the records say, and an answer goes to its hook once: the first wins, a second (or one
/// for another request) is stale, and an answer it doesn't offer leaves it held;
/// fails_when=a second Mac's click overrides the first, a stale id answers a newer request, or a
/// refused answer drops the hold; why_new=#770; seam=none
#[test]
fn the_first_answer_wins_and_the_next_is_stale() {
    let mut store = Store::default();
    store.apply(working(), 10);
    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    assert_eq!(
        store.commit_at(NOW),
        Some(true),
        "a hold skips the throttle"
    );
    assert_eq!(store.changed_at(), NOW, "a hold starting changes the state");
    let wire = event(&store);
    assert_eq!(
        wire["held"],
        json!({
            "id": "h-bash", "program": "claude",
            "sessionId": "1eff92cf-6ff8-4d36-8c51-7521d2ade05b", "tool": "Bash",
            "summary": "python3 -c 'print(41+1)'", "kind": "permission", "options": [],
            "answerable": true, "alwaysLabel": "Always allow", "alwaysScope": null,
            "detail": {"text": "python3 -c 'print(41+1)'", "truncated": false},
            "at": NOW, "deadline": NOW + 595_000,
        })
    );
    let agent = store.coding_agent().unwrap();
    assert_eq!(agent.state, State::Blocked, "records say working");
    assert!(agent.waiting_on_user);

    assert_eq!(store.answer("h-other", Answer::Allow), Err("stale"));
    assert_eq!(
        store.answer("h-bash", Answer::Option(0)),
        Err("unsupported")
    );
    assert!(store.held().is_some(), "a refused answer leaves it held");
    assert_eq!(store.answer("h-bash", Answer::Deny), Ok(()));
    assert_eq!(store.answer("h-bash", Answer::Allow), Err("stale"));
    assert_eq!(
        slot.outcome(),
        Some(Some(json!({"behavior": "deny", "message": DENIED})))
    );
    store.commit_at(NOW + 5);
    assert_eq!(event(&store)["held"], Value::Null);
    assert_eq!(
        store.changed_at(),
        NOW + 5,
        "a hold ending changes the state"
    );
    assert!(!store.coding_agent().unwrap().waiting_on_user);
}

/// Value: protects=an answer racing the deadline: whichever ends the hold first decides, and the
/// other changes nothing (the deadline after an answer keeps the answer; an answer after the
/// deadline is stale); and the hook's connection closing ends it so a later answer is stale too;
/// fails_when=the hook is handed two outcomes, or a click after the deadline reports success;
/// why_new=#770; seam=none
#[test]
fn an_answer_racing_the_deadline_has_one_winner() {
    let mut store = Store::default();
    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    // The deadline first: the hold's thread ends it with no decision.
    assert!(store.end_hold(Some("h-bash"), None));
    assert_eq!(store.answer("h-bash", Answer::Allow), Err("stale"));
    assert_eq!(slot.outcome(), Some(None));

    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    assert_eq!(store.answer("h-bash", Answer::Allow), Ok(()));
    // The deadline's end after it finds nothing to end.
    assert!(!store.end_hold(Some("h-bash"), None));
    assert_eq!(slot.outcome(), Some(Some(json!({"behavior": "allow"}))));

    // The hook's connection closed: its slot ended outside the store, which still shows it
    // until the hold's thread takes it; an answer meanwhile is stale.
    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    assert!(slot.finish(None));
    assert_eq!(store.answer("h-bash", Answer::Allow), Err("stale"));
    assert!(store.held().is_none());
}

/// Value: protects=the release paths the store sees: the terminal's answer (status leaves blocked
/// after the hold started, but a hold started while the program was still working waits for it to
/// block), the held tool's PostToolUse or PostToolUseFailure (a question's carries `answers`;
/// another tool's or another input's doesn't release), a newer request replacing it, the app's
/// release and Clear Status; fails_when=a hold started under working is released at once, or one
/// answered in the terminal keeps its buttons; why_new=#770, #846 (a failed run);
/// seam=testdata/coding-agent-hooks
#[test]
fn the_terminal_answering_releases_the_hold() {
    // Held while the program still reports working (spike 3: blocked comes 60–90 ms later).
    let mut store = Store::default();
    store.apply(working(), 10);
    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    store.commit_at(NOW);
    store.apply(working(), 10);
    store.commit_at(NOW);
    assert!(
        store.held().is_some(),
        "working before blocking is no answer"
    );
    store.apply(blocked(), 10);
    store.commit_at(NOW);
    assert!(store.held().is_some());
    store.apply(working(), 10);
    store.commit_at(NOW);
    assert!(
        store.held().is_none(),
        "leaving blocked is the terminal's answer"
    );
    assert_eq!(slot.outcome(), Some(None));

    // Held while already blocked: leaving it releases, here by the program's exit.
    store.apply(blocked(), 10);
    store.hold(held(Program::Claude, "bash"));
    store.commit_at(NOW);
    store.drop_on_exit();
    store.commit_at(NOW);
    assert!(store.held().is_none());

    // The held tool ran. A question's PostToolUse adds `answers` to its input.
    let request = held(Program::Claude, "question");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    let mut other = input("question-ran");
    other["tool_input"]["questions"][0]["question"] = json!("Another?");
    store.hook(Program::Claude, "PostToolUse", &other, NOW);
    assert!(store.held().is_some(), "another question's end");
    store.hook(Program::Claude, "PostToolUse", &input("question-ran"), NOW);
    assert!(store.held().is_none());
    assert_eq!(slot.outcome(), Some(None));

    // The held tool ran and failed: Claude Code sends `PostToolUseFailure` in place of
    // `PostToolUse` (#846).
    let request = held(Program::Claude, "bash");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    let mut other = input("bash-failed");
    other["tool_input"]["command"] = json!("ls");
    store.hook(Program::Claude, "PostToolUseFailure", &other, NOW);
    assert!(store.held().is_some(), "another command's failure");
    store.hook(
        Program::Claude,
        "PostToolUseFailure",
        &input("bash-failed"),
        NOW,
    );
    assert!(store.held().is_none(), "the held command's failure");
    assert_eq!(slot.outcome(), Some(None));

    // A newer request replaces it, the older given no decision.
    let first = held(Program::Claude, "bash");
    let slot = Arc::clone(&first.slot);
    store.hold(first);
    let mut second = held(Program::Claude, "edit");
    second.id = "h-second".into();
    store.hold(second);
    assert_eq!(slot.outcome(), Some(None));
    assert_eq!(store.held().map(|held| held.id.as_str()), Some("h-second"));

    // The app's release, and Clear Status while blocked. Held for the conversation the agent
    // data follows now (the recordings come from several), whose records speak for it.
    assert!(store.end_hold(None, None));
    store.apply(blocked(), 10);
    let mut request = held(Program::Claude, "bash");
    request.session_id = store.agent().map(|agent| agent.session_id.clone());
    store.hold(request);
    store.commit_at(NOW);
    store.clear_all();
    store.commit_at(NOW);
    assert!(store.held().is_none());
}

/// Value: protects=a PostToolUse is matched against the input as the hook cut it, so a long
/// command's end still releases its hold, while the hold keeps the input whole for its decision;
/// fails_when=the comparison uses the uncut input (a long command never releases) or the cut one
/// is what a question's answer or a rule is built from; why_new=#770; seam=none
#[test]
fn a_long_input_is_matched_as_the_hook_cut_it() {
    let long = "x".repeat(MAX_STRING + 10);
    let payload = json!({"tool_name": "Bash", "session_id": "s", "tool_input": {"command": long}});
    let held = request(Program::Codex, &payload, "h".into(), NOW, NOW + 1).unwrap();
    assert_eq!(
        held.input["command"].as_str().unwrap().len(),
        MAX_STRING + 10
    );
    let mut ran = payload.clone();
    cut_strings(&mut ran);
    assert!(super::ran(&held, &ran));
    let mut other = ran.clone();
    other["tool_input"]["command"] = json!("ls");
    assert!(!super::ran(&held, &other));
}

/// Value: protects=Codex's Always allow allows only the same conversation's same tool with an
/// identical input, kept by the store, carried by a hand-off and never sent; fails_when=a rule
/// allows a different command or another conversation's, or a hand-off forgets it;
/// why_new=#770; seam=testdata/coding-agent-hooks/codex
#[test]
fn a_codex_rule_allows_only_the_same_request() {
    let mut store = Store::default();
    let codex = input("codex");
    assert!(!store.allowed_by_rule(&codex));
    store.hold(held(Program::Codex, "codex"));
    assert_eq!(store.answer("h-codex", Answer::Always), Ok(()));
    assert!(store.allowed_by_rule(&codex));
    let mut other = codex.clone();
    other["tool_input"]["command"] = json!("npm install --save-dev shellcheck --force");
    assert!(!store.allowed_by_rule(&other));
    let mut elsewhere = codex.clone();
    elsewhere["session_id"] = json!("another conversation");
    assert!(!store.allowed_by_rule(&elsewhere));
    let mut tool = codex.clone();
    tool["tool_name"] = json!("apply_patch");
    assert!(!store.allowed_by_rule(&tool));

    assert!(
        !String::from_utf8(store.event(
            crate::terminal::session::SessionId([1; 16]),
            crate::terminal::session::SessionId([1; 16]),
            NOW,
        ))
        .unwrap()
        .contains("shellcheck"),
        "a rule is never sent"
    );
    let handed: Store = serde_json::from_str(&serde_json::to_string(&store).unwrap()).unwrap();
    assert!(
        handed.allowed_by_rule(&codex),
        "a hand-off carries the rule"
    );

    // A hold is never carried.
    store.hold(held(Program::Codex, "codex"));
    let handed: Store = serde_json::from_str(&serde_json::to_string(&store).unwrap()).unwrap();
    assert!(handed.held().is_none());

    let mut rules = Vec::new();
    for n in 0..=MAX_RULES {
        let mut payload = codex.clone();
        payload["tool_input"]["command"] = json!(format!("echo {n}"));
        keep(&mut rules, Rule::of(&payload).unwrap());
    }
    assert_eq!(rules.len(), MAX_RULES, "the oldest goes past the cap");
}

/// Value: protects=Codex's Always allow ends with its conversation: its `SessionEnd`, its
/// `SessionStart` again (a resume; Codex sends no `SessionEnd`), another conversation taken up
/// (`/new`), and the Labs switch turning off (`release {all: true}`, which also ends the held
/// request); another conversation's end leaves it; fails_when=a rule allows a request unseen
/// after its conversation ended, after Agents was turned off, or one conversation's end drops
/// another's; why_new=#770 review item 4; seam=testdata/coding-agent-hooks/codex
#[test]
fn a_codex_rule_ends_with_its_conversation() {
    let codex = input("codex");
    let conversation = codex["session_id"].as_str().unwrap().to_string();
    // The outer Codex is process 100; a nested run's is 200. Both stay alive.
    const OUTER: i32 = 100;
    const NESTED: i32 = 200;
    let report = |store: &mut Store, name: &str, payload: &Value, from: i32| {
        store.hook_from(Program::Codex, name, payload, NOW, from, |_| true);
    };
    let ruled = || {
        let mut store = Store::default();
        report(&mut store, "SessionStart", &input("codex-start"), OUTER);
        store.hold(held(Program::Codex, "codex"));
        assert_eq!(store.answer("h-codex", Answer::Always), Ok(()));
        assert!(store.allowed_by_rule(&codex));
        store
    };
    let event = |name: &str, conversation: &str| json!({"session_id": conversation, "hook_event_name": name, "transcript_path": null});

    let mut store = ruled();
    report(
        &mut store,
        "SessionEnd",
        &event("SessionEnd", "nested"),
        NESTED,
    );
    assert!(store.allowed_by_rule(&codex), "another conversation's end");
    report(
        &mut store,
        "SessionEnd",
        &event("SessionEnd", &conversation),
        OUTER,
    );
    assert!(!store.allowed_by_rule(&codex), "its SessionEnd");

    let mut store = ruled();
    report(&mut store, "SessionStart", &input("codex-start"), OUTER);
    assert!(!store.allowed_by_rule(&codex), "its SessionStart again");

    let mut store = ruled();
    report(
        &mut store,
        "UserPromptSubmit",
        &json!({"session_id": "019a-new", "hook_event_name": "UserPromptSubmit", "prompt": "hi"}),
        OUTER,
    );
    assert_eq!(store.agent().unwrap().session_id, "019a-new");
    assert_eq!(store.rule_count(), 0, "another conversation taken up");

    let mut store = ruled();
    let request = held(Program::Codex, "codex");
    let slot = Arc::clone(&request.slot);
    store.hold(request);
    store.release_all();
    assert!(!store.allowed_by_rule(&codex), "the Labs switch off");
    assert!(store.held().is_none());
    assert_eq!(slot.outcome(), Some(None));
}

/// Value: protects=an approval oh-my-pi asks for is held with its own dialog's text, Always allow
/// is offered only for its choice for the session and says so in its words, and each answer
/// builds the decision its extension reads: a plain allow, a deny, its own answer for the
/// session; fails_when=Always allow is offered for a prompt with no session choice (a critical
/// command, a file's grant whose label names no file) or shown as covering only this request, the
/// dialog's reason is dropped for the bare command, or Always sends Claude's
/// `updatedPermissions`, which the extension reads as a plain allow; why_new=oh-my-pi's requests
/// are held; seam=testdata/coding-agent-hooks (constructed from oh-my-pi 19.4.9's approval event)
#[test]
fn an_oh_my_pi_approval_is_held_in_its_own_words() {
    let asked = |approval: Value| {
        let mut payload = input("omp");
        payload["tool_input"] = json!({"command": "npm test -- login"});
        payload["approval"] = approval;
        request(Program::Omp, &payload, "h-omp".into(), NOW, NOW + 595_000).expect("a request")
    };
    let bash = held(Program::Omp, "omp");
    assert_eq!(bash.kind, Kind::Permission);
    assert!(bash.answerable);
    assert_eq!(
        (bash.tool.as_str(), bash.summary.as_str()),
        ("bash", "Allow tool: bash Command: npm test -- login")
    );
    assert_eq!(bash.always_label, Some(ALWAYS_ALLOW));
    assert_eq!(bash.always_scope.as_deref(), Some("bash for this session"));
    assert_eq!(
        bash.detail,
        Some(Detail {
            text: "Allow tool: bash\nCommand: npm test -- login".into(),
            truncated: false,
        })
    );
    assert_eq!(
        decision(&bash, Answer::Allow).unwrap(),
        (json!({"behavior": "allow"}), None)
    );
    assert_eq!(
        decision(&bash, Answer::Deny).unwrap().0,
        json!({"behavior": "deny", "message": DENIED})
    );
    assert_eq!(
        decision(&bash, Answer::Always).unwrap(),
        (json!({"behavior": "allow", "answer": "session"}), None)
    );

    // No choice for the session: a critical command asks every time, its reason shown.
    let critical = asked(json!({
        "text": "Allow tool: bash\nReason: Critical pattern detected\nCommand: rm -rf /",
    }));
    assert_eq!(
        (critical.always_label, critical.always_scope.as_deref()),
        (None, None)
    );
    assert_eq!(
        critical.detail.as_ref().map(|detail| detail.text.as_str()),
        Some("Allow tool: bash\nReason: Critical pattern detected\nCommand: rm -rf /")
    );
    assert_eq!(decision(&critical, Answer::Always), Err("unsupported"));
    assert!(decision(&critical, Answer::Allow).is_ok());

    // A later extension rewrote the original command. Both displays must follow the dialog.
    let reworded = asked(json!({
        "session": "Allow every bash call until the session ends",
        "compact": "Allow tool: bash\nCommand: npm publish",
        "text": "Allow tool: bash\nReason: approval required\nCommand: npm publish",
    }));
    assert_eq!(reworded.summary, "Allow tool: bash Command: npm publish");
    assert_eq!(
        reworded.always_scope.as_deref(),
        Some("Allow every bash call until the session ends")
    );
    assert_eq!(
        reworded.detail.map(|detail| detail.text).as_deref(),
        Some("Allow tool: bash\nReason: approval required\nCommand: npm publish")
    );
    let mut missing = input("omp");
    missing["approval"]["text"] = Value::Null;
    assert!(request(Program::Omp, &missing, "h".into(), NOW, NOW + 1).is_none());

    // The field is oh-my-pi's: another program's request is not read for it.
    let mut payload = input("omp");
    payload["tool_input"] = json!({"command": "npm run build"});
    let claude = request(Program::Claude, &payload, "h".into(), NOW, NOW + 1).unwrap();
    assert_eq!(claude.always_label, None);
    assert_eq!(
        claude.detail.map(|detail| detail.text).as_deref(),
        Some("npm run build")
    );
}
