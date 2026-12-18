use super::*;
use crate::commands::Scratch;
use serde_json::json;

const ID: &str = "fd609162-1111-4111-8111-111111111111";
const OTHER: &str = "01a221c7-e4a3-7001-9910-2d343d896502";
const THIRD: &str = "01a221c7-e4a3-7001-9910-2d343d896503";

const FIXTURE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../testdata/program-status/transcripts-running.json"
);

fn session_file(pid: u32, id: &str, started_at: u64) -> String {
    json!({"pid": pid, "sessionId": id, "cwd": "/work/app", "startedAt": started_at,
           "version": "2.1.332", "kind": "interactive", "status": "idle"})
    .to_string()
}

#[test]
fn a_claude_sessions_file_names_its_own_pid_and_a_uuid() {
    let parsed = parse_claude_session("39363.json", session_file(39363, ID, 1000).as_bytes());
    assert_eq!(
        parsed,
        Some(ClaudeSession {
            pid: 39363,
            session_id: ID.into(),
            started_at: Some(1000)
        })
    );
    // Another pid in the file than in its name, a non-UUID id, a name that isn't `<pid>.json`,
    // and a file that isn't JSON are not sessions.
    assert_eq!(
        parse_claude_session("39364.json", session_file(39363, ID, 1000).as_bytes()),
        None
    );
    assert_eq!(
        parse_claude_session("1.json", session_file(1, "nope", 1000).as_bytes()),
        None
    );
    for name in ["+1.json", "1.key", "1.abc.key", ".json", "0.json"] {
        assert_eq!(
            parse_claude_session(name, session_file(1, ID, 1).as_bytes()),
            None,
            "{name}"
        );
    }
    assert_eq!(parse_claude_session("1.json", b"{not json"), None);
    let big = format!(
        r#"{{"pid":1,"sessionId":"{ID}","pad":"{}"}}"#,
        "x".repeat(MAX_SESSION_FILE as usize)
    );
    assert_eq!(parse_claude_session("1.json", big.as_bytes()), None);
}

#[test]
fn claude_sessions_are_read_bounded_and_never_through_a_link() {
    let scratch = Scratch::resolved("wr-running-claude");
    let sessions = scratch.join("sessions");
    std::fs::create_dir(&sessions).unwrap();
    std::fs::write(sessions.join("10.json"), session_file(10, ID, 1000)).unwrap();
    std::fs::write(sessions.join("10.abcdef.key"), "secret").unwrap();
    // A symlink to a valid file, an oversized file and a folder are skipped.
    let elsewhere = scratch.join("elsewhere.json");
    std::fs::write(&elsewhere, session_file(11, OTHER, 1000)).unwrap();
    std::os::unix::fs::symlink(&elsewhere, sessions.join("11.json")).unwrap();
    let big = format!(
        r#"{{"pid":12,"sessionId":"{THIRD}","pad":"{}"}}"#,
        "x".repeat(MAX_SESSION_FILE as usize)
    );
    std::fs::write(sessions.join("12.json"), big).unwrap();
    std::fs::create_dir(sessions.join("13.json")).unwrap();
    let found = read_claude_sessions(&scratch);
    assert_eq!(found.len(), 1, "{found:?}");
    assert_eq!(found[0].pid, 10);
    assert_eq!(read_claude_sessions(&scratch.join("missing")), Vec::new());
}

#[test]
fn a_claude_session_runs_only_in_the_process_that_wrote_it() {
    let session = |pid, started_at| ClaudeSession {
        pid,
        session_id: format!("{ID:.35}{pid}"),
        started_at,
    };
    let sessions = [
        session(1, Some(10_000)), // alive, started before it wrote the file
        session(2, Some(10_000)), // dead
        session(3, Some(10_000)), // its pid reused by a later process, not a claude
        session(4, None),         // no startedAt: named claude
        session(5, None),         // no startedAt: named something else
        session(6, Some(10_000)), // started within the slack
    ];
    let alive = |pid: u32| match pid {
        1 => Some(Alive {
            started_ms: Some(9_000),
            named_claude: false,
        }),
        3 => Some(Alive {
            started_ms: Some(10_000 + START_SLACK_MS + 1),
            named_claude: false,
        }),
        4 => Some(Alive {
            started_ms: Some(1),
            named_claude: true,
        }),
        5 => Some(Alive {
            started_ms: None,
            named_claude: false,
        }),
        6 => Some(Alive {
            started_ms: Some(10_000 + START_SLACK_MS),
            named_claude: false,
        }),
        _ => None,
    };
    let running = claude_running(&sessions, &alive);
    let mut pids: Vec<u32> = running.values().copied().collect();
    pids.sort();
    assert_eq!(pids, [1, 4, 6]);
    assert_eq!(running[&format!("{ID:.35}1")], 1);
}

