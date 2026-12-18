use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::Value;

use super::super::Scratch;
use super::*;

/// `ran` as the plugin's tests read it: what it says of Claude Code and Codex. A [`Bench`] sets up
/// neither pi nor oh-my-pi, so each is reported `program-missing` every time, which the
/// extension's own tests check (`a_bench_without_pi_or_oh_my_pi_reports_them_missing`).
fn of_the_plugin(mut ran: Ran) -> Ran {
    ran.profiles
        .retain(|report| !matches!(report.agent, "pi" | "omp"));
    ran
}

fn install(machine: &Machine, owner: &str) -> Ran {
    of_the_plugin(super::install(machine, owner))
}

fn remove(machine: &Machine, who: &Who) -> Ran {
    of_the_plugin(super::remove(machine, who))
}

fn status(machine: &Machine) -> Ran {
    of_the_plugin(super::status(machine))
}

/// The SHA-256 of the whole plugin folder (`folder_digest`). Changing a single byte of it makes
/// every user review Workroom's hooks again in Codex's `/hooks`, on every Mac and host, since Codex
/// trusts a plugin's hooks by a hash of every file in it. Only change it for a change worth that.
const FROZEN_SHA256: &str = "da440a92488d73febd3515bc80f3b3463d8ff16718c8f51c3572e385cc12eda7";

/// Every file's path and bytes, sorted by path, each followed by a NUL.
fn folder_digest(files: &[(&str, &[u8])]) -> String {
    let mut sorted = files.to_vec();
    sorted.sort();
    let mut bytes = Vec::new();
    for (name, contents) in sorted {
        bytes.extend_from_slice(name.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(contents);
        bytes.push(0);
    }
    ring::digest::digest(&ring::digest::SHA256, &bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// fails_when=a byte of the plugin folder changes, or a file is added to or left out of it
#[test]
fn the_plugin_folder_is_frozen() {
    let embedded: Vec<(&str, &[u8])> = FILES
        .iter()
        .map(|(name, contents)| (*name, contents.as_bytes()))
        .collect();
    assert_eq!(folder_digest(&embedded), FROZEN_SHA256);
    // The repository's folder holds exactly these files, so what a reviewer reads is what ships.
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("agent-plugin");
    let mut found = BTreeSet::new();
    let mut folders = vec![root.clone()];
    while let Some(folder) = folders.pop() {
        for entry in fs::read_dir(&folder).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                folders.push(path);
            } else {
                found.insert(
                    path.strip_prefix(&root)
                        .unwrap()
                        .to_string_lossy()
                        .into_owned(),
                );
            }
        }
    }
    let listed: BTreeSet<String> = FILES.iter().map(|(name, _)| name.to_string()).collect();
    assert_eq!(found, listed);
}

fn json(name: &str) -> Value {
    let (_, contents) = FILES.iter().find(|(file, _)| *file == name).unwrap();
    serde_json::from_str(contents).unwrap()
}

/// fails_when=a hook entry is anything but the one fixed command, an event is added or left out,
/// a matcher is missing where the program matches, or `PermissionRequest` loses its 600 s
#[test]
fn every_hook_is_the_one_fixed_command() {
    let marketplace = json(".claude-plugin/marketplace.json");
    assert_eq!(marketplace["name"], "workroom");
    assert_eq!(marketplace["plugins"][0]["name"], "workroom-hooks");
    assert_eq!(marketplace["plugins"][0]["source"], "./");
    assert_eq!(json(".claude-plugin/plugin.json")["name"], "workroom-hooks");
    let codex = json(".codex-plugin/plugin.json");
    assert_eq!(codex["name"], "workroom-hooks");
    assert_eq!(codex["hooks"], "./hooks/codex.json");
    for (file, program, events, matched) in [
        (
            "hooks/hooks.json",
            "claude",
            &[
                "PermissionRequest",
                "PostToolUse",
                "PostToolUseFailure",
                "PreToolUse",
                "SessionEnd",
                "SessionStart",
                "Stop",
                "SubagentStart",
                "SubagentStop",
                "UserPromptSubmit",
            ][..],
            &[
                "PermissionRequest",
                "PostToolUse",
                "PostToolUseFailure",
                "PreToolUse",
                "SessionEnd",
                "SessionStart",
                "SubagentStart",
                "SubagentStop",
            ][..],
        ),
        (
            "hooks/codex.json",
            "codex",
            &[
                "PermissionRequest",
                "PostToolUse",
                "PreToolUse",
                "SessionStart",
                "Stop",
                "UserPromptSubmit",
            ][..],
            &[
                "PermissionRequest",
                "PostToolUse",
                "PreToolUse",
                "SessionStart",
            ][..],
        ),
    ] {
        let hooks = json(file);
        let hooks = hooks["hooks"].as_object().unwrap();
        let named: Vec<&str> = hooks.keys().map(String::as_str).collect();
        assert_eq!(named, events, "{file}");
        let command = HOOK_COMMAND.replace("{program}", program);
        for (event, groups) in hooks {
            let groups = groups.as_array().unwrap();
            assert_eq!(groups.len(), 1, "{file} {event}");
            let group = &groups[0];
            assert_eq!(
                group.get("matcher").and_then(Value::as_str),
                matched.contains(&event.as_str()).then_some("*"),
                "{file} {event}"
            );
            let handlers = group["hooks"].as_array().unwrap();
            assert_eq!(handlers.len(), 1, "{file} {event}");
            assert_eq!(handlers[0]["type"], "command");
            assert_eq!(handlers[0]["command"], command.as_str(), "{file} {event}");
            let timeout = (event == "PermissionRequest").then_some(600);
            assert_eq!(handlers[0].get("timeout").and_then(Value::as_u64), timeout);
        }
    }
}

/// `HOOK_COMMAND` for `program`, run as Claude and Codex run a hook: through a shell, with the
/// hook's input on stdin. Its status and stdout.
fn run_hook(env: &[(&str, &Path)], path: &str) -> (i32, String, String) {
    let mut command = Command::new("/bin/sh");
    command
        .arg("-c")
        .arg(HOOK_COMMAND.replace("{program}", "claude"))
        .env_clear()
        .env("PATH", path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for (name, value) in env {
        command.env(name, value);
    }
    let mut child = command.spawn().unwrap();
    use std::io::Write as _;
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"{\"hook_event_name\":\"Stop\"}")
        .unwrap();
    let output = child.wait_with_output().unwrap();
    (
        output.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

fn script(path: &Path, text: &str) {
    fs::write(path, text).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

/// fails_when=the hook's output is lost when `workroom hook` answers, or anything is printed, or
/// it exits other than 0, when there is no `workroom` or one from before `hook`
#[test]
fn the_hook_command_passes_on_only_a_hook_that_succeeds() {
    let dir = Scratch::new("agent-hooks-command");
    let bin_dir = dir.join("bin-dir");
    let on_path = dir.join("on-path");
    let older = dir.join("older");
    for folder in [&bin_dir, &on_path, &older] {
        fs::create_dir(folder).unwrap();
    }
    let answers = "#!/bin/sh\nprintf 'from:%s %s:' \"$0\" \"$*\"; cat\n";
    script(&bin_dir.join("workroom"), answers);
    script(&on_path.join("workroom"), answers);
    script(
        &older.join("workroom"),
        "#!/bin/sh\necho 'Error: unknown command \"hook\"'\necho usage >&2\nexit 2\n",
    );
    let input = "{\"hook_event_name\":\"Stop\"}";

    // The pane's daemon's own, first.
    let (status, stdout, stderr) = run_hook(
        &[("WORKROOM_BIN_DIR", bin_dir.as_path())],
        &format!("{}:/usr/bin:/bin", on_path.display()),
    );
    assert_eq!(status, 0);
    let ours = bin_dir.join("workroom");
    assert_eq!(
        stdout,
        format!("from:{} hook claude:{input}", ours.display())
    );
    assert_eq!(stderr, "");

    // With no bin folder, the one on PATH.
    let (status, stdout, _) = run_hook(&[], &format!("{}:/usr/bin:/bin", on_path.display()));
    assert_eq!(status, 0);
    let found = on_path.join("workroom");
    assert_eq!(
        stdout,
        format!("from:{} hook claude:{input}", found.display())
    );

    // Neither: nothing at all.
    assert_eq!(
        run_hook(&[], "/usr/bin:/bin"),
        (0, String::new(), String::new())
    );
    // A bin folder without one, as a daemon that couldn't make it: the same.
    let nothing = dir.join("nothing");
    assert_eq!(
        run_hook(&[("WORKROOM_BIN_DIR", nothing.as_path())], "/usr/bin:/bin"),
        (0, String::new(), String::new())
    );
    // A `workroom` there that is a folder, not a program, as `/workroom` is when the variable is
    // unset in a container that mounts a checkout there: the one on PATH instead.
    let folder = dir.join("folder");
    fs::create_dir_all(folder.join("workroom")).unwrap();
    let (status, stdout, _) = run_hook(
        &[("WORKROOM_BIN_DIR", folder.as_path())],
        &format!("{}:/usr/bin:/bin", on_path.display()),
    );
    assert_eq!(status, 0);
    assert_eq!(
        stdout,
        format!("from:{} hook claude:{input}", found.display())
    );
    // A `workroom` from before `hook`: its complaint never reaches the program.
    assert_eq!(
        run_hook(&[("WORKROOM_BIN_DIR", older.as_path())], "/usr/bin:/bin"),
        (0, String::new(), String::new())
    );
}

// MARK: - Installing, with stand-in programs

/// A stand-in `claude`: it logs its arguments, `CLAUDE_CONFIG_DIR` and its directory to
/// `$FAKE_LOG`, keeps what it was told in its profile's folder, and answers `list --json` as the
/// real one does (2.1.332). `FAKE_FAIL` names a command line it fails; `FAKE_HANG` makes a list
/// hang; `FAKE_SLOW` makes every command take that many seconds; `FAKE_ORDER` names a file each
/// command appends `FAKE_TAG` to, so concurrent runs show whether they interleaved.
const FAKE_CLAUDE: &str = r#"#!/bin/sh
p="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
printf 'claude|%s|%s\n' "${CLAUDE_CONFIG_DIR-unset}" "$*" >> "$FAKE_LOG"
[ -n "$FAKE_ORDER" ] && printf '%s\n' "$FAKE_TAG" >> "$FAKE_ORDER"
[ -n "$FAKE_SLOW" ] && sleep "$FAKE_SLOW"
if [ -n "$FAKE_FAIL" ] && [ "$FAKE_FAIL" = "claude $*" ]; then echo "boom: $*" >&2; exit 1; fi
case "$*" in
  "plugin marketplace list --json")
    [ -n "$FAKE_HANG" ] && sleep 30
    if [ -f "$p/fake-marketplace" ]; then
      printf '[{"name":"workroom","source":"directory","path":"%s"}]\n' "$(cat "$p/fake-marketplace")"
    else echo '[]'; fi;;
  "plugin list --json")
    if [ -f "$p/fake-plugin" ]; then
      printf '[{"id":"other@builtin","enabled":true},{"id":"workroom-hooks@workroom","version":"1.0.0","enabled":%s}]\n' "$(cat "$p/fake-plugin")"
    else echo '[{"id":"other@builtin","enabled":true}]'; fi;;
  "plugin marketplace add "*" --scope user") printf '%s' "$4" > "$p/fake-marketplace"; echo added;;
  "plugin install workroom-hooks@workroom --scope user") echo true > "$p/fake-plugin"; echo installed;;
  "plugin marketplace remove workroom")
    if [ -f "$p/fake-marketplace" ]; then rm -f "$p/fake-marketplace" "$p/fake-plugin"
    else echo "Marketplace 'workroom' not found" >&2; exit 1; fi;;
  *) echo "unexpected: $*" >&2; exit 9;;
