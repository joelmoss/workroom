use std::sync::mpsc;

use super::*;
use crate::terminal::session::ClientIdentity;

fn client(id: u64, kind: ClientKind, host: &str, at: u64, owns_size: bool) -> ClientInfo {
    ClientInfo {
        id,
        identity: ClientIdentity {
            kind: Some(kind),
            hostname: Some(host.to_string()),
            peer: None,
        },
        attached_at: at,
        columns: 80,
        rows: 24,
        owns_size,
        keepalive: KeepaliveState::Answering,
    }
}

fn macs(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| name.to_string()).collect()
}

/// The Mac showing the caller's pane opens the tab; with none, the first Mac attached to the
/// caller's workroom; each only when an app listens there (not an older app), else the next; with
/// neither, or no caller, the first app listening. With no app listening, none.
#[test]
fn the_mac_is_the_callers_then_the_workrooms_first_then_the_first_listening() {
    let caller = [
        client(4, ClientKind::Pane, "mac-b", 20, false),
        client(5, ClientKind::Pane, "mac-c", 30, true),
    ];
    let scope = [
        client(1, ClientKind::App, "mac-z", 1, false),
        client(2, ClientKind::Pane, "mac-a", 10, false),
        client(4, ClientKind::Pane, "mac-b", 20, false),
        client(5, ClientKind::Pane, "mac-c", 30, true),
    ];
    let all = macs(&["mac-d", "mac-a", "mac-b", "mac-c"]);
    // The caller's size owner.
    assert_eq!(
        choose_mac(Some(&caller), &scope, &all).as_deref(),
        Some("mac-c")
    );
    // No pane shows the caller: the earliest pane attached in its workroom, not an app client.
    assert_eq!(
        choose_mac(Some(&[]), &scope, &all).as_deref(),
        Some("mac-a")
    );
    // The showing Mac has no app listening: the first attached to the workroom that has one.
    assert_eq!(
        choose_mac(Some(&caller), &scope, &macs(&["mac-d", "mac-a"])).as_deref(),
        Some("mac-a")
    );
    // Neither has one: the first app listening.
    assert_eq!(
        choose_mac(Some(&caller), &scope, &macs(&["mac-d"])).as_deref(),
        Some("mac-d")
    );
    // From no session.
    assert_eq!(choose_mac(None, &[], &all).as_deref(), Some("mac-d"));
    assert_eq!(choose_mac(Some(&caller), &scope, &[]), None);
    // A stale pane no longer counts as attached.
    let mut stale = scope.clone();
    stale[1].keepalive = KeepaliveState::Stale;
    assert_eq!(
        choose_mac(Some(&[]), &stale, &all).as_deref(),
        Some("mac-b")
    );
}

/// When the showing Mac has no app listening, the workroom's attached Mac that has one is chosen
/// before the first app listening, even when the showing Mac attached first.
#[test]
fn a_showing_mac_not_listening_falls_to_the_workrooms_attached_mac() {
    let caller = [client(1, ClientKind::Pane, "mac-a", 10, true)];
    let scope = [
        client(1, ClientKind::Pane, "mac-a", 10, true),
        client(2, ClientKind::Pane, "mac-b", 20, false),
    ];
    assert_eq!(
        choose_mac(Some(&caller), &scope, &macs(&["mac-c", "mac-b"])).as_deref(),
        Some("mac-b")
    );
}

#[test]
fn a_requests_parameters_are_checked_before_anything_is_looked_up() {
    let ok = asked(
        &json!({"path": "/tmp/a", "line": 3, "column": 2, "split": "down",
                           "wait": true, "timeout_ms": 0}),
    )
    .expect("valid");
    assert_eq!(
        ok,
        Asked {
            path: "/tmp/a".into(),
            real: None,
            line: Some(3),
            column: Some(2),
            split: Some("down"),
            wait: true,
            timeout: Some(Duration::ZERO),
        }
    );
    for refused in [
        json!({}),
        json!({"path": "relative/a"}),
        json!({"path": "/tmp/\u{0}a"}),
        json!({"path": "/tmp/a", "line": 0}),
        json!({"path": "/tmp/a", "line": "3"}),
        json!({"path": "/tmp/a", "column": 2}),
        json!({"path": "/tmp/a", "split": "left"}),
        json!({"path": "/tmp/a", "wait": "yes"}),
        json!({"path": "/tmp/a", "timeout_ms": 10}),
        json!({"path": "/tmp/a", "wait": true, "timeout_ms": -1}),
    ] {
        let error = asked(&refused).expect_err(&refused.to_string());
        assert_eq!(error.kind, kind::INVALID_REQUEST, "{refused}");
    }
}

