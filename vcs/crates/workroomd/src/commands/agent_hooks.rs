//! `workroom agent-hooks install|remove|status` (#768, #769, hidden): Workroom's hooks for Claude
//! Code and Codex (ADR 0084), one plugin both programs install with their own plugin commands, and
//! its extension for pi and oh-my-pi (below), one package both install with theirs. The
//! app runs it on the Mac while Settings ▸ Labs ▸ Agents has the hooks installed, and each host's
//! bootstrap on that host, so one implementation decides what is Workroom's everywhere.
//!
//! **The plugin folder.** `~/.local/share/workroom/agent-plugin` (`FOLDER`), the same for a stable,
//! a Nightly and a Dev build and on a host, which all write the same bytes (`FILES`), so none of
//! them moves the others' marketplace. It is not the app's Application Support folder, which is
//! named for each channel, and it is under the home on macOS and Linux alike, as the records of
//! `skill` and `resume-hook` are (`~/.local/state/workroom`). `XDG_DATA_HOME` is not read: the app,
//! a terminal and a host's bootstrap must all name the one folder whatever their environment says.
//! It is a marketplace (`.claude-plugin/marketplace.json`, named `workroom`) whose one plugin,
//! `workroom-hooks`, is the folder itself: Claude Code reads `.claude-plugin/plugin.json` and
//! `hooks/hooks.json`; Codex reads `.codex-plugin/plugin.json`, whose `hooks` names
//! `hooks/codex.json`. Claude reads it in place, so it stays there while installed; Codex copies it
//! and trusts its hooks by a hash of every file in it, so the bytes never change between builds
//! (the frozen-hash test) and nothing else is ever written into it: each file is staged beside the
//! folder and renamed in, and a file that already holds its bytes is not written.
//!
//! **The extension folder.** `~/.local/share/workroom/pi-extension` (`EXTENSION_FOLDER`), a folder
//! of its own so that nothing of it changes the plugin folder's hash. It is a pi package
//! (`package.json`, named `workroom-agent-extension`) whose `pi.extensions` names `pi.ts` and
//! whose `omp.extensions` names `omp.ts`; both load `workroom.ts`, which writes each of the
//! program's events as a Claude Code hook's input and runs `workroom hook pi` or `workroom hook
//! omp` with it, from the pane's daemon's bin folder as the hooks do. An approval oh-my-pi asks
//! the user for is written as a permission request, which that command holds until Workroom
//! answers; pi asks for none. Both read the folder in
//! place, as Claude does the plugin's. pi installs it with `pi install <folder>`, which records
//! the path in the agent folder's `settings.json`, lists it with `pi list` and removes it with
//! `pi remove <folder>`; oh-my-pi with `omp plugin install <folder>`, which links it under its
//! plugins folder, `omp plugin list --json` and `omp plugin uninstall workroom-agent-extension`.
//! A profile is each one's agent folder: `PI_CODING_AGENT_DIR`'s, which both read, else
//! `~/.pi/agent` and `~/.omp/agent`. An oh-my-pi plugin of that name from anywhere else is not
//! Workroom's, and a plugin or a Pi extension the user turned off stays off. The extension is
//! written only for a ready profile. Its files can change between builds, so the record keeps
//! their hashes. An install or removal checks the whole package first and leaves it alone if
//! anything there isn't ours. The rest of this applies to both folders.
//!
//! **Every hook is one fixed command** (`HOOK_COMMAND`): `/bin/sh -c`, since Codex runs a hook with
//! the user's own shell (`$SHELL -lc`), which may not be a POSIX one. It runs `workroom hook
//! claude` or `workroom hook codex` from the pane's daemon's bin folder (`WORKROOM_BIN_DIR`), else
//! the `workroom` on PATH, and passes its output on only when it succeeds, so a `workroom` from
//! before `hook`, or none at all, prints nothing and every hook exits 0.
//!
//! **Installing** runs, in each Claude profile (`CLAUDE_CONFIG_DIR`'s, the default `~/.claude`,
//! and each one recorded), `claude plugin marketplace add <folder> --scope user` and `claude plugin
//! install workroom-hooks@workroom --scope user`, and in Codex's home (`CODEX_HOME`, else
//! `~/.codex`) `codex plugin marketplace add <folder>` and `codex plugin add
//! workroom-hooks@workroom`. Those programs record the plugin in their own config; Workroom never
//! writes those files. What is there is read first, with each program's `list --json`: a plugin
//! already installed from the folder is left as it is, one the user turned off stays off, and a
//! marketplace named `workroom` from anywhere else is not Workroom's, so it is reported and left.
//! A profile whose folder isn't there, or a program not on PATH, gets nothing.
//!
//! **Removing** runs `claude plugin marketplace remove workroom` in each profile, which uninstalls
//! the plugin too, and `codex plugin remove workroom-hooks@workroom` then `codex plugin marketplace
//! remove workroom`, only where the marketplace is the folder. Then, when no profile is left to
//! remove it from, it takes the folder away: each of `FILES` only while it still holds Workroom's
//! bytes, then each folder with `rmdir`, so anything else in it is kept. Every profile installed
//! into is recorded (`RECORD`), so a removal finds one a variable no longer names. A recorded
//! profile a removal couldn't reach stays recorded, and keeps the folder: one whose command failed,
//! and one whose program wasn't found while its folder is still there (a login shell that timed
//! out, or a PATH only the user's own shell sets), since Claude still names the marketplace and
//! Codex still runs its copy. A profile whose folder is gone has nothing left to remove. Each profile
//! a removal keeps says so with `"kept": true` (written only when true), whatever its state, so a
//! caller never takes a kept `program-missing` profile for one with nothing in it.
//!
//! **Owners.** A stable, a Nightly and a Dev app share the folder and the record, each with its own
//! Labs setting, so the record keeps who wants the plugin (`--owner`, the app's bundle id; on a
//! host, the connecting app's): `install` adds its owner (`cli` when none is given), and `remove
//! --owner` takes its own away and uninstalls only when no owner is left. `remove --all` (or
//! `remove` with no owner) uninstalls whoever wants it: the user's "remove everywhere". Every
//! install and removal holds an exclusive `flock` on `LOCK`, beside the record, for the whole run,
//! so two channels never interleave; the lock file is never deleted. A removal with no record
//! (or an empty one) and no folder has nothing of Workroom's to find, so it runs nothing and
//! takes no lock: a host connect asks for one for every user who never turned the hooks on.
//!
//! **Status** says, for each profile, `installed`, `not-installed`, `program-missing` or `failed`
//! with why, and the owners, and changes nothing. A Claude profile is installed only while the
//! folder is whole, since Claude reads it in place; Codex runs its own copy, so its state is
//! Codex's alone.
//!
//! **Time.** Every command has `STEP_TIMEOUT`, and the whole run, from the login shell's read and
//! the wait for the lock to the last command, `OVERALL_TIMEOUT`: a step it would overrun is cut
//! short, and each one after that is reported `failed: timed out` without running, while the
//! record is still written. `DaemonBootstrap.agentHooksTimeout` (300 s) waits on a host's run, so
//! it stays above `OVERALL_TIMEOUT` (240 s); change them together.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::kind::CliError;
use super::skill::{Places, given_home, nanos, write_record_file};
use super::{Args, Context, Flag, Outcome};
use crate::terminal::program_status::agent::Program;
use crate::util::{FlockWait, flock_until, sha256_hex};

