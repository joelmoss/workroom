use super::attached::{apply_size, repaint_budget, terminal_envelope};
#[cfg(feature = "terminal-state")]
use super::freeze::{HANDOFF_IMAGE_BYTES, HANDOFF_TOTAL_BYTES, carry_images, carry_listed};
use super::reader::{child_exited, child_gone};
use super::refusals::{REFUSALS_MAGIC, REFUSED_ID_WINDOW, wall_now, write_refusals};
use super::store::{RECORD_GRACE, RECORD_WAIT};
use super::*;
use crate::daemon::transport::WRITE_TIMEOUT;
#[cfg(feature = "terminal-state")]
use crate::terminal::images::{self, ImageRef};
use std::io::Write;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};
use wr_protocol::frame::{Frame, FrameKind};

fn id(byte: u8) -> SessionId {
    SessionId([byte; 16])
}

/// The reader's one look at a kill's id: nothing to wait for only when the id is neither a
/// session nor one being ended, so a kill racing in from another connection is never waited
/// on there (#283).
#[test]
fn only_an_id_neither_live_nor_ending_is_absent() {
    let store = SessionStore::new();
    let id = id(0x52);
    assert!(store.end_if_absent(id), "an unknown id");
    let ending = store.mark_ending(vec![id]);
    assert!(!store.end_if_absent(id), "an id still being ended");
    drop(ending);
    assert!(store.end_if_absent(id), "once ended");
}

/// A session ended twice over, as an id is created again while its first kill still runs, stays
/// marked as being ended until both are done: the first finishing must not let a third kill be
/// acknowledged early (#283).
#[test]
fn an_id_ended_twice_stays_marked_until_both_end() {
    let store = SessionStore::new();
    let id = id(0x51);
    let first = store.mark_ending(vec![id]);
    let second = store.mark_ending(vec![id]);
    drop(first);
    assert!(
        store.is_ending(id),
        "unmarked while the second is still ending"
    );
    drop(second);
    assert!(!store.is_ending(id), "still marked once both ended");
}

/// Waiting for kills returns as soon as none is in flight, and gives up at its deadline while
/// one still is (#283).
#[test]
fn waiting_for_kills_ends_with_them_or_at_its_deadline() {
    let store = SessionStore::new();
    assert!(
        store.wait_for_kills(Instant::now()),
        "nothing in flight to wait for"
    );
    let in_flight = store.kill_in_flight();
    let started = Instant::now();
    assert!(!store.wait_for_kills(started + Duration::from_millis(50)));
    assert!(
        started.elapsed() >= Duration::from_millis(50),
        "gave up before its deadline"
    );
    let releasing = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        drop(in_flight);
    });
    assert!(store.wait_for_kills(Instant::now() + Duration::from_secs(5)));
    releasing.join().unwrap();
}

/// A kill counted in flight is given back when its guard drops: a count that leaked would keep
/// the daemon from ever idle-exiting and every hand-off refused (#283). Counted, not flagged, so
/// one kill ending does not clear another's.
#[test]
fn a_kill_in_flight_is_given_back_when_its_guard_drops() {
    let store = SessionStore::new();
    assert!(!store.is_killing());
    let first = store.kill_in_flight();
    let second = store.kill_in_flight();
    drop(first);
    assert!(store.is_killing(), "one kill ending cleared another's");
    drop(second);
    assert!(!store.is_killing(), "the count leaked");
}

fn env() -> Vec<(OsString, OsString)> {
    vec![
        (OsString::from("TERM"), OsString::from("xterm-256color")),
        (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
    ]
}

fn spec<'a>(
    session: SessionId,
    args: &'a [OsString],
    env: &'a [(OsString, OsString)],
) -> SessionSpec<'a> {
    SessionSpec {
        id: session,
        program: OsStr::new("/bin/sh"),
        argv0: None,
        args,
        env,
        cwd: None,
        columns: 80,
        rows: 24,
        metadata: &[],
        interactive: false,
    }
}

/// A retag changes only `workroom`, adds it when absent, and what the list and a hand-off then
/// report is the new tag, not the one the session was created with.
/// Value: protects=a live session's workroom tag follows a Retag in the list and in a hand-off while title and created stay; fails_when=set_workroom changes a copy, drops another key, or ignores an absent workroom; why_new=metadata was fixed at creation, so nothing exercised a change; seam=none
#[test]
fn a_retag_changes_the_workroom_the_list_and_a_hand_off_report() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    let tagged = [
        ("workroom".to_string(), "old".to_string()),
        ("title".to_string(), "t".to_string()),
    ];
    let untagged = [("title".to_string(), "u".to_string())];
    for (n, metadata) in [(1, &tagged[..]), (2, &untagged[..])] {
        let mut s = spec(id(n), &args, &e);
        s.metadata = metadata;
        store.create(s).expect("create");
    }

    assert!(store.set_workroom(id(1), "new"));
    assert!(store.set_workroom(id(2), "added"));
    assert!(!store.set_workroom(id(3), "x"), "an unknown id");

    let value = |metadata: &[(String, String)], key: &str| {
        metadata
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.clone())
    };
    let listed = store.list();
    for (n, workroom, title) in [(1, "new", "t"), (2, "added", "u")] {
        let info = listed.iter().find(|i| i.id == id(n)).expect("listed");
        assert_eq!(value(&info.metadata, "workroom").as_deref(), Some(workroom));
        assert_eq!(value(&info.metadata, "title").as_deref(), Some(title));
        assert!(value(&info.metadata, CREATED_KEY).is_some(), "created kept");
        assert_eq!(
            info.metadata
                .iter()
                .filter(|(k, _)| k == "workroom")
                .count(),
            1
        );
    }

    let frozen = store
        .frozen(Duration::from_secs(2), |all| {
            all.iter()
                .find(|s| s.id == id(1))
                .map(|s| value(&s.metadata, "workroom"))
        })
        .expect("frozen")
        .expect("session frozen");
    assert_eq!(frozen.as_deref(), Some("new"));
    store.kill_all();
}

/// A label (#694) changes only `title`, adds it when absent and removes it when cleared; setting
/// the one a session has changes nothing. However many are set at once, the label the events
/// last told is the one the store keeps, since each is told under the store's lock.
/// Value: protects=the label every Mac shows (the last `session.labelled`) is the session's own after names set at once; fails_when=set_label tells outside the store lock (two sets told in the other order), changes another key, or reports an unchanged label as changed; why_new=a label never changed after creation; seam=none
#[test]
fn a_label_changes_only_the_title_and_the_last_told_is_the_one_kept() {
    use crate::terminal::events::{Cursor, Next, Start};
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 5")];
    let e = env();
    let tagged = [("workroom".to_string(), "wr".to_string())];
    let mut s = spec(id(1), &args, &e);
    s.metadata = &tagged;
    store.create(s).expect("create");
    let value = |key: &str| {
        let listed = store.list();
        let info = listed.iter().find(|i| i.id == id(1)).expect("listed");
        info.metadata
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.clone())
    };

    assert_eq!(store.set_label(id(1), Some("web")), Some(true), "added");
    assert_eq!(store.set_label(id(1), Some("web")), Some(false), "the same");
    assert_eq!(value("title").as_deref(), Some("web"));
    assert_eq!(value("workroom").as_deref(), Some("wr"), "kept");
    assert_eq!(store.set_label(id(1), None), Some(true), "cleared");
    assert_eq!(value("title"), None);
    assert_eq!(store.set_label(id(1), None), Some(false));
    assert_eq!(store.set_label(id(2), Some("x")), None, "an unknown id");

    let threads: Vec<_> = (0..8)
        .map(|n| {
            let store = store.clone();
            std::thread::spawn(move || {
                for round in 0..50 {
                    store.set_label(id(1), Some(&format!("{n}-{round}")));
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().expect("a labelling thread");
    }
    let hub = &store.hooks().events;
    let Next::Snapshot { sessions, .. } = hub.next(&mut Cursor::new(Start::Fresh), &|| false)
    else {
        panic!("no snapshot");
    };
    assert_eq!(
        sessions[&id(1)].listing["label"].as_str(),
        value("title").as_deref(),
        "the last told is the one kept"
    );
    store.kill_all();
}

/// A label set the moment a session is made (#694) is the one its events end on: its
/// `session.created` is told under the store's lock, so no `set_label` can land between the session
/// entering the store and the events knowing it, which would change the label with nothing told.
/// Value: protects=a label set as its session starts reaches every Mac; fails_when=created is told after the store lock is dropped (the label set in between is never told); why_new=the review of #694; seam=none
#[test]
fn a_label_set_as_its_session_is_made_is_the_one_its_events_end_on() {
    use crate::terminal::events::{Cursor, Next, Start};
    let args = [OsString::from("-c"), OsString::from("sleep 5")];
    let e = env();
    for round in 0..20u8 {
        let store = SessionStore::new();
        // Asks until its first label lands, as early as the session can take one, and no more: a
        // later one would be told and hide a first one that wasn't.
        let labeller = {
            let store = store.clone();
            std::thread::spawn(move || {
                while store.set_label(id(1), Some("early")).is_none() {
                    std::hint::spin_loop();
                }
            })
        };
        store.create(spec(id(1), &args, &e)).expect("create");
        labeller.join().expect("the labelling thread");
        let kept = store
            .list()
            .into_iter()
            .find(|info| info.id == id(1))
            .and_then(|info| {
                info.metadata
                    .into_iter()
                    .find(|(k, _)| k == "title")
                    .map(|(_, v)| v)
            });
        let Next::Snapshot { sessions, .. } = store
            .hooks()
            .events
            .next(&mut Cursor::new(Start::Fresh), &|| false)
        else {
            panic!("no snapshot");
        };
        assert_eq!(
            sessions[&id(1)].listing["label"].as_str(),
            kept.as_deref(),
            "round {round}"
        );
        store.kill_all();
    }
}

/// A hand-off's session with only what `adopt` reads from it: an 80x24 `screen`.
fn frozen_with(session: SessionId, screen: &[u8]) -> FrozenSession {
    FrozenSession {
        id: session,
        pid: 0,
        master: -1,
        columns: 80,
        rows: 24,
        screen: screen.to_vec(),
        metadata: Vec::new(),
        program_status: Store::default(),
        recipe: None,
        resume: None,
    }
}

/// Everything the session sent to its attached client.
///
/// Tests read through this rather than off the pty, because the pty has exactly one reader now
/// — the session's own — and a test competing with it for bytes would make both flaky.
#[derive(Clone, Default)]
struct Capture(Arc<Mutex<Vec<u8>>>);

impl Write for Capture {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().expect("capture").extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Capture {
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.0.lock().expect("capture")).into_owned()
    }
}

/// Attaches a capturing client, returning it and the attachment's token.
fn attach_capture(store: &SessionStore, session: SessionId) -> (Capture, u64) {
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    let (_, token) = store
        .attach(session, writer, 1, Size::cells(80, 24))
        .expect("attach");
    (capture, token)
}

/// Polls a capture until the needle shows up. The bytes carry envelope and frame headers
/// around the payload, and a substring search sees straight through them.
fn wait_for(capture: &Capture, needle: &str, timeout: Duration) -> String {
    let deadline = Instant::now() + timeout;
    loop {
        let seen = capture.text();
        if seen.contains(needle) || Instant::now() >= deadline {
            return seen;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn a_command_that_writes_before_registration_still_delivers_output_and_exit() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("echo EARLY-OUTPUT; exit 7"),
    ];
    let e = env();
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    store
        .create_then(spec(id(80), &args, &e), None, |info| {
            // Wait for pending output without consuming it. Waiting for child exit instead
            // deadlocks on macOS, where PTY close can wait for the output to be drained.
            let (pty, _, _) = store.parts(info.id).expect("new session");
            let mut descriptor = libc::pollfd {
                fd: pty.master_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                assert!(!remaining.is_zero(), "command produced no output");
                // SAFETY: one live pollfd, for a master descriptor `pty` keeps open.
                let ready =
                    unsafe { libc::poll(&mut descriptor, 1, remaining.as_millis() as libc::c_int) };
                if ready < 0
                    && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
                {
                    continue;
                }
                assert!(ready > 0, "command produced no output");
                break;
            }
            assert_ne!(descriptor.revents & libc::POLLIN, 0, "no pending output");
            store.attach(id(80), writer, 1, Size::cells(80, 24))
        })
        .expect("create and attach");
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.contains(id(80)) {
        assert!(Instant::now() < deadline, "exited session was not removed");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(capture.text().contains("EARLY-OUTPUT"));
    let exit = terminal_envelope(
        1,
        Frame::new(FrameKind::Exited, 7i32.to_be_bytes().to_vec()),
    );
    // Waited for, not asserted at once: the reader removes the session before it sends the
    // exit, so a test that sees it gone can still be a moment ahead of the frame.
    let deadline = Instant::now() + Duration::from_secs(5);
    while !capture.0.lock().unwrap().ends_with(&exit) {
        assert!(Instant::now() < deadline, "missing final exit frame");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Value: protects=session.new inherits the caller's environment even during a failed handshake;
/// fails_when=recipes are recorded only after registration or another launch loses one;
/// why_new=the drain test's child exits before another pane can use it; seam=none
#[test]
fn overlapping_launches_keep_their_recipes_even_when_registration_fails() {
    use crate::terminal::dispatch::{Launch, launch};

    let store = SessionStore::new();
    let request = |n| Launch {
        id: id(n),
        recipe: Recipe {
            shell: "/bin/sh".into(),
            environment: vec![("MARKER".into(), n.to_string().into())],
            ..Default::default()
        },
        command: "sleep 30".into(),
        run: false,
        cwd: None,
        columns: 80,
        rows: 24,
        metadata: vec![],
        resume: None,
    };
    let result: Result<(), String> = launch(&store, request(1), |_| {
        std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    launch(&store, request(2), |_| {
                        assert_eq!(store.recipe(id(1)).as_deref(), Some(&request(1).recipe));
                        Ok(())
                    })
                })
                .join()
                .unwrap()
                .unwrap();
        });
        Err("client disconnected".into())
    });
    assert_eq!(result, Err("client disconnected".into()));
    for n in [1, 2] {
        assert_eq!(store.recipe(id(n)).as_deref(), Some(&request(n).recipe));
    }
    store.kill_all();
}

/// Value: protects=an older hand-off cannot inherit another shell's environment by id;
/// fails_when=the previous session's recipe outlives its removal;
/// why_new=the table tests decode missing recipes but never reuse a live store; seam=none
#[test]
fn adopting_an_older_record_with_a_reused_id_does_not_inherit_a_recipe() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let spawn = || Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).unwrap();
    let mut frozen = frozen_with(id(7), b"");
    frozen.recipe = Some(Recipe {
        shell: "/bin/zsh".into(),
        ..Default::default()
    });
    store.adopt(spawn(), frozen).unwrap();
    assert_eq!(store.recipe(id(7)).unwrap().shell, "/bin/zsh");
    assert!(store.kill(id(7)));
    store.adopt(spawn(), frozen_with(id(7), b"")).unwrap();
    assert!(store.recipe(id(7)).is_none());
    store.kill_all();
}

#[test]
fn failed_initial_registration_still_drains_and_retires_the_session() {
    let store = SessionStore::new();
    // More than the PTY buffer: without a reader this child cannot finish.
    let args = [
        OsString::from("-c"),
        OsString::from("head -c 131072 /dev/zero"),
    ];
    let e = env();
    let result: Result<(), SessionError> = store.create_then(spec(id(81), &args, &e), None, |_| {
        Err(SessionError::RepaintFailed(id(81).to_hyphenated()))
    });
    assert!(matches!(result, Err(SessionError::RepaintFailed(_))));
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.contains(id(81)) {
        assert!(
            Instant::now() < deadline,
            "failed attach stranded its session"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn creates_and_lists_a_session() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    store.create(spec(id(1), &args, &e)).expect("create");

    let listed = store.list();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].id, id(1));
    // Stamped with when it was made, which orders the sessions a layout does not name (#255).
    let created: u128 = listed[0]
        .metadata
        .iter()
        .find(|(key, _)| key == CREATED_KEY)
        .and_then(|(_, value)| value.parse().ok())
        .expect("a created stamp");
    assert!(
        created.abs_diff(wall_now().as_millis()) < 60_000,
        "{created}"
    );
    // Created, but nobody is holding it yet: the session exists and its pty is already being
    // drained, and a client becomes attached only by attaching.
    assert!(!listed[0].attached);

    let (_client, _) = attach_capture(&store, id(1));
    assert!(store.list()[0].attached);
    store.kill_all();
}

