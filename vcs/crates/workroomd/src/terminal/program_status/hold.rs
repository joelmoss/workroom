//! A coding agent's permission request, held until Workroom answers it (ADR 0084, #770).
//!
//! Claude Code and Codex run `workroom hook claude|codex` on `PermissionRequest`, which asks the
//! daemon to hold the request (`session.hold`, `crate::terminal::api::hold`); Workroom's
//! extension for oh-my-pi runs `workroom hook omp` with each approval oh-my-pi asks the user for,
//! written as a `PermissionRequest`. While it is held, the session's program status store keeps
//! it as [`Held`], sent as `held` in the `status` event, and the app answers it with the
//! ProgramStatus service's `answer`: the daemon builds the program's decision ([`decision`]) and
//! hands it to the hook, which prints it (the extension gives oh-my-pi its answer from that).
//! Every other way a hold ends gives the hook no decision, so the program's own prompt takes
//! over.
//!
//! **One way out.** A hold ends exactly once, through `Store::end_hold`, under the session's
//! shadow lock: an answer, a release (the app's, the terminal's answer seen in program status or
//! the tool's `PostToolUse` or `PostToolUseFailure`, a newer request, nobody left to answer, the
//! hook's connection closing) and the deadline alike. The first to end it decides; any later
//! answer is `stale`. The hold's [`Slot`] carries the outcome to the thread answering the hook.
//!
//! **Always allow never says it covers less than it does** (`docs/designs/coding-agents.md`).
//! For Claude Code it sends Claude's own `permission_suggestions` back with `destination:
//! "session"`, and keeps nothing; Claude may suggest a rule wider than the request (a prefix such
//! as `Bash(git commit:*)`, a `WebFetch(domain:…)`), so `held` carries the rules' own words as
//! `alwaysScope` unless every rule is exactly this request ([`always`]). Codex refuses a decision
//! with `updatedPermissions`, so for Codex the daemon keeps a [`Rule`]: a later request in the
//! same Codex conversation with the same tool and identical input is allowed without holding,
//! until that conversation ends or starts again, another is taken up, or the Labs switch turns off
//! (`release {all: true}`). oh-my-pi offers its own choice of approving a tool for the session,
//! which always covers more than the request, so `alwaysScope` carries its label for it less
//! the verb ("bash for this session") and Always allow answers with that choice
//! (`session_approval`); a prompt that offers none, or only its file and folder grants, whose
//! labels don't say which they cover, gets no Always allow.
//!
//! **What is asked, whole.** `summary` is one line; `detail` ([`detail`]) is the request's full
//! text for the app to show: a shell command whole, an edit's path and strings, a write's content,
//! a patch, up to [`MAX_DETAIL`] bytes, saying when it was cut. oh-my-pi's is the text of its own
//! dialog (`dialog`): the tool, why it asks and the call's details.
//!
//! Never carried by a hand-off: the hook's connection dies with the old program, and the hook
//! takes that end of stream as no decision. The rules are carried, as the rest of the store is.

use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use super::agent::{MAX_ID, Program, summary};
use super::limits::MAX_TEXT;
use super::{sanitize, sanitize_lines};
use crate::util::{lock_or_recover, recover};

/// The longest a hold lasts, whatever deadline its hook asks for: Claude Code's and Codex's hook
/// timeout, 600 s, which the hook asks for 5 s short of.
pub const MAX_HOLD: Duration = Duration::from_secs(600);

/// The most bytes of any one string the hook reports in a hook event's input
/// (`workroom hook`): what a `PostToolUse` is compared with the held request through
/// ([`cut_strings`]). The daemon keeps at most 512 of a text and 4096 of a path, so this loses
/// nothing it reads.
pub const MAX_STRING: usize = 4096;

/// The most options of a question shown, so one event stays far under an envelope.
pub const MAX_OPTIONS: usize = 16;

