//! The `workroom` CLI's contract (ADR 0013), run as a black box against this crate's own
//! `workroom`, or the binary `WORKROOM_BIN` names (the nightly and release workflows name the one
//! they ship). A run checks what a caller sees: the one JSON envelope on stdout, stderr, the exit
//! code and `kind`, and the config.json the command leaves behind.
//!
//! The Mac-only commands' groups (`list_`, `config_`, `include_archive_`, `base_`, `host_`,
//! `trust_`, `add_project_`, `delete_`, `delete_project_`, `claim_provisioned_`, `create_`) are
//! ignored off the Mac, where the binary answers them with `MacOnly` (ADR 0078): on Linux a run
//! covers `version_`, `update_`, `daemon_` and `completion_`, which work anywhere, and CI's macOS
//! `app` job runs the whole suite.
//!
//! Tests are named for their command group (`version_`, `update_`, `daemon_`, `open_`, `list_`,
//! `config_`, `include_archive_`, `base_`, `host_`, `trust_`, `completion_`, `add_project_`,
//! `delete_` (whose filter takes `delete_project_` too), `delete_project_`, `claim_provisioned_`,
//! `create_`), so a change can run only its own group's names.
//!
//! The JSON goldens are `testdata/contracts`, the files the app's `CLIContractTests.swift` checks
//! too, with the temporary HOME written as `/Users/dev`. `WORKROOM_CONTRACT_UPDATE=1` rewrites the
//! goldens this suite owns from the binary under test; it never rewrites the ones the app decodes
//! (`Owner::AppContract`), whose change is a hand edit beside `CLIContractTests.swift`, nor the
//! retired Go CLI's completion output (`Owner::Frozen`).
//!
//! Each run gets a cleared environment: only `PATH`, its own HOME and `WORKROOM_CONFIG`, and git
//! with no global or system config. Nothing a run does can reach the real home or config.
//!
//! Each run starts outside this test's process tree (`outside`), so a coding agent running the
//! suite is none of the binary's parents, and `trust`, `delete` and `delete-project`, which refuse
//! to run under one (#793), run as they do for a person. The `needs_the_user_` tests put a
//! stand-in coding agent above the binary instead.

mod outside;

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The temporary HOME's stand-in in every golden.
const GOLDEN_HOME: &str = "/Users/dev";

/// The binary under test, by an absolute path, since each run starts in its own directory:
/// `WORKROOM_BIN`, else this crate's own `workroom`.
fn binary() -> PathBuf {
    match std::env::var_os("WORKROOM_BIN") {
        Some(path) if !path.is_empty() => PathBuf::from(&path)
            .canonicalize()
            .unwrap_or_else(|error| panic!("WORKROOM_BIN {path:?}: {error}")),
        _ => PathBuf::from(env!("CARGO_BIN_EXE_workroom")),
    }
}

/// A throwaway HOME, removed when the test ends. Its path is symlink-resolved, as the CLI
/// canonicalizes paths, so it matches what the CLI prints.
struct Home {
    dir: PathBuf,
}

impl Home {
    /// A directory this run made itself: `create_dir` fails on any path that already exists, so a
    /// leftover from a killed run, or another run's live HOME, is skipped rather than reused, and
    /// only what this call created is ever removed.
    fn new(name: &str) -> Home {
        let parent = std::env::temp_dir();
        let pid = std::process::id();
        for attempt in 0u32.. {
            let dir = parent.join(format!("workroom-contract-{name}-{pid}-{attempt}"));
            match std::fs::create_dir(&dir) {
                Ok(()) => {
                    let dir = dir.canonicalize().expect("resolve HOME");
                    return Home { dir };
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => panic!("create HOME {}: {error}", dir.display()),
            }
        }
        unreachable!("u32 attempts ran out")
    }

    fn path(&self, relative: &str) -> PathBuf {
        self.dir.join(relative)
    }

    fn config_path(&self) -> PathBuf {
        self.path(".config/workroom/config.json")
    }

    /// Writes config.json as given, for the binary to read.
    fn write_config(&self, text: &str) {
        let path = self.config_path();
        std::fs::create_dir_all(path.parent().expect("config dir")).expect("create config dir");
        std::fs::write(path, text).expect("write config");
    }

    /// The environment every process in this HOME runs with, and nothing else.
    fn command(&self, program: impl AsRef<std::ffi::OsStr>, cwd: &Path) -> Command {
        let mut command = Command::new(program);
        command
            .env_clear()
            .current_dir(cwd)
            .env("PATH", std::env::var_os("PATH").unwrap_or_default())
            .env("HOME", &self.dir)
            .env("WORKROOM_CONFIG", self.config_path())
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@t")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@t");
        command
    }

    /// Runs the binary under test with `args`, from `cwd`. An argument may be any bytes, as a
    /// shell can pass, not only UTF-8.
    fn run<S: AsRef<OsStr>>(&self, cwd: &Path, args: &[S]) -> Run {
        self.run_program(&binary(), cwd, args)
    }

    /// Runs `program`, a copy of the binary under test, as [`Home::run`] runs that: with nothing on
    /// stdin, outside this test's process tree (`outside`), so a coding agent running the tests is
    /// none of its parents and `trust` and `delete` run as they do for a person (#793).
    fn run_program<S: AsRef<OsStr>>(&self, program: &Path, cwd: &Path, args: &[S]) -> Run {
        let mut command = self.command(program, cwd);
        command.args(args).stdin(std::process::Stdio::null());
        Run::from(args, outside::spawn(command, None).wait_with_output())
    }

    /// Runs the binary under test as [`Home::run`] does, with `stdin` (a pipe, not a terminal) as
    /// its standard input.
    fn run_with_stdin<S: AsRef<OsStr>>(&self, cwd: &Path, args: &[S], stdin: &[u8]) -> Run {
        let mut command = self.command(binary(), cwd);
        command.args(args);
        Run::from(
            args,
            outside::spawn(command, Some(stdin)).wait_with_output(),
        )
    }

    /// Runs the binary under test as [`Home::run`] does, under a stand-in coding agent: a
    /// `#!/bin/sh` script named `agent` (`claude`, `codex`), outside this test's process tree, so
    /// the agent is the binary's only one. With `through_a_shell` the script runs it from a shell
    /// of its own, as an agent's tool runs a command, so the agent is its grandparent. `stdin`,
    /// when given, is the binary's standard input; nothing otherwise.
    fn run_under_agent(
        &self,
        agent: &str,
        through_a_shell: bool,
        cwd: &Path,
        args: &[&str],
        stdin: Option<&[u8]>,
    ) -> Run {
        use std::os::unix::fs::PermissionsExt;
        let folder = self.path(if through_a_shell {
            "agents/through-a-shell"
        } else {
            "agents/direct"
        });
        std::fs::create_dir_all(&folder).expect("agents folder");
        let script = folder.join(agent);
        // Not the last command, so no shell execs the binary in its own place.
        let body = if through_a_shell {
            "#!/bin/sh\n/bin/sh -c '\"$@\"; status=$?; exit $status' sh \"$@\"\nexit $?\n"
        } else {
            "#!/bin/sh\n\"$@\"\nexit $?\n"
        };
        std::fs::write(&script, body).expect("write the stand-in agent");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
            .expect("make the stand-in agent executable");
        let mut command = self.command(&script, cwd);
        command.arg(binary()).args(args);
        if stdin.is_none() {
            command.stdin(std::process::Stdio::null());
        }
        Run::from(args, outside::spawn(command, stdin).wait_with_output())
    }

    /// Runs git in `dir`, which must succeed.
    fn git(&self, dir: &Path, args: &[&str]) {
        let output = self
            .command("git", dir)
            .args(args)
            .output()
            .expect("run git");
        assert!(
            output.status.success(),
            "git {args:?} in {}: {}",
            dir.display(),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    /// A git repository with one commit on `main`, at `relative`.
    fn repo(&self, relative: &str) -> PathBuf {
        let dir = self.path(relative);
        std::fs::create_dir_all(&dir).expect("create repo dir");
        self.git(&dir, &["init", "-q", "-b", "main"]);
        self.git(
            &dir,
            &[
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "first",
            ],
        );
        dir
    }

    /// `text` with this HOME written as the goldens write it.
    fn normalize(&self, text: &str) -> String {
        text.replace(&*self.dir.to_string_lossy(), GOLDEN_HOME)
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// One finished run of the binary under test.
struct Run {
    args: String,
    code: i32,
    stdout: String,
    stderr: String,
}

impl Run {
    fn from<S: AsRef<OsStr>>(args: &[S], output: std::process::Output) -> Run {
        Run {
            args: args
                .iter()
                .map(|arg| arg.as_ref().to_string_lossy())
                .collect::<Vec<_>>()
                .join(" "),
            code: output
                .status
                .code()
                .expect("exited, not killed by a signal"),
            stdout: String::from_utf8(output.stdout).expect("stdout is UTF-8"),
            stderr: String::from_utf8(output.stderr).expect("stderr is UTF-8"),
        }
    }

    fn assert_code(&self, code: i32) -> &Run {
        assert_eq!(
            self.code, code,
            "`{}` exit code; stdout {:?}, stderr {:?}",
            self.args, self.stdout, self.stderr
        );
        self
    }

    fn assert_quiet_stderr(&self) -> &Run {
        assert_eq!(self.stderr, "", "`{}` wrote to stderr", self.args);
        self
    }

    fn assert_quiet_stdout(&self) -> &Run {
        assert_eq!(self.stdout, "", "`{}` wrote to stdout", self.args);
        self
    }

    /// stdout as the one JSON envelope the contract allows. In `--json` mode stderr may carry only
    /// NDJSON logs, one JSON object per line, so that is checked on the way.
    fn envelope(&self) -> serde_json::Value {
        for line in self.stderr.lines() {
            let log: serde_json::Value = serde_json::from_str(line).unwrap_or_else(|error| {
                panic!(
                    "`{}` stderr line is not JSON ({error}): {line:?}",
                    self.args
                )
            });
            assert!(
                log.is_object(),
                "`{}` stderr line is not an object: {line}",
                self.args
            );
        }
        assert!(
            self.stdout.ends_with('\n') && self.stdout.matches('\n').count() == 1,
            "`{}` must print one line of JSON, got {:?}",
            self.args,
            self.stdout
        );
        serde_json::from_str(&self.stdout).unwrap_or_else(|error| {
            panic!(
                "`{}` stdout is not JSON ({error}): {:?}",
                self.args, self.stdout
            )
        })
    }

    /// The error envelope's `kind`, checking the rest of its shape on the way.
    fn error_kind(&self) -> String {
        let envelope = self.envelope();
        assert_eq!(envelope["ok"], false, "`{}`: {envelope}", self.args);
        assert_eq!(envelope["schema_version"], 1, "`{}`: {envelope}", self.args);
        assert!(
            envelope["error"]["message"]
                .as_str()
                .is_some_and(|m| !m.is_empty()),
            "`{}` error has no message: {envelope}",
            self.args
        );
        envelope["error"]["kind"]
            .as_str()
            .unwrap_or_else(|| panic!("`{}` error has no kind: {envelope}", self.args))
            .to_string()
    }
}

/// `envelope` with the version every binary reports differently written as the goldens write it
/// (`dev`, a plain `go build`'s). Only those values change, so the bytes around them, key order and
/// spacing included, are still compared.
fn normalize_version(envelope: &str) -> String {
    let value: serde_json::Value = serde_json::from_str(envelope).expect("JSON");
    let mut text = envelope.to_string();
    for key in ["cli_version", "version"] {
        if let Some(version) = value.get(key) {
            text = text.replace(
                &format!("\"{key}\":{version}"),
                &format!("\"{key}\":\"dev\""),
            );
        }
    }
    text
}

/// `testdata/contracts/<file>`.
fn golden_path(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/contracts")
        .join(file)
}

/// Who writes a golden: this suite, from the binary under test, or nobody.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Owner {
    /// Rewritten from the binary under test by `WORKROOM_CONTRACT_UPDATE=1`.
    ThisSuite,
    /// The machine contract the app decodes (`CLIContractTests.swift`): never rewritten by a run,
    /// so a change is a hand edit of the golden and of the app's test together.
    AppContract,
    /// The retired Go CLI's output, frozen (a completion script, and cobra's `__complete`
    /// protocol, which every script a user saved from it speaks to whatever binary they have now).
    Frozen,
}

/// Compares `got` with `testdata/contracts/<file>`. A golden this suite owns is rewritten instead
/// under `WORKROOM_CONTRACT_UPDATE=1`; the others never are.
fn check_golden(owner: Owner, file: &str, got: &str) {
    let update = std::env::var_os("WORKROOM_CONTRACT_UPDATE").is_some_and(|v| v == "1");
    check_golden_at(owner, &golden_path(file), got, update);
}

/// [`check_golden`] for the golden at `path`, `update` as `WORKROOM_CONTRACT_UPDATE=1` says.
fn check_golden_at(owner: Owner, path: &Path, got: &str, update: bool) {
    if update && owner == Owner::ThisSuite {
        std::fs::write(path, got).expect("write golden");
        return;
    }
    let want = std::fs::read_to_string(path)
        .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
    let how = match owner {
        Owner::ThisSuite => "rerun with WORKROOM_CONTRACT_UPDATE=1",
        Owner::AppContract => "edit it by hand with CLIContractTests.swift, which decodes it",
        Owner::Frozen => "not happen: it is the retired Go CLI's output, which the binary matches",
    };
    assert!(
        got == want,
        "{} no longer matches; a deliberate change should {how}\n got: {got}\nwant: {want}",
        path.display()
    );
}

/// `WORKROOM_CONTRACT_UPDATE=1` rewrites only the goldens this suite owns: one the app decodes, or
/// a frozen one, is left as it is and still fails when the binary disagrees with it.
#[test]
fn the_update_flag_rewrites_only_this_suites_goldens() {
    let home = Home::new("golden-owners");
    for owner in [Owner::AppContract, Owner::Frozen] {
        let path = home.path("golden.json");
        std::fs::write(&path, "{\"ok\":true}\n").expect("write");
        let failed = std::panic::catch_unwind(|| {
            check_golden_at(owner, &path, "{\"ok\":false}\n", true);
        })
        .is_err();
        assert!(failed, "{owner:?}: a mismatch passed under the update flag");
        assert_eq!(
            std::fs::read_to_string(&path).expect("read"),
            "{\"ok\":true}\n",
            "{owner:?}: the update flag rewrote it"
        );
    }
    let path = home.path("ours.json");
    std::fs::write(&path, "old\n").expect("write");
    check_golden_at(Owner::ThisSuite, &path, "new\n", true);
    assert_eq!(std::fs::read_to_string(&path).expect("read"), "new\n");
}

// --- version ---

#[test]
fn version_prints_the_bare_version_the_json_reports() {
    let home = Home::new("version-bare");
    let bare = home.run(&home.dir, &["version"]);
    bare.assert_code(0).assert_quiet_stderr();
    let json = home.run(&home.dir, &["version", "--json"]);
    json.assert_code(0).assert_quiet_stderr();

    // Scripts parse the bare form: one line, the version alone.
    let version = json.envelope()["version"]
        .as_str()
        .expect("version")
        .to_string();
    assert!(!version.is_empty() && !version.contains(char::is_whitespace));
    assert_eq!(bare.stdout, format!("{version}\n"));
}

#[test]
fn version_json_matches_the_golden() {
    let home = Home::new("version-json");
    let run = home.run(&home.dir, &["version", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(envelope["cli_version"], envelope["version"]);
    check_golden(
        Owner::ThisSuite,
        "version.json",
        &normalize_version(&run.stdout),
    );
}

/// `--json` is a flag of every command, so it may come before the command too.
#[test]
fn version_json_flag_may_come_before_the_command() {
    let home = Home::new("version-json-first");
    let run = home.run(&home.dir, &["--json", "version"]);
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::ThisSuite,
        "version.json",
        &normalize_version(&run.stdout),
    );
}

/// The channel is config's `channel` when that is a non-empty string, whatever it says, and
/// `stable` otherwise, including when config.json can't be read: `version` never fails on config.
#[test]
fn version_json_reports_the_configured_channel() {
    for (config, channel) in [
        (Some(r#"{"channel": "pre"}"#), "pre"),
        (Some(r#"{"channel": "nightly"}"#), "nightly"),
        (Some(r#"{"channel": "bogus"}"#), "bogus"),
        (Some(r#"{"channel": ""}"#), "stable"),
        (Some(r#"{"channel": 5}"#), "stable"),
        (Some("{not json"), "stable"),
        (None, "stable"),
    ] {
        let home = Home::new("version-channel");
        if let Some(config) = config {
            home.write_config(config);
        }
        let run = home.run(&home.dir, &["version", "--json"]);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(run.envelope()["channel"], channel, "config {config:?}");
        let bare = home.run(&home.dir, &["version"]);
        bare.assert_code(0).assert_quiet_stderr();
    }
}

/// `version` takes no arguments; an extra one is a usage error, in the envelope under `--json`
/// and as an `Error:` line on stderr without it.
#[test]
fn version_refuses_an_argument() {
    let home = Home::new("version-extra");
    let json = home.run(&home.dir, &["version", "--json", "extra"]);
    json.assert_code(1).assert_quiet_stderr();
    assert_eq!(json.error_kind(), "InternalError");
    let plain = home.run(&home.dir, &["version", "extra"]);
    plain.assert_code(1);
    assert_eq!(plain.stdout, "");
    assert!(
        plain.stderr.starts_with("Error: "),
        "stderr {:?}",
        plain.stderr
    );
}

/// The envelope is encoded as Go's encoder writes it, which serde_json's default does not: `<`,
/// `>`, `&`, `/`, DEL and non-ASCII as they are; `"` and `\` escaped; U+2028 and U+2029 as
/// six-character `\u` escapes; control characters as `\b`, `\f`, `\n`, `\r`, `\t` or a `\u`
/// escape; and a
/// byte that isn't UTF-8 as U+FFFD. An unknown flag's name is echoed in the message, so it carries
/// each case to the encoder.
#[test]
fn version_json_encodes_an_echoed_argument_as_go_does() {
    use std::os::unix::ffi::OsStrExt;
    let home = Home::new("version-escaping");
    let flag =
        OsStr::from_bytes(b"--x<&>\xe2\x80\xa8\xe2\x80\xa9\x01\x08\x0c\x1f\x7f\"\\/\xc3\xa9\xff");
    let run = home.run(
        &home.dir,
        &[OsStr::new("version"), OsStr::new("--json"), flag],
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    let message = run.envelope()["error"]["message"]
        .as_str()
        .expect("message")
        .to_string();
    let echoed = "x<&>\u{2028}\u{2029}\u{1}\u{8}\u{c}\u{1f}\u{7f}\"\\/\u{e9}\u{fffd}";
    assert!(
        message.contains(echoed),
        "message {message:?} doesn't echo the flag"
    );
    // Each escape spelled out: a backslash, then the escape's letters.
    let encoded = [
        "x<&>",
        "\\u2028",
        "\\u2029",
        "\\u0001",
        "\\b",
        "\\f",
        "\\u001f",
        "\u{7f}",
        "\\\"",
        "\\\\",
        "/\u{e9}\u{fffd}",
    ]
    .concat();
    assert!(
        run.stdout.contains(&encoded),
        "stdout {:?} doesn't encode the message as Go does ({encoded:?})",
        run.stdout
    );
}

// --- update ---
//
// Only what ends before the network: a run that asked GitHub would print `Checking the … channel`
// first, so each test checks it didn't. The releases themselves (each channel, checksums, the
// swap) are `commands/update/tests.rs`'s, against a fake releases server.

/// The binary under test copied to `relative` in `home`, for a run from there.
///
/// Copied by a `cp` child, not `std::fs::copy`: while this process holds the copy open for
/// writing, another test thread's fork inherits that descriptor until its child execs, and on
/// Linux exec'ing the copy then fails with ETXTBSY ("Text file busy"). In `cp`'s own process the
/// descriptor is closed for good once it exits.
fn copy_binary(home: &Home, relative: &str) -> PathBuf {
    let copy = home.path(relative);
    std::fs::create_dir_all(copy.parent().expect("parent")).expect("create folders");
    let status = Command::new("cp")
        .arg(binary())
        .arg(&copy)
        .status()
        .expect("run cp");
    assert!(
        status.success(),
        "cp the binary under test to {}",
        copy.display()
    );
    copy
}

fn assert_never_checked(run: &Run) {
    assert!(
        !run.stdout.contains("Checking the"),
        "`{}` asked for a release: {:?}",
        run.args,
        run.stdout
    );
}

#[test]
fn update_json_refuses_a_channel_it_cant_switch_to() {
    let home = Home::new("update-channel");
    for (channel, message) in [
        (
            "nightly",
            "nightly is a separate install, not a channel switch",
        ),
        ("bogus", "invalid channel \"bogus\" (want stable or pre)"),
        ("", "invalid channel \"\" (want stable or pre)"),
    ] {
        let run = home.run(&home.dir, &["update", "--json", "--channel", channel]);
        run.assert_code(1).assert_quiet_stderr();
        assert_never_checked(&run);
        assert_eq!(run.error_kind(), "InternalError");
        let envelope = run.envelope();
        assert_eq!(envelope["command"], "update");
        assert!(
            envelope["error"]["message"]
                .as_str()
                .is_some_and(|text| text.starts_with(message)),
            "--channel {channel:?}: {envelope}"
        );
    }
    // Nothing was remembered.
    assert!(!home.config_path().exists());
}

/// A usage error is reported before the command runs, so its envelope names no command.
#[test]
fn update_json_reports_a_usage_error_without_a_command() {
    let home = Home::new("update-usage");
    for (args, message) in [
        (
            &["update", "--json", "--channel"][..],
            "flag needs an argument: --channel",
        ),
        (
            &["update", "--json", "extra"][..],
            "unknown command \"extra\" for \"workroom update\"",
        ),
        (
            &["update", "--json", "--bogus"][..],
            "unknown flag: --bogus",
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert!(envelope.get("command").is_none(), "{args:?}: {envelope}");
    }
}

/// The copy inside the app bundle is the app's, which Sparkle updates: its own kind,
/// `ManagedInstall` (exit 3, ADR 0078), found before a dev build is refused.
#[test]
fn update_inside_the_app_bundle_is_a_managed_install() {
    let home = Home::new("update-bundle");
    let bundled = copy_binary(
        &home,
        "Applications/Workroom.app/Contents/Resources/workroom",
    );
    let (kind, code) = ("ManagedInstall", 3);
    let message = "this workroom is bundled inside the Workroom app and is managed by it";

    let run = home.run_program(&bundled, &home.dir, &["update", "--json"]);
    run.assert_code(code).assert_quiet_stderr();
    assert_never_checked(&run);
    assert_eq!(run.error_kind(), kind);
    let envelope = run.envelope();
    assert_eq!(envelope["command"], "update");
    assert!(
        envelope["error"]["message"]
            .as_str()
            .is_some_and(|text| text.starts_with(message)),
        "{envelope}"
    );

    let plain = home.run_program(&bundled, &home.dir, &["update"]);
    plain.assert_code(code);
    assert_never_checked(&plain);
    assert!(
        plain.stderr.starts_with(&format!("Error: {message}")),
        "stderr {:?}",
        plain.stderr
    );
    // Reached through a link, as the app's /usr/local/bin link reaches it.
    let link = home.path("bin/workroom");
    std::fs::create_dir_all(home.path("bin")).expect("bin");
    std::os::unix::fs::symlink(&bundled, &link).expect("link");
    let linked = home.run_program(&link, &home.dir, &["update", "--json"]);
    linked.assert_code(code);
    assert_eq!(linked.error_kind(), kind);
}

/// On a host, the daemon bootstrap installed is bootstrap's to update: `<daemon dir>/workroomd`
/// (ADR 0057), reached as itself or through the `workroom` link beside it.
#[test]
fn update_in_a_hosts_daemon_directory_is_a_managed_install() {
    let home = Home::new("update-daemon-dir");
    let daemon = copy_binary(&home, ".local/state/workroom/daemon/workroomd");
    let link = home.path(".local/state/workroom/daemon/workroom");
    std::os::unix::fs::symlink("workroomd", &link).expect("link");
    for program in [&daemon, &link] {
        let run = home.run_program(program, &home.dir, &["update", "--json"]);
        run.assert_code(3).assert_quiet_stderr();
        assert_never_checked(&run);
        assert_eq!(run.error_kind(), "ManagedInstall", "{}", program.display());
    }
    // `--check` only reads, so it runs there too; only a dev build asks GitHub nothing.
    if is_dev_build(&home) {
        let check = home.run_program(&daemon, &home.dir, &["update", "--check", "--json"]);
        check.assert_code(0);
        assert_never_checked(&check);
    }
}

/// Whether the binary under test reports the version a build without one has.
fn is_dev_build(home: &Home) -> bool {
    home.run(&home.dir, &["version"]).stdout == "dev\n"
}

/// `--check` on a dev build says it can't check, as text even under `--json`, as Go's does.
/// Only a dev build is network-free, so a binary built with a version skips it.
#[test]
fn update_check_on_a_dev_build_says_it_cant_check() {
    let home = Home::new("update-check-dev");
    if !is_dev_build(&home) {
        return;
    }
    for args in [&["update", "--check"][..], &["update", "-c", "--json"][..]] {
        let run = home.run(&home.dir, args);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(
            run.stdout, "Running dev build \u{2014} cannot check for updates\n",
            "{args:?}"
        );
    }
}

/// `update --help` explains its flags and the channels, as Go's does (its wording may change).
#[test]
fn update_help_explains_the_channels_and_its_flags() {
    let home = Home::new("update-help");
    let run = home.run(&home.dir, &["update", "--help"]);
    run.assert_code(0).assert_quiet_stderr();
    for text in [
        "Check for and install the latest version of workroom from GitHub Releases.",
        "  stable   GA releases only (default)\n",
        "  pre      betas / release candidates, plus stable\n",
        "Nightly is not a channel switch",
        "--channel string",
        "Release channel: stable or pre (remembered for next time)",
        "-c, --check",
        "Only check if an update is available",
        "update, u",
    ] {
        assert!(
            run.stdout.contains(text),
            "{text:?} not in:\n{}",
            run.stdout
        );
    }
}

// --- daemon ---

/// `envelope` with its daemon pids written as the goldens write them (0), since each run's differ.
fn normalize_pids(envelope: &str) -> String {
    let value: serde_json::Value = serde_json::from_str(envelope).expect("JSON");
    let mut text = normalize_version(envelope);
    for key in ["pid", "previous_pid"] {
        if let Some(pid) = value.get(key) {
            text = text.replace(&format!("\"{key}\":{pid}"), &format!("\"{key}\":0"));
        }
    }
    text
}

/// A daemon a test started on its own socket, ended with SIGTERM when the test ends.
struct StartedDaemon(i32);

impl Drop for StartedDaemon {
    fn drop(&mut self) {
        // SAFETY: `kill` takes no pointers; the pid is a daemon this test started on its socket.
        unsafe { libc::kill(self.0, libc::SIGTERM) };
    }
}

/// `daemon restart` with nothing on its socket starts a daemon (`started`); run again, it hands
/// that daemon off in place (`kept_sessions`) under the same pid. Only the test's own socket is
/// ever reached.
#[test]
fn daemon_restart_json_starts_a_daemon_then_keeps_its_sessions() {
    // Short: the socket's path must fit a socket address (104 bytes on macOS).
    let home = Home::new("dr");
    let socket = home.path("d.sock");
    let args = [
        "daemon",
        "restart",
        "--json",
        "--socket",
        socket.to_str().unwrap(),
    ];
    let run = home.run(&home.dir, &args);
    run.assert_code(0).assert_quiet_stderr();
    let started = run.envelope();
    let pid = started["pid"].as_i64().expect("pid") as i32;
    let _daemon = StartedDaemon(pid);
    assert_eq!(started["outcome"], "started", "{started}");
    check_golden(
        Owner::ThisSuite,
        "daemon-restart-started.json",
        &normalize_pids(&run.stdout),
    );

    let run = home.run(&home.dir, &args);
    run.assert_code(0).assert_quiet_stderr();
    let kept = run.envelope();
    assert_eq!(kept["outcome"], "kept_sessions", "{kept}");
    assert_eq!(kept["pid"], started["pid"], "{kept}");
    check_golden(
        Owner::ThisSuite,
        "daemon-restart-kept-sessions.json",
        &normalize_pids(&run.stdout),
    );

    // Each outcome is one line a person reads.
    let run = home.run(
        &home.dir,
        &args[..2].iter().chain(&args[3..]).collect::<Vec<_>>(),
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        format!("Restarted the session daemon (pid {pid}); its terminal sessions kept running.\n")
    );
}

/// A daemon that predates hand-off can't keep its sessions across a restart, so without
/// `--end-sessions` nothing is changed and the error is `SessionsWouldEnd` (3), its details the
/// reason, the daemon's words and its pid. The daemon is a stand-in in this test, greeting as
/// protocol 5 (hand-off is 6), so its pid is this test's: never run with `--end-sessions` here.
#[test]
fn daemon_restart_json_refuses_to_end_sessions_unasked() {
    use std::io::{Read, Write};
    let home = Home::new("dw");
    let socket = home.path("d.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).expect("bind");
    let old = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept");
        let hello = wr_protocol::envelope::Hello {
            protocol_version: wr_protocol::envelope::MIN_HANDOFF_VERSION - 1,
            build: "old".into(),
        };
        stream.write_all(&hello.encode()).expect("greet");
        let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(10)));
        let mut sink = Vec::new();
        let _ = stream.read_to_end(&mut sink);
    });
    let run = home.run(
        &home.dir,
        &[
            "daemon",
            "restart",
            "--json",
            "--socket",
            socket.to_str().unwrap(),
        ],
    );
    old.join().expect("the stand-in daemon");
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "SessionsWouldEnd");
    let envelope = run.envelope();
    assert_eq!(envelope["command"], "daemon restart", "{envelope}");
    let details = &envelope["error"]["details"];
    assert_eq!(details["reason"], "predates_hand_off", "{envelope}");
    let pid = std::process::id();
    assert_eq!(details["pid"], pid, "{envelope}");
    // Off a Mac the message sends the person to the app, as `--end-sessions` can't end it there.
    check_golden(
        Owner::ThisSuite,
        if cfg!(target_os = "macos") {
            "daemon-restart-sessions-would-end.json"
        } else {
            "daemon-restart-sessions-would-end-off-mac.json"
        },
        &normalize_version(&run.stdout)
            .replace(&format!("\"pid\":{pid}"), "\"pid\":0")
            .replace(&format!("(pid {pid})"), "(pid 0)"),
    );
}

/// `daemon` alone is its help; `restart` takes no argument, and no `--pretend`, which it would
/// not honour: usage errors, with no command in the envelope.
#[test]
fn daemon_restart_reports_usage_errors() {
    let home = Home::new("daemon-usage");
    let run = home.run(&home.dir, &["daemon"]);
    run.assert_code(0).assert_quiet_stderr();
    assert!(run.stdout.contains("restart"), "{}", run.stdout);
    for (args, message) in [
        (
            &["daemon", "restart", "--json", "extra"][..],
            "unknown command \"extra\" for \"workroom daemon restart\"",
        ),
        (
            &["daemon", "restart", "--json", "--pretend"][..],
            "`workroom daemon` has no --pretend: it can't run without doing what it does",
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert!(envelope.get("command").is_none(), "{args:?}: {envelope}");
    }
}

// --- open (#906) ---

impl Home {
    /// Runs the binary under test as [`Home::run`] does, naming `socket` in `WORKROOM_DAEMON`, so
    /// `open` asks only this test's daemon (or none), never the developer's.
    fn run_naming<S: AsRef<OsStr>>(&self, cwd: &Path, socket: &Path, args: &[S]) -> Run {
        let mut command = self.command(binary(), cwd);
        command
            .args(args)
            .env("WORKROOM_DAEMON", socket)
            .stdin(std::process::Stdio::null());
        Run::from(args, outside::spawn(command, None).wait_with_output())
    }
}

/// `open` takes one PATH, a position from 1, `--split` right or down and `--timeout` only with
/// `--wait`: anything else is a usage error before any daemon is asked, with no command in the
/// envelope.
#[test]
fn open_reports_usage_errors() {
    let home = Home::new("open-usage");
    let socket = home.path("none.sock");
    for (args, message) in [
        (
            &["open", "--json"][..],
            "`workroom open` needs a PATH: the file to open",
        ),
        (
            &["open", "a", "b", "--json"],
            "unknown command \"b\" for \"workroom open\": it opens one PATH",
        ),
        (
            &["open", "a", "--split", "left", "--json"],
            "`workroom open --split` is right or down, not \"left\"",
        ),
        (
            &["open", "a", "--timeout", "2s", "--json"],
            "`workroom open --timeout` goes only with --wait",
        ),
        (
            &["open", "a", "--wait", "--timeout", "soon", "--json"],
            "invalid argument \"soon\" for \"--timeout\" flag: time: invalid duration \"soon\"",
        ),
        (
            &["open", "a.rs:0", "--json"],
            "`workroom open` counts lines and columns from 1, so \"a.rs:0\" names no position",
        ),
    ] {
        let run = home.run_naming(&home.dir, &socket, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError", "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert!(envelope.get("command").is_none(), "{args:?}: {envelope}");
    }
    assert!(
        home.run(&home.dir, &["--help"])
            .stdout
            .contains("\n  open ")
    );
}

/// With no daemon on the socket it names, `open` is `DaemonUnreachable` (7) and starts none.
#[test]
fn open_json_with_no_daemon_is_daemon_unreachable() {
    let home = Home::new("open-none");
    let socket = home.path("none.sock");
    let run = home.run_naming(&home.dir, &socket, &["open", "a.txt", "--json"]);
    run.assert_code(7).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "DaemonUnreachable");
    check_golden(
        Owner::ThisSuite,
        "open-daemon-unreachable.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert!(!socket.exists(), "open started a daemon");
}

/// Against a daemon of the test's own with no app listening: a relative PATH is resolved against
/// the command's folder and its `:LINE:COL` taken off, so a path in a missing folder is `NotFound`
/// (3) naming the absolute path; a new file in a folder that exists gets past that check to the
/// app, `AppNotListening` (7); a folder is refused by the daemon (`InvalidRequest`, 2).
#[test]
fn open_json_resolves_a_relative_path_against_its_folder() {
    // Short: the socket's path must fit a socket address (104 bytes on macOS).
    let home = Home::new("op");
    let socket = home.path("d.sock");
    let run = home.run(
        &home.dir,
        &[
            "daemon",
            "restart",
            "--json",
            "--socket",
            socket.to_str().unwrap(),
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    let _daemon = StartedDaemon(run.envelope()["pid"].as_i64().expect("pid") as i32);
    let sub = home.path("sub");
    std::fs::create_dir(&sub).unwrap();

    let run = home.run_naming(&sub, &socket, &["open", "../missing/a.txt:3:4", "--json"]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "NotFound");
    check_golden(
        Owner::ThisSuite,
        "open-not-found.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );

    let run = home.run_naming(&sub, &socket, &["open", "fresh.txt:7", "--json"]);
    run.assert_code(7).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "AppNotListening");
    check_golden(
        Owner::ThisSuite,
        "open-app-not-listening.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert!(!sub.join("fresh.txt").exists(), "open created the file");

    let run = home.run_naming(&sub, &socket, &["open", ".", "--json"]);
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InvalidRequest");
}

// --- list ---

/// The config `list.json` was recorded from (by the retired Go CLI's contract tests): a
/// project with a healthy workroom, a stray directory, a missing one, a remote one whose host
/// descriptor the CLI must report verbatim, a destroyed one, a project base and a global base,
/// and a second project with no workrooms. `{home}` is the temporary HOME.
const LIST_CONFIG: &str = r#"{
  "base_branch": "main",
  "{home}/src/app": {
    "base_branch": "develop",
    "vcs": "git",
    "workrooms": {
      "gone": {"host": {"driver": "boxd", "state": "destroyed"}, "path": "/home/workroom/gone"},
      "missing": {"path": "{home}/workrooms/missing"},
      "ok": {"path": "{home}/workrooms/ok"},
      "remote": {
        "host": {
          "account": "user-1", "clone_url": "https://github.com/acme/app.git",
          "container": {"address": "127.0.0.1", "context": "colima", "host_key": "ssh-ed25519 AAAA",
                        "port": 2222, "user": "workroom"},
          "credentials": "relay", "driver": "container", "grant_id": "grant-1",
          "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "org": "acme",
          "provisioner": "com.developwithstyle.workroom.dev", "repository": "acme/app",
          "state": "running", "workroom_id": "1B4E28BA-2FA1-11D2-883F-0016D3CCA427"
        },
        "path": "/home/workroom/remote"
      },
      "stray": {"path": "{home}/workrooms/stray"}
    }
  },
  "{home}/src/empty": {"vcs": "git", "workrooms": {}}
}"#;

#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_matches_the_golden() {
    let home = Home::new("list-json");
    let app = home.repo("src/app");
    home.repo("src/empty");
    let ok = home.path("workrooms/ok");
    home.git(
        &app,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/ok",
            &ok.to_string_lossy(),
        ],
    );
    std::fs::create_dir_all(home.path("workrooms/stray")).expect("stray dir");
    // app has an include file and empty has none, so has_include is in the golden both ways.
    std::fs::write(app.join(".worktreeinclude"), ".env\n").expect("include file");
    home.write_config(&LIST_CONFIG.replace("{home}", &home.dir.to_string_lossy()));

    let run = home.run(&home.dir, &["list", "--json", "--warnings=full"]);
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "list.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
}

/// Plain `list` from each kind of directory, as the Go CLI printed it, uncoloured since stdout is
/// a pipe. ADR 0078 lets human text change
/// its wording, so these are pinned apart from the machine contract: a port that rewords them
/// updates the strings here, keeping the information.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_human_text_from_each_kind_of_directory() {
    let home = Home::new("list-human");
    let elsewhere = home.path("elsewhere");
    std::fs::create_dir_all(&elsewhere).expect("elsewhere");
    let list = |cwd: &Path| {
        let run = home.run(cwd, &["list"]);
        run.assert_code(0).assert_quiet_stderr();
        run.stdout
    };

    assert_eq!(
        list(&elsewhere),
        "No workrooms found.\n",
        "nothing registered"
    );

    let app = home.repo("src/app");
    let empty = home.repo("src/empty");
    home.repo("src/other");
    let in_workroom = home.path("workrooms/calm-river");
    home.git(
        &app,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/calm-river",
            &in_workroom.to_string_lossy(),
        ],
    );
    home.write_config(
        &r#"{
  "{home}/src/app": {"vcs": "git", "workrooms": {
    "calm-river": {"path": "{home}/workrooms/calm-river"},
    "gone": {"path": "{home}/workrooms/gone"}
  }},
  "{home}/src/empty": {"vcs": "git", "workrooms": {}},
  "{home}/src/other": {"vcs": "git", "workrooms": {"solo": {"path": "{home}/workrooms/solo"}}}
}"#
        .replace("{home}", &home.dir.to_string_lossy()),
    );

    let missing = "[directory not found, git workroom not found]";
    assert_eq!(
        list(&in_workroom),
        "You are already in a workroom.\nParent project is at ~/src/app\n",
        "in a workroom"
    );
    assert_eq!(
        list(&empty),
        "No workrooms found for this project.\n",
        "a project with none"
    );
    assert_eq!(
        list(&app),
        format!(
            "  calm-river  ~/workrooms/calm-river\n  gone        ~/workrooms/gone        {missing}\n"
        ),
        "a project's root"
    );
    assert_eq!(
        list(&elsewhere),
        format!(
            "~/src/app:\n  calm-river  ~/workrooms/calm-river\n  gone        ~/workrooms/gone        {missing}\n\n~/src/other:\n  solo  ~/workrooms/solo  {missing}\n\n"
        ),
        "elsewhere"
    );
}

#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_reports_a_bad_flag_value_as_an_error_envelope() {
    let home = Home::new("list-bad-warnings");
    let run = home.run(&home.dir, &["list", "--json", "--warnings=bad"]);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    assert_eq!(run.envelope()["command"], "list");
}

#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_reports_an_unknown_flag_as_an_error_envelope() {
    let home = Home::new("list-unknown-flag");
    let run = home.run(&home.dir, &["list", "--json", "--bogus"]);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
}

// --- config ---

/// A write keeps every key the binary doesn't know and every value it doesn't interpret, the
/// app's opaque `host` descriptors above all, and lays the file out as Go does: keys sorted,
/// two-space indent, numbers exactly as written, `<`, `>`, `&`, U+2028 and U+2029 escaped, no
/// trailing newline. The input is laid out unlike that on purpose.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn config_write_keeps_unknown_keys_and_host_descriptors_byte_for_byte() {
    let home = Home::new("config-roundtrip");
    let before = std::fs::read_to_string(golden_path("config-roundtrip-before.json"))
        .expect("read config-roundtrip-before.json");
    home.write_config(&before);

    let run = home.run(&home.dir, &["base", "set", "--global", "main", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["ok"], true);
    let after = std::fs::read_to_string(home.config_path()).expect("read the written config");

    // First what the file says, so a port that loses a key hears that rather than a layout diff:
    // the input with only the global base added.
    let mut expected: serde_json::Value = serde_json::from_str(&before).expect("parse input");
    expected["base_branch"] = "main".into();
    let written: serde_json::Value = serde_json::from_str(&after).expect("parse written config");
    assert_eq!(
        written, expected,
        "the write changed more than the global base"
    );

    check_golden(Owner::ThisSuite, "config-roundtrip-after.json", &after);
}

/// What a write makes of input Go reads its own way, through `base clear --global`, which reads the
/// config and writes it back with nothing changed: each expected file is what the Go CLI wrote.
/// Input it can't read fails with `ConfigReadFailed`, exit 6, and is left as it was.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn config_rewrites_odd_input_as_go_does() {
    for (input, written) in [
        // A null config is Go's nil map, written back as null.
        (&b"null"[..], Some("null")),
        (b"{}  \n", Some("{}")),
        // Numbers no float or 64-bit integer holds, kept as written.
        (
            b"{\"n\":[1e999,-1E+400,123456789012345678901234567890123456789012345678901234567890]}",
            Some(
                "{\n  \"n\": [\n    1e999,\n    -1E+400,\n    123456789012345678901234567890123456789012345678901234567890\n  ]\n}",
            ),
        ),
        (b"{\"a\":1,\"a\":2}", Some("{\n  \"a\": 2\n}")),
        (
            b"{\"a\":{\"x\":1},\"a\":{\"y\":2}}",
            Some("{\n  \"a\": {\n    \"y\": 2\n  }\n}"),
        ),
        (
            b"{\"a\":\"\\ud800\",\"b\":\"\\udc00\\ud800x\",\"c\":\"\\ud83d\\ude00\"}",
            Some(
                "{\n  \"a\": \"\u{fffd}\",\n  \"b\": \"\u{fffd}\u{fffd}x\",\n  \"c\": \"\u{1f600}\"\n}",
            ),
        ),
        (
            b"{\"a\":\"\xe2\x80\",\"\xff\":\"\x7f\"}",
            Some("{\n  \"a\": \"\u{fffd}\u{fffd}\",\n  \"\u{fffd}\": \"\u{7f}\"\n}"),
        ),
        (
            b"{\"a\":\"\\u00e9\\/\\b\\f\\u0001\\u001f\"}",
            Some("{\n  \"a\": \"\u{e9}/\\b\\f\\u0001\\u001f\"\n}"),
        ),
        (b"", None),
        (b"[]", None),
        (b"{} x", None),
        (b"{}}", None),
        (b"{\"a\":\"\x01\"}", None),
        (b"{\"a\":01}", None),
        (b"{\"a\":1.}", None),
        (b"{\"a\":-}", None),
        (b"{\"a\":1e}", None),
        (b"{\"a\":tru}", None),
        (b"\xef\xbb\xbf{}", None),
        (b"{\"a\":", None),
        (b"{\"a\":\"\\q\"}", None),
    ] {
        let home = Home::new("config-odd");
        std::fs::create_dir_all(home.config_path().parent().expect("config dir"))
            .expect("create config dir");
        std::fs::write(home.config_path(), input).expect("write config");
        let run = home.run(&home.dir, &["base", "clear", "--global", "--json"]);
        let after = std::fs::read(home.config_path()).expect("read config");
        let shown = String::from_utf8_lossy(input);
        match written {
            Some(written) => {
                run.assert_code(0).assert_quiet_stderr();
                assert_eq!(String::from_utf8_lossy(&after), written, "{shown:?}");
            }
            None => {
                run.assert_code(6).assert_quiet_stderr();
                assert_eq!(run.error_kind(), "ConfigReadFailed", "{shown:?}");
                assert_eq!(after, input, "{shown:?} was rewritten");
            }
        }
    }
}

/// A write takes `<config>.lock` with flock(2), as every Workroom binary does, waits while another
/// process holds it rather than writing past it, and reads config.json only once it has the lock.
///
/// No sleep decides it: the test holds the lock throughout, and the one thing it waits for is the
/// binary's `git check-ref-format`, which both binaries run just before they take the lock, to
/// have finished (a `git` on PATH that leaves a marker). It then changes config.json, still holding
/// the lock: a binary that waits can't have exited or read the file yet, so its write must keep the
/// change.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn config_write_waits_for_another_process_holding_the_lock() {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new("config-lock");
    home.write_config("{}");
    let lock_path = home.path(".config/workroom/config.json.lock");
    let lock = std::fs::File::create(&lock_path).expect("create lock file");
    // SAFETY: the descriptor belongs to `lock`, which stays open across the call.
    let rc = unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    assert_eq!(rc, 0, "take the lock");

    let path = std::env::var_os("PATH").unwrap_or_default();
    let git = std::env::split_paths(&path)
        .map(|dir| dir.join("git"))
        .find(|git| git.is_file())
        .expect("git on PATH");
    let marker = home.path("git-ran");
    let bin = home.path("bin");
    std::fs::create_dir(&bin).expect("create bin");
    let wrapper = bin.join("git");
    std::fs::write(
        &wrapper,
        format!(
            "#!/bin/sh\n'{}' \"$@\"\nstatus=$?\n: > '{}'\nexit $status\n",
            git.display(),
            marker.display()
        ),
    )
    .expect("write git wrapper");
    std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755))
        .expect("make git wrapper executable");
    let mut search = vec![bin];
    search.extend(std::env::split_paths(&path));

    let mut child = home
        .command(binary(), &home.dir)
        .env("PATH", std::env::join_paths(search).expect("PATH"))
        .args(["base", "set", "--global", "main", "--json"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn");
    // A backstop, not a budget: the marker comes as soon as git has run.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
    while !marker.exists() {
        if let Some(status) = child.try_wait().expect("poll") {
            panic!("the binary exited ({status}) before its git check finished");
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the binary's git check-ref-format didn't finish within 30 s"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    std::fs::write(home.config_path(), "{\"x\": 1}").expect("change config");
    assert!(
        child.try_wait().expect("poll").is_none(),
        "the write didn't wait for the lock"
    );

    drop(lock);
    let output = child.wait_with_output().expect("wait");
    assert!(output.status.success(), "{output:?}");
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        "{\n  \"base_branch\": \"main\",\n  \"x\": 1\n}",
        "the binary read config.json before it had the lock"
    );
    assert!(lock_path.exists(), "the lock file is never removed");
}

/// `base set --global` refuses what git wouldn't take as a branch name, before touching config,
/// and `--pretend` reports the change without making it.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn config_global_base_refuses_a_bad_name_and_pretends() {
    let home = Home::new("config-base");
    home.write_config("{\"x\": 1}");
    let bad = home.run(&home.dir, &["base", "set", "--global", "a..b", "--json"]);
    bad.assert_code(1).assert_quiet_stderr();
    assert_eq!(bad.error_kind(), "InternalError");
    assert_eq!(bad.envelope()["command"], "base");
    let pretend = home.run(
        &home.dir,
        &["base", "set", "--global", "main", "-p", "--json"],
    );
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.envelope()["global"], true);
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        "{\"x\": 1}"
    );
    let missing = home.run(&home.dir, &["base", "set", "--global", "--json"]);
    missing.assert_code(1);
    assert_eq!(missing.error_kind(), "InternalError");
}

/// `list` at the default `--warnings fast` detects each project's type from disk and heals a
/// stale one in config (a `jj` from before Jujutsu support was removed): a write, which keeps the
/// rest of the file as Go keeps it. `--warnings none` reads config alone and writes nothing, and
/// `--pretend` reports the type from disk but heals nothing (#798).
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_heals_a_stale_vcs_keeping_the_rest_of_the_file() {
    let home = Home::new("list-heal");
    home.repo("src/app");
    let before = r#"{"{home}/src/app": {"vcs": "jj", "future": [1.50, {"z": "<&>"}],
        "workrooms": {"w": {"path": "{home}/workrooms/w", "label": "x"}}}, "zz": 1e3}"#
        .replace("{home}", &home.dir.to_string_lossy());
    home.write_config(&before);

    let none = home.run(&home.dir, &["list", "--json", "--warnings=none"]);
    none.assert_code(0).assert_quiet_stderr();
    let project = &none.envelope()["projects"][0];
    assert_eq!(project["vcs"], "jj");
    assert!(project.get("has_include").is_none(), "{project}");
    assert_eq!(project["workrooms"][0]["warnings"], serde_json::json!([]));
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        before
    );

    let config_dir = home.path(".config/workroom");
    let files = entries(&config_dir);
    let pretend = home.run(&home.dir, &["list", "--json", "--pretend"]);
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.envelope()["projects"][0]["vcs"], "git");
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        before
    );
    assert_eq!(entries(&config_dir), files, "--pretend made a lock file");