esac
"#;

/// A stand-in `codex`, as `FAKE_CLAUDE` is one for Claude, answering as Codex 0.171.0 does.
const FAKE_CODEX: &str = r#"#!/bin/sh
p="${CODEX_HOME:-$HOME/.codex}"
printf 'codex|%s|%s\n' "${CODEX_HOME-unset}" "$*" >> "$FAKE_LOG"
[ -n "$FAKE_ORDER" ] && printf '%s\n' "$FAKE_TAG" >> "$FAKE_ORDER"
[ -n "$FAKE_SLOW" ] && sleep "$FAKE_SLOW"
if [ -n "$FAKE_FAIL" ] && [ "$FAKE_FAIL" = "codex $*" ]; then echo "Error: boom" >&2; exit 1; fi
case "$*" in
  "plugin marketplace list --json")
    if [ -f "$p/fake-marketplace" ]; then
      printf '{"marketplaces":[{"name":"workroom","root":"%s"}]}\n' "$(cat "$p/fake-marketplace")"
    else echo '{"marketplaces":[]}'; fi;;
  "plugin list --marketplace workroom --json")
    if [ -f "$p/fake-plugin" ]; then
      printf '{"installed":[{"pluginId":"workroom-hooks@workroom","enabled":%s}],"available":[]}\n' "$(cat "$p/fake-plugin")"
    else echo '{"installed":[],"available":[]}'; fi;;
  "plugin marketplace add "*) printf '%s' "$4" > "$p/fake-marketplace"; echo added;;
  "plugin add workroom-hooks@workroom") echo true > "$p/fake-plugin";;
  "plugin remove workroom-hooks@workroom") rm -f "$p/fake-plugin";;
  "plugin marketplace remove workroom")
    if [ -f "$p/fake-marketplace" ]; then rm -f "$p/fake-marketplace"
    else echo "Error: marketplace not configured" >&2; exit 1; fi;;
  *) echo "unexpected: $*" >&2; exit 9;;
esac
"#;

/// A throwaway home with the stand-ins on PATH and both programs' default profiles set up.
struct Bench {
    dir: Scratch,
    home: PathBuf,
    bin: PathBuf,
    log: PathBuf,
    env: BTreeMap<String, String>,
}

impl Bench {
    fn new(name: &str) -> Bench {
        let dir = Scratch::new(name);
        let home = dir.join("home");
        let bin = dir.join("bin");
        fs::create_dir_all(home.join(".claude")).unwrap();
        fs::create_dir_all(home.join(".codex")).unwrap();
        fs::create_dir(&bin).unwrap();
        script(&bin.join("claude"), FAKE_CLAUDE);
        script(&bin.join("codex"), FAKE_CODEX);
        let log = dir.join("log");
        let env = BTreeMap::from([
            ("HOME".to_string(), home.to_string_lossy().into_owned()),
            (
                "PATH".to_string(),
                format!("{}:/usr/bin:/bin", bin.display()),
            ),
            ("FAKE_LOG".to_string(), log.to_string_lossy().into_owned()),
        ]);
        Bench {
            dir,
            home,
            bin,
            log,
            env,
        }
    }

    fn set(&mut self, name: &str, value: impl Into<String>) {
        self.env.insert(name.into(), value.into());
    }

    fn machine(&self) -> Machine {
        Machine {
            home: self.home.clone(),
            env: self.env.clone(),
            timeout: Duration::from_secs(20),
            deadline: Instant::now() + Duration::from_secs(120),
        }
    }

    fn folder(&self) -> PathBuf {
        self.home.join(FOLDER)
    }

    /// The command lines run since the last call, as `program|variable|arguments`.
    fn ran(&self) -> Vec<String> {
        let text = fs::read_to_string(&self.log).unwrap_or_default();
        let _ = fs::remove_file(&self.log);
        text.lines().map(str::to_string).collect()
    }
}

fn shapes(reports: &[Report]) -> Vec<(&str, String, State, bool)> {
    reports
        .iter()
        .map(|report| {
            (
                report.agent,
                report.path.clone(),
                report.state,
                report.changed,
            )
        })
        .collect()
}