/// The most bytes of a held request's `detail`: a long script or a sizeable patch whole, and
/// still far under an envelope (1 MiB) once JSON-escaped.
pub const MAX_DETAIL: usize = 16 * 1024;

/// The most bytes of `alwaysScope`. Rules past it are counted ("and 2 more"), never dropped
/// unsaid.
pub const MAX_SCOPE: usize = 2048;

/// What Allow all edits covers, in the app's words.
pub const EVERY_EDIT: &str = "every edit this session";

/// The most allow rules one session keeps; a rule past it replaces the oldest.
pub const MAX_RULES: usize = 256;

/// What Workroom's third button says, by what it does: Claude's own words for each.
pub const ALWAYS_ALLOW: &str = "Always allow";
pub const ALLOW_ALL_EDITS: &str = "Allow all edits";

/// What the program is told when Workroom denies its request.
pub const DENIED: &str = "Denied in Workroom";

/// What a held request asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    /// Permission to run a tool.
    Permission,
    /// An answer to a question (Claude Code's AskUserQuestion).
    Question,
}

/// One option of a held question, as the program gave it, made safe to show.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Choice {
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// How a hold ended: with the program's decision, or with none.
pub type Outcome = Option<Value>;

/// Where a hold's outcome is handed to the thread answering its hook. Finished once; the first
/// outcome stays.
#[derive(Debug, Default)]
pub struct Slot {
    outcome: Mutex<Option<Outcome>>,
    ended: Condvar,
}

impl Slot {
    /// Ends the hold with `outcome`, unless it has ended already: whether this ended it.
    pub fn finish(&self, outcome: Outcome) -> bool {
        let mut held = lock_or_recover(&self.outcome);
        if held.is_some() {
            return false;
        }
        *held = Some(outcome);
        self.ended.notify_all();
        true
    }

    /// The outcome once the hold has ended, waiting at most `wait` for it.
    pub fn wait(&self, wait: Duration) -> Option<Outcome> {
        let held = lock_or_recover(&self.outcome);
        let (held, _) = recover(
            self.ended
                .wait_timeout_while(held, wait, |outcome| outcome.is_none()),
        );
        held.clone()
    }

    /// The outcome, if the hold has ended.
    pub fn outcome(&self) -> Option<Outcome> {
        lock_or_recover(&self.outcome).clone()
    }
}

/// The request a session holds.
#[derive(Debug, Clone)]
pub struct Held {
    /// Random, so an answer to a request a hand-off's old program held never answers the next
    /// program's.
    pub id: String,
    pub program: Program,
    /// The conversation that asked (its `session_id`), made safe to show, or none when it named
    /// none. Not always the one the session's agent data follows: a nested run (a `claude -p`
    /// the agent runs through its shell) asks in the same pane, and its request is held and
    /// answered all the same.
    pub session_id: Option<String>,
    /// The tool's name, as the program gave it.
    pub tool: String,
    /// One line: the tool's summary, or the question.
    pub summary: String,
    pub kind: Kind,
    /// The question's options; for several questions, the first one's. Empty for a permission.
    pub options: Vec<Choice>,
    /// Whether Workroom can answer it: false for several questions or a multiple choice, which
    /// only the terminal answers.
    pub answerable: bool,
    /// The pane's own prompt needs the hook to return before the user can answer it (#965).
    pub release_on_focus: bool,
    /// What Always allow says, or none when it isn't offered.
    pub always_label: Option<&'static str>,
    /// What Always allow covers beyond this request, in the rules' own words, or none when it
    /// covers exactly this request ([`always`]).
    pub always_scope: Option<String>,
    /// The request's full text, or none when the summary says it all ([`detail`]).
    pub detail: Option<Detail>,
    /// When the hold started and when it gives up, in wall-clock milliseconds.
    pub at: u64,
    pub deadline: u64,
    /// The tool's input whole, for a question's answer and a Codex rule.
    pub input: Value,
    /// The input as the hook cuts a `PostToolUse`'s, digested, which [`ran`] compares with:
    /// made before the shadow lock, so nothing is cloned or cut under it.
    pub ran: Fingerprint,
    /// Claude's `permission_suggestions`, for Always allow.
    pub suggestions: Vec<Value>,
    /// The rule Always allow keeps for a Codex request: its conversation, tool and input as the
    /// program sent them. None for Claude Code, and for a request with no conversation.
    pub rule: Option<Rule>,
    /// Whether a record has been blocked since the hold started: the program asking in the
    /// terminal too, so that leaving blocked is the terminal's answer.
    pub saw_blocked: bool,
    pub slot: Arc<Slot>,
}