    let fast = home.run(&home.dir, &["list", "--json"]);
    fast.assert_code(0).assert_quiet_stderr();
    let project = &fast.envelope()["projects"][0];
    assert_eq!(project["vcs"], "git");
    assert_eq!(project["has_include"], false);
    assert_eq!(
        project["workrooms"][0]["warnings"][0]["kind"],
        "DirectoryMissing"
    );
    let after = std::fs::read_to_string(home.config_path()).expect("read");
    assert_eq!(
        home.normalize(&after),
        r#"{
  "/Users/dev/src/app": {
    "future": [
      1.50,
      {
        "z": "\u003c\u0026\u003e"
      }
    ],
    "vcs": "git",
    "workrooms": {
      "w": {
        "label": "x",
        "path": "/Users/dev/workrooms/w"
      }
    }
  },
  "zz": 1e3
}"#
    );
}

/// Any `host` but null is a remote workroom's, reported verbatim, even one that isn't an object;
/// a null one is no host at all. A remote workroom's path is on its host, so it never warns of a
/// missing directory.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_reports_any_non_null_host_verbatim() {
    let home = Home::new("list-hosts");
    home.repo("src/app");
    home.write_config(
        &r#"{"{home}/src/app": {"vcs": "git", "host": {"b": 1.0, "a": "<x>"}, "workrooms": {
  "empty": {"path": "/r/empty", "host": {}},
  "false": {"path": "/r/false", "host": false},
  "local": {"path": "/r/local", "host": null},
  "string": {"path": "/r/string", "host": ""}
}}}"#
            .replace("{home}", &home.dir.to_string_lossy()),
    );
    let run = home.run(&home.dir, &["list", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert!(
        run.stdout
            .contains(r#""vcs":"git","host":{"a":"<x>","b":1.0},"has_include""#),
        "the project's host isn't verbatim: {}",
        run.stdout
    );
    let envelope = run.envelope();
    let workrooms = envelope["projects"][0]["workrooms"]
        .as_array()
        .expect("workrooms");
    let by_name = |name: &str| {
        workrooms
            .iter()
            .find(|workroom| workroom["name"] == name)
            .unwrap_or_else(|| panic!("{name} not listed"))
    };
    assert_eq!(by_name("empty")["host"], serde_json::json!({}));
    assert_eq!(by_name("false")["host"], false);
    assert_eq!(by_name("string")["host"], "");
    for name in ["empty", "false", "string"] {
        assert_eq!(by_name(name)["warnings"], serde_json::json!([]), "{name}");
    }
    assert!(by_name("local").get("host").is_none());
    assert_eq!(by_name("local")["warnings"][0]["kind"], "DirectoryMissing");
}

/// The human list finds where it is run as Go's `os.Getwd` names the directory: by `$PWD`, which
/// every shell sets, when that names the directory, so a workroom registered under a symlinked
/// path is recognised from it.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_human_text_names_the_directory_by_pwd() {
    let home = Home::new("list-pwd");
    home.repo("src/app");
    let real = home.path("real/w");
    std::fs::create_dir_all(&real).expect("workroom dir");
    std::os::unix::fs::symlink(home.path("real"), home.path("link")).expect("symlink");
    let link = home.path("link/w");
    home.write_config(
        &r#"{"{home}/src/app": {"vcs": "git", "workrooms": {"w": {"path": "{home}/link/w"}}}}"#
            .replace("{home}", &home.dir.to_string_lossy()),
    );
    let list = |pwd: Option<&Path>| {
        let mut command = home.command(binary(), &real);
        if let Some(pwd) = pwd {
            command.env("PWD", pwd);
        }
        let output = command.arg("list").output().expect("run list");
        assert!(output.status.success(), "{output:?}");
        String::from_utf8(output.stdout).expect("UTF-8")
    };
    assert_eq!(
        list(Some(&link)),
        "You are already in a workroom.\nParent project is at ~/src/app\n"
    );
    // Without it the directory is its resolved path, which no workroom is registered under.
    assert!(list(None).starts_with("~/src/app:\n"));
    // A $PWD naming another directory is ignored.
    assert!(list(Some(&home.dir)).starts_with("~/src/app:\n"));
}

/// `--project` keeps the one project it names, by its canonical path or as written; one that isn't
/// registered leaves none.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_project_limits_the_listing() {
    let home = Home::new("list-project");
    home.repo("src/app");
    home.repo("src/other");
    std::os::unix::fs::symlink(home.path("src/app"), home.path("app-link")).expect("symlink");
    home.write_config(
        &r#"{"{home}/src/app": {"vcs": "git", "workrooms": {}},
             "{home}/src/other": {"vcs": "git", "workrooms": {}}}"#
            .replace("{home}", &home.dir.to_string_lossy()),
    );
    let listed = |project: &str| {
        let run = home.run(&home.dir, &["list", "--json", "--project", project]);
        run.assert_code(0).assert_quiet_stderr();
        run.envelope()["projects"]
            .as_array()
            .expect("projects")
            .iter()
            .map(|project| home.normalize(project["path"].as_str().expect("path")))
            .collect::<Vec<_>>()
    };
    let app = home.path("src/app").to_string_lossy().into_owned();
    assert_eq!(listed(&app), ["/Users/dev/src/app"]);
    assert_eq!(listed(&format!("{app}/")), ["/Users/dev/src/app"]);
    assert_eq!(listed("app-link"), ["/Users/dev/src/app"]);
    assert_eq!(listed("src/other/../app"), ["/Users/dev/src/app"]);
    assert!(listed("src/nope").is_empty());
}

/// `--project` names a directory as Go's `filepath.EvalSymlinks` does: symlinks resolved, every
/// other name in the case it was given, never rewritten to the case on disk as realpath would. The
/// Mac's disk is case-insensitive, so `caseproj` is the `CaseProj` directory, and its config key
/// matches only in the case it was registered under.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn list_json_project_keeps_the_case_it_was_given() {
    let home = Home::new("list-case");
    let ct = home.path("ct");
    std::fs::create_dir_all(ct.join("CaseProj")).expect("project dir");
    // The case only folds on a case-insensitive disk (macOS's default). On a case-sensitive one,
    // such as Linux's, `caseproj` simply doesn't exist.
    if !ct.join("caseproj").exists() {
        eprintln!("skipped: {} is on a case-sensitive disk", ct.display());
        return;
    }
    std::os::unix::fs::symlink("CaseProj", ct.join("Link")).expect("symlink");
    home.write_config(
        &r#"{"{home}/ct/caseproj": {"vcs": "git", "workrooms": {}},
             "{home}/ct/CaseProj": {"vcs": "git", "workrooms": {}}}"#
            .replace("{home}", &home.dir.to_string_lossy()),
    );
    let listed = |project: &str| {
        let run = home.run(
            &ct,
            &["list", "--json", "--warnings=none", "--project", project],
        );
        run.assert_code(0).assert_quiet_stderr();
        run.envelope()["projects"]
            .as_array()
            .expect("projects")
            .iter()
            .map(|project| home.normalize(project["path"].as_str().expect("path")))
            .collect::<Vec<_>>()
    };
    assert_eq!(listed("caseproj"), ["/Users/dev/ct/caseproj"]);
    assert_eq!(listed("CaseProj/"), ["/Users/dev/ct/CaseProj"]);
    assert!(listed("CASEPROJ").is_empty(), "no key in that case");
    // A link is resolved to its target as the link names it, whatever case the link is given in.
    assert_eq!(listed("LINK"), ["/Users/dev/ct/CaseProj"]);
    assert_eq!(listed("link/../caseproj"), ["/Users/dev/ct/caseproj"]);
}

// --- include-archive ---

/// One member of a tar, as an extractor reads it: the pax `path` and `mtime` records where the
/// archive has them, else the ustar header's fields.
#[derive(Debug, PartialEq)]
struct Member {
    name: String,
    regular: bool,
    mode: u32,
    owner: (u64, u64),
    owner_names: (Vec<u8>, Vec<u8>),
    /// Seconds and nanoseconds.
    mtime: (i64, u32),
    contents: Vec<u8>,
}

/// The members of the tar at `path`, in order. Each pax extended header is read into the member
/// it describes, not listed; its own name, the headers' device numbers and the padding aren't
/// compared, since no extractor reads them.
fn tar_members(path: &Path) -> Vec<Member> {
    use std::io::Read;
    let file = std::fs::File::open(path)
        .unwrap_or_else(|error| panic!("open {}: {error}", path.display()));
    let mut archive = tar::Archive::new(file);
    let mut members = Vec::new();
    for entry in archive.entries().expect("read the tar") {
        let mut entry = entry.expect("a tar entry");
        let mut mtime = (
            i64::try_from(entry.header().mtime().expect("mtime")).expect("mtime fits"),
            0,
        );
        if let Some(records) = entry.pax_extensions().expect("pax records") {
            for record in records {
                let record = record.expect("pax record");
                if record.key() == Ok("mtime") {
                    let value = record.value().expect("mtime is UTF-8");
                    let (secs, fraction) = value.split_once('.').unwrap_or((value, "0"));
                    let nanos = format!("{fraction:0<9}");
                    mtime = (secs.parse().expect("secs"), nanos.parse().expect("nanos"));
                }
            }
        }
        let header = entry.header();
        let mut member = Member {
            name: String::from_utf8(entry.path_bytes().into_owned()).expect("UTF-8 name"),
            regular: header.entry_type() == tar::EntryType::Regular,
            mode: header.mode().expect("mode"),
            owner: (header.uid().expect("uid"), header.gid().expect("gid")),
            owner_names: (
                header.username_bytes().unwrap_or_default().to_vec(),
                header.groupname_bytes().unwrap_or_default().to_vec(),
            ),
            mtime,
            contents: Vec::new(),
        };
        entry
            .read_to_end(&mut member.contents)
            .expect("member contents");
        members.push(member);
    }
    members
}

/// The member an extractor should make `root/relative` from, as the file is now: its name, mode,
/// mtime to the nanosecond and contents, owned by uid and gid 0 with no owner names, so a host's
/// extraction as root doesn't chown it to the Mac's uid.
fn member_for(root: &Path, relative: &str) -> Member {
    use std::os::unix::fs::MetadataExt;
    let path = root.join(relative);
    let metadata = std::fs::metadata(&path).expect("stat the source");
    Member {
        name: relative.to_string(),
        regular: true,
        mode: metadata.mode() & 0o777,
        owner: (0, 0),
        owner_names: (Vec::new(), Vec::new()),
        mtime: (
            metadata.mtime(),
            u32::try_from(metadata.mtime_nsec()).expect("nanos"),
        ),
        contents: std::fs::read(&path).expect("read the source"),
    }
}

/// Writes `contents` at `root/relative` with `mode`, making its directories.
fn write_file(root: &Path, relative: &str, contents: &str, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    let path = root.join(relative);
    std::fs::create_dir_all(path.parent().expect("parent")).expect("create dirs");
    std::fs::write(&path, contents).expect("write file");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).expect("chmod");
}

/// A path over the 100 bytes a ustar name holds, so the tar needs a pax `path` record for it.
fn long_include_path() -> String {
    format!("{}/{}.key", "d".repeat(60), "f".repeat(60))
}

/// A repo whose include file names each kind of file there is: included ones with several modes,
/// a non-ASCII name and a long path; ones it names that git doesn't ignore (`loose.txt`) or that
/// are tracked (`tracked.txt`); an ignored one it doesn't name; a symlink out of the root, a FIFO,
/// and `bad.key`, which can't be read unless the tests run as root. Returns the repo and whether
/// `bad.key` is unreadable.
fn include_fixture(home: &Home) -> (PathBuf, bool) {
    let root = home.repo("src/app");
    write_file(
        &root,
        ".gitignore",
        ".env\nsecrets/\n*.key\nbin.sh\nignored-only.txt\ntracked.txt\n",
        0o644,
    );
    write_file(
        &root,
        ".worktreeinclude",
        ".env\nsecrets/\n*.key\nbin.sh\nloose.txt\ntracked.txt\n",
        0o644,
    );
    write_file(&root, ".env", "SECRET=1", 0o600);
    write_file(&root, "secrets/a.json", "{}", 0o644);
    write_file(&root, "secrets/nested/b.txt", "bee", 0o640);
    write_file(&root, "bin.sh", "#!/bin/sh\n", 0o755);
    // A whole-second mtime, as a restored file often has: its member needs no pax header at all.
    std::fs::File::options()
        .write(true)
        .open(root.join("bin.sh"))
        .and_then(|file| {
            file.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000))
        })
        .expect("set bin.sh's mtime");
    write_file(&root, "caf\u{e9}.key", "c", 0o644);
    write_file(&root, &long_include_path(), "long", 0o644);
    write_file(&root, "loose.txt", "not ignored", 0o644);
    write_file(&root, "ignored-only.txt", "not included", 0o644);
    write_file(&root, "tracked.txt", "tracked", 0o644);
    home.git(&root, &["add", "-f", "tracked.txt"]);
    home.git(
        &root,
        &[
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-q",
            "-m",
            "tracked",
        ],
    );
    write_file(&home.dir, "outside/secret", "outside", 0o644);
    std::os::unix::fs::symlink(home.path("outside/secret"), root.join("link.key"))
        .expect("symlink");
    let fifo = std::ffi::CString::new(root.join("pipe.key").into_os_string().into_encoded_bytes())
        .expect("path");
    // SAFETY: `fifo` is a NUL-terminated path that outlives the call.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o644) }, 0, "mkfifo");
    // SAFETY: geteuid has no preconditions.
    let unreadable = unsafe { libc::geteuid() } != 0;
    write_file(&root, "bad.key", "k", if unreadable { 0 } else { 0o644 });
    (root, unreadable)
}

/// The envelope the app decodes into `IncludeArchive` (`CLIContractTests.swift`).
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_json_matches_the_golden() {
    let home = Home::new("include-archive-json");
    let root = home.repo("src/app");
    write_file(&root, ".gitignore", ".env\n", 0o644);
    write_file(&root, ".worktreeinclude", ".env\n", 0o644);
    write_file(&root, ".env", "SECRET=1", 0o644);
    let archive = home.path("a.tar");
    let run = home.run(
        &home.dir,
        &[
            "include-archive",
            "--json",
            "--project",
            &root.to_string_lossy(),
            "--output",
            &archive.to_string_lossy(),
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "include-archive.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert_eq!(tar_members(&archive), [member_for(&root, ".env")]);
}

/// The tar holds exactly the regular files the include file names that git ignores and doesn't
/// track, each with its mode, mtime and contents. The envelope lists them, their size, the symlink
/// it skipped and the file it couldn't read, and an unreadable file costs only itself. The FIFO is
/// in neither list: git lists only files and symlinks.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_writes_each_included_file_with_its_mode() {
    let home = Home::new("include-archive-modes");
    let (root, unreadable) = include_fixture(&home);
    let archive = home.path("included.tar");
    let run = home.run(
        &root,
        &[
            "include-archive",
            "--json",
            "--output",
            &archive.to_string_lossy(),
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    let envelope = run.envelope();

    let long = long_include_path();
    let mut paths = vec![".env"];
    if !unreadable {
        paths.push("bad.key");
    }
    paths.extend([
        "bin.sh",
        "caf\u{e9}.key",
        &long,
        "secrets/a.json",
        "secrets/nested/b.txt",
    ]);
    assert_eq!(envelope["paths"], serde_json::json!(paths), "{envelope}");
    assert_eq!(envelope["count"], paths.len(), "{envelope}");
    assert_eq!(
        envelope["skipped"],
        serde_json::json!(["link.key"]),
        "{envelope}"
    );
    let members: Vec<Member> = paths.iter().map(|path| member_for(&root, path)).collect();
    let bytes: usize = members.iter().map(|member| member.contents.len()).sum();
    assert_eq!(envelope["bytes"], bytes, "{envelope}");
    let warnings = envelope["warnings"].as_array().expect("warnings");
    if unreadable {
        assert_eq!(warnings.len(), 1, "{envelope}");
        let warning = warnings[0].as_str().expect("a string");
        assert_eq!(
            warning,
            format!(
                "bad.key: open {}: permission denied",
                root.join("bad.key").display()
            )
        );
    } else {
        assert!(warnings.is_empty(), "{envelope}");
    }
    assert_eq!(tar_members(&archive), members);
}

/// `--pretend` writes no tar (#798): the envelope is the real run's, every file read as the tar
/// would be, but `--output` is neither made nor, when it is there, truncated. Without `--json` it
/// says what it would archive.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_pretend_writes_no_tar() {
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new("include-archive-pretend");
    let (root, unreadable) = include_fixture(&home);
    let root_arg = root.to_string_lossy().into_owned();
    let real = home.path("real.tar");
    let args = |output: &Path, extra: &[&'static str]| {
        let mut args = vec![
            "include-archive".to_string(),
            "--project".to_string(),
            root_arg.clone(),
            "--output".to_string(),
            output.to_string_lossy().into_owned(),
        ];
        args.extend(extra.iter().map(|arg| arg.to_string()));
        args
    };
    let run = |args: Vec<String>| {
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        home.run(&home.dir, &args)
    };
    let wanted = run(args(&real, &["--json"]));
    wanted.assert_code(0).assert_quiet_stderr();
    let missing = home.path("missing.tar");
    let pretend = run(args(&missing, &["--json", "--pretend"]));
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.stdout, wanted.stdout);
    assert!(!missing.exists(), "--pretend wrote the tar");

    let kept = home.path("kept.tar");
    std::fs::write(&kept, "keep").expect("write");
    let pretend = run(args(&kept, &["-p"]));
    pretend.assert_code(0);
    let count = if unreadable { 6 } else { 7 };
    assert_eq!(
        pretend.stdout,
        format!("Would archive {count} files to {}\n", kept.display())
    );
    assert_eq!(std::fs::read_to_string(&kept).expect("read"), "keep");

    // Where the real run couldn't open `--output` (no folder, a folder in its place, a folder it
    // can't write in), the dry run fails as it does, and neither makes anything.
    let locked = home.path("locked");
    std::fs::create_dir(&locked).expect("folder");
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    // SAFETY: geteuid has no preconditions.
    let root_user = unsafe { libc::geteuid() } == 0;
    let mut outputs = vec![home.path("nowhere/a.tar"), home.path("src")];
    if !root_user {
        outputs.push(locked.join("a.tar"));
    }
    for output in outputs {
        let pretend = run(args(&output, &["--json", "--pretend"]));
        pretend.assert_code(1).assert_quiet_stderr();
        let real = run(args(&output, &["--json"]));
        real.assert_code(1);
        assert_eq!(pretend.stdout, real.stdout, "{}", output.display());
        assert!(
            !output.exists() || output.is_dir(),
            "{}: made a tar",
            output.display()
        );
    }
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).expect("chmod");
}

/// Without `--json`: the count and the tar's path on stdout, each file it couldn't read on stderr.
/// ADR 0078 lets this text change its wording, keeping the information.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_human_text_reports_the_count_and_each_failure() {
    let home = Home::new("include-archive-human");
    let (root, unreadable) = include_fixture(&home);
    let archive = home.path("included.tar");
    let run = home.run(
        &home.dir,
        &[
            "include-archive",
            "--project",
            &root.to_string_lossy(),
            "--output",
            &archive.to_string_lossy(),
        ],
    );
    run.assert_code(0);
    let count = if unreadable { 6 } else { 7 };
    assert_eq!(
        run.stdout,
        format!("Archived {count} files to {}\n", archive.display())
    );
    if unreadable {
        assert_eq!(
            run.stderr,
            format!(
                "bad.key: open {}: permission denied\n",
                root.join("bad.key").display()
            )
        );
    } else {
        run.assert_quiet_stderr();
    }
}

/// A root with no include file archives nothing, without failing, and still writes a valid tar.
/// So does a project directory that doesn't exist: it has no include file either.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_without_an_include_file_writes_an_empty_tar() {
    let home = Home::new("include-archive-none");
    let root = home.repo("src/app");
    write_file(&root, ".gitignore", ".env\n", 0o644);
    write_file(&root, ".env", "SECRET=1", 0o644);
    for (project, archive) in [
        (root, home.path("root.tar")),
        (home.path("src/missing"), home.path("missing.tar")),
    ] {
        let run = home.run(
            &home.dir,
            &[
                "include-archive",
                "--json",
                "--project",
                &project.to_string_lossy(),
                "--output",
                &archive.to_string_lossy(),
            ],
        );
        run.assert_code(0).assert_quiet_stderr();
        let envelope = run.envelope();
        assert_eq!(envelope["ok"], true, "{envelope}");
        assert_eq!(envelope["count"], 0, "{envelope}");
        assert_eq!(envelope["bytes"], 0, "{envelope}");
        for list in ["paths", "skipped", "warnings"] {
            assert_eq!(envelope[list], serde_json::json!([]), "{list}: {envelope}");
        }
        // The tar's end and nothing else: two zero blocks.
        assert_eq!(std::fs::read(&archive).expect("read tar"), vec![0; 1024]);
    }
}

/// The tar goes only where `--output` says, so it is required: without it the command fails as a
/// usage error, before it runs, so the envelope names no command. A flag with no value and an
/// argument fail the same way.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_refuses_a_missing_output_or_flag_value() {
    let home = Home::new("include-archive-usage");
    let root = home.repo("src/app");
    let root = root.to_string_lossy();
    for (args, message) in [
        (
            &["include-archive", "--json", "--project", &root][..],
            "required flag(s) \"output\" not set",
        ),
        (
            &["include-archive", "--json", "--project"],
            "flag needs an argument: --project",
        ),
        (
            &["include-archive", "--json", "--output", "x.tar", "extra"],
            "unknown command \"extra\" for \"workroom include-archive\"",
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert!(envelope.get("command").is_none(), "{args:?}: {envelope}");
    }
    assert!(!home.path("x.tar").exists());
}

/// A project with an include file that isn't a repository fails git's listing, reported in the
/// envelope, and leaves no tar behind: the files are listed before the tar is opened. A tar that
/// can't be created fails the command too.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn include_archive_reports_a_failed_listing_or_output() {
    let home = Home::new("include-archive-failure");
    let plain = home.path("plain");
    write_file(&plain, ".worktreeinclude", ".env\n", 0o644);
    let archive = home.path("included.tar");
    let run = home.run(
        &home.dir,
        &[
            "include-archive",
            "--json",
            "--project",
            &plain.to_string_lossy(),
            "--output",
            &archive.to_string_lossy(),
        ],
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    let envelope = run.envelope();
    assert_eq!(envelope["command"], "include-archive");
    let message = envelope["error"]["message"].as_str().expect("message");
    assert!(
        message.starts_with("git ls-files: exit status 128: ")
            && message.contains("not a git repository"),
        "{message}"
    );
    assert!(!archive.exists(), "the tar was opened before the listing");

    let root = home.repo("src/app");
    let unwritable = home.path("no-such-dir/included.tar");
    let run = home.run(
        &home.dir,
        &[
            "include-archive",
            "--json",
            "--project",
            &root.to_string_lossy(),
            "--output",
            &unwritable.to_string_lossy(),
        ],
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!("open {}: no such file or directory", unwritable.display())
    );
}

// --- base ---

/// `run`'s one line of stdout as the goldens write it: this HOME as `/Users/dev`, the version as a
/// plain `go build`'s. Compared whole, so key order, a key left out and spacing all count.
fn normalized_stdout(home: &Home, run: &Run) -> String {
    home.normalize(&normalize_version(&run.stdout))
}

/// The config file as the goldens write it.
fn normalized_config(home: &Home) -> String {
    home.normalize(&std::fs::read_to_string(home.config_path()).expect("read config"))
}

/// `base set` checks only that git would take BRANCH as a branch name: one that exists nowhere is
/// stored, since it may be pushed later (a create looks for it, and fails with
/// `BaseBranchNotFound` there). It registers the repository as add-project does, refreshing an
/// existing entry's type and keeping the rest of it, and `clear` removes the base again. The app
/// passes `--project`; without it the project is the current directory.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn base_set_registers_the_project_and_clear_removes_the_base() {
    let home = Home::new("base-set");
    let repo = home.repo("repo");
    let project = repo.to_string_lossy();
    let run = home.run(
        &home.dir,
        &[
            "base",
            "set",
            "no-such-branch",
            "--json",
            "--project",
            &project,
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"base_branch\":\"no-such-branch\",\"cli_version\":\"dev\",\"command\":\"base\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1}\n"
    );
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/repo\": {\n    \"base_branch\": \"no-such-branch\",\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );

    let run = home.run(
        &home.dir,
        &["base", "clear", "--json", "--project", &project],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"base_branch\":\"\",\"cli_version\":\"dev\",\"command\":\"base\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1}\n"
    );
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/repo\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );

    // An existing entry: its stale type refreshed, its workrooms and unknown keys kept. From the
    // repository itself, with no `--project`, and without `--json`, which prints nothing.
    let other = home.repo("other");
    home.write_config(&format!(
        "{{\"{}\": {{\"vcs\": \"jj\", \"x\": [1.50], \"workrooms\": {{\"w\": {{\"path\": \"/p\"}}}}}}}}",
        other.display()
    ));
    let run = home.run(&other, &["base", "set", "upstream/main"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.stdout, "");
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/other\": {\n    \"base_branch\": \"upstream/main\",\n    \"vcs\": \"git\",\n    \"workrooms\": {\n      \"w\": {\n        \"path\": \"/p\"\n      }\n    },\n    \"x\": [\n      1.50\n    ]\n  }\n}"
    );
}

/// What git wouldn't take as a branch name, "" included, is refused with git's own words before
/// config is read, so even an unreadable config doesn't hide it. A wrong number of arguments is a
/// usage error, before the command runs, so its envelope names no command.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn base_refuses_a_bad_branch_name_or_arguments() {
    let home = Home::new("base-bad-name");
    let repo = home.repo("repo");
    let project = repo.to_string_lossy();
    home.write_config("not json");
    // "" is a name git refuses too, never a way to clear the base, for one project or all.
    for (name, scope) in [
        ("a..b", &["--project", &*project][..]),
        ("", &["--project", &*project]),
        ("", &["--global"]),
    ] {
        let run = home.run(
            &home.dir,
            &[&["base", "set", name, "--json"], scope].concat(),
        );
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError", "{name:?} {scope:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["command"], "base");
        // Then git's own words, which differ between git versions.
        let message = envelope["error"]["message"].as_str().expect("message");
        assert!(
            message.starts_with(&format!("invalid branch name {name:?}: ")) && message.len() > 25,
            "{message:?}"
        );
    }
    for (args, message) in [
        (
            &["base", "set", "--json"][..],
            "accepts 1 arg(s), received 0",
        ),
        (
            &["base", "set", "a", "b", "--json"],
            "accepts 1 arg(s), received 2",
        ),
        (
            &["base", "clear", "x", "--json"],
            "unknown command \"x\" for \"workroom base clear\"",
        ),
    ] {
        let run = home.run(&repo, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError", "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert_eq!(envelope.get("command"), None, "{args:?}");
    }
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        "not json"
    );
}