/// The plugin folder, under the home (module doc).
pub(super) const FOLDER: &str = ".local/share/workroom/agent-plugin";

/// Where under the home the profiles the plugin went into are recorded.
pub(super) const RECORD: &str = ".local/state/workroom/agent-hooks.json";

/// The lock every install and removal holds, beside the record (module doc). Never deleted.
pub(super) const LOCK: &str = ".local/state/workroom/agent-hooks.json.lock";

/// The owner an `install` given none records: someone at a terminal.
pub(super) const CLI_OWNER: &str = "cli";

/// The marketplace's name in `.claude-plugin/marketplace.json`.
const MARKETPLACE: &str = "workroom";

/// The plugin, as both programs name it.
const PLUGIN: &str = "workroom-hooks@workroom";

/// The plugin folder's files, by their path in it. Frozen: Codex trusts the hooks by a hash of
/// every file, so any change makes every user review them again (`the_plugin_folder_is_frozen`).
pub(super) const FILES: &[(&str, &str)] = &[
    (
        ".claude-plugin/marketplace.json",
        include_str!("../../agent-plugin/.claude-plugin/marketplace.json"),
    ),
    (
        ".claude-plugin/plugin.json",
        include_str!("../../agent-plugin/.claude-plugin/plugin.json"),
    ),
    (
        ".codex-plugin/plugin.json",
        include_str!("../../agent-plugin/.codex-plugin/plugin.json"),
    ),
    (
        "hooks/codex.json",
        include_str!("../../agent-plugin/hooks/codex.json"),
    ),
    (
        "hooks/hooks.json",
        include_str!("../../agent-plugin/hooks/hooks.json"),
    ),
];

/// The folders in the plugin folder, innermost first, as a removal takes them away.
const SUBFOLDERS: &[&str] = &[".claude-plugin", ".codex-plugin", "hooks"];

/// The extension's folder, under the home (module doc): a pi package, which pi and oh-my-pi each
/// install by its path and read in place. Apart from the plugin folder, whose bytes Codex's trust
/// freezes.
pub(super) const EXTENSION_FOLDER: &str = ".local/share/workroom/pi-extension";

/// The extension's package name (`package.json`), as oh-my-pi lists and uninstalls it.
const EXTENSION: &str = "workroom-agent-extension";

/// The extension folder's files, by their path in it; it has no folders of its own.
pub(super) const EXTENSION_FILES: &[(&str, &str)] = &[
    (
        "package.json",
        include_str!("../../pi-extension/package.json"),
    ),
    ("pi.ts", include_str!("../../pi-extension/pi.ts")),
    ("omp.ts", include_str!("../../pi-extension/omp.ts")),
    (
        "workroom.ts",
        include_str!("../../pi-extension/workroom.ts"),
    ),
];

/// What a program installs from: the plugin folder Claude Code and Codex share, or the extension
/// folder pi and oh-my-pi share.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kit {
    Plugin,
    Extension,
}

impl Kit {
    const ALL: [Kit; 2] = [Kit::Plugin, Kit::Extension];

    fn of(agent: Program) -> Kit {
        if agent.extends() {
            Kit::Extension
        } else {
            Kit::Plugin
        }
    }

    /// Its folder, under the home.
    fn folder(self) -> &'static str {
        match self {
            Kit::Plugin => FOLDER,
            Kit::Extension => EXTENSION_FOLDER,
        }
    }
}

/// Every hook's command, with the program's name for `{program}`. `sh -c` runs it whatever shell
/// the program uses; its output is passed on only when `workroom hook` succeeds (module doc). The
/// hooks files hold it; the tests check every entry is it.
#[cfg(test)]
pub(super) const HOOK_COMMAND: &str = "/bin/sh -c 'w=\"$WORKROOM_BIN_DIR/workroom\"; \
     [ -f \"$w\" ] && [ -x \"$w\" ] || w=workroom; o=$(\"$w\" hook {program} 2>/dev/null) && printf %s \"$o\"; true'";

/// The longest one `claude` or `codex` command may take before it is ended and the profile
/// reported failed.
const STEP_TIMEOUT: Duration = Duration::from_secs(60);

/// The longest a whole run may take, from the login shell's read to its last command (module
/// doc). `DaemonBootstrap.agentHooksTimeout` (300 s) stays above it.
pub(super) const OVERALL_TIMEOUT: Duration = Duration::from_secs(240);

/// Why a step the overall time ran out on failed.
const TIMED_OUT: &str = "timed out";

/// The most of a command's output kept.
const OUTPUT_LIMIT: usize = 4 << 20;

/// Read the variables and PATH from the login environment, as a host's bootstrap asks, rather
/// than this process's.
const LOGIN_ENVIRONMENT: Flag = Flag {
    name: "login-environment",
    usage: "Read PATH, CLAUDE_CONFIG_DIR, CODEX_HOME and PI_CODING_AGENT_DIR from the login \
            shell's environment",
    hidden: true,
    ..Flag::BOOL
};

const OWNER: Flag = Flag {
    name: "owner",
    usage: "Who wants the plugin, as the app's bundle id: install adds it (cli when not given), \
            remove takes it away and uninstalls only when no owner is left",
    hidden: true,
    ..Flag::VALUE
};

pub(super) const INSTALL_FLAGS: &[Flag] = &[LOGIN_ENVIRONMENT, OWNER];

pub(super) const REMOVE_FLAGS: &[Flag] = &[
    LOGIN_ENVIRONMENT,
    OWNER,
    Flag {
        name: "all",
        usage: "Uninstall whoever wants it, as remove without --owner does",
        hidden: true,
        ..Flag::BOOL
    },
];

pub(super) const STATUS_FLAGS: &[Flag] = &[LOGIN_ENVIRONMENT];

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Install,
    Remove,
    Status,
}

/// Whose removal it is: one owner's, or everyone's (`--all`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Who {
    Owner(String),
    All,
}