impl PartialEq for Held {
    fn eq(&self, other: &Held) -> bool {
        self.id == other.id && self.saw_blocked == other.saw_blocked
    }
}

impl Eq for Held {}

/// A held request on the wire, in the `status` event.
#[derive(Serialize)]
pub struct WireHeld<'a> {
    id: &'a str,
    program: Program,
    #[serde(rename = "sessionId")]
    session_id: Option<&'a str>,
    tool: &'a str,
    summary: &'a str,
    kind: Kind,
    options: &'a [Choice],
    answerable: bool,
    #[serde(rename = "releaseOnFocus", skip_serializing_if = "std::ops::Not::not")]
    release_on_focus: bool,
    #[serde(rename = "alwaysLabel")]
    always_label: Option<&'static str>,
    #[serde(rename = "alwaysScope")]
    always_scope: Option<&'a str>,
    detail: Option<&'a Detail>,
    at: u64,
    deadline: u64,
}

impl<'a> From<&'a Held> for WireHeld<'a> {
    fn from(held: &'a Held) -> WireHeld<'a> {
        WireHeld {
            id: &held.id,
            program: held.program,
            session_id: held.session_id.as_deref(),
            tool: &held.tool,
            summary: &held.summary,
            kind: held.kind,
            options: &held.options,
            answerable: held.answerable,
            release_on_focus: held.release_on_focus,
            always_label: held.always_label,
            always_scope: held.always_scope.as_deref(),
            detail: held.detail.as_ref(),
            at: held.at,
            deadline: held.deadline,
        }
    }
}

/// A held request's full text ([`detail`]), made safe to show with its line breaks kept, and
/// whether it was cut at [`MAX_DETAIL`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Detail {
    pub text: String,
    pub truncated: bool,
}

/// A digest of each field of a tool's input, or of the input whole when it is no object.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Fingerprint {
    Fields(Vec<(String, [u8; 32])>),
    Whole([u8; 32]),
}

impl Fingerprint {
    /// `input`'s, as the hook cuts it ([`cut_strings`]).
    pub fn of(input: &Value) -> Fingerprint {
        let mut cut = input.clone();
        cut_strings(&mut cut);
        match &cut {
            Value::Object(fields) => Fingerprint::Fields(
                fields
                    .iter()
                    .map(|(key, value)| (key.clone(), digest(value)))
                    .collect(),
            ),
            whole => Fingerprint::Whole(digest(whole)),
        }
    }

    /// Whether `input` holds every field this was made from, unchanged (a question's
    /// `PostToolUse` adds `answers`), or is the same input whole.
    fn matches(&self, input: Option<&Value>) -> bool {
        match (self, input) {
            (Fingerprint::Fields(fields), Some(Value::Object(ran))) => fields
                .iter()
                .all(|(key, asked)| ran.get(key).is_some_and(|value| digest(value) == *asked)),
            (Fingerprint::Whole(asked), Some(ran)) if !ran.is_object() => digest(ran) == *asked,
            _ => false,
        }
    }
}

