//! `workroom open PATH[:LINE[:COL]] [--split right|down] [--wait] [--timeout DURATION]` (#906):
//! opens a file in a file tab in the Workroom app, from the terminal API's `file.open`.
//!
//! The path is this process's: a relative one is resolved against its folder here, lexically, and
//! sent absolute, since the daemon's folder is not the caller's. A trailing `:LINE` or
//! `:LINE:COL` is a position only when the literal path doesn't exist, so a file whose name ends
//! that way still opens. Success prints nothing; `--json` prints the result's envelope, the last
//! reply's with `--wait`, which says whether the file was saved. `--wait` returns once no file tab
//! shows the file, 0 whether it was saved or not, which is what `$EDITOR` needs; a timeout exits
//! 8, and the app going away mid-wait exits 7 (`AppNotListening`), so `git commit` aborts.
//!
//! From a pane it asks that pane's daemon; from outside every pane with no `WORKROOM_DAEMON`, this
//! Mac's daemon, never starting one (`terminal_api::daemon_to_ask`).

use std::path::{Component, Path, PathBuf};

use serde_json::{Map, Value, json};

use super::kind::CliError;
use super::{Args, Context, Flag, Outcome, terminal_api};

pub(super) const LONG: &str = "Open a file in a file tab in the Workroom app.\n\n\
PATH is a file on this machine, relative to this folder or absolute, with :LINE or :LINE:COL to \
put the caret there (only when no file has the literal name). A path that doesn't exist, in a \
folder that does, opens as a new file, which its first save creates. The Mac showing this \
terminal opens it, as a tab beside this one, or with --split as a split. If a file tab already \
shows the file, that tab is focused and moved to the position instead.\n\n\
With --wait it returns once no file tab shows the file, saved or not, so `workroom open --wait` \
can be your $EDITOR. Workroom never sets $EDITOR itself.";

pub(super) const FLAGS: &[Flag] = &[
    Flag {
        name: "split",
        usage: "Open it as a split beside this pane, right or down, rather than as a tab",
        ..Flag::VALUE
    },
    Flag {
        name: "wait",
        usage: "Return once no file tab shows the file, saved or not, as $EDITOR needs",
        ..Flag::BOOL
    },
    Flag {
        name: "timeout",
        usage: "With --wait, give up after this long (such as 30s or 2m), exiting 8; no limit \
                when not given",
        ..Flag::VALUE
    },
];

pub(super) fn run(context: &Context, args: &Args) -> Outcome {
    let here = std::env::current_dir().ok();
    let params = match request(args, here.as_deref()) {
        Ok(params) => params,
        Err(message) => return Outcome::Usage(CliError::internal(message)),
    };
    let mut last = None;
    let streamed = terminal_api::stream(context, "file.open", Value::Object(params), |replied| {
        last = Some(replied.result);
        true
    });
    match (streamed, last) {
        (Err(error), _) => Outcome::Failed(error),
        (Ok(()), Some(result)) if context.json => {
            Outcome::Success(super::envelope::success("open", &result))
        }
        (Ok(()), _) => Outcome::Printed(String::new()),
    }
}

/// The request `open`'s command line makes, its path resolved against `here` (this process's
/// folder), or the usage error in it.
fn request(args: &Args, here: Option<&Path>) -> Result<Map<String, Value>, String> {
    let word = match args.positional.as_slice() {
        [word] if !word.is_empty() => word,
        [] | [_] => return Err("`workroom open` needs a PATH: the file to open".into()),
        [_, extra, ..] => {
            return Err(format!(
                "unknown command {extra:?} for \"workroom open\": it opens one PATH"
            ));
        }
    };
    let absolute = |path: &str| -> Option<PathBuf> {
        let path = Path::new(path);
        if path.is_absolute() {
            Some(lexical(path))
        } else {
            here.map(|here| lexical(&here.join(path)))
        }
    };
    let (path, position) = located(word, |path| {
        absolute(path).is_some_and(|path| std::fs::symlink_metadata(path).is_ok())
    })?;
    let path = absolute(&path).ok_or_else(|| {
        "`workroom open` can't resolve a relative PATH: this process's folder can't be read"
            .to_string()
    })?;
    let mut params = Map::new();
    params.insert("path".into(), json!(path.to_string_lossy()));
    if let Some((line, column)) = position {
        params.insert("line".into(), json!(line));
        if let Some(column) = column {
            params.insert("column".into(), json!(column));
        }
    }
    match args.value("split") {
        None => {}
        Some(split @ ("right" | "down")) => {
            params.insert("split".into(), json!(split));
        }
        Some(other) => {
            return Err(format!(
                "`workroom open --split` is right or down, not {other:?}"
            ));
        }
    }
    let wait = args.is_set("wait");
    if wait {
        params.insert("wait".into(), json!(true));
    }
    if let Some(timeout) = args.value("timeout") {
        if !wait {
            return Err("`workroom open --timeout` goes only with --wait".into());
        }
        let duration = super::wait::parse_duration(timeout).ok_or_else(|| {
            format!(
                "invalid argument {timeout:?} for \"--timeout\" flag: time: invalid duration \
                 {timeout:?}"
            )
        })?;
        let millis = u64::try_from(duration.as_millis()).unwrap_or(u64::MAX);
        params.insert("timeout_ms".into(), json!(millis));
    }
    Ok(params)
}