pub(super) fn run(context: &Context, args: &Args) -> Outcome {
    let deadline = Instant::now() + OVERALL_TIMEOUT;
    let (name, action) = match args.positional.as_slice() {
        [action] if action == "install" => ("agent-hooks install", Action::Install),
        [action] if action == "remove" => ("agent-hooks remove", Action::Remove),
        [action] if action == "status" => ("agent-hooks status", Action::Status),
        _ => {
            return Outcome::Usage(CliError::internal(
                "`workroom agent-hooks` takes install, remove or status",
            ));
        }
    };
    let owner = args.value("owner").map(str::trim);
    if owner == Some("") {
        return Outcome::Usage(CliError::internal("--owner needs a name"));
    }
    if owner.is_some() && args.is_set("all") {
        return Outcome::Usage(CliError::internal(
            "--owner and --all can't both be given: --all removes it for every owner",
        ));
    }
    let Some(home) = given_home(context) else {
        return Outcome::FailedIn(
            name,
            CliError::internal("HOME is not set to a folder, so no coding agent can be found"),
        );
    };
    let ran = if action == Action::Remove && nothing_to_remove(&home) {
        // Before the login shell's read too: this is every connect of a user without the hooks.
        Ran::default()
    } else {
        let mut env: BTreeMap<String, String> = if args.is_set("login-environment") {
            super::skill::login_environment(context, &home)
        } else {
            std::env::vars().collect()
        };
        env.insert("HOME".into(), home.to_string_lossy().into_owned());
        let machine = Machine {
            home: home.clone(),
            env,
            timeout: STEP_TIMEOUT,
            deadline,
        };
        match action {
            Action::Install => install(&machine, owner.unwrap_or(CLI_OWNER)),
            Action::Remove => remove(
                &machine,
                &owner.map_or(Who::All, |owner| Who::Owner(owner.into())),
            ),
            Action::Status => status(&machine),
        }
    };
    let payload = Payload {
        folder: home.join(FOLDER).to_string_lossy().into_owned(),
        profiles: ran.profiles,
        owners: ran.owners,
    };
    if context.json {
        return Outcome::Success(super::envelope::success(name, &payload));
    }
    let mut text: String = payload
        .profiles
        .iter()
        .map(|profile| {
            let said = match profile.state {
                State::Installed if profile.changed => "installed",
                State::Installed => "already installed",
                State::NotInstalled if profile.changed => "removed",
                State::NotInstalled => "not installed",
                State::ProgramMissing => "not set up on this machine",
                State::Failed => "failed",
            };
            let why = profile
                .message
                .as_deref()
                .map_or(String::new(), |message| format!(": {message}"));
            format!("{} {}: {said}{why}\n", profile.agent, profile.path)
        })
        .collect();
    let owners = payload
        .owners
        .iter()
        .cloned()
        .collect::<Vec<_>>()
        .join(", ");
    match (action, payload.profiles.is_empty(), owners.is_empty()) {
        (Action::Remove, true, true) => text.push_str("nothing to remove\n"),
        (Action::Remove, true, false) => {
            text.push_str(&format!("kept: still wanted by {owners}\n"));
        }
        (_, _, false) => text.push_str(&format!("owners: {owners}\n")),
        _ => {}
    }
    Outcome::Printed(text)
}

// MARK: - What is reported

/// What every action replies: the plugin folder, one entry per profile, and who wants it.
#[derive(Serialize, Debug)]
struct Payload {
    folder: String,
    profiles: Vec<Report>,
    owners: BTreeSet<String>,
}

/// What an action did: one entry per profile it looked at, and the owners the record keeps after
/// it.
#[derive(Debug, Default)]
pub(super) struct Ran {
    pub(super) profiles: Vec<Report>,
    pub(super) owners: BTreeSet<String>,
}

/// One profile of one program, in the shape `skill` and `resume-hook` report one in.
#[derive(Serialize, Debug, Clone, PartialEq, Eq)]
pub(super) struct Report {
    /// `claude`, `codex`, `pi` or `omp`.
    pub(super) agent: &'static str,
    /// The profile's folder: a Claude config folder, Codex's home, or pi's or oh-my-pi's agent
    /// folder.
    pub(super) path: String,
    pub(super) state: State,
    /// Whether this run installed or removed it.
    pub(super) changed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) message: Option<String>,
    /// A removal kept this profile in the record, since it couldn't reach it (its command failed,
    /// or its program wasn't found while its folder is still there), so the plugin may still be
    /// installed in it and the next removal looks again. Written only when true.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub(super) kept: bool,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub(super) enum State {
    /// The plugin is installed from the folder and turned on.
    Installed,
    /// It isn't, or is turned off (`message` says).
    NotInstalled,
    /// The program isn't on PATH, or this profile's folder isn't there.
    ProgramMissing,
    /// A command failed or said what Workroom can't read, or another `workroom` marketplace is
    /// there; `message` says which.
    Failed,
}

// MARK: - The machine and its profiles

/// The home, and the environment the programs run with (this process's, or the login shell's).
pub(super) struct Machine {
    pub(super) home: PathBuf,
    pub(super) env: BTreeMap<String, String>,
    /// How long one command may take (`STEP_TIMEOUT`).
    pub(super) timeout: Duration,
    /// When the whole run's time is up (`OVERALL_TIMEOUT`).
    pub(super) deadline: Instant,
}

impl Machine {
    /// The folder `agent` installs from (`Kit`).
    fn folder(&self, agent: Program) -> PathBuf {
        self.home.join(Kit::of(agent).folder())
    }

    fn places(&self) -> Places {
        Places::from_env(|name| self.env.get(name).cloned())
    }

    /// `name`'s executable on the environment's PATH.
    fn program(&self, name: &str) -> Option<PathBuf> {
        let path = self.env.get("PATH")?;
        path.split(':')
            .filter(|dir| Path::new(dir).is_absolute())
            .map(|dir| Path::new(dir).join(name))
            .find(|candidate| {
                fs::metadata(candidate)
                    .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
            })
    }
}

/// One profile of one program.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Target {
    agent: Program,
    profile: PathBuf,
    /// Named by its variable, which the program then gets; else the program runs without it.
    named: bool,
}

/// The profiles to look at: each program's variable's and its default, then each recorded, each
/// once.
fn targets(machine: &Machine, record: &Record) -> Vec<Target> {
    let places = machine.places();
    // pi and oh-my-pi read the one variable, each for its own agent folder.
    let agent_dir = machine
        .env
        .get(Program::Pi.variable())
        .map(PathBuf::from)
        .filter(|path| path.is_absolute());
    let mut targets: Vec<Target> = Vec::new();
    for (agent, named, recorded) in [
        (Program::Claude, places.claude_config_dir(), &record.claude),
        (Program::Codex, places.codex_home(), &record.codex),
        (Program::Pi, agent_dir.as_deref(), &record.pi),
        (Program::Omp, agent_dir.as_deref(), &record.omp),
    ] {
        let default = agent.default_profile(&machine.home);
        let mut add = |profile: PathBuf, named: bool| {
            if !targets
                .iter()
                .any(|target| target.agent == agent && target.profile == profile)
            {
                targets.push(Target {
                    agent,
                    profile,
                    named,
                });
            }
        };
        match (agent, named) {
            (_, Some(named)) => add(named.to_path_buf(), true),
            // Codex has one home, and pi and oh-my-pi one agent folder each: the default only
            // when no variable moves it.
            (Program::Codex | Program::Pi | Program::Omp, None) => add(default.clone(), false),
            (Program::Claude, None) => {}
        }
        if agent == Program::Claude {
            add(default.clone(), false);
        }
        for profile in recorded {
            add(profile.clone(), *profile != default);
        }
    }
    targets
}

impl Target {
    fn report(&self, state: State, changed: bool, message: Option<String>) -> Report {
        Report {
            agent: self.agent.name(),
            path: self.profile.to_string_lossy().into_owned(),
            state,
            changed,
            message,
            kept: false,
        }
    }

    /// The environment the program runs with for this profile: its variable set to it when it is
    /// named, else taken out, since `CLAUDE_CONFIG_DIR=~/.claude` is not Claude's default profile
    /// (its `.claude.json` moves into the folder).
    fn env(&self, machine: &Machine) -> BTreeMap<String, String> {
        let mut env = machine.env.clone();
        if self.named {
            env.insert(
                self.agent.variable().into(),
                self.profile.to_string_lossy().into_owned(),
            );
        } else {
            env.remove(self.agent.variable());
        }
        env
    }
}