#[test]
fn a_claude_whose_start_reads_late_after_a_clock_step_still_runs_by_its_name() {
    // A paused VM or an NTP step moves Linux's boot time, so an old Claude's start reads hours
    // after the `startedAt` it wrote: its name keeps it running.
    let sessions = [ClaudeSession {
        pid: 7,
        session_id: ID.into(),
        started_at: Some(10_000),
    }];
    let stepped = |named_claude| {
        move |_: u32| {
            Some(Alive {
                started_ms: Some(10_000 + 3_600_000),
                named_claude,
            })
        }
    };
    assert_eq!(
        claude_running(&sessions, &stepped(true)),
        HashMap::from([(ID.to_string(), 7)])
    );
    assert_eq!(claude_running(&sessions, &stepped(false)), HashMap::new());
}

fn exclusive(path: &Path) -> File {
    let file = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .unwrap();
    assert!(flock(&file, libc::LOCK_EX | libc::LOCK_NB).is_ok());
    file
}

fn lock_dir(name: &str) -> (Scratch, PathBuf) {
    let scratch = Scratch::resolved(name);
    let dir = scratch.join("thread-writer-locks");
    std::fs::create_dir(&dir).unwrap();
    (scratch, dir)
}

#[test]
fn a_held_writer_lock_is_running_and_a_free_one_is_not() {
    let (_scratch, dir) = lock_dir("wr-running-locks");
    std::fs::write(dir.join(".coordination.lock"), "").unwrap();
    std::fs::write(dir.join(format!("{OTHER}.lock")), "").unwrap();
    std::fs::write(dir.join("not-a-thread.lock"), "").unwrap();
    // Held from another descriptor, as Codex's app-server holds it, and from another thread.
    let holder = std::thread::spawn({
        let path = dir.join(format!("{ID}.lock"));
        move || exclusive(&path)
    })
    .join()
    .unwrap();
    let probed = probe_lock_dir(&dir, 1, Duration::ZERO);
    assert_eq!(probed, Locks::Held(HashSet::from([ID.to_string()])));
    // The probe left no lock behind: the free one, and the coordination file, can be taken.
    exclusive(&dir.join(format!("{OTHER}.lock")));
    exclusive(&dir.join(".coordination.lock"));
    drop(holder);
    assert_eq!(
        probe_lock_dir(&dir, 1, Duration::ZERO),
        Locks::Held(HashSet::new())
    );
}

#[test]
fn no_coordination_file_means_no_locks_and_nothing_is_created() {
    let (scratch, dir) = lock_dir("wr-running-nocoord");
    let _held = exclusive(&dir.join(format!("{ID}.lock")));
    assert_eq!(
        probe_lock_dir(&dir, 1, Duration::ZERO),
        Locks::Held(HashSet::new())
    );
    assert!(!dir.join(".coordination.lock").exists());
    // No lock folder at all (a Codex too old to keep them) says nothing is held.
    assert_eq!(
        probe_locks(&scratch.join("nowhere")),
        Locks::Held(HashSet::new())
    );
}

#[test]
fn a_busy_coordination_lock_says_nothing() {
    let (_scratch, dir) = lock_dir("wr-running-busy");
    let _held = exclusive(&dir.join(format!("{ID}.lock")));
    // A sweeper holds it exclusively.
    let sweeper = exclusive(&dir.join(".coordination.lock"));
    assert_eq!(
        probe_lock_dir(&dir, 3, Duration::from_millis(5)),
        Locks::Unknown
    );
    drop(sweeper);
    // A writer acquiring holds it shared.
    let writer = File::open(dir.join(".coordination.lock")).unwrap();
    assert!(flock(&writer, libc::LOCK_SH | libc::LOCK_NB).is_ok());
    assert_eq!(
        probe_lock_dir(&dir, 2, Duration::from_millis(5)),
        Locks::Unknown
    );
    drop(writer);
    assert_eq!(
        probe_lock_dir(&dir, 1, Duration::ZERO),
        Locks::Held(HashSet::from([ID.to_string()]))
    );
}

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_string).collect()
}