/// The runs watcher sleeps on `Runs::wait_for_wake` while the map holds no run session; a run
/// session's creation wakes it, a shell's does not.
#[test]
fn a_run_session_wakes_the_runs_watcher_and_a_shell_does_not() {
    let store = SessionStore::new();
    let seen = store.hooks().runs.wake();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    store.create(spec(id(93), &args, &e)).expect("a shell");
    assert_eq!(store.hooks().runs.wake(), seen, "a shell is not a run");

    let (done, woke) = std::sync::mpsc::channel();
    let waiting = store.clone();
    std::thread::spawn(move || {
        waiting.hooks().runs.wait_for_wake(seen);
        let _ = done.send(());
    });
    assert!(
        woke.recv_timeout(Duration::from_millis(200)).is_err(),
        "nothing to wake for yet"
    );
    let run = [(
        crate::terminal::run::KIND_KEY.to_string(),
        crate::terminal::run::RUN_KIND.to_string(),
    )];
    store
        .create(SessionSpec {
            metadata: &run,
            ..spec(id(94), &args, &e)
        })
        .expect("a run");
    assert!(
        woke.recv_timeout(Duration::from_secs(5)).is_ok(),
        "woken by the run session"
    );

    // A signal to a finished run is what makes its supervisor write a new status: the watcher
    // asleep on the old one must hear of it, or a restarted run tab keeps showing "exited".
    let before = store.hooks().runs.wake();
    store
        .signal_run(id(94), wr_protocol::frame::RunSignal::Stop)
        .expect("signal the run");
    assert_ne!(
        store.hooks().runs.wake(),
        before,
        "a signal did not wake the watcher"
    );

    // A run that ends, on its own or killed, must wake it too: the watcher asleep on its
    // finished status is what removes its status file, which otherwise outlives the run.
    let brief = [OsString::from("-c"), OsString::from("sleep 0.5")];
    store
        .create(SessionSpec {
            metadata: &run,
            ..spec(id(99), &brief, &e)
        })
        .expect("a run that ends");
    let before = store.hooks().runs.wake();
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.hooks().runs.wake() == before {
        assert!(
            Instant::now() < deadline,
            "a run ending did not wake the watcher"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    let long = [OsString::from("-c"), OsString::from("sleep 30")];
    store
        .create(SessionSpec {
            metadata: &run,
            ..spec(id(100), &long, &e)
        })
        .expect("a run to kill");
    let before = store.hooks().runs.wake();
    assert!(store.kill(id(100)), "fixture: the run was there to kill");
    assert_ne!(
        store.hooks().runs.wake(),
        before,
        "killing a run did not wake the watcher"
    );
    // A run of its own for `kill_all`: the Stop above ended id(94) (its `sh` has no handler).
    store
        .create(SessionSpec {
            metadata: &run,
            ..spec(id(101), &long, &e)
        })
        .expect("a run for kill_all");
    let before = store.hooks().runs.wake();
    store.kill_all();
    assert_ne!(
        store.hooks().runs.wake(),
        before,
        "killing every run did not wake the watcher"
    );
}

/// The screens thread sleeps on `KeptScreens::wait_for_work` until a session prints, is resized or
/// ends; a session that has nothing to say does not wake it.
#[test]
fn output_wakes_the_screens_thread_and_silence_does_not() {
    let store = SessionStore::new();
    let seen = store.hooks().screens.work();
    let e = env();
    let quiet = [OsString::from("-c"), OsString::from("sleep 10")];
    store
        .create(spec(id(95), &quiet, &e))
        .expect("a quiet session");

    let (done, woke) = std::sync::mpsc::channel();
    let waiting = store.clone();
    std::thread::spawn(move || {
        waiting.hooks().screens.wait_for_work(seen);
        let _ = done.send(());
    });
    assert!(
        woke.recv_timeout(Duration::from_millis(300)).is_err(),
        "a session with nothing to say woke the screens thread"
    );
    // Long-lived, so within the wait only its output can be what wakes the thread, not its end.
    let talks = [OsString::from("-c"), OsString::from("echo hi; sleep 10")];
    store
        .create(spec(id(96), &talks, &e))
        .expect("a session that prints");
    assert!(
        woke.recv_timeout(Duration::from_secs(3)).is_ok(),
        "output did not wake the screens thread"
    );

    // A session ending on its own is a change too (a `kill` drops its record itself): the
    // record goes on the next pass, which the thread asleep must be woken for.
    let brief = [OsString::from("-c"), OsString::from("sleep 0.5")];
    store
        .create(spec(id(97), &brief, &e))
        .expect("a session that ends");
    let before = store.hooks().screens.work();
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.hooks().screens.work() == before {
        assert!(
            Instant::now() < deadline,
            "a session ending did not wake the screens thread"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    store.kill_all();
}

/// The screens thread sleeps until something wakes it, so two things that leave it work with
/// no output must wake it themselves: an attach's repaint, which re-inflates the shadow's
/// compressed history even when the client claims no size, and a record skipped because the
/// session's attachment was held past the pass's budget.
/// Value: protects=a quiet session's history is recompressed after a second client attaches, and its record is retried after a busy pass; fails_when=either raise is dropped; why_new=the other wake tests cover output, resize and session end only; seam=none; no_claim=the compression and the record write themselves (screens tests)
#[test]
fn an_attach_and_a_skipped_record_wake_the_screens_thread() {
    let store = SessionStore::new();
    let e = env();
    let quiet = [OsString::from("-c"), OsString::from("sleep 10")];
    store
        .create(spec(id(98), &quiet, &e))
        .expect("a quiet session");
    let (_first, _) = attach_capture(&store, id(98));
    // The first client took the size; the second claims none, so only the repaint is left.
    let before = store.hooks().screens.work();
    let (_second, _) = attach_capture(&store, id(98));
    assert_ne!(
        store.hooks().screens.work(),
        before,
        "an attach that claimed no size did not wake the screens thread"
    );

    let (_, _, attached) = store.parts(id(98)).expect("the session");
    let mut held = attached.lock().expect("attachment");
    held.changed = true;
    let before = store.hooks().screens.work();
    assert!(
        store.changed_screens().is_empty(),
        "fixture: a held attachment's record was taken"
    );
    assert_ne!(
        store.hooks().screens.work(),
        before,
        "a record skipped on a held attachment did not wake the screens thread"
    );
    drop(held);
    assert_eq!(
        store.changed_screens().len(),
        1,
        "the skipped record on the next pass"
    );
    store.kill_all();
}

#[test]
fn refuses_a_duplicate_id() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    store.create(spec(id(2), &args, &e)).expect("create");
    assert!(matches!(
        store.create(spec(id(2), &args, &e)),
        Err(SessionError::AlreadyExists(_))
    ));
    store.kill_all();
}

/// A refused id is not created again until the window has passed, and other ids are not held
/// up by it.
#[test]
fn a_refused_id_is_not_created_until_its_window_passes() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    store.refuse(id(40));
    assert!(matches!(
        store.create(spec(id(40), &args, &e)),
        Err(SessionError::Ended(_))
    ));
    store.create(spec(id(41), &args, &e)).expect("another id");
    store.refused.lock().unwrap().insert(id(40), Instant::now());
    store
        .create(spec(id(40), &args, &e))
        .expect("after the window");
    store.kill_all();
}

/// The next program to serve the socket refuses what this one did: the refusals file carries
/// them, an ended one is left behind, and a file that is not one costs only its refusals.
#[test]
fn refusals_outlive_the_store_that_made_them() {
    let dir = crate::commands::Scratch::in_temp("wr-refusals");
    let path = refusals_path(&dir.join("workroomd.sock"));

    let first = SessionStore::new();
    first.refuse(id(42));
    assert!(!path.exists(), "a store with no file wrote one");
    first.keep_refusals(path.clone());
    first.refuse(id(43));
    assert!(first.is_refused(id(42)) && first.is_refused(id(43)));

    let next = SessionStore::new();
    next.keep_refusals(path.clone());
    assert!(
        next.is_refused(id(42)),
        "the refusal made before the file was lost"
    );
    assert!(
        next.is_refused(id(43)),
        "the refusal did not reach the next store"
    );
    assert!(!next.is_refused(id(44)));

    let mut ended = HashMap::new();
    ended.insert(id(45), Instant::now());
    let later = Instant::now() + Duration::from_secs(1);
    write_refusals(&path, &ended, later).unwrap();
    let after = SessionStore::new();
    after.keep_refusals(path.clone());
    assert!(!after.is_refused(id(45)), "an ended refusal was taken up");

    // A clock set back, or a program whose clock was ahead, cannot stretch a refusal past a
    // window from now.
    let mut ahead = REFUSALS_MAGIC.to_vec();
    ahead.extend_from_slice(&id(46).0);
    let hour = wall_now() + Duration::from_secs(3600);
    ahead.extend_from_slice(&(hour.as_millis() as u64).to_be_bytes());
    std::fs::write(&path, ahead).unwrap();
    let clamped = SessionStore::new();
    clamped.keep_refusals(path.clone());
    let until = clamped.refused.lock().unwrap()[&id(46)];
    assert!(
        until <= Instant::now() + REFUSED_ID_WINDOW,
        "a refusal from a clock ahead outlasts the window"
    );

    std::fs::write(&path, b"WRRF and then nonsense").unwrap();
    let damaged = SessionStore::new();
    damaged.keep_refusals(path.clone());
    assert!(damaged.refused.lock().unwrap().is_empty());
    let _ = std::fs::remove_dir_all(&dir);
}

/// A refusal that cannot be written still refuses: the file only carries it further.
#[test]
fn a_refusal_that_cannot_be_kept_still_refuses() {
    let store = SessionStore::new();
    store.keep_refusals(std::env::temp_dir().join("wr-no-such-dir/workroomd.refused"));
    store.refuse(id(47));
    assert!(store.is_refused(id(47)));
}

/// Value: protects=a hand-off keeps an image's rows, with no pixels in the table (#551);
/// fails_when=adopt stops reading the pixels from the pty; why_new=no adoption test had an
/// image; seam=none; no_claim=a real exec, which tests/hand_off.rs covers without images
/// Value: protects=a hand-off's next program tells the app the resume record the old one held,
/// whole, from its first snapshot (#824): the boot is carried, so the app trusts its null, and a
/// record the program status lost would wipe every tab's saved record on every app update;
/// fails_when=`adopt` stops copying the carried record into the program status; why_new=the
/// record's carrying is tested in `resume`, not that the app still hears it; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn an_adopted_session_publishes_the_resume_record_it_carried() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    let frozen = FrozenSession {
        resume: Some(crate::terminal::resume::Carried::for_test("a-token", 0)),
        ..frozen_with(id(11), b"")
    };
    store.adopt(pty, frozen).expect("adopt");
    let (_, event) = store
        .program_status_events()
        .into_iter()
        .find(|(session, _)| *session == id(11))
        .expect("the adopted session");
    let event: serde_json::Value = serde_json::from_slice(&event).unwrap();
    assert_eq!(
        event["resume"]["argv"],
        serde_json::json!(["claude", "--resume", "a-session"]),
        "{event}"
    );
    assert_eq!(event["resume"]["cwd"], "/work", "{event}");
    store.kill_all();
}

/// Value: protects=a restored shell still waiting for its resume's helper (a startup passphrase)
/// at a hand-off keeping the record it was seeded with in its status, from the next program's
/// first snapshot, and its launch file: the boot is carried, so the app trusts a null and would
/// drop the tab's saved record; fails_when=`adopt` restores only a reported record, or the next
/// program forgets the waiting resume; why_new=#832 review (a pending resume was lost at a
/// hand-off); seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn an_adopted_session_still_waiting_for_its_resume_keeps_its_seeded_record() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    let seeded = crate::terminal::resume::Whole {
        argv: vec!["claude".into(), "--resume".into(), "waiting".into()],
        cwd: Some("/w".into()),
        reported_at_ms: 1_795_543_200_000,
    };
    let file = "/private/launch/resume-file.json";
    let frozen = FrozenSession {
        resume: Some(crate::terminal::resume::Carried::waiting_for_test(
            "a-token", &seeded, file,
        )),
        ..frozen_with(id(12), b"")
    };
    store.adopt(pty, frozen).expect("adopt");
    let (_, event) = store
        .program_status_events()
        .into_iter()
        .find(|(session, _)| *session == id(12))
        .expect("the adopted session");
    let event: serde_json::Value = serde_json::from_slice(&event).unwrap();
    assert_eq!(
        event["resume"]["argv"],
        serde_json::json!(["claude", "--resume", "waiting"]),
        "{event}"
    );
    assert_eq!(event["resume"]["cwd"], "/w", "{event}");
    let resume = lock_or_recover(&store.sessions)
        .get(&id(12))
        .map(|session| Arc::clone(&session.resume))
        .expect("the session");
    assert_eq!(
        lock_or_recover(&resume)
            .as_ref()
            .and_then(crate::terminal::resume::Resume::waiting_file),
        Some(std::path::PathBuf::from(file)),
        "it still waits for its helper"
    );
    store.kill_all();
}

#[cfg(feature = "terminal-state")]
#[test]
fn adopting_takes_the_pixels_from_the_pty_before_the_screen() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    pty.resize(Size {
        columns: 80,
        rows: 24,
        x_pixels: 800,
        y_pixels: 480,
    })
    .expect("resize");
    // 40x40 pixels, so 2 rows tall at 10x20 a cell: BELOW is on the third row.
    let mut screen = b"\x1b_Ga=T,f=24,s=40,v=40,i=7,q=2;".to_vec();
    screen.extend_from_slice(&[b'A'; 6400]);
    screen.extend_from_slice(b"\x1b\\\r\nBELOW");
    store
        .adopt(pty, frozen_with(id(10), &screen))
        .expect("adopt");

    let mut client = crate::terminal::vt::ShadowTerminal::new(80, 24).expect("client");
    client.write(&store.replay_bytes(id(10)));
    let row = client
        .visible_text()
        .lines()
        .position(|line| line.contains("BELOW"));
    assert_eq!(row, Some(2));
    store.kill_all();
}

/// What a client was sent, out of its envelopes and frames.
#[cfg(feature = "terminal-state")]
fn sent_bytes(capture: &Capture) -> Vec<u8> {
    use wr_protocol::envelope::EnvelopeDecoder;
    use wr_protocol::frame::FrameDecoder;
    let mut envelopes = EnvelopeDecoder::new();
    envelopes.push(&capture.0.lock().expect("capture"));
    let mut frames = FrameDecoder::new();
    while let Ok(Some(envelope)) = envelopes.next_envelope() {
        frames.push(&envelope.payload);
    }
    let mut out = Vec::new();
    while let Ok(Some(frame)) = frames.next_frame() {
        if frame.kind == FrameKind::Output {
            out.extend_from_slice(&frame.payload);
        }
    }
    out
}

/// A raw 2x2 image, shown where the cursor is.
#[cfg(feature = "terminal-state")]
fn program_image(id: u32) -> Vec<u8> {
    let mut out = format!("\x1b_Ga=T,f=24,s=2,v=2,i={id},q=2;").into_bytes();
    out.extend_from_slice(&[b'A'; 16]);
    out.extend_from_slice(b"\x1b\\");
    out
}

/// Noise, so its PNG takes several chunks and leaves a load open between them.
#[cfg(feature = "terminal-state")]
fn noise_image(id: u32) -> Vec<u8> {
    let mut noise = format!("\x1b_Ga=T,f=24,s=100,v=100,i={id},q=2;").into_bytes();
    let mut seed = 0x2545_F491_u32;
    let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    noise.extend((0..40_000).map(|_| {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        alphabet[(seed % 64) as usize]
    }));
    noise.extend_from_slice(b"\x1b\\");
    noise
}

/// 10x20 pixels a cell, as a client's: an image covers no cells at zero.
#[cfg(feature = "terminal-state")]
const PIXEL_SIZE: Size = Size {
    columns: 80,
    rows: 24,
    x_pixels: 800,
    y_pixels: 480,
};

/// `attach_capture` for a client that says its pixels, as a real one does.
#[cfg(feature = "terminal-state")]
fn attach_with_pixels(store: &SessionStore, session: SessionId) -> (Capture, u64) {
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    let (_, token) = store
        .attach(session, writer, 1, PIXEL_SIZE)
        .expect("attach");
    (capture, token)
}

#[cfg(feature = "terminal-state")]
fn shadow_write(store: &SessionStore, session: SessionId, bytes: &[u8]) {
    let shadow = store.shadow(session).expect("shadow");
    let mut shadow = shadow.lock().expect("shadow");
    shadow.resize(PIXEL_SIZE);
    shadow.write(bytes);
}

/// Lets a test act between a client's first image chunk and the rest.
#[cfg(feature = "terminal-state")]
#[derive(Clone)]
struct GatedCapture {
    capture: Capture,
    reached: Arc<std::sync::atomic::AtomicBool>,
    open: Arc<std::sync::atomic::AtomicBool>,
}