/// A profile that can be looked at: its program and environment, or why not.
struct Ready {
    program: PathBuf,
    env: BTreeMap<String, String>,
    timeout: Duration,
    deadline: Instant,
}

fn ready(machine: &Machine, target: &Target) -> Result<Ready, Report> {
    let Some(program) = machine.program(target.agent.name()) else {
        return Err(target.report(
            State::ProgramMissing,
            false,
            Some(format!("`{}` isn't on PATH", target.agent.name())),
        ));
    };
    if !fs::metadata(&target.profile).is_ok_and(|meta| meta.is_dir()) {
        return Err(target.report(
            State::ProgramMissing,
            false,
            Some(format!(
                "{} isn't set up in this profile: {} isn't there",
                target.agent.shown(),
                target.profile.display()
            )),
        ));
    }
    Ok(Ready {
        program,
        env: target.env(machine),
        timeout: machine.timeout,
        deadline: machine.deadline,
    })
}

// MARK: - What a profile has

/// What a profile's program says it has of Workroom's.
#[derive(Debug, PartialEq, Eq)]
enum Found {
    /// No marketplace named `workroom`; for pi and oh-my-pi, no package from the folder.
    Absent,
    /// A marketplace named `workroom` from somewhere else, which isn't Workroom's; for oh-my-pi,
    /// a plugin of the extension's name from somewhere else.
    Elsewhere(String),
    /// The marketplace is the folder; the plugin installed or not, and turned on or off. For pi
    /// and oh-my-pi, the package from the folder is registered and its extension on or off.
    Ours { installed: bool, enabled: bool },
}

impl Ready {
    /// Runs the program with `args`, within its step's time and what is left of the run's; its
    /// output, or why it failed (`TIMED_OUT` once the run's time is up, without running it).
    fn run(&self, agent: Program, args: &[&str]) -> Result<String, String> {
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(TIMED_OUT.into());
        }
        run_bounded(&self.program, args, &self.env, self.timeout.min(left)).map_err(|why| {
            if Instant::now() >= self.deadline {
                TIMED_OUT.into()
            } else {
                format!("`{} {}` {why}", agent.name(), args.join(" "))
            }
        })
    }

    /// What the profile at `profile` has, from the program's own lists.
    fn found(&self, agent: Program, profile: &Path, folder: &Path) -> Result<Found, String> {
        match agent {
            Program::Claude | Program::Codex => self.found_plugin(agent, folder),
            Program::Pi => self.found_pi_package(profile, folder),
            Program::Omp => self.found_omp_plugin(folder),
        }
    }

    /// Pi lists the configured source even when the resolved path on the next line is missing.
    /// `pi remove` matches the absolute source lexically, not by following symlinks. Project
    /// packages aren't ours: we install and remove only at user scope.
    fn found_pi_package(&self, profile: &Path, folder: &Path) -> Result<Found, String> {
        let listed = self.run(Program::Pi, &["list"])?;
        let folder = lexical_path(folder);
        for line in listed.lines() {
            if !line.starts_with(' ') && line.contains("Project packages:") {
                break;
            }
            let Some(source) = line.strip_prefix("  ").filter(|s| !s.starts_with(' ')) else {
                continue;
            };
            let filtered = source.strip_suffix(" (filtered)");
            let source = filtered.unwrap_or(source);
            let path = match source.strip_prefix("~/") {
                Some(relative) => Path::new(&self.env["HOME"]).join(relative),
                None => profile.join(source),
            };
            if lexical_path(&path) == folder {
                return Ok(Found::Ours {
                    installed: true,
                    enabled: filtered.is_none() || pi_enabled(profile, source, &folder)?,
                });
            }
        }
        Ok(Found::Absent)
    }

    /// oh-my-pi's plugins (`omp plugin list --json`): `npm` lists each installed or linked one
    /// by its package name, with the path it is at (a link to the folder) and whether it is on.
    fn found_omp_plugin(&self, folder: &Path) -> Result<Found, String> {
        let list = &["plugin", "list", "--json"][..];
        let listed = parse(Program::Omp, list, &self.run(Program::Omp, list)?)?;
        let plugins = listed
            .get("npm")
            .and_then(Value::as_array)
            .ok_or_else(|| unreadable(Program::Omp, list))?;
        let Some(ours) = plugins
            .iter()
            .find(|entry| entry.get("name").and_then(Value::as_str) == Some(EXTENSION))
        else {
            return Ok(Found::Absent);
        };
        let at = ours.get("path").and_then(Value::as_str).unwrap_or_default();
        if !same_path(Path::new(at), folder) {
            return Ok(Found::Elsewhere(at.to_string()));
        }
        Ok(Found::Ours {
            installed: true,
            enabled: ours.get("enabled").and_then(Value::as_bool).unwrap_or(true),
        })
    }

    /// What a Claude or Codex profile has: its marketplaces, then the plugins of Workroom's.
    fn found_plugin(&self, agent: Program, folder: &Path) -> Result<Found, String> {
        let list = &["plugin", "marketplace", "list", "--json"][..];
        let key = match agent {
            Program::Claude => "path",
            _ => "root",
        };
        let listed = parse(agent, list, &self.run(agent, list)?)?;
        let marketplaces = match agent {
            Program::Claude => listed.as_array(),
            _ => listed.get("marketplaces").and_then(Value::as_array),
        }
        .ok_or_else(|| unreadable(agent, list))?;
        let Some(ours) = marketplaces
            .iter()
            .find(|entry| entry.get("name").and_then(Value::as_str) == Some(MARKETPLACE))
        else {
            return Ok(Found::Absent);
        };
        let at = ours
            .get(key)
            .or_else(|| ours.get("installLocation"))
            .and_then(Value::as_str)
            .unwrap_or_default();
        if !same_path(Path::new(at), folder) {
            return Ok(Found::Elsewhere(at.to_string()));
        }
        let plugins = match agent {
            Program::Claude => &["plugin", "list", "--json"][..],
            // Named, so Codex lists only it and never asks for its remote catalogue.
            _ => &["plugin", "list", "--marketplace", MARKETPLACE, "--json"][..],
        };
        let listed = parse(agent, plugins, &self.run(agent, plugins)?)?;
        let (entries, id) = match agent {
            Program::Claude => (listed.as_array(), "id"),
            _ => (
                listed.get("installed").and_then(Value::as_array),
                "pluginId",
            ),
        };
        let entries = entries.ok_or_else(|| unreadable(agent, plugins))?;
        Ok(
            match entries
                .iter()
                .find(|entry| entry.get(id).and_then(Value::as_str) == Some(PLUGIN))
            {
                None => Found::Ours {
                    installed: false,
                    enabled: false,
                },
                Some(entry) => Found::Ours {
                    installed: true,
                    enabled: entry
                        .get("enabled")
                        .and_then(Value::as_bool)
                        .unwrap_or(true),
                },
            },
        )
    }
}

/// Node's path.resolve on an absolute path, including when the last component has gone away.
fn lexical_path(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        if component == std::path::Component::ParentDir {
            result.pop();
        } else {
            result.push(component);
        }
    }
    result
}