#[test]
fn codex_arguments_tell_a_client_and_the_thread_it_resumes() {
    let some = |resumes: Option<&str>, cd: Option<&str>| {
        Some(CodexArguments {
            resumes: resumes.map(str::to_string),
            cd: cd.map(str::to_string),
            interactive: true,
        })
    };
    assert_eq!(codex_arguments(&words("")), some(None, None));
    assert_eq!(
        codex_arguments(&words("-m gpt-5.5 fix it")),
        some(None, None)
    );
    assert_eq!(
        codex_arguments(&words(&format!("resume {ID}"))),
        some(Some(ID), None)
    );
    assert_eq!(
        codex_arguments(&words(&format!("-C /work/app resume --yolo {ID}"))),
        some(Some(ID), Some("/work/app"))
    );
    assert_eq!(
        codex_arguments(&words(&format!("exec resume {ID} --cd=/x"))),
        Some(CodexArguments {
            resumes: Some(ID.to_string()),
            cd: Some("/x".into()),
            interactive: false,
        })
    );
    assert_eq!(codex_arguments(&words("resume --last")), some(None, None));
    for args in ["-c a=b exec task", "e task", "review --uncommitted"] {
        assert!(
            !codex_arguments(&words(args)).unwrap().interactive,
            "{args}"
        );
    }
    for args in ["-p exec", "-- exec", "resume --last exec"] {
        assert!(codex_arguments(&words(args)).unwrap().interactive, "{args}");
    }
    // A fork runs a new thread, not the one it names.
    assert_eq!(
        codex_arguments(&words(&format!("fork {ID}"))),
        some(None, None)
    );
    for not in [
        "app-server --listen unix://",
        "app-server daemon pid-update-loop",
        "mcp-server",
        "login",
        "-c a=b exec-server",
    ] {
        assert_eq!(codex_arguments(&words(not)), None, "{not}");
    }
}

fn row(index: usize, id: &str, cwd: &str, updated_at: u64) -> CodexRow {
    CodexRow {
        index,
        id: id.into(),
        home: "/h/.codex".into(),
        cwd: cwd.into(),
        updated_at,
    }
}

fn client(pid: u32, cwd: &str, resumes: Option<&str>, started: u64) -> CodexClient {
    CodexClient {
        pid,
        home: "/h/.codex".into(),
        cwd: cwd.into(),
        resumes: resumes.map(str::to_string),
        started,
    }
}

#[test]
fn held_codex_threads_go_to_their_clients() {
    let rows = [
        row(0, ID, "/work/app", 300),
        row(1, OTHER, "/work/app", 200),
        row(2, THIRD, "/work/app", 100),
        row(3, "44444444-4444-4444-8444-444444444444", "/work/other", 50),
    ];
    let clients = [
        // Resumes the oldest held thread by id.
        client(10, "/elsewhere", Some(THIRD), 1),
        // Two in /work/app: the newer gets the newest thread left.
        client(11, "/work/app", None, 5),
        client(12, "/work/app", None, 9),
        // Another home's client in the same cwd matches nothing.
        CodexClient {
            home: "/other-home".into(),
            ..client(13, "/work/other", None, 1)
        },
    ];
    let matched = match_codex(&rows, &clients);
    assert_eq!(
        matched,
        HashMap::from([(0, Some(12)), (1, Some(11)), (2, Some(10)), (3, None)])
    );
}

#[test]
fn codex_threads_are_paired_by_cwd_only_when_the_counts_agree() {
    // X's client quit but the app-server still holds X, the newest: Y's one client mustn't go to
    // X, so neither is attributed.
    let rows = [
        row(0, ID, "/work/app", 300),
        row(1, OTHER, "/work/app", 200),
    ];
    assert_eq!(
        match_codex(&rows, &[client(11, "/work/app", None, 5)]),
        HashMap::from([(0, None), (1, None)])
    );
    // A client resuming a thread that isn't held here never joins the cwd pool.
    let lone = [row(2, THIRD, "/work/app", 100)];
    let resuming = client(12, "/work/app", Some(ID), 9);
    assert_eq!(
        match_codex(&lone, std::slice::from_ref(&resuming)),
        HashMap::from([(2, None)])
    );
    // Its id still pairs it with its own thread, and the other client takes the one left.
    assert_eq!(
        match_codex(&rows, &[resuming, client(13, "/work/app", None, 1)]),
        HashMap::from([(0, Some(12)), (1, Some(13))])
    );
}