#[cfg(feature = "terminal-state")]
impl Write for GatedCapture {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let written = self.capture.write(bytes)?;
        if has(bytes, b"a=t,f=100") {
            self.reached.store(true, Ordering::SeqCst);
            while !self.open.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        Ok(written)
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Value: protects=an image on screen comes back after a reattach, after its text (#551);
/// fails_when=the transfer, its order or its placement breaks; why_new=no test restored an
/// image; seam=none; no_claim=the app's drawing, checked in the app
#[cfg(feature = "terminal-state")]
#[test]
fn a_reattaching_client_gets_its_text_then_its_image() {
    let store = SessionStore::new();
    sized_session(&store, id(37));
    shadow_write(&store, id(37), &program_image(7));
    shadow_write(&store, id(37), b"\r\nBELOW");

    let (capture, _) = attach_with_pixels(&store, id(37));
    let sent = wait_for_bytes(b"a=p,i=7", || sent_bytes(&capture));
    let at = |needle: &[u8]| sent.windows(needle.len()).position(|w| w == needle);
    let text = at(b"BELOW").expect("the text");
    let chunk = at(b"a=t,f=100,i=7").expect("the image");
    let placed = at(b"a=p,i=7").expect("its placement");
    assert_eq!(at(images::ABORT), Some(0), "first, for a cut-off transfer");
    assert!(text < chunk && chunk < placed, "{sent:?}");

    let mut client = crate::terminal::vt::ShadowTerminal::new(80, 24).expect("client");
    client.set_cell_pixels(10, 20);
    client.resize(80, 24);
    client.write(&sent);
    assert_eq!(client.visible_images().len(), 1);
    assert!(client.visible_text().contains("BELOW"));
    store.kill_all();
}

/// Value: protects=a session with no images sends no image bytes; fails_when=a transfer starts
/// regardless; why_new=new; seam=none; no_claim=none beyond protects
#[cfg(feature = "terminal-state")]
#[test]
fn a_session_without_images_starts_no_transfer() {
    let store = SessionStore::new();
    sized_session(&store, id(38));
    shadow_write(&store, id(38), b"text");
    let (capture, _) = attach_capture(&store, id(38));
    let (_, _, attached) = store.parts(id(38)).expect("parts");
    assert!(attached.lock().expect("lock").clients[0].transfer.is_none());
    assert!(!has(&sent_bytes(&capture), b"a=t"));
    store.kill_all();
}

/// Value: protects=image bytes never land inside a long sequence (#551); fails_when=the
/// reader's ground check goes, or uses the capped continuation; why_new=the terminal test
/// covers the check, not the reader's use of it; seam=none; no_claim=none beyond protects
#[cfg(feature = "terminal-state")]
#[test]
fn image_data_waits_through_an_unfinished_8_kb_sequence() {
    let store = SessionStore::new();
    sized_session(&store, id(39));
    shadow_write(&store, id(39), &program_image(7));
    let mut long = b"\x1b]52;c;".to_vec();
    long.extend(std::iter::repeat_n(b'A', 8192));
    shadow_write(&store, id(39), &long);

    let (capture, _) = attach_with_pixels(&store, id(39));
    std::thread::sleep(Duration::from_millis(300));
    store
        .with_pty(id(39), |pty| pty.wake_reader())
        .expect("session");
    std::thread::sleep(Duration::from_millis(100));
    assert!(!has(&sent_bytes(&capture), b"a=t"), "mid-sequence");

    shadow_write(&store, id(39), b"\x07");
    store
        .with_pty(id(39), |pty| pty.wake_reader())
        .expect("session");
    assert!(has(
        &wait_for_bytes(b"a=t", || sent_bytes(&capture)),
        b"a=t"
    ));
    store.kill_all();
}

/// A session that prints `image` when it is sent a line.
#[cfg(feature = "terminal-state")]
fn session_printing_on_input(store: &SessionStore, session: SessionId, image: &[u8]) {
    let octal: String = image.iter().map(|byte| format!("\\{byte:03o}")).collect();
    // No echo, which would be output of its own ahead of the image.
    let script = format!("stty -echo; read line; printf '{octal}'; sleep 30");
    let args = [OsString::from("-c"), OsString::from(script)];
    let e = env();
    store.create(spec(session, &args, &e)).expect("create");
}

/// Value: protects=a program's image survives our transfer, the one case that can lose its
/// data (#551); fails_when=the stop or its abort goes; why_new=new; seam=none;
/// no_claim=real Ghostty, the same engine at the same revision
#[cfg(feature = "terminal-state")]
#[test]
fn a_programs_image_ends_a_transfer_with_an_abort_ahead_of_it() {
    let store = SessionStore::new();
    session_printing_on_input(&store, id(40), &program_image(99));
    shadow_write(&store, id(40), &noise_image(7));

    let gate = GatedCapture {
        capture: Capture::default(),
        reached: Arc::default(),
        open: Arc::default(),
    };
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(gate.clone())));
    let (_, token) = store.attach(id(40), writer, 1, PIXEL_SIZE).expect("attach");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !gate.reached.load(Ordering::SeqCst) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(gate.reached.load(Ordering::SeqCst), "no transfer began");
    store.write_input(id(40), token, b"go\n");
    std::thread::sleep(Duration::from_millis(100));
    gate.open.store(true, Ordering::SeqCst);

    let sent = wait_for_bytes(b"i=99", || sent_bytes(&gate.capture));
    let at = |needle: &[u8]| sent.windows(needle.len()).rposition(|w| w == needle);
    let program = at(b"i=99").expect("the program's image");
    assert!(at(images::ABORT) < Some(program), "the abort goes first");
    assert!(!has(&sent[program..], b"m=1"), "no chunk after it");

    let mut client = crate::terminal::vt::ShadowTerminal::new(80, 24).expect("client");
    client.set_cell_pixels(10, 20);
    client.resize(80, 24);
    client.write(&sent);
    let stored = client.visible_images();
    assert!(stored.iter().any(|image| image.id == 99), "{stored:?}");
    store.kill_all();
}

/// Value: protects=a stopped transfer sends no more, and the program's image is stored;
/// fails_when=the reader keeps sending, or an abort lands late; why_new=new; seam=none;
/// no_claim=none beyond protects
#[cfg(feature = "terminal-state")]
#[test]
fn a_held_transfer_is_dropped_when_a_program_sends_an_image() {
    let store = SessionStore::new();
    // Finishes the sequence below in the same read as its image.
    let output = [b"1m".as_slice(), &program_image(99)].concat();
    session_printing_on_input(&store, id(41), &output);
    shadow_write(&store, id(41), &program_image(7));
    // Held from the start, so the program's image arrives before any chunk.
    shadow_write(&store, id(41), b"\x1b[3");
    let (capture, token) = attach_with_pixels(&store, id(41));
    std::thread::sleep(Duration::from_millis(200));

    store.write_input(id(41), token, b"go\n");
    let sent = wait_for_bytes(b"i=99", || sent_bytes(&capture));
    assert!(has(&sent, b"i=99"), "{sent:?}");
    store
        .with_pty(id(41), |pty| pty.wake_reader())
        .expect("session");
    std::thread::sleep(Duration::from_millis(200));
    assert!(!has(&sent_bytes(&capture), b"i=7,"), "dropped");

    let (_, _, attached) = store.parts(id(41)).expect("parts");
    assert!(attached.lock().expect("lock").clients[0].transfer.is_none());
    store.kill_all();
}

/// Value: protects=a hand-off carries images, ahead of the continuation (#551);
/// fails_when=carry_images goes, or splices after the continuation; why_new=new; seam=none;
/// no_claim=a real exec and its check, which tests/hand_off.rs runs without images
#[cfg(feature = "terminal-state")]
#[test]
fn a_hand_off_carries_images_ahead_of_the_continuation() {
    let store = SessionStore::new();
    sized_session(&store, id(42));
    shadow_write(&store, id(42), &program_image(7));
    shadow_write(&store, id(42), b"\r\nBELOW\x1b[3");

    let screen = store
        .frozen(Duration::from_secs(1), |sessions| {
            sessions[0].screen.clone()
        })
        .expect("frozen");
    assert!(has(&screen, b"a=t,f=100,i=7"), "the pixels");
    assert!(has(&screen, b"a=p,i=7"), "the placement");
    assert!(screen.ends_with(b"\x1b[3"), "the continuation stays last");
    store.kill_all();

    let adopted = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    pty.resize(PIXEL_SIZE).expect("resize");
    adopted
        .adopt(pty, frozen_with(id(42), &screen))
        .expect("adopt");
    let shadow = adopted.shadow(id(42)).expect("shadow");
    assert_eq!(shadow.lock().expect("shadow").visible_images().len(), 1);
    adopted.kill_all();
}

/// Value: protects=a hand-off out of time keeps its text; fails_when=carry_images ignores its
/// deadline; why_new=new; seam=none; no_claim=the measured freeze, reported in the PR
#[cfg(feature = "terminal-state")]
#[test]
fn a_hand_off_past_its_image_deadline_keeps_the_text() {
    let shadow = Arc::new(Mutex::new(Shadow::new(80, 24)));
    {
        let mut shadow = shadow.lock().expect("shadow");
        shadow.resize(PIXEL_SIZE);
        shadow.write(&program_image(7));
    }
    let mut sessions = [frozen_with(id(43), b"text")];
    carry_images(
        &[&shadow],
        &mut sessions,
        Instant::now(),
        HANDOFF_IMAGE_BYTES,
    );
    assert_eq!(sessions[0].screen, b"text");

    let later = Instant::now() + Duration::from_secs(5);
    carry_images(&[&shadow], &mut sessions, later, 10);
    assert_eq!(sessions[0].screen, b"text", "past its total");

    carry_images(&[&shadow], &mut sessions, later, HANDOFF_IMAGE_BYTES);
    assert!(has(&sessions[0].screen, b"a=t,f=100,i=7"), "fixture");
}

/// Value: protects=an image that cannot be sent costs that image alone; fails_when=one failure
/// ends the pass; why_new=the other test has one image; seam=none; no_claim=none beyond protects
#[cfg(feature = "terminal-state")]
#[test]
fn a_hand_off_skips_an_image_it_cannot_send_and_carries_the_rest() {
    let broken = Arc::new(Mutex::new(Shadow::new(80, 24)));
    let good = Arc::new(Mutex::new(Shadow::new(80, 24)));
    for (shadow, id) in [(&broken, 7), (&good, 8)] {
        let mut shadow = shadow.lock().expect("shadow");
        shadow.resize(PIXEL_SIZE);
        shadow.write(&program_image(id));
    }
    let mut sessions = [frozen_with(id(44), b""), frozen_with(id(45), b"")];
    let later = Instant::now() + Duration::from_secs(5);
    // Replaced since it was listed, so it has nothing to send.
    let stale = ImageRef {
        id: 7,
        generation: u64::MAX,
    };
    let listed = good.lock().expect("shadow").visible_images()[0];
    carry_listed(
        &[&broken, &good],
        &mut sessions,
        vec![(0, stale), (1, listed)],
        later,
        HANDOFF_IMAGE_BYTES,
    );
    assert_eq!(sessions[0].screen, b"", "that image alone");
    assert!(has(&sessions[1].screen, b"i=8"));
}

/// Value: protects=a program image split across two reads survives an open load (#551), the
/// one way left to lose it; fails_when=a read ending on ESC does not close the load;
/// why_new=the other test has the whole string in one read; seam=none; no_claim=real Ghostty
#[cfg(feature = "terminal-state")]
#[test]
fn a_programs_image_split_after_its_escape_still_survives_a_transfer() {
    let store = SessionStore::new();
    let rest = &program_image(99)[1..];
    let octal: String = rest.iter().map(|byte| format!("\\{byte:03o}")).collect();
    let script =
        format!("stty -echo; read line; printf '\\033'; sleep 0.3; printf '{octal}'; sleep 30");
    let args = [OsString::from("-c"), OsString::from(script)];
    let e = env();
    store.create(spec(id(46), &args, &e)).expect("create");
    shadow_write(&store, id(46), &noise_image(7));

    let gate = GatedCapture {
        capture: Capture::default(),
        reached: Arc::default(),
        open: Arc::default(),
    };
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(gate.clone())));
    let (_, token) = store.attach(id(46), writer, 1, PIXEL_SIZE).expect("attach");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !gate.reached.load(Ordering::SeqCst) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(gate.reached.load(Ordering::SeqCst), "no transfer began");
    store.write_input(id(46), token, b"go\n");
    std::thread::sleep(Duration::from_millis(100));
    gate.open.store(true, Ordering::SeqCst);

    let sent = wait_for_bytes(b"i=99", || sent_bytes(&gate.capture));
    let mut client = crate::terminal::vt::ShadowTerminal::new(80, 24).expect("client");
    client.set_cell_pixels(10, 20);
    client.resize(80, 24);
    client.write(&sent);
    let stored = client.visible_images();
    assert!(stored.iter().any(|image| image.id == 99), "{stored:?}");
    store.kill_all();
}

/// A shell's OSC 133 marks come with its program status across a hand-off, so the next program
/// takes a `command_finished` wait on it (#690) before the shell's next prompt: here the frozen
/// screen has no mark in it, as a cleared one hasn't.
#[cfg(feature = "terminal-state")]
#[test]
fn an_adopted_session_keeps_its_shells_marks() {
    let mut status = Store::default();
    status.apply(crate::terminal::program_status::Event::Prompt, 0);
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let store = SessionStore::new();
    for (n, marks) in [(84, Store::default()), (85, status)] {
        let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
        let frozen = FrozenSession {
            program_status: marks,
            ..frozen_with(id(n), b"")
        };
        store.adopt(pty, frozen).expect("adopt");
    }
    let marked = |n| lock_or_recover(&store.shadow(id(n)).expect("adopted")).has_shell_marks();
    let (none, some) = (marked(84), marked(85));
    store.kill_all();
    assert!(!none, "a shell that sent no marks has none");
    assert!(some, "the marks were lost across the hand-off");
}

/// Adopting a hand-off's session under an id already in use is refused, as creating one is.
#[test]
fn adopt_refuses_a_duplicate_id() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 2")];
    let e = env();
    store.create(spec(id(9), &args, &e)).expect("create");
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    let pid = pty.child_pid();
    assert!(matches!(
        store.adopt(pty, frozen_with(id(9), b"")),
        Err(SessionError::AlreadyExists(_))
    ));
    // The refused pty was dropped, which hangs its shell up; reap it so no zombie is left.
    // SAFETY: a null status pointer is allowed, and `pid` is this test's own child.
    unsafe { libc::waitpid(pid, std::ptr::null_mut(), 0) };
    store.kill_all();
}

/// A hand-off keeps the busy indicator: the screen a session is frozen with, adopted by the
/// next program, replays its last OSC 9;4 report, so a client that attaches afterwards is told
/// the session is busy (#359). Unlike the on-disk record, a hand-off's screen is the live
/// replay (`live_replay`), which keeps the report while its sender owns the pty.
/// Value: protects=a session adopted from a frozen screen replays the progress report it was frozen with; fails_when=frozen() captures record() instead of the live replay, or adopt() drops the report; why_new=hand_off.rs checks pids and exit codes, not what an adopted screen replays; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn an_adopted_session_replays_the_progress_report_it_was_frozen_with() {
    let before = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("printf 'WORKING\\033]9;4;3\\033\\\\'; sleep 5"),
    ];
    let e = env();
    before.create(spec(id(81), &args, &e)).expect("create");
    let started = Instant::now();
    let screen = loop {
        let frozen = before
            .frozen(Duration::from_secs(2), |all| all[0].screen.clone())
            .expect("frozen");
        if has(&frozen, b"WORKING") || started.elapsed() > Duration::from_secs(5) {
            break frozen;
        }
        std::thread::sleep(Duration::from_millis(50));
    };

    let after = SessionStore::new();
    let sleep = [OsString::from("-c"), OsString::from("sleep 5")];
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &sleep, &e, None, 80, 24).expect("pty");
    after
        .adopt(pty, frozen_with(id(81), &screen))
        .expect("adopt");

    let replay = after.replay_bytes(id(81));
    assert!(
        has(&replay, b"WORKING"),
        "fixture: nothing was frozen; got {replay:?}"
    );
    assert!(
        has(&replay, b"\x1b]9;4;3"),
        "the adopted session lost its progress report; got {replay:?}"
    );
    before.kill_all();
    after.kill_all();
}

/// `line {n}`, then cells alternating between two truecolour styles to 80 columns: about
/// 1.3 KB a row once formatted, so 3,000 rows are more than a sixth of `HANDOFF_TOTAL_BYTES`.
#[cfg(feature = "terminal-state")]
fn dense_line(n: usize) -> String {
    let cells: String = (13..80)
        .map(|c| {
            if c % 2 == 0 {
                "\x1b[38;2;255;128;0mx"
            } else {
                "\x1b[38;2;0;128;255mx"
            }
        })
        .collect();
    format!("\x1b[mline {n:<6} {cells}\x1b[m\r\n")
}

/// Taking a session's record compresses its shadow in the same hold, so the pages the record
/// re-inflated are not kept through every record's disk write and sync that follow.
///
/// Value: protects=changed_screens leaves each recorded shadow compressed; fails_when=the
/// compress after record() is dropped (the tick's later pass hides it); why_new=the tick test
/// runs both passes; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn taking_a_record_leaves_the_shadow_compressed() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 10")];
    let e = env();
    store.create(spec(id(120), &args, &e)).expect("create");
    let shadow = store.shadow(id(120)).expect("shadow");
    {
        let mut shadow = shadow.lock().expect("shadow");
        for n in 0..20_000 {
            shadow.write(format!("line {n} {}\r\n", "z".repeat(60)).as_bytes());
        }
        shadow.compress();
    }
    store.mark_changed(id(120));
    let taken = store.changed_screens();
    let memory = shadow.lock().expect("shadow").memory().expect("memory");
    store.kill_all();
    assert_eq!(taken.len(), 1, "fixture: the record was not taken");
    assert!(
        memory.primary_resident_bytes < 4 << 20,
        "{} bytes resident after taking the record",
        memory.primary_resident_bytes
    );
}