/// A file opens by its folder's real path and its own name, and says where it really is; a missing
/// one in a folder that exists is a new file; a folder is refused, and a missing folder is
/// `NotFound`.
#[test]
fn a_path_is_a_file_a_new_file_or_refused() {
    let dir = crate::commands::Scratch::in_temp("wr-file-open-path");
    let real = std::fs::canonicalize(&*dir).unwrap();
    std::fs::write(dir.join("a.txt"), "a").unwrap();
    std::os::unix::fs::symlink(&*dir, dir.join("link")).unwrap();
    let at = |name: &str| dir.join(name).to_string_lossy().into_owned();

    let real_at = |name: &str| real.join(name).to_string_lossy().into_owned();
    let there = |name: &str| Ok((real_at(name), Some(real_at(name)), false));
    assert_eq!(checked(&at("a.txt")), there("a.txt"));
    assert_eq!(checked(&at("link/a.txt")), there("a.txt"));
    assert_eq!(
        checked(&at("new.txt")),
        Ok((real_at("new.txt"), None, true))
    );
    assert_eq!(
        checked(&at("link")).unwrap_err().kind,
        kind::INVALID_REQUEST
    );
    assert_eq!(
        checked(&at("missing/new.txt")).unwrap_err().kind,
        kind::NOT_FOUND
    );
    // A file where a folder should be.
    assert_eq!(
        checked(&at("a.txt/new.txt")).unwrap_err().kind,
        kind::NOT_FOUND
    );
}

/// A link at the leaf keeps its own name, and says where it really leads, wherever that is; a link
/// to nothing is a new file, its folder's real path in front of its own name.
#[test]
fn a_link_to_a_file_keeps_its_name_and_says_where_it_leads() {
    let dir = crate::commands::Scratch::in_temp("wr-file-open-link");
    let real = std::fs::canonicalize(&*dir).unwrap();
    std::fs::create_dir(dir.join("a")).unwrap();
    std::fs::create_dir(dir.join("b")).unwrap();
    std::fs::write(dir.join("b/real.txt"), "real").unwrap();
    std::os::unix::fs::symlink("../b/real.txt", dir.join("a/link.txt")).unwrap();
    std::os::unix::fs::symlink("../b/none.txt", dir.join("a/dangling.txt")).unwrap();
    let at = |name: &str| dir.join(name).to_string_lossy().into_owned();
    let real_at = |name: &str| real.join(name).to_string_lossy().into_owned();

    assert_eq!(
        checked(&at("a/link.txt")),
        Ok((real_at("a/link.txt"), Some(real_at("b/real.txt")), false))
    );
    assert_eq!(
        checked(&at("a/dangling.txt")),
        Ok((real_at("a/dangling.txt"), None, true))
    );
}

/// A `file.opened` from a session reaches the subscribers of its workroom and of every scope
/// unfiltered, and one from no session reaches every subscriber.
#[test]
fn a_file_opened_reaches_its_callers_scope_or_from_no_session_everyone() {
    let asked = asked(&json!({"path": "/tmp/a"})).unwrap();
    let scoped = |workroom: &str| Filter {
        scope: Some(json!({"kind": "workroom", "id": workroom})),
        ..Filter::default()
    };
    let from_wr1 = event(
        &asked,
        "r",
        false,
        Some("s-1"),
        Some("wr-1"),
        Some("mac"),
        None,
    );
    assert!(scoped("wr-1").passes(&from_wr1, false));
    assert!(!scoped("wr-2").passes(&from_wr1, false));
    assert!(Filter::default().passes(&from_wr1, false));
    let session = |id: &str| Filter {
        session: Some(id.into()),
        ..Filter::default()
    };
    assert!(session("s-1").passes(&from_wr1, false));
    assert!(!session("s-2").passes(&from_wr1, false));
    let outside = event(&asked, "r", false, None, None, Some("mac"), None);
    assert!(scoped("wr-2").passes(&outside, false));
    assert!(session("s-2").passes(&outside, false));
    let other_types = Filter {
        types: Some(vec![name::CREATED.into()]),
        ..Filter::default()
    };
    assert!(!other_types.passes(&outside, false));
}