#[test]
fn a_codex_client_alone_never_marks_a_row() {
    // Only held rows are matched: a client whose cwd has no held thread marks nothing.
    let clients = [
        client(10, "/work/app", None, 1),
        client(11, "/x", Some(ID), 1),
    ];
    assert_eq!(match_codex(&[], &clients), HashMap::new());
    // A held thread with no client is running in a process that wasn't found.
    assert_eq!(
        match_codex(&[row(4, ID, "/work/app", 1)], &[]),
        HashMap::from([(4, None)])
    );
}

#[test]
fn program_resume_names_the_current_pi_or_omp_session() {
    let path = format!("/work/profiles/sessions/app/2026-12-09_{ID}.jsonl");
    for command in [
        format!("pi --agent-dir /work/profile --session {ID} --no-tools"),
        format!("/bin/node /opt/@earendil-works/pi-coding-agent/dist/bundle/cli.js --session {ID}"),
    ] {
        assert_eq!(reported(&words(&command)), Some((Program::Pi, ID.into())));
    }
    assert_eq!(
        reported(&words(&format!("pi --session {path}"))),
        Some((Program::Pi, path.clone()))
    );
    for command in [
        format!("/bin/omp --restore {path} --profile personal"),
        format!("/bin/bun /opt/@oh-my-pi/pi-coding-agent/dist/cli.js --restore {path}"),
    ] {
        assert_eq!(
            reported(&words(&command)),
            Some((Program::Omp, path.clone()))
        );
    }
    for not_a_report in [
        format!("node /opt/other/cli.js --session {ID}"),
        format!("node -e pi --session {ID}"),
        format!("pi --fork {ID}"),
        format!("pi -- --session {ID}"),
        "pi --session short".into(),
        "omp --restore".into(),
    ] {
        assert_eq!(reported(&words(&not_a_report)), None, "{not_a_report}");
    }
}

#[test]
fn a_report_tracks_a_linked_session_until_the_owner_clears_it() {
    let scratch = Scratch::resolved("wr-linked-session");
    let file = scratch.join("saved.jsonl");
    File::create(&file).unwrap();
    let link = scratch.join("link.jsonl");
    std::os::unix::fs::symlink(&file, &link).unwrap();
    let report = LiveReport::Command((Program::Omp, link.to_str().unwrap().into()));
    let target = reported_target(Program::Omp, report).unwrap();
    let row = json!({"program": "omp", "transcriptPath": file});
    assert!(target.matches(&row, &scratch));
    assert!(reported_target(Program::Pi, LiveReport::Cleared).is_none());
}

/// The extension uses this exact open mode. Ordinary reads and nonblocking writes must
/// not make an ended session appear live, and switching files must release the old one.
#[test]
fn a_reopened_transcript_is_visible_before_any_write() {
    let scratch = Scratch::resolved("wr-presence");
    let first = scratch.join("first.jsonl");
    let second = scratch.join("second.jsonl");
    std::fs::write(&first, "first").unwrap();
    std::fs::write(&second, "second").unwrap();
    let pid = std::process::id() as i32;
    let present = |file: &Path| process::nonblocking_reader(pid, |path| path == file);
    let _reader = File::open(&first).unwrap();
    let _bun_read = open_existing(&first).unwrap();
    let _writer = File::options()
        .append(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&first)
        .unwrap();
    let mut marker = File::options();
    marker
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_APPEND);
    assert!(present(&first).is_none());
    let held = marker.open(&first).unwrap();
    assert_eq!(present(&first).as_deref(), first.to_str());
    drop(held);
    let held = marker.open(&second).unwrap();
    assert!(present(&first).is_none());
    assert_eq!(present(&second).as_deref(), second.to_str());
    drop(held);
    assert!(present(&second).is_none());
}