/// A base belongs to a project's root checkout, so `set` and `clear` both refuse a workroom: a
/// linked worktree, or a directory registered as any project's workroom. A root whose `.git` is a
/// file but isn't a linked worktree (`git init --separate-git-dir`) is a project. `set` refuses a
/// directory that isn't a repository, and an unreadable config fails both.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn base_refuses_a_workroom_or_a_directory_that_isnt_a_repository() {
    let home = Home::new("base-refuses");
    let repo = home.repo("repo");
    home.git(&repo, &["worktree", "add", "-q", "../linked"]);
    let registered = home.path("registered");
    std::fs::create_dir(&registered).expect("create registered");
    let plain = home.path("plain");
    std::fs::create_dir(&plain).expect("create plain");
    let config = format!(
        "{{\"/elsewhere\": {{\"vcs\": \"git\", \"workrooms\": {{\"r\": {{\"path\": \"{}\"}}}}}}}}",
        registered.display()
    );
    home.write_config(&config);
    for (dir, kind, code) in [
        (home.path("linked"), "InWorkroom", 3),
        (registered, "InWorkroom", 3),
    ] {
        for args in [&["set", "main"][..], &["clear"]] {
            let project = dir.to_string_lossy();
            let run = home.run(
                &home.dir,
                &[&["base"], args, &["--json", "--project", &project]].concat(),
            );
            run.assert_code(code).assert_quiet_stderr();
            assert_eq!(run.error_kind(), kind, "{args:?} in {project}");
            assert_eq!(
                run.envelope()["error"]["message"],
                "looks like you are already in a workroom. Run this command from the root of your \
                 main development directory, not from within an existing workroom"
            );
        }
    }
    let run = home.run(
        &home.dir,
        &[
            "base",
            "set",
            "main",
            "--json",
            "--project",
            &plain.to_string_lossy(),
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "UnsupportedVCS");
    assert_eq!(
        run.envelope()["error"]["message"],
        "no supported VCS detected in this directory. Workroom requires Git to manage workrooms"
    );
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        config,
        "a refused base changed config"
    );

    let separate = home.path("separate");
    home.git(
        &home.dir,
        &[
            "init",
            "-q",
            "--separate-git-dir",
            "separate.git",
            "separate",
        ],
    );
    let run = home.run(&separate, &["base", "set", "main", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.envelope()["project"],
        separate.to_string_lossy().as_ref()
    );

    home.write_config("{");
    for args in [&["set", "main"][..], &["clear"]] {
        let run = home.run(&repo, &[&["base"], args, &["--json"]].concat());
        run.assert_code(6).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "ConfigReadFailed", "{args:?}");
    }
}

/// `clear` only edits: it needs the project registered, though not its folder, which may have
/// moved, and it registers nothing. `--pretend` writes nothing, and `clear` under it skips the
/// edit and so the registration check too.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn base_clear_needs_a_registered_project_and_pretend_writes_nothing() {
    let home = Home::new("base-clear");
    let gone = home.path("gone");
    let run = home.run(
        &home.dir,
        &[
            "base",
            "clear",
            "--json",
            "--project",
            &gone.to_string_lossy(),
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ProjectNotFound");
    assert_eq!(
        home.normalize(
            run.envelope()["error"]["message"]
                .as_str()
                .expect("message")
        ),
        "project is not registered: /Users/dev/gone"
    );
    assert!(!home.config_path().exists(), "a failed clear wrote config");

    let run = home.run(
        &home.dir,
        &[
            "base",
            "clear",
            "-p",
            "--json",
            "--project",
            &gone.to_string_lossy(),
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["base_branch"], "");
    let repo = home.repo("repo");
    let run = home.run(&repo, &["base", "set", "main", "--pretend", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"base_branch\":\"main\",\"cli_version\":\"dev\",\"command\":\"base\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1}\n"
    );
    assert!(!home.config_path().exists(), "--pretend wrote config");

    home.write_config(&format!(
        "{{\"{}\": {{\"base_branch\": \"dev\", \"vcs\": \"git\"}}}}",
        gone.display()
    ));
    let run = home.run(
        &home.dir,
        &[
            "base",
            "clear",
            "--json",
            "--project",
            &gone.to_string_lossy(),
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/gone\": {\n    \"vcs\": \"git\"\n  }\n}"
    );
}

// --- host ---

/// A project with one workroom, `w`, as config for the host tests.
fn host_fixture(home: &Home) -> PathBuf {
    let repo = home.repo("repo");
    home.write_config(&format!(
        "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"w\": {{\"path\": \"/remote/w\"}}}}}}}}",
        repo.display()
    ));
    repo
}

/// A descriptor is the app's, stored verbatim on the project or one of its workrooms: every key
/// kept, numbers exactly as written, strings re-escaped as Go writes config. `clear` removes it
/// and nothing else. The arguments are in the app's order (`WorkroomCLI.setHost`).
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn host_set_stores_the_descriptor_verbatim_and_clear_removes_it() {
    let home = Home::new("host-set");
    let repo = host_fixture(&home);
    let project = repo.to_string_lossy();
    let descriptor = "{\"driver\":\"boxd\",\"port\":12345678901234567890123,\"cost\":2.50,\
                      \"far\":1e999,\"note\":\"<&>\\u2028\",\"z\":{\"u\":[1,null,true]},\"z\":{\"k\":-0}}";
    let run = home.run(
        &home.dir,
        &[
            "host",
            "set",
            descriptor,
            "--json",
            "--project",
            &project,
            "--workroom",
            "w",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"cli_version\":\"dev\",\"command\":\"host\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1,\"workroom\":\"w\"}\n"
    );
    let run = home.run(
        &home.dir,
        &[
            "host",
            "set",
            "{\"base\": {\"id\": 7}}  \n",
            "--json",
            "--project",
            &project,
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"cli_version\":\"dev\",\"command\":\"host\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1,\"workroom\":\"\"}\n"
    );
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/repo\": {\n    \"host\": {\n      \"base\": {\n        \"id\": 7\n      }\n    },\n    \"vcs\": \"git\",\n    \"workrooms\": {\n      \"w\": {\n        \"host\": {\n          \"cost\": 2.50,\n          \"driver\": \"boxd\",\n          \"far\": 1e999,\n          \"note\": \"\\u003c\\u0026\\u003e\\u2028\",\n          \"port\": 12345678901234567890123,\n          \"z\": {\n            \"k\": -0\n          }\n        },\n        \"path\": \"/remote/w\"\n      }\n    }\n  }\n}"
    );

    let run = home.run(&repo, &["host", "clear", "--workroom", "w"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.stdout, "");
    let run = home.run(
        &home.dir,
        &["host", "clear", "--json", "--project", &project],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["workroom"], "");
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/repo\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {\n      \"w\": {\n        \"path\": \"/remote/w\"\n      }\n    }\n  }\n}"
    );
}

/// A descriptor must be one JSON object: `null` (which would clear it), any other value, more
/// than one value, and what isn't JSON are refused with `InvalidHostDescriptor`, exit 2, before
/// config or the project is looked at. A missing or extra argument is a usage error.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn host_set_refuses_what_isnt_one_json_object() {
    let home = Home::new("host-invalid");
    home.write_config("not json");
    let project = home.path("unregistered");
    for descriptor in [
        "null",
        "[]",
        "\"x\"",
        "1",
        "true",
        "",
        " ",
        "{} {}",
        "{}}",
        "{} x",
        "{\"a\":}",
        "{\"a\":1",
        "{\"a\":01}",
    ] {
        let run = home.run(
            &home.dir,
            &[
                "host",
                "set",
                descriptor,
                "--json",
                "--project",
                &project.to_string_lossy(),
            ],
        );
        run.assert_code(2).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InvalidHostDescriptor", "{descriptor:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["command"], "host", "{descriptor:?}");
        assert_eq!(
            envelope["error"]["message"],
            format!("a host descriptor must be a JSON object: {descriptor}")
        );
    }
    for (args, message) in [
        (
            &["host", "set", "--json"][..],
            "accepts 1 arg(s), received 0",
        ),
        (
            &["host", "set", "{}", "{}", "--json"],
            "accepts 1 arg(s), received 2",
        ),
        (
            &["host", "clear", "x", "--json"],
            "unknown command \"x\" for \"workroom host clear\"",
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError", "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert_eq!(envelope.get("command"), None, "{args:?}");
    }
}

/// A descriptor is never a new entry: the project, and the workroom `--workroom` names, must be
/// registered, for `set` and `clear` alike, and `--pretend` checks that too, writing nothing. An
/// unreadable config fails.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn host_needs_a_registered_project_and_workroom() {
    let home = Home::new("host-missing");
    let repo = host_fixture(&home);
    let before = std::fs::read_to_string(home.config_path()).expect("read");
    let project = repo.to_string_lossy();
    let other = home.repo("other");
    let other = other.to_string_lossy();
    for pretend in [&[][..], &["--pretend"]] {
        for sub in [&["set", "{\"a\":1}"][..], &["clear"]] {
            let run = home.run(
                &home.dir,
                &[&["host"], sub, &["--json", "--project", &other], pretend].concat(),
            );
            run.assert_code(3).assert_quiet_stderr();
            assert_eq!(run.error_kind(), "ProjectNotFound", "{sub:?} {pretend:?}");
            assert_eq!(
                home.normalize(
                    run.envelope()["error"]["message"]
                        .as_str()
                        .expect("message")
                ),
                "project is not registered: /Users/dev/other"
            );
            let run = home.run(
                &home.dir,
                &[
                    &["host"],
                    sub,
                    &["--json", "--project", &project, "--workroom", "nope"],
                    pretend,
                ]
                .concat(),
            );
            run.assert_code(3).assert_quiet_stderr();
            assert_eq!(run.error_kind(), "WorkroomNotFound", "{sub:?} {pretend:?}");
            assert_eq!(
                home.normalize(
                    run.envelope()["error"]["message"]
                        .as_str()
                        .expect("message")
                ),
                "workroom is not registered: 'nope' in /Users/dev/repo"
            );
        }
    }
    let run = home.run(
        &home.dir,
        &[
            "host",
            "set",
            "{\"a\":1}",
            "-p",
            "--json",
            "--project",
            &project,
            "--workroom",
            "w",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["workroom"], "w");
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        before,
        "a refused or pretended host changed config"
    );

    home.write_config("[]");
    let run = home.run(&repo, &["host", "set", "{}", "--json"]);
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
}

// --- add-project, delete-project and claim-provisioned (#672) ---
//
// The app's project commands, which it runs only with `--json`. Each test checks the envelope, the
// config the run leaves and what is on disk: a delete that drops the wrong entry, or a clone that
// leaves its staging behind, passes on the envelope alone.

/// The names in `dir`, sorted.
fn entries(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap_or_else(|error| panic!("read {}: {error}", dir.display()))
        .map(|entry| {
            entry
                .expect("entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    names
}

/// config.json as the run left it, or "" when there is none.
fn config_text(home: &Home) -> String {
    std::fs::read_to_string(home.config_path()).unwrap_or_default()
}

/// What git prints for `args` in `dir`, which must succeed.
fn git_output(home: &Home, dir: &Path, args: &[&str]) -> String {
    let output = home
        .command("git", dir)
        .args(args)
        .output()
        .expect("run git");
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).expect("UTF-8")
}

// --- add-project ---

/// The goldens Go's `TestContractAddProject` records: a repository registered, a folder that is
/// no repository refused, what a clone would do, and a full folder a clone refuses.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_json_matches_the_goldens() {
    let home = Home::new("add-project-goldens");
    let project = home.repo("src/app");
    let run = home.run(
        &home.dir,
        &["add-project", &project.to_string_lossy(), "--json"],
    );
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "add-project.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert_eq!(
        home.normalize(&config_text(&home)),
        "{\n  \"/Users/dev/src/app\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );

    let plain = home.path("src/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    let run = home.run(
        &home.dir,
        &["add-project", &plain.to_string_lossy(), "--json"],
    );
    run.assert_code(3).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "add-project-unsupported-vcs.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );

    let origin = format!("file://{}", project.display());
    let api = home.path("src/api");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &api.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
            "--pretend",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "add-project-clone-pretend.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert!(!api.exists(), "--pretend cloned");

    std::fs::write(plain.join("README"), "x").expect("README");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &plain.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "add-project-destination-not-empty.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    assert_eq!(entries(&plain), ["README"]);
    // Only the first add registered anything.
    assert_eq!(
        home.normalize(&config_text(&home)),
        "{\n  \"/Users/dev/src/app\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );
}

/// A relative path is registered by its canonical form, an existing entry keeps its other keys,
/// and `--pretend` reports `would_create` without writing.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_registers_the_canonical_path_and_keeps_an_entry() {
    let home = Home::new("add-project-canonical");
    let project = home.repo("src/app");
    let key = project.to_string_lossy().into_owned();
    home.write_config(&format!(
        "{{\"{key}\": {{\"base_branch\": \"dev\", \"vcs\": \"jj\", \"workrooms\": {{\"w\": {{\"path\": \"/w\"}}}}}}, \"channel\": \"pre\"}}"
    ));
    let pretend = home.run(
        &home.dir,
        &["add-project", "src/app", "--json", "--pretend"],
    );
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        home.normalize(&normalize_version(&pretend.stdout)),
        "{\"cli_version\":\"dev\",\"command\":\"add-project\",\"ok\":true,\"path\":\"/Users/dev/src/app\",\"schema_version\":1,\"vcs\":\"git\",\"would_create\":false}\n"
    );
    assert!(
        config_text(&home).starts_with("{\"/"),
        "--pretend wrote config"
    );

    let run = home.run(&home.dir, &["add-project", "src/app/", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["path"], key.as_str());
    assert_eq!(
        home.normalize(&config_text(&home)),
        "{\n  \"/Users/dev/src/app\": {\n    \"base_branch\": \"dev\",\n    \"vcs\": \"git\",\n    \"workrooms\": {\n      \"w\": {\n        \"path\": \"/w\"\n      }\n    }\n  },\n  \"channel\": \"pre\"\n}"
    );
}

/// `--create` makes a missing folder (and its parents) and git-initializes it with one empty
/// commit, initializes an empty folder (Finder's junk aside), registers a repository as it is,
/// and refuses a file or a folder with files in it, leaving that as it was.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_create_initializes_an_empty_or_missing_folder() {
    let home = Home::new("add-project-create");
    let fresh = home.path("src/deep/new");
    let fresh_arg = fresh.to_string_lossy().into_owned();

    let pretend = home.run(
        &home.dir,
        &["add-project", &fresh_arg, "--create", "--json", "--pretend"],
    );
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.envelope()["would_create"], true);
    assert_eq!(pretend.envelope()["vcs"], "git");
    assert!(!home.path("src").exists(), "--pretend made a folder");
    assert_eq!(config_text(&home), "");

    let run = home.run(
        &home.dir,
        &["add-project", &fresh_arg, "--create", "--json"],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        home.normalize(&normalize_version(&run.stdout)),
        "{\"cli_version\":\"dev\",\"command\":\"add-project\",\"ok\":true,\"path\":\"/Users/dev/src/deep/new\",\"schema_version\":1,\"vcs\":\"git\"}\n"
    );
    assert_eq!(entries(&fresh), [".git"]);
    assert_eq!(
        git_output(&home, &fresh, &["log", "--format=%s"]),
        "Initial commit\n"
    );

    let junk = home.path("src/junk");
    std::fs::create_dir_all(&junk).expect("junk");
    std::fs::write(junk.join(".DS_Store"), "x").expect("DS_Store");
    let run = home.run(
        &home.dir,
        &["add-project", &junk.to_string_lossy(), "--create", "--json"],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(entries(&junk), [".DS_Store", ".git"]);

    let repo = home.repo("src/repo");
    let pretend = home.run(
        &home.dir,
        &[
            "add-project",
            &repo.to_string_lossy(),
            "--create",
            "--json",
            "--pretend",
        ],
    );
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.envelope()["would_create"], false);
    let run = home.run(
        &home.dir,
        &["add-project", &repo.to_string_lossy(), "--create", "--json"],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        git_output(&home, &repo, &["log", "--format=%s"]),
        "first\n",
        "a repository is registered as it is"
    );

    let full = home.path("src/full");
    std::fs::create_dir_all(&full).expect("full");
    std::fs::write(full.join("notes"), "x").expect("notes");
    let run = home.run(
        &home.dir,
        &["add-project", &full.to_string_lossy(), "--create", "--json"],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "UnsupportedVCS");
    assert_eq!(entries(&full), ["notes"]);

    let file = home.path("src/file");
    std::fs::write(&file, "x").expect("file");
    for path in [file.clone(), file.join("child")] {
        let run = home.run(
            &home.dir,
            &["add-project", &path.to_string_lossy(), "--create", "--json"],
        );
        run.assert_code(3).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "NotADirectory");
        assert_eq!(
            run.envelope()["error"]["message"],
            "path exists but is not a directory"
        );
    }
    assert_eq!(std::fs::read_to_string(&file).expect("file"), "x");

    assert_eq!(
        home.normalize(&config_text(&home)),
        "{\n  \"/Users/dev/src/deep/new\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  },\n  \"/Users/dev/src/junk\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  },\n  \"/Users/dev/src/repo\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );
}

/// Each way the command refuses before it touches anything: without `--json`, without a path,
/// with two, with `--clone` and `--create` together, with a remote path, or with a config it can't
/// read.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_refuses_what_it_cant_register() {
    let home = Home::new("add-project-refusals");
    let project = home.repo("src/app");
    let project = project.to_string_lossy().into_owned();

    let plain = home.run(&home.dir, &["add-project", &project]);
    plain.assert_code(1);
    assert_eq!(plain.stdout, "");
    assert_eq!(
        plain.stderr,
        "Error: add-project is only available in --json mode\n"
    );

    for (args, code, kind, message, command) in [
        (
            &["add-project", "--json"][..],
            1,
            "InternalError",
            "a path argument is required".to_string(),
            true,
        ),
        (
            &["add-project", "a", "b", "--json"],
            1,
            "InternalError",
            "accepts at most 1 arg(s), received 2".to_string(),
            false,
        ),
        (
            &["add-project", "x", "--clone", "y", "--create", "--json"],
            1,
            "InternalError",
            "--clone and --create cannot be used together".to_string(),
            true,
        ),
        (
            &["add-project", "host:repo", "--json"],
            3,
            "RemoteProjectUnsupported",
            "remote projects are not supported: add the project from a local Git repository. A \
             remote workroom belongs to a local project: host:repo"
                .to_string(),
            true,
        ),
        (
            &[
                "add-project",
                "ssh://host/repo",
                "--clone",
                "file:///x",
                "--json",
            ],
            3,
            "RemoteProjectUnsupported",
            "remote projects are not supported: add the project from a local Git repository. A \
             remote workroom belongs to a local project: ssh://host/repo"
                .to_string(),
            true,
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(code).assert_quiet_stderr();
        assert_eq!(run.error_kind(), kind, "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message.as_str(), "{args:?}");
        assert_eq!(
            envelope.get("command").is_some(),
            command,
            "{args:?}: {envelope}"
        );
    }
    assert_eq!(config_text(&home), "");

    home.write_config("{bad");
    let run = home.run(&home.dir, &["add-project", &project, "--json"]);
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    assert_eq!(config_text(&home), "{bad");
}

/// A real clone from a `file://` repository, into a missing folder and into an empty one: git's
/// progress streams as `clone` events, the clone is registered, and no staging is left beside or
/// inside it. A clone git refuses is `CloneFailed` and leaves nothing behind.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_clones_registers_and_cleans_up() {
    let home = Home::new("add-project-clone");
    let origin_repo = home.repo("origin/app");
    std::fs::write(origin_repo.join("README"), "hello\n").expect("README");
    home.git(&origin_repo, &["add", "README"]);
    home.git(
        &origin_repo,
        &["-c", "commit.gpgsign=false", "commit", "-q", "-m", "readme"],
    );
    let origin = format!("file://{}", origin_repo.display());
    std::fs::create_dir_all(home.path("src")).expect("src");

    let missing = home.path("src/deep/cloned");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &missing.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(0);
    assert_eq!(
        home.normalize(&normalize_version(&run.stdout)),
        "{\"cli_version\":\"dev\",\"command\":\"add-project\",\"ok\":true,\"path\":\"/Users/dev/src/deep/cloned\",\"schema_version\":1,\"vcs\":\"git\"}\n"
    );
    let events: Vec<serde_json::Value> = run
        .stderr
        .lines()
        .map(|line| serde_json::from_str(line).expect("NDJSON"))
        .collect();
    assert!(!events.is_empty(), "no clone progress");
    for event in &events {
        assert_eq!(event["type"], "log", "{event}");
        assert_eq!(event["phase"], "clone", "{event}");
    }
    assert!(
        events[0]["text"].as_str().is_some_and(
            |text| text.starts_with("Cloning into ") && text.contains("/.cloned.clone-")
        ),
        "{}",
        events[0]
    );
    assert_eq!(entries(&missing), [".git", "README"]);
    assert_eq!(entries(&home.path("src/deep")), ["cloned"]);
    assert_eq!(
        std::fs::read_to_string(missing.join("README")).expect("README"),
        "hello\n"
    );

    let empty = home.path("src/empty");
    std::fs::create_dir_all(&empty).expect("empty");
    std::fs::write(empty.join(".DS_Store"), "x").expect("DS_Store");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &empty.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(0);
    assert_eq!(run.envelope()["path"], empty.to_string_lossy().as_ref());
    assert_eq!(entries(&empty), [".git", "README"]);

    let before = entries(&home.path("src"));
    let nowhere = format!("file://{}", home.path("nothing").display());
    let failed = home.path("src/failed/deeper");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &failed.to_string_lossy(),
            "--clone",
            &nowhere,
            "--json",
        ],
    );
    run.assert_code(1);
    assert_eq!(run.error_kind(), "CloneFailed");
    let message = run.envelope()["error"]["message"]
        .as_str()
        .expect("message")
        .to_string();
    assert!(message.starts_with("git clone failed: "), "{message}");
    assert!(!message.contains("Cloning into"), "{message}");
    assert_eq!(
        entries(&home.path("src")),
        before,
        "the failed clone left something"
    );

    let failed_empty = home.path("src/failed-empty");
    std::fs::create_dir_all(&failed_empty).expect("failed-empty");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &failed_empty.to_string_lossy(),
            "--clone",
            &nowhere,
            "--json",
        ],
    );
    run.assert_code(1);
    assert_eq!(run.error_kind(), "CloneFailed");
    assert!(entries(&failed_empty).is_empty(), "its staging is left");

    let file = home.path("src/file");
    std::fs::write(&file, "x").expect("file");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &file.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "NotADirectory");

    assert_eq!(
        home.normalize(&config_text(&home)),
        "{\n  \"/Users/dev/src/deep/cloned\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  },\n  \"/Users/dev/src/empty\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );
}

/// A clone whose staging another clone left in the way: one with no owner in its name is never
/// removed, and is named in the refusal.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_names_staging_it_cannot_prove_dead() {
    let home = Home::new("add-project-clone-staging");
    let origin = format!("file://{}", home.repo("origin/app").display());
    let dest = home.path("src/app");
    std::fs::create_dir_all(dest.join(".clone-unowned")).expect("staging");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &dest.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "DestinationNotEmpty");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!(
            "the destination folder is not empty: {} (a clone's staging is in the way: \
             .clone-unowned; remove it if no clone is running)",
            dest.display()
        )
    );
    assert_eq!(entries(&dest), [".clone-unowned"]);
}

/// Whether this process runs as root, whom a 0555 folder doesn't stop writing: a test that needs
/// a write to fail says so on stderr and skips that part (a Linux container may run as root).
fn skip_as_root(test: &str) -> bool {
    // SAFETY: geteuid has no preconditions and can't fail.
    let root = unsafe { libc::geteuid() } == 0;
    if root {
        eprintln!("{test}: skipped as root, whom a read-only folder doesn't stop writing");
    }
    root
}

/// Runs the binary under test as [`Home::run`] does, with `env` added to its environment.
fn run_with_env(home: &Home, args: &[&str], env: &[(&str, &OsStr)]) -> Run {
    finish(args, spawn_with_env(home, args, env))
}

/// Starts the binary under test in `home` with `env` added, its stdout and stderr piped, outside
/// this test's process tree as [`Home::run`] runs it; its `pid` is the binary's.
fn spawn_with_env(home: &Home, args: &[&str], env: &[(&str, &OsStr)]) -> outside::Outside {
    let mut command = home.command(binary(), &home.dir);
    command.args(args).stdin(std::process::Stdio::null());
    for (key, value) in env {
        command.env(key, value);
    }
    outside::spawn(command, None)
}

/// A run started by [`spawn_with_env`], once it has exited.
fn finish(args: &[&str], child: outside::Outside) -> Run {
    let output = child.wait_with_output();
    Run {
        args: args.join(" "),
        code: output
            .status
            .code()
            .expect("exited, not killed by a signal"),
        stdout: String::from_utf8(output.stdout).expect("stdout is UTF-8"),
        stderr: String::from_utf8(output.stderr).expect("stderr is UTF-8"),
    }
}

/// The `text` of each NDJSON log event on `stderr`, checking each is a `clone` event.
fn clone_log(stderr: &str) -> Vec<String> {
    stderr
        .lines()
        .map(|line| {
            let event: serde_json::Value = serde_json::from_str(line).expect("NDJSON");
            assert_eq!(event["type"], "log", "{event}");
            assert_eq!(event["phase"], "clone", "{event}");
            event["text"].as_str().expect("text").to_string()
        })
        .collect()
}

/// This machine's part of a clone's staging name, worked out here as Go's `machineHost` does it:
/// FNV-32a of the Mac's IOPlatformUUID, or of /etc/machine-id elsewhere, as 8 hex digits. None
/// when the machine has no id, where nothing is swept. A staging name the binary makes is checked
/// against it, so Go and Rust are held to the same id.
fn machine_host() -> Option<String> {
    let id = if cfg!(target_os = "macos") {
        let output = Command::new("/usr/sbin/ioreg")
            .args(["-rd1", "-c", "IOPlatformExpertDevice"])
            .output()
            .ok()?;
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter_map(|line| line.trim().split_once('='))
            .find(|(key, _)| key.trim() == "\"IOPlatformUUID\"")
            .map(|(_, value)| value.trim().trim_matches('"').to_string())?
    } else {
        ["/etc/machine-id", "/var/lib/dbus/machine-id"]
            .iter()
            .filter_map(|path| std::fs::read_to_string(path).ok())
            .map(|text| text.trim().to_string())
            .find(|id| !id.is_empty() && id != "uninitialized")?
    };
    if id.is_empty() {
        return None;
    }
    let mut hash: u32 = 0x811c_9dc5;
    for byte in id.bytes() {
        hash ^= u32::from(byte);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    Some(format!("{hash:08x}"))
}

/// [`machine_host`], or a note on stderr that the test is skipped without one.
fn machine_host_or_skip(test: &str) -> Option<String> {
    let host = machine_host();
    if host.is_none() {
        eprintln!("{test}: skipped: this machine has no machine id, so no staging is swept");
    }
    host
}

/// A pid no process has: a child's, once it has been reaped.
fn dead_pid() -> u32 {
    let mut child = Command::new("true").spawn().expect("run true");
    let pid = child.id();
    child.wait().expect("wait for true");
    pid
}

/// A staging folder as a clone leaves one, with a file in it.
fn make_staging(path: &Path) {
    std::fs::create_dir_all(path.join(".git")).expect("staging");
    std::fs::write(path.join(".git/HEAD"), "ref: refs/heads/main\n").expect("HEAD");
}

/// Takes `path`'s flock, as a clone's git holds its staging lock, until the file is dropped.
fn hold_lock(path: &Path) -> std::fs::File {
    use std::os::fd::AsRawFd;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .expect("open lock");
    // SAFETY: a valid descriptor this owns.
    let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    assert_eq!(locked, 0, "take {}", path.display());
    file
}

/// Whether something holds `path`'s flock.
fn lock_is_held(path: &Path) -> bool {
    use std::os::fd::AsRawFd;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .expect("open lock");
    // SAFETY: a valid descriptor this owns; closing it lets go of a lock taken here.
    unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) != 0 }
}

/// An `ext::` transport that never answers: it writes its pid to the returned file, then hangs.
/// Local, with no network: git runs it in place of a remote.
fn hanging_transport(home: &Home) -> (String, PathBuf) {
    let pid_file = home.path("tools/helper.pid");
    write_file(
        &home.dir,
        "tools/hang.sh",
        &format!(
            "#!/bin/sh\necho $$ > {}\nexec sleep 30\n",
            pid_file.display()
        ),
        0o755,
    );
    (
        format!("ext::{}", home.path("tools/hang.sh").display()),
        pid_file,
    )
}

/// The pid the hanging transport wrote, once it has.
fn wait_for_pid(pid_file: &Path) -> i32 {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    loop {
        if let Some(pid) = std::fs::read_to_string(pid_file)
            .ok()
            .and_then(|text| text.trim().parse().ok())
        {
            return pid;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the transport helper never started"
        );
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// Whether `pid` is a live process; a zombie counts as gone.
fn process_alive(pid: i32) -> bool {
    Command::new("ps")
        .args(["-o", "stat=", "-p", &pid.to_string()])
        .output()
        .is_ok_and(|output| {
            output.status.success()
                && !String::from_utf8_lossy(&output.stdout)
                    .trim()
                    .starts_with('Z')
        })
}

/// Waits up to ten seconds for `done`.
fn eventually(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !done() {
        assert!(std::time::Instant::now() < deadline, "{what}");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// SIGTERM, which is how the app's Cancel reaches the CLI, during a clone: git's process group
/// is ended (its transport helper too), the folders the run made are removed, nothing is
/// registered, and the run reports `Cancelled`.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_cancelled_by_a_signal_puts_everything_back() {
    let home = Home::new("add-project-clone-cancel");
    let (url, pid_file) = hanging_transport(&home);
    let dest = home.path("src/new/api");
    let dest_arg = dest.to_string_lossy().into_owned();
    let args = ["add-project", &dest_arg, "--clone", &url, "--json"];
    let child = spawn_with_env(&home, &args, &[("GIT_ALLOW_PROTOCOL", OsStr::new("ext"))]);
    let helper = wait_for_pid(&pid_file);
    // SAFETY: signals the binary under test, which this test started.
    assert_eq!(unsafe { libc::kill(child.pid, libc::SIGTERM) }, 0);
    let run = finish(&args, child);
    run.assert_code(4);
    assert_eq!(run.error_kind(), "Cancelled");
    assert_eq!(run.envelope()["error"]["message"], "operation cancelled");
    clone_log(&run.stderr);
    eventually("the transport helper outlived the cancel", || {
        !process_alive(helper)
    });
    assert!(
        !home.path("src").exists(),
        "the cancelled clone left its folders"
    );
    assert_eq!(config_text(&home), "");
}

/// A clone whose registration fails, here on a config it can't read, keeps the clone and reports
/// `ConfigWriteFailed`, saying where the clone is.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_keeps_a_clone_it_cannot_register() {
    let home = Home::new("add-project-clone-unregistered");
    let origin = format!("file://{}", home.repo("origin/app").display());
    let dest = home.path("src/api");
    home.write_config("{bad");
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &dest.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(6);
    assert_eq!(run.error_kind(), "ConfigWriteFailed");
    assert_eq!(
        home.normalize(
            run.envelope()["error"]["message"]
                .as_str()
                .expect("message")
        ),
        "failed to write config: the clone is at /Users/dev/src/api but could not be registered: \
         failed to read config /Users/dev/.config/workroom/config.json: invalid character 'b' \
         looking for beginning of object key string"
    );
    assert_eq!(entries(&dest), [".git"]);
    assert_eq!(entries(&home.path("src")), ["api"], "its staging is left");
    assert_eq!(config_text(&home), "{bad");
}

/// `--create` whose `git init` fails is `VCSCommandFailed`, naming the folder, and removes the
/// folder it made; a write to a config folder it can't write to is `ConfigWriteFailed`.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_reports_a_failed_git_init_and_an_unwritable_config() {
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new("add-project-failures");
    write_file(&home.dir, "tools/git", "#!/bin/sh\nexit 1\n", 0o755);
    let path = format!(
        "{}:{}",
        home.path("tools").display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let fresh = home.path("src/new");
    let fresh_arg = fresh.to_string_lossy().into_owned();
    let run = run_with_env(
        &home,
        &["add-project", &fresh_arg, "--create", "--json"],
        &[("PATH", OsStr::new(&path))],
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "VCSCommandFailed");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!("version control command failed: git init {fresh_arg}: exit status 1")
    );
    assert!(!fresh.exists(), "the folder it made is left");
    assert_eq!(config_text(&home), "");

    if skip_as_root("add_project_reports_a_failed_git_init_and_an_unwritable_config") {
        return;
    }
    let project = home.repo("src/app");
    home.write_config("{}");
    let config_dir = home.path(".config/workroom");
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    let run = home.run(
        &home.dir,
        &["add-project", &project.to_string_lossy(), "--json"],
    );
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigWriteFailed");
    let message = run.envelope()["error"]["message"].to_string();
    assert!(
        message.starts_with("\"failed to write config") && message.contains("permission denied"),
        "{message}"
    );
    assert_eq!(config_text(&home), "{}");
}

/// A dead clone's staging, inside the destination and beside it, is swept before the clone, each
/// named on the log first: one with no lock whose pid is gone, one whose lock is free whatever its
/// pid, and an orphan lock file that is free. The clone then goes ahead.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_sweeps_a_dead_clones_staging() {
    let Some(host) = machine_host_or_skip("add_project_clone_sweeps_a_dead_clones_staging") else {
        return;
    };
    let home = Home::new("add-project-clone-sweep");
    let origin = format!("file://{}", home.repo("origin/app").display());
    let src = home.path("src");
    let dest = src.join("app");
    let me = std::process::id();
    let mut inside = vec![
        format!(".clone-{host}-{}-a1", dead_pid()),
        format!(".clone-{host}-{me}-b2"),
    ];
    for name in &inside {
        make_staging(&dest.join(name));
    }
    std::fs::write(dest.join(format!("{}.lock", inside[1])), "").expect("free lock");
    let beside_dir = format!(".app.clone-{host}-{}-c3", dead_pid());
    make_staging(&src.join(&beside_dir));
    let orphan = format!(".app.clone-{host}-{}-d4.lock", dead_pid());
    std::fs::write(src.join(&orphan), "").expect("orphan lock");
    inside.sort();
    let mut beside = vec![beside_dir, orphan];
    beside.sort();

    // --pretend looks past them, as the clone will, and leaves every one in place.
    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &dest.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
            "--pretend",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["would_clone"], true);
    let mut left = inside.clone();
    let locked = inside
        .iter()
        .find(|name| name.ends_with("-b2"))
        .expect("b2");
    left.push(format!("{locked}.lock"));
    left.sort();
    assert_eq!(entries(&dest), left);
    let mut around = beside.clone();
    around.push("app".to_string());
    around.sort();
    assert_eq!(entries(&src), around);

    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &dest.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(0);
    let log = clone_log(&run.stderr);
    let removed: Vec<String> = inside
        .iter()
        .chain(&beside)
        .map(|name| format!("Removing staging a crashed clone left: {name}"))
        .collect();
    assert_eq!(log[..removed.len()], removed[..], "{log:?}");
    assert!(
        log[removed.len()].starts_with(&format!("Cloning into '{}/.clone-{host}-", dest.display())),
        "{log:?}"
    );
    assert_eq!(entries(&dest), [".git"]);
    assert_eq!(entries(&src), ["app"]);
    assert_eq!(run.envelope()["path"], dest.to_string_lossy().as_ref());
}

/// What the sweep can't prove dead survives it and is named in the refusal: staging whose lock
/// a live process holds (git, after the CLI that started it died), another machine's, and one
/// with no lock whose process is running.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_keeps_staging_a_live_owner_or_another_machine_has() {
    let Some(host) =
        machine_host_or_skip("add_project_clone_keeps_staging_a_live_owner_or_another_machine_has")
    else {
        return;
    };
    let home = Home::new("add-project-clone-live");
    let origin = format!("file://{}", home.repo("origin/app").display());
    let dest = home.path("src/app");
    let other_host = if host == "0badf00d" {
        "0badf00e"
    } else {
        "0badf00d"
    };
    let held = format!(".clone-{host}-{}-held", dead_pid());
    let names = [
        held.clone(),
        format!(".clone-{other_host}-{}-x", dead_pid()),
        format!(".clone-{host}-{}-nolock", std::process::id()),
    ];
    for name in &names {
        make_staging(&dest.join(name));
    }
    let _lock = hold_lock(&dest.join(format!("{held}.lock")));
    let mut expected: Vec<String> = names.to_vec();
    expected.push(format!("{held}.lock"));
    expected.sort();

    let run = home.run(
        &home.dir,
        &[
            "add-project",
            &dest.to_string_lossy(),
            "--clone",
            &origin,
            "--json",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "DestinationNotEmpty");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!(
            "the destination folder is not empty: {} (a clone's staging is in the way: {}; remove \
             it if no clone is running)",
            dest.display(),
            expected.join(", ")
        )
    );
    assert_eq!(entries(&dest), expected);
    for name in &names {
        assert!(
            dest.join(name).join(".git/HEAD").exists(),
            "{name} was emptied"
        );
    }
    assert_eq!(config_text(&home), "");
}

/// A clone whose CLI is SIGKILLed while git runs: git still holds the staging's lock it
/// inherited, so a second clone refuses and names the staging, which is this machine's and this
/// CLI's by its name. Once git is gone the lock is free, and a third clone sweeps it and clones.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn add_project_clone_keeps_a_killed_clis_staging_until_its_git_is_gone() {
    let Some(host) =
        machine_host_or_skip("add_project_clone_keeps_a_killed_clis_staging_until_its_git_is_gone")
    else {
        return;
    };
    let home = Home::new("add-project-clone-killed");
    let (url, pid_file) = hanging_transport(&home);
    let origin = format!("file://{}", home.repo("origin/app").display());
    let dest = home.path("src/app");
    std::fs::create_dir_all(&dest).expect("dest");
    let dest_arg = dest.to_string_lossy().into_owned();
    let args = ["add-project", &dest_arg, "--clone", &url, "--json"];
    // This process's own child, which it kills and reaps while git lives on: `add-project` runs
    // under a coding agent as anywhere, so it needs no starting outside this tree.
    let mut child = Reaped(
        home.command(binary(), &home.dir)
            .args(args)
            .env("GIT_ALLOW_PROTOCOL", "ext")
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("start the binary"),
    );
    let mut helper = Helper(Some(wait_for_pid(&pid_file)));
    let cli = child.0.id();
    child.0.kill().expect("SIGKILL the CLI");
    child.0.wait().expect("reap the CLI");

    let staging = entries(&dest);
    assert_eq!(staging.len(), 2, "{staging:?}");
    assert!(
        staging[0].starts_with(&format!(".clone-{host}-{cli}-")),
        "{staging:?} isn't named for host {host} and pid {cli}"
    );
    assert_eq!(staging[1], format!("{}.lock", staging[0]));
    assert!(
        lock_is_held(&dest.join(&staging[1])),
        "git let go of the lock"
    );

    let clone = ["add-project", &dest_arg, "--clone", &origin, "--json"];
    let run = home.run(&home.dir, &clone);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "DestinationNotEmpty");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!(
            "the destination folder is not empty: {dest_arg} (a clone's staging is in the way: \
             {}; remove it if no clone is running)",
            staging.join(", ")
        )
    );
    assert_eq!(entries(&dest), staging);

    helper.kill();
    eventually("git kept the lock after its transport died", || {
        !lock_is_held(&dest.join(&staging[1]))
    });
    let run = home.run(&home.dir, &clone);
    run.assert_code(0);
    let log = clone_log(&run.stderr);
    assert_eq!(
        log[0],
        format!("Removing staging a crashed clone left: {}", staging[0])
    );
    assert_eq!(entries(&dest), [".git"]);
}