/// A hand-off shares `HANDOFF_TOTAL_BYTES` between its sessions, each carrying the newest
/// history that fits its share, and one that runs out of time still happens: the sessions it
/// reaches late carry their screen alone, and one under a full-screen program its alternate
/// screen alone, without the primary's paint and the copy of the terminal it costs.
///
/// Value: protects=hand-off screens within their share with their newest history, and a late
/// hand-off that still happens; fails_when=the share is not applied, the deadline is not
/// checked, or a late hand-off drops a session or is refused; why_new=hand-off screens were
/// never bounded; seam=frozen_formatting's deadline
#[cfg(feature = "terminal-state")]
#[test]
fn a_hand_off_shares_its_budget_and_still_happens_out_of_time() {
    const SESSIONS: u8 = 6;
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 10")];
    let e = env();
    for n in 0..SESSIONS {
        store.create(spec(id(100 + n), &args, &e)).expect("create");
        let shadow = store.shadow(id(100 + n)).expect("shadow");
        let mut shadow = shadow.lock().expect("shadow");
        for line in 0..3_000 {
            shadow.write(dense_line(line).as_bytes());
        }
        if n == 0 {
            shadow.write(b"\x1b[?1049h\x1b[HVIM");
        }
    }
    let screens = |all: &[FrozenSession]| -> Vec<(SessionId, Vec<u8>)> {
        all.iter().map(|s| (s.id, s.screen.clone())).collect()
    };

    let share = HANDOFF_TOTAL_BYTES / usize::from(SESSIONS);
    // Check the byte budget without racing the production formatting deadline under load.
    // The zero deadline below tests the screen-only fallback separately.
    let format_budget = Duration::from_secs(10);
    let frozen = store
        .frozen_formatting(Duration::from_secs(2), format_budget, screens)
        .expect("frozen");
    assert_eq!(frozen.len(), usize::from(SESSIONS));
    for (session, screen) in &frozen {
        assert!(
            screen.len() <= share,
            "{session:?}: {} bytes, share {share}",
            screen.len()
        );
        assert!(
            has(screen, b"line 2999 ") && has(screen, b"line 2900 "),
            "{session:?}: the newest history is missing (formatting budget: {format_budget:?})"
        );
        assert!(
            !has(screen, b"line 0 "),
            "{session:?}: fixture: the whole history fit its share"
        );
    }
    let full_screen = frozen.iter().find(|(session, _)| *session == id(100));
    assert!(
        full_screen.is_some_and(|(_, screen)| has(screen, b"VIM")),
        "the full-screen session lost its alternate screen"
    );

    let late = store
        .frozen_formatting(Duration::from_secs(2), Duration::ZERO, screens)
        .expect("a hand-off out of time still happens");
    assert_eq!(late.len(), usize::from(SESSIONS));
    for (session, screen) in &late {
        assert!(
            !has(screen, b"line 2900 "),
            "{session:?}: history carried past the deadline"
        );
        if *session == id(100) {
            assert!(
                has(screen, b"VIM") && !has(screen, b"line 2999 "),
                "the full-screen session painted its primary past the deadline"
            );
            assert!(
                has(screen, b"\x1b[?1049h"),
                "the full-screen session lost its switch to the alternate screen"
            );
        } else {
            assert!(
                has(screen, b"line 2999 "),
                "{session:?}: the screen is missing"
            );
        }
    }
    store.kill_all();
}

/// Not a test: prints how long a hand-off of ten full-history sessions under full-screen
/// programs takes to capture its screens, and to encode and write its table: the case
/// `HANDOFF_FORMAT_DEADLINE` and `TABLE_WRITE_ALLOWANCE` bound. Run it in release:
/// `WORKROOMD_HAS_TERMINAL_STATE=1 cargo test --manifest-path vcs/Cargo.toml -p workroom
/// --features terminal-state --release --lib measure_hand_off -- --ignored --nocapture`
#[cfg(feature = "terminal-state")]
#[test]
#[ignore = "a measurement, run by hand in release"]
fn measure_hand_off() {
    const SESSIONS: u8 = 10;
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 60")];
    let e = env();
    for n in 0..SESSIONS {
        store.create(spec(id(150 + n), &args, &e)).expect("create");
        let shadow = store.shadow(id(150 + n)).expect("shadow");
        let mut shadow = shadow.lock().expect("shadow");
        shadow.resize(Size::cells(200, 50));
        for line in 0..150_000 {
            let pad = "x".repeat(line % 120);
            shadow.write(format!("\x1b[3{}mline {line}\x1b[0m {pad}\r\n", line % 8).as_bytes());
        }
        shadow.write(b"\x1b[?1049h\x1b[H");
        for line in 0..49 {
            shadow.write(dense_line(line).as_bytes());
        }
        shadow.compress();
    }
    let started = Instant::now();
    let (captured, frozen) = store
        .frozen(Duration::from_secs(2), |all| {
            (started.elapsed(), all.to_vec())
        })
        .expect("frozen");
    let painted = frozen
        .iter()
        .filter(|session| has(&session.screen, b"line 149999"))
        .count();
    let bytes: usize = frozen.iter().map(|session| session.screen.len()).sum();
    println!(
        "captured {SESSIONS} sessions in {captured:?}: {painted} with their primary's \
             history, {:.2} MiB in all",
        bytes as f64 / f64::from(1 << 20)
    );
    let table = crate::daemon::handoff::Table {
        listener: -1,
        lock: -1,
        boot: None,
        sessions: frozen,
        events: None,
    };
    let scratch = crate::commands::Scratch::in_temp("wr-measure-table");
    let path = scratch.join("table");
    let started = Instant::now();
    std::fs::write(&path, table.encode()).expect("write");
    println!("encoded and wrote the table in {:?}", started.elapsed());
    store.kill_all();
}

/// `/bin/sh -c` for a session whose job-controlled child (reporting busy first when `report`)
/// waits for `gate` to exist and then exits without a REMOVE, as a killed daemon does. `set -m` puts the
/// child in its own foreground group, as a program started from an interactive shell is. The
/// gate, not a sleep, decides when it exits, so a loaded test run cannot outpace it.
#[cfg(feature = "terminal-state")]
fn reporter_args(gate: &std::path::Path, report: bool) -> [OsString; 2] {
    let report = if report {
        r#"printf "\033]9;4;3\033\\\\"; "#
    } else {
        ""
    };
    [
        OsString::from("-c"),
        OsString::from(format!(
            r#"set -m; /bin/sh -c '{report}until [ -e "{}" ]; do sleep 0.02; done'; echo GONE; sleep 5"#,
            gate.display()
        )),
    ]
}

#[cfg(feature = "terminal-state")]
fn has(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// Polls `read` for up to 5 s until `needle` is in it, and returns the last read.
#[cfg(feature = "terminal-state")]
fn wait_for_bytes(needle: &[u8], mut read: impl FnMut() -> Vec<u8>) -> Vec<u8> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut bytes = read();
    while !has(&bytes, needle) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
        bytes = read();
    }
    bytes
}

/// Whether `id`'s first record may alert, as the app is told: polls until the session reports.
#[cfg(feature = "terminal-state")]
fn first_record_notifies(store: &SessionStore, id: SessionId) -> Option<bool> {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let notify = store
            .program_status_events()
            .into_iter()
            .find(|(session, _)| *session == id)
            .and_then(|(_, event)| {
                let event: serde_json::Value = serde_json::from_slice(&event).ok()?;
                event["records"][0]["notify"].as_bool()
            });
        if notify.is_some() || Instant::now() > deadline {
            return notify;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// An unprobed request alerts once the tick finds its sender still running in the foreground
/// after the grace, unless the sender is the session's interactive shell itself (#481): a
/// `printf` from a shell is not a program waiting. A run command's child is the program.
/// Value: protects=Codex requests alert and a shell's printf never does; fails_when=the tick never promotes, or excludes a run command's child, or not a shell's; why_new=the Store tests inject eligibility; seam=none; no_claim=Codex itself (a printf stands in)
#[cfg(feature = "terminal-state")]
#[test]
fn the_tick_promotes_a_running_sender_but_never_the_shell() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        // Longer than any loaded run can take to get here; `kill_all` ends it.
        OsString::from(r#"printf "\033]7501;state=blocked\033\\"; sleep 60"#),
    ];
    let e = env();
    for (n, interactive) in [(91, true), (92, false)] {
        store
            .create(SessionSpec {
                interactive,
                ..spec(id(n), &args, &e)
            })
            .expect("create");
        assert_eq!(
            first_record_notifies(&store, id(n)),
            Some(false),
            "fixture: no unprobed request"
        );
    }
    // Requests waiting out their grace owe the screens thread another pass, or it sleeps on
    // them and the alert never comes for a program that prints nothing more.
    assert!(
        store.promote_unprobed(Instant::now()),
        "a request within its grace left no pass owed"
    );
    store.promote_unprobed(Instant::now() + crate::terminal::program_status::limits::GRACE);
    let shell = first_record_notifies(&store, id(91));
    let command = first_record_notifies(&store, id(92));
    store.kill_all();
    assert_eq!(shell, Some(false), "the interactive shell's own report");
    assert_eq!(command, Some(true), "a run command's program");
}

/// A client that attaches to a live session, as the app does to each of its terminals when it
/// starts again, is given the title the program set: a terminal's screen alone left the app's tab
/// on its default name ("claude"), and without the coding agent it names (Claude Code's star),
/// until the program next set its title.
/// Value: protects=a reattached tab keeps its program's title and icon; fails_when=the live replay leaves the title out; why_new=only the hand-off's frozen screen carried the title; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn a_reattach_is_given_the_programs_title() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("printf '\\033]2;Claude Code\\007READY'; sleep 5"),
    ];
    let e = env();
    store.create(spec(id(121), &args, &e)).expect("create");
    let replay = wait_for_bytes(b"READY", || store.replay_bytes(id(121)));
    store.kill_all();
    assert!(
        has(&replay, b"READY"),
        "fixture: the program never wrote; got {replay:?}"
    );
    assert!(
        has(&replay, b"\x1b]2;Claude Code\x07"),
        "the replay left out the program's title; got {replay:?}"
    );
}

/// A program killed or crashed mid-turn never sends its REMOVE. The app clears its spinner at
/// the shell's next command end (OSC 133 D); `/bin/sh` sends none, so the replay says idle
/// once the program that sent the report no longer owns the pty (#359).
/// Value: protects=a reattach after the reporting program died is not told busy; fails_when=replay_for ignores the foreground or the owner is never noted; why_new=every other progress test has the reporter still alive or a clean REMOVE; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn a_report_from_a_program_that_has_gone_is_not_replayed() {
    let scratch = crate::commands::Scratch::in_temp("wr-gone");
    let gate = scratch.join("gate");
    let store = SessionStore::new();
    let args = reporter_args(&gate, true);
    let e = env();
    store.create(spec(id(82), &args, &e)).expect("create");
    let busy = b"\x1b]9;4;3";

    let replay = wait_for_bytes(busy, || store.replay_bytes(id(82)));
    assert!(
        has(&replay, busy),
        "fixture: the live reporter was never replayed as busy; got {replay:?}"
    );
    std::fs::write(&gate, b"").expect("open the gate");
    let replay = wait_for_bytes(b"GONE", || store.replay_bytes(id(82)));
    store.kill_all();
    let _ = std::fs::remove_file(&gate);
    assert!(
        has(&replay, b"GONE"),
        "fixture: the reporter never exited; got {replay:?}"
    );
    assert!(
        !has(&replay, busy),
        "a report from a program that has gone was replayed; got {replay:?}"
    );
}

/// A hand-off of a session whose reporter has gone freezes it idle, so the new daemon cannot
/// hand the dead program's report to the shell at its prompt (#359).
/// Value: protects=a hand-off after the reporter died does not resurrect busy; fails_when=frozen() captures the whole replay() instead of the live one; why_new=the other hand-off tests keep the reporter alive; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn a_hand_off_after_the_reporter_has_gone_is_frozen_idle() {
    let scratch = crate::commands::Scratch::in_temp("wr-frozen-gone");
    let gate = scratch.join("gate");
    let store = SessionStore::new();
    let args = reporter_args(&gate, true);
    let e = env();
    store.create(spec(id(84), &args, &e)).expect("create");
    let busy = b"\x1b]9;4;3";
    let replay = wait_for_bytes(busy, || store.replay_bytes(id(84)));
    assert!(has(&replay, busy), "fixture: never busy; got {replay:?}");
    std::fs::write(&gate, b"").expect("open the gate");
    wait_for_bytes(b"GONE", || store.replay_bytes(id(84)));

    let screen = store
        .frozen(Duration::from_secs(2), |all| all[0].screen.clone())
        .expect("frozen");
    store.kill_all();
    let _ = std::fs::remove_file(&gate);
    assert!(
        has(&screen, b"GONE"),
        "fixture: the reporter never exited; got {screen:?}"
    );
    assert!(
        !has(&screen, busy),
        "a dead reporter's report was frozen into the hand-off; got {screen:?}"
    );
}

/// A hand-off keeps the processes, so `adopt` notes who owns the pty as the sender of the
/// report in the frozen screen; when that program later goes, the replay says idle (#359).
/// Value: protects=an adopted session whose reporter dies stops replaying busy; fails_when=adopt writes the screen without noting the owner; why_new=the other adopt test keeps its reporter alive, so it passes with no owner at all; seam=none
#[cfg(feature = "terminal-state")]
#[test]
fn an_adopted_report_is_dropped_once_its_sender_goes() {
    let scratch = crate::commands::Scratch::in_temp("wr-adopt-gone");
    let gate = scratch.join("gate");
    // The report reaches this daemon only in the frozen screen, as after a hand-off: the program
    // sent it to the old daemon, so nothing the new one reads names its sender.
    let args = reporter_args(&gate, false);
    let e = env();
    let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
    // Adopt only once the reporter owns the pty, as it would mid-turn.
    let deadline = Instant::now() + Duration::from_secs(5);
    while pty.foreground_pgid() == Some(pty.child_pid()) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_ne!(
        pty.foreground_pgid(),
        Some(pty.child_pid()),
        "fixture: the reporter never took the foreground"
    );
    let store = SessionStore::new();
    store
        .adopt(pty, frozen_with(id(83), b"working\r\n\x1b]9;4;3\x1b\\"))
        .expect("adopt");
    let busy = b"\x1b]9;4;3";
    assert!(
        has(&store.replay_bytes(id(83)), busy),
        "fixture: the adopted report was not replayed while its sender lives"
    );

    std::fs::write(&gate, b"").expect("open the gate");
    let replay = wait_for_bytes(b"GONE", || store.replay_bytes(id(83)));
    store.kill_all();
    let _ = std::fs::remove_file(&gate);
    assert!(
        has(&replay, b"GONE"),
        "fixture: the reporter never exited; got {replay:?}"
    );
    assert!(
        !has(&replay, busy),
        "an adopted report outlived its sender; got {replay:?}"
    );
}

/// A session whose attachment lock stays held (a slow client's repaint) is left for the next
/// record rather than waited on, and the other sessions' records are taken meanwhile.
#[test]
fn a_session_taking_a_repaint_is_left_for_the_next_record() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(11), &args, &e)).expect("create");
    store.create(spec(id(12), &args, &e)).expect("create");
    let (_, _, attached) = store.parts(id(11)).expect("parts");

    let repainting = attached.lock().expect("lock");
    let started = Instant::now();
    let taken: Vec<SessionId> = store.changed_screens().into_iter().map(|r| r.id).collect();
    assert!(
        started.elapsed() < RECORD_WAIT * 3,
        "waited {:?} on the busy session",
        started.elapsed()
    );
    assert_eq!(
        taken,
        vec![id(12)],
        "the free session's record was not taken"
    );

    drop(repainting);
    let taken: Vec<SessionId> = store.changed_screens().into_iter().map(|r| r.id).collect();
    assert_eq!(
        taken,
        vec![id(11)],
        "the busy session was not taken next time"
    );
    store.kill_all();
}

/// Busy sessions share one pass's `RECORD_WAIT` rather than each waiting it out, so however many
/// are repainting at once, a pass stays well inside the screens thread's interval.
#[test]
fn several_busy_sessions_share_one_wait() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    let ids = [id(21), id(22), id(23), id(24)];
    for session in ids {
        store.create(spec(session, &args, &e)).expect("create");
    }
    let locks: Vec<_> = ids
        .iter()
        .map(|session| store.parts(*session).expect("parts").2)
        .collect();
    let repainting: Vec<_> = locks
        .iter()
        .map(|lock| lock.lock().expect("lock"))
        .collect();
    let started = Instant::now();
    let taken = store.changed_screens();
    let elapsed = started.elapsed();
    drop(repainting);
    store.kill_all();
    assert!(taken.is_empty());
    assert!(
        elapsed < RECORD_WAIT + RECORD_GRACE * ids.len() as u32 + RECORD_WAIT / 2,
        "four busy sessions took {elapsed:?}"
    );
}