/// Exercise both runtimes' actual descriptor flags and the agent process filter. The
/// transcript predates this launch and the command line includes no session selector.
#[test]
#[ignore = "requires Node 24 and Bun"]
fn external_extension_marks_a_reopened_session_until_exit() {
    use std::io::BufRead;
    use std::process::{Command, Stdio};

    let scratch = Scratch::resolved("wr-external-agent");
    let roots = Roots::new(&scratch, None, None, Default::default());
    let file = scratch.join("saved.jsonl");
    std::fs::write(&file, "saved").unwrap();
    for (agent, runtime) in [("pi", "node"), ("omp", "bun")] {
        let entry = scratch.join(agent);
        std::fs::write(
            &entry,
            r#"
            process.title = process.argv[2];
            import(process.argv[3]).then(({ default: extension }) => {
                const events = new Map();
                extension({ on: (name, fn) => events.set(name, fn) });
                events.get("session_start")({}, {
                    sessionManager: { getSessionFile: () => process.argv[4] }
                });
                process.stdin.resume();
                console.log("ready");
            });
        "#,
        )
        .unwrap();
        let mut launch = Command::new(runtime);
        launch
            .current_dir(scratch.as_os_str())
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap())
            .env("HOME", scratch.as_os_str())
            .arg(&entry)
            .arg(agent)
            .arg(format!(
                "{}/pi-extension/{agent}.ts",
                env!("CARGO_MANIFEST_DIR")
            ))
            .arg(&file)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        let mut start = || {
            let mut child = launch.spawn().unwrap();
            let mut ready = String::new();
            std::io::BufReader::new(child.stdout.take().unwrap())
                .read_line(&mut ready)
                .unwrap();
            assert_eq!(ready.trim(), "ready");
            child
        };
        let mut child = start();
        let reply = json!({"transcripts": [{
            "program":agent, "sessionId":ID, "transcriptPath":file, "updatedAt":1
        }]});
        let found = find_running(&reply, &roots, &|_| None);
        let pid = child.id();
        // The marker, not the original cwd or launch time, selects the row.
        let other = json!({"transcripts": [{
            "program":agent, "sessionId":OTHER, "cwd":scratch.as_os_str().to_str().unwrap(),
            "transcriptPath":scratch.join("other.jsonl"), "updatedAt":u64::MAX
        }]});
        let unrelated = find_running(&other, &roots, &|_| None);
        let mut owner = start();
        let program = if agent == "pi" {
            Program::Pi
        } else {
            Program::Omp
        };
        let shared = find_running(&reply, &roots, &|candidate| {
            (candidate == owner.id()).then(|| LiveReport::Command((program, ID.to_owned())))
        });
        assert!(owner.wait().unwrap().success());
        assert!(child.wait().unwrap().success());
        assert_eq!(shared, HashMap::from([(0, Some(owner.id()))]), "{agent}");
        assert_eq!(found, HashMap::from([(0, Some(pid))]), "{agent}");
        assert!(unrelated.is_empty(), "{agent}");
        assert!(find_running(&reply, &roots, &|_| None).is_empty());
    }
}

fn pi_rows() -> Value {
    json!([
        {"program":"pi", "sessionId": ID, "cwd":"/work/app", "updatedAt":100,
         "transcriptPath":"/other/app.jsonl"},
        {"program":"pi", "sessionId": OTHER, "cwd":"/work/app", "updatedAt":300},
        {"program":"pi", "sessionId": THIRD, "cwd":"/work/app", "updatedAt":400,
         "agentDir":"/work/pi"},
        {"program":"omp", "sessionId": OTHER, "cwd":"/work/app", "updatedAt":500},
        {"program":"pi", "sessionId": OTHER, "cwd":"/work/another", "updatedAt":600},
    ])
}