/// A spawned CLI, killed and reaped when it goes out of scope, so a failed assertion leaves no
/// process behind. Once reaped, `kill` signals nothing, so no reused pid is hit.
struct Reaped(std::process::Child);

impl Drop for Reaped {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The hanging transport helper's pid, SIGKILLed by [`Helper::kill`] or, when an assertion fails
/// first, on drop, so no `sleep 30` (and the git waiting on it) outlives the test. Killed once:
/// a second signal could hit a reused pid.
struct Helper(Option<i32>);

impl Helper {
    fn kill(&mut self) {
        if let Some(pid) = self.0.take() {
            // SAFETY: `kill(2)` takes no pointers; the pid is the transport helper this test's
            // script started, not yet signalled.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
    }
}

impl Drop for Helper {
    fn drop(&mut self) {
        self.kill();
    }
}

// --- delete-project ---

/// The digest of the teardown script `project_with_workroom` writes, as `workroom trust` records
/// it.
const STOPPING_SHA256: &str = "46afe9251fa214a976ea23e0094166dceb1f79f39ef879bd4cc3d59b26808059";

/// Go's `projectWithWorkroom`: a registered project with one real workroom, `calm-river`, whose
/// approved teardown script prints a line. Returns the project.
fn project_with_workroom(home: &Home, teardown: &str, digest: &str) -> PathBuf {
    let project = home.repo("src/app");
    let path = home.path("workrooms/calm-river");
    home.git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/calm-river",
            &path.to_string_lossy(),
        ],
    );
    write_file(
        &project,
        "scripts/workroom_teardown",
        &format!("#!/bin/sh\n{teardown}"),
        0o755,
    );
    home.write_config(&format!(
        "{{\"{project}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{digest}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{path}\"}}}}}}}}",
        project = project.display(),
        path = path.display(),
    ));
    project
}

/// The goldens Go's `TestContractDeleteProject` records, mode by mode, with what each leaves on
/// disk: the config-only mode and `--from-disk` remove no folder (the app trashes the paths it is
/// given), and `--with-workrooms` removes the worktree but keeps its branch.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_json_matches_the_goldens() {
    for (file, flags) in [
        ("delete-project.json", &[][..]),
        ("delete-project-with-workrooms.json", &["--with-workrooms"]),
        ("delete-project-from-disk.json", &["--from-disk"]),
    ] {
        let home = Home::new("delete-project-goldens");
        let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
        let project_arg = project.to_string_lossy().into_owned();
        let mut args = vec![
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
        ];
        args.extend_from_slice(flags);
        let run = home.run(&home.dir, &args);
        run.assert_code(0);
        check_golden(
            Owner::AppContract,
            file,
            &home.normalize(&normalize_version(&run.stdout)),
        );
        check_golden(
            Owner::AppContract,
            &file.replace(".json", "-events.ndjson"),
            &home.normalize(&run.stderr),
        );
        assert_eq!(config_text(&home), "{}", "{flags:?}");
        assert!(project.join("scripts").exists(), "{flags:?}");
        let worktree = home.path("workrooms/calm-river");
        assert_eq!(
            worktree.exists(),
            flags != ["--with-workrooms"],
            "{flags:?}"
        );
        assert_eq!(
            git_output(&home, &project, &["branch", "--format=%(refname:short)"]),
            "main\nworkroom/calm-river\n",
            "{flags:?}"
        );
    }
}

/// `--pretend` changes nothing in any mode (#798): config.json is left byte for byte, with no lock
/// file beside it, no teardown runs (its output would be on stderr), and the worktree, its branch
/// and the project's folder stay. It says what the real run would, in the same envelope: the
/// mode's golden. A project that isn't registered, with no config file at all, gets none.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_pretend_changes_nothing_in_any_mode() {
    for (file, flags) in [
        ("delete-project.json", &[][..]),
        ("delete-project-with-workrooms.json", &["--with-workrooms"]),
        ("delete-project-from-disk.json", &["--from-disk"]),
    ] {
        let home = Home::new("delete-project-pretend");
        let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
        let before = config_text(&home);
        let config_dir = home.path(".config/workroom");
        let files = entries(&config_dir);
        let project_arg = project.to_string_lossy().into_owned();
        let mut args = vec![
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
            "--pretend",
        ];
        args.extend_from_slice(flags);
        let run = home.run(&home.dir, &args);
        run.assert_code(0).assert_quiet_stderr();
        check_golden(
            Owner::AppContract,
            file,
            &home.normalize(&normalize_version(&run.stdout)),
        );
        assert_eq!(config_text(&home), before, "{flags:?}");
        assert_eq!(entries(&config_dir), files, "{flags:?}");
        assert!(home.path("workrooms/calm-river/.git").exists(), "{flags:?}");
        assert!(project.join("scripts").exists(), "{flags:?}");
        assert_eq!(
            git_output(&home, &project, &["branch", "--format=%(refname:short)"]),
            "main\nworkroom/calm-river\n",
            "{flags:?}"
        );
        assert_eq!(
            git_output(&home, &project, &["worktree", "list", "--porcelain"])
                .matches("worktree ")
                .count(),
            2,
            "{flags:?}"
        );

        let home = Home::new("delete-project-pretend-unregistered");
        let project = home.repo("src/app");
        let project_arg = project.to_string_lossy().into_owned();
        let mut args = vec![
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
            "--pretend",
        ];
        args.extend_from_slice(flags);
        let run = home.run(&home.dir, &args);
        run.assert_code(0).assert_quiet_stderr();
        assert!(!home.path(".config").exists(), "{flags:?}: wrote config");
    }
}

/// A relative path and its `--confirm` resolve to the canonical project, and a project whose
/// folder is gone is still removable: only its entry goes, the rest of the config stays.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_removes_only_the_entry_by_either_form_of_its_path() {
    let home = Home::new("delete-project-forms");
    let project = home.repo("src/app");
    let gone = home.path("src/gone");
    home.write_config(&format!(
        "{{\"channel\": \"pre\", \"{}\": {{\"vcs\": \"git\", \"workrooms\": {{}}}}, \"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"w\": {{\"path\": \"/nowhere/w\"}}}}}}}}",
        project.display(),
        gone.display()
    ));
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            "src/app",
            "--json",
            "--confirm",
            "src/app",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        home.normalize(&normalize_version(&run.stdout)),
        "{\"cli_version\":\"dev\",\"command\":\"delete-project\",\"ok\":true,\"path\":\"/Users/dev/src/app\",\"schema_version\":1,\"with_workrooms\":false}\n"
    );
    let gone_arg = gone.to_string_lossy().into_owned();
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            "src/gone",
            "--json",
            "--confirm",
            &gone_arg,
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(config_text(&home), "{\n  \"channel\": \"pre\"\n}");
    assert!(project.exists());
}

/// Each refusal before anything is torn down, with the config left as it was: no `--json`, no
/// path or two, a `--confirm` that doesn't match, a project with a remote workroom or its own
/// host, and an unsafe path for `--from-disk` (the root, HOME, the workrooms folder, an ancestor
/// of it or of another project).
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_refuses_before_tearing_anything_down() {
    let home = Home::new("delete-project-refusals");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let project_arg = project.to_string_lossy().into_owned();
    let remote = home.path("src/remote");
    let based = home.path("src/based");
    let config = format!(
        "{{\"{project}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{path}\"}}}}}}, \"{remote}\": {{\"vcs\": \"git\", \"workrooms\": {{\"r\": {{\"host\": {{\"driver\": \"boxd\"}}, \"path\": \"/home/r\"}}, \"s\": {{\"host\": {{\"state\": \"destroyed\"}}, \"path\": \"/home/s\"}}}}}}, \"{based}\": {{\"host\": {{\"id\": \"B1\"}}, \"vcs\": \"git\", \"workrooms\": {{}}}}}}",
        project = project.display(),
        path = home.path("workrooms/calm-river").display(),
        remote = remote.display(),
        based = based.display(),
    );
    home.write_config(&config);

    let plain = home.run(&home.dir, &["delete-project", &project_arg]);
    plain.assert_code(1);
    assert_eq!(plain.stdout, "");
    assert_eq!(
        plain.stderr,
        "Error: delete-project is only available in --json mode\n"
    );

    let mismatch = "confirmation value does not match the workroom name: --confirm <path> is \
                    required and must match the project path";
    let remote_arg = remote.to_string_lossy().into_owned();
    let based_arg = based.to_string_lossy().into_owned();
    let home_arg = home.dir.to_string_lossy().into_owned();
    let src_arg = home.path("src").to_string_lossy().into_owned();
    let workrooms_arg = home.path("workrooms").to_string_lossy().into_owned();
    let unsafe_path = |path: &str| {
        format!("refusing to delete an unsafe or reserved path: refusing to delete {path:?}")
    };
    for (args, code, kind, message, command) in [
        (
            vec!["delete-project", "--json"],
            1,
            "InternalError",
            "a path argument is required".to_string(),
            true,
        ),
        (
            vec!["delete-project", &project_arg, "x", "--json"],
            1,
            "InternalError",
            "accepts at most 1 arg(s), received 2".to_string(),
            false,
        ),
        (
            vec!["delete-project", &project_arg, "--json"],
            2,
            "ConfirmationMismatch",
            mismatch.to_string(),
            true,
        ),
        (
            vec![
                "delete-project",
                &project_arg,
                "--json",
                "--confirm",
                "nope",
                "--with-workrooms",
            ],
            2,
            "ConfirmationMismatch",
            mismatch.to_string(),
            true,
        ),
        (
            vec![
                "delete-project",
                &remote_arg,
                "--json",
                "--confirm",
                &remote_arg,
            ],
            3,
            "RemoteWorkroomUnsupported",
            format!(
                "not supported for a remote workroom yet: {remote_arg} has remote workrooms: r, s"
            ),
            true,
        ),
        (
            vec![
                "delete-project",
                &based_arg,
                "--json",
                "--confirm",
                &based_arg,
                "--from-disk",
            ],
            3,
            "RemoteWorkroomUnsupported",
            format!(
                "not supported for a remote workroom yet: {based_arg} has a remote host (its base machine)"
            ),
            true,
        ),
        (
            vec![
                "delete-project",
                "/",
                "--json",
                "--confirm",
                "/",
                "--from-disk",
            ],
            2,
            "UnsafeDeletePath",
            unsafe_path("/"),
            true,
        ),
        (
            vec![
                "delete-project",
                &home_arg,
                "--json",
                "--confirm",
                &home_arg,
                "--from-disk",
            ],
            2,
            "UnsafeDeletePath",
            unsafe_path(&home_arg),
            true,
        ),
        (
            vec![
                "delete-project",
                &src_arg,
                "--json",
                "--confirm",
                &src_arg,
                "--from-disk",
            ],
            2,
            "UnsafeDeletePath",
            unsafe_path(&src_arg),
            true,
        ),
        (
            vec![
                "delete-project",
                &workrooms_arg,
                "--json",
                "--confirm",
                &workrooms_arg,
                "--from-disk",
            ],
            2,
            "UnsafeDeletePath",
            unsafe_path(&workrooms_arg),
            true,
        ),
    ] {
        let run = home.run(&home.dir, &args);
        run.assert_code(code).assert_quiet_stderr();
        assert_eq!(run.error_kind(), kind, "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message.as_str(), "{args:?}");
        assert_eq!(
            envelope.get("command").is_some(),
            command,
            "{args:?}: {envelope}"
        );
        assert_eq!(config_text(&home), config, "{args:?}");
    }
    assert!(home.path("workrooms/calm-river").exists());
}

/// A teardown that fails stops the cascade with `TeardownScriptFailed`, its output streamed first,
/// and leaves the project and its workroom registered and in place, in either mode.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_keeps_the_project_when_a_teardown_fails() {
    for flag in ["--with-workrooms", "--from-disk"] {
        let home = Home::new("delete-project-teardown-fails");
        let project = project_with_workroom(
            &home,
            "echo failing\nexit 3\n",
            "6c0b3283060e825e71a20b65542912cc472c2589a65612149764cc58e7d66afc",
        );
        let before = config_text(&home);
        let project_arg = project.to_string_lossy().into_owned();
        let run = home.run(
            &home.dir,
            &[
                "delete-project",
                &project_arg,
                "--json",
                "--confirm",
                &project_arg,
                flag,
            ],
        );
        run.assert_code(5);
        assert_eq!(
            run.stderr, "{\"type\":\"log\",\"phase\":\"teardown\",\"text\":\"failing\"}\n",
            "{flag}"
        );
        assert_eq!(run.error_kind(), "TeardownScriptFailed", "{flag}");
        assert_eq!(
            run.envelope()["error"]["message"],
            format!(
                "teardown script failed: {}/scripts/workroom_teardown returned a non-zero exit code",
                project.display()
            )
        );
        assert_eq!(config_text(&home), before, "{flag}");
        assert!(home.path("workrooms/calm-river").exists(), "{flag}");
    }
}

/// `--from-disk` runs an entry's teardown in `<workrooms folder>/<name>` only where git registers
/// that folder for the project. A folder that is there and isn't (the user's, the entry's checkout
/// being elsewhere) is refused (`WorkspaceNotFound`) before anything runs, under `--pretend` too,
/// and the project kept; `--skip-teardown` runs nothing, so goes ahead. A stale entry whose folder
/// is gone, a workroom Jujutsu made and a project that is no longer a repository run no teardown
/// and go ahead as they did, trash paths and all, under `--pretend` alike.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_from_disk_runs_a_teardown_only_in_a_registered_folder() {
    let home = Home::new("delete-project-not-ours");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let checkout = home.path("elsewhere/mine");
    home.git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/mine",
            &checkout.to_string_lossy(),
        ],
    );
    for folder in ["workrooms/mine", "workrooms/plain", "workrooms/x"] {
        std::fs::create_dir_all(home.path(folder)).expect("folder");
        std::fs::write(home.path(folder).join("notes"), "keep").expect("notes");
    }
    // A project folder that is no longer a repository, with its teardown still there.
    let gone_repo = home.path("src/plain");
    write_file(
        &gone_repo,
        "scripts/workroom_teardown",
        "#!/bin/sh\necho stopping\n",
        0o755,
    );
    let config = |project: &Path, name: &str, path: &Path| {
        format!(
            "{{\"{}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"{name}\": {{\"path\": \"{}\"}}}}}}}}",
            project.display(),
            path.display()
        )
    };
    let refused = format!(
        "git worktree does not exist: git lists no worktree of this project at \"{}\"",
        home.path("workrooms/mine").display()
    );
    for flags in [&[][..], &["--pretend"]] {
        let written = config(&project, "mine", &checkout);
        home.write_config(&written);
        let p = project.to_string_lossy().into_owned();
        let p = p.as_str();
        let mut args = vec!["delete-project", p, "--json", "--confirm", p, "--from-disk"];
        args.extend(flags);
        let run = home.run(&home.dir, &args);
        run.assert_code(3).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "WorkspaceNotFound", "{flags:?}");
        assert_eq!(run.envelope()["error"]["message"], refused, "{flags:?}");
        assert_eq!(config_text(&home), written, "{flags:?}");
    }
    let (gone, plain, x) = (
        home.path("workrooms/gone"),
        home.path("workrooms/plain"),
        home.path("workrooms/x"),
    );
    let pretend = &["--pretend"][..];
    for (project, name, path, flags) in [
        (&project, "mine", &checkout, &["--skip-teardown"][..]),
        (&project, "gone", &gone, &[]),
        (&project, "gone", &gone, pretend),
        (&project, "plain", &plain, &[]),
        (&project, "plain", &plain, pretend),
        (&gone_repo, "x", &x, &[]),
        (&gone_repo, "x", &x, pretend),
    ] {
        home.write_config(&config(project, name, path));
        let p = project.to_string_lossy().into_owned();
        let p = p.as_str();
        let mut args = vec!["delete-project", p, "--json", "--confirm", p, "--from-disk"];
        args.extend(flags);
        let run = home.run(&home.dir, &args);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(
            run.envelope()["trash_paths"],
            serde_json::json!([p, path.to_string_lossy()]),
            "{name} {flags:?}"
        );
    }
    for folder in ["workrooms/mine", "workrooms/plain", "workrooms/x"] {
        assert_eq!(entries(&home.path(folder)), ["notes"], "{folder}");
    }
    assert!(checkout.join(".git").exists());
}

/// A workroom's config key that is no name, `..` or an absolute path (here the project's own
/// worktree elsewhere, which the teardown would otherwise run in), is refused as `InvalidName`
/// before anything runs, as `delete` refuses it: joined onto the workrooms folder it could lead
/// out of it.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_refuses_a_workroom_key_that_is_no_name() {
    let home = Home::new("delete-project-no-name");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let elsewhere = home.path("elsewhere/away");
    home.git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/away",
            &elsewhere.to_string_lossy(),
        ],
    );
    let project_arg = project.to_string_lossy().into_owned();
    for key in ["..".to_string(), elsewhere.to_string_lossy().into_owned()] {
        let written = format!(
            "{{\"{project_arg}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"{key}\": {{\"path\": \"{}\"}}}}}}}}",
            elsewhere.display()
        );
        home.write_config(&written);
        for flag in ["--with-workrooms", "--from-disk"] {
            let run = home.run(
                &home.dir,
                &[
                    "delete-project",
                    &project_arg,
                    "--json",
                    "--confirm",
                    &project_arg,
                    flag,
                ],
            );
            run.assert_code(3).assert_quiet_stderr();
            assert_eq!(run.error_kind(), "InvalidName", "{key} {flag}");
            assert_eq!(
                run.envelope()["error"]["message"],
                format!(
                    "workroom name must be alphanumeric (dashes and underscores allowed), and must \
                     not start or end with a dash or underscore: \"{key}\""
                ),
                "{key} {flag}"
            );
            assert_eq!(config_text(&home), written, "{key} {flag}");
            assert!(elsewhere.join(".git").exists(), "{key} {flag}");
        }
    }
}

/// A teardown script this Mac hasn't approved is refused with the script in the envelope, as the
/// app reads it to ask, and nothing is torn down; `--skip-teardown` runs none and goes ahead.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_refuses_an_unapproved_teardown_unless_skipped() {
    for flag in ["--with-workrooms", "--from-disk"] {
        let home = Home::new("delete-project-untrusted");
        let project = project_with_workroom(&home, "echo hi\n", "deadbeef");
        let before = config_text(&home);
        let project_arg = project.to_string_lossy().into_owned();
        let run = home.run(
            &home.dir,
            &[
                "delete-project",
                &project_arg,
                "--json",
                "--confirm",
                &project_arg,
                flag,
            ],
        );
        run.assert_code(3).assert_quiet_stderr();
        assert_eq!(
            normalize_version(&run.stdout),
            "{\"cli_version\":\"dev\",\"command\":\"delete-project\",\"error\":{\"kind\":\"ScriptNotTrusted\",\"message\":\"script is not trusted on this Mac: scripts/workroom_teardown in the project's root is new, or changed since it was approved. Review and approve it with `workroom trust`\"},\"ok\":false,\"schema_version\":1,\"script\":{\"bytes\":\"IyEvYmluL3NoCmVjaG8gaGkK\",\"exempt\":false,\"file\":\"scripts/workroom_teardown\",\"name\":\"workroom_teardown\",\"origin\":\"root\",\"sha256\":\"299001868fb8c02fd431c336c6d058f5558c5dff5b5af5e6fe04b870a6a9cbba\",\"text\":\"#!/bin/sh\\necho hi\\n\",\"trusted\":false}}\n",
            "{flag}"
        );
        assert_eq!(config_text(&home), before, "{flag}");
        assert!(home.path("workrooms/calm-river").exists(), "{flag}");

        let run = home.run(
            &home.dir,
            &[
                "delete-project",
                &project_arg,
                "--json",
                "--confirm",
                &project_arg,
                flag,
                "--skip-teardown",
            ],
        );
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(config_text(&home), "{}", "{flag}");
        assert_eq!(
            home.path("workrooms/calm-river").exists(),
            flag == "--from-disk",
            "{flag}"
        );
    }
}

/// A workroom's own copy of the teardown script is the one that runs, judged as the workroom's;
/// a gitignored root copy needs no approval.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_judges_the_workrooms_copy_and_exempts_an_ignored_root_copy() {
    let home = Home::new("delete-project-script-origin");
    let project = project_with_workroom(&home, "echo stopping\n", "deadbeef");
    let worktree = home.path("workrooms/calm-river");
    write_file(
        &worktree,
        "scripts/workroom_teardown",
        "#!/bin/sh\necho mine\n",
        0o755,
    );
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
            "--with-workrooms",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(envelope["script"]["origin"], "workroom");
    assert_eq!(envelope["script"]["text"], "#!/bin/sh\necho mine\n");
    assert_eq!(
        envelope["error"]["message"],
        "script is not trusted on this Mac: scripts/workroom_teardown in the workroom is new, or \
         changed since it was approved. Run the same command in a terminal to review and approve it"
    );

    std::fs::remove_file(worktree.join("scripts/workroom_teardown")).expect("remove copy");
    std::fs::write(project.join(".gitignore"), "scripts/\n").expect("gitignore");
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
            "--with-workrooms",
        ],
    );
    run.assert_code(0);
    assert_eq!(
        run.stderr,
        "{\"type\":\"log\",\"phase\":\"teardown\",\"text\":\"stopping\"}\n"
    );
    assert!(!worktree.exists());
}

/// The teardown a delete would run is judged as `trust` judges it: a gitignored root copy that is
/// a symlink is not exempt, a link to a device (/dev/zero) is refused unread, and a workroom's
/// copy over the 1 MiB a script may be is refused. Nothing is torn down.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_refuses_a_linked_device_or_oversize_teardown() {
    let home = Home::new("delete-project-unjudged");
    let project = project_with_workroom(&home, "echo hi\n", "deadbeef");
    let worktree = home.path("workrooms/calm-river");
    let before = config_text(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let delete = || {
        let run = home.run(
            &home.dir,
            &[
                "delete-project",
                &project_arg,
                "--json",
                "--confirm",
                &project_arg,
                "--with-workrooms",
            ],
        );
        run.assert_code(3).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "ScriptNotTrusted");
        assert_eq!(config_text(&home), before);
        assert!(worktree.exists());
        run.envelope()
    };
    let teardown = project.join("scripts/workroom_teardown");
    std::fs::rename(&teardown, project.join("scripts/real.sh")).expect("move teardown");
    std::os::unix::fs::symlink("real.sh", &teardown).expect("link");
    std::fs::write(project.join(".gitignore"), "scripts/workroom_teardown\n").expect("gitignore");
    let envelope = delete();
    assert_eq!(envelope["script"]["origin"], "root", "{envelope}");
    assert_eq!(envelope["script"]["exempt"], false);
    assert_eq!(envelope["script"]["text"], "#!/bin/sh\necho hi\n");

    std::fs::remove_file(&teardown).expect("remove link");
    std::os::unix::fs::symlink("/dev/zero", &teardown).expect("link");
    let envelope = delete();
    assert_eq!(
        home.normalize(envelope["error"]["message"].as_str().expect("message")),
        "script is not trusted on this Mac: /Users/dev/src/app/scripts/workroom_teardown is not a \
         regular file"
    );
    assert_eq!(envelope.get("script"), None, "{envelope}");

    write_file(
        &worktree,
        "scripts/workroom_teardown",
        &"#".repeat((1 << 20) + 1),
        0o755,
    );
    let envelope = delete();
    assert_eq!(
        home.normalize(envelope["error"]["message"].as_str().expect("message")),
        "script is not trusted on this Mac: /Users/dev/workrooms/calm-river/scripts/\
         workroom_teardown is larger than 1048576 bytes"
    );
}

/// `--with-workrooms` deletes each workroom as `delete` does: one whose folder holds no git
/// checkout is only forgotten, its folder left; a name `delete` refuses stops it with the project
/// kept.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_with_workrooms_deletes_each_as_delete_does() {
    let home = Home::new("delete-project-cascade");
    let project = home.repo("src/app");
    let real = home.path("workrooms/calm-river");
    home.git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/calm-river",
            &real.to_string_lossy(),
        ],
    );
    let orphan = home.path("elsewhere/orphan");
    std::fs::create_dir_all(&orphan).expect("orphan");
    std::fs::write(orphan.join("notes"), "keep").expect("notes");
    let config = |extra: &str| {
        format!(
            "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{}\"}}, \"orphan\": {{\"path\": \"{}\"}}{extra}}}}}}}",
            project.display(),
            real.display(),
            orphan.display()
        )
    };
    home.write_config(&config(", \"bad name\": {\"path\": \"/x\"}"));
    let project_arg = project.to_string_lossy().into_owned();
    let args = [
        "delete-project",
        &project_arg,
        "--json",
        "--confirm",
        &project_arg,
        "--with-workrooms",
    ];
    let run = home.run(&home.dir, &args);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InvalidName");
    assert_eq!(
        run.envelope()["error"]["message"],
        "workroom name must be alphanumeric (dashes and underscores allowed), and must not start \
         or end with a dash or underscore: \"bad name\""
    );
    assert_eq!(
        config_text(&home),
        config(", \"bad name\": {\"path\": \"/x\"}")
    );

    home.write_config(&config(""));
    let run = home.run(&home.dir, &args);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(config_text(&home), "{}");
    assert!(!real.exists());
    assert_eq!(entries(&orphan), ["notes"]);

    // A project that is itself a workroom is refused, as `delete` refuses it.
    let inner = home.repo("src/inner");
    std::fs::write(inner.join(".Workroom"), "").expect(".Workroom");
    let inner_arg = inner.to_string_lossy().into_owned();
    let inner_config = format!(
        "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"w\": {{\"path\": \"/x/w\"}}}}}}}}",
        inner.display()
    );
    home.write_config(&inner_config);
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &inner_arg,
            "--json",
            "--confirm",
            &inner_arg,
            "--with-workrooms",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InWorkroom");
    assert_eq!(config_text(&home), inner_config);

    // A project folder that is no repository can't have its worktrees removed.
    let plain = home.path("src/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    let plain_arg = plain.to_string_lossy().into_owned();
    let plain_config = format!(
        "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"w\": {{\"path\": \"/x/w\"}}}}}}}}",
        plain.display()
    );
    home.write_config(&plain_config);
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &plain_arg,
            "--json",
            "--confirm",
            &plain_arg,
            "--with-workrooms",
        ],
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "UnsupportedVCS");
    assert_eq!(config_text(&home), plain_config);
}

/// A config that can't be read fails the command and is left as it was.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_reports_an_unreadable_config() {
    let home = Home::new("delete-project-bad-config");
    let project = home.repo("src/app");
    home.write_config("{bad");
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
        ],
    );
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    assert_eq!(config_text(&home), "{bad");
}

/// `--with-workrooms` stops at a workroom git has no worktree for (`WorkspaceNotFound`) and at one
/// git won't remove (`VCSCommandFailed`, here a locked worktree), keeping the project registered
/// for a retry; a config folder it can't write to is `ConfigWriteFailed`.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_project_reports_a_missing_worktree_a_failed_git_and_an_unwritable_config() {
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new("delete-project-failures");
    let project = home.repo("src/app");
    let project_arg = project.to_string_lossy().into_owned();
    let delete = [
        "delete-project",
        &project_arg,
        "--json",
        "--confirm",
        &project_arg,
        "--with-workrooms",
    ];
    let ghost =
        format!("{{\"{project_arg}\": {{\"vcs\": \"git\", \"workrooms\": {{\"ghost\": {{}}}}}}}}");
    home.write_config(&ghost);
    let run = home.run(&home.dir, &delete);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "WorkspaceNotFound");
    assert_eq!(
        run.envelope()["error"]["message"],
        "git worktree does not exist: Git worktree 'ghost' does not exist"
    );
    assert_eq!(config_text(&home), ghost);

    let home = Home::new("delete-project-failures");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let project_arg = project.to_string_lossy().into_owned();
    let worktree = home.path("workrooms/calm-river");
    home.git(&project, &["worktree", "lock", &worktree.to_string_lossy()]);
    let before = config_text(&home);
    let delete = [
        "delete-project",
        &project_arg,
        "--json",
        "--confirm",
        &project_arg,
        "--with-workrooms",
        "--skip-teardown",
    ];
    let run = home.run(&home.dir, &delete);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "VCSCommandFailed");
    assert_eq!(
        run.envelope()["error"]["message"],
        "version control command failed: exit status 128"
    );
    assert!(worktree.join(".git").exists(), "the locked worktree went");
    assert_eq!(config_text(&home), before);

    if skip_as_root(
        "delete_project_reports_a_missing_worktree_a_failed_git_and_an_unwritable_config",
    ) {
        return;
    }
    let config_dir = home.path(".config/workroom");
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    let run = home.run(
        &home.dir,
        &[
            "delete-project",
            &project_arg,
            "--json",
            "--confirm",
            &project_arg,
        ],
    );
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigWriteFailed");
    let message = run.envelope()["error"]["message"].to_string();
    assert!(
        message.starts_with("\"failed to write config") && message.contains("permission denied"),
        "{message}"
    );
    assert_eq!(config_text(&home), before);
}

// --- delete (#678) ---
//
// `workroom delete NAME`: the app runs it with `--json --confirm NAME`, a person without. Besides
// the output, each test checks what the run leaves: what a delete removes (the worktree and its
// entry), what it never does (the branch, a folder that isn't the workroom's checkout, another
// project's worktree), and that a delete that stops leaves the workroom as it was.

/// The digest of the teardown script that echoes `failing` and exits 3.
const FAILING_SHA256: &str = "6c0b3283060e825e71a20b65542912cc472c2589a65612149764cc58e7d66afc";

/// The config `project_with_workroom` leaves once `calm-river` is deleted, as Go writes it.
fn config_without_calm_river(project: &Path, digest: &str) -> String {
    format!(
        "{{\n  \"{}\": {{\n    \"trusted_scripts\": {{\n      \"workroom_teardown\": \"{digest}\"\n    }},\n    \"vcs\": \"git\",\n    \"workrooms\": {{}}\n  }}\n}}",
        project.display()
    )
}

/// `delete calm-river --json --confirm calm-river --project <project>`, with `extra` after it.
fn delete_args<'a>(project: &'a str, extra: &[&'a str]) -> Vec<&'a str> {
    let mut args = vec![
        "delete",
        "calm-river",
        "--json",
        "--confirm",
        "calm-river",
        "--project",
        project,
    ];
    args.extend_from_slice(extra);
    args
}

/// Runs the binary under test as [`Home::run`] does, with nothing on stdin and in a session of its
/// own (`outside` starts one), so there is no terminal it could ask on even when the test runs in
/// one (Go's prompt opens /dev/tty, which would wait on the developer's), with `env` set on top.
fn run_without_a_terminal(home: &Home, cwd: &Path, args: &[&str], env: &[(&str, &OsStr)]) -> Run {
    let mut command = home.command(binary(), cwd);
    command.args(args).stdin(std::process::Stdio::null());
    for (key, value) in env {
        command.env(key, value);
    }
    Run::from(args, outside::spawn(command, None).wait_with_output())
}

/// The goldens Go's `TestContract` records for `delete`: the teardown's output as `teardown`
/// events, then the envelope. The worktree goes, uncommitted work in it too (Go removes it with
/// `--force`), and so does its entry; its branch, the project's scripts and a folder of the
/// user's beside it in the workrooms folder stay.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_json_matches_the_goldens() {
    let home = Home::new("delete-goldens");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let worktree = home.path("workrooms/calm-river");
    std::fs::write(worktree.join("draft.txt"), "unsaved").expect("draft");
    let notes = home.path("workrooms/notes");
    std::fs::create_dir_all(&notes).expect("notes");
    std::fs::write(notes.join("todo"), "keep").expect("todo");
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(&home.dir, &delete_args(&project_arg, &[]));
    run.assert_code(0);
    check_golden(
        Owner::AppContract,
        "delete.json",
        &home.normalize(&normalize_version(&run.stdout)),
    );
    check_golden(
        Owner::AppContract,
        "delete-events.ndjson",
        &home.normalize(&run.stderr),
    );
    assert_eq!(
        config_text(&home),
        config_without_calm_river(&project, STOPPING_SHA256)
    );
    assert!(!worktree.exists(), "the worktree is still there");
    assert_eq!(entries(&home.path("workrooms")), ["notes"]);
    assert_eq!(entries(&notes), ["todo"]);
    assert!(project.join("scripts/workroom_teardown").exists());
    assert_eq!(
        git_output(&home, &project, &["branch", "--format=%(refname:short)"]),
        "main\nworkroom/calm-river\n"
    );
    assert_eq!(
        git_output(&home, &project, &["worktree", "list", "--porcelain"])
            .matches("worktree ")
            .count(),
        1,
        "git still lists the workroom"
    );
}

/// A `workrooms_dir` with `//`, `/./` and a `..` past a folder that doesn't exist: the workroom's
/// path is joined onto it and cleaned, as Go's `workroomPath` joins it (`filepath.Join`), so the
/// workroom is found and deleted, teardown and all, where a path left as written names nothing.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_cleans_the_workroom_path_it_joins_onto_workrooms_dir() {
    let home = Home::new("delete-clean-path");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let worktree = home.path("workrooms/calm-river");
    let config = config_text(&home).replacen(
        '{',
        &format!(
            "{{\"workrooms_dir\": \"{}//gone/../workrooms/./\", ",
            home.dir.display()
        ),
        1,
    );
    home.write_config(&config);
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(&home.dir, &delete_args(&project_arg, &[]));
    run.assert_code(0);
    assert_eq!(run.envelope()["ok"], true);
    assert!(
        run.stderr.contains("\"text\":\"stopping\""),
        "{}",
        run.stderr
    );
    assert!(!worktree.exists(), "the worktree is still there");
    assert!(
        !config_text(&home).contains("calm-river"),
        "{}",
        config_text(&home)
    );
}