/// What `open` sent, in order.
type Sent = mpsc::Receiver<(Result<Value, ApiError>, bool)>;

/// A store with an app listening on `mac`, and the flag that ends its subscription.
fn listening(mac: &str) -> (SessionStore, Arc<AtomicBool>) {
    let sessions = SessionStore::new();
    let ended = Arc::new(AtomicBool::new(false));
    sessions
        .hooks()
        .file_opens
        .listen(mac.into(), None, Filter::default(), Arc::clone(&ended));
    (sessions, ended)
}

/// Of two apps listening on one Mac, the first to subscribe is the one the event names; one that
/// named no app is null.
#[test]
fn of_two_apps_on_the_mac_the_first_to_subscribe_is_named() {
    let (_dir, path) = temp_file();
    let sessions = SessionStore::new();
    let registry = &sessions.hooks().file_opens;
    let flag = || Arc::new(AtomicBool::new(false));
    let (anon, a, b) = (flag(), flag(), flag());
    registry.listen("mac-z".into(), None, Filter::default(), Arc::clone(&anon));
    registry.listen(
        "mac".into(),
        Some("a".into()),
        Filter::default(),
        Arc::clone(&a),
    );
    registry.listen(
        "mac".into(),
        Some("b".into()),
        Filter::default(),
        Arc::clone(&b),
    );
    let hearing = registry.hearing(&json!({"event": name::FILE_OPENED, "by": null,
                                           "workroom": null}));
    let caller = [client(1, ClientKind::Pane, "mac", 10, true)];
    assert_eq!(
        choose(Some(&caller), &caller, &hearing),
        Some(Hearer {
            hostname: "mac".into(),
            app: Some("a".into())
        })
    );
    assert_eq!(
        choose(None, &[], &hearing),
        Some(Hearer {
            hostname: "mac-z".into(),
            app: None
        })
    );

    // Through `open`: the event names "a", and a report from no listening connection is taken
    // as a's.
    anon.store(true, Ordering::SeqCst);
    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    let id = id.expect("held");
    let told = registry.lock().pending[&id].event.clone();
    assert_eq!(told["hostname"], "mac");
    assert_eq!(told["app"], "a");
    report_of(&sessions, json!({"request": id, "state": "opened"})).unwrap();
    assert!(next(&sent).1);
    // b ending doesn't end the wait; a ending does.
    b.store(true, Ordering::SeqCst);
    assert!(
        sent.recv_timeout(RECHECK * 3).is_err(),
        "b ending ended the wait"
    );
    a.store(true, Ordering::SeqCst);
    let (result, more) = next(&sent);
    assert_eq!(result.unwrap_err().kind, kind::APP_NOT_LISTENING);
    assert!(!more);
}

/// Runs `open` for `params` on a thread of its own, answering within `within`, and the request's
/// id once its `file.opened` is held.
fn opening(
    sessions: &SessionStore,
    params: Value,
    within: Duration,
    dropped: Arc<AtomicBool>,
) -> (Sent, Option<String>) {
    let asked = asked(&params).expect("valid");
    let (sent, received) = mpsc::channel();
    let store = sessions.clone();
    std::thread::spawn(move || {
        open(&store, None, &asked, &dropped, within, &|result, more| {
            sent.send((result, more)).is_ok()
        });
    });
    let registry = &sessions.hooks().file_opens;
    let deadline = Instant::now() + Duration::from_secs(5);
    let id = loop {
        let pending = registry.lock().pending.keys().next().cloned();
        if let Some(id) = pending {
            break Some(id);
        }
        if Instant::now() > deadline {
            break None;
        }
        std::thread::sleep(Duration::from_millis(5));
    };
    (received, id)
}

fn next(sent: &Sent) -> (Result<Value, ApiError>, bool) {
    sent.recv_timeout(Duration::from_secs(5)).expect("a reply")
}

fn report_of(sessions: &SessionStore, params: Value) -> Result<Value, ApiError> {
    report_to(&sessions.hooks().file_opens, &params, &[])
}

fn temp_file() -> (crate::commands::Scratch, String) {
    let dir = crate::commands::Scratch::in_temp("wr-file-open");
    let path = dir.join("a.txt");
    std::fs::write(&path, "a").unwrap();
    (dir, path.to_string_lossy().into_owned())
}

