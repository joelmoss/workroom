//! The docs pages written by hand, checked against the code: every command they mention links to
//! its page, every example is one its language reads, and `config-json.md` and
//! `environment-variables.md` list exactly the keys and variables the source has
//! (`site/README.md`, "Checked against the code"). `super::tests` parses their command lines, as it
//! does the generated pages'.

use std::collections::BTreeSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use regex::Regex;

use super::super::find_in;
use super::source::{literals, shell_words};
use super::{COMMANDS, HEADER, site_pages_dir};
use crate::terminal::program_status::agent::Program;

const CONFIG_SOURCE: &str = include_str!("../config.rs");

/// Keys `config.rs` reads that `config-json.md` leaves out, and why.
const UNLISTED_KEYS: &[&str] = &[
    "state", // Inside a `host` object, whose contents are the app's.
];

/// Words in `config-json.md`'s lists of keys that are values, not keys.
const NOT_KEYS: &[&str] = &["git", "pre", "stable"];

/// Variables the source reads that `environment-variables.md` leaves out: nobody is meant to set
/// one. A variable new to the source goes on the page, or here with a reason.
const UNLISTED_VARIABLES: &[&str] = &[
    // The system's own.
    "HOME",
    "PATH",
    "PWD",
    "SHELL",
    "TERM",
    "XDG_STATE_HOME",
    // Git's, Ghostty's and the shells' own, handed on to what Workroom starts.
    "ENV",
    "GHOSTTY_BASH_INJECT",
    "GHOSTTY_SHELL_FEATURES",
    "GHOSTTY_SHELL_INTEGRATION_XDG_DIR",
    "GIT_SSH_COMMAND",
    "HISTFILE",
    "XDG_DATA_DIRS",
    "ZDOTDIR",
    // `install.sh`'s own, which its cleanup reads before the script sets it.
    "TMPDIR_CREATED",
    // Pi's and Oh My Pi's own, read out of a running one to find its conversation.
    "PI_CODING_AGENT_SESSION_DIR",
    "PI_CONFIG_DIR",
    // Between the daemon and its shell hooks (`daemon/bin_dir`).
    "WORKROOM_BASH_ENV",
    "WORKROOM_FISH_XDG_DIR",
    "WORKROOM_RESUME_FILE",
    "WORKROOM_RESUME_HELPER",
    "WORKROOM_ZSH_ZDOTDIR",
    // Read when the binary is built.
    "WORKROOMD_BUILD",
    "WORKROOMD_DAEMON_BUILD",
    "WORKROOM_RELEASE_CHANNEL",
    "WORKROOM_VERSION",
    // Cobra's names, kept for scripts from the Go CLI's day.
    "BASH_COMP_DEBUG_FILE",
    "COBRA_COMPLETION_DESCRIPTIONS",
    // Tests'.
    "WORKROOM_RELEASES_API_FOR_TESTS",
];

/// Families of them: what the app hands `workroom attach`, and the tests' knobs.
const UNLISTED_FAMILIES: &[&str] = &["WORKROOM_SESSION_", "WORKROOMD_TEST_"];

/// Every docs page by its path under `pages/`, or None where there are none: `test-linux.sh`'s
/// container holds `vcs/` alone.
fn all() -> Option<Vec<(String, String)>> {
    let dir = site_pages_dir();
    if !dir.is_dir() {
        eprintln!("no {}, so its pages aren't checked here", dir.display());
        return None;
    }
    let mut pages: Vec<(String, String)> = files(&dir)
        .into_iter()
        .filter(|path| path.extension().is_some_and(|extension| extension == "md"))
        .map(|path| {
            let name = path.strip_prefix(&dir).unwrap().to_string_lossy();
            (name.into_owned(), read(&path))
        })
        .collect();
    pages.sort();
    Some(pages)
}

/// The pages this generator doesn't write, by path under `pages/`.
pub(super) fn by_hand() -> Vec<(String, String)> {
    all()
        .unwrap_or_default()
        .into_iter()
        .filter(|(_, text)| !text.contains(HEADER))
        .collect()
}

fn page(name: &str) -> Option<String> {
    let (_, text) = all()?
        .into_iter()
        .find(|(page, _)| page == name)
        .unwrap_or_else(|| panic!("site/docs/pages/{name} is missing"));
    Some(text)
}

