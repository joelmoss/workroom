//! `workroom agent-hooks` (#768, #769) through the binary: the envelope the app and a host's
//! bootstrap read, in a throwaway home with a stand-in `claude` on PATH; and, opted into, the real
//! `claude` and `codex` installing and removing the plugin in a throwaway home, as spike 3 did.
//! The unit tests in `commands::agent_hooks` cover each case with stand-ins for both programs.

#[allow(dead_code)] // not every helper is used here
mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;

fn agent_hooks(home: &Path, path: &str, action: &str) -> Value {
    agent_hooks_with(home, path, &[action])
}

fn agent_hooks_with(home: &Path, path: &str, args: &[&str]) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_workroom"))
        .arg("agent-hooks")
        .args(args)
        .arg("--json")
        .env_clear()
        .env("HOME", home)
        .env("PATH", path)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    serde_json::from_slice(&output.stdout).unwrap()
}

/// A `claude` that leaves a mark each time it runs, and has nothing yet.
fn marking_claude(bin: &Path, mark: &Path) {
    let claude = bin.join("claude");
    std::fs::write(
        &claude,
        format!(
            "#!/bin/sh\necho \"$*\" >> '{}'\ncase \"$*\" in\n  \
             \"plugin marketplace list --json\") echo '[]';;\n  *) exit 0;;\nesac\n",
            mark.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// fails_when=`remove` with nothing installed runs a program or writes anything, `--owner` isn't
/// recorded and reported in `owners`, one owner's `remove` takes the plugin another still wants,
/// or `--owner` with `--all` isn't a usage error
#[test]
fn owners_share_the_plugin_and_a_removal_with_nothing_installed_runs_nothing() {
    let dir = common::Workspace::new("agent-hooks-owners");
    let home = dir.join("home");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    let bin = dir.join("bin");
    std::fs::create_dir(&bin).unwrap();
    let mark = dir.join("ran");
    marking_claude(&bin, &mark);
    let path = format!("{}:/usr/bin:/bin", bin.display());

    let removed = agent_hooks_with(&home, &path, &["remove", "--owner", "dev.workroom.app"]);
    assert_eq!(removed["command"], "agent-hooks remove");
    assert_eq!(removed["profiles"], serde_json::json!([]));
    assert_eq!(removed["owners"], serde_json::json!([]));
    assert!(!mark.exists(), "no program ran");
    assert!(!home.join(".local").exists(), "nothing was written");

    agent_hooks_with(&home, &path, &["install", "--owner", "dev.workroom.app"]);
    let installed = agent_hooks(&home, &path, "install");
    assert_eq!(
        installed["owners"],
        serde_json::json!(["cli", "dev.workroom.app"])
    );
    let kept = agent_hooks_with(&home, &path, &["remove", "--owner", "dev.workroom.app"]);
    assert_eq!(kept["profiles"], serde_json::json!([]));
    assert_eq!(kept["owners"], serde_json::json!(["cli"]));
    assert_eq!(
        agent_hooks(&home, &path, "status")["owners"],
        serde_json::json!(["cli"])
    );
    let all = agent_hooks_with(&home, &path, &["remove", "--all"]);
    assert_eq!(all["owners"], serde_json::json!([]));
    // The stand-in never keeps the marketplace, so there was nothing to take but the folder.
    assert_eq!(all["profiles"][0]["state"], "not-installed");
    assert!(!home.join(".local/share/workroom/agent-plugin").exists());

    let output = Command::new(env!("CARGO_BIN_EXE_workroom"))
        .args(["agent-hooks", "remove", "--owner", "x", "--all", "--json"])
        .env_clear()
        .env("HOME", &home)
        .env("PATH", &path)
        .output()
        .unwrap();
    assert!(!output.status.success(), "{output:?}");
}

/// fails_when=the envelope isn't `agent-hooks <action>` with the folder and one entry per
/// profile in the shape `DaemonBootstrap` decodes (`agent`, `path`, `state`, `changed`)
#[test]
fn the_envelope_names_the_folder_and_each_profiles_state() {
    let dir = common::Workspace::new("agent-hooks");
    let home = dir.join("home");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    let bin = dir.join("bin");
    std::fs::create_dir(&bin).unwrap();
    // A `claude` that has nothing yet, then takes the plugin.
    let claude = bin.join("claude");
    std::fs::write(
        &claude,
        "#!/bin/sh\ncase \"$*\" in\n  \"plugin marketplace list --json\") echo '[]';;\n  \
         *) exit 0;;\nesac\n",
    )
    .unwrap();
    std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
    let path = format!("{}:/usr/bin:/bin", bin.display());
    let folder = home.join(".local/share/workroom/agent-plugin");

    let status = agent_hooks(&home, &path, "status");
    assert_eq!(status["ok"], true);
    assert_eq!(status["command"], "agent-hooks status");
    assert_eq!(status["folder"], folder.to_str().unwrap());
    assert_eq!(status["owners"], serde_json::json!([]));
    assert_eq!(
        status["profiles"],
        serde_json::json!([
            {"agent": "claude", "path": home.join(".claude"), "state": "not-installed",
             "changed": false},
            {"agent": "codex", "path": home.join(".codex"), "state": "program-missing",
             "changed": false, "message": "`codex` isn't on PATH"},
            {"agent": "pi", "path": home.join(".pi/agent"), "state": "program-missing",
             "changed": false, "message": "`pi` isn't on PATH"},
            {"agent": "omp", "path": home.join(".omp/agent"), "state": "program-missing",
             "changed": false, "message": "`omp` isn't on PATH"},
        ])
    );
    assert!(!folder.exists(), "status writes nothing");

    let installed = agent_hooks(&home, &path, "install");
    assert_eq!(installed["command"], "agent-hooks install");
    assert_eq!(installed["profiles"][0]["state"], "installed");
    assert_eq!(installed["profiles"][0]["changed"], true);
    assert_eq!(installed["owners"], serde_json::json!(["cli"]));
    assert!(folder.join("hooks/hooks.json").is_file());

    // A Codex home a removal can't reach (its program gone, its folder still there) is kept, and
    // says so; a profile it removed from says nothing of it.
    let record = home.join(".local/state/workroom/agent-hooks.json");
    std::fs::create_dir_all(home.join(".codex")).unwrap();
    std::fs::write(
        &record,
        serde_json::json!({"claude": [home.join(".claude")], "codex": [home.join(".codex")],
                           "owners": ["cli"]})
        .to_string(),
    )
    .unwrap();
    let removed = agent_hooks_with(&home, &path, &["remove", "--all"]);
    assert_eq!(removed["profiles"][0]["state"], "not-installed");
    assert!(removed["profiles"][0].get("kept").is_none(), "{removed}");
    assert_eq!(removed["profiles"][1]["state"], "program-missing");
    assert_eq!(removed["profiles"][1]["kept"], true, "{removed}");
}

/// Where the real `claude` and `codex` are: the developer's own PATH.
fn real(program: &str) -> Option<PathBuf> {
    std::env::var("PATH").ok()?.split(':').find_map(|dir| {
        let candidate = Path::new(dir).join(program);
        candidate.is_file().then_some(candidate)
    })
}

/// fails_when=the real Claude Code or Codex doesn't install the plugin from the folder, list it
/// installed, or take it away again (run with `--ignored`: it runs the developer's own `claude`
/// and `codex`, in a throwaway home, never touching their own config)
#[test]
#[ignore = "runs the real claude and codex, in a throwaway home"]
fn the_real_programs_install_and_remove_the_plugin() {
    let Some(claude) = real("claude") else {
        eprintln!("skipped: no claude on PATH");
        return;
    };
    let dir = common::Workspace::new("agent-hooks-real");
    let home = dir.join("home");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    std::fs::create_dir_all(home.join(".codex")).unwrap();
    let mut folders = vec![claude.parent().unwrap().to_path_buf()];
    if let Some(codex) = real("codex") {
        folders.push(codex.parent().unwrap().to_path_buf());
    }
    let path = folders
        .iter()
        .map(|folder| folder.display().to_string())
        .chain(["/usr/bin".into(), "/bin".into()])
        .collect::<Vec<_>>()
        .join(":");
    let states = |envelope: &Value| -> Vec<String> {
        envelope["profiles"]
            .as_array()
            .unwrap()
            .iter()
            .map(|profile| {
                format!(
                    "{} {}{}",
                    profile["agent"].as_str().unwrap(),
                    profile["state"].as_str().unwrap(),
                    profile["message"]
                        .as_str()
                        .map(|why| format!(": {why}"))
                        .unwrap_or_default()
                )
            })
            .collect()
    };
    let has_codex = folders.len() > 1;
    let expect = |claude: &str, codex: &str| {
        vec![
            format!("claude {claude}"),
            if has_codex {
                format!("codex {codex}")
            } else {
                "codex program-missing: `codex` isn't on PATH".to_string()
            },
        ]
    };

    let installed = agent_hooks(&home, &path, "install");
    assert_eq!(
        states(&installed),
        expect("installed", "installed"),
        "{installed}"
    );
    let status = agent_hooks(&home, &path, "status");
    assert_eq!(
        states(&status),
        expect("installed", "installed"),
        "{status}"
    );
    let again = agent_hooks(&home, &path, "install");
    assert_eq!(again["profiles"][0]["changed"], false, "{again}");
    // Claude recorded it in its own settings; Workroom wrote none of them.
    let settings: Value =
        serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap())
            .unwrap();
    assert_eq!(
        settings["enabledPlugins"]["workroom-hooks@workroom"], true,
        "{settings}"
    );

    let removed = agent_hooks(&home, &path, "remove");
    assert_eq!(
        states(&removed),
        expect("not-installed", "not-installed"),
        "{removed}"
    );
    let status = agent_hooks(&home, &path, "status");
    assert_eq!(
        states(&status),
        expect("not-installed", "not-installed"),
        "{status}"
    );
    assert!(!home.join(".local/share/workroom/agent-plugin").exists());
}