fn path(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

/// fails_when=install doesn't run each program's own plugin commands with the folder, runs them
/// again once installed, rewrites the folder's files, or remove leaves the plugin or the folder
#[test]
fn install_adds_the_plugin_once_and_remove_takes_it_and_the_folder() {
    let bench = Bench::new("agent-hooks-cycle");
    let claude = path(&bench.home.join(".claude"));
    let codex = path(&bench.home.join(".codex"));
    let folder = path(&bench.folder());
    let lists = |codex_home: &str| {
        vec![
            "claude|unset|plugin marketplace list --json".to_string(),
            format!("codex|{codex_home}|plugin marketplace list --json"),
        ]
    };

    let status = status(&bench.machine()).profiles;
    assert_eq!(
        shapes(&status),
        [
            ("claude", claude.clone(), State::NotInstalled, false),
            ("codex", codex.clone(), State::NotInstalled, false),
        ]
    );
    assert_eq!(bench.ran(), lists("unset"));

    let installed = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(
        shapes(&installed),
        [
            ("claude", claude.clone(), State::Installed, true),
            ("codex", codex.clone(), State::Installed, true),
        ]
    );
    assert_eq!(
        bench.ran(),
        [
            "claude|unset|plugin marketplace list --json".to_string(),
            format!("claude|unset|plugin marketplace add {folder} --scope user"),
            "claude|unset|plugin install workroom-hooks@workroom --scope user".to_string(),
            "codex|unset|plugin marketplace list --json".to_string(),
            format!("codex|unset|plugin marketplace add {folder}"),
            "codex|unset|plugin add workroom-hooks@workroom".to_string(),
        ]
    );
    for (name, contents) in FILES {
        assert_eq!(
            fs::read_to_string(bench.folder().join(name)).unwrap(),
            *contents
        );
    }
    // Nothing else is in the folder: no staging file, no marker, no record.
    let mut entries: Vec<String> = fs::read_dir(bench.folder())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    entries.sort();
    assert_eq!(entries, [".claude-plugin", ".codex-plugin", "hooks"]);
    let record: Value =
        serde_json::from_slice(&fs::read(bench.home.join(RECORD)).unwrap()).unwrap();
    assert_eq!(record["claude"][0], claude.as_str());
    assert_eq!(record["codex"][0], codex.as_str());

    // Installed and current: only the lists, and the folder's files aren't written again.
    let inode = fs::metadata(bench.folder().join("hooks/hooks.json"))
        .unwrap()
        .ino();
    let again = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(
        shapes(&again),
        [
            ("claude", claude.clone(), State::Installed, false),
            ("codex", codex.clone(), State::Installed, false),
        ]
    );
    assert_eq!(
        bench.ran(),
        [
            "claude|unset|plugin marketplace list --json",
            "claude|unset|plugin list --json",
            "codex|unset|plugin marketplace list --json",
            "codex|unset|plugin list --marketplace workroom --json",
        ]
    );
    assert_eq!(
        fs::metadata(bench.folder().join("hooks/hooks.json"))
            .unwrap()
            .ino(),
        inode
    );
    assert_eq!(
        states(&status_of(&bench)),
        [State::Installed, State::Installed]
    );
    bench.ran();

    let removed = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(
        shapes(&removed),
        [
            ("claude", claude.clone(), State::NotInstalled, true),
            ("codex", codex.clone(), State::NotInstalled, true),
        ]
    );
    assert_eq!(
        bench.ran(),
        [
            "claude|unset|plugin marketplace list --json",
            "claude|unset|plugin list --json",
            "claude|unset|plugin marketplace remove workroom",
            "codex|unset|plugin marketplace list --json",
            "codex|unset|plugin list --marketplace workroom --json",
            "codex|unset|plugin remove workroom-hooks@workroom",
            "codex|unset|plugin marketplace remove workroom",
        ]
    );
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home), Record::default());
    // The folder's parents stay: they may hold Workroom's other state.
    assert!(bench.home.join(".local/share/workroom").is_dir());

    // Removing again finds nothing to do, and runs nothing to find it.
    assert!(bench.home.join(RECORD).exists());
    assert!(remove(&bench.machine(), &Who::All).profiles.is_empty());
    assert_eq!(bench.ran(), Vec::<String>::new());
}

fn states(reports: &[Report]) -> Vec<State> {
    reports.iter().map(|report| report.state).collect()
}

fn status_of(bench: &Bench) -> Vec<Report> {
    status(&bench.machine()).profiles
}

/// fails_when=a `CLAUDE_CONFIG_DIR` profile or `CODEX_HOME` doesn't get its own install with its
/// variable, the default profile gets the variable, or a removal misses a profile the variable no
/// longer names
#[test]
fn each_claude_profile_and_codex_home_gets_its_own_install() {
    let mut bench = Bench::new("agent-hooks-profiles");
    let alt = bench.dir.join("claude-alt");
    let codex_home = bench.dir.join("codex-home");
    fs::create_dir(&alt).unwrap();
    fs::create_dir(&codex_home).unwrap();
    bench.set("CLAUDE_CONFIG_DIR", path(&alt));
    bench.set("CODEX_HOME", path(&codex_home));
    let folder = path(&bench.folder());

    let installed = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(
        shapes(&installed),
        [
            ("claude", path(&alt), State::Installed, true),
            (
                "claude",
                path(&bench.home.join(".claude")),
                State::Installed,
                true
            ),
            ("codex", path(&codex_home), State::Installed, true),
        ]
    );
    let ran = bench.ran();
    let alt = path(&alt);
    assert!(ran.contains(&format!(
        "claude|{alt}|plugin marketplace add {folder} --scope user"
    )));
    assert!(ran.contains(&format!(
        "claude|unset|plugin marketplace add {folder} --scope user"
    )));
    let codex_shown = path(&codex_home);
    assert!(ran.contains(&format!(
        "codex|{codex_shown}|plugin marketplace add {folder}"
    )));
    assert!(bench.dir.join("claude-alt/fake-plugin").is_file());
    assert!(bench.home.join(".claude/fake-plugin").is_file());
    assert!(codex_home.join("fake-plugin").is_file());
    // `~/.codex` isn't Codex's home while `CODEX_HOME` moves it.
    assert!(!bench.home.join(".codex/fake-plugin").exists());

    // The variables gone, as in a shell that no longer sets them: the record finds them.
    bench.env.remove("CLAUDE_CONFIG_DIR");
    bench.env.remove("CODEX_HOME");
    let removed = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(
        shapes(&removed),
        [
            (
                "claude",
                path(&bench.home.join(".claude")),
                State::NotInstalled,
                true
            ),
            ("claude", alt.clone(), State::NotInstalled, true),
            (
                "codex",
                path(&bench.home.join(".codex")),
                State::NotInstalled,
                false
            ),
            ("codex", codex_shown.clone(), State::NotInstalled, true),
        ]
    );
    let ran = bench.ran();
    assert!(ran.contains(&format!("claude|{alt}|plugin marketplace remove workroom")));
    assert!(ran.contains(&format!(
        "codex|{codex_shown}|plugin marketplace remove workroom"
    )));
    assert!(!bench.dir.join("claude-alt/fake-marketplace").exists());
    assert!(!codex_home.join("fake-marketplace").exists());
}

/// fails_when=a program that isn't on PATH, or a profile that isn't set up, is run, written to or
/// reported as anything but `program-missing`
#[test]
fn a_missing_program_or_profile_is_program_missing_and_gets_nothing() {
    let mut bench = Bench::new("agent-hooks-missing");
    fs::remove_file(bench.bin.join("codex")).unwrap();
    fs::remove_dir(bench.home.join(".claude")).unwrap();
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(
        states(&reports),
        [State::ProgramMissing, State::ProgramMissing]
    );
    assert!(
        reports[0]
            .message
            .as_deref()
            .unwrap()
            .contains("isn't set up in this profile"),
        "{reports:?}"
    );
    assert_eq!(reports[1].message.as_deref(), Some("`codex` isn't on PATH"));
    assert_eq!(bench.ran(), Vec::<String>::new());
    assert!(!bench.home.join(".claude").exists());
    // Only who wants it is recorded: no profile took it.
    assert_eq!(
        read_record(&bench.home),
        Record {
            owners: BTreeSet::from([CLI_OWNER.to_string()]),
            ..Record::default()
        }
    );

    // No PATH at all.
    bench.env.remove("PATH");
    assert_eq!(
        states(&status(&bench.machine()).profiles),
        [State::ProgramMissing, State::ProgramMissing]
    );
}

