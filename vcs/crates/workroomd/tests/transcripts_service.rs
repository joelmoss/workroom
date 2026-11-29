//! ProgramStatus's `transcripts` (#772) end to end: a scratch daemon, started with a throwaway
//! `HOME`, `CLAUDE_CONFIG_DIR` and `CODEX_HOME` holding `testdata/agent-transcripts`, lists their
//! conversations over its own socket. Every variable that names a profile is set explicitly, so
//! the developer's own transcripts are never read.

#[allow(dead_code)] // not every helper is used here
mod common;

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};
use wr_protocol::envelope::Service;

const FIXTURES: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../testdata/agent-transcripts"
);

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap().flatten() {
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).unwrap();
        }
    }
}

fn request(client: &mut common::RpcClient, body: Value) -> Value {
    let stream = client.take_stream();
    client.send_payload(
        Service::ProgramStatus,
        stream,
        serde_json::to_vec(&body).unwrap(),
    );
    let envelope = client
        .next_on(Service::ProgramStatus, stream, Duration::from_secs(20))
        .expect("a reply");
    let (flag, payload) = envelope.payload.split_first().unwrap();
    assert_eq!(*flag, 1, "one final envelope");
    serde_json::from_slice(payload).unwrap()
}

fn client(socket: &Path) -> common::RpcClient {
    let stream = std::os::unix::net::UnixStream::connect(socket).expect("connect");
    stream
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    let mut client = common::RpcClient::over(stream.try_clone().unwrap(), stream);
    client.handshake();
    client
}

/// A home holding the fixtures: Claude's in a named profile, Codex's in the default home.
fn fixture_home(
    workspace: &common::Workspace,
) -> (std::path::PathBuf, Vec<(&'static str, String)>) {
    let home = workspace.dir.canonicalize().unwrap().join("home");
    let profile = home.join("claude-profile");
    let codex = home.join(".codex");
    copy_tree(&Path::new(FIXTURES).join("claude"), &profile);
    copy_tree(&Path::new(FIXTURES).join("codex"), &codex);
    let env = vec![
        ("HOME", home.to_string_lossy().into_owned()),
        ("CLAUDE_CONFIG_DIR", profile.to_string_lossy().into_owned()),
        ("CODEX_HOME", codex.to_string_lossy().into_owned()),
    ];
    (profile, env)
}

#[test]
fn a_daemon_lists_the_transcripts_in_its_own_home() {
    let workspace = common::Workspace::new("transcripts");
    let (profile, env) = fixture_home(&workspace);
    let socket = workspace.socket();
    let env: Vec<(&str, &str)> = env.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let _daemon = common::start_daemon_with_env(&socket, &[], &env);
    let mut client = client(&socket);

    let reply = request(
        &mut client,
        json!({"method": "transcripts", "under": ["/work/app"]}),
    );
    assert_eq!(reply["version"], 1, "{reply}");
    let rows = reply["result"]["transcripts"].as_array().expect("rows");
    let mut ids: Vec<&str> = rows
        .iter()
        .map(|row| row["sessionId"].as_str().unwrap())
        .collect();
    ids.sort_unstable();
    assert_eq!(
        ids,
        [
            "11111111-1111-4111-8111-111111111111",
            "22222222-2222-4222-8222-222222222222",
            "55555555-5555-4555-8555-555555555555",
        ],
        "{reply}"
    );
    let claude = rows
        .iter()
        .find(|row| row["program"] == "claude" && row["cwd"] == "/work/app")
        .unwrap();
    // The daemon's own CLAUDE_CONFIG_DIR is the profile; CODEX_HOME is the default.
    assert_eq!(claude["configDir"], profile.to_str().unwrap());
    assert_eq!(
        claude["resume"]["env"],
        json!({"CLAUDE_CONFIG_DIR": profile.to_str().unwrap()})
    );
    let codex_row = rows.iter().find(|row| row["program"] == "codex").unwrap();
    assert_eq!(codex_row["resume"]["env"], json!({}));
    assert_eq!(reply["result"]["truncated"], false);

    // A malformed request is `unsupported`, as an old daemon answers the method itself.
    let reply = request(
        &mut client,
        json!({"method": "transcripts", "cwd": "/a", "under": ["/b"]}),
    );
    assert_eq!(reply["error"], "unsupported", "{reply}");
}

/// seam=the daemon's first file read stalls (`WORKROOMD_TEST_TRANSCRIPTS_STALL_MS`), as one on a
/// hung mount would, and its deadline is short (`WORKROOMD_TEST_TRANSCRIPTS_DEADLINE_MS`).
#[test]
fn concurrent_requests_during_a_stalled_read_are_each_answered_by_the_deadline() {
    let workspace = common::Workspace::new("transcripts-stall");
    let (_, mut env) = fixture_home(&workspace);
    env.push(("WORKROOMD_TEST_TRANSCRIPTS_STALL_MS", "3000".into()));
    env.push(("WORKROOMD_TEST_TRANSCRIPTS_DEADLINE_MS", "500".into()));
    let socket = workspace.socket();
    let env: Vec<(&str, &str)> = env.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let _daemon = common::start_daemon_with_env(&socket, &[], &env);

    // Three connections ask at once: two for one scope, which share a scan, and one for another.
    let mut clients: Vec<common::RpcClient> = (0..3).map(|_| client(&socket)).collect();
    let bodies = [
        json!({"method": "transcripts", "under": ["/work/app"]}),
        json!({"method": "transcripts", "under": ["/work/app"]}),
        json!({"method": "transcripts", "cwd": "/work/other"}),
    ];
    let started = std::time::Instant::now();
    let streams: Vec<u32> = clients
        .iter_mut()
        .zip(&bodies)
        .map(|(client, body)| {
            let stream = client.take_stream();
            client.send_payload(
                Service::ProgramStatus,
                stream,
                serde_json::to_vec(body).unwrap(),
            );
            stream
        })
        .collect();
    for (client, stream) in clients.iter_mut().zip(streams) {
        let envelope = client
            .next_on(Service::ProgramStatus, stream, Duration::from_secs(20))
            .expect("a reply");
        let reply: Value = serde_json::from_slice(&envelope.payload[1..]).unwrap();
        // The stalled read holds the scan: each gets what was found (nothing yet), truncated and
        // still looking.
        assert_eq!(
            reply["result"],
            json!({"transcripts": [], "truncated": true, "pending": true}),
            "{reply}"
        );
    }
    assert!(
        started.elapsed() < Duration::from_millis(2500),
        "answered by the deadline, not after the stall: {:?}",
        started.elapsed()
    );

    // Once the read goes on, the scans finish and fill the cache: asking again lists them all.
    let mut client = client(&socket);
    let mut asks = 0;
    let reply = loop {
        asks += 1;
        let reply = request(
            &mut client,
            json!({"method": "transcripts", "under": ["/work/app"]}),
        );
        if reply["result"]["truncated"] == false || asks == 40 {
            break reply;
        }
    };
    assert_eq!(reply["result"]["truncated"], false, "{reply}");
    assert_eq!(
        reply["result"]["transcripts"].as_array().unwrap().len(),
        3,
        "{reply}"
    );
}