fn read(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()))
}

/// Every file under `dir`.
fn files(dir: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut walk = vec![dir.to_path_buf()];
    while let Some(folder) = walk.pop() {
        for entry in std::fs::read_dir(&folder).expect("a folder") {
            let entry = entry.expect("an entry");
            if entry.file_type().expect("its type").is_dir() {
                walk.push(entry.path());
            } else {
                found.push(entry.path());
            }
        }
    }
    found
}

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("a pattern")
}

/// The first group of every match of `pattern` in `text`.
fn found(pattern: &str, text: &str) -> BTreeSet<String> {
    regex(pattern)
        .captures_iter(text)
        .map(|found| found[1].to_string())
        .collect()
}

/// A page's lines outside its code blocks, with their numbers.
fn prose(text: &str) -> Vec<(usize, &str)> {
    let mut fenced = false;
    let mut lines = Vec::new();
    for (index, line) in text.lines().enumerate() {
        if line.trim_start().starts_with("```") {
            fenced = !fenced;
        } else if !fenced {
            lines.push((index + 1, line));
        }
    }
    lines
}

/// A page's code blocks: the line each opens on, its language and its text, less the indent of a
/// block in a list.
fn blocks(text: &str) -> Vec<(usize, String, String)> {
    let mut blocks = Vec::new();
    let mut open: Option<(usize, usize, String, String)> = None;
    for (index, line) in text.lines().enumerate() {
        let indent = line.len() - line.trim_start().len();
        match (&mut open, line.trim_start().strip_prefix("```")) {
            (None, Some(language)) => {
                open = Some((
                    index + 1,
                    indent,
                    language.trim().to_string(),
                    String::new(),
                ));
            }
            (Some(_), Some(_)) => {
                let (line, _, language, text) = open.take().expect("an open block");
                blocks.push((line, language, text));
            }
            (Some((_, outer, _, text)), None) => {
                text.push_str(&line[indent.min(*outer)..]);
                text.push('\n');
            }
            (None, None) => {}
        }
    }
    blocks
}

/// The page of the command `line` runs, by its name or an alias, or None when it has none:
/// `workroom` alone, a hidden command or one of the daemon's.
fn page_of(line: &str, pages: &BTreeSet<String>) -> Option<String> {
    let words = shell_words(line);
    // The CLI's own flags may come first; none takes a value.
    let mut words = words
        .iter()
        .skip(1)
        .skip_while(|word| word.starts_with('-'));
    let first = words.next()?;
    let second = words.next();
    // `help` has no page, but its topic does.
    if first == "help" {
        return second
            .map(|topic| super::file_name(&format!("help {topic}")))
            .filter(|name| pages.contains(name));
    }
    let command = find_in(COMMANDS, first)?;
    let path = match second.and_then(|word| find_in(command.subcommands, word)) {
        Some(sub) => format!("{} {}", command.name, sub.name),
        None => command.name.to_string(),
    };
    Some(super::file_name(&path)).filter(|name| pages.contains(name))
}

/// Each command in code that wraps onto a second line, where no check here would read it.
fn wrapped(name: &str, text: &str) -> Vec<String> {
    let span = regex(r"`[^`]*`");
    prose(text)
        .into_iter()
        .filter(|(_, line)| span.replace_all(line, "").contains("`workroom"))
        .map(|(number, _)| format!("{name}:{number}: keep the command in code on one line"))
        .collect()
}

/// Each mention of a command in `text` that doesn't link to the command's page. A heading's can't
/// link, and `workroom` alone is the program's name.
fn unlinked(name: &str, text: &str, pages: &BTreeSet<String>) -> Vec<String> {
    let mention = regex(r"`(workroom [^`]*)`");
    let link = regex(r"\[((?:`[^`]*`|[^\]`])*)\]\(([^)\s]*)\)");
    let mut problems = Vec::new();
    for (number, line) in prose(text) {
        if line.starts_with('#') {
            continue;
        }
        for mention in mention.captures_iter(line) {
            let Some(page) = page_of(&mention[1], pages) else {
                continue;
            };
            let at = mention.get(0).expect("a mention").range();
            let linked = link.captures_iter(line).any(|link| {
                let text = link.get(1).expect("its text").range();
                let target = link[2].split('#').next().unwrap_or_default();
                text.start <= at.start
                    && at.end <= text.end
                    && target.rsplit('/').next() == Some(page.as_str())
            });
            if !linked {
                problems.push(format!(
                    "{name}:{number}: link `{}` to ../cli/{page}",
                    &mention[1]
                ));
            }
        }
    }
    problems
}