/// fails_when=a failing or hanging command isn't reported `failed` with why, or a removal that
/// failed somewhere still takes away the folder Claude reads in place
#[test]
fn a_command_that_fails_or_hangs_is_reported_and_a_failed_removal_keeps_the_folder() {
    let mut bench = Bench::new("agent-hooks-failed");
    bench.set(
        "FAKE_FAIL",
        "claude plugin install workroom-hooks@workroom --scope user",
    );
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(states(&reports), [State::Failed, State::Installed]);
    assert_eq!(
        reports[0].message.as_deref(),
        Some(
            "`claude plugin install workroom-hooks@workroom --scope user` exited 1: boom: plugin \
             install workroom-hooks@workroom --scope user"
        )
    );
    // The marketplace went in, so the profile is recorded for a removal to look at.
    let record: Value =
        serde_json::from_slice(&fs::read(bench.home.join(RECORD)).unwrap()).unwrap();
    assert_eq!(record["claude"].as_array().unwrap().len(), 1);

    // Installing again finishes it.
    bench.env.remove("FAKE_FAIL");
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(
        shapes(&reports)[0],
        (
            "claude",
            path(&bench.home.join(".claude")),
            State::Installed,
            true
        )
    );

    bench.set("FAKE_FAIL", "codex plugin marketplace remove workroom");
    let reports = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(states(&reports), [State::NotInstalled, State::Failed]);
    assert_eq!(
        reports[1].message.as_deref(),
        Some("`codex plugin marketplace remove workroom` exited 1: Error: boom")
    );
    assert_eq!(
        reports.iter().map(|report| report.kept).collect::<Vec<_>>(),
        [false, true],
        "the failed one is kept"
    );
    assert!(folder_is_whole(&bench.folder(), FILES));
    let record: Value =
        serde_json::from_slice(&fs::read(bench.home.join(RECORD)).unwrap()).unwrap();
    assert_eq!(record["claude"].as_array().unwrap().len(), 0);
    assert_eq!(record["codex"].as_array().unwrap().len(), 1);
    bench.env.remove("FAKE_FAIL");
    assert_eq!(
        states(&remove(&bench.machine(), &Who::All).profiles),
        [State::NotInstalled, State::NotInstalled]
    );
    assert!(!bench.folder().exists());

    // A list that hangs is ended at the timeout.
    bench.set("FAKE_HANG", "1");
    let mut machine = bench.machine();
    machine.timeout = Duration::from_millis(500);
    let started = std::time::Instant::now();
    let reports = status(&machine).profiles;
    assert!(started.elapsed() < Duration::from_secs(10));
    assert_eq!(reports[0].state, State::Failed);
    assert_eq!(
        reports[0].message.as_deref(),
        Some("`claude plugin marketplace list --json` took longer than 0.5 s")
    );
}

/// fails_when=a `workroom` marketplace from somewhere else is replaced or removed, or a plugin the
/// user turned off is turned back on
#[test]
fn another_workroom_marketplace_and_a_plugin_turned_off_are_left_as_they_are() {
    let bench = Bench::new("agent-hooks-others");
    fs::write(
        bench.home.join(".claude/fake-marketplace"),
        "/somewhere/else",
    )
    .unwrap();
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(states(&reports), [State::Failed, State::Installed]);
    assert_eq!(
        reports[0].message.as_deref(),
        Some(
            "Claude Code already has a marketplace named workroom, from /somewhere/else, which \
             isn't Workroom's, so it was left as it is"
        )
    );
    assert_eq!(
        states(&status_of(&bench)),
        [State::Failed, State::Installed]
    );
    let _ = bench.ran();
    let reports = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(states(&reports), [State::NotInstalled, State::NotInstalled]);
    assert!(
        !bench
            .ran()
            .iter()
            .any(|line| line.starts_with("claude|") && line.contains("remove"))
    );
    assert_eq!(
        fs::read_to_string(bench.home.join(".claude/fake-marketplace")).unwrap(),
        "/somewhere/else"
    );

    // Turned off in Codex: installing leaves it off.
    fs::remove_file(bench.home.join(".claude/fake-marketplace")).unwrap();
    install(&bench.machine(), CLI_OWNER);
    fs::write(bench.home.join(".codex/fake-plugin"), "false").unwrap();
    let _ = bench.ran();
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(states(&reports), [State::Installed, State::NotInstalled]);
    assert_eq!(
        reports[1].message.as_deref(),
        Some("turned off in Codex, so Workroom leaves it off")
    );
    assert!(!bench.ran().iter().any(|line| line.contains("plugin add")));
    assert_eq!(
        fs::read_to_string(bench.home.join(".codex/fake-plugin")).unwrap(),
        "false"
    );
}

/// fails_when=status calls a Claude plugin installed when the folder Claude reads it from is
/// gone, calls Codex's not installed for it although Codex runs its own copy, or install doesn't
/// put the folder back
#[test]
fn a_missing_folder_is_not_installed_for_claude_until_install_puts_it_back() {
    let bench = Bench::new("agent-hooks-folder");
    install(&bench.machine(), CLI_OWNER);
    fs::remove_file(bench.folder().join("hooks/hooks.json")).unwrap();
    let reports = status(&bench.machine()).profiles;
    assert_eq!(states(&reports), [State::NotInstalled, State::Installed]);
    assert_eq!(reports[1].message, None);
    // The whole folder gone: the same.
    remove_plugin_folder(&bench.folder());
    assert!(!bench.folder().exists());
    let reports = status(&bench.machine()).profiles;
    assert_eq!(states(&reports), [State::NotInstalled, State::Installed]);
    assert!(
        reports[0]
            .message
            .as_deref()
            .unwrap()
            .contains("is missing or changed")
    );
    let reports = install(&bench.machine(), CLI_OWNER).profiles;
    assert_eq!(states(&reports), [State::Installed, State::Installed]);
    assert!(folder_is_whole(&bench.folder(), FILES));
}

/// fails_when=removing the folder takes anything but Workroom's own files with their bytes, or
/// follows a link
#[test]
fn removing_the_folder_keeps_whatever_else_is_in_it() {
    let dir = Scratch::new("agent-hooks-keep");
    let folder = dir.join("agent-plugin");
    write_folder(&folder, FILES).unwrap();
    fs::write(folder.join("hooks/mine.json"), "{}").unwrap();
    fs::write(
        folder.join(".claude-plugin/plugin.json"),
        "{\"edited\":true}",
    )
    .unwrap();
    let elsewhere = dir.join("elsewhere.json");
    fs::write(&elsewhere, FILES[4].1).unwrap();
    fs::remove_file(folder.join("hooks/hooks.json")).unwrap();
    std::os::unix::fs::symlink(&elsewhere, folder.join("hooks/hooks.json")).unwrap();
    remove_plugin_folder(&folder);
    let mut left = Vec::new();
    let mut folders = vec![folder.clone()];
    while let Some(next) = folders.pop() {
        for entry in fs::read_dir(&next).unwrap() {
            let path = entry.unwrap().path();
            if fs::symlink_metadata(&path).unwrap().is_dir() {
                folders.push(path);
            } else {
                left.push(
                    path.strip_prefix(&folder)
                        .unwrap()
                        .to_string_lossy()
                        .into_owned(),
                );
            }
        }
    }
    left.sort();
    assert_eq!(
        left,
        [
            ".claude-plugin/plugin.json",
            "hooks/hooks.json",
            "hooks/mine.json"
        ]
    );
    assert!(elsewhere.is_file());
    assert!(!folder.join(".codex-plugin").exists());

    // Writing it again replaces the link and the edit, and only those.
    write_folder(&folder, FILES).unwrap();
    assert!(folder_is_whole(&folder, FILES));
    assert!(folder.join("hooks/mine.json").is_file());
    assert_eq!(fs::read_to_string(&elsewhere).unwrap(), FILES[4].1);
}

// MARK: - What a removal keeps, owners, the lock and the time

fn owners(names: &[&str]) -> BTreeSet<String> {
    names.iter().map(|name| name.to_string()).collect()
}