/// `(filtered)` only means Pi stores an object. It might filter skills, not extensions. Read
/// that exact user entry, never edit it, and never guess "enabled" if the settings changed.
fn pi_enabled(profile: &Path, source: &str, folder: &Path) -> Result<bool, String> {
    let path = profile.join("settings.json");
    let invalid = || {
        format!(
            "couldn't read the filter for {source} in {}",
            path.display()
        )
    };
    let bytes = read_plain(&path)?.ok_or_else(invalid)?;
    let settings: Value =
        serde_json::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes))
            .map_err(|_| invalid())?;
    let package = settings["packages"]
        .as_array()
        .and_then(|packages| packages.iter().find(|pkg| pkg["source"] == source))
        .ok_or_else(invalid)?;
    let autoload = package["autoload"] != false;
    let Some(patterns) = package.get("extensions") else {
        return Ok(autoload);
    };
    let patterns = patterns.as_array().ok_or_else(invalid)?;
    if patterns.is_empty() {
        return Ok(false);
    }
    // Pi 1.8's applyPatterns: includes, excludes, forced exact includes, then exact excludes.
    // With autoload off only the last matching override decides.
    let entry = folder.join("pi.ts");
    let mut includes = None;
    let mut excluded = false;
    let mut forced = false;
    let mut last = false;
    for pattern in patterns {
        let pattern = pattern.as_str().ok_or_else(invalid)?;
        let prefix = pattern.as_bytes().first().copied();
        let exact = matches!(prefix, Some(b'+' | b'-'));
        let target = pattern.strip_prefix(['+', '-', '!']).unwrap_or(pattern);
        let matches = if exact {
            let target = Path::new(target.strip_prefix("./").unwrap_or(target));
            target == Path::new("pi.ts") || target == entry
        } else {
            pi_glob(target, &entry)
        };
        if !autoload {
            if matches {
                last = !matches!(prefix, Some(b'-' | b'!'));
            }
        } else {
            match prefix {
                Some(b'-') if matches => return Ok(false),
                Some(b'+') if matches => forced = true,
                Some(b'!') => excluded |= matches,
                Some(b'-' | b'+') => {}
                _ => *includes.get_or_insert(false) |= matches,
            }
        }
    }
    Ok(if autoload {
        forced || (includes.unwrap_or(true) && !excluded)
    } else {
        last
    })
}

fn pi_glob(pattern: &str, entry: &Path) -> bool {
    use std::ffi::CString;
    let pattern = pattern.strip_prefix("**/").unwrap_or(pattern);
    let Ok(pattern) = CString::new(pattern) else {
        return false;
    };
    let absolute = CString::new(entry.as_os_str().as_encoded_bytes()).expect("filesystem path");
    // SAFETY: all three strings are NUL-terminated and live for both calls.
    unsafe {
        libc::fnmatch(pattern.as_ptr(), c"pi.ts".as_ptr(), libc::FNM_PATHNAME) == 0
            || libc::fnmatch(pattern.as_ptr(), absolute.as_ptr(), libc::FNM_PATHNAME) == 0
    }
}

fn parse(agent: Program, args: &[&str], output: &str) -> Result<Value, String> {
    serde_json::from_str(output.trim()).map_err(|_| unreadable(agent, args))
}

fn unreadable(agent: Program, args: &[&str]) -> String {
    format!(
        "`{} {}` said something Workroom can't read",
        agent.name(),
        args.join(" ")
    )
}

/// Whether `a` and `b` are the same folder, through any links.
fn same_path(a: &Path, b: &Path) -> bool {
    let real = |path: &Path| fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    !a.as_os_str().is_empty() && real(a) == real(b)
}

fn elsewhere(agent: Program, at: &str) -> String {
    let what = match Kit::of(agent) {
        Kit::Plugin => "a marketplace named workroom".to_string(),
        Kit::Extension => format!("a plugin named {EXTENSION}"),
    };
    format!(
        "{} already has {what}, from {at}, which isn't Workroom's, so it was left as it is",
        agent.shown()
    )
}

fn turned_off(agent: Program) -> String {
    format!("turned off in {}, so Workroom leaves it off", agent.shown())
}

// MARK: - The actions

/// What a profile ended as, and whether the plugin is Workroom's there, to record.
struct Done {
    report: Report,
    ours: bool,
}

/// Every profile reported failed with `why`, as when the lock never came: nothing ran or was
/// written.
fn all_failed(machine: &Machine, why: &str) -> Ran {
    let record = read_record(&machine.home);
    Ran {
        profiles: targets(machine, &record)
            .iter()
            .map(|target| target.report(State::Failed, false, Some(why.to_string())))
            .collect(),
        owners: record.owners,
    }
}

/// Installs the plugin in every profile for `owner`, under the lock.
pub(super) fn install(machine: &Machine, owner: &str) -> Ran {
    let _lock = match Lock::take(&machine.home, machine.deadline) {
        Ok(lock) => lock,
        Err(why) => return all_failed(machine, &why),
    };
    let mut record = match checked_record(&machine.home) {
        Ok(record) => record,
        Err(why) => return all_failed(machine, &why),
    };
    // A kit isn't needed until a profile has both the program and its configuration directory.
    let mut written = Kit::ALL.map(|_| None);
    let mut profiles = Vec::new();
    for target in targets(machine, &record) {
        let ready = match ready(machine, &target) {
            Ok(ready) => ready,
            Err(report) => {
                profiles.push(report);
                continue;
            }
        };
        let kit = Kit::of(target.agent);
        let folder = machine.folder(target.agent);
        let result = written[kit as usize].get_or_insert_with(|| match kit {
            Kit::Plugin => write_folder(&folder, FILES),
            Kit::Extension => write_extension(&folder, &mut record),
        });
        match result {
            Err(why) => profiles.push(target.report(State::Failed, false, Some(why.clone()))),
            Ok(()) => {
                let done = install_one(&ready, &target, &folder);
                if done.ours {
                    record.add(&target);
                }
                profiles.push(done.report);
            }
        }
    }
    // Wanted even where nothing could take it yet, so its removal is the one that settles it.
    record.owners.insert(owner.to_string());
    write_record(&machine.home, &record);
    Ran {
        profiles,
        owners: record.owners,
    }
}

fn install_one(ready: &Ready, target: &Target, folder: &Path) -> Done {
    let agent = target.agent;
    let failed = |why: String| Done {
        report: target.report(State::Failed, false, Some(why)),
        ours: false,
    };
    let found = match ready.found(agent, &target.profile, folder) {
        Ok(found) => found,
        Err(why) => return failed(why),
    };
    let shown = folder.to_string_lossy();
    // `add` makes the folder known, `plugin` installs from it; pi and oh-my-pi install the
    // folder itself, by its path, in the one step.
    let (add, plugin): (Vec<&str>, Vec<&str>) = match agent {
        Program::Claude => (
            vec!["plugin", "marketplace", "add", &shown, "--scope", "user"],
            vec!["plugin", "install", PLUGIN, "--scope", "user"],
        ),
        Program::Codex => (
            vec!["plugin", "marketplace", "add", &shown],
            vec!["plugin", "add", PLUGIN],
        ),
        Program::Pi => (vec!["install", &shown], Vec::new()),
        Program::Omp => (vec!["plugin", "install", &shown], Vec::new()),
    };
    let steps: Vec<&[&str]> = match found {
        Found::Elsewhere(at) => return failed(elsewhere(agent, &at)),
        Found::Ours {
            installed: true,
            enabled: true,
        } => {
            return Done {
                report: target.report(State::Installed, false, None),
                ours: true,
            };
        }
        Found::Ours {
            installed: true,
            enabled: false,
        } => {
            return Done {
                report: target.report(State::NotInstalled, false, Some(turned_off(agent))),
                ours: true,
            };
        }
        Found::Ours {
            installed: false, ..
        } => vec![plugin.as_slice()],
        Found::Absent => vec![add.as_slice(), plugin.as_slice()],
    };
    for step in steps.into_iter().filter(|step| !step.is_empty()) {
        if let Err(why) = ready.run(agent, step) {
            return Done {
                report: target.report(State::Failed, false, Some(why)),
                // The marketplace may be in, so a removal must look here again.
                ours: true,
            };
        }
    }
    Done {
        report: target.report(State::Installed, true, None),
        ours: true,
    }
}