/// Why `text` isn't the `language` its block says, or None when it is. `text` marks what is no
/// code: output, a usage line, a layout.
fn unreadable(language: &str, text: &str) -> Option<String> {
    match language {
        "sh" => {
            let mut shell = Command::new("/bin/sh")
                .arg("-n")
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .spawn()
                .expect("/bin/sh");
            let mut stdin = shell.stdin.take().expect("its stdin");
            // A shell that stops at the first error closes its stdin early; its status says why.
            let _ = stdin.write_all(text.as_bytes());
            drop(stdin);
            let output = shell.wait_with_output().expect("its status");
            (!output.status.success())
                .then(|| String::from_utf8_lossy(&output.stderr).trim().to_string())
        }
        "json" => serde_json::Deserializer::from_str(text)
            .into_iter::<serde_json::Value>()
            .find_map(Result::err)
            .map(|error| error.to_string()),
        "text" | "gitignore" => None,
        _ => Some(
            "nothing checks this language: check it in docs/written.rs, or mark a block that is \
             no code as text"
                .to_string(),
        ),
    }
}

/// The keys `config.rs` reads and writes.
fn config_keys(source: &str) -> BTreeSet<String> {
    let mut keys = found(
        r#"\.(?:get|get_mut|insert|remove|entry)\(\s*"([a-z_]+)""#,
        source,
    );
    keys.extend(found(
        r#"\b(?:setting\([a-z]+, |text\()"([a-z_]+)"\)"#,
        source,
    ));
    let reserved = source.find("const RESERVED_KEYS").expect("RESERVED_KEYS");
    let end = reserved + source[reserved..].find(';').expect("its type's length");
    let end = end + source[end + 1..].find(';').expect("its end");
    keys.extend(literals(&source[reserved..=end]));
    keys
}

/// The keys `config-json.md` lists: what its two lists of keys name in code.
fn listed_keys(page: &str) -> BTreeSet<String> {
    let start = page.find("## Keys you can edit").expect("its first list");
    let end = page.find("## Sharing between").expect("what follows them");
    found(r"`([a-z]+(?:_[a-z]+)*)`", &page[start..end])
        .into_iter()
        .filter(|key| !NOT_KEYS.contains(&key.as_str()))
        .collect()
}