/// SHA-256 of `value` as compact JSON. serde_json keeps an object's keys sorted, so the same
/// value digests the same whatever order its keys came in.
fn digest(value: &Value) -> [u8; 32] {
    struct Writer(ring::digest::Context);
    impl std::io::Write for Writer {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.update(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut writer = Writer(ring::digest::Context::new(&ring::digest::SHA256));
    // Writing a `Value` into a sink that never fails cannot fail.
    let _ = serde_json::to_writer(&mut writer, value);
    let mut out = [0u8; 32];
    out.copy_from_slice(writer.0.finish().as_ref());
    out
}

/// A Codex Always allow: the same conversation, tool and input are allowed without holding.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rule {
    conversation: String,
    tool: String,
    input: Value,
}

impl Rule {
    /// The rule a `PermissionRequest`'s input makes: none without a conversation or a tool.
    pub fn of(payload: &Value) -> Option<Rule> {
        let conversation = payload.get("session_id")?.as_str()?.to_string();
        let tool = payload.get("tool_name")?.as_str()?.to_string();
        Some(Rule {
            conversation,
            tool,
            input: payload.get("tool_input").cloned().unwrap_or(Value::Null),
        })
    }
}

/// The request a `PermissionRequest`'s input asks for, held from `now` until `deadline`
/// (wall-clock ms). None when it names no tool.
pub fn request(
    program: Program,
    payload: &Value,
    id: String,
    now: u64,
    deadline: u64,
) -> Option<Held> {
    let tool = payload.get("tool_name")?.as_str()?;
    let input = payload.get("tool_input").cloned().unwrap_or(Value::Null);
    let rule = match program {
        Program::Codex => Rule::of(payload),
        // Claude Code and oh-my-pi keep what they always allow themselves. pi asks for nothing
        // (`Program::holds`): were a request of its to come, it is held with no Always allow.
        Program::Claude | Program::Pi | Program::Omp => None,
    };
    let suggestions: Vec<Value> = match (program, payload.get("permission_suggestions")) {
        (Program::Claude, Some(Value::Array(suggestions))) => suggestions.clone(),
        _ => Vec::new(),
    };
    let (kind, summary, options, answerable) = if program == Program::Omp {
        // Other extensions can rewrite tool_call arguments before approval. Only the
        // approval dialog describes the final call, even for a tool named AskUserQuestion.
        let approval = payload.get("approval")?;
        let summary = ["compact", "text"].into_iter().find_map(|key| {
            let text = sanitize(approval.get(key)?.as_str()?, MAX_TEXT).0;
            (!text.trim().is_empty()).then_some(text)
        })?;
        (Kind::Permission, summary, Vec::new(), true)
    } else if tool == "AskUserQuestion" {
        let questions = input
            .get("questions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let first = questions.first().cloned().unwrap_or(Value::Null);
        let options: Vec<Choice> = first
            .get("options")
            .and_then(Value::as_array)
            .map(|options| {
                options
                    .iter()
                    .take(MAX_OPTIONS)
                    .filter_map(|option| {
                        let label = option.get("label")?.as_str()?;
                        Some(Choice {
                            label: sanitize(label, MAX_TEXT).0,
                            description: option
                                .get("description")
                                .and_then(Value::as_str)
                                .map(|text| sanitize(text, MAX_TEXT).0),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let question = first
            .get("question")
            .and_then(Value::as_str)
            .map(|text| sanitize(text, MAX_TEXT).0)
            .filter(|text| !text.is_empty())
            .unwrap_or_else(|| sanitize(tool, MAX_TEXT).0);
        let single = questions.len() == 1
            && first.get("multiSelect").and_then(Value::as_bool) != Some(true)
            && !options.is_empty();
        (Kind::Question, question, options, single)
    } else {
        (Kind::Permission, summary(tool, &input), Vec::new(), true)
    };
    let (always_label, always_scope) = match (kind, program) {
        (Kind::Question, _) => None,
        // The daemon's own rule: this conversation, tool and input exactly.
        (Kind::Permission, Program::Codex) => rule.is_some().then_some((ALWAYS_ALLOW, None)),
        (Kind::Permission, Program::Claude | Program::Pi) => always(&suggestions, tool, &input),
        (Kind::Permission, Program::Omp) => {
            session_approval(payload).map(|scope| (ALWAYS_ALLOW, Some(scope)))
        }
    }
    .map_or((None, None), |(label, scope)| (Some(label), scope));
    let detail = match kind {
        Kind::Question => None,
        Kind::Permission if program == Program::Omp => Some(dialog(payload)?),
        Kind::Permission => detail(tool, &input),
    };
    let ran = Fingerprint::of(&input);
    let session_id = payload
        .get("session_id")
        .and_then(Value::as_str)
        .map(|id| sanitize(id, MAX_ID).0)
        .filter(|id| !id.is_empty());
    Some(Held {
        id,
        program,
        session_id,
        tool: sanitize(tool, MAX_TEXT).0,
        summary,
        kind,
        options,
        answerable,
        release_on_focus: match program {
            Program::Claude => tool == "McpEvents",
            Program::Codex => true,
            Program::Pi | Program::Omp => false,
        },
        always_label,
        always_scope,
        detail,
        at: now,
        deadline,
        input,
        ran,
        suggestions,
        rule,
        saw_blocked: false,
        slot: Arc::new(Slot::default()),
    })
}

/// What Always allow says for Claude's `permission_suggestions` on a request for `tool` with
/// `input`, and what it covers beyond that request: none when it is offered for nothing wider.
///
/// - Every suggestion adds allow rules: "Always allow". Its scope is none only when every rule
///   is exactly this request: a `Bash` rule whose `ruleContent` is the command, character for
///   character, with no `*` (Claude reads `git commit:*`, and may read any `*`, as a pattern).
///   Any other rule (a prefix, a `domain:`, a path, another tool, a whole tool with no content)
///   may cover more, so the scope is every rule as Claude writes it (`Bash(git commit:*)`,
///   `WebFetch(domain:example.com)`, `Read`), joined with ", ".
/// - One `setMode acceptEdits`, optionally beside `addDirectories`: "Allow all edits", covering
///   [`EVERY_EDIT`] and access to the directories.
/// - Any other shape, an `addRules` with no rules or a rule naming no tool: not offered.
pub fn always(
    suggestions: &[Value],
    tool: &str,
    input: &Value,
) -> Option<(&'static str, Option<String>)> {
    fn kind(suggestion: &Value) -> Option<&str> {
        suggestion.get("type").and_then(Value::as_str)
    }
    if suggestions.is_empty() {
        return None;
    }
    let adds_rules = suggestions.iter().all(|suggestion| {
        kind(suggestion) == Some("addRules")
            && suggestion.get("behavior").and_then(Value::as_str) == Some("allow")
    });
    if adds_rules {
        let mut rules = Vec::new();
        for suggestion in suggestions {
            rules.extend(suggestion.get("rules")?.as_array()?);
        }
        let mut words = Vec::with_capacity(rules.len());
        for rule in &rules {
            let named = rule.get("toolName")?.as_str()?;
            let content = rule.get("ruleContent").and_then(Value::as_str);
            words.push(match content {
                Some(content) => format!("{named}({content})"),
                None => named.to_string(),
            });
        }
        if rules.is_empty() {
            return None;
        }
        let exact = rules.iter().all(|rule| exactly(rule, tool, input));
        return Some((ALWAYS_ALLOW, (!exact).then(|| scope(&words))));
    }
    let modes: Vec<&Value> = suggestions
        .iter()
        .filter(|suggestion| kind(suggestion) == Some("setMode"))
        .collect();
    let edits = matches!(modes.as_slice(), [mode]
        if mode.get("mode").and_then(Value::as_str) == Some("acceptEdits"));
    let others_add_directories = suggestions
        .iter()
        .all(|suggestion| matches!(kind(suggestion), Some("setMode" | "addDirectories")));
    if !(edits && others_add_directories) {
        return None;
    }
    let mut directories = Vec::new();
    for suggestion in suggestions {
        if kind(suggestion) != Some("addDirectories") {
            continue;
        }
        // A list of anything but paths is a shape the spike never saw: not offered.
        for directory in suggestion.get("directories")?.as_array()? {
            directories.push(directory.as_str()?.to_string());
        }
    }
    let covers = if directories.is_empty() {
        EVERY_EDIT.to_string()
    } else {
        format!("{EVERY_EDIT}; access to {}", scope(&directories))
    };
    Some((ALLOW_ALL_EDITS, Some(covers)))
}

/// Whether Claude's `rule` allows exactly the request for `tool` with `input`, and no other.
/// Only a `Bash` rule is known to be (spike 3): its `ruleContent` is the command as Claude ran
/// it. Any other is taken as wider.
fn exactly(rule: &Value, tool: &str, input: &Value) -> bool {
    let named = rule.get("toolName").and_then(Value::as_str);
    let content = rule.get("ruleContent").and_then(Value::as_str);
    match (named, content) {
        (Some("Bash"), Some(content)) => {
            tool == "Bash"
                && !content.contains('*')
                && input.get("command").and_then(Value::as_str) == Some(content)
        }
        _ => false,
    }
}

/// `items` made safe to show and joined with ", ", within [`MAX_SCOPE`] bytes: the ones past it
/// counted ("and 2 more"), and one too long for it alone cut with "…", so the scope never reads
/// as less than it is.
fn scope(items: &[String]) -> String {
    let mut out = String::new();
    for (at, item) in items.iter().enumerate() {
        let (shown, cut) = sanitize(item, MAX_SCOPE);
        let separator = if out.is_empty() { "" } else { ", " };
        let left = items.len() - at - 1;
        // Room kept for the count of what doesn't fit.
        let reserve = if left > 0 { 32 } else { 0 };
        if !cut && out.len() + separator.len() + shown.len() + reserve <= MAX_SCOPE {
            out.push_str(separator);
            out.push_str(&shown);
            continue;
        }
        if out.is_empty() {
            let (mut head, _) = sanitize(item, MAX_SCOPE - 64);
            head.push('…');
            out = head;
            if left > 0 {
                out.push_str(&format!(", and {left} more"));
            }
        } else {
            out.push_str(&format!(", and {} more", left + 1));
        }
        break;
    }
    out
}

/// The full text of a permission request for `tool` with `input`, for the app to show beside
/// its one-line summary: a shell command whole (Claude's `Bash`, Codex's shell tools, oh-my-pi's
/// `bash` when its own dialog's text is missing); an edit's
/// path, then its old and new strings (`Edit`, each of `MultiEdit`'s); a write's path, then its
/// content; an `apply_patch` patch; any other tool's input as indented JSON (a fetch's prompt, an
/// MCP tool's arguments), none for an empty one. Line breaks kept, the rest made safe as a
/// record's message is ([`sanitize_lines`]), cut at [`MAX_DETAIL`] bytes on a character boundary.
pub fn detail(tool: &str, input: &Value) -> Option<Detail> {
    let field = |key: &str| input.get(key).and_then(Value::as_str);
    let edit = |edit: &Value| {
        let old = edit.get("old_string").and_then(Value::as_str).unwrap_or("");
        let new = edit.get("new_string").and_then(Value::as_str).unwrap_or("");
        let every = edit.get("replace_all").and_then(Value::as_bool) == Some(true);
        let every = if every { " (every occurrence)" } else { "" };
        format!("Replace{every}:\n{old}\n\nWith:\n{new}")
    };
    let text = match tool {
        "Bash" | "bash" | "shell" | "exec_command" | "local_shell" => match input.get("command") {
            Some(Value::Array(words)) => Some(
                words
                    .iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(" "),
            ),
            Some(Value::String(command)) => Some(command.clone()),
            _ => None,
        },
        "Edit" => Some(format!(
            "{}\n\n{}",
            field("file_path").unwrap_or(""),
            edit(input)
        )),
        "MultiEdit" => {
            let edits: Vec<String> = input
                .get("edits")
                .and_then(Value::as_array)
                .map(|edits| edits.iter().map(edit).collect())
                .unwrap_or_default();
            Some(format!(
                "{}\n\n{}",
                field("file_path").unwrap_or(""),
                edits.join("\n\n")
            ))
        }
        "Write" => Some(format!(
            "{}\n\n{}",
            field("file_path").unwrap_or(""),
            field("content").unwrap_or("")
        )),
        "apply_patch" => ["input", "patch", "command"]
            .iter()
            .find_map(|key| field(key))
            .map(str::to_string),
        _ => match input {
            Value::Null => None,
            Value::Object(fields) if fields.is_empty() => None,
            input => serde_json::to_string_pretty(input).ok(),
        },
    }?;
    let (text, truncated) = sanitize_lines(&text, MAX_DETAIL);
    (!text.trim().is_empty()).then_some(Detail { text, truncated })
}

/// An answer from the app (the ProgramStatus service's `answer`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answer {
    Allow,
    Always,
    Deny,
    /// A question's option, by its index in `options`.
    Option(usize),
}

impl Answer {
    /// `"allow"`, `"always"`, `"deny"` or `{"option": <index>}`.
    pub fn parse(value: &Value) -> Option<Answer> {
        match value {
            Value::String(name) => match name.as_str() {
                "allow" => Some(Answer::Allow),
                "always" => Some(Answer::Always),
                "deny" => Some(Answer::Deny),
                _ => None,
            },
            Value::Object(fields) if fields.len() == 1 => fields
                .get("option")
                .and_then(Value::as_u64)
                .and_then(|index| usize::try_from(index).ok())
                .map(Answer::Option),
            _ => None,
        }
    }
}

/// The decision `answer` gives `held`, the object the hook prints under
/// `hookSpecificOutput.decision`, and the Codex rule it makes, if any. `Err` for an answer
/// `held` doesn't offer: Always allow without a label, an option on a permission, an option out
/// of range or on a question Workroom can't answer, or a plain allow on a question.
pub fn decision(held: &Held, answer: Answer) -> Result<(Value, Option<Rule>), &'static str> {
    const NOT_OFFERED: &str = "unsupported";
    match (held.kind, answer) {
        (_, Answer::Deny) => Ok((json!({"behavior": "deny", "message": DENIED}), None)),
        (Kind::Permission, Answer::Allow) => Ok((json!({"behavior": "allow"}), None)),
        (Kind::Permission, Answer::Always) if held.always_label.is_some() => match held.program {
            Program::Claude | Program::Pi => {
                let permissions: Vec<Value> = held
                    .suggestions
                    .iter()
                    .map(|suggestion| {
                        let mut suggestion = suggestion.clone();
                        if let Value::Object(fields) = &mut suggestion {
                            fields.insert("destination".into(), json!("session"));
                        }
                        suggestion
                    })
                    .collect();
                Ok((
                    json!({"behavior": "allow", "updatedPermissions": permissions}),
                    None,
                ))
            }
            Program::Codex => Ok((json!({"behavior": "allow"}), held.rule.clone())),
            // Its own choice for the session, which its extension answers the approval with.
            Program::Omp => Ok((json!({"behavior": "allow", "answer": "session"}), None)),
        },
        (Kind::Question, Answer::Option(index)) if held.answerable => {
            // The label as the program gave it, not the sanitised one the app was shown.
            let label = held
                .input
                .pointer(&format!("/questions/0/options/{index}/label"))
                .and_then(Value::as_str)
                .ok_or(NOT_OFFERED)?;
            let question = held
                .input
                .pointer("/questions/0/question")
                .and_then(Value::as_str)
                .ok_or(NOT_OFFERED)?;
            let mut input = held.input.clone();
            let Value::Object(fields) = &mut input else {
                return Err(NOT_OFFERED);
            };
            let mut answers = Map::new();
            answers.insert(question.to_string(), json!(label));
            fields.insert("answers".into(), Value::Object(answers));
            Ok((json!({"behavior": "allow", "updatedInput": input}), None))
        }
        _ => Err(NOT_OFFERED),
    }
}

/// What oh-my-pi's Always allow covers, when its prompt offers approving the tool for the session
/// (`approval.session`, its label for that choice: "Approve bash for this session"): later calls
/// of the same tool, so always more than this request, said in its own words less the verb
/// ("bash for this session"). None when it offers no such choice: a critical command or a
/// `tools.approval` rule that asks every time, or its Ask and remember mode, which offers grants
/// of a file or a folder whose labels don't say which ("Approve File").
fn session_approval(payload: &Value) -> Option<String> {
    let label = payload.pointer("/approval/session")?.as_str()?;
    let said = scope(&[label.strip_prefix("Approve ").unwrap_or(label).to_string()]);
    (!said.is_empty()).then_some(said)
}

/// Show only Oh My Pi's final approval text, never the original tool input.
fn dialog(payload: &Value) -> Option<Detail> {
    let text = payload.pointer("/approval/text")?.as_str()?;
    let (text, truncated) = sanitize_lines(text, MAX_DETAIL);
    (!text.trim().is_empty()).then_some(Detail { text, truncated })
}

/// Whether a `PostToolUse` or `PostToolUseFailure` input is the held tool's: the same
/// conversation, when both name one, the same tool, and an input holding every field of the held
/// one, as the hook cut it ([`cut_strings`]), compared by digest ([`Fingerprint`]). A question's
/// `PostToolUse` adds `answers` to its input; a `PermissionRequest` carries no `tool_use_id` to
/// match by. The conversation, so the outer agent running the same command as a nested run's held
/// one doesn't end that hold.
pub fn ran(held: &Held, payload: &Value) -> bool {
    if payload.get("tool_name").and_then(Value::as_str) != Some(held.tool.as_str()) {
        return false;
    }
    let ran_in = payload
        .get("session_id")
        .and_then(Value::as_str)
        .map(|id| sanitize(id, MAX_ID).0)
        .filter(|id| !id.is_empty());
    if let (Some(asked), Some(ran_in)) = (&held.session_id, &ran_in)
        && asked != ran_in
    {
        return false;
    }
    held.ran.matches(payload.get("tool_input"))
}

/// Whether `rules` allow a `PermissionRequest`'s input without holding it.
pub fn allowed(rules: &[Rule], payload: &Value) -> bool {
    Rule::of(payload).is_some_and(|rule| rules.contains(&rule))
}

/// Drops the rules Always allow kept for `conversation`: it ended, or started again.
pub fn forget(rules: &mut Vec<Rule>, conversation: &str) {
    rules.retain(|rule| rule.conversation != conversation);
}

/// Keeps only the rules for `conversation`: the one the session's agent data took up.
pub fn keep_only(rules: &mut Vec<Rule>, conversation: &str) {
    rules.retain(|rule| rule.conversation == conversation);
}

/// Keeps `rule`, unless it is kept already; past [`MAX_RULES`] the oldest goes.
pub fn keep(rules: &mut Vec<Rule>, rule: Rule) {
    if rules.contains(&rule) {
        return;
    }
    if rules.len() >= MAX_RULES {
        rules.remove(0);
    }
    rules.push(rule);
}

/// Every string in `value` cut to [`MAX_STRING`] bytes, on a character boundary.
pub fn cut_strings(value: &mut Value) {
    match value {
        Value::String(text) if text.len() > MAX_STRING => {
            let mut end = MAX_STRING;
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            text.truncate(end);
        }
        Value::Array(items) => items.iter_mut().for_each(cut_strings),
        Value::Object(fields) => fields.values_mut().for_each(cut_strings),
        _ => {}
    }
}

/// A fresh random id for a held request: 16 hex digits.
pub fn new_id() -> String {
    let mut bytes = [0u8; 8];
    let _ = ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut bytes);
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests;