/// A screen taken of one session is not taken for a later session under the same id, so the
/// screens thread can tell a record it wrote belongs to a session that has since been
/// replaced.
#[test]
fn a_screen_is_held_only_by_the_session_it_was_taken_of() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(14), &args, &e)).expect("create");
    let taken = store.changed_screens().pop().expect("taken");
    assert!(store.still_holds(id(14), taken.session));

    store.kill(id(14));
    assert!(
        !store.still_holds(id(14), taken.session),
        "an ended session held it"
    );
    store.create(spec(id(14), &args, &e)).expect("create again");
    assert!(
        !store.still_holds(id(14), taken.session),
        "a later session held it"
    );
    store.kill_all();
}

/// A session killed and then created again under the same id: the old session's reader, which
/// ends after the new session exists, must not remove it from the store. Holding the old
/// session's attachment lock keeps its reader from noticing the end until the new session is
/// in the store, which is the order the race needs.
#[test]
fn an_old_reader_does_not_end_the_next_session_under_its_id() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(15), &args, &e)).expect("create");
    let (_, _, attached) = store.parts(id(15)).expect("parts");
    let reader_held = attached.lock().expect("lock");
    store.kill(id(15));
    store.create(spec(id(15), &args, &e)).expect("create again");
    drop(reader_held);
    std::thread::sleep(Duration::from_millis(200));
    assert!(
        store.contains(id(15)),
        "the old reader removed the new session"
    );
    store.kill_all();
}

/// A resize changes the screen even when the program prints nothing after it, so the record
/// is taken again at the new size.
#[test]
fn a_resize_alone_makes_the_screen_changed() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(13), &args, &e)).expect("create");
    assert_eq!(
        store.changed_screens().len(),
        1,
        "a new session has no record yet"
    );
    assert!(
        store.changed_screens().is_empty(),
        "an idle session was taken again"
    );

    let (pty, shadow, attached) = store.parts(id(13)).expect("parts");
    let size = Some(Size::cells(100, 30));
    apply_size(&pty, &shadow, &attached, size, &Hooks::default());
    let taken: Vec<(SessionId, u16, u16)> = store
        .changed_screens()
        .into_iter()
        .map(|r| (r.id, r.columns, r.rows))
        .collect();
    assert_eq!(
        taken,
        vec![(id(13), 100, 30)],
        "the resized screen was not taken at its new size"
    );
    store.kill_all();
}

/// Resizes the session to 100x30, sets `program_sets` on the pty as the program in it would,
/// echoes a line through it, and waits until the reader has looked at the size on that output.
/// What size the pty is left at.
fn resize_then_program_sets(
    store: &SessionStore,
    session: SessionId,
    program_sets: Option<Size>,
) -> Size {
    let args = [OsString::from("-c"), OsString::from("cat")];
    let e = env();
    store.create(spec(session, &args, &e)).expect("create");
    let (pty, shadow, attached) = store.parts(session).expect("parts");
    let before = pty.current().expect("size");
    apply_size(
        &pty,
        &shadow,
        &attached,
        Some(Size::cells(100, 30)),
        &Hooks::default(),
    );
    pty.resize(program_sets.unwrap_or(before))
        .expect("set back");
    pty.write_all(b"line\n").expect("input");
    let deadline = Instant::now() + Duration::from_secs(5);
    while lock_or_recover(&attached).applied.is_some() {
        assert!(
            Instant::now() < deadline,
            "the reader never looked at the size"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    pty.current().expect("size")
}

/// Readline writes back the size it read as it prepares a prompt, so a resize landing in between
/// is undone by the shell (#640). The output that follows puts it back.
#[test]
fn a_resize_the_shell_writes_back_over_is_set_again() {
    let store = SessionStore::new();
    let size = resize_then_program_sets(&store, id(0x40), None);
    assert_eq!(size, Size::cells(100, 30), "the shell's write-back stood");
    store.kill_all();
}

/// A size the program sets itself (`stty cols`, `resize`) is its own, and stays.
#[test]
fn a_size_the_program_sets_itself_after_a_resize_stays() {
    let store = SessionStore::new();
    let own = Size::cells(90, 20);
    let size = resize_then_program_sets(&store, id(0x41), Some(own));
    assert_eq!(size, own, "the daemon overrode the program's own size");
    store.kill_all();
}

/// A session whose attachment lock stays held (a slow client's repaint) refuses a freeze
/// within its deadline rather than holding the whole store until the lock comes free.
#[test]
fn a_freeze_that_cannot_take_every_lock_gives_up() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(10), &args, &e)).expect("create");
    let (_, _, attached) = store.parts(id(10)).expect("parts");

    let repainting = attached.lock().expect("lock");
    let started = Instant::now();
    assert!(store.frozen(Duration::from_millis(50), |_| ()).is_none());
    let waited = started.elapsed();
    assert!(
        waited >= Duration::from_millis(50) && waited < Duration::from_millis(300),
        "gave up after {waited:?}"
    );
    assert!(!store.is_empty(), "the store lock was released");

    drop(repainting);
    // Generous: `TERMINATING` is shared with every other test in the crate, and a kill
    // holds it for `SIGHUP_GRACE`.
    let frozen = store.frozen(Duration::from_secs(5), |sessions| sessions.len());
    assert_eq!(frozen, Some(1));
    store.kill_all();
}

/// The same when what is held is the store lock: `list` holds it while it waits on a
/// repainting session, so a freeze that waited on the store without its deadline waited out
/// the whole repaint.
#[test]
fn a_freeze_behind_a_list_waiting_on_a_repaint_gives_up() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(11), &args, &e)).expect("create");
    let (_, _, attached) = store.parts(id(11)).expect("parts");

    std::thread::scope(|scope| {
        let (locked, is_locked) = std::sync::mpsc::channel();
        scope.spawn(move || {
            let _repainting = attached.lock().expect("lock");
            locked.send(()).expect("send");
            std::thread::sleep(Duration::from_secs(2));
        });
        is_locked.recv().expect("recv");
        let listing = scope.spawn(|| store.list().len());
        // Long enough for `list` to be holding the store lock, waiting on the repaint.
        std::thread::sleep(Duration::from_millis(100));

        let started = Instant::now();
        let frozen = store.frozen(Duration::from_millis(50), |_| ());
        let waited = started.elapsed();
        assert!(
            frozen.is_none() && waited < Duration::from_millis(300),
            "{frozen:?} after {waited:?}"
        );
        assert_eq!(listing.join().expect("list"), 1);
    });
    store.kill_all();
}

/// The property the whole feature exists for: a client going away must not take the shell
/// with it, and coming back must find the same one still running.
#[test]
fn a_session_survives_detach_and_reattach() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("echo ready; sleep 5; echo done"),
    ];
    let e = env();
    // Attached before the reader starts, as the daemon attaches a pane's first client: attached
    // after `create`, the shell's `echo ready` could be read, with nobody to send it to, first.
    let first = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(first.clone())));
    let (_, token) = store
        .create_then(spec(id(3), &args, &e), None, |_| {
            store.attach(id(3), writer, 1, Size::cells(80, 24))
        })
        .expect("create and attach");
    let before = wait_for(&first, "ready", Duration::from_secs(5));
    assert!(before.contains("ready"), "got {before:?}");

    let pid_before = store.with_pty(id(3), |pty| pty.child_pid()).expect("pty");
    store.detach(id(3), token, "test");
    assert!(store.contains(id(3)), "detaching must not end the session");
    assert!(!store.list()[0].attached);

    std::thread::sleep(Duration::from_millis(300));

    let (_second, _) = attach_capture(&store, id(3));
    assert!(store.list()[0].attached);
    let pid_after = store.with_pty(id(3), |pty| pty.child_pid()).expect("pty");
    assert_eq!(
        pid_before, pid_after,
        "must be the SAME shell, not a new one"
    );
    store.kill_all();
}

/// A sentinel typed before the detach must still reach the shell that comes back — the
/// integration property the design doc names for Phase 1.
#[test]
fn input_survives_a_detach() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("read line; sleep 1; echo got:$line; sleep 5"),
    ];
    let e = env();
    store.create(spec(id(4), &args, &e)).expect("create");
    let (_first, token) = attach_capture(&store, id(4));
    std::thread::sleep(Duration::from_millis(200));

    store
        .with_pty(id(4), |pty| pty.write_all(b"sentinel\n"))
        .expect("session")
        .expect("write");
    store.detach(id(4), token, "test");
    std::thread::sleep(Duration::from_millis(400));
    let (second, _) = attach_capture(&store, id(4));

    let after = wait_for(&second, "got:sentinel", Duration::from_secs(5));
    assert!(after.contains("got:sentinel"), "got {after:?}");
    store.kill_all();
}

/// A zero size means "the client has no size yet", and the pty and the shadow must resolve it
/// the same way. They did not: the pty substituted 80x24 while the shadow clamped to 1x1, so a
/// repaint came back with one character per line. Anything that applies its own fallback to
/// this input reintroduces that.
#[test]
fn a_zero_size_resolves_to_one_default_for_everything() {
    let store = SessionStore::new();
    // Printed again and again: a client that attaches after the first line is sent no screen by a
    // daemon built without the terminal state.
    let args = [
        OsString::from("-c"),
        OsString::from("while :; do stty size; sleep 0.1; done"),
    ];
    let e = env();
    store
        .create(SessionSpec {
            id: id(6),
            program: OsStr::new("/bin/sh"),
            argv0: None,
            args: &args,
            env: &e,
            cwd: None,
            columns: 0,
            rows: 0,
            metadata: &[],
            interactive: false,
        })
        .expect("create");

    // With no size either: a client's own would replace the default before the shell reads it.
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    store
        .attach(id(6), writer, 1, Size::cells(0, 0))
        .expect("attach");
    let seen = wait_for(&capture, "24 80", Duration::from_secs(5));
    assert!(
        seen.contains("24 80"),
        "the pty did not get the default size: {seen:?}"
    );
    store.kill_all();
}

/// A client whose transport has failed must be dropped, not kept and retried forever.
///
/// Left installed, every subsequent chunk of output pays the transport's write deadline again,
/// and the session spends its life stalling on a peer that is never coming back — which is the
/// same "nobody is draining the pty" failure the session-owned reader exists to prevent,
/// arriving through a different door.
#[test]
fn a_client_that_cannot_be_written_to_is_dropped() {
    let store = SessionStore::new();
    // Output must keep coming AFTER the writer breaks: a single echo raced the break, and a
    // fast shell printed it into the healthy writer and then said nothing for five seconds.
    let args = [
        OsString::from("-c"),
        OsString::from("while :; do echo noisy; sleep 0.1; done"),
    ];
    let e = env();
    store.create(spec(id(7), &args, &e)).expect("create");

    // Healthy at attach, broken afterwards — which is what this test is actually about, and
    // what it only accidentally exercised before. It used to attach an ALREADY-broken writer,
    // so with `terminal-state` on it depended on whether the shell had produced output yet: an
    // empty shadow meant no repaint and the attach succeeded, a painted one meant the repaint
    // write failed. That race is now a real distinction — a writer that is dead before the
    // repaint fails the attach outright (`an_unpaintable_client_is_not_attached`), so eviction
    // has to be provoked the way it actually happens, after a working attach.
    let broken = Arc::new(std::sync::atomic::AtomicBool::new(false));
    struct Flaky(Arc<std::sync::atomic::AtomicBool>);
    impl Write for Flaky {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            if self.0.load(Ordering::SeqCst) {
                return Err(std::io::ErrorKind::BrokenPipe.into());
            }
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            if self.0.load(Ordering::SeqCst) {
                return Err(std::io::ErrorKind::BrokenPipe.into());
            }
            Ok(())
        }
    }

    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(Flaky(Arc::clone(&broken)))));
    store
        .attach(id(7), writer, 1, Size::cells(80, 24))
        .expect("attach");
    assert!(store.list()[0].attached);
    broken.store(true, Ordering::SeqCst);

    // The shell's own output is enough to discover the dead transport.
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.list()[0].attached && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(
        !store.list()[0].attached,
        "a client whose writes fail must be evicted"
    );
    assert!(
        store.contains(id(7)),
        "and the session itself must survive losing its client"
    );
    store.kill_all();
}

// MARK: The size-owner policy

/// Reports the pty's actual geometry, which is what the policy is ultimately about.
fn pty_size(store: &SessionStore, session: SessionId) -> (u16, u16) {
    store
        .with_pty(session, |pty| pty.size())
        .expect("session")
        .expect("size")
}

fn attach_sized(
    store: &SessionStore,
    session: SessionId,
    columns: u16,
    rows: u16,
) -> (Capture, u64) {
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    let (_, token) = store
        .attach(session, writer, 1, Size::cells(columns, rows))
        .expect("attach");
    (capture, token)
}

fn sized_session(store: &SessionStore, session: SessionId) {
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store
        .create(SessionSpec {
            id: session,
            program: OsStr::new("/bin/sh"),
            argv0: None,
            args: &args,
            env: &e,
            cwd: None,
            columns: 80,
            rows: 24,
            metadata: &[],
            interactive: false,
        })
        .expect("create");
}

/// Nobody owns a new session, so the first client to bring a size takes it — otherwise a
/// session would sit at its creation geometry until somebody typed.
#[test]
fn the_first_client_with_a_size_takes_it() {
    let store = SessionStore::new();
    sized_session(&store, id(20));
    let (_client, token) = attach_sized(&store, id(20), 100, 30);
    assert_eq!(store.size_owner(id(20)), Some(token));
    assert_eq!(pty_size(&store, id(20)), (100, 30));
    store.kill_all();
}

/// A client with no size of its own cannot own one. A relay forked into a pipe rather than a
/// terminal reports 0x0, and letting that own would resize everyone else's pty to nothing.
#[test]
fn a_client_without_a_size_cannot_own_it() {
    let store = SessionStore::new();
    sized_session(&store, id(21));
    let (_client, _) = attach_sized(&store, id(21), 0, 0);
    assert_eq!(store.size_owner(id(21)), None);
    assert_eq!(
        pty_size(&store, id(21)),
        (80, 24),
        "the pty keeps its own size"
    );
    store.kill_all();
}

/// Value: protects=the pane's pixel size follows the size owner, and only the owner (#551);
/// fails_when=a client's pixels are dropped, or a non-owner's are applied; why_new=the other
/// owner tests assert cells only; seam=none; no_claim=none beyond protects
#[test]
fn the_size_owner_sets_the_pixels_and_another_client_does_not() {
    let store = SessionStore::new();
    sized_session(&store, id(36));
    let pixels = |store: &SessionStore| {
        store
            .with_pty(id(36), |pty| pty.pixels())
            .expect("session")
            .expect("pixels")
    };
    let owner_size = Size {
        columns: 100,
        rows: 30,
        x_pixels: 1000,
        y_pixels: 600,
    };
    let attach = |size: Size| {
        let capture = Capture::default();
        let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
        let (_, token) = store.attach(id(36), writer, 1, size).expect("attach");
        (capture, token)
    };
    let (_first, first) = attach(owner_size);
    assert_eq!(
        pixels(&store),
        (1000, 600),
        "the first client owns the size"
    );

    let (_second, second) = attach(Size::cells(120, 40));
    store.resize(
        id(36),
        second,
        Size {
            x_pixels: 2400,
            y_pixels: 1600,
            ..Size::cells(120, 40)
        },
    );
    assert_eq!(pixels(&store), (1000, 600), "not the owner");

    // The same grid at a new scale: a window moved to another display.
    store.resize(
        id(36),
        first,
        Size {
            x_pixels: 2000,
            y_pixels: 1200,
            ..owner_size
        },
    );
    assert_eq!(pixels(&store), (2000, 1200));
    store.kill_all();
}

/// The core of the policy: a second client's window does not move the pty.
#[test]
fn a_second_clients_resize_is_recorded_but_not_applied() {
    let store = SessionStore::new();
    sized_session(&store, id(22));
    let (_first, first) = attach_sized(&store, id(22), 100, 30);
    let (_second, second) = attach_sized(&store, id(22), 120, 40);

    assert_eq!(
        store.size_owner(id(22)),
        Some(first),
        "attaching does not take the size"
    );
    assert_eq!(pty_size(&store, id(22)), (100, 30));

    store.resize(id(22), second, Size::cells(200, 50));
    assert_eq!(
        pty_size(&store, id(22)),
        (100, 30),
        "a non-owner's resize does not apply"
    );
    assert_eq!(store.size_owner(id(22)), Some(first));
    store.kill_all();
}