/// A teardown that fails stops the delete with `TeardownScriptFailed` (exit 5), its output
/// streamed first, and the workroom, its uncommitted work and its entry stay. The app's Delete
/// Anyway (`--skip-teardown`) then deletes it without running the script.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_stops_at_a_failed_teardown_and_skip_teardown_deletes_anyway() {
    let home = Home::new("delete-teardown-fails");
    let project = project_with_workroom(&home, "echo failing\nexit 3\n", FAILING_SHA256);
    let worktree = home.path("workrooms/calm-river");
    std::fs::write(worktree.join("draft.txt"), "unsaved").expect("draft");
    let before = config_text(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(&home.dir, &delete_args(&project_arg, &[]));
    run.assert_code(5);
    assert_eq!(
        run.stderr,
        "{\"type\":\"log\",\"phase\":\"teardown\",\"text\":\"failing\"}\n"
    );
    assert_eq!(
        normalize_version(&run.stdout),
        format!(
            "{{\"cli_version\":\"dev\",\"command\":\"delete\",\"error\":{{\"kind\":\"TeardownScriptFailed\",\"message\":\"teardown script failed: {}/scripts/workroom_teardown returned a non-zero exit code\"}},\"ok\":false,\"schema_version\":1}}\n",
            project.display()
        )
    );
    assert_eq!(config_text(&home), before);
    assert_eq!(
        std::fs::read_to_string(worktree.join("draft.txt")).expect("draft kept"),
        "unsaved"
    );

    let run = home.run(&home.dir, &delete_args(&project_arg, &["--skip-teardown"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["name"], "calm-river");
    assert_eq!(
        config_text(&home),
        config_without_calm_river(&project, FAILING_SHA256)
    );
    assert!(!worktree.exists(), "Delete Anyway left the worktree");
    assert_eq!(
        git_output(&home, &project, &["branch", "--format=%(refname:short)"]),
        "main\nworkroom/calm-river\n"
    );
}

/// The app's Cancel (SIGTERM) during the teardown ends the script's tree and still writes the
/// envelope, the teardown's failure (exit 5); the workroom stays.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_cancelled_during_the_teardown_reports_it_failed_and_keeps_the_workroom() {
    let home = Home::new("delete-cancel");
    let project = project_with_workroom(
        &home,
        "echo $$ > \"$WORKROOM_PATH/../teardown.pid\"\nexec sleep 30\n",
        "d98f6e168450582ce0c6bc023853d63e4d6ff916d9126893d7f43bcbac745216",
    );
    let before = config_text(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let args = delete_args(&project_arg, &[]);
    let child = spawn_with_env(&home, &args, &[]);
    let script = wait_for_pid(&home.path("workrooms/teardown.pid"));
    // SAFETY: signals the binary under test, which this test started.
    assert_eq!(unsafe { libc::kill(child.pid, libc::SIGTERM) }, 0);
    let run = finish(&args, child);
    run.assert_code(5).assert_quiet_stderr();
    assert_eq!(
        normalize_version(&run.stdout),
        format!(
            "{{\"cli_version\":\"dev\",\"command\":\"delete\",\"error\":{{\"kind\":\"TeardownScriptFailed\",\"message\":\"teardown script failed: {}/scripts/workroom_teardown returned a non-zero exit code\"}},\"ok\":false,\"schema_version\":1}}\n",
            project.display()
        )
    );
    eventually("the teardown script outlived the cancel", || {
        !process_alive(script)
    });
    assert_eq!(config_text(&home), before);
    assert!(home.path("workrooms/calm-river/.git").exists());
}

/// `--json` needs a name and a `--confirm` that matches it. A name that isn't one (a path, `..`)
/// is `InvalidName`, so no path outside the workrooms folder is ever reached. A workroom that
/// isn't there, or a project folder that isn't one, is reported before a wrong `--confirm` is,
/// as Go checks them first; `--pretend` checks `--confirm` as well (Go's checked none). Nothing
/// is touched.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_refuses_without_a_matching_confirmation() {
    let home = Home::new("delete-confirm");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let before = config_text(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let plain = home.path("src/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    let plain_arg = plain.to_string_lossy().into_owned();
    let inner = home.path("workrooms/calm-river");
    std::fs::write(inner.join(".Workroom"), "").expect(".Workroom");
    let inner_arg = inner.to_string_lossy().into_owned();
    let invalid = "workroom name must be alphanumeric (dashes and underscores allowed), and must \
                   not start or end with a dash or underscore";
    let p = project_arg.as_str();
    for (args, code, kind, message) in [
        (
            vec!["delete", "--json", "--project", p],
            3,
            "InvalidName",
            format!(
                "{invalid}: a workroom name is required in --json mode (interactive delete is \
                 unavailable)"
            ),
        ),
        (
            vec![
                "delete",
                "--json",
                "--confirm",
                "calm-river",
                "--project",
                p,
            ],
            3,
            "InvalidName",
            format!(
                "{invalid}: a workroom name is required in --json mode (interactive delete is \
                 unavailable)"
            ),
        ),
        (
            vec!["delete", "calm-river", "--json", "--project", p],
            2,
            "ConfirmationMismatch",
            "confirmation value does not match the workroom name: --confirm <name> is required \
             in --json mode"
                .to_string(),
        ),
        (
            vec![
                "delete",
                "calm-river",
                "--json",
                "--confirm",
                "nope",
                "--project",
                p,
            ],
            2,
            "ConfirmationMismatch",
            "confirmation value does not match the workroom name: --confirm value 'nope' does \
             not match workroom name 'calm-river'"
                .to_string(),
        ),
        (
            vec!["delete", "..", "--json", "--confirm", "..", "--project", p],
            3,
            "InvalidName",
            format!("{invalid}: \"..\""),
        ),
        (
            vec![
                "delete",
                "a/b",
                "--json",
                "--confirm",
                "a/b",
                "--project",
                p,
            ],
            3,
            "InvalidName",
            format!("{invalid}: \"a/b\""),
        ),
        (
            vec!["delete", "_x", "--json", "--confirm", "_x", "--project", p],
            3,
            "InvalidName",
            format!("{invalid}: \"_x\""),
        ),
        (
            vec![
                "delete",
                "nope",
                "--json",
                "--confirm",
                "other",
                "--project",
                p,
            ],
            3,
            "WorkspaceNotFound",
            "git worktree does not exist: Git worktree 'nope' does not exist".to_string(),
        ),
        (
            vec![
                "delete",
                "calm-river",
                "--json",
                "--confirm",
                "nope",
                "--project",
                &plain_arg,
            ],
            3,
            "UnsupportedVCS",
            "no supported VCS detected in this directory. Workroom requires Git to manage \
             workrooms"
                .to_string(),
        ),
        (
            vec![
                "delete",
                "calm-river",
                "--json",
                "--confirm",
                "nope",
                "--project",
                &inner_arg,
            ],
            3,
            "InWorkroom",
            "looks like you are already in a workroom. Run this command from the root of your \
             main development directory, not from within an existing workroom"
                .to_string(),
        ),
    ] {
        let run = home.run(&home.dir, &args);
        run.assert_code(code).assert_quiet_stderr();
        assert_eq!(run.error_kind(), kind, "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message.as_str(), "{args:?}");
        assert_eq!(envelope["command"], "delete", "{args:?}");
        assert_eq!(config_text(&home), before, "{args:?}");
        assert!(inner.join(".git").exists(), "{args:?}");
    }

    // Two names are a usage error, before the command runs.
    let run = home.run(&home.dir, &["delete", "a", "b", "--json", "--project", p]);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    let envelope = run.envelope();
    assert_eq!(
        envelope["error"]["message"],
        "accepts at most 1 arg(s), received 2"
    );
    assert!(envelope.get("command").is_none(), "{envelope}");

    // `--pretend` checks the confirmation too, as the real run would (#798), and changes nothing.
    let run = home.run(
        &home.dir,
        &[
            "delete",
            "calm-river",
            "--json",
            "--confirm",
            "nope",
            "--pretend",
            "--project",
            p,
        ],
    );
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfirmationMismatch");
    let run = home.run(
        &home.dir,
        &[
            "delete",
            "calm-river",
            "--json",
            "--confirm",
            "calm-river",
            "--pretend",
            "--project",
            p,
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalize_version(&run.stdout),
        "{\"cli_version\":\"dev\",\"command\":\"delete\",\"name\":\"calm-river\",\"ok\":true,\"schema_version\":1}\n"
    );
    assert_eq!(config_text(&home), before);
    assert!(inner.join(".git").exists());
}

/// What a delete may only forget, never remove: a workroom whose folder holds no git checkout
/// (a workspace Jujutsu made before #266) loses its entry, with its folder and files left and no
/// teardown run in it; so does a remote workroom whose host is destroyed. Each is confirmed first.
/// A remote workroom whose host is still there is refused, and an entry git has no worktree for
/// whose folder is a checkout (another project's worktree) is `WorkspaceNotFound`, kept.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_only_forgets_what_isnt_its_worktree() {
    let home = Home::new("delete-forget");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let project_arg = project.to_string_lossy().into_owned();
    let orphan = home.path("elsewhere/orphan");
    std::fs::create_dir_all(&orphan).expect("orphan");
    std::fs::write(orphan.join("notes"), "keep").expect("notes");
    let other = home.repo("src/other");
    let shared = home.path("workrooms/shared");
    home.git(
        &other,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/shared",
            &shared.to_string_lossy(),
        ],
    );
    std::fs::write(shared.join("work"), "theirs").expect("work");
    let config = |workrooms: &str| {
        format!(
            "{{\"{project}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{calm}\"}}{workrooms}}}}}, \"{other}\": {{\"vcs\": \"git\", \"workrooms\": {{\"shared\": {{\"path\": \"{shared}\"}}}}}}}}",
            project = project.display(),
            calm = home.path("workrooms/calm-river").display(),
            other = other.display(),
            shared = shared.display(),
        )
    };
    let entries_of = format!(
        ", \"gone\": {{\"host\": {{\"state\": \"destroyed\"}}, \"path\": \"/home/workroom/gone\"}}, \"live\": {{\"host\": {{\"driver\": \"boxd\"}}, \"path\": \"/home/workroom/live\"}}, \"orphan\": {{\"path\": \"{}\"}}, \"shared\": {{\"path\": \"{}\"}}",
        orphan.display(),
        shared.display()
    );
    let written = config(&entries_of);
    home.write_config(&written);
    let p = project_arg.as_str();

    for (name, code, kind, message) in [
        (
            "live",
            3,
            "RemoteWorkroomUnsupported",
            "not supported for a remote workroom yet: workroom 'live' is remote",
        ),
        (
            "shared",
            3,
            "WorkspaceNotFound",
            "git worktree does not exist: Git worktree 'shared' does not exist",
        ),
        (
            "orphan",
            2,
            "ConfirmationMismatch",
            "confirmation value does not match the workroom name: --confirm value 'nope' does not \
             match workroom name 'orphan'",
        ),
        (
            "gone",
            2,
            "ConfirmationMismatch",
            "confirmation value does not match the workroom name: --confirm value 'nope' does not \
             match workroom name 'gone'",
        ),
    ] {
        let run = home.run(
            &home.dir,
            &[
                "delete",
                name,
                "--json",
                "--confirm",
                "nope",
                "--project",
                p,
            ],
        );
        run.assert_code(code).assert_quiet_stderr();
        assert_eq!(run.error_kind(), kind, "{name}");
        assert_eq!(run.envelope()["error"]["message"], message, "{name}");
        assert_eq!(config_text(&home), written, "{name}");
    }

    for name in ["orphan", "gone"] {
        let run = home.run(
            &home.dir,
            &["delete", name, "--json", "--confirm", name, "--project", p],
        );
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(
            normalize_version(&run.stdout),
            format!(
                "{{\"cli_version\":\"dev\",\"command\":\"delete\",\"name\":\"{name}\",\"ok\":true,\"schema_version\":1}}\n"
            )
        );
    }
    let left: serde_json::Value =
        serde_json::from_str(&config_text(&home)).expect("config is JSON");
    let names: Vec<&String> = left[&project_arg]["workrooms"]
        .as_object()
        .expect("workrooms")
        .keys()
        .collect();
    assert_eq!(names, ["calm-river", "live", "shared"]);
    assert_eq!(
        left[other.to_string_lossy().as_ref()]["workrooms"]["shared"]["path"],
        shared.to_string_lossy().as_ref()
    );
    assert_eq!(entries(&orphan), ["notes"]);
    assert_eq!(
        std::fs::read_to_string(shared.join("work")).expect("work"),
        "theirs"
    );
    assert!(home.path("workrooms/calm-river/.git").exists());
}

/// The teardown runs in `<workrooms folder>/<name>` and `git worktree remove` removes it, so that
/// folder must be a worktree git registers for this project. When git lists the name for this
/// project but that folder is another project's worktree, or a folder of the user's, the delete
/// is refused (`WorkspaceNotFound`) before the teardown runs, under `--pretend` too. With
/// `--skip-teardown` no script would run, and git refuses the removal (`VCSCommandFailed`), as it
/// does a locked worktree. Each keeps its files and its entry.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_never_removes_a_folder_git_wont_remove_for_the_project() {
    let home = Home::new("delete-not-ours");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let project_arg = project.to_string_lossy().into_owned();
    // The project's own worktrees named `theirs` and `mine`, elsewhere.
    for name in ["theirs", "mine"] {
        home.git(
            &project,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                &format!("workroom/{name}"),
                &home.path(&format!("elsewhere/{name}")).to_string_lossy(),
            ],
        );
    }
    // `workrooms/theirs` is another project's worktree, `workrooms/mine` a folder of the user's.
    let other = home.repo("src/other");
    let theirs = home.path("workrooms/theirs");
    home.git(
        &other,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/theirs",
            &theirs.to_string_lossy(),
        ],
    );
    std::fs::write(theirs.join("work"), "theirs").expect("work");
    let mine = home.path("workrooms/mine");
    std::fs::create_dir_all(&mine).expect("mine");
    std::fs::write(mine.join("notes"), "keep").expect("notes");
    let written = format!(
        "{{\"{project}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{calm}\"}}, \"mine\": {{\"path\": \"{em}\"}}, \"theirs\": {{\"path\": \"{et}\"}}}}}}}}",
        project = project.display(),
        calm = home.path("workrooms/calm-river").display(),
        em = home.path("elsewhere/mine").display(),
        et = home.path("elsewhere/theirs").display(),
    );
    home.write_config(&written);
    let p = project_arg.as_str();
    for (name, pretend) in [
        ("theirs", false),
        ("mine", false),
        ("theirs", true),
        ("mine", true),
    ] {
        let mut args = vec!["delete", name, "--json", "--confirm", name, "--project", p];
        if pretend {
            args.push("--pretend");
        }
        let run = home.run(&home.dir, &args);
        run.assert_code(3).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "WorkspaceNotFound", "{name}");
        assert_eq!(
            run.envelope()["error"]["message"],
            format!(
                "git worktree does not exist: git lists no worktree of this project at \"{}\"",
                home.path(&format!("workrooms/{name}")).display()
            ),
            "{name}"
        );
        assert_eq!(config_text(&home), written, "{name}");
        assert!(
            home.path(&format!("elsewhere/{name}/.git")).exists(),
            "{name}"
        );
    }
    for name in ["theirs", "mine"] {
        let run = home.run(
            &home.dir,
            &[
                "delete",
                name,
                "--json",
                "--confirm",
                name,
                "--project",
                p,
                "--skip-teardown",
            ],
        );
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "VCSCommandFailed", "{name}");
        assert_eq!(
            run.envelope()["error"]["message"],
            "version control command failed: exit status 128",
            "{name}"
        );
        assert_eq!(config_text(&home), written, "{name}");
    }
    assert_eq!(
        std::fs::read_to_string(theirs.join("work")).expect("work"),
        "theirs"
    );
    assert_eq!(entries(&mine), ["notes"]);

    let worktree = home.path("workrooms/calm-river");
    std::fs::write(worktree.join("draft.txt"), "unsaved").expect("draft");
    home.git(&project, &["worktree", "lock", &worktree.to_string_lossy()]);
    let run = home.run(&home.dir, &delete_args(p, &["--skip-teardown"]));
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "VCSCommandFailed");
    assert_eq!(
        std::fs::read_to_string(worktree.join("draft.txt")).expect("draft kept"),
        "unsaved"
    );
    assert_eq!(config_text(&home), written);
}

/// `--pretend` fails where the real run would, with its envelope (#798), and changes nothing: a
/// config entry git lists no worktree for (whose folder is another checkout), a locked worktree
/// (which one `--force` doesn't remove), a `--confirm` that doesn't match and an unapproved
/// teardown script; for `delete` and for `delete-project --with-workrooms`'s cascade.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_pretend_fails_where_the_real_delete_would() {
    let unapproved = "0".repeat(64);
    for (case, command) in [
        ("unlisted", "delete"),
        ("unlisted", "delete-project"),
        ("locked", "delete"),
        ("locked", "delete-project"),
        ("confirm", "delete"),
        ("unapproved", "delete"),
        ("unapproved", "delete-project"),
    ] {
        let home = Home::new("delete-pretend-predicts");
        let digest = if case == "unapproved" {
            unapproved.as_str()
        } else {
            STOPPING_SHA256
        };
        let project = project_with_workroom(&home, "echo stopping\n", digest);
        let p = project.to_string_lossy().into_owned();
        let worktree = home.path("workrooms/calm-river");
        let mut name = "calm-river";
        match case {
            "unlisted" => {
                let other = home.repo("src/other");
                home.write_config(&format!(
                    "{{\"{p}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{}\"}}, \"ghost\": {{\"path\": \"{}\"}}}}}}}}",
                    worktree.display(),
                    other.display()
                ));
                name = "ghost";
            }
            "locked" => home.git(&project, &["worktree", "lock", &worktree.to_string_lossy()]),
            _ => {}
        }
        let confirm = if case == "confirm" { "nope" } else { name };
        let args: Vec<&str> = if command == "delete" {
            vec![
                "delete",
                name,
                "--json",
                "--confirm",
                confirm,
                "--project",
                &p,
            ]
        } else {
            vec![
                "delete-project",
                &p,
                "--json",
                "--confirm",
                &p,
                "--with-workrooms",
            ]
        };
        let before = config_text(&home);
        let pretend = home.run(&home.dir, &[&args[..], &["--pretend"]].concat());
        pretend.assert_quiet_stderr();
        assert_ne!(pretend.code, 0, "{case} {command}: {}", pretend.stdout);
        assert_eq!(config_text(&home), before, "{case} {command}");
        assert!(worktree.join(".git").exists(), "{case} {command}");
        let real = home.run(&home.dir, &args);
        assert_eq!(
            (pretend.code, &pretend.stdout),
            (real.code, &real.stdout),
            "{case} {command}"
        );
    }
}

/// `--pretend` says what the real delete does with a workroom it only forgets, a workroom Jujutsu
/// made and a remote one whose host is destroyed, word for word, in `--json` and to a person, and
/// changes nothing; no teardown runs in either.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_pretend_says_what_the_real_delete_does_with_what_it_only_forgets() {
    let home = Home::new("delete-pretend-forget");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let p = project.to_string_lossy().into_owned();
    let plain = home.path("workrooms/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    std::fs::write(plain.join("notes"), "keep").expect("notes");
    let written = format!(
        "{{\"{p}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"gone\": {{\"host\": {{\"state\": \"destroyed\"}}, \"path\": \"/home/workroom/gone\"}}, \"plain\": {{\"path\": \"{}\"}}}}}}}}",
        plain.display()
    );
    for json in [false, true] {
        for name in ["plain", "gone"] {
            home.write_config(&written);
            let mut args = vec!["delete", name, "--confirm", name, "--project", &p];
            if json {
                args.push("--json");
            }
            let mut pretend = args.clone();
            pretend.push("--pretend");
            let said = home.run(&home.dir, &pretend);
            said.assert_code(0).assert_quiet_stderr();
            assert_eq!(config_text(&home), written, "{name} {json}");
            let done = home.run(&home.dir, &args);
            done.assert_code(0).assert_quiet_stderr();
            assert_eq!(said.stdout, done.stdout, "{name} {json}");
            assert!(
                !config_text(&home).contains(&format!("\"{name}\"")),
                "{name} {json}"
            );
        }
    }
    assert_eq!(entries(&plain), ["notes"]);
}

/// A teardown script this Mac hasn't approved is refused with the script in the envelope, for the
/// app to show and approve, and nothing is deleted; `--skip-teardown` runs none and deletes. With
/// no terminal to ask on, a person's delete is refused the same way.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_refuses_an_unapproved_teardown_unless_skipped() {
    let home = Home::new("delete-untrusted");
    let project = project_with_workroom(&home, "echo hi\n", "deadbeef");
    let before = config_text(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let run = home.run(&home.dir, &delete_args(&project_arg, &[]));
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(
        normalize_version(&run.stdout),
        "{\"cli_version\":\"dev\",\"command\":\"delete\",\"error\":{\"kind\":\"ScriptNotTrusted\",\"message\":\"script is not trusted on this Mac: scripts/workroom_teardown in the project's root is new, or changed since it was approved. Review and approve it with `workroom trust`\"},\"ok\":false,\"schema_version\":1,\"script\":{\"bytes\":\"IyEvYmluL3NoCmVjaG8gaGkK\",\"exempt\":false,\"file\":\"scripts/workroom_teardown\",\"name\":\"workroom_teardown\",\"origin\":\"root\",\"sha256\":\"299001868fb8c02fd431c336c6d058f5558c5dff5b5af5e6fe04b870a6a9cbba\",\"text\":\"#!/bin/sh\\necho hi\\n\",\"trusted\":false}}\n"
    );
    assert_eq!(config_text(&home), before);

    let run = home.run_with_stdin(
        &home.dir,
        &[
            "delete",
            "calm-river",
            "--confirm",
            "calm-river",
            "--project",
            &project_arg,
        ],
        b"y\n",
    );
    run.assert_code(3).assert_quiet_stdout();
    assert_eq!(
        run.stderr,
        "Error: script is not trusted on this Mac: scripts/workroom_teardown in the project's \
         root is new, or changed since it was approved. Review and approve it with `workroom \
         trust`\n"
    );
    assert_eq!(config_text(&home), before);
    assert!(home.path("workrooms/calm-river/.git").exists());

    let run = home.run(&home.dir, &delete_args(&project_arg, &["--skip-teardown"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        config_text(&home),
        config_without_calm_river(&project, "deadbeef")
    );
    assert!(!home.path("workrooms/calm-river").exists());
}

/// A person's delete says what it did, the teardown's output in a panel: Go's
/// `TestDeleteOutput`. `--verbose` names each step; `--pretend` runs and removes nothing.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_human_text_says_what_it_did() {
    let deleted = "Workroom 'calm-river' deleted successfully.\n\nNote: Git branch \
                   'workroom/calm-river' was not deleted.\n      Delete manually with `git branch \
                   -D workroom/calm-river` if needed.\n";
    let rule = "─".repeat(59);
    let panel = format!("╭─ Teardown {}\n│ stopping\n╰{rule}\n\n", "─".repeat(48));
    let running = "        repo  Detected Git worktree\n    teardown  Running \
                   /Users/dev/src/app/scripts/workroom_teardown from \
                   \"/Users/dev/workrooms/calm-river\"\n";
    for (extra, stdout, removed) in [
        (&[][..], format!("{panel}{deleted}"), true),
        (
            &["--verbose"][..],
            format!("{running}{panel}{deleted}"),
            true,
        ),
        (
            &["--verbose", "--pretend"][..],
            format!("{running}{deleted}"),
            false,
        ),
        (
            &["--verbose", "--skip-teardown"][..],
            format!(
                "        repo  Detected Git worktree\n    teardown  Skipping \
                 /Users/dev/src/app/scripts/workroom_teardown, as asked\n{deleted}"
            ),
            true,
        ),
    ] {
        let home = Home::new("delete-human");
        let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
        let mut args = vec!["delete", "calm-river", "--confirm", "calm-river"];
        args.extend_from_slice(extra);
        let run = home.run(&project, &args);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(home.normalize(&run.stdout), stdout, "{extra:?}");
        assert_eq!(
            home.path("workrooms/calm-river").exists(),
            !removed,
            "{extra:?}"
        );
    }

    // A failed teardown's panel says so, and the error follows on stderr.
    let home = Home::new("delete-human");
    let project = project_with_workroom(
        &home,
        "echo boom\nexit 1\n",
        "3cb372b4ece6a674ecb6976e58264d3f2e43a912006cdb413b691d4510a62591",
    );
    let before = config_text(&home);
    let run = home.run(
        &project,
        &["delete", "calm-river", "--confirm", "calm-river"],
    );
    run.assert_code(5);
    assert_eq!(
        run.stdout,
        format!(
            "╭─ Teardown {}\n│ boom\n╰─ Teardown failed {}\n",
            "─".repeat(48),
            "─".repeat(41)
        )
    );
    assert_eq!(
        home.normalize(&run.stderr),
        "Error: teardown script failed: /Users/dev/src/app/scripts/workroom_teardown returned a \
         non-zero exit code\n"
    );
    assert_eq!(config_text(&home), before);

    // A workroom that isn't a git checkout is only forgotten; one whose host is gone too.
    let home = Home::new("delete-human");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let plain = home.path("workrooms/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    home.write_config(&format!(
        "{{\"{}\": {{\"trusted_scripts\": {{\"workroom_teardown\": \"{STOPPING_SHA256}\"}}, \"vcs\": \"git\", \"workrooms\": {{\"calm-river\": {{\"path\": \"{}\"}}, \"gone\": {{\"host\": {{\"state\": \"destroyed\"}}, \"path\": \"/home/workroom/gone\"}}, \"plain\": {{\"path\": \"{}\"}}}}}}}}",
        project.display(),
        home.path("workrooms/calm-river").display(),
        plain.display()
    ));
    for (name, stdout) in [
        (
            "plain",
            "Workroom 'plain' removed from Workroom. It is not a git worktree, so no git or \
             teardown ran.\nNote: its folder was left at ~/workrooms/plain. Delete it manually \
             if needed.\n",
        ),
        ("gone", "Workroom 'gone' deleted successfully.\n"),
    ] {
        let run = home.run(&project, &["delete", name, "--confirm", name]);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(run.stdout, stdout, "{name}");
    }
    assert!(plain.exists());

    let run = home.run(&project, &["delete", "nope", "--confirm", "nope"]);
    run.assert_code(3).assert_quiet_stdout();
    assert_eq!(
        run.stderr,
        "Error: git worktree does not exist: Git worktree 'nope' does not exist\n"
    );
}

/// Without `--confirm` a person is asked, so with no terminal to ask on the delete fails, and
/// without a name too (the picker); nothing is deleted.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn delete_without_a_terminal_to_ask_on_deletes_nothing() {
    let home = Home::new("delete-no-terminal");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let before = config_text(&home);
    for args in [&["delete", "calm-river"][..], &["delete"]] {
        let run = run_without_a_terminal(&home, &project, args, &[]);
        run.assert_code(1).assert_quiet_stdout();
        assert!(
            run.stderr.starts_with("Error: "),
            "{args:?}: {:?}",
            run.stderr
        );
        assert_eq!(config_text(&home), before, "{args:?}");
        assert!(home.path("workrooms/calm-river/.git").exists(), "{args:?}");
    }
}

// --- claim-provisioned ---

/// What another build's config holds: the `dev` build made the project host of `/p/a` (in the
/// shape before a project had several bases), one of its workrooms, two of `/p/b`'s bases and the
/// workroom `/p/c` already has one of under that name.
const CLAIM_SHARED: &str = r#"{"workrooms_dir": "/w", "channel": "pre",
 "/p/a": {"vcs": "git", "host": {"provisioner": "dev", "id": "B1", "driver": "boxd"},
   "workrooms": {"r1": {"path": "/home/r1", "host": {"provisioner": "dev", "n": 1.50}},
                 "r2": {"path": "/home/r2", "host": {"provisioner": "rel"}},
                 "loc": {"path": "/x/loc"}}},
 "/p/b": {"vcs": "git", "host": {"bases": [{"provisioner": "dev", "id": "B2"}, {"provisioner": "rel", "id": "B3"}, {"provisioner": "dev", "x": 1}]},
   "workrooms": {}},
 "/p/c": {"vcs": "git", "workrooms": {"same": {"path": "/home/same", "host": {"provisioner": "dev"}}}}
}"#;

/// This build's config before the claim.
const CLAIM_MINE: &str = r#"{"/p/c": {"vcs": "git", "workrooms": {"same": {"path": "/mine/same"}}}, "/p/a": {"host": {"provisioner": "dev", "id": "B9"}}}"#;

/// The shared config after `dev`'s entries left it.
const CLAIM_SHARED_AFTER: &str = r#"{
  "/p/a": {
    "vcs": "git",
    "workrooms": {
      "loc": {
        "path": "/x/loc"
      },
      "r2": {
        "host": {
          "provisioner": "rel"
        },
        "path": "/home/r2"
      }
    }
  },
  "/p/b": {
    "host": {
      "bases": [
        {
          "id": "B3",
          "provisioner": "rel"
        }
      ]
    },
    "vcs": "git",
    "workrooms": {}
  },
  "/p/c": {
    "vcs": "git",
    "workrooms": {}
  },
  "channel": "pre",
  "workrooms_dir": "/w"
}"#;

/// This build's config after the claim: its own entries kept where names meet, the legacy host
/// turned into a list of bases now it holds two, and the workrooms folder shared.
const CLAIM_MINE_AFTER: &str = r#"{
  "/p/a": {
    "host": {
      "bases": [
        {
          "id": "B9",
          "provisioner": "dev"
        },
        {
          "driver": "boxd",
          "id": "B1",
          "provisioner": "dev"
        }
      ]
    },
    "workrooms": {
      "r1": {
        "host": {
          "n": 1.50,
          "provisioner": "dev"
        },
        "path": "/home/r1"
      }
    }
  },
  "/p/b": {
    "host": {
      "bases": [
        {
          "id": "B2",
          "provisioner": "dev"
        },
        {
          "provisioner": "dev",
          "x": 1
        }
      ]
    },
    "vcs": "git",
    "workrooms": {}
  },
  "/p/c": {
    "vcs": "git",
    "workrooms": {
      "same": {
        "path": "/mine/same"
      }
    }
  },
  "workrooms_dir": "/w"
}"#;

/// Moves what the `dev` build made out of the shared config into this one, counting each entry
/// that left, even one this config already had by that name. A second run finds nothing and
/// rewrites neither file; nor does a run with no provisioner or one naming this config itself.
/// `--pretend` changes neither, saying what it would move (Go's moved them anyway). Without
/// `--json` a success prints nothing.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn claim_provisioned_moves_a_builds_entries_between_configs() {
    let home = Home::new("claim-moves");
    let shared = home.path("shared.json");
    std::fs::write(&shared, CLAIM_SHARED).expect("shared");
    home.write_config(CLAIM_MINE);
    let shared_arg = shared.to_string_lossy().into_owned();
    let run = home.run(
        &home.dir,
        &[
            "claim-provisioned",
            "--from",
            &shared_arg,
            "--provisioner",
            "dev",
            "--json",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalize_version(&run.stdout),
        "{\"cli_version\":\"dev\",\"command\":\"claim-provisioned\",\"moved\":5,\"ok\":true,\"schema_version\":1}\n"
    );
    assert_eq!(
        std::fs::read_to_string(&shared).expect("shared"),
        CLAIM_SHARED_AFTER
    );
    assert_eq!(config_text(&home), CLAIM_MINE_AFTER);

    // Nothing left to claim: neither file is rewritten.
    let marked = "{\"marked\": true,\n \"/p/a\": {\"workrooms\": {}}}";
    std::fs::write(
        &shared,
        CLAIM_SHARED_AFTER.replacen('{', "{\"marked\": true,", 1),
    )
    .expect("mark");
    home.write_config(marked);
    let config_dir = home.path(".config/workroom");
    let before = entries(&config_dir);
    for args in [
        &[
            "claim-provisioned",
            "--from",
            &shared_arg,
            "--provisioner",
            "dev",
            "--json",
        ][..],
        &[
            "claim-provisioned",
            "--from",
            &shared_arg,
            "--provisioner",
            "",
            "--json",
        ],
        &[
            "claim-provisioned",
            "--from",
            "",
            "--provisioner",
            "rel",
            "--json",
        ],
        &[
            "claim-provisioned",
            "--from",
            &home.config_path().to_string_lossy(),
            "--provisioner",
            "rel",
            "--json",
        ],
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(run.envelope()["moved"], 0, "{args:?}");
        assert_eq!(config_text(&home), marked, "{args:?}");
        assert!(
            std::fs::read_to_string(&shared)
                .expect("shared")
                .starts_with("{\"marked\": true,"),
            "{args:?}"
        );
    }
    assert_eq!(entries(&config_dir), before);

    // `--pretend` moves nothing (#798): it counts what a real run would move, and leaves both files,
    // and their folders, as they were, with no lock file made beside either.
    let shared_dir = shared.parent().expect("folder").to_path_buf();
    let (shared_before, shared_files) = (
        std::fs::read_to_string(&shared).expect("shared"),
        entries(&shared_dir),
    );
    let (mine_before, mine_files) = (config_text(&home), entries(&config_dir));
    let claim = [
        "claim-provisioned",
        "--from",
        &shared_arg,
        "--provisioner",
        "rel",
        "--json",
    ];
    let pretend = home.run(&home.dir, &[&claim[..], &["--pretend"]].concat());
    pretend.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        std::fs::read_to_string(&shared).expect("shared"),
        shared_before
    );
    assert_eq!(entries(&shared_dir), shared_files);
    assert_eq!(config_text(&home), mine_before);
    assert_eq!(entries(&config_dir), mine_files);
    let run = home.run(&home.dir, &claim);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(pretend.stdout, run.stdout);
    assert_ne!(run.envelope()["moved"], 0);
    let shared_now = std::fs::read_to_string(&shared).expect("shared");
    assert!(
        !shared_now.contains("\"rel\""),
        "kept rel's entries: {shared_now}"
    );
    assert!(
        config_text(&home).contains("\"B3\""),
        "{}",
        config_text(&home)
    );
}

/// A shared config that doesn't exist holds nothing to claim, and no file is made for it.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn claim_provisioned_from_a_missing_config_moves_nothing() {
    let home = Home::new("claim-missing");
    let missing = home.path("missing.json");
    let run = home.run(
        &home.dir,
        &[
            "claim-provisioned",
            "--from",
            &missing.to_string_lossy(),
            "--provisioner",
            "dev",
            "--json",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["moved"], 0);
    assert!(!missing.exists());
    assert!(!home.config_path().exists());
}

/// Both flags are required and it takes no argument: usage errors, so the envelope names no
/// command.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn claim_provisioned_refuses_missing_flags_and_arguments() {
    let home = Home::new("claim-usage");
    for (args, message) in [
        (
            &["claim-provisioned", "--json"][..],
            "required flag(s) \"from\", \"provisioner\" not set",
        ),
        (
            &["claim-provisioned", "--from", "x", "--json"],
            "required flag(s) \"provisioner\" not set",
        ),
        (
            &[
                "claim-provisioned",
                "--from",
                "x",
                "--provisioner",
                "p",
                "extra",
                "--json",
            ],
            "unknown command \"extra\" for \"workroom claim-provisioned\"",
        ),
    ] {
        let run = home.run(&home.dir, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert!(envelope.get("command").is_none(), "{args:?}: {envelope}");
    }
}

/// A config it can't read, either one, or this one it can't write, fails the claim with the shared
/// config left as it was.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn claim_provisioned_reports_a_config_it_cant_read_or_write() {
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new("claim-config-errors");
    let shared = home.path("shared.json");
    let shared_arg = shared.to_string_lossy().into_owned();
    let claim = [
        "claim-provisioned",
        "--from",
        &shared_arg,
        "--provisioner",
        "dev",
        "--json",
    ];

    std::fs::write(&shared, "{bad").expect("shared");
    let run = home.run(&home.dir, &claim);
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!(
            "failed to read config {shared_arg}: invalid character 'b' looking for beginning of \
             object key string"
        )
    );

    std::fs::write(&shared, CLAIM_SHARED).expect("shared");
    home.write_config("{bad");
    let run = home.run(&home.dir, &claim);
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    assert_eq!(
        std::fs::read_to_string(&shared).expect("shared"),
        CLAIM_SHARED
    );

    if skip_as_root("claim_provisioned_reports_a_config_it_cant_read_or_write") {
        return;
    }
    home.write_config(CLAIM_MINE);
    let config_dir = home.path(".config/workroom");
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    let run = home.run(&home.dir, &claim);
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigWriteFailed");
    assert_eq!(
        std::fs::read_to_string(&shared).expect("shared"),
        CLAIM_SHARED
    );
    assert_eq!(config_text(&home), CLAIM_MINE);
}

// --- trust ---

/// SHA-256 of `#!/bin/sh\necho hi\n`, worked out apart from either binary (`shasum -a 256`).
const SHA_HI: &str = "299001868fb8c02fd431c336c6d058f5558c5dff5b5af5e6fe04b870a6a9cbba";
/// SHA-256 of `#!/bin/sh\necho hi!\n`: one byte more.
const SHA_HI_CHANGED: &str = "63e0ae522a90c0ab0e0422488d34aa93b349ca9264b27c6946db11b5bcc04802";
/// SHA-256 of `#!/bin/sh\necho host\n`.
const SHA_HOST: &str = "2a7fd7977f37f35ee10b2a63dce8e2eff7818d902791e589a196c2c090028d3f";

/// Writes `scripts/<name>` in `repo` with `text`, approving nothing.
fn write_script(repo: &Path, name: &str, text: &str) {
    write_file(repo, &format!("scripts/{name}"), text, 0o755);
}

/// Writes `scripts/<name>` in `repo` with `text` and commits it, so the base commit ships it.
fn commit_script(home: &Home, repo: &Path, name: &str, text: &str) {
    write_script(repo, name, text);
    home.git(repo, &["add", &format!("scripts/{name}")]);
    commit(home, repo, &format!("add {name}"));
}

/// Commits what is staged in `repo`.
fn commit(home: &Home, repo: &Path, message: &str) {
    home.git(
        repo,
        &["-c", "commit.gpgsign=false", "commit", "-q", "-m", message],
    );
}

/// `text` with the commit `trust status --base` reports written as Go's goldens write it.
fn normalize_start(text: &str) -> String {
    let key = "\"start\":\"";
    let Some(at) = text.find(key) else {
        return text.to_string();
    };
    let from = at + key.len();
    let hex = text[from..].find('"').filter(|&len| {
        len >= 40
            && text[from..from + len]
                .bytes()
                .all(|b| b.is_ascii_hexdigit())
    });
    match hex {
        Some(len) => format!("{}<commit>{}", &text[..from], &text[from + len..]),
        None => text.to_string(),
    }
}

/// Go's `aheadProject`: `src/<name>`, whose origin (`<name>.git`) has `main` and whose local `main`
/// is one commit ahead of it, adding local.txt.
fn ahead_project(home: &Home, name: &str) -> PathBuf {
    let origin = format!("{name}.git");
    home.git(&home.dir, &["init", "-q", "--bare", "-b", "main", &origin]);
    let project = home.repo(&format!("src/{name}"));
    write_file(&project, "base.txt", "base\n", 0o644);
    home.git(&project, &["add", "base.txt"]);
    commit(home, &project, "base");
    let origin = home.path(&origin);
    home.git(
        &project,
        &["remote", "add", "origin", &origin.to_string_lossy()],
    );
    home.git(&project, &["push", "-q", "-u", "origin", "main"]);
    home.git(&project, &["remote", "set-head", "origin", "main"]);
    write_file(&project, "local.txt", "unpushed\n", 0o644);
    home.git(&project, &["add", "local.txt"]);
    commit(home, &project, "local");
    project
}

/// `trust status` judges the start a create would take, fetching first, and reports the local
/// work it leaves out: the project's base on the remote it names (`upstream/main`), or the global
/// base, which gives way to origin's default branch where the project lacks it (a start that
/// warns, so no local work is reported). A project's own base that the remote can't be fetched to
/// look for can't be told.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_follows_the_start_a_create_would_take() {
    let home = Home::new("trust-start");
    let project = ahead_project(&home, "app");
    let key = project.display().to_string();
    let status = || {
        let run = home.run(&project, &["trust", "status", "--json"]);
        run.assert_code(0).assert_quiet_stderr();
        run.envelope()
    };
    let upstream = home.path("app.git");
    home.git(
        &project,
        &["remote", "add", "upstream", &upstream.to_string_lossy()],
    );
    home.write_config(&format!(
        "{{\"{key}\": {{\"base_branch\": \"upstream/main\", \"vcs\": \"git\"}}}}"
    ));
    let envelope = status();
    assert_eq!(envelope["local_work"]["remote"], "upstream", "{envelope}");
    assert_eq!(envelope["local_work"]["ahead"], 1, "{envelope}");
    assert_eq!(envelope.get("start"), None, "only --base reports a start");

    home.write_config(&format!(
        "{{\"base_branch\": \"nowhere\", \"{key}\": {{\"vcs\": \"git\"}}}}"
    ));
    let envelope = status();
    assert_eq!(envelope.get("local_work"), None, "{envelope}");
    assert_eq!(envelope["trusted"], true);

    home.git(
        &project,
        &[
            "remote",
            "set-url",
            "origin",
            &home.path("gone.git").to_string_lossy(),
        ],
    );
    home.write_config(&format!(
        "{{\"{key}\": {{\"base_branch\": \"nowhere\", \"vcs\": \"git\"}}}}"
    ));
    let run = home.run(&project, &["trust", "status", "--json"]);
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "BaseBranchNotFound");
    assert_eq!(
        run.envelope()["error"]["message"],
        "the base branch exists neither on its remote nor locally: 'nowhere' (could not fetch \
         origin to look there)"
    );
    // Without a base, a failed fetch only warns: the last-fetched origin/main still starts it.
    home.write_config(&format!("{{\"{key}\": {{\"vcs\": \"git\"}}}}"));
    let envelope = status();
    assert_eq!(envelope.get("local_work"), None, "{envelope}");
}