#[test]
fn pi_clients_match_exact_sessions_before_modified_files() {
    let rows = pi_rows();
    let rows = rows.as_array().unwrap();
    let default = Path::new("/h/.pi/agent");
    let find = |command: &str| {
        let argv = words(command);
        let (program, args) = pi_command(&argv).unwrap();
        let mut running = HashMap::new();
        let target = pi_target(program, args, "/work/app", "/h", &|_| None, Some(200));
        if let Some(target) = target {
            match_pi(rows, default, &[(42, target)], &mut running);
        }
        running
    };
    // A named session needn't have been touched since startup. The newer file in the
    // same folder belongs to another conversation.
    assert_eq!(
        find(&format!("pi --session {ID}")),
        HashMap::from([(0, Some(42))])
    );
    assert_eq!(
        find("node /bin/pi --session /other/app.jsonl"),
        HashMap::from([(0, Some(42))])
    );
    assert_eq!(
        find(&format!("pi --agent-dir /work/pi --session-id {THIRD}")),
        HashMap::from([(2, Some(42))])
    );
    for not_this_session in [
        format!("pi --no-session --session-id {ID}"),
        format!("pi --agent-dir /elsewhere --session {ID}"),
        format!("pi --session {THIRD}"),
        format!("pi --fork {ID}"),
        format!("pi --export /other/app.jsonl --session {ID}"),
    ] {
        assert!(find(&not_this_session).is_empty(), "{not_this_session}");
    }
}

#[test]
fn a_title_only_pi_never_takes_an_old_conversation_or_guesses_a_terminal() {
    let rows = pi_rows();
    let rows = rows.as_array().unwrap();
    let default = Path::new("/h/.pi/agent");
    let client = |started, dir: Option<&str>| {
        pi_target(
            Program::Pi,
            &[],
            "/work/app",
            "/h",
            &|key| {
                dir.filter(|_| key == "PI_CODING_AGENT_DIR")
                    .map(str::to_owned)
            },
            started,
        )
        .unwrap()
    };
    let mut running = HashMap::new();
    match_pi(
        rows,
        default,
        &[
            (7, client(Some(200), None)),
            (8, client(Some(250), Some("/work/pi"))),
        ],
        &mut running,
    );
    assert_eq!(running, HashMap::from([(1, Some(7)), (2, Some(8))]));
    // Both are possible: do not offer another Resume, or go to a guessed terminal.
    running.clear();
    match_pi(rows, default, &[(7, client(Some(50), None))], &mut running);
    assert_eq!(running, HashMap::from([(0, None), (1, None)]));
    running.clear();
    match_pi(
        rows,
        default,
        &[(7, client(Some(200), None)), (8, client(Some(250), None))],
        &mut running,
    );
    assert_eq!(running, HashMap::from([(1, None)]));
    // A current OSC 7577 owner takes precedence over an earlier, title-only peer.
    running.clear();
    match_pi(
        rows,
        default,
        &[
            (7, client(Some(50), None)),
            (8, PiTarget::Exact(Program::Pi, ID.into())),
        ],
        &mut running,
    );
    assert_eq!(running, HashMap::from([(0, Some(8)), (1, Some(7))]));
}

#[test]
fn omp_launchers_never_override_a_session_switch_or_a_free_lease() {
    let rows = json!([
        {"program":"omp", "sessionId": ID, "transcriptPath":"/sessions/a.jsonl"},
        {"program":"omp", "sessionId": OTHER, "transcriptPath":"/sessions/b.jsonl"},
    ]);
    let mut running = HashMap::from([(0, None)]);
    let launch = |id| {
        pi_target(
            Program::Omp,
            &words(&format!("--session {id}")),
            "/work/app",
            "/h",
            &|_| None,
            None,
        )
        .unwrap()
    };
    match_pi(
        rows.as_array().unwrap(),
        Path::new("/h/.pi/agent"),
        &[
            (10, launch(ID)),
            (11, launch(OTHER)),
            (
                12,
                PiTarget::Exact(Program::Omp, "/sessions/a.jsonl".into()),
            ),
        ],
        &mut running,
    );
    assert_eq!(running, HashMap::from([(0, Some(12))]));
}

fn hold_omp_lease(path: &Path) -> File {
    #[cfg(target_os = "macos")]
    {
        exclusive(path)
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::fd::AsRawFd;
        let file = File::create(path).unwrap();
        // SAFETY: flock is all integers. Zero start and length cover the whole file.
        let mut lock: libc::flock = unsafe { std::mem::zeroed() };
        lock.l_type = libc::F_WRLCK as _;
        // SAFETY: file and the lock request are live for the duration of fcntl.
        let result = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_OFD_SETLK, &raw const lock) };
        assert_eq!(result, 0);
        file
    }
}