/// What the terminal API's `terminal.send` types (#689) is no client's: it claims no size,
/// whoever owns it or with nobody owning it, and counts as nobody attached, where a client typing
/// the same takes the size.
#[test]
fn input_sent_through_the_api_attaches_nothing_and_claims_no_size() {
    let store = SessionStore::new();
    sized_session(&store, id(0x89));
    let send = |session: SessionId, bytes: &[u8]| {
        store
            .send_input(
                session,
                bytes,
                None,
                Instant::now() + Duration::from_secs(10),
            )
            .map(|sent| sent.is_ok())
    };
    assert_eq!(send(id(0x89), b"x"), Some(true));
    assert_eq!(
        store.size_owner(id(0x89)),
        None,
        "a vacant size stays vacant"
    );
    assert_eq!(pty_size(&store, id(0x89)), (80, 24));
    assert!(!store.list()[0].attached, "nobody is attached");

    let (_first, first) = attach_sized(&store, id(0x89), 100, 30);
    let (_second, second) = attach_sized(&store, id(0x89), 120, 40);
    store.resize(id(0x89), second, Size::cells(200, 50));
    assert_eq!(send(id(0x89), b"y"), Some(true));
    assert_eq!(
        store.size_owner(id(0x89)),
        Some(first),
        "the owner keeps it"
    );
    assert_eq!(pty_size(&store, id(0x89)), (100, 30));
    store.write_input(id(0x89), second, b"z");
    assert_eq!(store.size_owner(id(0x89)), Some(second), "as typing does");

    assert_eq!(send(id(0x8a), b"x"), None, "no such session");
    store.kill_all();
}

/// ...and typing is what takes it, applying the size recorded while it was not the owner.
#[test]
fn typing_claims_the_size_and_applies_what_was_recorded() {
    let store = SessionStore::new();
    sized_session(&store, id(23));
    let (_first, first) = attach_sized(&store, id(23), 100, 30);
    let (_second, second) = attach_sized(&store, id(23), 120, 40);
    store.resize(id(23), second, Size::cells(200, 50));

    store.write_input(id(23), second, b"x");
    assert_eq!(store.size_owner(id(23)), Some(second));
    assert_eq!(
        pty_size(&store, id(23)),
        (200, 50),
        "the size recorded while it was not the owner takes effect at once"
    );
    assert_ne!(store.size_owner(id(23)), Some(first));
    store.kill_all();
}

/// The load-bearing exclusion. A terminal answering a query shares the input channel with the
/// user, and a pane merely being focused must not steal the size.
#[test]
fn a_terminal_answering_a_query_does_not_claim_the_size() {
    let store = SessionStore::new();
    sized_session(&store, id(24));
    let (_first, first) = attach_sized(&store, id(24), 100, 30);
    let (_second, second) = attach_sized(&store, id(24), 120, 40);

    for answer in [
        &b"\x1b[I"[..],          // focus in
        &b"\x1b[24;80R"[..],     // cursor position report
        &b"\x1b[?62;1;4c"[..],   // device attributes
        &b"\x1b[<64;10;20M"[..], // wheel scroll
    ] {
        store.write_input(id(24), second, answer);
        assert_eq!(
            store.size_owner(id(24)),
            Some(first),
            "{answer:?} must not claim the session"
        );
    }

    // But a click does.
    store.write_input(id(24), second, b"\x1b[<0;10;20M");
    assert_eq!(
        store.size_owner(id(24)),
        Some(second),
        "a click is the user acting"
    );
    store.kill_all();
}

/// Closing one laptop must not strand the terminal at the geometry of the window that just
/// went away — with one client left, it takes the size without having to ask.
#[test]
fn the_last_client_standing_takes_the_size_immediately() {
    let store = SessionStore::new();
    sized_session(&store, id(25));
    let (_first, first) = attach_sized(&store, id(25), 100, 30);
    let (_second, second) = attach_sized(&store, id(25), 120, 40);
    assert_eq!(store.size_owner(id(25)), Some(first));

    store.detach(id(25), first, "test");
    assert_eq!(store.size_owner(id(25)), Some(second));
    assert_eq!(pty_size(&store, id(25)), (120, 40));
    store.kill_all();
}

/// With more than one client left, the owner leaving makes the size UNOWNED rather than
/// handing it to an arbitrary survivor — the next one to act takes it.
#[test]
fn the_size_is_unowned_when_the_owner_leaves_a_crowd() {
    let store = SessionStore::new();
    sized_session(&store, id(26));
    let (_first, first) = attach_sized(&store, id(26), 100, 30);
    let (_second, second) = attach_sized(&store, id(26), 120, 40);
    let (_third, third) = attach_sized(&store, id(26), 140, 45);

    store.detach(id(26), first, "test");
    assert_eq!(store.size_owner(id(26)), None);
    assert_eq!(
        pty_size(&store, id(26)),
        (100, 30),
        "and the pty holds its last size"
    );

    store.write_input(id(26), third, b"x");
    assert_eq!(store.size_owner(id(26)), Some(third));
    assert_eq!(pty_size(&store, id(26)), (140, 45));
    assert_ne!(store.size_owner(id(26)), Some(second));
    store.kill_all();
}

/// An unowned size is claimed by a resize too, not only by typing — otherwise a lone client
/// that only ever drags its window would never move the pty.
#[test]
fn a_resize_claims_an_unowned_size() {
    let store = SessionStore::new();
    sized_session(&store, id(27));
    let (_first, first) = attach_sized(&store, id(27), 100, 30);
    let (_second, second) = attach_sized(&store, id(27), 0, 0);
    let (_third, _) = attach_sized(&store, id(27), 0, 0);
    store.detach(id(27), first, "test");
    assert_eq!(store.size_owner(id(27)), None);

    store.resize(id(27), second, Size::cells(90, 20));
    assert_eq!(store.size_owner(id(27)), Some(second));
    assert_eq!(pty_size(&store, id(27)), (90, 20));
    store.kill_all();
}

/// The owner's own resizes keep applying, which is the ordinary single-client case.
#[test]
fn the_owner_keeps_resizing_the_pty() {
    let store = SessionStore::new();
    sized_session(&store, id(28));
    let (_client, token) = attach_sized(&store, id(28), 100, 30);
    store.resize(id(28), token, Size::cells(132, 43));
    assert_eq!(pty_size(&store, id(28)), (132, 43));
    store.kill_all();
}

/// Both windows on one session see the same output — otherwise they would each get half a
/// terminal, which is the corruption multi-client attach used to cause.
#[test]
fn every_attached_client_sees_the_same_output() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("sleep 0.2; echo shared; sleep 5"),
    ];
    let e = env();
    store.create(spec(id(29), &args, &e)).expect("create");
    let (first, _) = attach_capture(&store, id(29));
    let (second, _) = attach_capture(&store, id(29));

    assert!(wait_for(&first, "shared", Duration::from_secs(5)).contains("shared"));
    assert!(wait_for(&second, "shared", Duration::from_secs(5)).contains("shared"));
    store.kill_all();
}

#[test]
fn attaching_an_unknown_session_is_an_error() {
    let store = SessionStore::new();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(Capture::default())));
    assert!(matches!(
        store.attach(id(9), writer, 1, Size::cells(80, 24)),
        Err(SessionError::NotFound(_))
    ));
}

/// Value: protects=a resume record making a session again only when it ended with its daemon or
/// host, never one that ended under this store: killed (a tab another Mac closed, a terminal API
/// `session.kill`), killed while absent, killed with every other, or exited on its own; and, where
/// screens are kept, only one whose record the store kept; fails_when=any of those ends is left
/// unnoted, or a kept-screens store resumes an id with no record; why_new=#826's review: a killed
/// session came back silently on a Mac that slept past the kill's refusal; seam=none
#[test]
fn only_a_session_that_ended_with_its_daemon_is_found_resumable() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    assert_eq!(store.found(id(60)), Found::EndedWithItsDaemon, "never held");
    store.create(spec(id(61), &args, &e)).expect("create");
    assert_eq!(store.found(id(61)), Found::Live);
    store.kill(id(61));
    assert_eq!(store.found(id(61)), Found::EndedHere, "killed");
    assert!(store.end_if_absent(id(62)));
    assert_eq!(store.found(id(62)), Found::EndedHere, "killed while absent");
    let quick = [OsString::from("-c"), OsString::from("exit 0")];
    store.create(spec(id(63), &quick, &e)).expect("create");
    store.create(spec(id(64), &args, &e)).expect("create");
    let deadline = Instant::now() + Duration::from_secs(10);
    while store.contains(id(63)) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(!store.contains(id(63)), "the shell exited within 10 s");
    assert_eq!(store.found(id(63)), Found::EndedHere, "exited on its own");
    store.kill_all();
    assert_eq!(
        store.found(id(64)),
        Found::EndedHere,
        "killed with every other"
    );

    let dir = crate::commands::Scratch::in_temp("wr-found-screens");
    let kept = SessionStore::new();
    let screens = crate::terminal::screens::Screens::open(&dir.join("screens")).expect("open");
    screens
        .save(id(65), 80, 24, b"before the restart")
        .expect("save");
    kept.hooks().screens.keep(screens);
    assert_eq!(
        kept.found(id(65)),
        Found::EndedWithItsDaemon,
        "its record kept"
    );
    let unkept = if cfg!(feature = "terminal-state") {
        Found::EndedHere
    } else {
        // Such a build keeps no screens, so it can't tell a host restart from a kill.
        Found::EndedWithItsDaemon
    };
    assert_eq!(kept.found(id(66)), unkept, "no record kept");
}

#[test]
fn kill_removes_the_session_and_reaps_the_child() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    store.create(spec(id(5), &args, &e)).expect("create");
    let pid = store.with_pty(id(5), |pty| pty.child_pid()).expect("pty");

    assert!(store.kill(id(5)));
    assert!(!store.contains(id(5)));
    assert!(!store.kill(id(5)), "killing twice reports nothing to kill");

    // The child must be gone, not a zombie: signal 0 probes for existence.
    std::thread::sleep(Duration::from_millis(100));
    // SAFETY: `kill` takes no pointers, and signal 0 delivers nothing.
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "child should be reaped");
}

/// The reason `terminate` snapshots descendants. A child that calls `setsid()` leaves the
/// pty's foreground process group and the shell's session both, so hanging up the pty reaches
/// everything EXCEPT it — and the app quitting used to leave it running forever.
///
/// Uses a real detached grandchild rather than a simulation, and observes its pid from outside
/// the session, because the escape is a property of the OS and a stand-in would not have it.
#[test]
fn kill_reaches_a_setsid_grandchild() {
    let Some(perl) = which("perl") else {
        eprintln!("skipping: no perl to make a setsid'd grandchild with");
        return;
    };
    let scratch = crate::commands::Scratch::in_temp("wr-setsid");
    let pid_file = scratch.join("grandchild.pid");

    let script = format!(
        "{perl} -MPOSIX=setsid -e 'setsid(); open(F, \">\", $ARGV[0]) or exit 1; \
             print F $$; close F; while (1) {{ sleep 1 }}' {} & exec cat",
        pid_file.display()
    );
    let args = [OsString::from("-c"), OsString::from(script)];
    let e = env();
    let store = SessionStore::new();
    store.create(spec(id(30), &args, &e)).expect("create");

    let deadline = Instant::now() + Duration::from_secs(5);
    let mut grandchild = 0;
    while Instant::now() < deadline {
        if let Some(pid) = std::fs::read_to_string(&pid_file)
            .ok()
            .and_then(|raw| raw.trim().parse::<i32>().ok())
        {
            grandchild = pid;
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = std::fs::remove_file(&pid_file);
    assert!(grandchild > 0, "the setsid'd grandchild never started");
    assert!(alive(grandchild), "it should be running before the kill");

    assert!(store.kill(id(30)));

    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline && alive(grandchild) {
        std::thread::sleep(Duration::from_millis(20));
    }
    let survived = alive(grandchild);
    if survived {
        // SAFETY: `kill` takes no pointers; this is the test's own grandchild, still alive.
        unsafe { libc::kill(grandchild, libc::SIGKILL) };
    }
    assert!(!survived, "a setsid'd grandchild must not survive the kill");
}

/// Whether a pid names a running process. Test-only: the kill path itself compares start
/// times through `wr_exec::Descendant`, which this deliberately does not — a test that watched
/// for pid reuse would be testing the OS, not the daemon.
fn alive(pid: i32) -> bool {
    // SAFETY: `kill` takes no pointers, and signal 0 delivers nothing.
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

fn which(program: &str) -> Option<String> {
    std::env::var("PATH").ok().and_then(|path| {
        path.split(':')
            .map(|dir| std::path::Path::new(dir).join(program))
            .find(|candidate| candidate.is_file())
            .and_then(|candidate| candidate.to_str().map(str::to_string))
    })
}

#[test]
fn kill_all_reports_how_many_it_ended() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 30")];
    let e = env();
    for n in 10..13 {
        store.create(spec(id(n), &args, &e)).expect("create");
    }
    assert_eq!(store.kill_all(), 3);
    assert!(store.is_empty());
}

#[test]
fn session_ids_render_as_uuids() {
    let bytes = [
        0x55, 0x0e, 0x84, 0x00, 0xe2, 0x9b, 0x41, 0xd4, 0xa7, 0x16, 0x44, 0x66, 0x55, 0x44, 0x00,
        0x00,
    ];
    assert_eq!(
        SessionId(bytes).to_hyphenated(),
        "550e8400-e29b-41d4-a716-446655440000"
    );
}

#[test]
fn session_ids_must_be_exactly_sixteen_bytes() {
    assert!(SessionId::from_slice(&[0u8; 16]).is_some());
    assert!(SessionId::from_slice(&[0u8; 15]).is_none());
    assert!(SessionId::from_slice(&[0u8; 17]).is_none());
}

#[test]
fn listing_is_stable_between_calls() {
    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 5")];
    let e = env();
    for n in [7u8, 3, 9, 1] {
        store.create(spec(id(n), &args, &e)).expect("create");
    }
    let first: Vec<SessionId> = store.list().into_iter().map(|i| i.id).collect();
    let second: Vec<SessionId> = store.list().into_iter().map(|i| i.id).collect();
    assert_eq!(first, second);
    assert_eq!(first, vec![id(1), id(3), id(7), id(9)]);
    store.kill_all();
}

/// An oversized repaint must not take the session down.
///
/// `replay()` can be up to ~4 MiB and `Frame::encode` PANICS above the 1 MiB cap. `attach`
/// builds that frame while holding the attachment mutex, so before chunking, one big window
/// showing a styled TUI poisoned the mutex on unwind — and `read_session`'s own `.expect` on
/// the same lock then killed the reader thread, leaving the pty undrained and the shell
/// blocked on write for EVERY client on that session, permanently.
///
/// The shadow is painted directly rather than through the pty: the fixture has to reliably
/// exceed a megabyte, and driving a real shell to emit that much styled output is slow and
/// load-dependent. Styled on purpose: the formatter emits an SGR run per colour change, so a
/// large window running a heavily-coloured TUI is the real shape of this, and the fixture
/// asserts its own replay still exceeds the cap.
///
/// Asserting the reader is still ALIVE afterwards is the point — a test that only checked
/// `attach` returned `Ok` would pass against a version that poisoned the lock, because the
/// poisoning kills the reader rather than the attacher.
#[cfg(feature = "terminal-state")]
#[test]
fn an_oversized_repaint_does_not_wedge_the_session() {
    let store = SessionStore::new();
    let args = [
        OsString::from("-c"),
        OsString::from("sleep 0.3; echo still-draining; sleep 5"),
    ];
    let e = env();
    let mut spec = spec(id(71), &args, &e);
    spec.columns = 400;
    spec.rows = 200;
    store.create(spec).expect("create");

    // Paint the shadow past the frame cap: an SGR run per cell, so nothing coalesces.
    let (_, shadow, _) = store.parts(id(71)).expect("parts");
    {
        let mut shadow = shadow.lock().expect("shadow");
        let mut paint = Vec::new();
        for row in 0..200u32 {
            for column in 0..400u32 {
                let colour = ((row * 400 + column) % 255) + 1;
                paint.extend_from_slice(format!("\x1b[38;5;{colour}mX").as_bytes());
            }
            if row < 199 {
                paint.extend_from_slice(b"\r\n");
            }
        }
        shadow.write(&paint);
        assert!(
            shadow.replay().len() > wr_protocol::frame::MAX_PAYLOAD_SIZE,
            "fixture no longer exceeds the cap, so this proves nothing"
        );
    }

    let replay_len = shadow.lock().expect("shadow").replay().len();
    let (capture, _) = attach_capture(&store, id(71));

    // The WHOLE repaint arrived, not just its first chunk. Liveness alone is not enough: a
    // `replay.chunks(..).take(1)` would leave every other assertion here green while sending
    // 8 KiB of a megabyte screen — and that truncation is exactly the regression this pair of
    // commits has already shipped once.
    assert!(
        capture.text().len() >= replay_len,
        "client got {} bytes of a {replay_len}-byte repaint",
        capture.text().len()
    );

    // The reader is still running: output produced AFTER the repaint still arrives. This is
    // what fails when the attachment mutex has been poisoned.
    assert!(
        wait_for(&capture, "still-draining", Duration::from_secs(5)).contains("still-draining"),
        "the pty stopped draining after the repaint — the session is wedged"
    );
    store.kill_all();
}

/// A client whose transport is already dead is NOT attached, rather than attached and later
/// evicted.
///
/// A partial repaint is worse than none: an 8 KiB chunk boundary can fall inside an escape
/// sequence, so a client that got a prefix has its parser stranded mid-sequence and the next
/// live output completes it as garbage. That is the same reason the repaint chunks instead of
/// truncating, so stopping early has to fail the attach rather than register a half-painted
/// pane.
///
/// Needs a NON-EMPTY shadow, or there is no repaint to fail on and the attach legitimately
/// succeeds — which is why the eviction test above had to stop using an already-broken writer.
#[cfg(feature = "terminal-state")]
#[test]
fn an_unpaintable_client_is_not_attached() {
    struct Broken;
    impl Write for Broken {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
    }

    let store = SessionStore::new();
    let args = [OsString::from("-c"), OsString::from("sleep 5")];
    let e = env();
    store.create(spec(id(73), &args, &e)).expect("create");
    let (_, shadow, _) = store.parts(id(73)).expect("parts");
    shadow
        .lock()
        .expect("shadow")
        .write(b"something to repaint\r\n");

    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(Broken)));
    let before = store.hooks().screens.work();
    let result = store.attach(id(73), writer, 1, Size::cells(80, 24));

    assert!(
        matches!(result, Err(SessionError::RepaintFailed(_))),
        "a client that cannot take its repaint must not be attached, got {result:?}"
    );
    // The failed repaint still read, and so re-inflated, the shadow's history.
    assert_ne!(
        store.hooks().screens.work(),
        before,
        "a failed repaint did not wake the screens thread to compress again"
    );
    assert!(
        !store.list()[0].attached,
        "nothing may be left registered for a client that was never painted"
    );
    assert!(store.contains(id(73)), "the session itself survives");
    store.kill_all();
}