/// A project as `trust status` runs: the Go contract tests' own setups, so their goldens hold
/// here. An unapproved setup script in the root (`trust-status.json`), and a project whose local
/// `main` is one commit ahead of origin's, judged at origin's default branch as a remote create
/// does (`trust-status-local-work.json`).
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_json_matches_the_goldens() {
    let home = Home::new("trust-golden");
    let project = home.repo("src/app");
    write_script(&project, "workroom_setup", "#!/bin/sh\necho installing\n");
    let run = home.run(
        &home.dir,
        &[
            "trust",
            "status",
            "--json",
            "--project",
            &project.to_string_lossy(),
        ],
    );
    run.assert_code(1).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "trust-status.json",
        &normalized_stdout(&home, &run),
    );

    let ahead = ahead_project(&home, "ahead");
    let run = home.run(
        &home.dir,
        &[
            "trust",
            "status",
            "--json",
            "--project",
            &ahead.to_string_lossy(),
            "--base",
            "",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    check_golden(
        Owner::AppContract,
        "trust-status-local-work.json",
        &normalize_start(&normalized_stdout(&home, &run)),
    );
}

/// `trust` approves the scripts a create would run next by their exact bytes, registering the
/// project, and `trust status` then exits 0. One changed byte needs approving again. `untrust`
/// forgets every approval and leaves the project registered. With no terminal on stdin, `trust`
/// approves without asking, as Go's does: no one is there to ask, and the caller ran it to approve.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_approves_until_the_script_changes_and_untrust_forgets() {
    let home = Home::new("trust-approve");
    let repo = home.repo("repo");
    commit_script(&home, &repo, "workroom_setup", "#!/bin/sh\necho hi\n");
    let project = repo.to_string_lossy();
    let at = |args: &[&str]| -> Vec<String> {
        args.iter()
            .map(ToString::to_string)
            .chain(["--project".to_string(), project.to_string()])
            .collect()
    };

    let run = home.run(&home.dir, &at(&["trust", "status"]));
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup from the base commit: not approved\nNo scripts/workroom_teardown.\n"
    );
    assert!(!home.config_path().exists(), "trust status wrote config");

    let run = home.run(&home.dir, &at(&["trust"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "Approved scripts/workroom_setup from the base commit.\nNo scripts/workroom_teardown.\n"
    );
    assert_eq!(
        normalized_config(&home),
        format!(
            "{{\n  \"/Users/dev/repo\": {{\n    \"trusted_scripts\": {{\n      \"workroom_setup\": \"{SHA_HI}\"\n    }},\n    \"vcs\": \"git\",\n    \"workrooms\": {{}}\n  }}\n}}"
        )
    );
    let run = home.run(&home.dir, &at(&["trust", "status"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup from the base commit: approved\nNo scripts/workroom_teardown.\n"
    );
    let run = home.run(&home.dir, &at(&["trust", "status", "--json"]));
    run.assert_code(0).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(envelope["trusted"], true);
    assert_eq!(envelope["scripts"][0]["sha256"], SHA_HI);
    assert_eq!(envelope["scripts"][0]["trusted"], true);
    let run = home.run(&home.dir, &at(&["trust"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup is already approved.\nNo scripts/workroom_teardown.\n"
    );

    commit_script(&home, &repo, "workroom_setup", "#!/bin/sh\necho hi!\n");
    let run = home.run(&home.dir, &at(&["trust", "status", "--json"]));
    run.assert_code(1).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(envelope["trusted"], false);
    assert_eq!(envelope["scripts"][0]["sha256"], SHA_HI_CHANGED);
    assert_eq!(envelope["scripts"][0]["trusted"], false);
    let run = home.run(&home.dir, &at(&["trust", "--json"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        format!(
            "{{\"cli_version\":\"dev\",\"command\":\"trust\",\"ok\":true,\"schema_version\":1,\"scripts\":[{{\"bytes\":\"IyEvYmluL3NoCmVjaG8gaGkhCg==\",\"exempt\":false,\"file\":\"scripts/workroom_setup\",\"name\":\"workroom_setup\",\"origin\":\"base\",\"sha256\":\"{SHA_HI_CHANGED}\",\"text\":\"#!/bin/sh\\necho hi!\\n\",\"trusted\":true}}]}}\n"
        )
    );
    assert!(
        normalized_config(&home).contains(&format!("\"workroom_setup\": \"{SHA_HI_CHANGED}\"")),
        "{}",
        normalized_config(&home)
    );

    let run = home.run(&home.dir, &at(&["untrust"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "Forgot the approval of this project's scripts.\n"
    );
    assert_eq!(
        normalized_config(&home),
        "{\n  \"/Users/dev/repo\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {}\n  }\n}"
    );
    let run = home.run(&home.dir, &at(&["untrust", "--json"]));
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"cli_version\":\"dev\",\"command\":\"untrust\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1}\n"
    );
    home.run(&home.dir, &at(&["trust", "status"]))
        .assert_code(1);
}

/// `trust status` exits 0 when every script there is approved or ignored by git (or there is
/// none), 1 when one is not, and 2 when it can't tell, with the error in an envelope that names
/// `trust status`. `trust` itself fails with the error's own exit code. Extra arguments are usage
/// errors, before either runs.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_exits_0_1_or_2() {
    let home = Home::new("trust-exits");
    let repo = home.repo("repo");
    let project = repo.to_string_lossy();
    let status = |extra: &[&str]| {
        home.run(
            &home.dir,
            &[
                &["trust", "status", "--json", "--project", &project][..],
                extra,
            ]
            .concat(),
        )
    };
    let run = status(&[]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"cli_version\":\"dev\",\"command\":\"trust status\",\"ok\":true,\"schema_version\":1,\"scripts\":[],\"trusted\":true}\n"
    );
    let run = home.run(&repo, &["trust", "status"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "No scripts/workroom_setup.\nNo scripts/workroom_teardown.\n"
    );

    // A root copy git ignores needs no approval; one it doesn't ignore does.
    write_script(&repo, "workroom_setup", "#!/bin/sh\necho local\n");
    write_script(&repo, "workroom_teardown", "#!/bin/sh\necho stop\n");
    status(&[]).assert_code(1);
    write_file(&repo, ".gitignore", "scripts/\n", 0o644);
    let run = status(&[]);
    run.assert_code(0).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(envelope["trusted"], true);
    for (index, name) in ["workroom_setup", "workroom_teardown"].iter().enumerate() {
        let script = &envelope["scripts"][index];
        assert_eq!(script["name"], *name);
        assert_eq!(script["origin"], "root");
        assert_eq!(script["exempt"], true);
        assert_eq!(script["trusted"], true);
    }
    let run = home.run(&repo, &["trust", "status"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup in the project's root: ignored by git, needs no approval\n\
         scripts/workroom_teardown in the project's root: ignored by git, needs no approval\n"
    );
    let run = home.run(&repo, &["trust"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup is ignored by git, so it needs no approval.\n\
         scripts/workroom_teardown is ignored by git, so it needs no approval.\n"
    );
    assert!(
        !home.config_path().exists(),
        "trust recorded an exempt script"
    );

    // Exit 2: it can't tell.
    let plain = home.path("plain");
    std::fs::create_dir(&plain).expect("create plain");
    home.write_config(&format!(
        "{{\"{project}\": {{\"base_branch\": \"nowhere\", \"vcs\": \"git\"}}}}"
    ));
    for (extra, kind, message) in [
        (
            &[][..],
            "BaseBranchNotFound",
            "the base branch exists neither on its remote nor locally: 'nowhere'".to_string(),
        ),
        (
            &["--base", "nowhere"],
            "BaseBranchNotFound",
            "the base branch exists neither on its remote nor locally: 'nowhere'".to_string(),
        ),
        (
            &["--project", &plain.to_string_lossy()],
            "UnsupportedVCS",
            "no supported VCS detected in this directory. Workroom requires Git to manage workrooms"
                .to_string(),
        ),
        (
            &["--stdin", "bogus"],
            "InternalError",
            "--stdin takes workroom_setup, workroom_teardown or devcontainer, not \"bogus\""
                .to_string(),
        ),
        (
            &["--devcontainer"],
            "InternalError",
            "--devcontainer judges a container create's file, so it needs --base".to_string(),
        ),
    ] {
        let run = status(extra);
        run.assert_code(2).assert_quiet_stderr();
        assert_eq!(run.error_kind(), kind, "{extra:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["command"], "trust status", "{extra:?}");
        assert_eq!(envelope["error"]["message"], message.as_str(), "{extra:?}");
    }
    let run = home.run(&repo, &["trust", "status"]);
    run.assert_code(2).assert_quiet_stdout();
    assert_eq!(
        run.stderr,
        "Error: the base branch exists neither on its remote nor locally: 'nowhere'\n"
    );
    // `trust` fails as any command does: with the kind's own code.
    let run = home.run(&repo, &["trust", "--json"]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "BaseBranchNotFound");
    assert_eq!(run.envelope()["command"], "trust");
    home.write_config("{");
    let run = status(&[]);
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    home.run(&repo, &["trust", "--json"]).assert_code(6);
    home.run(&repo, &["untrust", "--json"]).assert_code(6);

    for (args, message) in [
        (
            &["trust", "status", "x", "--json"][..],
            "unknown command \"x\" for \"workroom trust status\"",
        ),
        (
            &["trust", "x", "--json"],
            "unknown command \"x\" for \"workroom trust\"",
        ),
        (
            &["untrust", "x", "--json"],
            "unknown command \"x\" for \"workroom untrust\"",
        ),
    ] {
        let run = home.run(&repo, args);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InternalError", "{args:?}");
        let envelope = run.envelope();
        assert_eq!(envelope["error"]["message"], message, "{args:?}");
        assert_eq!(envelope.get("command"), None, "{args:?}");
    }
}

/// With `--stdin NAME`, the app's copy of a script (a remote host's) is judged and approved by the
/// bytes given, reading no file and needing no repository. `trust --stdin` records the approval
/// only for a project already registered: one gone meanwhile is refused, not registered again.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_stdin_judges_and_records_the_bytes_given() {
    let home = Home::new("trust-stdin");
    let dir = home.path("app");
    std::fs::create_dir(&dir).expect("create app");
    let project = dir.to_string_lossy();
    let body = b"#!/bin/sh\necho host\n";
    let run = home.run_with_stdin(
        &home.dir,
        &[
            "trust",
            "status",
            "--json",
            "--project",
            &project,
            "--stdin",
            "workroom_teardown",
        ],
        body,
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        format!(
            "{{\"cli_version\":\"dev\",\"command\":\"trust status\",\"ok\":true,\"schema_version\":1,\"scripts\":[{{\"bytes\":\"IyEvYmluL3NoCmVjaG8gaG9zdAo=\",\"exempt\":false,\"file\":\"scripts/workroom_teardown\",\"name\":\"workroom_teardown\",\"origin\":\"stdin\",\"sha256\":\"{SHA_HOST}\",\"text\":\"#!/bin/sh\\necho host\\n\",\"trusted\":false}}],\"trusted\":false}}\n"
        )
    );
    // Bytes that aren't UTF-8 are shown with U+FFFD for each bad byte and kept exact in `bytes`.
    let run = home.run_with_stdin(
        &home.dir,
        &[
            "trust",
            "status",
            "--json",
            "--project",
            &project,
            "--stdin",
            "devcontainer",
        ],
        b"{\xff}\n",
    );
    run.assert_code(1).assert_quiet_stderr();
    let envelope = run.envelope();
    assert_eq!(
        envelope["scripts"][0]["file"],
        ".devcontainer/devcontainer.json"
    );
    assert_eq!(envelope["scripts"][0]["text"], "{\u{fffd}}\n");
    assert_eq!(envelope["scripts"][0]["bytes"], "e/99Cg==");

    let run = home.run_with_stdin(
        &home.dir,
        &[
            "trust",
            "--json",
            "--project",
            &project,
            "--stdin",
            "workroom_teardown",
        ],
        body,
    );
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ProjectNotFound");
    assert!(
        !home.config_path().exists(),
        "an unregistered project was registered"
    );

    home.write_config(&format!("{{\"{project}\": {{\"vcs\": \"git\"}}}}"));
    let run = home.run_with_stdin(
        &home.dir,
        &[
            "trust",
            "--project",
            &project,
            "--stdin",
            "workroom_teardown",
        ],
        body,
    );
    run.assert_code(0).assert_quiet_stderr();
    // No line for the script it wasn't given.
    assert_eq!(run.stdout, "Approved scripts/workroom_teardown as given.\n");
    assert_eq!(
        normalized_config(&home),
        format!(
            "{{\n  \"/Users/dev/app\": {{\n    \"trusted_scripts\": {{\n      \"workroom_teardown\": \"{SHA_HOST}\"\n    }},\n    \"vcs\": \"git\"\n  }}\n}}"
        )
    );
    let run = home.run_with_stdin(
        &home.dir,
        &[
            "trust",
            "status",
            "--project",
            &project,
            "--stdin",
            "workroom_teardown",
        ],
        body,
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.stdout, "scripts/workroom_teardown as given: approved\n");
}

/// `--pretend` fetches nothing (#798): `trust` and `trust status` judge the start a create would
/// take from what was last fetched, so the remote-tracking refs stay as they were. Without it they
/// fetch, as a create does: origin's moved branch is brought in and the one gone from it pruned.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_pretend_fetches_nothing() {
    let home = Home::new("trust-pretend-fetch");
    let project = origin_project(&home);
    let old = git_output(&home, &project, &["rev-parse", "HEAD"]);
    let old = old.trim();
    write_file(&project, "moved.txt", "moved\n", 0o644);
    home.git(&project, &["add", "moved.txt"]);
    commit(&home, &project, "moved");
    home.git(&project, &["push", "-q", "origin", "main"]);
    // origin's main has moved on since the last fetch, and a branch gone from origin is still
    // tracked: a fetch would move the one and prune the other.
    home.git(&project, &["update-ref", "refs/remotes/origin/main", old]);
    home.git(&project, &["update-ref", "refs/remotes/origin/gone", old]);
    let refs = || git_output(&home, &project, &["for-each-ref", "refs/remotes"]);
    let before = refs();
    let p = project.to_string_lossy().into_owned();
    let warning = "--pretend fetches nothing, so origin wasn't fetched. The workroom starts from \
                   origin/main, which may be out of date.";
    for args in [
        &["trust", "--pretend", "--json", "--project", &p][..],
        &["trust", "status", "-p", "--json", "--project", &p],
    ] {
        let run = home.run(&home.dir, args);
        run.assert_quiet_stderr();
        assert_eq!(run.envelope()["warning"], warning, "{args:?}");
        assert_eq!(refs(), before, "{args:?} fetched");
    }
    let human = home.run(&home.dir, &["trust", "status", "-p", "--project", &p]);
    assert_eq!(human.stderr, format!("{warning}\n"));
    assert_eq!(refs(), before);
    // A base only origin has, which only a fetch would find: the dry run is refused, saying why.
    let base = [
        "trust",
        "status",
        "--json",
        "--project",
        &p,
        "--base",
        "late",
    ];
    home.git(&project, &["push", "-q", "origin", "HEAD:refs/heads/late"]);
    home.git(&project, &["update-ref", "-d", "refs/remotes/origin/late"]);
    let before = refs();
    let run = home.run(&home.dir, &[&base[..], &["--pretend"]].concat());
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "BaseBranchNotFound");
    assert_eq!(
        run.envelope()["error"]["message"],
        "the base branch exists neither on its remote nor locally: 'late' (--pretend fetches \
         nothing, so origin wasn't fetched to look there)"
    );
    assert_eq!(refs(), before);

    let run = home.run(&home.dir, &base);
    run.assert_quiet_stderr();
    assert!(run.envelope().get("warning").is_none(), "{}", run.stdout);
    assert_ne!(refs(), before, "the fixture shows no fetch");
    assert!(!refs().contains("refs/remotes/origin/gone"), "{}", refs());
}

/// Approvals are the project's: run in one of its workrooms (where every app terminal opens),
/// `trust` approves for the project and never registers the workroom. `--pretend` changes no
/// approval, either way. `untrust` needs the project registered. `--verbose` says which VCS it
/// found.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_in_a_workroom_is_the_projects_and_pretend_changes_nothing() {
    let home = Home::new("trust-workroom");
    let repo = home.repo("repo");
    commit_script(&home, &repo, "workroom_setup", "#!/bin/sh\necho hi\n");
    let workroom = home.path("workrooms/w");
    home.git(
        &repo,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "workroom/w",
            &workroom.to_string_lossy(),
        ],
    );
    home.write_config(&format!(
        "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{\"w\": {{\"path\": \"{}\"}}}}}}}}",
        repo.display(),
        workroom.display()
    ));
    let before = std::fs::read_to_string(home.config_path()).expect("read");
    let run = home.run(&workroom, &["trust", "--pretend", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"][0]["trusted"], true);
    assert_eq!(
        std::fs::read_to_string(home.config_path()).expect("read"),
        before,
        "--pretend recorded an approval"
    );
    home.run(&workroom, &["trust", "status"]).assert_code(1);

    let run = home.run(&workroom, &["trust"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_config(&home),
        format!(
            "{{\n  \"/Users/dev/repo\": {{\n    \"trusted_scripts\": {{\n      \"workroom_setup\": \"{SHA_HI}\"\n    }},\n    \"vcs\": \"git\",\n    \"workrooms\": {{\n      \"w\": {{\n        \"path\": \"/Users/dev/workrooms/w\"\n      }}\n    }}\n  }}\n}}"
        )
    );
    home.run(&repo, &["trust", "status"]).assert_code(0);
    let approved = normalized_config(&home);
    let run = home.run(&workroom, &["untrust", "-p", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        normalized_stdout(&home, &run),
        "{\"cli_version\":\"dev\",\"command\":\"untrust\",\"ok\":true,\"project\":\"/Users/dev/repo\",\"schema_version\":1}\n"
    );
    assert_eq!(
        normalized_config(&home),
        approved,
        "untrust --pretend forgot"
    );

    let run = home.run(&repo, &["-v", "trust", "status"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "        repo  Detected Git worktree\nscripts/workroom_setup from the base commit: approved\nNo scripts/workroom_teardown.\n"
    );

    let other = home.repo("other");
    let run = home.run(&other, &["untrust", "--json"]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ProjectNotFound");
    assert_eq!(
        home.normalize(
            run.envelope()["error"]["message"]
                .as_str()
                .expect("message")
        ),
        "project is not registered: /Users/dev/other"
    );
    assert_eq!(normalized_config(&home), approved);
}

/// `--base BRANCH` judges the setup script at the branch a remote create checks out, not the
/// project's own base, and `--devcontainer` the devcontainer.json there too. A committed setup
/// script that is a link is judged by what it points to in the commit; one pointing outside the
/// repository can't be judged from the commit, so it is left to the check before it runs.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_base_judges_that_branch_and_its_devcontainer() {
    let home = Home::new("trust-base");
    let repo = home.repo("repo");
    let project = repo.to_string_lossy();
    home.git(&repo, &["checkout", "-q", "-b", "remote-start"]);
    write_file(&repo, "real", "#!/bin/sh\necho hi\n", 0o755);
    std::fs::create_dir(repo.join("scripts")).expect("create scripts");
    std::os::unix::fs::symlink("../real", repo.join("scripts/workroom_setup")).expect("link");
    write_file(&repo, ".devcontainer/devcontainer.json", "{}\n", 0o644);
    home.git(&repo, &["add", "."]);
    commit(&home, &repo, "remote start");
    home.git(&repo, &["checkout", "-q", "main"]);

    let status = |extra: &[&str]| {
        home.run(
            &home.dir,
            &[
                &["trust", "status", "--json", "--project", &project][..],
                extra,
            ]
            .concat(),
        )
    };
    let run = status(&[]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"], serde_json::json!([]));

    let run = status(&["--base", "remote-start", "--devcontainer"]);
    run.assert_code(1).assert_quiet_stderr();
    let envelope = run.envelope();
    // A local branch names no commit a remote clone is sure to have, so no `start`.
    assert_eq!(envelope.get("start"), None);
    assert_eq!(envelope.get("local_work"), None);
    let setup = &envelope["scripts"][0];
    assert_eq!(setup["name"], "workroom_setup");
    assert_eq!(setup["origin"], "base");
    assert_eq!(setup["sha256"], SHA_HI);
    let config = &envelope["scripts"][1];
    assert_eq!(config["name"], "devcontainer");
    assert_eq!(config["file"], ".devcontainer/devcontainer.json");
    assert_eq!(config["origin"], "base");
    assert_eq!(config["text"], "{}\n");
    assert_eq!(envelope["scripts"].as_array().map(Vec::len), Some(2));
    let run = home.run(
        &home.dir,
        &[
            "trust",
            "status",
            "--project",
            &project,
            "--base",
            "remote-start",
            "--devcontainer",
        ],
    );
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(
        run.stdout,
        "scripts/workroom_setup from the base commit: not approved\n\
         .devcontainer/devcontainer.json from the base commit: not approved\n\
         No scripts/workroom_teardown.\n"
    );

    // Approving at that base approves both, by the bytes the commit holds.
    let run = home.run(
        &home.dir,
        &[
            "trust",
            "--json",
            "--project",
            &project,
            "--base",
            "remote-start",
            "--devcontainer",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"][1]["trusted"], true);
    status(&["--base", "remote-start", "--devcontainer"]).assert_code(0);

    home.git(&repo, &["checkout", "-q", "-b", "outside", "remote-start"]);
    std::fs::remove_file(repo.join("scripts/workroom_setup")).expect("remove link");
    std::os::unix::fs::symlink("/etc/hosts", repo.join("scripts/workroom_setup")).expect("link");
    home.git(&repo, &["add", "."]);
    commit(&home, &repo, "outside");
    let run = status(&["--base", "outside"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"], serde_json::json!([]));
}

/// SHA-256 of `#!/bin/sh\r\necho hi\r\n`: [`SHA_HI`]'s script with CRLF line endings.
const SHA_HI_CRLF: &str = "249dab6783d56f501eb877dc1754f48d0cfbe83a328cbbc35b7927190ddb0cab";

/// A gitignored root script that is a symlink is not exempt, since what it points to may be
/// tracked and a pull can change it; the same bytes as a plain ignored file are. Go's
/// `TestAnIgnoredSymlinkedRootScriptIsNotExempt`, through `trust status`, as `create` isn't
/// ported yet.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_does_not_exempt_an_ignored_symlinked_root_script() {
    let home = Home::new("trust-ignored-link");
    let repo = home.repo("src/app");
    commit_script(&home, &repo, "shared.sh", "#!/bin/sh\necho hi\n");
    std::os::unix::fs::symlink("shared.sh", repo.join("scripts/workroom_setup")).expect("link");
    write_file(&repo, ".gitignore", "scripts/workroom_setup\n", 0o644);
    let run = home.run(&repo, &["trust", "status", "--json"]);
    run.assert_code(1).assert_quiet_stderr();
    let envelope = run.envelope();
    let script = &envelope["scripts"][0];
    assert_eq!(script["name"], "workroom_setup", "{envelope}");
    assert_eq!(script["origin"], "root");
    assert_eq!(
        script["text"], "#!/bin/sh\necho hi\n",
        "read through the link"
    );
    assert_eq!(script["sha256"], SHA_HI);
    assert_eq!(script["exempt"], false);
    assert_eq!(script["trusted"], false);

    std::fs::remove_file(repo.join("scripts/workroom_setup")).expect("remove link");
    write_script(&repo, "workroom_setup", "#!/bin/sh\necho hi\n");
    let run = home.run(&repo, &["trust", "status", "--json"]);
    run.assert_code(0).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"][0]["exempt"], true);
}

/// A script Workroom can't judge is refused, never judged: a link to a device (/dev/zero) unread
/// (Go's `TestADeviceScriptIsRefusedUnread`), a root copy over the 1 MiB a script may be, and a
/// base commit's before anything exists
/// (`TestAnOversizeBaseSetupScriptIsRefusedBeforeAnythingExists`), which `trust` refuses too,
/// approving nothing. A script of exactly 1 MiB is judged.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_refuses_a_device_or_oversize_script() {
    let home = Home::new("trust-unjudged");
    let repo = home.repo("src/app");
    let refused = |message: &str| {
        let run = home.run(&repo, &["trust", "status", "--json"]);
        run.assert_code(2).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "ScriptNotTrusted");
        let envelope = run.envelope();
        assert_eq!(
            home.normalize(envelope["error"]["message"].as_str().expect("message")),
            message
        );
        assert_eq!(envelope.get("script"), None, "{envelope}");
    };
    // A file it can't even stat is a failure in the system's words, as Go's `*fs.PathError`.
    write_file(&repo, "scripts", "", 0o644);
    let run = home.run(&repo, &["trust", "status", "--json"]);
    run.assert_code(2).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InternalError");
    assert_eq!(
        home.normalize(
            run.envelope()["error"]["message"]
                .as_str()
                .expect("message")
        ),
        "stat /Users/dev/src/app/scripts/workroom_setup: not a directory"
    );
    std::fs::remove_file(repo.join("scripts")).expect("remove scripts");

    std::fs::create_dir(repo.join("scripts")).expect("scripts");
    std::os::unix::fs::symlink("/dev/zero", repo.join("scripts/workroom_setup")).expect("link");
    refused(
        "script is not trusted on this Mac: /Users/dev/src/app/scripts/workroom_setup is not a \
         regular file",
    );
    std::fs::remove_file(repo.join("scripts/workroom_setup")).expect("remove link");

    let limit = 1 << 20;
    write_script(&repo, "workroom_teardown", &"#".repeat(limit));
    let run = home.run(&repo, &["trust", "status", "--json"]);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(run.envelope()["scripts"][0]["name"], "workroom_teardown");
    write_script(&repo, "workroom_teardown", &"#".repeat(limit + 1));
    refused(
        "script is not trusted on this Mac: /Users/dev/src/app/scripts/workroom_teardown is \
         larger than 1048576 bytes",
    );
    std::fs::remove_file(repo.join("scripts/workroom_teardown")).expect("remove teardown");

    commit_script(&home, &repo, "workroom_setup", &("#".repeat(limit) + "\n"));
    let message = "script is not trusted on this Mac: scripts/workroom_setup in the base commit \
                   is larger than 1048576 bytes";
    refused(message);
    let run = home.run(&repo, &["trust", "--json"]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ScriptNotTrusted");
    assert_eq!(run.envelope()["error"]["message"], message);
    assert!(!home.config_path().exists(), "trust recorded an approval");
}

/// The base commit's setup script is judged as a checkout of it writes it, through the line-ending
/// filters of the commit's own `.gitattributes` (`--attr-source`) and not the root checkout's, so
/// its approval matches the file that runs. Go's `TestFileAtAndIgnored` and
/// `TestFileAtUsesTheCommitsOwnAttributes`, through `trust status`.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn trust_status_judges_a_base_script_by_the_commits_own_line_endings() {
    let home = Home::new("trust-eol");
    let repo = home.repo("src/app");
    let setup = || {
        let run = home.run(&repo, &["trust", "status", "--json"]);
        run.assert_code(1).assert_quiet_stderr();
        let envelope = run.envelope();
        assert_eq!(envelope["scripts"][0]["origin"], "base", "{envelope}");
        envelope["scripts"][0].clone()
    };
    let attributes = |eol: &str| {
        write_file(
            &repo,
            ".gitattributes",
            &format!("scripts/workroom_setup text eol={eol}\n"),
            0o644,
        );
    };
    attributes("crlf");
    write_script(&repo, "workroom_setup", "#!/bin/sh\necho hi\n");
    home.git(&repo, &["add", ".gitattributes", "scripts/workroom_setup"]);
    commit(&home, &repo, "crlf");
    let script = setup();
    assert_eq!(script["text"], "#!/bin/sh\r\necho hi\r\n");
    assert_eq!(script["sha256"], SHA_HI_CRLF);

    attributes("lf");
    home.git(&repo, &["add", ".gitattributes"]);
    commit(&home, &repo, "lf");
    // The root's checkout has moved on to other rules than the commit judged.
    attributes("crlf");
    let script = setup();
    assert_eq!(script["text"], "#!/bin/sh\necho hi\n");
    assert_eq!(script["sha256"], SHA_HI);
}

// --- create (#677) ---
//
// `create` makes a workroom: a name, a git worktree, its config entry, the root's included files
// and the main checkout's changes when asked, then the setup script. The app runs it with
// `--json`, reading the NDJSON step and log events on stderr as they come, so each fixture checks
// the envelope, the events, the config and what is on disk. A random name is in all of them, so
// each run's is written as `calm-river`, as Go's goldens write it.

/// The name of the workroom a create's envelope reports: its own, or the `created` one of a
/// create that failed after making it.
fn created_name(run: &Run) -> String {
    let envelope = run.envelope();
    envelope["name"]
        .as_str()
        .or_else(|| envelope["created"]["name"].as_str())
        .unwrap_or_else(|| panic!("`{}` reports no workroom: {envelope}", run.args))
        .to_string()
}

/// `text` as Go's goldens write a create's output: this HOME as `/Users/dev`, `name` as
/// `calm-river`, the version as a plain `go build`'s, and each commit hash git prints or the
/// envelope reports as `<commit>`.
fn normalize_create(home: &Home, name: &str, text: &str) -> String {
    let mut text = home.normalize(text).replace(name, "calm-river");
    for line in text
        .clone()
        .lines()
        .filter(|line| line.starts_with("{\"cli_version\""))
    {
        text = text.replace(line, &normalize_version(line));
    }
    for key in ["HEAD is now at ", "\"start_commit\":\""] {
        let mut out = String::new();
        let mut rest = text.as_str();
        while let Some(at) = rest.find(key) {
            let from = at + key.len();
            out.push_str(&rest[..from]);
            let hex = rest[from..]
                .find(|c: char| !c.is_ascii_hexdigit())
                .unwrap_or(rest.len() - from);
            out.push_str(if hex > 0 { "<commit>" } else { "" });
            rest = &rest[from + hex..];
        }
        out.push_str(rest);
        text = out;
    }
    text
}

/// A registered project with one commit and no remote, at `src/app`.
fn create_project(home: &Home) -> PathBuf {
    let project = home.repo("src/app");
    home.write_config(&format!(
        "{{\"{}\": {{\"vcs\": \"git\", \"workrooms\": {{}}}}}}",
        project.display()
    ));
    project
}

/// `create --json --no-editor --project <project>` with `extra`.
fn create(home: &Home, project: &Path, extra: &[&str]) -> Run {
    let project = project.to_string_lossy();
    let mut args = vec!["create", "--json", "--no-editor", "--project", &project];
    args.extend_from_slice(extra);
    home.run(&home.dir, &args)
}

/// The step events of a create's stderr, as `id:state`, with `:detail` when one is given.
fn create_steps(stderr: &str) -> Vec<String> {
    stderr
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).expect("NDJSON"))
        .filter(|event| event["type"] == "step")
        .map(|event| {
            let mut step = format!("{}:{}", event["id"].as_str().expect("id"), event["state"]);
            step = step.replace('"', "");
            if let Some(detail) = event["detail"].as_str() {
                step += &format!(":{detail}");
            }
            step
        })
        .collect()
}

/// The `text` of each log event a create's stderr has for `step`.
fn create_log(stderr: &str, step: &str) -> Vec<String> {
    stderr
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).expect("NDJSON"))
        .filter(|event| event["type"] == "log" && event["step"] == step)
        .map(|event| event["text"].as_str().expect("text").to_string())
        .collect()
}

/// Go's `TestContractCreateRemote` and `TestCreateWithHostRecordsARemoteWorkroomAndMakesNothingHere`:
/// the app records a remote workroom before it makes the host (#253), under a generated name, with
/// the host's path and its descriptor verbatim in one entry, and nothing made on this Mac.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_remote_records_the_workroom_and_makes_nothing_here() {
    let home = Home::new("create-remote");
    let project = create_project(&home);
    let run = create(
        &home,
        &project,
        &[
            "--host",
            r#"{"driver":"boxd","state":"creating","n":1.50}"#,
            "--host-path",
            "/home/workroom/app",
        ],
    );
    run.assert_code(0).assert_quiet_stderr();
    let name = created_name(&run);
    let golden = normalize_create(&home, &name, &run.stdout);
    check_golden(Owner::AppContract, "create-remote.json", &golden);
    assert_eq!(
        normalize_create(&home, &name, &config_text(&home)),
        "{\n  \"/Users/dev/src/app\": {\n    \"vcs\": \"git\",\n    \"workrooms\": {\n      \
         \"calm-river\": {\n        \"host\": {\n          \"driver\": \"boxd\",\n          \
         \"n\": 1.50,\n          \"state\": \"creating\"\n        },\n        \"path\": \
         \"/home/workroom/app\"\n      }\n    }\n  }\n}"
    );
    assert_eq!(
        git_output(&home, &project, &["branch", "--list", "workroom/*"]),
        ""
    );
    assert!(!home.path("workrooms").exists(), "a folder was made here");

    // Without a path the descriptor is refused, and so is anything but one JSON object.
    for (extra, message) in [
        (
            &["--host", "{}"][..],
            "a host descriptor must be a JSON object: --host-path or --host-parent is required \
             with --host",
        ),
        (
            &["--host", "null", "--host-path", "/x"],
            "a host descriptor must be a JSON object: null",
        ),
        (
            &["--host", "[1]", "--host-path", "/x"],
            "a host descriptor must be a JSON object: [1]",
        ),
        (
            &["--host", "{} {}", "--host-path", "/x"],
            "a host descriptor must be a JSON object: {} {}",
        ),
        (
            &["--host", "", "--host-path", "/x"],
            "a host descriptor must be a JSON object: ",
        ),
    ] {
        let before = config_text(&home);
        let run = create(&home, &project, extra);
        run.assert_code(2).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InvalidHostDescriptor", "{extra:?}");
        assert_eq!(run.envelope()["error"]["message"], message, "{extra:?}");
        assert_eq!(run.envelope()["command"], "create", "{extra:?}");
        assert_eq!(config_text(&home), before, "{extra:?}");
    }

    // Plain, it prints the name.
    let plain = home.run(
        &home.dir,
        &[
            "create",
            "--project",
            &project.to_string_lossy(),
            "--host",
            "{}",
            "--host-path",
            "/home/workroom/other",
        ],
    );
    plain.assert_code(0).assert_quiet_stderr();
    let name = plain.stdout.trim_end().to_string();
    assert!(
        config_text(&home).contains(&format!("\"{name}\"")),
        "{name}"
    );
    assert_eq!(plain.stdout, format!("{name}\n"));
}

/// Go's `TestCreateWithHostParentReservesTheGeneratedLeaf` and
/// `TestCreateRejectsInvalidHostParentWithoutRecordingAnything`: `--host-parent` reserves
/// `<parent>/<generated name>`, a new name each time; a parent that isn't absolute, or one given
/// with `--host-path` or without `--host`, is refused with nothing recorded.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_remote_host_parent_reserves_the_generated_leaf() {
    let home = Home::new("create-remote-parent");
    let project = create_project(&home);
    let descriptor =
        r#"{"driver":"ssh","id":"shared-host","destination":"myserver","state":"creating"}"#;
    let mut names = Vec::new();
    for _ in 0..2 {
        let run = create(
            &home,
            &project,
            &[
                "--host",
                descriptor,
                "--host-parent",
                "/srv/joel/workrooms with spaces/",
            ],
        );
        run.assert_code(0).assert_quiet_stderr();
        let name = created_name(&run);
        assert_eq!(
            run.envelope()["path"],
            format!("/srv/joel/workrooms with spaces/{name}")
        );
        assert!(
            config_text(&home).contains(&format!(
                "\"path\": \"/srv/joel/workrooms with spaces/{name}\""
            )),
            "{}",
            config_text(&home)
        );
        names.push(name);
    }
    assert_ne!(names[0], names[1]);
    assert!(!home.path("workrooms").exists(), "a folder was made here");

    for (extra, message) in [
        (
            &["--host", "{}", "--host-parent", "relative/workrooms"][..],
            "a host descriptor must be a JSON object: --host-parent must be an absolute path on \
             the host",
        ),
        (
            &["--host", "{}", "--host-parent", "~/workrooms"],
            "a host descriptor must be a JSON object: --host-parent must be an absolute path on \
             the host",
        ),
        (
            &["--host", "{}", "--host-parent", "/a", "--host-path", "/b"],
            "a host descriptor must be a JSON object: --host-path and --host-parent are mutually \
             exclusive",
        ),
        (
            &["--host-parent", "/a"],
            "a host descriptor must be a JSON object: --host-path and --host-parent require \
             --host",
        ),
        (
            &["--host-path", "/a"],
            "a host descriptor must be a JSON object: --host-path and --host-parent require \
             --host",
        ),
    ] {
        let before = config_text(&home);
        let run = create(&home, &project, extra);
        run.assert_code(2).assert_quiet_stderr();
        assert_eq!(run.error_kind(), "InvalidHostDescriptor", "{extra:?}");
        assert_eq!(run.envelope()["error"]["message"], message, "{extra:?}");
        assert_eq!(config_text(&home), before, "{extra:?}");
    }

    // A project that isn't registered isn't one to record a workroom in, and a directory that
    // isn't a repository has no VCS to name.
    let other = home.repo("src/other");
    let run = create(&home, &other, &["--host", "{}", "--host-path", "/a"]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "ProjectNotFound");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!("project is not registered: {}", other.display())
    );
    let plain = home.path("src/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    let run = create(&home, &plain, &["--host", "{}", "--host-path", "/a"]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "UnsupportedVCS");
    // A workroom is no project to create one in.
    std::fs::write(project.join(".Workroom"), "").expect(".Workroom");
    let run = create(&home, &project, &["--host", "{}", "--host-path", "/a"]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "InWorkroom");
}

/// A `workrooms_dir` with `//`, `/./` and `..` in it: the workroom's path is joined onto it and
/// cleaned, as Go's `workroomPath` joins it (`filepath.Join`), in the envelope and in config alike,
/// while the setting itself is as written, as `list` reports it. A `~` one is the home folder's,
/// cleaned the same way.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_cleans_the_workroom_path_it_joins_onto_workrooms_dir() {
    let home = Home::new("create-clean-path");
    let project = home.repo("src/app");
    let dir = home.dir.to_string_lossy().into_owned();
    for (workrooms_dir, cleaned) in [
        (
            format!("{dir}//wr/./old/../rooms/"),
            format!("{dir}/wr/rooms"),
        ),
        (
            "~//wr/./old/../tilde".to_string(),
            format!("{dir}/wr/tilde"),
        ),
    ] {
        home.write_config(&format!(
            "{{\"workrooms_dir\": \"{workrooms_dir}\", \"{}\": {{\"vcs\": \"git\", \
             \"workrooms\": {{}}}}}}",
            project.display()
        ));
        let run = create(&home, &project, &[]);
        run.assert_code(0);
        let name = created_name(&run);
        let path = format!("{cleaned}/{name}");
        assert_eq!(run.envelope()["path"], path.as_str(), "{workrooms_dir}");
        let config: serde_json::Value =
            serde_json::from_str(&config_text(&home)).expect("config JSON");
        let entry = &config[&*project.to_string_lossy()]["workrooms"][&name];
        assert_eq!(entry["path"], path.as_str(), "{workrooms_dir}");
        assert!(Path::new(&path).join(".git").exists(), "{workrooms_dir}");
        let list = home.run(&home.dir, &["list", "--json"]);
        list.assert_code(0);
        // Go's `expandPath` cleans only what it joins onto the home folder.
        let listed = if workrooms_dir.starts_with('~') {
            &cleaned
        } else {
            &workrooms_dir
        };
        assert_eq!(list.envelope()["workrooms_dir"], listed.as_str());
    }
}

/// SHA-256 of `#!/bin/sh\necho installing\necho done\n` (`shasum -a 256`).
const SHA_INSTALLING: &str = "4d8ae5db2ce29afadf684314193ac5e4002d244dac6a45945d2c2ea74f19978e";
/// SHA-256 of `#!/bin/sh\necho boom\nexit 3\n`.
const SHA_BOOM: &str = "acbcf49df537208647eb32e0cf1924d3e4a73c9a0b07d58010f8fb2b19da48b7";

/// A registered project at `src/app` with one commit, no remote, and in its root an untracked
/// setup script, `#!/bin/sh\n<body>`, approved by `digest` ("" approves nothing).
fn setup_project(home: &Home, body: &str, digest: &str) -> PathBuf {
    let project = home.repo("src/app");
    write_script(&project, "workroom_setup", &format!("#!/bin/sh\n{body}"));
    let trusted = if digest.is_empty() {
        String::new()
    } else {
        format!("\"trusted_scripts\": {{\"workroom_setup\": \"{digest}\"}}, ")
    };
    home.write_config(&format!(
        "{{\"{}\": {{{trusted}\"vcs\": \"git\", \"workrooms\": {{}}}}}}",
        project.display()
    ));
    project
}

/// The goldens Go's `TestContractCreate`, `TestContractCreateSetupFailed`,
/// `TestContractScriptNotTrusted` and `TestContractCreateFetchWarning` record: a create whose
/// approved setup script passes, one whose script fails after the workroom is made (`created`,
/// exit 5), one refused before anything exists because the script isn't approved (with the
/// `start_commit` it was asked at), and one whose fetch fails, which only warns.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_json_matches_the_goldens() {
    let home = Home::new("create-golden");
    let project = setup_project(&home, "echo installing\necho done\n", SHA_INSTALLING);
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    let name = created_name(&run);
    check_golden(
        Owner::AppContract,
        "create.json",
        &normalize_create(&home, &name, &run.stdout),
    );
    check_golden(
        Owner::AppContract,
        "create-events.ndjson",
        &normalize_create(&home, &name, &run.stderr),
    );
    let worktree = home.path(&format!("workrooms/{name}"));
    assert!(
        worktree.join(".git").is_file(),
        "no worktree at {worktree:?}"
    );
    assert_eq!(
        git_output(&home, &worktree, &["branch", "--show-current"]),
        format!("workroom/{name}\n")
    );
    // An upstream only once published: `--no-track`, or no start at all.
    assert_eq!(
        normalize_create(&home, &name, &config_text(&home)),
        format!(
            "{{\n  \"/Users/dev/src/app\": {{\n    \"trusted_scripts\": {{\n      \
             \"workroom_setup\": \"{SHA_INSTALLING}\"\n    }},\n    \"vcs\": \"git\",\n    \
             \"workrooms\": {{\n      \"calm-river\": {{\n        \"path\": \
             \"/Users/dev/workrooms/calm-river\"\n      }}\n    }}\n  }}\n}}"
        )
    );

    let home = Home::new("create-golden-failed");
    let project = setup_project(&home, "echo boom\nexit 3\n", SHA_BOOM);
    let run = create(&home, &project, &[]);
    run.assert_code(5);
    let name = created_name(&run);
    check_golden(
        Owner::AppContract,
        "create-setup-failed.json",
        &normalize_create(&home, &name, &run.stdout),
    );
    check_golden(
        Owner::AppContract,
        "create-setup-failed-events.ndjson",
        &normalize_create(&home, &name, &run.stderr),
    );
    // Not transactional: the workroom stays, for the app to offer to delete.
    assert!(home.path(&format!("workrooms/{name}")).exists());
    assert!(config_text(&home).contains(&name));

    let home = Home::new("create-golden-untrusted");
    let project = setup_project(&home, "echo installing\n", "");
    let before = config_text(&home);
    let run = create(&home, &project, &[]);
    run.assert_code(3);
    // The start was settled before the question, so its step ended.
    assert_eq!(
        create_steps(&run.stderr),
        ["fetch:skipped:No remote to fetch from"]
    );
    check_golden(
        Owner::AppContract,
        "create-script-not-trusted.json",
        &normalize_create(&home, "calm-river", &run.stdout),
    );
    assert_eq!(
        run.envelope()["start_commit"],
        git_output(&home, &project, &["rev-parse", "HEAD"]).trim()
    );
    assert!(!home.path("workrooms").exists() || entries(&home.path("workrooms")).is_empty());
    assert_eq!(config_text(&home), before);

    let home = Home::new("create-golden-fetch");
    let project = create_project(&home);
    home.git(
        &project,
        &[
            "remote",
            "add",
            "origin",
            &home.path("gone.git").to_string_lossy(),
        ],
    );
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    let name = created_name(&run);
    check_golden(
        Owner::AppContract,
        "create-fetch-warning.json",
        &normalize_create(&home, &name, &run.stdout),
    );
    check_golden(
        Owner::AppContract,
        "create-fetch-warning-events.ndjson",
        &normalize_create(&home, &name, &run.stderr),
    );
}

/// Registers `project` in config, approving each `(script, digest)` of `trusted`.
fn register(home: &Home, project: &Path, trusted: &[(&str, &str)]) {
    let trusted: Vec<String> = trusted
        .iter()
        .map(|(name, digest)| format!("\"{name}\": \"{digest}\""))
        .collect();
    home.write_config(&format!(
        "{{\"{}\": {{\"trusted_scripts\": {{{}}}, \"vcs\": \"git\", \"workrooms\": {{}}}}}}",
        project.display(),
        trusted.join(", ")
    ));
}

/// Go's `originProject`: `src/app`, registered, whose origin (`app.git`) has `main`, with the local
/// `main` the same and a clean tree, and origin/HEAD set as a clone leaves it. `base.txt` is a
/// tracked file to change.
fn origin_project(home: &Home) -> PathBuf {
    home.git(
        &home.dir,
        &["init", "-q", "--bare", "-b", "main", "app.git"],
    );
    let project = home.repo("src/app");
    write_file(&project, "base.txt", "base\n", 0o644);
    home.git(&project, &["add", "base.txt"]);
    commit(home, &project, "base");
    let origin = home.path("app.git");
    home.git(
        &project,
        &["remote", "add", "origin", &origin.to_string_lossy()],
    );
    home.git(&project, &["push", "-q", "-u", "origin", "main"]);
    home.git(&project, &["remote", "set-head", "origin", "main"]);
    register(home, &project, &[]);
    project
}

/// Go's `aheadProject` for a create: [`origin_project`] with the local `main` one commit ahead,
/// adding `local.txt`.
fn ahead_create_project(home: &Home) -> PathBuf {
    let project = origin_project(home);
    write_file(&project, "local.txt", "unpushed\n", 0o644);
    home.git(&project, &["add", "local.txt"]);
    commit(home, &project, "local");
    project
}

/// The path a create's envelope reports.
fn created_path(run: &Run) -> PathBuf {
    let envelope = run.envelope();
    PathBuf::from(
        envelope["path"]
            .as_str()
            .or_else(|| envelope["created"]["path"].as_str())
            .unwrap_or_else(|| panic!("`{}` reports no path: {envelope}", run.args)),
    )
}

/// Go's `TestCreateStartAskRefusesWithTheLocalWork`, `TestContractLocalWorkLeftOut` and
/// `TestCreateWithNobodyToAskStartsFromOriginAndWarns`: `--start ask` refuses a create that
/// would leave unpushed work out, before anything exists, saying what it is and the commit it was
/// asked at; with nobody to ask, a create starts from origin's copy and says what it left out.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_start_ask_refuses_with_the_local_work_and_nobody_to_ask_warns() {
    let home = Home::new("create-ask");
    let project = ahead_create_project(&home);
    let run = create(&home, &project, &["--start", "ask"]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "LocalWorkLeftOut");
    let envelope = run.envelope();
    assert_eq!(
        envelope["start_commit"],
        git_output(&home, &project, &["rev-parse", "origin/main"]).trim()
    );
    assert_eq!(envelope["local_work"]["ahead"], 1);
    assert_eq!(
        envelope["local_work"]["summary"],
        "You have 1 commit on main that you haven't pushed yet"
    );
    assert!(entries(&home.path("workrooms")).is_empty());
    assert_eq!(create_steps(&run.stderr), ["fetch:running", "fetch:done"]);

    write_file(&project, "untracked.txt", "untracked\n", 0o644);
    let run = create(&home, &project, &["--start", "ask"]);
    run.assert_code(3);
    check_golden(
        Owner::AppContract,
        "create-local-work.json",
        &normalize_create(&home, "calm-river", &run.stdout),
    );
    std::fs::remove_file(project.join("untracked.txt")).expect("remove");

    let run = create(&home, &project, &[]);
    run.assert_code(0);
    assert_eq!(
        run.envelope()["warning"],
        "You have 1 commit on main that you haven't pushed yet. This workroom doesn't include \
         that work, because new workrooms start from what you've pushed."
    );
    assert!(!created_path(&run).join("local.txt").exists());
    // The app reads the warning from the `created` event too.
    assert!(
        run.stderr
            .contains("\"warning\":\"You have 1 commit on main that you haven't pushed yet."),
        "{}",
        run.stderr
    );
}

/// Go's `TestCreateStartLocalHasTheUnpushedCommits`, `TestCreateStartOriginLeavesTheUnpushedCommitsOut`
/// and `TestCreateStartLocalWithChangesCopiesThem`: `--start local` starts from the local branch,
/// `origin` leaves the work out without a word, and `local-with-changes` copies the main
/// checkout's changes (a modified tracked file, a staged new one and an untracked one, not an
/// ignored one) into the new workroom, leaving them in the main checkout too.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_start_local_origin_and_local_with_changes() {
    let home = Home::new("create-start");
    let project = ahead_create_project(&home);
    let run = create(&home, &project, &["--start", "local"]);
    run.assert_code(0);
    assert_eq!(run.envelope().get("warning"), None);
    assert!(created_path(&run).join("local.txt").exists());
    assert!(
        create_log(&run.stderr, "worktree")[0].starts_with(&format!(
            "$ git worktree add --no-track -b workroom/{} ",
            created_name(&run)
        )),
        "{}",
        run.stderr
    );
    assert!(
        create_log(&run.stderr, "worktree")[0].ends_with(" refs/heads/main"),
        "{}",
        run.stderr
    );

    let run = create(&home, &project, &["--start", "origin"]);
    run.assert_code(0);
    assert_eq!(run.envelope().get("warning"), None);
    assert!(!created_path(&run).join("local.txt").exists());
    assert!(
        create_log(&run.stderr, "worktree")[0].ends_with(" refs/remotes/origin/HEAD"),
        "{}",
        run.stderr
    );

    write_file(&project, "local.txt", "edited\n", 0o644);
    write_file(&project, "staged.txt", "staged\n", 0o644);
    home.git(&project, &["add", "staged.txt"]);
    write_file(&project, "untracked.txt", "untracked\n", 0o644);
    write_file(&project, ".gitignore", "ignored.txt\n", 0o644);
    write_file(&project, "ignored.txt", "secret\n", 0o644);
    let before = git_output(&home, &project, &["status", "--porcelain"]);
    let run = create(&home, &project, &["--start", "local-with-changes"]);
    run.assert_code(0);
    assert_eq!(
        create_steps(&run.stderr),
        [
            "fetch:running",
            "fetch:done",
            "worktree:running",
            "worktree:done",
            "changes:running",
            "changes:done",
            "script:skipped:No setup script",
        ]
    );
    assert_eq!(
        create_log(&run.stderr, "changes"),
        [
            "Copied your changes to existing files",
            "Copied .gitignore",
            "Copied untracked.txt",
        ]
    );
    let workroom = created_path(&run);
    for (file, want) in [
        ("local.txt", "edited\n"),
        ("staged.txt", "staged\n"),
        ("untracked.txt", "untracked\n"),
        (".gitignore", "ignored.txt\n"),
    ] {
        assert_eq!(
            std::fs::read_to_string(workroom.join(file)).ok().as_deref(),
            Some(want),
            "{file}"
        );
    }
    assert!(
        !workroom.join("ignored.txt").exists(),
        "an ignored file was copied"
    );
    assert_eq!(
        git_output(&home, &project, &["status", "--porcelain"]),
        before
    );

    // Go's `TestCopyingChangesSaysWhenItSkipsANestedRepository`.
    let nested = project.join("vendored");
    std::fs::create_dir_all(&nested).expect("vendored");
    home.git(&nested, &["init", "-q"]);
    write_file(&nested, "lib.txt", "lib\n", 0o644);
    write_file(&project, "mine.txt", "mine\n", 0o644);
    let run = create(&home, &project, &["--start", "local-with-changes"]);
    run.assert_code(0);
    assert!(
        create_steps(&run.stderr).contains(
            &"changes:warning:Didn't copy vendored/: each is a separate git repository".to_string()
        ),
        "{}",
        run.stderr
    );
    assert!(create_log(&run.stderr, "changes").contains(&"Copied mine.txt".to_string()));
    assert!(
        create_log(&run.stderr, "changes")
            .contains(&"Skipped vendored/: it's a separate git repository".to_string())
    );
}

/// Go's `TestCreateStartAskOnlyRefusesForWorkItWouldLeaveOut` and
/// `TestCreateStartAskSaysWhenTheLocalBranchIsBehind`: `--start ask` refuses only for work a
/// create would leave out (not when main matches origin, nor for changes on another branch, but
/// for uncommitted changes alone), and says when the local branch is behind origin.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_start_ask_refuses_only_for_work_it_would_leave_out() {
    let home = Home::new("create-ask-only");
    let project = origin_project(&home);
    create(&home, &project, &["--start", "ask"]).assert_code(0);
    home.git(&project, &["checkout", "-q", "-b", "other"]);
    write_file(&project, "base.txt", "edited\n", 0o644);
    create(&home, &project, &["--start", "ask"]).assert_code(0);
    home.git(&project, &["checkout", "-q", "main"]);
    let run = create(&home, &project, &["--start", "ask"]);
    run.assert_code(3);
    let envelope = run.envelope();
    assert_eq!(envelope["error"]["kind"], "LocalWorkLeftOut");
    assert_eq!(envelope["local_work"]["uncommitted"], true);
    assert_eq!(envelope["local_work"]["ahead"], 0);
    assert_eq!(
        envelope["local_work"]["summary"],
        "You have changes on main that you haven't committed yet"
    );

    // A teammate pushes a commit this checkout hasn't pulled.
    let other = home.path("other");
    home.git(
        &home.dir,
        &[
            "clone",
            "-q",
            &home.path("app.git").to_string_lossy(),
            "other",
        ],
    );
    write_file(&other, "theirs.txt", "theirs\n", 0o644);
    home.git(&other, &["add", "theirs.txt"]);
    commit(&home, &other, "theirs");
    home.git(&other, &["push", "-q", "origin", "main"]);
    let run = create(&home, &project, &["--start", "ask"]);
    run.assert_code(3);
    let envelope = run.envelope();
    let note = "Your main is also 1 commit behind origin, so including your work starts from your older \
         copy.";
    assert_eq!(envelope["local_work"]["behind"], 1);
    assert_eq!(envelope["local_work"]["behind_note"], note);
    assert_eq!(
        envelope["error"]["message"],
        format!(
            "the new workroom would leave out some of your work: You have changes on main that \
             you haven't committed yet. {note} Choose what to include with --start \
             local-with-changes (your commits and changes), local (your commits) or origin \
             (neither)"
        )
    );
}

/// Go's `TestContractCreateOfflineLocalStart`, `TestAChosenStartHoldsWhenTheFetchFails` and
/// `TestALocalStartAgainstAMissingDefaultBaseSaysWhy`: a start chosen beforehand holds when the
/// fetch fails, and the fetch row and the warning say where it really starts; nobody is asked
/// against a stale copy; and a local start against the fallback from a missing app-wide default
/// base keeps that fact.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_chosen_start_holds_offline_and_against_a_missing_default_base() {
    let home = Home::new("create-offline");
    let project = ahead_create_project(&home);
    home.git(
        &project,
        &[
            "remote",
            "set-url",
            "origin",
            &home.path("gone.git").to_string_lossy(),
        ],
    );
    let run = create(&home, &project, &["--start", "local"]);
    run.assert_code(0);
    let name = created_name(&run);
    check_golden(
        Owner::AppContract,
        "create-offline-local-start.json",
        &normalize_create(&home, &name, &run.stdout),
    );
    check_golden(
        Owner::AppContract,
        "create-offline-local-start-events.ndjson",
        &normalize_create(&home, &name, &run.stderr),
    );
    assert!(created_path(&run).join("local.txt").exists());
    create(&home, &project, &["--start", "ask"]).assert_code(0);

    let home = Home::new("create-missing-base");
    let project = ahead_create_project(&home);
    home.write_config(&format!(
        "{{\"base_branch\": \"nope\", \"{}\": {{\"vcs\": \"git\"}}}}",
        project.display()
    ));
    let run = create(&home, &project, &["--start", "local"]);
    run.assert_code(0);
    assert_eq!(
        run.envelope()["warning"],
        "The default base branch nope doesn't exist in this project. The workroom starts from \
         your local main, as you chose."
    );
    assert!(created_path(&run).join("local.txt").exists());
    // Without a choice, the fallback says it gave way to origin's default branch.
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    assert_eq!(
        run.envelope()["warning"],
        "The default base branch nope doesn't exist in this project, so the workroom starts from \
         origin/main."
    );
    // A project's own base that is nowhere fails the fetch step, and the create.
    home.write_config(&format!(
        "{{\"{}\": {{\"base_branch\": \"nope\", \"vcs\": \"git\"}}}}",
        project.display()
    ));
    let run = create(&home, &project, &[]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "BaseBranchNotFound");
    let message = "the base branch exists neither on its remote nor locally: 'nope'";
    assert_eq!(run.envelope()["error"]["message"], message);
    assert_eq!(run.envelope().get("start_commit"), None);
    assert_eq!(
        create_steps(&run.stderr),
        [
            "fetch:running".to_string(),
            format!("fetch:failed:{message}")
        ]
    );
    assert_eq!(
        create_log(&run.stderr, "fetch").last().map(String::as_str),
        Some(message)
    );
}

/// Go's `TestCreateStartLocalGatesAScriptOnlyTheUnpushedCommitHas` and
/// `TestIncludingChangesJudgesTheEditedSetupScriptFirst`: the setup script is judged at the start
/// actually chosen, before anything exists, so a script only the unpushed commit has is refused
/// unrun, and including changes judges the edited copy that will run; approving its bytes lets the
/// same create through.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_judges_the_setup_script_at_the_start_chosen() {
    let home = Home::new("create-gate-start");
    let project = origin_project(&home);
    let marker = home.path("ran");
    commit_script(
        &home,
        &project,
        "workroom_setup",
        &format!("#!/bin/sh\ntouch {}\n", marker.display()),
    );
    let run = create(&home, &project, &["--start", "local"]);
    run.assert_code(3);
    let envelope = run.envelope();
    assert_eq!(envelope["error"]["kind"], "ScriptNotTrusted");
    assert_eq!(envelope["script"]["origin"], "base");
    assert_eq!(envelope.get("created"), None);
    assert_eq!(
        envelope["start_commit"],
        git_output(&home, &project, &["rev-parse", "origin/main"]).trim()
    );
    assert!(entries(&home.path("workrooms")).is_empty());
    assert!(
        !config_text(&home).contains("workroom/"),
        "{}",
        config_text(&home)
    );
    assert!(!marker.exists(), "the unapproved setup script ran");

    let home = Home::new("create-gate-changes");
    let project = origin_project(&home);
    commit_script(&home, &project, "workroom_setup", "#!/bin/sh\necho hi\n");
    home.git(&project, &["push", "-q", "origin", "main"]);
    register(&home, &project, &[("workroom_setup", SHA_HI)]);
    let marker = home.path("ran");
    let edited = format!("#!/bin/sh\ntouch {}\n", marker.display());
    write_script(&project, "workroom_setup", &edited);
    let run = create(&home, &project, &["--start", "local-with-changes"]);
    run.assert_code(3);
    let envelope = run.envelope();
    assert_eq!(envelope["error"]["kind"], "ScriptNotTrusted");
    assert_eq!(envelope["script"]["text"], edited.as_str());
    assert_eq!(envelope["script"]["origin"], "root");
    assert_eq!(envelope.get("created"), None);
    assert!(entries(&home.path("workrooms")).is_empty());
    let digest = envelope["script"]["sha256"]
        .as_str()
        .expect("sha256")
        .to_string();
    register(&home, &project, &[("workroom_setup", &digest)]);
    let run = create(&home, &project, &["--start", "local-with-changes"]);
    run.assert_code(0);
    assert!(marker.exists(), "the approved edited script didn't run");

    // --skip-setup judges and runs nothing, and says so.
    let home = Home::new("create-skip-setup");
    let project = setup_project(&home, &format!("touch {}\n", marker.display()), "");
    std::fs::remove_file(&marker).expect("remove marker");
    let run = create(&home, &project, &["--skip-setup"]);
    run.assert_code(0);
    assert!(!marker.exists(), "--skip-setup ran the script");
    assert_eq!(
        create_steps(&run.stderr).last().map(String::as_str),
        Some("script:skipped:Skipped without approval")
    );
    assert!(run.stderr.contains("\"setup\":true"), "{}", run.stderr);
}