#[test]
fn with_no_app_listening_an_open_is_refused_at_once() {
    let (_dir, path) = temp_file();
    let sessions = SessionStore::new();
    let (sent, id) = opening(
        &sessions,
        json!({"path": path}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    assert_eq!(id, None);
    let (result, more) = next(&sent);
    assert_eq!(result.unwrap_err().kind, kind::APP_NOT_LISTENING);
    assert!(!more);
}

/// The app's first report answers: the tab it opened or focused, the position asked for, and the
/// workroom it said; a later report is ignored, and once answered the request is no longer held.
#[test]
fn an_open_is_answered_by_the_apps_first_report() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "line": 4}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    let id = id.expect("held");
    report_of(
        &sessions,
        json!({"request": id, "state": "focused", "workroom": "wr-1"}),
    )
    .unwrap();
    let (result, more) = next(&sent);
    let reply = result.unwrap();
    assert!(!more);
    assert_eq!(reply["tab"], "focused");
    assert_eq!(reply["workroom"], "wr-1");
    assert_eq!(
        (reply["line"].clone(), reply["column"].clone()),
        (json!(4), Value::Null)
    );
    assert_eq!(reply["new_file"], false);
    assert_eq!(reply["request"], id.as_str());
    assert_eq!(reply.get("saved"), None);
    // Answered: no longer held.
    // Polled to a deadline, not slept on: the request is let go on the opener's thread.
    let deadline = Instant::now() + Duration::from_secs(5);
    let kind = loop {
        let kind = report_of(
            &sessions,
            json!({"request": id, "state": "closed", "saved": true}),
        )
        .err()
        .map(|error| error.kind);
        if kind == Some(kind::TARGET_NOT_FOUND) || Instant::now() > deadline {
            break kind;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(
        kind,
        Some(kind::TARGET_NOT_FOUND),
        "the answered request was still held after 5 s"
    );
}

#[test]
fn a_failed_report_is_the_requests_error() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let (sent, id) = opening(
        &sessions,
        json!({"path": path}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    report_of(
        &sessions,
        json!({"request": id.unwrap(), "state": "failed",
               "error": {"kind": "NoTarget", "message": "in no project"}}),
    )
    .unwrap();
    let error = next(&sent).0.unwrap_err();
    assert_eq!(
        (error.kind, error.message.as_str()),
        (kind::NO_TARGET, "in no project")
    );
}

#[test]
fn an_open_nobody_answers_in_time_is_app_not_listening() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let (sent, _) = opening(
        &sessions,
        json!({"path": path}),
        Duration::from_millis(300),
        Arc::new(AtomicBool::new(false)),
    );
    let error = next(&sent).0.unwrap_err();
    assert_eq!(error.kind, kind::APP_NOT_LISTENING);
    assert!(
        error.message.contains("no app answered"),
        "{}",
        error.message
    );
}

/// With `wait`, the first reply says `more`, and the last comes once the tab has closed, saying
/// whether it was saved; a `closed` before any other report is an `opened` then a `closed`.
#[test]
fn a_wait_answers_again_once_the_tab_has_closed() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    let id = id.unwrap();
    report_of(&sessions, json!({"request": id, "state": "opened"})).unwrap();
    let (first, more) = next(&sent);
    assert!(more);
    assert_eq!(first.unwrap()["tab"], "opened");
    report_of(
        &sessions,
        json!({"request": id, "state": "closed", "saved": true}),
    )
    .unwrap();
    let (last, more) = next(&sent);
    assert!(!more);
    let last = last.unwrap();
    assert_eq!(
        (last["tab"].clone(), last["saved"].clone()),
        (json!("opened"), json!(true))
    );

    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    report_of(
        &sessions,
        json!({"request": id.unwrap(), "state": "closed"}),
    )
    .unwrap();
    assert!(next(&sent).1);
    let (last, more) = next(&sent);
    assert!(!more);
    assert_eq!(last.unwrap()["saved"], false);
}

/// The timeout counts from the request: an app that hasn't answered by then ends the wait with
/// `WaitTimeout`, not `AppNotListening` once the longer answer deadline passes.
#[test]
fn a_wait_times_out_before_its_first_report() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let started = Instant::now();
    let (sent, _) = opening(
        &sessions,
        json!({"path": path, "wait": true, "timeout_ms": 200}),
        Duration::from_secs(30),
        Arc::new(AtomicBool::new(false)),
    );
    let (reply, more) = next(&sent);
    assert!(!more);
    assert_eq!(reply.unwrap_err().kind, kind::WAIT_TIMEOUT);
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "{:?}",
        started.elapsed()
    );
}