/// The budget SCALES with the payload — the part that was wrong, and the cheap part to pin.
///
/// A flat `WRITE_TIMEOUT` for the whole repaint is a throughput floor: a peer reading happily
/// but slower than `replay.len()` per ten seconds failed every time, and every retry repeated
/// it, so the session became permanently unattachable. These assertions fail against that.
#[test]
fn the_repaint_budget_scales_with_the_screen() {
    assert_eq!(
        repaint_budget(0),
        WRITE_TIMEOUT,
        "an empty repaint still gets the no-progress slack"
    );
    assert!(
        repaint_budget(4 * 1024 * 1024) > repaint_budget(64 * 1024),
        "a bigger screen must get longer, or the budget is a throughput floor"
    );
    // A megabyte — the size `an_oversized_repaint_does_not_wedge_the_session` reaches — must get
    // meaningfully more than the flat slack, or a slow link cannot ever finish it.
    assert!(
        repaint_budget(1024 * 1024) >= WRITE_TIMEOUT + Duration::from_secs(16),
        "a 1 MiB screen got {:?}, which a modest link cannot meet",
        repaint_budget(1024 * 1024)
    );
}

/// The number in an `Exited` frame is the one a shell would report, not the raw `waitpid`
/// status — the two differ by a byte shift, and `SessionAttachClient` hands whatever arrives
/// straight back as its own exit status.
#[test]
fn an_exit_status_becomes_the_code_a_shell_would_report() {
    assert_eq!(exit_code(7 << 8), 7, "exit 7, not the raw 1792");
    assert_eq!(exit_code(0), 0);
    assert_eq!(exit_code(255 << 8), 255, "the widest normal exit");
    assert_eq!(
        exit_code(libc::SIGKILL),
        128 + 9,
        "killed, by shell convention"
    );
    assert_eq!(exit_code(libc::SIGHUP), 128 + 1);
    assert_eq!(exit_code(0o177), 0, "stopped is not an exit");
}

/// A run's reader looks in on its supervisor without reaping it (#522), so the end it then
/// takes still reaps it under `TERMINATING` and reports the code it exited with.
#[test]
fn a_child_seen_to_have_exited_is_left_for_the_end_to_reap() {
    let mut live = std::process::Command::new("/bin/sleep")
        .arg("30")
        .spawn()
        .expect("spawn");
    assert!(
        !child_exited(live.id() as i32),
        "a live child has not exited"
    );
    let _ = live.kill();
    let _ = live.wait();

    let mut child = std::process::Command::new("/bin/sh")
        .args(["-c", "exit 7"])
        .spawn()
        .expect("spawn");
    let pid = child.id() as i32;
    assert!(
        until(Instant::now() + Duration::from_secs(5), || child_exited(
            pid
        )
        .then_some(()))
        .is_some(),
        "the exit is seen"
    );
    assert!(child_exited(pid), "and seen again: it was not reaped");
    let mut status = 0;
    assert!(child_gone(pid, &mut status));
    assert_eq!(exit_code(status), 7, "the end still gets its code");
    // `child_gone` reaped it already; this only lets go of the handle.
    let _ = child.wait();
}

/// A probed client that stops answering gives up the size, as one that detaches does, so the one
/// still answering, a Mac someone is at, gets its own window's size at once (#593), and its
/// connection is closed, once (ADR 0075). On a connection that closing does not end, the first
/// answer from the one that went quiet counts it as attached again without taking the size back:
/// that needs an act, as ever.
#[cfg(feature = "terminal-state")]
#[test]
fn a_probed_client_that_stops_answering_gives_up_the_size_and_is_closed() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let store = SessionStore::with_keepalive_interval(Duration::from_millis(30));
    let session = id(0xA1);
    sized_session(&store, session);
    let quiet_writer: SharedWriter = Arc::new(Mutex::new(Box::new(Capture::default())));
    let closes = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&closes);
    let closer: crate::daemon::transport::Closer = Arc::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
    });
    let (_, quiet) = store
        .attach_client(
            session,
            quiet_writer,
            1,
            Size::cells(80, 24),
            Some(closer),
            ClientIdentity::default(),
        )
        .expect("attach the probed client");
    let (_answering, answering) = attach_sized(&store, session, 100, 30);
    assert_eq!(
        store.size_owner(session),
        Some(quiet),
        "the first attach owns it"
    );

    let deadline = Instant::now() + Duration::from_secs(5);
    while store.size_owner(session) != Some(answering) {
        assert!(Instant::now() < deadline, "the quiet client kept the size");
        std::thread::sleep(Duration::from_millis(10));
    }
    // The new owner is named before the pty takes its size (`keepalive::tick`). Each wait has its
    // own budget, so a slow one leaves the next enough.
    let deadline = Instant::now() + Duration::from_secs(5);
    while pty_size(&store, session) != (100, 30) {
        assert!(Instant::now() < deadline, "the size was not applied");
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(store.list()[0].attached, "the answering client is attached");
    let deadline = Instant::now() + Duration::from_secs(5);
    while closes.load(Ordering::SeqCst) == 0 {
        assert!(Instant::now() < deadline, "the quiet client was not closed");
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(30 * 4));
    assert_eq!(closes.load(Ordering::SeqCst), 1, "closed again");

    store.write_input(session, quiet, b"\x1b[?25930;0$y");
    assert_eq!(
        store.size_owner(session),
        Some(answering),
        "an answer is no act"
    );
    store.kill_all();
}

/// A client that has stopped answering is never handed the size as the one left (#593): the Mac
/// that held it is asleep, so when the other client goes the size stays free, and the next client
/// to attach takes it at once rather than showing the sleeping Mac's geometry until it types.
#[cfg(feature = "terminal-state")]
#[test]
fn a_stale_client_left_on_its_own_is_not_handed_the_size() {
    let store = SessionStore::with_keepalive_interval(Duration::from_millis(30));
    let session = id(0xA2);
    sized_session(&store, session);
    let quiet_writer: SharedWriter = Arc::new(Mutex::new(Box::new(Capture::default())));
    store
        .attach_client(
            session,
            quiet_writer,
            1,
            Size::cells(80, 24),
            Some(Arc::new(|| {})),
            ClientIdentity::default(),
        )
        .expect("attach the probed client");
    let (_other, other) = attach_sized(&store, session, 100, 30);
    let deadline = Instant::now() + Duration::from_secs(5);
    while store.size_owner(session) != Some(other) {
        assert!(
            Instant::now() < deadline,
            "the quiet client never went stale"
        );
        std::thread::sleep(Duration::from_millis(10));
    }

    store.detach(session, other, "test");
    assert_eq!(
        store.size_owner(session),
        None,
        "the stale client took the size"
    );
    let (_next, next) = attach_sized(&store, session, 120, 40);
    assert_eq!(
        store.size_owner(session),
        Some(next),
        "the next attach did not fill it"
    );
    assert_eq!(pty_size(&store, session), (120, 40));
    store.kill_all();
}

/// Each client of a session is listed as it said it is (#688), with when it attached, the size it
/// last advertised, whether it owns the size and its keepalive: in the order they attached, and
/// gone once it detaches. A client that said nothing, an older one, is listed with neither.
#[test]
fn a_sessions_clients_are_listed_with_who_they_are_their_size_and_keepalive() {
    let store = SessionStore::new();
    let session = id(0xA3);
    sized_session(&store, session);
    let before = u64::try_from(wall_now().as_millis()).unwrap();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(Capture::default())));
    let (_, pane) = store
        .attach_client(
            session,
            writer,
            1,
            Size::cells(120, 40),
            Some(Arc::new(|| {})),
            ClientIdentity {
                kind: Some(ClientKind::Pane),
                hostname: Some("mac-a".into()),
                peer: Some("pid 4242".into()),
            },
        )
        .expect("attach the pane");
    let (_older, older) = attach_sized(&store, session, 0, 0);
    let after = u64::try_from(wall_now().as_millis()).unwrap();
    let clients = |store: &SessionStore| store.described()[0].clients.clone();

    let listed = clients(&store);
    assert_eq!(listed.len(), 2, "{listed:?}");
    let first = &listed[0];
    assert_eq!(first.id, pane);
    assert_eq!(
        first.identity,
        ClientIdentity {
            kind: Some(ClientKind::Pane),
            hostname: Some("mac-a".into()),
            peer: Some("pid 4242".into()),
        }
    );
    assert!((before..=after).contains(&first.attached_at), "{first:?}");
    assert_eq!(
        (first.columns, first.rows, first.owns_size),
        (120, 40, true)
    );
    // The default interval is 15 s, so its first probe has not gone out yet.
    assert_eq!(first.keepalive, KeepaliveState::Answering);
    let second = &listed[1];
    assert_eq!(second.id, older);
    assert_eq!(second.identity, ClientIdentity::default());
    assert_eq!(
        (second.columns, second.rows, second.owns_size),
        (0, 0, false)
    );
    assert_eq!(second.keepalive, KeepaliveState::Off);

    store.resize(session, older, Size::cells(90, 30));
    store.write_input(session, older, b"x");
    let listed = clients(&store);
    assert_eq!(
        (listed[1].columns, listed[1].rows, listed[1].owns_size),
        (90, 30, true),
        "typing took the size"
    );
    assert!(!listed[0].owns_size);
    store.detach(session, pane, "test");
    let listed = clients(&store);
    assert_eq!(
        listed.iter().map(|client| client.id).collect::<Vec<_>>(),
        [older]
    );
    store.kill_all();
}

/// The terminal API's events after `since` of `store`'s numbering, and its state then: what a
/// subscriber resuming there would be sent, waiting up to 10 s for `wanted` to be among them.
fn events_after(
    store: &SessionStore,
    since: u64,
    wanted: impl Fn(&[serde_json::Value]) -> bool,
) -> Vec<serde_json::Value> {
    use crate::terminal::events::{Cursor, Next, Start};
    let hub = &store.hooks().events;
    let boot = match hub.next(&mut Cursor::new(Start::Fresh), &|| false) {
        Next::Snapshot { boot, .. } => boot,
        other => panic!("no snapshot: {other:?}"),
    };
    let mut cursor = Cursor::new(Start::Since {
        boot,
        revision: since,
    });
    assert!(matches!(
        hub.next(&mut cursor, &|| false),
        Next::Resumed { .. }
    ));
    let mut seen = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !wanted(&seen) {
        match hub.next_until(&mut cursor, &|| false, Some(deadline)) {
            Next::Events(events) => seen.extend(events.iter().map(|event| event.json.clone())),
            Next::Idle => panic!("not there within 10 s: {seen:?}"),
            other => panic!("{other:?}"),
        }
    }
    seen
}

/// Whether the events' state as it stands holds session `session`.
fn events_hold(store: &SessionStore, session: SessionId) -> bool {
    use crate::terminal::events::{Cursor, Next, Start};
    match store
        .hooks()
        .events
        .next(&mut Cursor::new(Start::Fresh), &|| false)
    {
        Next::Snapshot { sessions, .. } => sessions.contains_key(&session),
        other => panic!("no snapshot: {other:?}"),
    }
}

/// A hand-off's next program adopts every session, has the events take them in, and only then
/// starts their readers: a shell that ended during the hand-off (here, before it was adopted) is
/// one `session.ended` with its exit code, and no later snapshot holds it, whether the events
/// came with the table or the next program numbers its own.
#[test]
fn a_shell_that_ended_during_a_hand_off_is_one_end_with_its_code() {
    for carried in [true, false] {
        let store = SessionStore::new();
        let session = id(if carried { 0x91 } else { 0x92 });
        if carried {
            let old = crate::terminal::events::Hub::default();
            old.created(
                session,
                serde_json::json!({"id": session.to_hyphenated(), "scope": null}),
            );
            assert!(store.hooks().events.adopt(&old.carry()));
        }
        let args = [OsString::from("-c"), OsString::from("exit 5")];
        let e = env();
        let pty = Pty::spawn(OsStr::new("/bin/sh"), None, &args, &e, None, 80, 24).expect("pty");
        // Most likely gone, a zombie nobody has reaped, before the next program looks; either
        // way, its end comes after the events have taken it in.
        std::thread::sleep(Duration::from_millis(300));
        let revision = u64::from(carried);
        store.adopt_all(vec![(pty, frozen_with(session, b""))], carried);
        let told = events_after(&store, revision, |seen| {
            seen.iter().any(|event| event["event"] == "session.ended")
        });
        let names: Vec<&str> = told
            .iter()
            .map(|event| event["event"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["session.ended"], "carried {carried}: {told:?}");
        assert_eq!(told[0]["exit_code"], 5, "carried {carried}: {told:?}");
        assert!(
            !events_hold(&store, session),
            "carried {carried}: a phantom"
        );
    }
}

/// A session's end is told under `TERMINATING`, with its removal from the store: a hand-off's
/// freeze, which takes `TERMINATING`, never finds the events holding a session the store has
/// let go, which the next program would tell ended with no exit code.
#[test]
fn a_freeze_never_finds_the_events_holding_a_session_the_store_has_ended() {
    let store = SessionStore::new();
    let session = id(0x93);
    let args = [OsString::from("-c"), OsString::from("sleep 0.3; exit 6")];
    let e = env();
    store.create(spec(session, &args, &e)).expect("create");
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        assert!(Instant::now() < deadline, "the session never ended");
        let gone = store
            .frozen(Duration::from_secs(5), |frozen| {
                let held = frozen.iter().any(|s| s.id == session);
                assert_eq!(
                    events_hold(&store, session),
                    held,
                    "the events and the store disagree under the freeze"
                );
                !held
            })
            .expect("frozen");
        if gone {
            break;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    let told = events_after(&store, 1, |seen| !seen.is_empty());
    assert_eq!(told[0]["event"], "session.ended", "{told:?}");
    assert_eq!(told[0]["exit_code"], 6, "{told:?}");
}

/// A shell given a resume token that reports how to resume it, from its own pid with a `mac` made
/// with that token, has that report as its resume record, without its arguments (ADR 0082). The
/// same report from a session given no token, a run or one-off command, is no record.
#[test]
fn a_report_from_a_sessions_shell_is_its_resume_record() {
    // SAFETY: no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("skipped: a daemon running as root accepts no resume reports (ADR 0082)");
        return;
    }
    // `vim -S /state/s.vim`, its pid the shell's own, timed now, signed with the session's token:
    // `sha256sum` on Linux, `shasum` on macOS.
    let script = "body=\"pid=$$:time=$(date +%s):argv=dmlt,LVM=,L3N0YXRlL3Mudmlt\"; \
                  mac=$({ printf '%s:%s' \"$body\" \"$OSC7577_TOKEN\" | sha256sum 2>/dev/null \
                  || printf '%s:%s' \"$body\" \"$OSC7577_TOKEN\" | shasum -a 256; } | cut -d' ' -f1); \
                  printf '\\033]7577;%s:mac=%s\\007' \"$body\" \"$mac\"; sleep 5";
    let args = [OsString::from("-c"), OsString::from(script)];
    let mut e = env();
    e.push((
        OsString::from(crate::terminal::resume::TOKEN_VARIABLE),
        OsString::from("a-test-token-0123456789"),
    ));
    let store = SessionStore::new();
    store
        .create(SessionSpec {
            interactive: true,
            ..spec(id(70), &args, &e)
        })
        .expect("create");
    store.create(spec(id(71), &args, &e)).expect("create");
    let resume_of = |n: u8| {
        store
            .described()
            .into_iter()
            .find(|session| session.info.id == id(n))
            .and_then(|session| session.resume)
    };
    let deadline = Instant::now() + Duration::from_secs(5);
    while resume_of(70).is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    let recorded = resume_of(70);
    let other = resume_of(71);
    let selector = |n| {
        let pid = store.with_pty(id(n), |pty| pty.child_pid()).unwrap();
        store.with_reported_argv(pid.try_into().unwrap(), |argv| argv.last().cloned())
    };
    let found = (selector(70), selector(71));
    store.kill_all();
    use crate::terminal::resume::OwnerReport;
    assert_eq!(
        found,
        (Some(OwnerReport::Command("/state/s.vim".into())), None)
    );
    let recorded = recorded.expect("the shell's report became its record");
    assert_eq!(recorded.program, "vim");
    assert!(recorded.cwd.is_some(), "the shell's own folder");
    assert!(other.is_none(), "a session given no token keeps no record");
}

/// Value: protects=a resume whose shell's prompt sends no OSC 133 and never ran Workroom's hook
/// being declined once it has waited `DECLINE_AFTER` (#825): the screens tick claims the launch
/// file the daemon wrote, so no helper starts the program later, keeps looking until then, and
/// says `resumeDeclined` with the seeded record gone; fails_when=the deadline stops declining,
/// declines early, leaves the file, stops the tick looking, or keeps the seeded record;
/// why_new=#825's second review (a declined resume never forgot its record); seam=the tick run on
/// given times
#[test]
fn a_resume_its_helper_never_reports_is_declined_at_the_deadline() {
    use crate::terminal::resume::{DECLINE_AFTER, Whole, launch};
    // SAFETY: no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("skipped: a daemon running as root gives no session a resume state (ADR 0082)");
        return;
    }
    let scratch = crate::commands::Scratch::in_temp("wr-resume-deadline");
    let args = [OsString::from("-c"), OsString::from("sleep 20")];
    let mut e = env();
    e.push((
        OsString::from(crate::terminal::resume::TOKEN_VARIABLE),
        OsString::from("a-test-token-0123456789"),
    ));
    let store = SessionStore::new();
    store
        .create(SessionSpec {
            interactive: true,
            ..spec(id(73), &args, &e)
        })
        .expect("create");
    let record = launch::Launch {
        argv: vec!["claude".into(), "--resume".into(), "a".into()],
        cwd: "/".into(),
        reported_at_ms: 1,
    };
    let dir = scratch.join("launches");
    let file = launch::write_launch(&dir, id(73), &record).expect("the launch file");
    store.resuming(
        id(73),
        Whole {
            argv: record.argv.clone(),
            cwd: Some(record.cwd.clone()),
            reported_at_ms: 1,
        },
        file.clone(),
        None,
    );
    // After it started waiting, so `t0 + DECLINE_AFTER` is past its deadline.
    let t0 = Instant::now();
    assert!(
        store.watch_resume_owners(t0),
        "a waiting resume keeps the tick looking"
    );
    assert!(file.exists(), "its hook may still run");
    store.watch_resume_owners(t0 + DECLINE_AFTER);
    assert!(!file.exists(), "the deadline claimed the file");
    assert!(
        !store.watch_resume_owners(t0 + DECLINE_AFTER),
        "nothing left to watch"
    );
    #[cfg(feature = "terminal-state")]
    {
        let event = store
            .program_status_events()
            .into_iter()
            .find(|(session, _)| *session == id(73))
            .map(|(_, event)| serde_json::from_slice::<serde_json::Value>(&event).unwrap())
            .expect("its status");
        assert_eq!(event["resumeDeclined"], true, "{event}");
        assert!(event["resume"].is_null(), "{event}");
    }
    store.kill(id(73));
}

