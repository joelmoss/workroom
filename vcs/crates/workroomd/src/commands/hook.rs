//! `workroom hook claude|codex|pi|omp` (hidden; ADR 0084, #765–#767, #770): the one command every
//! Workroom hook entry in Claude Code and Codex runs, and that Workroom's extension for pi and
//! oh-my-pi runs with each of their events written as a hook's input (`pi-extension/workroom.ts`;
//! an approval oh-my-pi asks the user for is written as a permission request, and pi asks for
//! none). It reads the hook's input from stdin and
//! reports it to the daemon of the session it runs in (`session.hook`), which keeps what the app's
//! Agents view shows. Everything that changes between versions lives here and in the daemon, so
//! the installed entry never changes.
//!
//! It runs on every tool call of every Claude Code and Codex session on the machine, Workroom's or
//! not, so it never gets in the way: it prints nothing but a permission request's decision (a
//! hook's output reaches the model, or, for a `PermissionRequest`, decides the request) and always
//! exits 0. Outside a Workroom session (no daemon reachable, or one that finds the hook's process
//! in none of its sessions, whatever `WORKROOM_PANE` it inherited) and on any error it does
//! nothing. All of it, reading stdin included, ends
//! within [`BOUND`]: a watchdog ends the process at that time, whatever it is waiting on.
//!
//! The input is sent nearly whole: `tool_response` keeps only what the daemon reads (a task's
//! `task` and `statusChange`), since a `Read`'s holds the file it read, and every string is cut to
//! [`hold::MAX_STRING`](crate::terminal::program_status::hold::MAX_STRING) bytes, so a `Write`
//! of a large file still fits one request.
//!
//! A `PermissionRequest` is reported as any event is, which proves the hook runs in a session of a
//! daemon that answers, within [`BOUND`]. Then the watchdog's bound moves to [`HOLD_BOUND`] and the
//! request is held (`session.hold`) until Workroom answers it, its input uncut, since a decision
//! is made on it, with a deadline [`HOLD_DEADLINE`] from the hook's start: the hook prints the
//! decision, or nothing for none, so the program's own prompt asks. A daemon that hangs up
//! (a hand-off) is no decision. oh-my-pi's extension reads the same output, and ends the hook
//! when the approval is answered in its terminal.

use std::io::Read;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Map, Value, json};

use super::kind::CliError;
use super::{Args, Context, Outcome};
use crate::terminal::program_status::agent::Program;
#[cfg(test)]
use crate::terminal::program_status::hold::MAX_STRING;
use crate::terminal::program_status::hold::cut_strings;

/// The longest the hook runs, from start to exit, but for a held permission request.
const BOUND: Duration = Duration::from_secs(1);

/// When a held permission request gives up, from the hook's start: 5 s short of the 600 s
/// timeout the installed entry gives it, so the program never kills it (Claude Code) or says it
/// timed out (Codex), and its own prompt takes over cleanly.
const HOLD_DEADLINE: Duration = Duration::from_secs(595);

/// The longest a hook holding a permission request runs: past [`HOLD_DEADLINE`], so the daemon's
/// answer at the deadline is read, and short of the 600 s timeout.
const HOLD_BOUND: Duration = Duration::from_secs(598);

/// The most of the hook's input read. An input past it is not sent: cut off, it is no JSON.
const INPUT_LIMIT: u64 = 8 << 20;

/// The fields of `tool_response` the daemon reads: the task tools'.
const RESPONSE_FIELDS: &[&str] = &["task", "statusChange"];

/// When the watchdog ends the process, in milliseconds from [`started`].
static BOUND_MS: AtomicU64 = AtomicU64::new(BOUND.as_millis() as u64);

pub(super) fn run(context: &Context, args: &Args) -> Outcome {
    let Some(program) = (match args.positional.as_slice() {
        [name] => Program::named(name),
        _ => None,
    }) else {
        return Outcome::Usage(CliError::internal(
            "`workroom hook` takes claude, codex, pi or omp",
        ));
    };
    let started = Instant::now();
    watchdog(started);
    Outcome::Printed(report(context, program, started).unwrap_or_default())
}

/// Ends the process, exit 0 and nothing printed, once the bound in [`BOUND_MS`] has passed since
/// `started`. The bound may move later while it waits.
fn watchdog(started: Instant) {
    let _ = std::thread::Builder::new()
        .name("hook watchdog".into())
        .spawn(move || {
            loop {
                let bound = Duration::from_millis(BOUND_MS.load(Ordering::SeqCst));
                let left = bound.saturating_sub(started.elapsed());
                if left.is_zero() {
                    break;
                }
                std::thread::sleep(left);
            }
            // SAFETY: `_exit` takes no pointers; nothing this process holds needs flushing, since
            // what it prints is printed whole at its end.
            unsafe { libc::_exit(0) }
        });
}