/// fails_when=a recorded profile whose program a removal can't find (while its folder is there)
/// is forgotten, or the plugin folder is taken away while it is kept; or a profile whose folder is
/// gone is kept
#[test]
fn a_removal_keeps_a_recorded_profile_it_could_not_reach_and_the_folder() {
    let bench = Bench::new("agent-hooks-unreached");
    let codex_home = path(&bench.home.join(".codex"));
    install(&bench.machine(), CLI_OWNER);
    // As a login shell that timed out, or a PATH only fish sets: no `codex` this time.
    fs::remove_file(bench.bin.join("codex")).unwrap();
    bench.ran();
    let reports = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(
        shapes(&reports),
        [
            (
                "claude",
                path(&bench.home.join(".claude")),
                State::NotInstalled,
                true
            ),
            ("codex", codex_home.clone(), State::ProgramMissing, false),
        ]
    );
    assert_eq!(
        reports[1].message.as_deref(),
        Some(
            "`codex` isn't on PATH; it was installed here, so it stays recorded, and the plugin \
             folder stays, until a removal can reach it"
        )
    );
    assert!(!reports[0].kept, "removed: not kept");
    assert!(reports[1].kept, "kept in the record, and said so");
    let json = serde_json::to_value(&reports).unwrap();
    assert_eq!(json[1]["kept"], true);
    assert!(json[0].get("kept").is_none(), "written only when true");
    let record = read_record(&bench.home);
    assert_eq!(record.claude, Vec::<PathBuf>::new());
    assert_eq!(record.codex, [bench.home.join(".codex")]);
    // Claude no longer names it, but Codex still has it, so the folder stays.
    assert!(folder_is_whole(&bench.folder(), FILES));
    assert!(bench.home.join(".codex/fake-plugin").is_file());

    // `codex` found again: the removal finishes, and takes the folder.
    script(&bench.bin.join("codex"), FAKE_CODEX);
    let reports = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(states(&reports), [State::NotInstalled, State::NotInstalled]);
    assert!(reports.iter().all(|report| !report.kept));
    assert!(!bench.home.join(".codex/fake-plugin").exists());
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home), Record::default());

    // A profile whose folder is gone has nothing left to remove: it isn't kept.
    install(&bench.machine(), CLI_OWNER);
    fs::remove_file(bench.bin.join("codex")).unwrap();
    for name in ["fake-marketplace", "fake-plugin"] {
        fs::remove_file(bench.home.join(".codex").join(name)).unwrap();
    }
    fs::remove_dir(bench.home.join(".codex")).unwrap();
    let reports = remove(&bench.machine(), &Who::All).profiles;
    assert_eq!(
        states(&reports),
        [State::NotInstalled, State::ProgramMissing]
    );
    assert!(
        !reports[1]
            .message
            .as_deref()
            .unwrap()
            .contains("stays recorded")
    );
    assert!(!reports[1].kept, "nothing left there: not kept");
    assert_eq!(read_record(&bench.home), Record::default());
    assert!(!bench.folder().exists());
}

/// fails_when=one owner's removal takes away the plugin another owner still wants, runs a program
/// to keep it, or the last owner's removal (or `--all`) doesn't uninstall it
#[test]
fn each_owner_keeps_the_plugin_until_the_last_one_removes_it() {
    let bench = Bench::new("agent-hooks-owners");
    let stable = "dev.workroom.app";
    let nightly = "dev.workroom.app.nightly";
    install(&bench.machine(), stable);
    let ran = install(&bench.machine(), nightly);
    assert_eq!(ran.owners, owners(&[stable, nightly]));
    assert_eq!(states(&ran.profiles), [State::Installed, State::Installed]);
    bench.ran();

    // Stable's Labs turned off: Nightly still wants it, so nothing runs and nothing goes.
    for _ in 0..2 {
        let ran = remove(&bench.machine(), &Who::Owner(stable.into()));
        assert_eq!(ran.profiles, Vec::<Report>::new());
        assert_eq!(ran.owners, owners(&[nightly]));
        assert_eq!(bench.ran(), Vec::<String>::new());
    }
    assert!(folder_is_whole(&bench.folder(), FILES));
    let status = status(&bench.machine());
    assert_eq!(status.owners, owners(&[nightly]));
    assert_eq!(
        states(&status.profiles),
        [State::Installed, State::Installed]
    );

    // The last owner's removal uninstalls it.
    let ran = remove(&bench.machine(), &Who::Owner(nightly.into()));
    assert_eq!(
        states(&ran.profiles),
        [State::NotInstalled, State::NotInstalled]
    );
    assert!(ran.owners.is_empty());
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home), Record::default());

    // `--all` uninstalls it whoever wants it.
    install(&bench.machine(), stable);
    install(&bench.machine(), nightly);
    let ran = remove(&bench.machine(), &Who::All);
    assert_eq!(
        states(&ran.profiles),
        [State::NotInstalled, State::NotInstalled]
    );
    assert!(ran.owners.is_empty());
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home), Record::default());
}

/// fails_when=a removal with no record and no folder runs `claude` or `codex`, reads the login
/// environment's programs, or writes anything (the record, the lock, their folder)
#[test]
fn a_removal_with_nothing_installed_runs_nothing() {
    let bench = Bench::new("agent-hooks-noop");
    for who in [Who::All, Who::Owner("dev.workroom.app".into())] {
        let ran = remove(&bench.machine(), &who);
        assert_eq!(ran.profiles, Vec::<Report>::new());
        assert!(ran.owners.is_empty());
    }
    assert_eq!(bench.ran(), Vec::<String>::new());
    assert!(!bench.home.join(".local").exists());

    // A folder with no record is still looked for.
    write_folder(&bench.folder(), FILES).unwrap();
    let ran = remove(&bench.machine(), &Who::All);
    assert_eq!(
        states(&ran.profiles),
        [State::NotInstalled, State::NotInstalled]
    );
    assert_eq!(bench.ran().len(), 2);
    assert!(!bench.folder().exists());
}

/// fails_when=an install and a removal that overlap interleave their commands, or end with the
/// plugin taken away although an owner still wants it; or a run that can't get the lock in time
/// runs anything or writes the record
#[test]
fn installs_and_removals_take_turns_under_the_lock() {
    let mut bench = Bench::new("agent-hooks-lock");
    install(&bench.machine(), "stable");
    bench.ran();
    let order = bench.dir.join("order");
    bench.set("FAKE_ORDER", path(&order));
    bench.set("FAKE_SLOW", "0.1");
    let mut removing = bench.machine();
    removing.env.insert("FAKE_TAG".into(), "remove".into());
    let mut installing = bench.machine();
    installing.env.insert("FAKE_TAG".into(), "install".into());

    let remover = std::thread::spawn(move || remove(&removing, &Who::Owner("stable".into())));
    // The removal first, so both run their commands, one after the other: once its first command
    // has logged, it holds the lock.
    let waited = Instant::now();
    while !order.exists() {
        assert!(
            waited.elapsed() < Duration::from_secs(20),
            "the removal never ran"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    let installer = std::thread::spawn(move || install(&installing, "nightly"));
    let removed = remover.join().unwrap();
    let installed = installer.join().unwrap();

    let tags: Vec<String> = fs::read_to_string(&order)
        .unwrap()
        .lines()
        .map(str::to_string)
        .collect();
    let mut runs = tags.clone();
    runs.dedup();
    assert_eq!(runs, ["remove", "install"], "{tags:?}");
    assert_eq!(
        states(&removed.profiles),
        [State::NotInstalled, State::NotInstalled]
    );
    assert_eq!(
        states(&installed.profiles),
        [State::Installed, State::Installed]
    );
    assert_eq!(installed.owners, owners(&["nightly"]));
    // What the record says is what the programs have.
    let record = read_record(&bench.home);
    assert_eq!(record.owners, owners(&["nightly"]));
    assert_eq!(record.claude, [bench.home.join(".claude")]);
    assert!(bench.home.join(".claude/fake-plugin").is_file());
    assert!(bench.home.join(".codex/fake-plugin").is_file());
    assert!(folder_is_whole(&bench.folder(), FILES));
    assert!(
        bench.home.join(LOCK).is_file(),
        "the lock file is never deleted"
    );

    // Another run holds the lock past this one's time: it fails, runs nothing, writes nothing.
    let held = fs::File::open(bench.home.join(LOCK)).unwrap();
    use std::os::fd::AsRawFd as _;
    // SAFETY: the descriptor belongs to `held`, open for the call.
    assert_eq!(unsafe { libc::flock(held.as_raw_fd(), libc::LOCK_EX) }, 0);
    bench.ran();
    let before = fs::read(bench.home.join(RECORD)).unwrap();
    let mut machine = bench.machine();
    machine.deadline = Instant::now() + Duration::from_millis(300);
    for ran in [install(&machine, "dev"), remove(&machine, &Who::All)] {
        assert_eq!(states(&ran.profiles), [State::Failed, State::Failed]);
        assert_eq!(ran.profiles[0].message.as_deref(), Some("timed out"));
    }
    assert_eq!(bench.ran(), Vec::<String>::new());
    assert_eq!(fs::read(bench.home.join(RECORD)).unwrap(), before);
    drop(held);
}

/// fails_when=a run goes on past its overall time, runs a command once the time is up, reports
/// those steps as anything but `failed: timed out`, or doesn't write the record
#[test]
fn a_run_ends_at_its_overall_time_and_still_writes_the_record() {
    let mut bench = Bench::new("agent-hooks-budget");
    install(&bench.machine(), CLI_OWNER);
    bench.ran();
    bench.set("FAKE_SLOW", "5");
    let mut machine = bench.machine();
    machine.deadline = Instant::now() + Duration::from_millis(300);
    let started = Instant::now();
    let reports = remove(&machine, &Who::All).profiles;
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "{:?}",
        started.elapsed()
    );
    assert_eq!(states(&reports), [State::Failed, State::Failed]);
    for report in &reports {
        assert_eq!(report.message.as_deref(), Some("timed out"));
    }
    // Only Claude's first list started; Codex's never ran.
    assert_eq!(bench.ran(), ["claude|unset|plugin marketplace list --json"]);
    // Both stay recorded, to remove next time, and so does the folder.
    let record = read_record(&bench.home);
    assert_eq!(record.claude, [bench.home.join(".claude")]);
    assert_eq!(record.codex, [bench.home.join(".codex")]);
    assert!(folder_is_whole(&bench.folder(), FILES));

    // An install out of time still records who wants it.
    machine.deadline = Instant::now();
    let ran = install(&machine, "late");
    assert_eq!(states(&ran.profiles), [State::Failed, State::Failed]);
    assert_eq!(bench.ran(), Vec::<String>::new());
    assert_eq!(read_record(&bench.home).owners, owners(&["late"]));
}

// MARK: - The extension, with stand-in pi and oh-my-pi

/// A stand-in `pi`, as `FAKE_CLAUDE` is one for Claude: it keeps the package it was told to
/// install in its agent folder, and lists it as pi 1.8.0 does (its source as its settings keep
/// it, relative to the agent folder, then where it is installed).
const FAKE_PI: &str = r#"#!/bin/sh
p="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
printf 'pi|%s|%s\n' "${PI_CODING_AGENT_DIR-unset}" "$*" >> "$FAKE_LOG"
if [ -n "$FAKE_FAIL" ] && [ "$FAKE_FAIL" = "pi $*" ]; then echo "Error: boom" >&2; exit 1; fi
case "$1" in
  list)
    if [ -f "$p/fake-package" ]; then
      source=$(cat "$p/fake-package")
      printf 'User packages:\n  %s\n' "$source"
      if [ -d "$source" ]; then printf '    %s\n' "$source"; fi
    else echo 'No packages installed.'; fi;;
  install) printf '%s' "$2" > "$p/fake-package"; echo "Installed $2";;
  remove)
    if [ -f "$p/fake-package" ]; then rm -f "$p/fake-package"; echo "Removed $2"
    else echo "No matching package found for $2" >&2; exit 1; fi;;
  *) echo "unexpected: $*" >&2; exit 9;;