/// Go's `TestAnsweringTheStartQuestionContinuesFromItsStartCommit`,
/// `TestAnsweringTheScriptQuestionContinuesFromTheCommitItWasAskedAbout`,
/// `TestAnUnusableStartCommitIsItsOwnErrorKind` and `TestStartCommitMustBeACommitHash` (ADR
/// 0059): the answer to a create question, pinned to the commit it was asked about, starts there
/// with no fetch step though origin has since moved, and runs the script that was approved there.
/// A pin it can't use is `StartCommitUnusable`, exit 3; anything but a commit hash is refused by
/// name.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_start_commit_answers_the_question_it_was_asked() {
    let home = Home::new("create-pin");
    let project = ahead_create_project(&home);
    let asked = git_output(&home, &project, &["rev-parse", "origin/main"]);
    let asked = asked.trim();
    let run = create(&home, &project, &["--start", "ask"]);
    run.assert_code(3);
    assert_eq!(run.envelope()["start_commit"], asked);
    // Someone else pushes, and the app's background fetch lands it.
    let other = home.path("other");
    home.git(
        &home.dir,
        &[
            "clone",
            "-q",
            &home.path("app.git").to_string_lossy(),
            "other",
        ],
    );
    commit_script(&home, &other, "workroom_setup", "#!/bin/sh\necho second\n");
    home.git(&other, &["push", "-q", "origin", "HEAD:main"]);
    home.git(&project, &["fetch", "-q", "origin"]);
    let run = create(
        &home,
        &project,
        &["--start", "origin", "--start-commit", asked],
    );
    run.assert_code(0);
    assert_eq!(
        git_output(&home, &created_path(&run), &["rev-parse", "HEAD"]).trim(),
        asked
    );
    assert!(!run.stderr.contains("\"id\":\"fetch\""), "{}", run.stderr);
    assert_eq!(
        create_steps(&run.stderr),
        [
            "worktree:running",
            "worktree:done",
            "script:skipped:No setup script"
        ]
    );

    // The script question: refused at the commit it was asked about, approved, then answered
    // there, though origin moved on to another script in between.
    let home = Home::new("create-pin-script");
    let project = origin_project(&home);
    commit_script(&home, &project, "workroom_setup", "#!/bin/sh\necho first\n");
    home.git(&project, &["push", "-q", "origin", "main"]);
    let first = git_output(&home, &project, &["rev-parse", "HEAD"]);
    let run = create(&home, &project, &[]);
    run.assert_code(3);
    let envelope = run.envelope();
    assert_eq!(envelope["start_commit"], first.trim());
    let digest = envelope["script"]["sha256"]
        .as_str()
        .expect("sha256")
        .to_string();
    home.git(
        &home.dir,
        &[
            "clone",
            "-q",
            &home.path("app.git").to_string_lossy(),
            "other",
        ],
    );
    let other = home.path("other");
    commit_script(&home, &other, "workroom_setup", "#!/bin/sh\necho second\n");
    home.git(&other, &["push", "-q", "origin", "HEAD:main"]);
    home.git(&project, &["fetch", "-q", "origin"]);
    register(&home, &project, &[("workroom_setup", &digest)]);
    let run = create(&home, &project, &["--start-commit", first.trim()]);
    run.assert_code(0);
    assert_eq!(create_log(&run.stderr, "script"), ["first"]);

    let run = create(&home, &project, &["--start-commit", &"ab".repeat(20)]);
    run.assert_code(3);
    assert_eq!(run.error_kind(), "StartCommitUnusable");
    assert_eq!(
        run.envelope()["error"]["message"],
        format!(
            "the commit this create was asked about is no longer where it starts: {} is not on \
             origin/main",
            "ab".repeat(20)
        )
    );

    for pin in ["--upload-pack=touch x", "HEAD~1", "abc"] {
        let run = create(&home, &project, &["--start-commit", pin]);
        run.assert_code(1).assert_quiet_stderr();
        assert_eq!(
            run.envelope()["error"]["message"],
            format!("--start-commit must be a commit hash, not {pin:?}")
        );
        assert_eq!(run.envelope()["command"], "create");
    }
    let run = create(&home, &project, &["--start", "bogus"]);
    run.assert_code(1).assert_quiet_stderr();
    assert_eq!(
        run.envelope()["error"]["message"],
        "--start must be one of origin, local, local-with-changes, ask, not \"bogus\""
    );
    assert_eq!(run.envelope()["command"], "create");
    let help = home.run(&home.dir, &["create", "--help"]);
    assert!(!help.stdout.contains("start-commit"), "{}", help.stdout);
}

/// Go's `TestCreateSteps…`: the root's included files are in the new workroom before its setup
/// script runs, the include step and its log between `worktree` and `script`; an include file
/// that matches nothing, or only a symlink, ends the step skipped with its reason; and a file
/// that can't be read ends it as a warning naming the file, while the create carries on.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_copies_the_included_files_before_the_setup_script() {
    let home = Home::new("create-include");
    let project = setup_project(&home, "cat .env\n", "");
    let digest = {
        let run = create(&home, &project, &[]);
        run.assert_code(3);
        run.envelope()["script"]["sha256"]
            .as_str()
            .expect("sha256")
            .to_string()
    };
    register(&home, &project, &[("workroom_setup", &digest)]);
    write_file(&project, ".gitignore", ".env\n", 0o644);
    write_file(&project, ".env", "SECRET=1", 0o600);
    write_file(&project, ".worktreeinclude", ".env\n", 0o644);
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    assert_eq!(
        create_steps(&run.stderr),
        [
            "fetch:skipped:No remote to fetch from",
            "worktree:running",
            "worktree:done",
            "include:running",
            "include:done",
            "script:running",
            "script:done",
        ]
    );
    assert_eq!(
        create_log(&run.stderr, "include"),
        ["Copied .env", "Copied 1 file (8 B)"]
    );
    assert_eq!(create_log(&run.stderr, "script"), ["SECRET=1"]);
    let copied = created_path(&run).join(".env");
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(
        std::fs::metadata(&copied)
            .expect(".env")
            .permissions()
            .mode()
            & 0o777,
        0o600
    );

    let home = Home::new("create-include-nothing");
    let project = create_project(&home);
    write_file(&project, ".worktreeinclude", ".env\n", 0o644);
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    assert_eq!(
        create_steps(&run.stderr)[3..],
        [
            "include:running",
            "include:skipped:No matching files",
            "script:skipped:No setup script"
        ]
    );

    write_file(&project, ".gitignore", ".env\nshared.env\n", 0o644);
    write_file(&project, "shared.env", "SECRET=1", 0o644);
    std::os::unix::fs::symlink(project.join("shared.env"), project.join(".env")).expect("link");
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    assert_eq!(
        create_steps(&run.stderr)[3..],
        [
            "include:running",
            "include:skipped:Only symlinks matched: .env",
            "script:skipped:No setup script"
        ]
    );
    assert_eq!(
        create_log(&run.stderr, "include"),
        ["Skipped .env: it's a symlink"]
    );

    if skip_as_root("create_copies_the_included_files_before_the_setup_script") {
        return;
    }
    let home = Home::new("create-include-unreadable");
    let project = create_project(&home);
    write_file(&project, ".gitignore", "*.key\n", 0o644);
    write_file(&project, ".worktreeinclude", "*.key\n", 0o644);
    write_file(&project, "a.key", "a", 0o644);
    write_file(&project, "master.key", "k", 0o000);
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    let warning = format!(
        "Could not copy 1 file: master.key: open {}: permission denied",
        project.join("master.key").display()
    );
    assert_eq!(
        create_steps(&run.stderr)[3..],
        [
            "include:running".to_string(),
            format!("include:warning:{warning}"),
            "script:skipped:No setup script".to_string()
        ]
    );
    assert_eq!(
        create_log(&run.stderr, "include"),
        ["Copied a.key", "Copied 1 file (1 B)"]
    );
}

/// The human `create`, run as a person types it (stdin no terminal, so nothing is asked), with
/// its stdout and stderr as the goldens write them.
fn human_create(home: &Home, project: &Path, extra: &[&str], env: &[(&str, &OsStr)]) -> Run {
    let project_arg = project.to_string_lossy().into_owned();
    let mut args = vec!["create", "--project", &project_arg];
    args.extend_from_slice(extra);
    let run = run_without_a_terminal(home, &home.dir, &args, env);
    // The one workroom made, else the one the success line names (`--pretend` makes none).
    let named = run
        .stdout
        .split_once("Workroom '")
        .and_then(|(_, rest)| rest.split_once('\''))
        .map(|(name, _)| name.to_string());
    let name = std::fs::read_dir(home.path("workrooms"))
        .ok()
        .and_then(|mut entries| entries.next())
        .and_then(Result::ok)
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .or(named)
        .unwrap_or_else(|| "calm-river".to_string());
    let _ = std::fs::remove_dir_all(home.path("workrooms"));
    Run {
        stdout: normalize_create(home, &name, &run.stdout),
        stderr: normalize_create(home, &name, &run.stderr),
        ..run
    }
}

/// Go's `TestCreateOutput`: the human create's whole output, byte for byte, as Go pinned it: the
/// success line, the setup log panel when it passes and fails, the fetch warning, `--verbose`'s
/// status lines, and what the include step skipped or couldn't copy.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_human_output_is_gos() {
    let home = Home::new("create-human");
    let project = |name: &str, setup: &str| {
        let project = home.repo(&format!("src/{name}"));
        if !setup.is_empty() {
            let text = format!("#!/bin/sh\n{setup}");
            write_script(&project, "workroom_setup", &text);
            // The digest the refusal of the unapproved script reports.
            let digest = create(&home, &project, &[]).envelope()["script"]["sha256"]
                .as_str()
                .expect("sha256")
                .to_string();
            let _ = std::fs::remove_dir_all(home.path("workrooms"));
            register(&home, &project, &[("workroom_setup", &digest)]);
        } else {
            register(&home, &project, &[]);
        }
        project
    };
    let check = |run: Run, code: i32, stdout: &str, stderr: &str| {
        assert_eq!(
            (run.code, run.stdout.as_str(), run.stderr.as_str()),
            (code, stdout, stderr),
            "`{}`",
            run.args
        );
    };
    let success = "Workroom 'calm-river' created successfully at ~/workrooms/calm-river.\n";

    check(
        human_create(&home, &project("plain", ""), &[], &[]),
        0,
        success,
        "",
    );
    let passes = "╭─ Setup ───────────────────────────────────────────────────\n│ installing\n│ \
                  done\n╰───────────────────────────────────────────────────────────\n\n";
    check(
        human_create(
            &home,
            &project("setup", "echo installing\necho done\n"),
            &[],
            &[],
        ),
        0,
        &format!("{passes}{success}"),
        "",
    );
    check(
        human_create(&home, &project("failing", "echo boom\nexit 3\n"), &[], &[]),
        5,
        "╭─ Setup ───────────────────────────────────────────────────\n│ boom\n╰─ Setup failed \
         ────────────────────────────────────────────\n",
        "Error: setup script failed: /Users/dev/src/failing/scripts/workroom_setup returned a \
         non-zero exit code\n",
    );
    let fetch =
        "Could not fetch origin. The workroom starts from HEAD, which may be out of date.\n";
    let warned = project("warned", "");
    let gone = home.path("gone.git");
    home.git(
        &warned,
        &["remote", "add", "origin", &gone.to_string_lossy()],
    );
    check(
        human_create(&home, &warned, &[], &[]),
        0,
        &format!("{fetch}{success}"),
        "",
    );
    let warned_failing = project("warned-failing", "exit 1\n");
    home.git(
        &warned_failing,
        &["remote", "add", "origin", &gone.to_string_lossy()],
    );
    check(
        human_create(&home, &warned_failing, &[], &[]),
        5,
        fetch,
        "Error: setup script failed: /Users/dev/src/warned-failing/scripts/workroom_setup \
         returned a non-zero exit code\n",
    );
    check(
        human_create(
            &home,
            &project("verbose", "echo installing\n"),
            &["--verbose"],
            &[],
        ),
        0,
        &format!(
            "        repo  Detected Git worktree\n       setup  Running \
             /Users/dev/src/verbose/scripts/workroom_setup from \
             \"/Users/dev/workrooms/calm-river\"\n╭─ Setup \
             ───────────────────────────────────────────────────\n│ \
             installing\n╰───────────────────────────────────────────────────────────\n\n\
             {success}"
        ),
        "",
    );
    let included = project("included", "");
    write_file(&included, ".gitignore", "*.key\n", 0o644);
    write_file(&included, ".worktreeinclude", "*.key\n", 0o644);
    write_file(&included, "good.key", "k", 0o644);
    check(
        human_create(&home, &included, &["--verbose"], &[]),
        0,
        &format!(
            "        repo  Detected Git worktree\n     include  Copied 1 file from \
             .worktreeinclude\n{success}"
        ),
        "",
    );
    let symlinked = project("symlinked", "");
    write_file(&symlinked, ".gitignore", ".env\nshared.env\n", 0o644);
    write_file(&symlinked, ".worktreeinclude", ".env\n", 0o644);
    write_file(&symlinked, "shared.env", "SECRET=1", 0o644);
    std::os::unix::fs::symlink(symlinked.join("shared.env"), symlinked.join(".env")).expect("link");
    check(
        human_create(&home, &symlinked, &[], &[]),
        0,
        &format!("Skipped .env: it's a symlink\n{success}"),
        "",
    );
    if !skip_as_root("create_human_output_is_gos") {
        let unreadable = project("unreadable", "");
        write_file(&unreadable, ".gitignore", "*.key\n", 0o644);
        write_file(&unreadable, ".worktreeinclude", "*.key\n", 0o644);
        write_file(&unreadable, "bad.key", "k", 0o000);
        check(
            human_create(&home, &unreadable, &[], &[]),
            0,
            &format!(
                "Could not copy 1 file: bad.key: open /Users/dev/src/unreadable/bad.key: \
                 permission denied\n{success}"
            ),
            "",
        );
    }
    // `--pretend` says what it would make.
    check(
        human_create(&home, &project("pretend", ""), &["--pretend"], &[]),
        0,
        success,
        "",
    );
}

/// With `$EDITOR` set, the human create offers to open the new workroom in it, unless
/// `--no-editor` or `--pretend`; with no one at the terminal to answer, Go's prompt fails the
/// command after the success line.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_human_offers_the_editor() {
    let home = Home::new("create-editor");
    let project = create_project(&home);
    let editor = [("EDITOR", OsStr::new("true"))];
    let run = human_create(&home, &project, &[], &editor);
    run.assert_code(1);
    assert_eq!(
        run.stdout,
        "Workroom 'calm-river' created successfully at ~/workrooms/calm-river.\n"
    );
    // The OS's own words follow ("device not configured" on macOS), which differ by OS.
    assert!(
        run.stderr
            .starts_with("Error: huh: could not open a new TTY: open /dev/tty: "),
        "{}",
        run.stderr
    );
    for extra in [&["--no-editor"][..], &["--pretend"]] {
        let run = human_create(&home, &project, extra, &editor);
        run.assert_code(0);
        assert_eq!(
            run.stdout, "Workroom 'calm-river' created successfully at ~/workrooms/calm-river.\n",
            "{extra:?}"
        );
    }
}

/// With no one at a terminal, the human create asks nothing, as Go's asks nothing: a setup script
/// this Mac hasn't approved is refused before anything exists, and work the start would leave out
/// is left out, with a warning. `in_a_terminal.rs` types the answers a person gives.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_human_with_no_one_at_a_terminal_asks_nothing() {
    let home = Home::new("create-no-terminal");
    let project = setup_project(&home, "echo installing\n", "");
    let before = config_text(&home);
    let run = human_create(&home, &project, &[], &[]);
    assert_eq!(
        (run.code, run.stdout.as_str(), run.stderr.as_str()),
        (
            3,
            "",
            "Error: script is not trusted on this Mac: scripts/workroom_setup in the project's \
             root is new, or changed since it was approved. Review and approve it with `workroom \
             trust`\n"
        )
    );
    assert_eq!(config_text(&home), before);
    assert_eq!(
        git_output(&home, &project, &["branch", "--list", "workroom/*"]),
        ""
    );

    let home = Home::new("create-no-terminal-ahead");
    let project = ahead_create_project(&home);
    let run = human_create(&home, &project, &[], &[]);
    assert_eq!(
        (run.code, run.stdout.as_str(), run.stderr.as_str()),
        (
            0,
            "You have 1 commit on main that you haven't pushed yet. This workroom doesn't include \
             that work, because new workrooms start from what you've pushed.\nWorkroom \
             'calm-river' created successfully at ~/workrooms/calm-river.\n",
            ""
        )
    );
}