/// Whether a removal has nothing of Workroom's to find: no plugin folder (nor anything by its
/// name), and no record or an empty one, as a removal that finished leaves.
fn nothing_to_remove(home: &Path) -> bool {
    Kit::ALL
        .iter()
        .all(|kit| fs::symlink_metadata(home.join(kit.folder())).is_err())
        && read_record(home) == Record::default()
}

/// Removes `who`'s want of the plugin, under the lock, and uninstalls it when no owner is left
/// (module doc).
pub(super) fn remove(machine: &Machine, who: &Who) -> Ran {
    if nothing_to_remove(&machine.home) {
        return Ran::default();
    }
    let _lock = match Lock::take(&machine.home, machine.deadline) {
        Ok(lock) => lock,
        Err(why) => return all_failed(machine, &why),
    };
    let mut record = match checked_record(&machine.home) {
        Ok(record) => record,
        Err(why) => return all_failed(machine, &why),
    };
    if let Who::Owner(owner) = who {
        record.owners.remove(owner);
        if !record.owners.is_empty() {
            write_record(&machine.home, &record);
            return Ran {
                profiles: Vec::new(),
                owners: record.owners,
            };
        }
    }
    let extension = machine.home.join(EXTENSION_FOLDER);
    let checked = check_extension(&extension, &record);
    let done: Vec<(Target, Report)> = targets(machine, &record)
        .into_iter()
        .map(|target| {
            let report = match ready(machine, &target) {
                Err(report) => report,
                Ok(_) if target.agent.extends() && checked.is_err() => {
                    target.report(State::Failed, false, checked.as_ref().err().cloned())
                }
                Ok(ready) => remove_one(&ready, &target, &machine.folder(target.agent)),
            };
            (target, report)
        })
        .collect();
    // What is kept to remove next time; no owner is, since none wants it.
    let mut left = Record::default();
    for (target, report) in done.iter() {
        let unreached = report.state == State::ProgramMissing
            && record.has(target)
            && fs::metadata(&target.profile).is_ok_and(|meta| meta.is_dir());
        // A foreign folder prevented even listing these profiles. Don't invent a prior install
        // there: an older record with a profile but no receipt is evidence of a legacy install.
        let blocked = target.agent.extends() && checked.is_err();
        if unreached || (report.state == State::Failed && (!blocked || record.has(target))) {
            left.add(target);
        }
    }
    // Keep each folder while any profile may still have it. Check again after running the
    // programs: none of the files may have changed while waiting for an uninstall.
    if left.claude.is_empty() && left.codex.is_empty() {
        remove_plugin_folder(&machine.home.join(FOLDER));
    }
    if left.pi.is_empty() && left.omp.is_empty() {
        if checked.is_ok()
            && let Ok(owned) = check_extension(&extension, &record)
            && !owned.present.is_empty()
        {
            for name in owned.present {
                let _ = fs::remove_file(extension.join(name));
            }
            if owned.created {
                let _ = fs::remove_dir(&extension);
            }
        }
    } else {
        left.extension = record.extension;
    }
    write_record(&machine.home, &left);
    Ran {
        profiles: done
            .into_iter()
            .map(|(target, mut report)| {
                report.kept = left.has(&target);
                if report.state == State::ProgramMissing && report.kept {
                    let why = report.message.take().unwrap_or_default();
                    let kept = match Kit::of(target.agent) {
                        Kit::Plugin => "plugin",
                        Kit::Extension => "extension",
                    };
                    report.message = Some(format!(
                        "{why}; it was installed here, so it stays recorded, and the {kept} \
                         folder stays, until a removal can reach it"
                    ));
                }
                report
            })
            .collect(),
        owners: left.owners,
    }
}

fn remove_one(ready: &Ready, target: &Target, folder: &Path) -> Report {
    let agent = target.agent;
    let installed = match ready.found(agent, &target.profile, folder) {
        Err(why) => return target.report(State::Failed, false, Some(why)),
        Ok(Found::Absent | Found::Elsewhere(_)) => {
            return target.report(State::NotInstalled, false, None);
        }
        Ok(Found::Ours { installed, .. }) => installed,
    };
    let shown = folder.to_string_lossy();
    let mut steps: Vec<&[&str]> = Vec::new();
    let pi_remove = ["remove", &shown];
    match agent {
        Program::Claude | Program::Codex => {
            // Codex's marketplace removal leaves its plugins installed; Claude's takes them
            // with it.
            if agent == Program::Codex && installed {
                steps.push(&["plugin", "remove", PLUGIN]);
            }
            steps.push(&["plugin", "marketplace", "remove", MARKETPLACE]);
        }
        // By the source it was installed with, which is how pi names a package.
        Program::Pi => steps.push(&pi_remove),
        Program::Omp => steps.push(&["plugin", "uninstall", EXTENSION]),
    }
    for step in steps {
        if let Err(why) = ready.run(agent, step) {
            return target.report(State::Failed, false, Some(why));
        }
    }
    target.report(State::NotInstalled, true, None)
}

/// Each profile's state, and the owners; changes nothing and takes no lock.
pub(super) fn status(machine: &Machine) -> Ran {
    let record = read_record(&machine.home);
    let mut extension = None;
    let profiles = targets(machine, &record)
        .into_iter()
        .map(|target| {
            let agent = target.agent;
            let ready = match ready(machine, &target) {
                Ok(ready) => ready,
                Err(report) => return report,
            };
            let folder = machine.folder(agent);
            let whole = match agent {
                Program::Codex => true,
                Program::Claude => folder_is_whole(&folder, FILES),
                Program::Pi | Program::Omp => {
                    match extension.get_or_insert_with(|| check_extension(&folder, &record)) {
                        Ok(owned) => owned.current,
                        Err(why) => return target.report(State::Failed, false, Some(why.clone())),
                    }
                }
            };
            match ready.found(agent, &target.profile, &folder) {
                Err(why) => target.report(State::Failed, false, Some(why)),
                Ok(Found::Elsewhere(at)) => {
                    target.report(State::Failed, false, Some(elsewhere(agent, &at)))
                }
                Ok(Found::Absent) => target.report(State::NotInstalled, false, None),
                Ok(Found::Ours {
                    installed: false, ..
                }) => target.report(State::NotInstalled, false, None),
                Ok(Found::Ours { enabled: false, .. }) => {
                    target.report(State::NotInstalled, false, Some(turned_off(agent)))
                }
                // Claude reads the folder in place, as pi and oh-my-pi do; Codex runs the copy
                // it made.
                Ok(Found::Ours { .. }) if !whole => target.report(
                    State::NotInstalled,
                    false,
                    Some(format!(
                        "its plugin folder, {}, is missing or changed; installing puts it back",
                        folder.display()
                    )),
                ),
                Ok(Found::Ours { .. }) => target.report(State::Installed, false, None),
            }
        })
        .collect();
    Ran {
        profiles,
        owners: record.owners,
    }
}