#[test]
fn a_wait_ends_at_its_timeout_or_when_its_app_stops_listening() {
    let (_dir, path) = temp_file();
    let (sessions, ended) = listening("mac");
    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true, "timeout_ms": 300}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    report_of(
        &sessions,
        json!({"request": id.unwrap(), "state": "opened"}),
    )
    .unwrap();
    assert!(next(&sent).1);
    assert_eq!(next(&sent).0.unwrap_err().kind, kind::WAIT_TIMEOUT);

    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true}),
        ANSWER,
        Arc::new(AtomicBool::new(false)),
    );
    report_of(
        &sessions,
        json!({"request": id.unwrap(), "state": "opened"}),
    )
    .unwrap();
    assert!(next(&sent).1);
    ended.store(true, Ordering::SeqCst);
    let error = next(&sent).0.unwrap_err();
    assert_eq!(error.kind, kind::APP_NOT_LISTENING);
    assert!(
        error.message.contains("before the file tab closed"),
        "{}",
        error.message
    );
}

/// A connection that closes drops its request: nothing more is sent, and the app's report finds
/// nothing held.
#[test]
fn a_dropped_connection_drops_its_request() {
    let (_dir, path) = temp_file();
    let (sessions, _ended) = listening("mac");
    let dropped = Arc::new(AtomicBool::new(false));
    let (sent, id) = opening(
        &sessions,
        json!({"path": path, "wait": true}),
        ANSWER,
        Arc::clone(&dropped),
    );
    dropped.store(true, Ordering::SeqCst);
    sessions.hooks().file_opens.wake();
    // A check that nothing comes: a slow runner can only make it pass later, never fail it.
    assert!(
        sent.recv_timeout(Duration::from_secs(3)).is_err(),
        "a reply went to a dropped connection within 3 s"
    );
    assert_eq!(
        report_of(
            &sessions,
            json!({"request": id.unwrap(), "state": "opened"})
        )
        .unwrap_err()
        .kind,
        kind::TARGET_NOT_FOUND
    );
}

/// The app that answered is the listening subscription on the reporting connection, else the
/// first listening on the Mac the event named, else the first that hears it.
#[test]
fn the_answering_app_is_the_reporting_connections_then_the_named_macs() {
    let flag = || Arc::new(AtomicBool::new(false));
    let (a, b, c) = (flag(), flag(), flag());
    let listener = |mac: &str, ended: &Arc<AtomicBool>| Listener {
        hostname: mac.into(),
        app: None,
        filter: Filter::default(),
        ended: Arc::clone(ended),
    };
    let listeners = [
        listener("mac-a", &a),
        listener("mac-b", &b),
        listener("mac-b", &c),
    ];
    let event = json!({"event": name::FILE_OPENED, "hostname": "mac-b", "by": null,
                       "workroom": null});
    let found = |from: &[Arc<AtomicBool>]| answerer(&listeners, &event, from).unwrap();
    assert!(Arc::ptr_eq(&found(&[Arc::clone(&c)]), &c));
    assert!(Arc::ptr_eq(&found(&[]), &b));
    b.store(true, Ordering::SeqCst);
    assert!(Arc::ptr_eq(&found(&[]), &c));
    c.store(true, Ordering::SeqCst);
    assert!(Arc::ptr_eq(&found(&[]), &a));
}

#[test]
fn a_report_is_checked() {
    let sessions = SessionStore::new();
    for refused in [
        json!({"state": "opened"}),
        json!({"request": "r", "state": "shown"}),
        json!({"request": "r", "state": "opened", "workroom": 3}),
        json!({"request": "r", "state": "closed", "saved": "yes"}),
    ] {
        assert_eq!(
            report_of(&sessions, refused.clone()).unwrap_err().kind,
            kind::INVALID_REQUEST,
            "{refused}"
        );
    }
    assert_eq!(
        report_of(&sessions, json!({"request": "r", "state": "opened"}))
            .unwrap_err()
            .kind,
        kind::TARGET_NOT_FOUND
    );
}