/// The events are encoded as Go's are: a `step` or `created` event without HTML escaping, as its
/// `encodeJSON` writes one, and a `log` event with it, as `json.Marshal` writes one.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_events_escape_as_gos_do() {
    let home = Home::new("create-escaping");
    let project = home.repo("src/app");
    let workrooms = home.path("w&<r>");
    home.write_config(&format!(
        "{{\"workrooms_dir\": \"{}\", \"{}\": {{\"vcs\": \"git\"}}}}",
        workrooms.display(),
        project.display()
    ));
    let run = create(&home, &project, &[]);
    run.assert_code(0);
    let name = created_name(&run);
    let path = format!("{}/{name}", workrooms.display());
    assert!(
        run.stderr.contains(&format!("\"path\":\"{path}\"")),
        "{}",
        run.stderr
    );
    assert!(
        run.stderr.contains(&format!(
            "\"text\":\"$ git worktree add -b workroom/{name} {}\"",
            path.replace('&', "\\u0026")
                .replace('<', "\\u003c")
                .replace('>', "\\u003e")
        )),
        "{}",
        run.stderr
    );
    assert!(
        run.stdout.contains(&format!("\"path\":\"{path}\"")),
        "{}",
        run.stdout
    );
}

/// What a create can't start from: a workroom (`InWorkroom`), a folder that is no repository
/// (`UnsupportedVCS`), or a config it can't read (`ConfigReadFailed`, exit 6). One whose config
/// can't be written fails once the worktree exists (`ConfigWriteFailed`), before it would be
/// reported as made, since nothing records it.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_refuses_what_it_cant_start_from() {
    let home = Home::new("create-refusals");
    let project = create_project(&home);
    let plain = home.path("src/plain");
    std::fs::create_dir_all(&plain).expect("plain");
    let run = create(&home, &plain, &[]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "UnsupportedVCS");
    std::fs::write(project.join(".Workroom"), "").expect(".Workroom");
    let run = create(&home, &project, &[]);
    run.assert_code(3).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "InWorkroom");
    std::fs::remove_file(project.join(".Workroom")).expect("remove");
    let before = config_text(&home);
    home.write_config("{not json");
    let run = create(&home, &project, &[]);
    run.assert_code(6).assert_quiet_stderr();
    assert_eq!(run.error_kind(), "ConfigReadFailed");
    home.write_config(&before);
    assert!(!home.path("workrooms").exists());

    if skip_as_root("create_refuses_what_it_cant_start_from") {
        return;
    }
    use std::os::unix::fs::PermissionsExt;
    let config_dir = home
        .config_path()
        .parent()
        .expect("config dir")
        .to_path_buf();
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    let run = create(&home, &project, &[]);
    std::fs::set_permissions(&config_dir, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    run.assert_code(6);
    assert_eq!(run.error_kind(), "ConfigWriteFailed");
    assert_eq!(run.envelope().get("created"), None);
    assert_eq!(
        create_steps(&run.stderr),
        [
            "fetch:skipped:No remote to fetch from",
            "worktree:running",
            "worktree:done"
        ]
    );
    assert_eq!(config_text(&home), before);
}

/// A setup script that can't be started (no execute bit) is the script's failure, exit 5, in
/// Go's `exec` words.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_reports_a_setup_script_that_cant_start() {
    let home = Home::new("create-not-started");
    let project = setup_project(&home, "echo hi\n", SHA_HI);
    let script = project.join("scripts/workroom_setup");
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o644)).expect("chmod");
    let run = create(&home, &project, &[]);
    run.assert_code(5);
    let message = format!(
        "setup script failed: {path} could not be started: fork/exec {path}: permission denied",
        path = script.display()
    );
    assert_eq!(run.envelope()["error"]["message"], message.as_str());
    assert_eq!(
        create_steps(&run.stderr).last(),
        Some(&format!("script:failed:{message}"))
    );
}

/// `--pretend` names the workroom a create would make, and makes, records and runs nothing: no
/// fetch, no trust gate, no events.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_pretend_makes_nothing() {
    let home = Home::new("create-pretend");
    let project = setup_project(&home, "echo installing\n", "");
    home.git(
        &project,
        &[
            "remote",
            "add",
            "origin",
            &home.path("gone.git").to_string_lossy(),
        ],
    );
    let before = config_text(&home);
    let run = create(&home, &project, &["--pretend"]);
    run.assert_code(0).assert_quiet_stderr();
    let name = created_name(&run);
    assert_eq!(created_path(&run), home.path(&format!("workrooms/{name}")));
    assert_eq!(run.envelope().get("warning"), None);
    assert_eq!(config_text(&home), before);
    assert!(!home.path("workrooms").exists());
    assert_eq!(
        git_output(&home, &project, &["branch", "--list", "workroom/*"]),
        ""
    );
}

/// A worktree git can't make fails its step with git's exit, as `VCSCommandFailed`, before the
/// workroom is recorded; and a setup script whose bytes can't be judged until the checkout
/// exists (a link out of the repository) is judged just before it runs, refused there with the
/// workroom already made, so the envelope has both `created` and `script`, and no `start_commit`.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_reports_a_failed_worktree_and_a_script_refused_once_it_exists() {
    if skip_as_root("create_reports_a_failed_worktree_and_a_script_refused_once_it_exists") {
        return;
    }
    let home = Home::new("create-worktree-failed");
    let project = create_project(&home);
    let workrooms = home.path("workrooms");
    std::fs::create_dir(&workrooms).expect("workrooms");
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&workrooms, std::fs::Permissions::from_mode(0o555)).expect("chmod");
    let before = config_text(&home);
    let run = create(&home, &project, &[]);
    std::fs::set_permissions(&workrooms, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    run.assert_code(1);
    assert_eq!(run.error_kind(), "VCSCommandFailed");
    assert_eq!(
        run.envelope()["error"]["message"],
        "version control command failed: exit status 128"
    );
    assert_eq!(run.envelope().get("created"), None);
    assert_eq!(
        create_steps(&run.stderr)[1..],
        ["worktree:running", "worktree:failed:exit status 128"]
    );
    assert_eq!(config_text(&home), before);

    let home = Home::new("create-refused-late");
    let project = create_project(&home);
    write_file(&home.dir, "outside.sh", "#!/bin/sh\necho outside\n", 0o755);
    std::fs::create_dir(project.join("scripts")).expect("scripts");
    std::os::unix::fs::symlink(
        home.path("outside.sh"),
        project.join("scripts/workroom_setup"),
    )
    .expect("link");
    home.git(&project, &["add", "scripts"]);
    commit(&home, &project, "linked setup");
    let run = create(&home, &project, &[]);
    run.assert_code(3);
    let envelope = run.envelope();
    let name = created_name(&run);
    assert_eq!(envelope["error"]["kind"], "ScriptNotTrusted");
    let message = "script is not trusted on this Mac: scripts/workroom_setup in the workroom is \
                   new, or changed since it was approved. Run the same command in a terminal to \
                   review and approve it";
    assert_eq!(envelope["error"]["message"], message);
    assert_eq!(envelope["script"]["origin"], "workroom");
    assert_eq!(envelope["script"]["text"], "#!/bin/sh\necho outside\n");
    assert_eq!(envelope["created"]["name"], name.as_str());
    assert_eq!(envelope.get("start_commit"), None);
    assert_eq!(
        create_steps(&run.stderr)[3..],
        [
            "script:running".to_string(),
            format!("script:failed:{message}")
        ]
    );
    assert!(config_text(&home).contains(&name));
}

/// SIGTERM, how the app's Cancel reaches the CLI, while the setup script runs: the script's tree
/// is ended, and the create still reports, as `SetupScriptFailed` (exit 5) with the workroom it
/// made, since it exists.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_cancelled_during_setup_still_reports() {
    let home = Home::new("create-cancel");
    let pid_file = home.path("setup.pid");
    let body = format!(
        "echo started\necho $$ > {}\nexec sleep 30\n",
        pid_file.display()
    );
    let project = setup_project(&home, &body, "");
    let digest = {
        let run = create(&home, &project, &[]);
        run.envelope()["script"]["sha256"]
            .as_str()
            .expect("sha256")
            .to_string()
    };
    register(&home, &project, &[("workroom_setup", &digest)]);
    let project_arg = project.to_string_lossy().into_owned();
    let args = ["create", "--json", "--no-editor", "--project", &project_arg];
    let child = spawn_with_env(&home, &args, &[]);
    let script = wait_for_pid(&pid_file);
    // SAFETY: kill has no memory preconditions; the pid is the child this test started.
    unsafe { libc::kill(child.pid, libc::SIGTERM) };
    let run = finish(&args, child);
    run.assert_code(5);
    let envelope = run.envelope();
    assert_eq!(envelope["error"]["kind"], "SetupScriptFailed");
    assert!(envelope["created"]["name"].is_string(), "{envelope}");
    assert_eq!(create_log(&run.stderr, "script"), ["started"]);
    eventually("the setup script outlived the cancel", || {
        !process_alive(script)
    });
}

/// The git the create runs, argument for argument, as Go runs it: a `git` on PATH that records
/// each call before running the real one.
#[test]
#[cfg_attr(
    not(target_os = "macos"),
    ignore = "Mac only: here the Rust binary is MacOnly"
)]
fn create_runs_git_as_go_does() {
    let home = Home::new("create-git-calls");
    let real = String::from_utf8(
        Command::new("sh")
            .args(["-c", "command -v git"])
            .output()
            .expect("find git")
            .stdout,
    )
    .expect("UTF-8");
    let log = home.path("git.log");
    write_file(
        &home.dir,
        "shim/git",
        &format!(
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> {}\nexec {} \"$@\"\n",
            log.display(),
            real.trim()
        ),
        0o755,
    );
    let path = format!(
        "{}:{}",
        home.path("shim").display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let calls = |home: &Home, args: &[&str], name_from: &Run| {
        let text = std::fs::read_to_string(&log).unwrap_or_default();
        let _ = std::fs::remove_file(&log);
        let name = created_name(name_from);
        // A commit's hash differs on every run: each run of 40 hex digits is written `<commit>`.
        let text = normalize_create(home, &name, &text);
        let mut masked = String::new();
        let mut run = String::new();
        // The log ends with a newline, so every run of hex digits ends before it.
        for ch in text.chars() {
            if ch.is_ascii_hexdigit() && !ch.is_ascii_uppercase() {
                run.push(ch);
                continue;
            }
            masked += if run.len() == 40 { "<commit>" } else { &run };
            run.clear();
            masked.push(ch);
        }
        masked + &format!("# {args:?}")
    };
    let project = ahead_create_project(&home);
    let project_arg = project.to_string_lossy().into_owned();
    let mut seen = Vec::new();
    for extra in [
        &[][..],
        &["--start", "local-with-changes"],
        &["--start", "ask"],
    ] {
        if extra == ["--start", "local-with-changes"] {
            write_file(&project, "local.txt", "edited\n", 0o644);
        }
        let mut args = vec!["create", "--json", "--no-editor", "--project", &project_arg];
        args.extend_from_slice(extra);
        let run = run_with_env(&home, &args, &[("PATH", OsStr::new(&path))]);
        let name_from = if run.code == 0 {
            run
        } else {
            Run {
                stdout: "{\"name\":\"calm-river\"}\n".to_string(),
                ..run
            }
        };
        seen.push(calls(&home, extra, &name_from));
    }
    let pin = git_output(&home, &project, &["rev-parse", "origin/main"]);
    let mut args = vec!["create", "--json", "--no-editor", "--project", &project_arg];
    args.extend(["--start", "origin", "--start-commit", pin.trim()]);
    let run = run_with_env(&home, &args, &[("PATH", OsStr::new(&path))]);
    run.assert_code(0);
    seen.push(calls(&home, &["--start-commit"], &run));
    // The name, then where it starts and the work it leaves out, the setup script there, and the
    // worktree; a pinned create fetches nothing and checks its pin is on the start.
    let start = "worktree list --porcelain\nworktree list --porcelain\nremote\nfetch --prune \
                 origin\nremote set-head origin --auto\nrev-parse --verify --quiet \
                 refs/remotes/origin/HEAD^{commit}\nsymbolic-ref --quiet \
                 refs/remotes/origin/HEAD\nrev-parse --verify --quiet refs/heads/main^{commit}\n\
                 rev-list --left-right --count refs/remotes/origin/HEAD...refs/heads/main\n\
                 symbolic-ref --quiet --short HEAD\nstatus --porcelain\n";
    let want = [
        format!(
            "{start}rev-parse --verify --quiet refs/remotes/origin/HEAD^{{commit}}\nls-tree -z \
             refs/remotes/origin/HEAD -- scripts\nworktree add --no-track -b \
             workroom/calm-river /Users/dev/workrooms/calm-river refs/remotes/origin/HEAD\n# []"
        ),
        format!(
            "{start}worktree add --no-track -b workroom/calm-river \
             /Users/dev/workrooms/calm-river refs/heads/main\nrev-parse --verify --quiet \
             HEAD^{{commit}}\nrev-parse --verify --quiet HEAD^{{commit}}\nstash create\nstash \
             apply --quiet <commit>\nls-files -z --others --exclude-standard\n# [\"--start\", \
             \"local-with-changes\"]"
        ),
        format!(
            "{start}rev-parse --verify --quiet refs/remotes/origin/HEAD^{{commit}}\n# \
             [\"--start\", \"ask\"]"
        ),
        "worktree list --porcelain\nworktree list --porcelain\nremote\nrev-parse --verify \
         --quiet refs/remotes/origin/HEAD^{commit}\nmerge-base --is-ancestor <commit>^{commit} \
         refs/remotes/origin/HEAD\nsymbolic-ref --quiet refs/remotes/origin/HEAD\nrev-parse \
         --verify --quiet refs/heads/main^{commit}\nrev-list --left-right --count \
         <commit>...refs/heads/main\nsymbolic-ref --quiet --short HEAD\nstatus --porcelain\n\
         rev-parse --verify --quiet <commit>^{commit}\nls-tree -z <commit> -- scripts\nworktree \
         add --no-track -b workroom/calm-river /Users/dev/workrooms/calm-river <commit>\n# \
         [\"--start-commit\"]"
            .to_string(),
    ];
    assert_eq!(seen, want);
}

// --- the commands only a person may run (#793) ---

/// Checks `run` is `NeedsTheUser` (exit 3) naming `agent`, in an envelope with nothing on stderr,
/// or for a person (`--json` left out) on stderr with nothing on stdout.
fn assert_needs_the_user(run: &Run, agent: &str) {
    run.assert_code(3);
    let message = if run.args.split(' ').any(|arg| arg == "--json") {
        run.assert_quiet_stderr();
        assert_eq!(run.error_kind(), "NeedsTheUser", "`{}`", run.args);
        run.envelope()["error"]["message"]
            .as_str()
            .expect("message")
            .to_string()
    } else {
        run.assert_quiet_stdout();
        run.stderr
            .strip_prefix("Error: ")
            .unwrap_or_else(|| panic!("`{}`: {:?}", run.args, run.stderr))
            .to_string()
    };
    assert!(
        message.contains(&format!("coding agent ({agent})")),
        "{message}"
    );
    assert!(message.contains("Ask the user to "), "{message}");
    assert!(message.contains("in the Workroom app"), "{message}");
    assert!(message.contains("in their own terminal"), "{message}");
}

/// What a run says off the Mac, where `trust`, `delete` and `delete-project` are `MacOnly`.
fn assert_mac_only(run: &Run) {
    run.assert_code(3);
    assert_eq!(run.error_kind(), "MacOnly", "`{}`", run.args);
}

/// Under a coding agent, as its parent or above a shell it started, `trust` approves nothing: with
/// `--json`, the app's `--stdin` form, `--pretend`, or for a person. Its refusal is the same on a
/// host, ahead of `MacOnly`. `trust status` still answers, and without the agent `trust` approves.
#[test]
fn needs_the_user_trust_under_a_coding_agent_approves_nothing() {
    let home = Home::new("needs-the-user-trust");
    let repo = home.repo("repo");
    commit_script(&home, &repo, "workroom_setup", "#!/bin/sh\necho hi\n");
    let project = repo.to_string_lossy().into_owned();
    let setup = b"#!/bin/sh\necho hi\n";
    for (agent, through_a_shell) in [("claude", false), ("codex", true)] {
        let under = |args: &[&str], stdin: Option<&[u8]>| {
            home.run_under_agent(agent, through_a_shell, &home.dir, args, stdin)
        };
        for args in [
            &["trust", "--json", "--project", &project][..],
            &["trust", "--project", &project],
            &["trust", "--pretend", "--json", "--project", &project],
        ] {
            assert_needs_the_user(&under(args, None), agent);
        }
        // The app's own call, the bytes on stdin.
        let stdin = [
            "trust",
            "--json",
            "--project",
            &project,
            "--stdin",
            "workroom_setup",
        ];
        assert_needs_the_user(&under(&stdin, Some(setup)), agent);
        assert!(!home.config_path().exists(), "{agent}: trust wrote config");

        let status = under(&["trust", "status", "--json", "--project", &project], None);
        if cfg!(target_os = "macos") {
            status.assert_code(1).assert_quiet_stderr();
            assert_eq!(status.envelope()["trusted"], false);
        } else {
            assert_mac_only(&status);
        }

        // A create that would run the unapproved script approves nothing and makes nothing, and
        // says to ask the user or create without it.
        let create = ["create", "--json", "--no-editor", "--project", &project];
        let created = under(&create, None);
        if cfg!(target_os = "macos") {
            created.assert_code(3);
            assert_eq!(created.error_kind(), "NeedsTheUser", "{}", created.stdout);
            let message = created.envelope()["error"]["message"].to_string();
            assert!(
                message.contains(&format!("coding agent ({agent})")),
                "{message}"
            );
            assert!(message.contains("scripts/workroom_setup"), "{message}");
            assert!(message.contains("--skip-setup"), "{message}");
            assert!(!config_text(&home).contains("trusted_scripts"), "{agent}");
            // The workrooms folder a create may make first, with no workroom in it.
            assert_eq!(
                std::fs::read_dir(home.path("workrooms")).map_or(0, |dir| dir.count()),
                0,
                "{agent}: a create made a workroom"
            );
        } else {
            assert_mac_only(&created);
        }
    }

    let run = home.run(&home.dir, &["trust", "--json", "--project", &project]);
    if cfg!(target_os = "macos") {
        run.assert_code(0).assert_quiet_stderr();
        assert_eq!(run.envelope()["scripts"][0]["sha256"], SHA_HI);
        assert!(
            config_text(&home).contains(SHA_HI),
            "{}",
            config_text(&home)
        );
    } else {
        assert_mac_only(&run);
    }
}

/// Under a coding agent `delete` and `delete-project` delete nothing, in the app's own forms
/// (`--json --confirm`) and a person's, and run no teardown; on a host too, ahead of `MacOnly`.
/// Their dry runs (`--pretend`), read-only commands and `create --skip-setup` still run. Without
/// the agent the app's forms delete, as before.
#[test]
fn needs_the_user_delete_and_delete_project_under_a_coding_agent_delete_nothing() {
    let home = Home::new("needs-the-user-delete");
    let project = project_with_workroom(&home, "echo stopping\n", STOPPING_SHA256);
    let project_arg = project.to_string_lossy().into_owned();
    let p = project_arg.as_str();
    let before = config_text(&home);
    let app_delete = delete_args(p, &[]);
    let skip_teardown = delete_args(p, &["--skip-teardown"]);
    let pretend = delete_args(p, &["--pretend"]);
    let app_delete_project = ["delete-project", p, "--json", "--confirm", p];
    for (agent, through_a_shell) in [("claude", false), ("codex", true)] {
        let under =
            |args: &[&str]| home.run_under_agent(agent, through_a_shell, &project, args, None);
        for args in [
            &app_delete[..],
            &skip_teardown[..],
            &["delete", "calm-river", "--confirm", "calm-river"],
            &["d", "calm-river"],
            &app_delete_project,
            &["delete-project", p, "--json", "--confirm", p, "--from-disk"],
            &[
                "delete-project",
                p,
                "--json",
                "--confirm",
                p,
                "--with-workrooms",
            ],
        ] {
            assert_needs_the_user(&under(args), agent);
            assert_eq!(config_text(&home), before, "{agent}: {args:?}");
            assert!(home.path("workrooms/calm-river/.git").exists(), "{args:?}");
        }

        // `delete --pretend` changes nothing, so an agent may show the user what would go.
        let dry_run = under(&pretend);
        if cfg!(target_os = "macos") {
            dry_run.assert_code(0).assert_quiet_stderr();
            assert_eq!(dry_run.envelope()["name"], "calm-river");
        } else {
            assert_mac_only(&dry_run);
        }
        assert_eq!(config_text(&home), before, "{agent}: --pretend");
        assert!(home.path("workrooms/calm-river/.git").exists());

        // Nor does `delete-project --pretend`, in any mode (#798): it runs, and no delete under
        // it reaches the refusal behind the command's own (`Config::remove_project`).
        for mode in [None, Some("--with-workrooms"), Some("--from-disk")] {
            let mut args = vec!["delete-project", p, "--json", "--confirm", p, "--pretend"];
            args.extend(mode);
            let dry_run = under(&args);
            if cfg!(target_os = "macos") {
                dry_run.assert_code(0).assert_quiet_stderr();
                assert_eq!(dry_run.envelope()["path"], p, "{mode:?}");
            } else {
                assert_mac_only(&dry_run);
            }
            assert_eq!(config_text(&home), before, "{agent}: {mode:?}");
            assert!(home.path("workrooms/calm-river/.git").exists(), "{mode:?}");
        }

        let list = under(&["list", "--json"]);
        if cfg!(target_os = "macos") {
            list.assert_code(0).assert_quiet_stderr();
            assert_eq!(list.envelope()["ok"], true);
        } else {
            assert_mac_only(&list);
        }
        let version = under(&["version", "--json"]);
        version.assert_code(0).assert_quiet_stderr();
    }

    // A create that runs no setup script makes a workroom under a coding agent as anywhere.
    let created = home.run_under_agent(
        "claude",
        true,
        &home.dir,
        &[
            "create",
            "--json",
            "--no-editor",
            "--project",
            p,
            "--skip-setup",
        ],
        None,
    );
    if cfg!(target_os = "macos") {
        created.assert_code(0);
        assert_eq!(created.envelope()["ok"], true, "{}", created.stdout);
    } else {
        assert_mac_only(&created);
    }

    let deleted = home.run(&project, &app_delete);
    let dropped = home.run(&home.dir, &app_delete_project);
    if cfg!(target_os = "macos") {
        deleted.assert_code(0);
        assert_eq!(deleted.envelope()["name"], "calm-river");
        assert!(!home.path("workrooms/calm-river").exists());
        dropped.assert_code(0).assert_quiet_stderr();
        assert!(!config_text(&home).contains(p), "{}", config_text(&home));
    } else {
        assert_mac_only(&deleted);
        assert_mac_only(&dropped);
    }
}

// --- completion ---

/// The variables a run adds to its environment, by name.
type Env = &'static [(&'static str, &'static str)];

/// The command lines `completion-protocol.txt` records, each with the environment it adds: what a
/// cobra completion script asks on a Tab (`__complete <args…> <word>`, or `__completeNoDesc`). They
/// cover the top level, a partial word, each command with subcommands (`base`, `host` and `trust`,
/// hidden `host` included), the flags (inherited, local, shorthand, hidden, required, already set,
/// after `--`, taking a value), `help` and `completion` themselves, and the errors.
const COMPLETION_CASES: &[(Env, &[&str])] = &[
    (&[], &["__complete", ""]),
    (&[], &["__completeNoDesc", ""]),
    (&[], &["__complete", "b"]),
    (&[], &["__complete", "co"]),
    (&[], &["__complete", "h"]),
    (&[], &["__complete", "base", ""]),
    (&[], &["__completeNoDesc", "base", ""]),
    (&[], &["__complete", "base", "x"]),
    (&[], &["__complete", "base", "--"]),
    (&[], &["__complete", "base", "set", "--"]),
    (&[], &["__complete", "base", "set", ""]),
    (&[], &["__complete", "base", "set", "main", "--"]),
    (&[], &["__complete", "base", "set", "--global", "--"]),
    (&[], &["__complete", "base", "--global", ""]),
    (&[], &["__complete", "base", "--global", "set", ""]),
    (&[], &["__complete", "base", "--global=true", "set", ""]),
    (&[], &["__complete", "base", "-h", "set", ""]),
    (&[], &["__complete", "host", ""]),
    (&[], &["__complete", "host", "set", "--"]),
    (&[], &["__complete", "host", "set", ""]),
    (&[], &["__complete", "trust", ""]),
    (&[], &["__complete", "trust", "-"]),
    (&[], &["__complete", "trust", "status", ""]),
    (&[], &["__complete", "trust", "status", "-"]),
    (&[], &["__complete", "untrust", "--"]),
    (&[], &["__complete", "-"]),
    (&[], &["__complete", "-p", ""]),
    (&[], &["__complete", "--json", ""]),
    (&[], &["__complete", "--", ""]),
    (&[], &["__complete", "-h", ""]),
    (&[], &["__complete", "-h", "bogus", ""]),
    (&[], &["__complete", "list", "-"]),
    (&[], &["__complete", "list", "--json", "-"]),
    (&[], &["__complete", "list", "-p", "-"]),
    (&[], &["__complete", "list", "-vp", "-"]),
    (&[], &["__complete", "list", "--warnings=none", "--"]),
    (&[], &["__complete", "list", "--warnings"]),
    (&[], &["__complete", "list", "--warnings", ""]),
    (&[], &["__complete", "list", "--project="]),
    (&[], &["__complete", "list", "--project", "x", ""]),
    (&[], &["__complete", "list", "--project", "x", "--project"]),
    (&[], &["__complete", "list", "--help", ""]),
    (&[], &["__complete", "list", "x", ""]),
    (&[], &["__complete", "list", "--", ""]),
    (&[], &["__complete", "list", "--", "-"]),
    (&[], &["__complete", "list", "--", "--bogus", ""]),
    (&[], &["__complete", "list", "-x"]),
    (&[], &["__complete", "list", "-p=1", ""]),
    (&[], &["__complete", "ls", "--"]),
    (&[], &["__complete", "c", "--"]),
    (&[], &["__complete", "d", "-"]),
    (&[], &["__complete", "create", "--start", ""]),
    (&[], &["__complete", "create", "--start="]),
    (&[], &["__complete", "delete", ""]),
    (&[], &["__complete", "delete", "--confirm"]),
    (&[], &["__complete", "delete-project", "-"]),
    (&[], &["__complete", "add-project", "--"]),
    (&[], &["__complete", "claim-provisioned", ""]),
    (&[], &["__complete", "claim-provisioned", "-"]),
    (&[], &["__complete", "claim-provisioned", "--from", "x", ""]),
    (&[], &["__complete", "include-archive", ""]),
    (
        &[],
        &["__complete", "include-archive", "--output", "x", "--"],
    ),
    (&[], &["__complete", "update", "-"]),
    (&[], &["__complete", "update", "-c"]),
    (&[], &["__complete", "update", "-c", "-"]),
    (&[], &["__complete", "update", "--check=false", "-"]),
    (&[], &["__complete", "update", "-c="]),
    (&[], &["__complete", "version", ""]),
    (&[], &["__complete", "version", "-"]),
    (&[], &["__complete", "help", ""]),
    (&[], &["__complete", "help", "b"]),
    (&[], &["__complete", "help", "base", ""]),
    (&[], &["__complete", "help", "base", "set", ""]),
    (&[], &["__complete", "help", "bogus", ""]),
    (&[], &["__complete", "help", "-"]),
    (&[], &["__complete", "completion", ""]),
    (&[], &["__complete", "completion", "-"]),
    (&[], &["__complete", "completion", "zsh", ""]),
    (&[], &["__complete", "completion", "zsh", "-"]),
    (
        &[],
        &["__complete", "completion", "zsh", "--no-descriptions", "-"],
    ),
    (&[], &["__complete", "completion", "bash", "x", ""]),
    (&[], &["__complete", "bogus", ""]),
    (&[], &["__complete", "bogus", "x", ""]),
    (&[], &["__complete", "", ""]),
    (&[], &["__complete", "list", "--bogus", ""]),
    (&[], &["__complete", "list", "--bogus=x"]),
    (&[], &["__complete", "--pretend=x", ""]),
    (&[], &["--json", "__complete", ""]),
    (&[], &["__complete"]),
    (
        &[("WORKROOM_COMPLETION_DESCRIPTIONS", "false")],
        &["__complete", "b"],
    ),
    (
        &[("WORKROOM_COMPLETION_DESCRIPTIONS", "bogus")],
        &["__complete", "b"],
    ),
    (
        &[("COBRA_COMPLETION_DESCRIPTIONS", "0")],
        &["__complete", "b"],
    ),
    (
        &[
            ("WORKROOM_COMPLETION_DESCRIPTIONS", "true"),
            ("COBRA_COMPLETION_DESCRIPTIONS", "false"),
        ],
        &["__complete", "b"],
    ),
];

/// `arg` as a shell would need it written, for the transcript.
fn shell_word(arg: &str) -> String {
    let plain = !arg.is_empty()
        && arg
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "_-=./".contains(c));
    if plain {
        arg.to_string()
    } else {
        format!("'{}'", arg.replace('\'', r"'\''"))
    }
}

/// The commands the Rust CLI has and Go's doesn't: `api` (#685), `capture` (#686), `close`
/// (#693), `command` (#691), `events` (#687), `new` (#693), `prompt` (#692), `run-control` (#693),
/// `send` (#689), `sessions` (#683), `wait` (#690) and `open` (#906), born in Rust for the
/// terminal API.
/// Completion offers each beside Go's commands, wherever it lists them (`''`, `help ''`, after a
/// global flag), which Go's cobra, who wrote the golden, never did.
const RUST_ONLY_COMMANDS: &[&str] = &[
    "api",
    "capture",
    "close",
    "command",
    "daemon",
    "events",
    "new",
    "open",
    "prompt",
    "run-control",
    "send",
    "sessions",
    "wait",
];

/// `stdout` without the candidates `RUST_ONLY_COMMANDS` name, with or without a description, so
/// the Rust binary matches the transcript Go wrote in all else. Against Go it changes nothing.
fn without_rust_only_commands(stdout: &str) -> String {
    stdout
        .split_inclusive('\n')
        .filter(|line| {
            let candidate = line.trim_end_matches('\n').split('\t').next();
            !candidate.is_some_and(|word| RUST_ONLY_COMMANDS.contains(&word))
        })
        .collect()
}

/// Every case of `COMPLETION_CASES`, as Go's cobra answers them: each command line, then its
/// stdout, its stderr and its exit code. The golden was written from the Go CLI, so this holds the
/// binary under test to cobra's protocol byte for byte, which every script a user saved from the
/// Go CLI speaks, but for the candidates of `RUST_ONLY_COMMANDS`.
#[test]
fn completion_protocol_matches_the_golden() {
    let home = Home::new("completion-protocol");
    let mut transcript = String::new();
    for (env, args) in COMPLETION_CASES {
        let output = home
            .command(binary(), &home.dir)
            .envs(env.iter().copied())
            .args(*args)
            .output()
            .expect("run");
        let line: Vec<String> = env
            .iter()
            .map(|(name, value)| format!("{name}={}", shell_word(value)))
            .chain(std::iter::once("workroom".to_string()))
            .chain(args.iter().map(|arg| shell_word(arg)))
            .collect();
        transcript += &format!(
            "$ {}\n{}--- stderr\n{}--- exit {}\n\n",
            line.join(" "),
            without_rust_only_commands(&String::from_utf8(output.stdout).expect("stdout is UTF-8")),
            String::from_utf8(output.stderr).expect("stderr is UTF-8"),
            output.status.code().expect("exited")
        );
    }
    // Recorded from the Go CLI, so never rewritten by a run against Rust.
    check_golden(Owner::Frozen, "completion-protocol.txt", &transcript);
}

/// `completion` is one of `--help`'s commands, and runs anywhere, so it is not marked Mac-only.
#[test]
fn completion_is_in_help_and_not_mac_only() {
    let home = Home::new("completion-help");
    let run = home.run(&home.dir, &["--help"]);
    run.assert_code(0).assert_quiet_stderr();
    assert!(
        run.stdout.contains(
            "\n  completion        Generate the autocompletion script for the specified shell\n"
        ),
        "{}",
        run.stdout
    );
}

/// The shells `completion` writes a script for, each with the Go-generated script kept as a
/// fixture in `testdata/contracts/completion/`.
const COMPLETION_SHELLS: &[(&str, &str)] = &[
    ("bash", "workroom.bash"),
    ("zsh", "_workroom"),
    ("fish", "workroom.fish"),
    ("powershell", "workroom.ps1"),
];

/// `completion <shell>` writes the script the Go CLI wrote, and `--no-descriptions` the same one
/// asking `__completeNoDesc`, so a script saved from either binary is the other's. `completion`
/// alone is its help; an extra argument is a usage error.
#[test]
fn completion_writes_each_shells_script_as_go_does() {
    let home = Home::new("completion-scripts");
    for (shell, fixture) in COMPLETION_SHELLS {
        let run = home.run(&home.dir, &["completion", shell]);
        run.assert_code(0).assert_quiet_stderr();
        let file = format!("completion/{fixture}");
        check_golden(Owner::Frozen, &file, &run.stdout);
        let want = std::fs::read_to_string(golden_path(&file)).expect("read fixture");
        assert_eq!(want.matches(" __complete ").count(), 1, "{file}");
        let bare = home.run(&home.dir, &["completion", shell, "--no-descriptions"]);
        bare.assert_code(0).assert_quiet_stderr();
        assert_eq!(
            bare.stdout,
            want.replacen(" __complete ", " __completeNoDesc ", 1),
            "{shell} --no-descriptions"
        );
    }
    let help = home.run(&home.dir, &["completion"]);
    help.assert_code(0).assert_quiet_stderr();
    assert!(
        help.stdout
            .contains("  zsh         Generate the autocompletion script for zsh\n"),
        "{}",
        help.stdout
    );
    let extra = home.run(&home.dir, &["completion", "zsh", "extra"]);
    extra.assert_code(1);
    assert_eq!(extra.stdout, "");
    assert_eq!(
        extra.stderr,
        "Error: unknown command \"extra\" for \"workroom completion zsh\"\n"
    );
}

/// The shell `name` on PATH, or None (with a note that the test skips it) when it isn't installed.
fn installed_shell(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    let found = std::env::split_paths(&path)
        .map(|dir| dir.join(name))
        .find(|shell| shell.is_file());
    if found.is_none() {
        eprintln!("skipped {name}: not installed");
    }
    found
}

/// What `shell` offers for the command line `workroom b` once it has sourced `script`, one
/// candidate per line as the shell holds them (a description may follow the word), with the
/// binary under test as the `workroom` on PATH. None when the shell isn't installed.
///
/// bash's script wants the bash-completion package's `_init_completion`, which macOS's bash 3.2
/// lacks, so the harness defines one from `COMP_WORDS`; and `compopt`, a builtin from bash 4 that
/// works only inside a real completion, is a no-op function, so bash 3.2 and 5 take the same path
/// through the script. zsh's script runs inside zsh's completion
/// system, so `compdef` and `_describe` (which would hand the candidates to the line editor) are
/// stubbed to print them. fish completes a command line itself, with `complete -C`.
fn complete_b(home: &Home, shell: &str, script: &Path) -> Option<String> {
    let program = installed_shell(shell)?;
    let bin = home.path("bin");
    if !bin.exists() {
        std::fs::create_dir(&bin).expect("create bin");
        std::os::unix::fs::symlink(binary(), bin.join("workroom")).expect("link workroom");
    }
    let harness = match shell {
        "bash" => {
            r#"compopt() { :; }
_init_completion() {
    COMPREPLY=()
    cur=${COMP_WORDS[COMP_CWORD]}
    prev=${COMP_WORDS[COMP_CWORD-1]}
    words=("${COMP_WORDS[@]}")
    cword=$COMP_CWORD
}
source "$1"
COMP_WORDS=(workroom b)
COMP_CWORD=1
COMP_LINE="workroom b"
COMP_POINT=${#COMP_LINE}
__start_workroom
printf '%s\n' "${COMPREPLY[@]}"
"#
        }
        "zsh" => {
            r#"compdef() { : }
_describe() {
    [[ $1 == -V ]] && shift
    print -rl -- "${(@P)2}"
}
source "$1"
words=(workroom b)
CURRENT=2
_workroom
"#
        }
        "fish" => "source $argv[1]\ncomplete -C 'workroom b'\n",
        _ => unreachable!("no harness for {shell}"),
    };
    let harness_path = home.path(&format!("harness.{shell}"));
    std::fs::write(&harness_path, harness).expect("write harness");
    let mut search = vec![bin];
    search.extend(std::env::split_paths(
        &std::env::var_os("PATH").unwrap_or_default(),
    ));
    let mut command = home.command(&program, &home.dir);
    command.env("PATH", std::env::join_paths(search).expect("PATH"));
    match shell {
        "bash" => command.args(["--norc", "--noprofile"]),
        "zsh" => command.arg("-f"),
        _ => command.arg("--no-config"),
    };
    let output = command
        .arg(&harness_path)
        .arg(script)
        .output()
        .expect("run the shell");
    assert!(
        output.status.success(),
        "{shell} harness failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    Some(String::from_utf8(output.stdout).expect("UTF-8"))
}

/// Whether `offered` (what `complete_b` printed) offers `base`: a line that is the word, or the
/// word then the shell's description separator.
fn offers_base(offered: &str) -> bool {
    offered
        .lines()
        .any(|line| line == "base" || line.starts_with("base:") || line.starts_with("base\t"))
}

/// The script `completion <shell>` writes, sourced in that shell, completes `workroom b` to `base`
/// by asking the binary, with descriptions and without. Each shell that isn't installed is skipped.
#[test]
fn completion_scripts_complete_in_their_shells() {
    let home = Home::new("completion-shells");
    for shell in ["bash", "zsh", "fish"] {
        for flags in [&[][..], &["--no-descriptions"]] {
            let run = home.run(&home.dir, &[&["completion", shell][..], flags].concat());
            run.assert_code(0).assert_quiet_stderr();
            let script = home.path(&format!("script.{shell}"));
            std::fs::write(&script, &run.stdout).expect("write script");
            let Some(offered) = complete_b(&home, shell, &script) else {
                break;
            };
            assert!(
                offers_base(&offered),
                "{shell} {flags:?} offered {offered:?}"
            );
        }
    }
}

/// A script saved from the Go CLI keeps working once this binary is `workroom`: each sourceable
/// shell's fixture completes `workroom b` to `base` against the binary under test.
#[test]
fn completion_a_go_generated_script_completes_against_the_binary() {
    let home = Home::new("completion-go-script");
    for (shell, fixture) in &COMPLETION_SHELLS[..3] {
        let script = golden_path(&format!("completion/{fixture}"));
        if let Some(offered) = complete_b(&home, shell, &script) {
            assert!(offers_base(&offered), "{shell} offered {offered:?}");
        }
    }
}