/// The variables a source file names: Workroom's own, wherever they are written, and any other it
/// reads, in the ways this source reads one.
fn variables(source: &str) -> BTreeSet<String> {
    // A test module at a file's end sets what it likes. One in a file of its own (`mod tests;`)
    // ends nothing here.
    let end = regex(r"(?m)^#\[cfg\(test\)\]\nmod \w+ \{")
        .find(source)
        .map_or(source.len(), |tests| tests.start());
    let source = &source[..end];
    let mut names = found(r#""(WORKROOMD?_[A-Z0-9_]*[A-Z0-9]|OSC7577_TOKEN)""#, source);
    names.extend(found(
        r"\$\{?(WORKROOM_[A-Z0-9_]*[A-Z0-9]|OSC7577_TOKEN)\b",
        source,
    ));
    names.extend(found(
        r#"\b(?:env|var|var_os|absolute|get)\(\s*"([A-Z][A-Z0-9_]*)"\s*\)"#,
        source,
    ));
    names.extend(found(
        r#"\b(?:get|environment_variable)\([a-z_.]+,\s*"([A-Z][A-Z0-9_]*)"\s*\)"#,
        source,
    ));
    names
}

/// The variables of the Rust source and its shell hooks, less the tests' and these docs' own, and
/// the site generator's, which nobody is shipped.
fn source_variables() -> BTreeSet<String> {
    let crates = Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
    // Each coding agent's own, which the source reads by its program.
    let mut names: BTreeSet<String> = Program::ALL
        .iter()
        .map(|program| program.variable().to_string())
        .collect();
    for entry in std::fs::read_dir(&crates).expect("vcs/crates") {
        let entry = entry.expect("an entry");
        let src = entry.path().join("src");
        if entry.file_name() == "wr-site" || !src.is_dir() {
            continue;
        }
        for path in files(&src) {
            let rel = path.strip_prefix(&src).unwrap().to_string_lossy();
            let test = rel.split('/').any(|part| part.starts_with("tests"));
            if test || rel.starts_with("commands/docs") {
                continue;
            }
            // Not every file is text, or needs to be.
            if let Ok(source) = std::fs::read_to_string(&path) {
                names.extend(variables(&source));
            }
        }
    }
    names
}

/// The variables `install.sh` lets its caller set: those it reads before it sets them itself, or as
/// it does (`X="${X:-default}"`).
fn installer_variables(script: &str) -> BTreeSet<String> {
    let mut names = found(r"\$\{?([A-Z][A-Z0-9_]*)", script);
    names.retain(|name| {
        let first = |pattern: &str| regex(pattern).find(script).map(|found| found.start());
        let read = first(&format!(r"\$\{{?{name}\b"));
        let set = first(&format!(r"(?m)(?:^|[\s;]){name}="));
        let defaulted = first(&format!(r#"(?m)(?:^|[\s;]){name}="?\$\{{?{name}\b"#));
        set.is_none_or(|set| defaulted == Some(set) || read.is_some_and(|read| read < set))
    });
    names
}

/// The variables `environment-variables.md` lists: a table row's first cell, or a heading.
fn listed_variables(page: &str) -> BTreeSet<String> {
    let mut names = found(r"(?m)^\| `([A-Z][A-Z0-9_]*)` \|", page);
    names.extend(found(r"(?m)^### `([A-Z][A-Z0-9_]*)`", page));
    names
}

fn unlisted(name: &str) -> bool {
    UNLISTED_VARIABLES.contains(&name)
        || UNLISTED_FAMILIES
            .iter()
            .any(|family| name.starts_with(family))
}

/// A command a reader meets is one click from its flags. Reference pages are where a reader looks
/// things up already, so they needn't link.
#[test]
fn every_command_mention_links_to_its_page() {
    let pages: BTreeSet<String> = super::pages().into_keys().collect();
    let problems: Vec<String> = by_hand()
        .iter()
        .filter(|(name, _)| !name.starts_with("reference/"))
        .flat_map(|(name, text)| unlinked(name, text, &pages))
        .collect();
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn every_command_in_code_stays_on_one_line() {
    let problems: Vec<String> = by_hand()
        .iter()
        .flat_map(|(name, text)| wrapped(name, text))
        .collect();
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn every_example_is_one_its_language_reads() {
    let mut problems = Vec::new();
    for (name, text) in all().unwrap_or_default() {
        for (line, language, text) in blocks(&text) {
            if let Some(why) = unreadable(&language, &text) {
                problems.push(format!("{name}:{line}: this {language} block: {why}"));
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn the_config_page_lists_the_configs_keys() {
    let Some(page) = page("reference/config-json.md") else {
        return;
    };
    let mut keys = config_keys(CONFIG_SOURCE);
    for key in UNLISTED_KEYS {
        assert!(keys.remove(*key), "{key} is not a key: take it out here");
    }
    assert_eq!(
        listed_keys(&page),
        keys,
        "reference/config-json.md (left) and config.rs (right) name different keys"
    );
}

#[test]
fn the_variables_page_lists_the_sources_variables() {
    let Some(page) = page("reference/environment-variables.md") else {
        return;
    };
    let installer = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../install.sh");
    let mut source = source_variables();
    source.extend(installer_variables(&read(&installer)));
    for name in UNLISTED_VARIABLES {
        assert!(
            source.contains(*name),
            "nothing reads {name}: take it out here"
        );
    }
    let listed = listed_variables(&page);
    let missing: Vec<&String> = source
        .iter()
        .filter(|name| !listed.contains(*name) && !unlisted(name))
        .collect();
    assert!(
        missing.is_empty(),
        "reference/environment-variables.md lacks {missing:?}: add each, or say why not in \
         docs/written.rs"
    );
    let stale: Vec<&String> = listed.difference(&source).collect();
    assert!(
        stale.is_empty(),
        "reference/environment-variables.md lists {stale:?}, which nothing reads"
    );
}

#[test]
fn a_mention_needs_a_link_to_its_own_commands_page() {
    let pages: BTreeSet<String> = super::pages().into_keys().collect();
    let problems = |text: &str| unlinked("a.md", text, &pages).join("\n");
    for fine in [
        "[`workroom send`](../cli/workroom-send.md) and [`workroom trust status`](../cli/workroom-trust-status.md)",
        "[Run `workroom delete NAME --pretend` first](../cli/workroom-delete.md#options)",
        "`workroom`, `workroom --help`, `workroom serve` and the hidden `workroom delete-project`",
        "## `workroom update` says it can't",
        "```sh\nworkroom list\n```",
    ] {
        assert_eq!(problems(fine), "", "{fine}");
    }
    for (text, page) in [
        ("Run `workroom send`.", "workroom-send.md"),
        ("`workroom help agents`", "workroom-help-agents.md"),
        ("`workroom ls`", "workroom-list.md"),
        ("`workroom --json sessions`", "workroom-sessions.md"),
        (
            "[`workroom trust status`](../cli/workroom-trust.md)",
            "workroom-trust-status.md",
        ),
        (
            "[See](../cli/workroom-list.md) `workroom list`",
            "workroom-list.md",
        ),
    ] {
        assert!(problems(text).ends_with(page), "{text}: {}", problems(text));
    }
    assert_eq!(wrapped("a.md", "Run `workroom delete\nNAME`.").len(), 1);
    assert!(wrapped("a.md", "`workroom` and\n`workroom list`").is_empty());
}

#[test]
fn a_broken_example_is_found() {
    let text = "- In a list:\n\n  ```sh\n  if true; then\n    echo hi\n  fi\n  ```\n";
    let found = blocks(text);
    assert_eq!(
        found,
        [(
            3,
            "sh".to_string(),
            "if true; then\n  echo hi\nfi\n".to_string()
        )]
    );
    assert_eq!(unreadable("sh", &found[0].2), None);
    assert!(unreadable("sh", "if true; then\n").is_some());
    assert_eq!(unreadable("json", "{\"a\": 1}\n{\"b\": 2}\n"), None);
    assert!(unreadable("json", "{\"a\": 1,}\n").is_some());
    assert!(unreadable("ruby", "").is_some());
}

#[test]
fn keys_and_variables_are_read_as_the_source_writes_them() {
    let source = "const RESERVED_KEYS: [&str; 2] = [\"one\", \"two\"];\nconst X: [&str; 1] = \
                  [\"no\"];\nentry\n    .get(\"three\"); setting(data, \"four\"); text(\"five\");";
    let keys: Vec<String> = config_keys(source).into_iter().collect();
    assert_eq!(keys, ["five", "four", "one", "three", "two"]);
    let source = "#[cfg(test)]\nmod docs;\ncontext\n    .env(\"EDITOR\"); \
                  command.env(\"SET\", \"1\"); \
                  const A: &str = \"WORKROOM_A\"; \"WORKROOM_FAMILY_\"; ${WORKROOM_B:-}\n\
                  #[cfg(test)]\nmod tests { \"WORKROOM_C\" }";
    let names: Vec<String> = variables(source).into_iter().collect();
    assert_eq!(names, ["EDITOR", "WORKROOM_A", "WORKROOM_B"]);
    let source = "env\n  .get(\"ONE\"); get(env, \"TWO\"); environment_variable(entry.pid, \
                  \"THREE\"); env.set(\"NO\", \"x\"); [\"HEAD\"]";
    let names: Vec<String> = variables(source).into_iter().collect();
    assert_eq!(names, ["ONE", "THREE", "TWO"]);
    let script = "OWN=1; echo $OWN ${TOKEN}\n[ -n \"$VERSION\" ] && VERSION=\"v$VERSION\"\n\
                  MIRROR=\"${MIRROR:-https://x}\"\n";
    let names: Vec<String> = installer_variables(script).into_iter().collect();
    assert_eq!(names, ["MIRROR", "TOKEN", "VERSION"]);
}