/// Value: protects=a resume whose shell said Workroom's hook loaded in it surviving a prompt mark
/// before its helper ran (an instant prompt) and the deadline (#825), while one from a shell that
/// never said so is still declined at its first mark: the tick looks at the first only until its
/// deadline, its launch file stays for its helper, and its status keeps the seeded record with no
/// `resumeDeclined`; fails_when=the mark or the deadline declines a hooked resume, the hook's word
/// drops the seeded record, the tick keeps waking for it past its deadline, or an unhooked mark no
/// longer declines;
/// why_new=#825's third review (Powerlevel10k's instant prompt declined working resumes);
/// seam=the tick run on given times, each shell held until its resume is seeded
#[test]
fn a_resume_whose_hook_loaded_survives_an_early_prompt_and_the_deadline() {
    use crate::terminal::resume::{DECLINE_AFTER, Whole, launch};
    // SAFETY: no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("skipped: a daemon running as root gives no session a resume state (ADR 0082)");
        return;
    }
    let scratch = crate::commands::Scratch::in_temp("wr-resume-hooked");
    let release = scratch.join("release");
    // Each shell waits for `$1`, which the test makes once its resume is seeded; the hooked one
    // then says its hook loaded, as its own pid signed as the tests above sign, prints a prompt
    // mark as an instant prompt does, and says DONE once `$1.more` exists.
    let held = r#"i=0; while [ ! -e "$1" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done; "#;
    let hooked = concat!(
        r#"body="pid=$$:time=$(date +%s):clear=1:workroomhook=1"; "#,
        r#"mac=$({ printf '%s:%s' "$body" "$OSC7577_TOKEN" | sha256sum 2>/dev/null "#,
        r#"|| printf '%s:%s' "$body" "$OSC7577_TOKEN" | shasum -a 256; } | cut -d' ' -f1); "#,
        r#"printf '\033]7577;%s:mac=%s\007' "$body" "$mac"; printf '\033]133;A\007READY\n'; "#,
        r#"i=0; while [ ! -e "$1.more" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done; "#,
        r#"echo DONE; sleep 20"#,
    );
    let mut e = env();
    e.push((
        OsString::from(crate::terminal::resume::TOKEN_VARIABLE),
        OsString::from("a-test-token-0123456789"),
    ));
    let record = launch::Launch {
        argv: vec!["claude".into(), "--resume".into(), "a".into()],
        cwd: "/".into(),
        reported_at_ms: 1,
    };
    let store = SessionStore::new();
    let dir = scratch.join("launches");
    let resuming = |n: u8, script: &str, mark: &str| {
        let gate = release.with_extension(mark);
        let args = [
            OsString::from("-c"),
            OsString::from(format!("{held}{script}")),
            OsString::from("shell"),
            gate.clone().into_os_string(),
        ];
        store
            .create(SessionSpec {
                interactive: true,
                ..spec(id(n), &args, &e)
            })
            .expect("create");
        let file = launch::write_launch(&dir, id(n), &record).expect("the launch file");
        store.resuming(
            id(n),
            Whole {
                argv: record.argv.clone(),
                cwd: Some(record.cwd.clone()),
                reported_at_ms: 1,
            },
            file.clone(),
            // No shell to compare: macOS's `/bin/sh` re-execs the shell it stands for.
            None,
        );
        let (capture, _) = attach_capture(&store, id(n));
        std::fs::write(&gate, b"").expect("release the shell");
        (file, capture, gate)
    };
    let (file, capture, gate) = resuming(74, hooked, "hooked");
    let t0 = Instant::now();
    let seen = wait_for(&capture, "READY", Duration::from_secs(10));
    assert!(seen.contains("READY"), "the hooked shell's mark: {seen}");
    std::fs::write(gate.with_extension("hooked.more"), b"").expect("release the rest");
    let seen = wait_for(&capture, "DONE", Duration::from_secs(10));
    assert!(seen.contains("DONE"), "read past the mark: {seen}");
    assert!(file.exists(), "the mark declined nothing");
    assert!(
        store.watch_resume_owners(t0),
        "a resume whose hook loaded owes the tick a look at its deadline"
    );
    assert!(
        !store.watch_resume_owners(t0 + DECLINE_AFTER * 4),
        "and none after it"
    );
    assert!(file.exists(), "nor did the deadline");
    #[cfg(feature = "terminal-state")]
    {
        let event = store
            .program_status_events()
            .into_iter()
            .find(|(session, _)| *session == id(74))
            .map(|(_, event)| serde_json::from_slice::<serde_json::Value>(&event).unwrap())
            .expect("its status");
        assert!(event.get("resumeDeclined").is_none(), "{event}");
        assert_eq!(event["resume"]["argv"][0], "claude", "seeded: {event}");
    }

    // The negative control: a shell that never said so is declined at its first mark, which only
    // a daemon reading OSC 133 sees.
    #[cfg(feature = "terminal-state")]
    {
        let unhooked = r#"printf '\033]133;A\007READY\n'; sleep 20"#;
        let (file, capture, _) = resuming(75, unhooked, "unhooked");
        let seen = wait_for(&capture, "READY", Duration::from_secs(10));
        assert!(seen.contains("READY"), "the unhooked shell's mark: {seen}");
        let deadline = Instant::now() + Duration::from_secs(5);
        while file.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(!file.exists(), "its mark claimed the file within 5 s");
        store.kill(id(75));
    }
    store.kill(id(74));
}

/// Value: protects=a resume whose shell said its hook loaded being declined at its deadline once
/// `exec` has replaced that shell (#825, a `.zshrc` that ends in `exec tmux`, whose output has no
/// prompt mark), and not while the shell is still the file it was started from: the tick's
/// deadline claims the launch file and the status says `resumeDeclined`; fails_when=the deadline
/// never looks at a hooked resume, misses the exec, or declines a shell that runs on as itself;
/// why_new=#825 follow-up (such a pane toasted "new shell" after every restart); seam=the tick run
/// on given times, the shell held until its resume is seeded
#[test]
fn a_hooked_resume_whose_shell_was_execd_away_is_declined_at_its_deadline() {
    use crate::terminal::resume::{DECLINE_AFTER, Whole, launch};
    // SAFETY: no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("skipped: a daemon running as root gives no session a resume state (ADR 0082)");
        return;
    }
    // A shell that is its own file: macOS's `/bin/sh` re-execs the one it stands for.
    let bash = std::path::Path::new("/bin/bash");
    let Some(shell) = crate::terminal::process::image_of(bash) else {
        eprintln!("skipped: no /bin/bash");
        return;
    };
    let scratch = crate::commands::Scratch::in_temp("wr-resume-execd");
    let release = scratch.join("release");
    // Held until `$1`, then it says its hook loaded, as the tests above sign, and READY; once
    // `$1.more` exists it says EXECING and `exec`s `sleep`, as a `.zshrc` `exec`s tmux.
    let script = concat!(
        r#"echo $$ > "$1.pid"; "#,
        r#"i=0; while [ ! -e "$1" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done; "#,
        r#"body="pid=$$:time=$(date +%s):clear=1:workroomhook=1"; "#,
        r#"mac=$({ printf '%s:%s' "$body" "$OSC7577_TOKEN" | sha256sum 2>/dev/null "#,
        r#"|| printf '%s:%s' "$body" "$OSC7577_TOKEN" | shasum -a 256; } | cut -d' ' -f1); "#,
        r#"printf '\033]7577;%s:mac=%s\007' "$body" "$mac"; echo READY; "#,
        r#"i=0; while [ ! -e "$1.more" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done; "#,
        r#"echo EXECING; exec sleep 20"#,
    );
    let args = [
        OsString::from("-c"),
        OsString::from(script),
        OsString::from("shell"),
        release.clone().into_os_string(),
    ];
    let mut e = env();
    e.push((
        OsString::from(crate::terminal::resume::TOKEN_VARIABLE),
        OsString::from("a-test-token-0123456789"),
    ));
    let store = SessionStore::new();
    store
        .create(SessionSpec {
            program: bash.as_os_str(),
            interactive: true,
            ..spec(id(76), &args, &e)
        })
        .expect("create");
    let record = launch::Launch {
        argv: vec!["claude".into(), "--resume".into(), "a".into()],
        cwd: "/".into(),
        reported_at_ms: 1,
    };
    let file = launch::write_launch(&scratch.join("launches"), id(76), &record).expect("file");
    store.resuming(
        id(76),
        Whole {
            argv: record.argv.clone(),
            cwd: Some(record.cwd.clone()),
            reported_at_ms: 1,
        },
        file.clone(),
        Some(shell),
    );
    // After it started waiting, so `t0 + DECLINE_AFTER` is past its deadline.
    let t0 = Instant::now();
    let (capture, _) = attach_capture(&store, id(76));
    std::fs::write(&release, b"").expect("release the shell");
    let seen = wait_for(&capture, "READY", Duration::from_secs(10));
    assert!(
        seen.contains("READY"),
        "the shell said its hook loaded: {seen}"
    );
    assert!(
        !store.watch_resume_owners(t0 + DECLINE_AFTER),
        "past its deadline a hooked resume owes no look"
    );
    assert!(
        file.exists(),
        "a shell that runs on as itself is waited for"
    );

    let pid: u32 = std::fs::read_to_string(release.with_extension("pid"))
        .expect("the shell's pid")
        .trim()
        .parse()
        .expect("a pid");
    std::fs::write(release.with_extension("more"), b"").expect("release the exec");
    let seen = wait_for(&capture, "EXECING", Duration::from_secs(10));
    assert!(seen.contains("EXECING"), "{seen}");
    let deadline = Instant::now() + Duration::from_secs(5);
    while crate::terminal::process::image(pid) == Some(shell) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_ne!(
        crate::terminal::process::image(pid),
        Some(shell),
        "the shell exec'd sleep within 5 s"
    );
    store.watch_resume_owners(t0 + DECLINE_AFTER);
    assert!(!file.exists(), "the deadline claimed the file");
    #[cfg(feature = "terminal-state")]
    {
        let event = store
            .program_status_events()
            .into_iter()
            .find(|(session, _)| *session == id(76))
            .map(|(_, event)| serde_json::from_slice::<serde_json::Value>(&event).unwrap())
            .expect("its status");
        assert_eq!(event["resumeDeclined"], true, "{event}");
    }
    store.kill(id(76));
}

/// A program under a session's shell that reports how to resume it, then exits while the shell
/// runs on, has its record cleared once it has been gone for the exit grace, and not before
/// (#823). Closing the tab, a kill, then leaves nothing of the session to show. The grace is run
/// on given times; only the program's report and exit are waited for.
#[test]
fn a_record_clears_once_its_owner_has_exited_for_the_grace_while_the_shell_stays() {
    use crate::terminal::resume::EXIT_GRACE;
    // SAFETY: no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        eprintln!("skipped: a daemon running as root accepts no resume reports (ADR 0082)");
        return;
    }
    let scratch = crate::commands::Scratch::in_temp("wr-resume-owner");
    let release = scratch.join("release");
    // The owner, a child of the shell: it writes its pid beside `$1`, reports `vim` as itself
    // (signed as the test above signs), and exits once `$1` exists, or after about 10 s.
    let owner = concat!(
        r#"echo $$ > "$1.pid"; body="pid=$$:time=$(date +%s):argv=dmlt"; "#,
        r#"mac=$({ printf '%s:%s' "$body" "$OSC7577_TOKEN" | sha256sum 2>/dev/null "#,
        r#"|| printf '%s:%s' "$body" "$OSC7577_TOKEN" | shasum -a 256; } | cut -d' ' -f1); "#,
        r#"printf '\033]7577;%s:mac=%s\007' "$body" "$mac"; "#,
        r#"i=0; while [ ! -e "$1" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done"#,
    );
    let args = [
        OsString::from("-c"),
        OsString::from(r#"sh -c "$1" owner "$2"; sleep 20"#),
        OsString::from("shell"),
        OsString::from(owner),
        release.clone().into_os_string(),
    ];
    let mut e = env();
    e.push((
        OsString::from(crate::terminal::resume::TOKEN_VARIABLE),
        OsString::from("a-test-token-0123456789"),
    ));
    let store = SessionStore::new();
    store
        .create(SessionSpec {
            interactive: true,
            ..spec(id(72), &args, &e)
        })
        .expect("create");
    let listed = || {
        store
            .described()
            .into_iter()
            .find(|session| session.info.id == id(72))
    };
    let resume = || listed().and_then(|session| session.resume);
    let deadline = Instant::now() + Duration::from_secs(5);
    while resume().is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(
        resume().is_some(),
        "the owner's report became the record within 5 s"
    );
    let t0 = Instant::now();
    assert!(
        !store.watch_resume_owners(t0),
        "a running owner owes no look before output: an idle daemon sleeps"
    );
    assert!(resume().is_some(), "a running owner keeps its record");

    let pid: u32 = std::fs::read_to_string(release.with_extension("pid"))
        .expect("the owner's pid")
        .trim()
        .parse()
        .expect("a pid");
    std::fs::write(&release, b"").expect("release the owner");
    let deadline = Instant::now() + Duration::from_secs(5);
    while crate::terminal::process::identity(pid).is_some() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(
        crate::terminal::process::identity(pid).is_none(),
        "the owner exited within 5 s of its release"
    );
    assert!(store.watch_resume_owners(t0), "its grace starts");
    let almost = t0 + EXIT_GRACE - Duration::from_millis(1);
    assert!(store.watch_resume_owners(almost));
    assert!(resume().is_some(), "within the grace the record stays");
    assert!(
        !store.watch_resume_owners(t0 + EXIT_GRACE),
        "nothing left to watch"
    );
    let shown = listed();
    store.kill(id(72));
    let shown = shown.expect("the shell runs on");
    assert!(shown.resume.is_none(), "the record cleared after the grace");
    assert!(
        listed().is_none(),
        "a closed tab's session, and its record, are gone"
    );
}