esac
"#;

/// fails_when=a source pi lists relative to its agent folder is read from anywhere else, so the
/// extension is installed again on every look; or a package from another folder is taken for it
#[test]
fn a_package_pi_lists_only_by_its_relative_source_is_found_from_the_agent_folder() {
    let bench = bench_with_pi("agent-hooks-pi-relative");
    let pi = bench.home.join(".pi/agent");
    // As pi's settings keep a folder: relative to the agent folder, and no second line.
    let lists = |source: &str| format!("#!/bin/sh\nprintf 'User packages:\\n  {source}\\n'\n");
    super::install(&bench.machine(), CLI_OWNER);
    let state = |bench: &Bench| {
        of_the_extension(super::status(&bench.machine()))
            .into_iter()
            .find(|report| report.agent == "pi")
            .map(|report| report.state)
    };

    script(
        &bench.bin.join("pi"),
        &lists("../../.local/share/workroom/pi-extension"),
    );
    assert_eq!(state(&bench), Some(State::Installed));

    // The neighbouring property: the same name under another folder is not Workroom's.
    fs::create_dir_all(pi.join("pi-extension")).unwrap();
    script(&bench.bin.join("pi"), &lists("pi-extension"));
    assert_eq!(state(&bench), Some(State::NotInstalled));
}

/// fails_when=Pi's source isn't recognized after the extension folder disappears, and removal
/// forgets the profile while leaving Pi's relative source in place
#[test]
fn removes_pis_relative_source_even_when_the_extension_folder_is_missing() {
    let bench = bench_with_pi("agent-hooks-pi-missing-source");
    fs::remove_file(bench.bin.join("omp")).unwrap();
    let extension = bench.home.join(EXTENSION_FOLDER);
    super::install(&bench.machine(), CLI_OWNER);
    let registration = bench.home.join(".pi/agent/fake-package");
    fs::write(&registration, "../../.local/share/workroom/pi-extension").unwrap();
    fs::remove_dir_all(&extension).unwrap();
    let reports = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert!(reports[0].changed, "{reports:?}");
    assert!(!registration.exists());
    assert!(
        bench
            .ran()
            .contains(&format!("pi|unset|remove {}", extension.display()))
    );
}

/// fails_when=a filtered Pi package reports enabled despite disabling pi.ts, or a filter on a
/// different resource is mistaken for a disabled extension
#[test]
fn pi_package_filters_control_only_the_resources_they_name() {
    let bench = bench_with_pi("agent-hooks-pi-filters");
    super::install(&bench.machine(), CLI_OWNER);
    let source = "../../.local/share/workroom/pi-extension";
    let settings = bench.home.join(".pi/agent/settings.json");
    script(
        &bench.bin.join("pi"),
        &format!(
            "#!/bin/sh\n[ \"$1\" = list ] || exit 2\nprintf 'User packages:\\n  {source} (filtered)\\n    %s\\n' \"$HOME/{EXTENSION_FOLDER}\"\n"
        ),
    );
    for (mut filter, enabled) in [
        (serde_json::json!({"extensions": []}), false),
        (serde_json::json!({"extensions": ["-./pi.ts"]}), false),
        (serde_json::json!({"extensions": ["!*.ts"]}), false),
        (serde_json::json!({"extensions": ["other.ts"]}), false),
        (serde_json::json!({"autoload": false}), false),
        (
            serde_json::json!({"autoload": false, "extensions": ["+pi.ts"]}),
            true,
        ),
        (serde_json::json!({"extensions": ["!*.ts", "+pi.ts"]}), true),
        (serde_json::json!({"skills": []}), true),
    ] {
        filter["source"] = source.into();
        let contents = serde_json::json!({"packages": [filter]}).to_string();
        fs::write(&settings, &contents).unwrap();
        let reports = of_the_extension(super::status(&bench.machine()));
        if enabled {
            assert_eq!(reports[0].state, State::Installed, "{contents}");
        } else {
            assert_eq!(reports[0].state, State::NotInstalled, "{contents}");
            assert_eq!(
                reports[0].message.as_deref(),
                Some("turned off in Pi, so Workroom leaves it off")
            );
        }
    }
    let disabled = serde_json::json!({"packages": [{"source": source, "extensions": []}]});
    fs::write(&settings, disabled.to_string()).unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(reports[0].state, State::NotInstalled);
    assert!(!reports[0].changed);
    assert_eq!(fs::read_to_string(settings).unwrap(), disabled.to_string());
}

/// fails_when=a pi or oh-my-pi removal that cannot reach the program names the plugin's folder,
/// which is Claude's and Codex's, as the one that stays
#[test]
fn a_removal_that_cannot_reach_pi_says_the_extension_folder_stays() {
    let bench = bench_with_pi("agent-hooks-pi-unreached");
    super::install(&bench.machine(), CLI_OWNER);
    fs::remove_file(bench.bin.join("pi")).unwrap();
    let reports = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert_eq!(states(&reports)[0], State::ProgramMissing);
    assert!(reports[0].kept);
    assert_eq!(
        reports[0].message.as_deref(),
        Some(
            "`pi` isn't on PATH; it was installed here, so it stays recorded, and the extension \
             folder stays, until a removal can reach it"
        )
    );
    assert!(folder_is_whole(
        &bench.home.join(EXTENSION_FOLDER),
        EXTENSION_FILES
    ));
}