/// A position in a file: its line and, when given, its column, each from 1.
pub(super) type Position = (u64, Option<u64>);

/// `word` as a path and the position it names: the literal path when `exists` says something is
/// there; else, when it ends in `:LINE` or `:LINE:COL` (digits only), the path before it and that
/// position. A position of 0, or one too large to count, is a usage error. Anything else is the
/// literal path, with no position.
pub(super) fn located(
    word: &str,
    exists: impl Fn(&str) -> bool,
) -> Result<(String, Option<Position>), String> {
    if exists(word) {
        return Ok((word.to_string(), None));
    }
    let digits = |text: &str| !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit());
    let number = |text: &str| -> Result<u64, String> {
        match text.parse::<u64>() {
            Ok(0) => Err(format!(
                "`workroom open` counts lines and columns from 1, so {word:?} names no position"
            )),
            Ok(number) => Ok(number),
            Err(_) => Err(format!(
                "`workroom open`: {word:?} names a position too large to be one"
            )),
        }
    };
    let parts: Vec<&str> = word.rsplitn(3, ':').collect();
    if let [column, line, path] = parts.as_slice()
        && digits(column)
        && digits(line)
        && !path.is_empty()
    {
        return Ok((
            path.to_string(),
            Some((number(line)?, Some(number(column)?))),
        ));
    }
    if let Some((path, line)) = word.rsplit_once(':')
        && digits(line)
        && !path.is_empty()
    {
        return Ok((path.to_string(), Some((number(line)?, None))));
    }
    Ok((word.to_string(), None))
}

/// `path` with its `.` and `..` resolved as written, without looking at the disk: what the shell's
/// `cd` would have made of it. `..` at the root stays at the root.
fn lexical(path: &Path) -> PathBuf {
    let mut resolved = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if resolved.parent().is_some() {
                    resolved.pop();
                }
            }
            other => resolved.push(other),
        }
    }
    resolved
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(argv: &[&str], here: &Path) -> Result<Value, String> {
        let argv: Vec<String> = argv.iter().map(|arg| (*arg).to_string()).collect();
        let (parsed, error) = super::super::parse(&argv, FLAGS);
        assert_eq!(error, None, "{argv:?}");
        request(
            &Args {
                positional: parsed.positional,
                values: parsed.values,
                flags: FLAGS,
            },
            Some(here),
        )
        .map(Value::Object)
    }

    /// The literal path first: only a path with nothing there has its `:LINE[:COL]` taken as a
    /// position, and only one of digits. A position of 0 is a usage error.
    #[test]
    fn a_position_is_taken_only_when_the_literal_path_is_missing() {
        let none = |_: &str| false;
        assert_eq!(located("a.rs", none), Ok(("a.rs".into(), None)));
        assert_eq!(
            located("a.rs:12", none),
            Ok(("a.rs".into(), Some((12, None))))
        );
        assert_eq!(
            located("a.rs:12:7", none),
            Ok(("a.rs".into(), Some((12, Some(7)))))
        );
        assert_eq!(
            located("dir:x/a.rs:3", none),
            Ok(("dir:x/a.rs".into(), Some((3, None))))
        );
        assert_eq!(
            located("a:1:2:3", none),
            Ok(("a:1".into(), Some((2, Some(3)))))
        );
        assert_eq!(located("a.rs:12:x", none), Ok(("a.rs:12:x".into(), None)));
        assert_eq!(located("a.rs:", none), Ok(("a.rs:".into(), None)));
        assert_eq!(located(":12", none), Ok((":12".into(), None)));
        assert!(located("a.rs:0", none).is_err());
        assert!(located("a.rs:3:0", none).is_err());
        assert!(located("a.rs:99999999999999999999999", none).is_err());
        // Something is at the literal path: it is the path.
        let there = |path: &str| path == "a.rs:12";
        assert_eq!(located("a.rs:12", there), Ok(("a.rs:12".into(), None)));
    }

    #[test]
    fn a_relative_path_is_resolved_against_this_folder_lexically() {
        let here = Path::new("/work/app/src");
        assert_eq!(
            parsed(&["../README.md:3:9"], here),
            Ok(json!({"path": "/work/app/README.md", "line": 3, "column": 9}))
        );
        assert_eq!(
            parsed(&["./a/./b.rs"], here),
            Ok(json!({"path": "/work/app/src/a/b.rs"}))
        );
        assert_eq!(
            parsed(&["/../etc/hosts"], here),
            Ok(json!({"path": "/etc/hosts"}))
        );
        assert_eq!(
            parsed(
                &["a.rs", "--split", "down", "--wait", "--timeout", "2s"],
                here
            ),
            Ok(
                json!({"path": "/work/app/src/a.rs", "split": "down", "wait": true,
                      "timeout_ms": 2000})
            )
        );
    }

    #[test]
    fn a_bad_command_line_is_a_usage_error() {
        let here = Path::new("/work");
        for argv in [
            &[][..],
            &[""],
            &["a", "b"],
            &["a", "--split", "left"],
            &["a", "--timeout", "2s"],
            &["a", "--wait", "--timeout", "soon"],
            &["a:0"],
        ] {
            assert!(parsed(argv, here).is_err(), "{argv:?}");
        }
    }
}