// MARK: - The lock

/// `LOCK`, held exclusively with `flock(2)` until dropped (module doc). Never deleted: a holder
/// and a waiter must open the one file.
struct Lock {
    _file: fs::File,
}

impl Lock {
    /// Waits for the lock until `deadline`; why not, as `TIMED_OUT` when the time ran out.
    fn take(home: &Path, deadline: Instant) -> Result<Lock, String> {
        let path = home.join(LOCK);
        let failed = |error: std::io::Error| format!("{}: {error}", path.display());
        if let Some(folder) = path.parent() {
            fs::create_dir_all(folder).map_err(failed)?;
        }
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(&path)
            .map_err(failed)?;
        match flock_until(&file, deadline, Duration::from_millis(50)) {
            Ok(()) => Ok(Lock { _file: file }),
            Err(FlockWait::TimedOut) => Err(TIMED_OUT.into()),
            Err(FlockWait::Failed(error)) => Err(failed(error)),
        }
    }
}

// MARK: - Extension ownership

/// The first build always wrote the package, even when no profile was installed. Recognize
/// its exact files without a receipt, but not the directory they happen to be in.
const FIRST_EXTENSION: &[(&str, &str)] = &[
    (
        "package.json",
        "8bd154df182f68074e917d2225c988ec91d3370d21ba6a8fc5ab5a0a79e1020c",
    ),
    (
        "pi.ts",
        "59861222e953f48eb7c96c70f0d0d532114dfa58d661f792cd4b894d8033f0b4",
    ),
    (
        "omp.ts",
        "7accd68a869bc2452b50f0aa4dbe048d2995c2d0fcb7a347b12aa7202c0a71e0",
    ),
    (
        "workroom.ts",
        "19d85360aa8af86fda2726c36c05810393ef2c31d65b621d60ce35681c20ddb7",
    ),
];

#[derive(Serialize, Deserialize, PartialEq, Eq, Debug)]
struct ExtensionReceipt {
    /// Don't rmdir a directory the user had already made.
    created: bool,
    sha256: BTreeMap<String, String>,
}

/// A missing file can be repaired. Anything else must be a regular file, including the record
/// used as proof. Never read through a link or wait for a writer on a FIFO.
fn read_plain(path: &Path) -> Result<Option<Vec<u8>>, String> {
    let failed = |error: std::io::Error| format!("{}: {error}", path.display());
    let invalid = || {
        format!(
            "{} isn't a plain file under {OUTPUT_LIMIT} bytes",
            path.display()
        )
    };
    match fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(failed(error)),
        Ok(meta) if !meta.is_file() || meta.len() > OUTPUT_LIMIT as u64 => return Err(invalid()),
        Ok(_) => {}
    }
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(failed)?;
    let mut bytes = Vec::new();
    file.take(OUTPUT_LIMIT as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(failed)?;
    if bytes.len() > OUTPUT_LIMIT {
        return Err(invalid());
    }
    Ok(Some(bytes))
}

/// What is safe to remove, and whether the installed package is current.
struct ExtensionFolder {
    created: bool,
    present: Vec<&'static str>,
    current: bool,
}

/// Check *every* entry before changing any part of this executable package. A name, even in
/// an installed folder, never proves ownership.
fn check_extension(folder: &Path, record: &Record) -> Result<ExtensionFolder, String> {
    let failed = |error: std::io::Error| format!("{}: {error}", folder.display());
    match fs::symlink_metadata(folder) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(ExtensionFolder {
                created: true,
                present: Vec::new(),
                current: false,
            });
        }
        Err(error) => return Err(failed(error)),
        Ok(meta) if !meta.is_dir() => {
            return Err(format!("{} isn't a plain directory", folder.display()));
        }
        Ok(_) => {}
    }
    let mut present = Vec::new();
    let mut current = true;
    for entry in fs::read_dir(folder).map_err(failed)? {
        let entry = entry.map_err(failed)?;
        let path = entry.path();
        let foreign = || format!("{} isn't Workroom's or has been edited", path.display());
        let file = entry.file_name();
        let &(name, bundled) = EXTENSION_FILES
            .iter()
            .find(|(name, _)| file == *name)
            .ok_or_else(foreign)?;
        let bytes = read_plain(&path)?.ok_or_else(foreign)?;
        if bytes != bundled.as_bytes() {
            let digest = sha256_hex(&bytes);
            let recorded = record.extension.as_ref().and_then(|r| r.sha256.get(name));
            let original = FIRST_EXTENSION.contains(&(name, digest.as_str()));
            if recorded != Some(&digest) && !original {
                return Err(foreign());
            }
            current = false;
        }
        present.push(name);
    }
    Ok(ExtensionFolder {
        created: !present.is_empty() && record.extension.as_ref().is_some_and(|r| r.created),
        current: current && present.len() == EXTENSION_FILES.len(),
        present,
    })
}

fn write_extension(folder: &Path, record: &mut Record) -> Result<(), String> {
    let owned = check_extension(folder, record)?;
    if !owned.current {
        write_folder(folder, EXTENSION_FILES)?;
    }
    record.extension = Some(ExtensionReceipt {
        created: owned.created,
        sha256: EXTENSION_FILES
            .iter()
            .map(|(name, bytes)| (name.to_string(), sha256_hex(bytes.as_bytes())))
            .collect(),
    });
    Ok(())
}

// MARK: - The plugin folder

/// Writes each of `files` into `folder` that doesn't already hold its bytes, making the folders:
/// staged beside `folder`, never in it, and renamed into place, so nothing else is ever in it.
pub(super) fn write_folder(folder: &Path, files: &[(&str, &str)]) -> Result<(), String> {
    let parent = folder
        .parent()
        .ok_or_else(|| format!("{} has no folder", folder.display()))?;
    for (name, bytes) in files {
        let path = folder.join(name);
        if holds(&path, bytes.as_bytes()) {
            continue;
        }
        let dir = path.parent().expect("a file in the folder");
        fs::create_dir_all(dir).map_err(|error| format!("{}: {error}", dir.display()))?;
        let staged = parent.join(format!(
            ".agent-plugin.workroom.{}.{}",
            std::process::id(),
            nanos()
        ));
        stage(&staged, &path, bytes.as_bytes())
            .map_err(|error| format!("{}: {error}", path.display()))?;
    }
    Ok(())
}

/// Whether every one of `files` is in `folder` with its bytes.
fn folder_is_whole(folder: &Path, files: &[(&str, &str)]) -> bool {
    files
        .iter()
        .all(|(name, bytes)| holds(&folder.join(name), bytes.as_bytes()))
}