/// Oh My Pi 19.4.8 lists the path of the link in node_modules, not its target.
const OMP_LINK: &str = ".omp/plugins/node_modules/workroom-agent-extension";
const FAKE_OMP: &str = r#"#!/bin/sh
p="$HOME/.omp"
link="$p/plugins/node_modules/workroom-agent-extension"
printf 'omp|%s|%s\n' "${PI_CODING_AGENT_DIR-unset}" "$*" >> "$FAKE_LOG"
if [ -n "$FAKE_FAIL" ] && [ "$FAKE_FAIL" = "omp $*" ]; then echo "Error: boom" >&2; exit 1; fi
case "$*" in
  "plugin list --json")
    if [ -f "$link/package.json" ]; then
      on=true; [ -f "$p/fake-off" ] && on=false
      printf '{"npm":[{"name":"other","path":"/x","enabled":true},{"name":"workroom-agent-extension","version":"1.0.0","path":"%s","enabled":%s}],"marketplace":[]}\n' "$link" "$on"
    else echo '{"npm":[],"marketplace":[]}'; fi;;
  "plugin install "*) mkdir -p "${link%/*}" && ln -s "$3" "$link" && echo linked;;
  "plugin uninstall workroom-agent-extension") rm -f "$link";;
  *) echo "unexpected: $*" >&2; exit 9;;
esac
"#;

/// A [`Bench`] with pi and oh-my-pi set up too: the stand-ins on PATH and each one's default
/// agent folder there.
fn bench_with_pi(name: &str) -> Bench {
    let bench = Bench::new(name);
    fs::create_dir_all(bench.home.join(".pi/agent")).unwrap();
    fs::create_dir_all(bench.home.join(".omp/agent")).unwrap();
    script(&bench.bin.join("pi"), FAKE_PI);
    script(&bench.bin.join("omp"), FAKE_OMP);
    bench
}

/// The reports of pi and oh-my-pi alone.
fn of_the_extension(ran: Ran) -> Vec<Report> {
    ran.profiles
        .into_iter()
        .filter(|report| matches!(report.agent, "pi" | "omp"))
        .collect()
}

/// fails_when=the extension's package stops naming pi's and oh-my-pi's entry files, a file it
/// names isn't shipped, or the repository's folder holds an unshipped file outside tests
#[test]
fn the_extension_package_names_an_entry_for_each_program() {
    let file = |name: &str| {
        EXTENSION_FILES
            .iter()
            .find(|(file, _)| *file == name)
            .map(|(_, contents)| *contents)
    };
    let package: Value = serde_json::from_str(file("package.json").unwrap()).unwrap();
    assert_eq!(package["name"], EXTENSION);
    for (key, entry) in [("pi", "./pi.ts"), ("omp", "./omp.ts")] {
        assert_eq!(package[key]["extensions"], serde_json::json!([entry]));
        assert!(file(entry.trim_start_matches("./")).is_some());
    }
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("pi-extension");
    let found: BTreeSet<String> = fs::read_dir(&root)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| name != "workroom.test.mjs")
        .collect();
    let listed: BTreeSet<String> = EXTENSION_FILES
        .iter()
        .map(|(name, _)| name.to_string())
        .collect();
    assert_eq!(found, listed);
}

/// fails_when=pi or oh-my-pi is run, written to or reported as anything but `program-missing`
/// where it isn't set up, or the plugin's folder or record gains anything of theirs
#[test]
fn a_bench_without_pi_or_oh_my_pi_reports_them_missing() {
    let bench = Bench::new("agent-hooks-no-pi");
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(
        shapes(&reports),
        [
            (
                "pi",
                path(&bench.home.join(".pi/agent")),
                State::ProgramMissing,
                false
            ),
            (
                "omp",
                path(&bench.home.join(".omp/agent")),
                State::ProgramMissing,
                false
            ),
        ]
    );
    assert_eq!(reports[0].message.as_deref(), Some("`pi` isn't on PATH"));
    let record = read_record(&bench.home);
    assert!(record.pi.is_empty() && record.omp.is_empty());
    let text = fs::read_to_string(bench.home.join(RECORD)).unwrap();
    assert!(
        !text.contains("\"pi\"") && !text.contains("\"omp\""),
        "{text}"
    );
    assert!(!bench.home.join(".pi").exists() && !bench.home.join(".omp").exists());
    assert!(!bench.home.join(EXTENSION_FOLDER).exists());
    super::remove(&bench.machine(), &Who::All);
    assert!(!bench.folder().exists());
    assert!(!bench.home.join(EXTENSION_FOLDER).exists());
}

/// fails_when=the presence of the binaries alone creates an extension before either agent is set up
#[test]
fn no_extension_is_written_without_an_agent_profile() {
    let bench = Bench::new("agent-hooks-no-agent-folder");
    script(&bench.bin.join("pi"), FAKE_PI);
    script(&bench.bin.join("omp"), FAKE_OMP);
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::ProgramMissing; 2]);
    assert!(!bench.home.join(EXTENSION_FOLDER).exists());
}

/// fails_when=installation or removal follows a symlinked kit directory into another package
#[test]
fn never_installs_or_removes_through_a_linked_extension_folder() {
    let bench = bench_with_pi("agent-hooks-linked-folder");
    let folder = bench.home.join(EXTENSION_FOLDER);
    super::install(&bench.machine(), CLI_OWNER);
    let elsewhere = bench.dir.join("elsewhere");
    fs::rename(&folder, &elsewhere).unwrap();
    std::os::unix::fs::symlink(&elsewhere, &folder).unwrap();
    fs::remove_file(elsewhere.join("pi.ts")).unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Failed; 2]);
    assert!(!elsewhere.join("pi.ts").exists());
    super::remove(&bench.machine(), &Who::All);
    assert!(folder.is_symlink());
    assert!(elsewhere.join("workroom.ts").is_file());
    assert!(bench.home.join(OMP_LINK).is_symlink());
}

/// fails_when=a foreign entry permits a partial install, or a user edit is overwritten or deleted
/// just because the record proves an older version of the same file was ours
#[test]
fn extension_writes_require_proof_before_touching_any_file() {
    let bench = bench_with_pi("agent-hooks-foreign");
    let folder = bench.home.join(EXTENSION_FOLDER);
    fs::create_dir_all(&folder).unwrap();
    let ours = folder.join("workroom.ts");
    let foreign = folder.join("secret.txt");
    for path in [&foreign, &ours] {
        fs::write(path, "not ours").unwrap();
        let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
        assert_eq!(states(&reports), [State::Failed; 2]);
        assert!(!folder.join("package.json").exists());
        super::remove(&bench.machine(), &Who::All);
        assert_eq!(fs::read_to_string(path).unwrap(), "not ours");
        fs::remove_file(path).unwrap();
    }
    super::install(&bench.machine(), CLI_OWNER);
    fs::write(&ours, "my edits").unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Failed; 2]);
    super::remove(&bench.machine(), &Who::All);
    assert_eq!(fs::read_to_string(ours).unwrap(), "my edits");
}

/// fails_when=the receipt does not allow an upgrade of an older Workroom file, or a folder
/// that was empty before installation is removed along with the files
#[test]
fn upgrades_recorded_extension_bytes_and_keeps_a_preexisting_folder() {
    let bench = bench_with_pi("agent-hooks-upgrade");
    let folder = bench.home.join(EXTENSION_FOLDER);
    fs::create_dir_all(&folder).unwrap();
    super::install(&bench.machine(), CLI_OWNER);
    let previous = b"previous build";
    fs::write(folder.join("workroom.ts"), previous).unwrap();
    let mut record = read_record(&bench.home);
    record
        .extension
        .as_mut()
        .unwrap()
        .sha256
        .insert("workroom.ts".into(), sha256_hex(previous));
    write_record(&bench.home, &record);
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Installed; 2]);
    assert!(folder_is_whole(&folder, EXTENSION_FILES));
    super::remove(&bench.machine(), &Who::All);
    assert_eq!(fs::read_dir(&folder).unwrap().count(), 0);
}

/// fails_when=a staging name collision deletes someone else's file or publishes partial bytes
#[test]
fn a_staging_collision_does_not_own_the_existing_file() {
    let dir = Scratch::new("agent-hooks-staging");
    let staged = dir.join("staged");
    let target = dir.join("target");
    fs::write(&staged, "another install").unwrap();
    assert!(stage(&staged, &target, b"ours").is_err());
    assert_eq!(fs::read_to_string(&staged).unwrap(), "another install");
    assert!(!target.exists());
}