/// Reads the input and reports it; for a permission request held, what to print: the decision.
/// Any failure is silent.
fn report(context: &Context, program: Program, started: Instant) -> Option<String> {
    let mut input = Vec::new();
    if std::io::stdin()
        .lock()
        .take(INPUT_LIMIT + 1)
        .read_to_end(&mut input)
        .is_err()
        || input.len() as u64 > INPUT_LIMIT
    {
        return None;
    }
    let Ok(Value::Object(payload)) = serde_json::from_slice::<Value>(&input) else {
        return None;
    };
    let event = payload
        .get("hook_event_name")
        .and_then(Value::as_str)
        .map(str::to_string)?;
    // pi has no permission prompts: a request written as one of its is only reported.
    let permission = event == "PermissionRequest" && program.holds();
    let whole = permission.then(|| Value::Object(payload.clone()));
    let params = json!({
        "program": program.name(),
        "event": event,
        "payload": trimmed(payload),
    });
    super::terminal_api::call(context, crate::terminal::api::HOOK_METHOD, params).ok()?;
    let payload = whole?;
    // A daemon answered for this session: the request is held, for as long as that takes.
    BOUND_MS.store(HOLD_BOUND.as_millis() as u64, Ordering::SeqCst);
    let deadline = crate::util::unix_millis()
        .saturating_add(HOLD_DEADLINE.saturating_sub(started.elapsed()).as_millis() as u64);
    let params = json!({
        "program": program.name(),
        "payload": payload,
        "deadline_ms": deadline,
    });
    let held =
        super::terminal_api::call(context, crate::terminal::api::HOLD_METHOD, params).ok()?;
    decision_output(&held["decision"])
}

/// What the hook prints for a hold's `decision`: Claude Code's `PermissionRequest` output, which
/// Codex and Workroom's extension for oh-my-pi read too, or nothing for no decision.
fn decision_output(decision: &Value) -> Option<String> {
    if !decision.is_object() {
        return None;
    }
    Some(
        json!({
            "hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": decision,
            },
        })
        .to_string(),
    )
}

/// The input as it is sent: `tool_response` down to [`RESPONSE_FIELDS`], every string cut to
/// `hold::MAX_STRING` bytes ([`cut_strings`]).
fn trimmed(mut payload: Map<String, Value>) -> Value {
    if let Some(response) = payload.get_mut("tool_response") {
        *response = match response {
            Value::Object(fields) => Value::Object(
                RESPONSE_FIELDS
                    .iter()
                    .filter_map(|key| fields.remove(*key).map(|value| ((*key).to_string(), value)))
                    .collect(),
            ),
            _ => Value::Null,
        };
    }
    let mut payload = Value::Object(payload);
    cut_strings(&mut payload);
    payload
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Value: protects=the hook sends what the daemon reads and no more: a Read's file contents
    /// are dropped, a task tool's fields kept, every string cut on a character boundary;
    /// fails_when=tool_response goes whole (a large Read is over the request limit) or a cut
    /// splits a character; why_new=the trim is new; seam=none
    #[test]
    fn the_input_is_trimmed_to_what_the_daemon_reads() {
        let long = "é".repeat(MAX_STRING);
        let Value::Object(payload) = json!({
            "hook_event_name": "PostToolUse",
            "tool_name": "TaskCreate",
            "tool_input": {"subject": long},
            "tool_response": {"task": {"id": "1"}, "file": {"content": "big"}},
        }) else {
            unreachable!()
        };
        let sent = trimmed(payload);
        assert_eq!(sent["tool_response"], json!({"task": {"id": "1"}}));
        let subject = sent["tool_input"]["subject"].as_str().unwrap();
        assert_eq!(subject.len(), MAX_STRING);
        assert!(subject.chars().all(|c| c == 'é'));

        let Value::Object(payload) = json!({"tool_response": "exit code 1\n"}) else {
            unreachable!()
        };
        assert_eq!(trimmed(payload)["tool_response"], Value::Null);
    }

    /// Value: protects=the hook prints a decision in the shape Claude Code and Codex read, and
    /// nothing for none; fails_when=the hook prints `null` or an empty object for no decision
    /// (Claude would read it as a decision) or drops the event name; why_new=#770; seam=none
    #[test]
    fn only_a_decision_is_printed() {
        assert_eq!(decision_output(&Value::Null), None);
        let printed = decision_output(&json!({"behavior": "allow"})).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&printed).unwrap(),
            json!({"hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": {"behavior": "allow"},
            }})
        );
    }
}