/// Whether `path` is a plain file (not a link) holding exactly `bytes`.
fn holds(path: &Path, bytes: &[u8]) -> bool {
    if !fs::symlink_metadata(path)
        .is_ok_and(|meta| meta.is_file() && meta.len() == bytes.len() as u64)
    {
        return false;
    }
    let mut read = Vec::new();
    fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .and_then(|file| file.take(bytes.len() as u64 + 1).read_to_end(&mut read))
        .is_ok_and(|_| read == bytes)
}

fn stage(staged: &Path, path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(staged)?;
    // A failed create_new didn't make a file, so only clean up failures after that point.
    file.write_all(bytes)
        .and_then(|()| file.set_permissions(fs::Permissions::from_mode(0o644)))
        .and_then(|()| file.sync_all())
        .and_then(|()| fs::rename(staged, path))
        .inspect_err(|_| {
            let _ = fs::remove_file(staged);
        })
}

/// Takes the frozen plugin away as far as it is provably Workroom's: each of its files that
/// still holds its bytes, then each folder `rmdir` can take.
fn remove_plugin_folder(folder: &Path) {
    for (name, bytes) in FILES {
        let path = folder.join(name);
        if holds(&path, bytes.as_bytes()) {
            let _ = fs::remove_file(&path);
        }
    }
    for name in SUBFOLDERS {
        let _ = fs::remove_dir(folder.join(name));
    }
    let _ = fs::remove_dir(folder);
}

// MARK: - Running a program

/// Runs `program` with `args` and exactly `env`, with no input and in a process group of its own,
/// ending the group when it takes longer than `timeout`; its stdout, or why it failed.
fn run_bounded(
    program: &Path,
    args: &[&str],
    env: &BTreeMap<String, String>,
    timeout: Duration,
) -> Result<String, String> {
    let mut command = Command::new(program);
    command
        .args(args)
        .env_clear()
        .envs(env)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0);
    if let Some(home) = env.get("HOME") {
        command.current_dir(home);
    }
    let mut child = command
        .spawn()
        .map_err(|error| format!("couldn't start: {error}"))?;
    let stdout = Arc::new(Mutex::new(Vec::new()));
    let stderr = Arc::new(Mutex::new(Vec::new()));
    let readers = [
        drain(child.stdout.take(), &stdout),
        drain(child.stderr.take(), &stderr),
    ];
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if start.elapsed() < timeout => {
                std::thread::sleep(Duration::from_millis(20));
            }
            _ => {
                wr_exec::end_tree(&mut child, libc::SIGTERM, Duration::from_secs(1));
                break None;
            }
        }
    };
    // A child it started can hold a pipe open after it exits.
    let drained_by = Instant::now() + Duration::from_secs(1);
    for reader in readers.into_iter().flatten() {
        while !reader.is_finished() && Instant::now() < drained_by {
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    let text = |sink: &Arc<Mutex<Vec<u8>>>| {
        String::from_utf8_lossy(&sink.lock().unwrap_or_else(|poison| poison.into_inner()))
            .into_owned()
    };
    let Some(status) = status else {
        return Err(format!("took longer than {} s", timeout.as_secs_f32()));
    };
    if status.success() {
        return Ok(text(&stdout));
    }
    let said = [text(&stderr), text(&stdout)]
        .into_iter()
        .map(|said| said.trim().to_string())
        .find(|said| !said.is_empty())
        .map(|said| {
            let line = said.lines().last().unwrap_or_default().trim();
            format!(": {}", line.chars().take(300).collect::<String>())
        })
        .unwrap_or_default();
    Err(match status.code() {
        Some(code) => format!("exited {code}{said}"),
        None => format!("was ended by a signal{said}"),
    })
}

/// Drains `pipe` into `sink` on a thread of its own (`wr_exec::drain_capped`).
fn drain(
    pipe: Option<impl Read + Send + 'static>,
    sink: &Arc<Mutex<Vec<u8>>>,
) -> Option<std::thread::JoinHandle<()>> {
    let sink = Arc::clone(sink);
    pipe.map(|pipe| std::thread::spawn(move || wr_exec::drain_capped(pipe, OUTPUT_LIMIT, &sink)))
}

// MARK: - The record

#[derive(Serialize, Deserialize, Default, PartialEq, Eq, Debug)]
struct Record {
    #[serde(default)]
    claude: Vec<PathBuf>,
    #[serde(default)]
    codex: Vec<PathBuf>,
    /// pi's agent folders the extension went into; a record from before pi has none, and writes
    /// none while there is none, so an older `workroom` still reads it whole.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pi: Vec<PathBuf>,
    /// oh-my-pi's, the same way.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    omp: Vec<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    extension: Option<ExtensionReceipt>,
    /// Who wants the plugin (module doc); a record from before owners has none.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    owners: BTreeSet<String>,
}

impl Record {
    fn list(&self, agent: Program) -> &Vec<PathBuf> {
        match agent {
            Program::Claude => &self.claude,
            Program::Codex => &self.codex,
            Program::Pi => &self.pi,
            Program::Omp => &self.omp,
        }
    }

    fn has(&self, target: &Target) -> bool {
        self.list(target.agent).contains(&target.profile)
    }

    fn add(&mut self, target: &Target) {
        let list = match target.agent {
            Program::Claude => &mut self.claude,
            Program::Codex => &mut self.codex,
            Program::Pi => &mut self.pi,
            Program::Omp => &mut self.omp,
        };
        if !list.contains(&target.profile) {
            list.push(target.profile.clone());
        }
    }
}

fn checked_record(home: &Path) -> Result<Record, String> {
    let path = home.join(RECORD);
    let Some(bytes) = read_plain(&path)? else {
        return Ok(Record::default());
    };
    serde_json::from_slice(&bytes).map_err(|error| format!("{}: {error}", path.display()))
}

fn read_record(home: &Path) -> Record {
    checked_record(home).unwrap_or_default()
}

/// Profiles of Claude Code, of Codex, of pi and of oh-my-pi, each list in the order found.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Profiles {
    pub(crate) claude: Vec<PathBuf>,
    pub(crate) codex: Vec<PathBuf>,
    pub(crate) pi: Vec<PathBuf>,
    pub(crate) omp: Vec<PathBuf>,
}

/// The Claude and Codex profiles under `home` that Workroom's hooks were installed in, from the
/// resume hook's record and the coding-agent hooks' record, each once: profiles a variable named
/// when they were installed, which the daemon's own environment need not name. For the daemon's
/// `transcripts` (#772), which looks for past conversations in each.
pub(crate) fn recorded_agent_profiles(home: &Path) -> Profiles {
    let Record {
        claude,
        codex,
        pi,
        omp,
        ..
    } = read_record(home);
    let mut profiles = Profiles {
        claude,
        codex,
        pi,
        omp,
    };
    for profile in super::resume_hook::recorded_profiles(home) {
        if !profiles.claude.contains(&profile) {
            profiles.claude.push(profile);
        }
    }
    profiles
}

/// Records the profiles under `home` (`write_record_file`), readable by its owner alone.
fn write_record(home: &Path, record: &Record) {
    write_record_file(&home.join(RECORD), record, Some(0o600));
}

#[cfg(test)]
mod tests;