/// fails_when=a record link supplies ownership evidence, or a linked file in the extension
/// is taken for a previously installed file even when its target has exactly Workroom's bytes
#[test]
fn ownership_does_not_follow_record_or_extension_file_links() {
    let bench = bench_with_pi("agent-hooks-receipt-link");
    super::install(&bench.machine(), CLI_OWNER);
    let record = bench.home.join(RECORD);
    let moved = bench.dir.join("elsewhere");
    fs::rename(&record, &moved).unwrap();
    std::os::unix::fs::symlink(&moved, &record).unwrap();
    let reports = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert_eq!(states(&reports), [State::Failed; 2]);
    assert!(record.is_symlink());
    fs::remove_file(&record).unwrap();
    fs::rename(&moved, &record).unwrap();
    let file = bench.home.join(EXTENSION_FOLDER).join("pi.ts");
    fs::rename(&file, &moved).unwrap();
    std::os::unix::fs::symlink(&moved, &file).unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Failed; 2]);
    super::remove(&bench.machine(), &Who::All);
    assert!(file.is_symlink());
    assert!(moved.is_file());
}

/// fails_when=install doesn't have pi and oh-my-pi each install the extension's folder by its
/// path, runs that again once installed, changes the plugin's folder, or remove leaves the
/// package, the plugin, the record or the extension's folder
#[test]
fn the_extension_goes_into_pi_and_oh_my_pi_once_and_remove_takes_it_and_its_folder() {
    let bench = bench_with_pi("agent-hooks-extension");
    let pi = path(&bench.home.join(".pi/agent"));
    let omp = path(&bench.home.join(".omp/agent"));
    let extension = bench.home.join(EXTENSION_FOLDER);
    let folder = path(&extension);

    let reports = of_the_extension(super::status(&bench.machine()));
    assert_eq!(
        shapes(&reports),
        [
            ("pi", pi.clone(), State::NotInstalled, false),
            ("omp", omp.clone(), State::NotInstalled, false),
        ]
    );
    bench.ran();

    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(
        shapes(&reports),
        [
            ("pi", pi.clone(), State::Installed, true),
            ("omp", omp.clone(), State::Installed, true),
        ]
    );
    let ran: Vec<String> = bench
        .ran()
        .into_iter()
        .filter(|line| line.starts_with("pi|") || line.starts_with("omp|"))
        .collect();
    assert_eq!(
        ran,
        [
            "pi|unset|list".to_string(),
            format!("pi|unset|install {folder}"),
            "omp|unset|plugin list --json".to_string(),
            format!("omp|unset|plugin install {folder}"),
        ]
    );
    for (name, contents) in EXTENSION_FILES {
        assert_eq!(fs::read_to_string(extension.join(name)).unwrap(), *contents);
    }
    assert_eq!(
        fs::read_dir(&extension).unwrap().count(),
        EXTENSION_FILES.len()
    );
    // The plugin's folder holds only the plugin: nothing of the extension's changes its hash.
    assert!(folder_is_whole(&bench.folder(), FILES));
    assert!(!bench.folder().join("package.json").exists());
    let record = read_record(&bench.home);
    assert_eq!(record.pi, [PathBuf::from(&pi)]);
    assert_eq!(record.omp, [PathBuf::from(&omp)]);

    // Installed and current: only the lists.
    let again = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(
        shapes(&again),
        [
            ("pi", pi.clone(), State::Installed, false),
            ("omp", omp.clone(), State::Installed, false),
        ]
    );
    let ran = bench.ran();
    assert!(!ran.iter().any(|line| line.contains("install")), "{ran:?}");
    assert_eq!(
        states(&of_the_extension(super::status(&bench.machine()))),
        [State::Installed, State::Installed]
    );

    // Both read the folder in place: with a file of it gone, neither has the extension.
    fs::remove_file(extension.join("workroom.ts")).unwrap();
    let reports = of_the_extension(super::status(&bench.machine()));
    assert_eq!(states(&reports), [State::NotInstalled, State::NotInstalled]);
    assert!(
        reports[1]
            .message
            .as_deref()
            .unwrap()
            .contains("missing or changed"),
        "{reports:?}"
    );
    bench.ran();

    let removed = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert_eq!(
        shapes(&removed),
        [
            ("pi", pi.clone(), State::NotInstalled, true),
            ("omp", omp.clone(), State::NotInstalled, true),
        ]
    );
    let ran = bench.ran();
    assert!(
        ran.contains(&format!("pi|unset|remove {folder}")),
        "{ran:?}"
    );
    assert!(
        ran.contains(&"omp|unset|plugin uninstall workroom-agent-extension".to_string()),
        "{ran:?}"
    );
    assert!(!bench.home.join(".pi/agent/fake-package").exists());
    assert!(!bench.home.join(OMP_LINK).is_symlink());
    assert!(!extension.exists());
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home), Record::default());
}

/// fails_when=`PI_CODING_AGENT_DIR` isn't the agent folder both programs are installed into and
/// run with, or a removal misses it once the variable no longer names it
#[test]
fn the_agent_folder_variable_names_both_programs_folder() {
    let mut bench = bench_with_pi("agent-hooks-agent-dir");
    let alt = bench.dir.join("agent-alt");
    fs::create_dir(&alt).unwrap();
    let shown = path(&alt);
    bench.set("PI_CODING_AGENT_DIR", shown.clone());
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(
        shapes(&reports),
        [
            ("pi", shown.clone(), State::Installed, true),
            ("omp", shown.clone(), State::Installed, true),
        ]
    );
    let ran = bench.ran();
    assert!(ran.contains(&format!("pi|{shown}|list")), "{ran:?}");
    assert!(
        ran.contains(&format!("omp|{shown}|plugin list --json")),
        "{ran:?}"
    );
    assert!(alt.join("fake-package").exists());

    // The variable gone: the recorded folder is still found, and run with it named.
    bench.env.remove("PI_CODING_AGENT_DIR");
    let removed = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert!(
        shapes(&removed).contains(&("pi", shown.clone(), State::NotInstalled, true)),
        "{removed:?}"
    );
    assert!(!alt.join("fake-package").exists());
    assert_eq!(read_record(&bench.home), Record::default());
}

/// fails_when=an oh-my-pi plugin of the extension's name from somewhere else is taken for
/// Workroom's, or one the user turned off is turned back on or reported installed
#[test]
fn another_plugin_of_the_extensions_name_and_one_turned_off_are_left_as_they_are() {
    let bench = bench_with_pi("agent-hooks-omp-elsewhere");
    let link = bench.home.join(OMP_LINK);
    let elsewhere = bench.dir.join("elsewhere");
    fs::create_dir_all(link.parent().unwrap()).unwrap();
    fs::create_dir(&elsewhere).unwrap();
    fs::write(elsewhere.join("package.json"), "{}").unwrap();
    std::os::unix::fs::symlink(&elsewhere, &link).unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Installed, State::Failed]);
    assert!(
        reports[1].message.as_deref().unwrap().contains(&format!(
            "a plugin named {EXTENSION}, from {}",
            link.display()
        )),
        "{reports:?}"
    );
    let ran = bench.ran();
    assert!(
        !ran.iter()
            .any(|line| line.starts_with("omp|") && line.contains("install"))
    );

    // Workroom's own, turned off in oh-my-pi.
    assert_eq!(fs::read_link(&link).unwrap(), elsewhere);
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink(bench.home.join(EXTENSION_FOLDER), &link).unwrap();
    fs::write(bench.home.join(".omp/fake-off"), "").unwrap();
    let reports = of_the_extension(super::install(&bench.machine(), CLI_OWNER));
    assert_eq!(states(&reports), [State::Installed, State::NotInstalled]);
    assert_eq!(
        reports[1].message.as_deref(),
        Some("turned off in Oh My Pi, so Workroom leaves it off")
    );
}

/// fails_when=a failing pi command isn't reported `failed` with why, or a removal that failed
/// there takes away the folder pi still reads, or forgets the folder it must look in again
#[test]
fn a_pi_command_that_fails_is_reported_and_a_failed_removal_keeps_the_extensions_folder() {
    let mut bench = bench_with_pi("agent-hooks-pi-failed");
    let extension = bench.home.join(EXTENSION_FOLDER);
    super::install(&bench.machine(), CLI_OWNER);
    bench.set("FAKE_FAIL", format!("pi remove {}", extension.display()));
    let reports = of_the_extension(super::remove(&bench.machine(), &Who::All));
    assert_eq!(states(&reports), [State::Failed, State::NotInstalled]);
    assert!(
        reports[0].message.as_deref().unwrap().contains("boom"),
        "{reports:?}"
    );
    assert!(reports[0].kept);
    assert!(folder_is_whole(&extension, EXTENSION_FILES));
    // The plugin's folder went: no Claude or Codex profile is left with it.
    assert!(!bench.folder().exists());
    assert_eq!(read_record(&bench.home).pi, [bench.home.join(".pi/agent")]);
}