#[test]
fn omp_lease_is_profile_independent_and_only_counts_while_exclusively_held() {
    let scratch = Scratch::resolved("wr-running-omp");
    let roots = Roots::new(&scratch, None, None, Default::default());
    let owners = scratch.join(".omp/run/session-owners");
    std::fs::create_dir_all(&owners).unwrap();
    let path = owners.join(format!("{ID}.lock"));
    let held = hold_omp_lease(&path);
    std::os::unix::fs::symlink(&path, owners.join(format!("{OTHER}.lock"))).unwrap();
    let reply = json!({"transcripts": [
        {"program":"omp", "sessionId": ID, "agentDir":"/custom/profile", "cwd":"/nowhere"},
        {"program":"omp", "sessionId": OTHER, "cwd":"/nowhere"},
        {"program":"pi", "sessionId": ID, "cwd":"/nowhere"},
    ]});
    assert_eq!(
        find_running(&reply, &roots, &|_| None),
        HashMap::from([(0, None)])
    );
    drop(held);
    // The empty sidecar persists after release. The probe must not take the lease itself.
    assert!(find_running(&reply, &roots, &|_| None).is_empty());
    hold_omp_lease(&path);
}

#[test]
fn running_names_the_terminal_session_its_pid_runs_in() {
    let mut reply = json!({"transcripts": [{"sessionId": ID}, {"sessionId": OTHER}, {"sessionId": THIRD}], "truncated": false});
    let running = HashMap::from([(0, Some(7)), (1, Some(8)), (2, None)]);
    let session_of =
        |pid: u32| (pid == 8).then(|| "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b".to_string());
    apply(&mut reply, &running, &session_of, ROOM);
    assert_eq!(reply["transcripts"][0]["running"], json!({"pid": 7}));
    assert_eq!(
        reply["transcripts"][1]["running"],
        json!({"pid": 8, "session": "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b"})
    );
    assert_eq!(reply["transcripts"][2]["running"], json!({}));
    // Past its room, no more rows are marked.
    let mut small = json!({"transcripts": [{}, {}]});
    apply(
        &mut small,
        &HashMap::from([(0, None), (1, None)]),
        &session_of,
        15,
    );
    assert_eq!(small["transcripts"][0]["running"], json!({}));
    assert!(small["transcripts"][1].get("running").is_none());
}

#[test]
fn running_objects_match_the_contract_fixture() {
    let fixture: Value = serde_json::from_str(&std::fs::read_to_string(FIXTURE).unwrap()).unwrap();
    let rows = fixture["transcripts"].as_array().unwrap();
    // Every `running` in the fixture is a `Running`, and serializes back to itself.
    let mut wanted: HashMap<usize, Option<u32>> = HashMap::new();
    let mut sessions: HashMap<u32, String> = HashMap::new();
    for (index, row) in rows.iter().enumerate() {
        let Some(value) = row.get("running") else {
            continue;
        };
        let running: Running = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(&json!(running), value);
        wanted.insert(index, running.pid);
        if let (Some(pid), Some(session)) = (running.pid, running.session) {
            sessions.insert(pid, session);
        }
    }
    assert_eq!(
        wanted.len(),
        3,
        "the fixture shows {{pid}}, {{pid, session}} and {{}}"
    );
    // What `apply` writes onto the fixture's rows without `running` is the fixture.
    let mut reply = fixture.clone();
    for row in reply["transcripts"].as_array_mut().unwrap() {
        row.as_object_mut().unwrap().remove("running");
    }
    apply(
        &mut reply,
        &wanted,
        &|pid| sessions.get(&pid).cloned(),
        ROOM,
    );
    assert_eq!(reply, fixture);
}

#[test]
fn running_rejects_unknown_keys() {
    assert!(serde_json::from_value::<Running>(json!({"pid": 1, "extra": true})).is_err());
    assert!(serde_json::from_value::<Running>(json!({"pid": "1"})).is_err());
}

#[test]
fn every_reply_is_annotated_without_failing() {
    // Over this machine's real roots, with rows that name no live conversation, the reply is
    // unchanged.
    let mut reply = json!({"transcripts": [
        {"program": "claude", "sessionId": "99999999-9999-4999-8999-999999999999", "cwd": "/nowhere"},
        {"program": "codex", "sessionId": "99999999-9999-4999-8999-999999999998", "cwd": "/nowhere",
         "codexHome": "/nonexistent-codex-home"},
    ], "truncated": false, "pending": true});
    let before = reply.clone();
    annotate(&mut reply, |_| None, |_| None);
    assert_eq!(reply, before);
}

