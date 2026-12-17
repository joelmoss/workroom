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
//! Workroom's, and one the user turned off stays off. The rest of this applies to both folders.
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
use super::skill::{Places, given_home, nanos, read_record_file, write_record_file};
use super::{Args, Context, Flag, Outcome};
use crate::terminal::program_status::agent::Program;
use crate::util::{FlockWait, flock_until};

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

    fn files(self) -> &'static [(&'static str, &'static str)] {
        match self {
            Kit::Plugin => FILES,
            Kit::Extension => EXTENSION_FILES,
        }
    }

    /// The folders in its folder, innermost first.
    fn subfolders(self) -> &'static [&'static str] {
        match self {
            Kit::Plugin => SUBFOLDERS,
            Kit::Extension => &[],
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
fn targets(machine: &Machine) -> Vec<Target> {
    let places = machine.places();
    let record = read_record(&machine.home);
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
    /// and oh-my-pi, the package from the folder is installed (pi has no turning one off).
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

    /// pi's packages (`pi list`, which has no `--json`): each is a line holding its source, then
    /// one holding where it is installed. Installed when either is the folder. pi keeps a folder's
    /// source relative to the agent folder, so a relative one is read from `profile`, never from
    /// wherever this runs.
    fn found_pi_package(&self, profile: &Path, folder: &Path) -> Result<Found, String> {
        let listed = self.run(Program::Pi, &["list"])?;
        let installed = listed.lines().any(|line| {
            let line = line.trim();
            let source = Path::new(line.strip_suffix(" (filtered)").unwrap_or(line));
            if source.as_os_str().is_empty() {
                return false;
            }
            same_path(&profile.join(source), folder)
        });
        Ok(if installed {
            Found::Ours {
                installed: true,
                enabled: true,
            }
        } else {
            Found::Absent
        })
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
    Ran {
        profiles: targets(machine)
            .iter()
            .map(|target| target.report(State::Failed, false, Some(why.to_string())))
            .collect(),
        owners: read_record(&machine.home).owners,
    }
}

/// Installs the plugin in every profile for `owner`, under the lock.
pub(super) fn install(machine: &Machine, owner: &str) -> Ran {
    let _lock = match Lock::take(&machine.home, machine.deadline) {
        Ok(lock) => lock,
        Err(why) => return all_failed(machine, &why),
    };
    // Each kit's folder is written once, for the programs that install from it.
    let written = Kit::ALL.map(|kit| write_folder(&machine.home.join(kit.folder()), kit.files()));
    let done: Vec<(Target, Done)> = targets(machine)
        .into_iter()
        .map(|target| {
            let kit = Kit::of(target.agent);
            let done = match &written[kit as usize] {
                Err(why) => Done {
                    report: target.report(State::Failed, false, Some(why.clone())),
                    ours: false,
                },
                Ok(()) => install_one(machine, &target, &machine.folder(target.agent)),
            };
            (target, done)
        })
        .collect();
    let mut record = read_record(&machine.home);
    // Wanted even where nothing could take it yet, so its removal is the one that settles it.
    record.owners.insert(owner.to_string());
    for (target, done) in &done {
        if done.ours {
            record.add(target);
        }
    }
    write_record(&machine.home, &record);
    Ran {
        profiles: done.into_iter().map(|(_, done)| done.report).collect(),
        owners: record.owners,
    }
}

fn install_one(machine: &Machine, target: &Target, folder: &Path) -> Done {
    let agent = target.agent;
    let ready = match ready(machine, target) {
        Ok(ready) => ready,
        Err(report) => {
            return Done {
                report,
                ours: false,
            };
        }
    };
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
    let mut record = read_record(&machine.home);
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
    let done: Vec<(Target, Report)> = targets(machine)
        .into_iter()
        .map(|target| {
            let report = remove_one(machine, &target, &machine.folder(target.agent));
            (target, report)
        })
        .collect();
    // What is kept to remove next time; no owner is, since none wants it.
    let mut left = Record::default();
    for (target, report) in done.iter() {
        let unreached = report.state == State::ProgramMissing
            && record.has(target)
            && fs::metadata(&target.profile).is_ok_and(|meta| meta.is_dir());
        if report.state == State::Failed || unreached {
            left.add(target);
        }
    }
    write_record(&machine.home, &left);
    // Claude reads its folder in place, as pi and oh-my-pi read theirs, so each stays while any
    // profile that installs from it may still have it.
    for kit in Kit::ALL {
        if Program::ALL
            .iter()
            .filter(|agent| Kit::of(**agent) == kit)
            .all(|agent| left.list(*agent).is_empty())
        {
            remove_folder(&machine.home.join(kit.folder()), kit);
        }
    }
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

fn remove_one(machine: &Machine, target: &Target, folder: &Path) -> Report {
    let agent = target.agent;
    let ready = match ready(machine, target) {
        Ok(ready) => ready,
        Err(report) => return report,
    };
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
    let profiles = targets(machine)
        .into_iter()
        .map(|target| {
            let agent = target.agent;
            let folder = machine.folder(agent);
            let whole = folder_is_whole(&folder, Kit::of(agent).files());
            let ready = match ready(machine, &target) {
                Ok(ready) => ready,
                Err(report) => return report,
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
                Ok(Found::Ours { .. }) if agent != Program::Codex && !whole => target.report(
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
        owners: read_record(&machine.home).owners,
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
        let written = stage(&staged, bytes.as_bytes()).and_then(|()| fs::rename(&staged, &path));
        if let Err(error) = written {
            // Only the file this call made, which `create_new` proves.
            let _ = fs::remove_file(&staged);
            return Err(format!("{}: {error}", path.display()));
        }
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

fn stage(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(path)?;
    file.write_all(bytes)?;
    file.set_permissions(fs::Permissions::from_mode(0o644))?;
    file.sync_all()
}

/// Takes `kit`'s folder away as far as it is provably Workroom's: each of its files that still
/// holds its bytes, then each folder `rmdir` can take, so a file anyone else put there keeps it.
fn remove_folder(folder: &Path, kit: Kit) {
    for (name, bytes) in kit.files() {
        let path = folder.join(name);
        if holds(&path, bytes.as_bytes()) {
            let _ = fs::remove_file(&path);
        }
    }
    for name in kit.subfolders() {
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

fn read_record(home: &Path) -> Record {
    read_record_file::<Record>(&home.join(RECORD))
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
