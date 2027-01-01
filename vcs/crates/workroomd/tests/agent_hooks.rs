//! `workroom agent-hooks` (#768, #769) through the binary: the envelope the app and a host's
//! bootstrap read, in a throwaway home with a stand-in `claude` on PATH; and, opted into, the real
//! programs installing and removing the plugin and extension in a throwaway home.
//! The unit tests in `commands::agent_hooks` cover each case with stand-ins for all four programs.

#[allow(dead_code)] // not every helper is used here
mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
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

/// fails_when=any real program on PATH doesn't install, list or remove its kit in a throwaway home
///
/// By hand, with cargo-nextest:
/// `make vcs-test VCS_TEST_FLAGS="-p workroom --test agent_hooks --run-ignored only"`
#[test]
#[ignore = "runs the real claude, codex, pi and omp on PATH, in a throwaway home"]
fn the_real_programs_install_and_remove_the_plugin() {
    let dir = common::Workspace::new("agent-hooks-real");
    let home = dir.join("home");
    let path = std::env::var("PATH").unwrap();
    let programs = [
        ("claude", ".claude"),
        ("codex", ".codex"),
        ("pi", ".pi/agent"),
        ("omp", ".omp/agent"),
    ];
    let present = programs.map(|(name, profile)| {
        std::fs::create_dir_all(home.join(profile)).unwrap();
        std::env::split_paths(&path).any(|dir| {
            dir.is_absolute()
                && dir
                    .join(name)
                    .metadata()
                    .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        })
    });
    let check = |action, state, changed| {
        let result = agent_hooks(&home, &path, action);
        let profiles = result["profiles"].as_array().unwrap();
        assert_eq!(profiles.len(), programs.len(), "{result}");
        for ((profile, (name, _)), available) in profiles.iter().zip(programs).zip(present) {
            assert_eq!(profile["agent"], name, "{result}");
            let expected = if available { state } else { "program-missing" };
            assert_eq!(profile["state"], expected, "{result}");
            assert_eq!(profile["changed"], available && changed, "{result}");
        }
    };
    check("install", "installed", true);
    check("status", "installed", false);
    check("install", "installed", false);
    if present[0] {
        // Claude recorded it in its own settings; Workroom wrote none of them.
        let settings: Value =
            serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap())
                .unwrap();
        assert_eq!(
            settings["enabledPlugins"]["workroom-hooks@workroom"], true,
            "{settings}"
        );
    }
    check("remove", "not-installed", true);
    check("status", "not-installed", false);
    assert!(!home.join(".local/share/workroom/agent-plugin").exists());
    assert!(!home.join(".local/share/workroom/pi-extension").exists());
}