fn mark(reply: &mut Value) {
    reply["marked"] = json!(true);
}

#[test]
fn an_annotation_in_time_is_kept() {
    static BUSY: AtomicBool = AtomicBool::new(false);
    let mut reply = json!({});
    off_the_reply_path(&mut reply, &BUSY, Duration::from_secs(5), mark);
    assert_eq!(reply, json!({"marked": true}));
    // The flag was cleared before the result came back, so the next reply annotates too.
    assert!(!BUSY.load(Ordering::Acquire));
    let mut next = json!({});
    off_the_reply_path(&mut next, &BUSY, Duration::from_secs(5), mark);
    assert_eq!(next, json!({"marked": true}));
}

#[test]
fn a_stalled_annotation_lets_the_reply_go_without_and_holds_one_thread() {
    static BUSY: AtomicBool = AtomicBool::new(false);
    let (release, stalled) = std::sync::mpsc::channel::<()>();
    let mut reply = json!({});
    // As a read from a hung mount: the reply goes out unannotated at the wait.
    off_the_reply_path(&mut reply, &BUSY, Duration::from_millis(50), move |reply| {
        let _ = stalled.recv();
        mark(reply);
    });
    assert_eq!(reply, json!({}));
    assert!(BUSY.load(Ordering::Acquire));
    // While it is stalled, another reply starts no second thread and goes without at once.
    let ran = std::sync::Arc::new(AtomicBool::new(false));
    let mut next = json!({});
    let started = std::time::Instant::now();
    off_the_reply_path(&mut next, &BUSY, Duration::from_secs(5), {
        let ran = ran.clone();
        move |reply| {
            ran.store(true, Ordering::Release);
            mark(reply);
        }
    });
    assert_eq!(next, json!({}));
    assert!(started.elapsed() < Duration::from_secs(1));
    assert!(!ran.load(Ordering::Acquire));
    // Once it ends on its own, the flag clears.
    release.send(()).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while BUSY.load(Ordering::Acquire) {
        assert!(
            std::time::Instant::now() < deadline,
            "the stalled thread never ended"
        );
        std::thread::yield_now();
    }
}

#[test]
fn a_failed_annotation_leaves_the_reply_and_frees_the_flag() {
    static BUSY: AtomicBool = AtomicBool::new(false);
    let mut reply = json!({"transcripts": []});
    off_the_reply_path(&mut reply, &BUSY, Duration::from_secs(5), |reply| {
        mark(reply);
        panic!("a bug");
    });
    assert_eq!(reply, json!({"transcripts": []}));
    assert!(!BUSY.load(Ordering::Acquire));
}

#[test]
fn a_reply_s_rows_are_found_running_from_a_home_s_files() {
    let scratch = Scratch::resolved("wr-running-home");
    let roots = Roots::new(&scratch, None, None, Default::default());
    // This test's own process is a running Claude, by a sessions file it wrote just now.
    let sessions = scratch.join(".claude/sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let pid = std::process::id();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    std::fs::write(
        sessions.join(format!("{pid}.json")),
        session_file(pid, ID, now),
    )
    .unwrap();
    // A named Codex home holds one thread's writer lock, as its app-server would.
    let codex = scratch.join("codex-work");
    let locks = codex.join("thread-writer-locks");
    std::fs::create_dir_all(&locks).unwrap();
    std::fs::write(locks.join(".coordination.lock"), "").unwrap();
    std::fs::write(locks.join(format!("{THIRD}.lock")), "").unwrap();
    let _held = exclusive(&locks.join(format!("{OTHER}.lock")));
    let home = codex.to_str().unwrap();
    let reply = json!({"transcripts": [
        {"program": "claude", "sessionId": ID, "cwd": "/work/app"},
        {"program": "claude", "sessionId": OTHER, "cwd": "/work/app"},
        {"program": "codex", "sessionId": OTHER, "cwd": "/nowhere/app", "codexHome": home, "updatedAt": 5},
        {"program": "codex", "sessionId": THIRD, "cwd": "/nowhere/app", "codexHome": home, "updatedAt": 4},
    ], "truncated": false});
    let running = find_running(&reply, &roots, &|_| None);
    // No `codex` client runs in /nowhere/app, so the held thread's process isn't found.
    assert_eq!(running, HashMap::from([(0, Some(pid)), (2, None)]));
}
