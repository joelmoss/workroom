//! The scanner's scheduling, over a scan each test holds and lets go of.

use super::*;
use std::sync::mpsc::{Receiver, Sender, channel};

type Reply = Result<Value, &'static str>;

/// A scan that tells `started` each request it begins, finds `row` for it, and then waits for
/// `release` before answering with that row.
fn held_scan(started: Sender<Request>, release: Receiver<()>) -> Scan {
    let release = Mutex::new(release);
    Box::new(move |request, on_row| {
        let row = json!({"scope": format!("{:?}", request.scope), "limit": request.limit});
        on_row(&row);
        let _ = started.send(request.clone());
        let _ = lock_or_recover(&release).recv();
        json!({"transcripts": [row], "truncated": false})
    })
}

fn ask(scanner: &Arc<Scanner>, scope: Scope, limit: usize) -> Receiver<Reply> {
    let (send, receive) = channel();
    scanner.ask(
        Request { scope, limit },
        Box::new(move |reply| {
            let _ = send.send(reply);
        }),
    );
    receive
}

fn cwd(path: &str) -> Scope {
    Scope::Cwd(path.into())
}

const WAIT: Duration = Duration::from_secs(10);

#[test]
fn one_scan_at_a_time_and_a_request_joins_its_scopes() {
    let (started, starts) = channel();
    let (release, released) = channel();
    let scanner = Scanner::new(WAIT * 3, 8, held_scan(started, released));
    let first = ask(&scanner, cwd("/a"), 10);
    assert_eq!(starts.recv_timeout(WAIT).unwrap().scope, cwd("/a"));
    // The same scope and no more rows joins it; another scope, or more rows, waits behind it.
    let joined = ask(&scanner, cwd("/a"), 5);
    let other = ask(&scanner, cwd("/b"), 10);
    let more = ask(&scanner, cwd("/a"), 20);
    let other_again = ask(&scanner, cwd("/b"), 30);
    // Nothing else begins while one runs.
    assert!(starts.recv_timeout(Duration::from_millis(200)).is_err());
    release.send(()).unwrap();
    let first = first.recv_timeout(WAIT).unwrap().unwrap();
    let joined = joined.recv_timeout(WAIT).unwrap().unwrap();
    assert_eq!(first, joined, "one scan's reply");
    assert_eq!(first["transcripts"][0]["limit"], 10);
    // The queued scan for /b runs once for both, with the larger limit.
    let next = starts.recv_timeout(WAIT).unwrap();
    assert_eq!((next.scope, next.limit), (cwd("/b"), 30));
    release.send(()).unwrap();
    assert_eq!(
        other.recv_timeout(WAIT).unwrap().unwrap(),
        other_again.recv_timeout(WAIT).unwrap().unwrap()
    );
    assert_eq!(starts.recv_timeout(WAIT).unwrap().limit, 20);
    release.send(()).unwrap();
    assert!(more.recv_timeout(WAIT).unwrap().is_ok());
    assert_eq!(scanner.scans(), 3);
}

#[test]
fn a_full_queue_is_busy_at_once() {
    let (started, starts) = channel();
    let (release, released) = channel();
    let scanner = Scanner::new(WAIT * 3, 1, held_scan(started, released));
    let running = ask(&scanner, cwd("/a"), 10);
    starts.recv_timeout(WAIT).unwrap();
    let queued = ask(&scanner, cwd("/b"), 10);
    let refused = ask(&scanner, cwd("/c"), 10);
    assert_eq!(refused.recv_timeout(WAIT).unwrap(), Err("busy"));
    // One joining a queued scan takes no place of its own.
    let joined = ask(&scanner, cwd("/b"), 10);
    release.send(()).unwrap();
    release.send(()).unwrap();
    assert!(running.recv_timeout(WAIT).unwrap().is_ok());
    assert!(queued.recv_timeout(WAIT).unwrap().is_ok());
    assert!(joined.recv_timeout(WAIT).unwrap().is_ok());
}

#[test]
fn a_request_past_its_deadline_gets_what_was_found_once() {
    let (started, starts) = channel();
    let (release, released) = channel();
    let scanner = Scanner::new(Duration::from_millis(150), 8, held_scan(started, released));
    let running = ask(&scanner, cwd("/a"), 10);
    starts.recv_timeout(WAIT).unwrap();
    let queued = ask(&scanner, cwd("/b"), 10);
    // The running scan's row so far, and nothing for the one still queued: both still looking.
    let reply = running.recv_timeout(WAIT).unwrap().unwrap();
    assert_eq!(reply["truncated"], true);
    assert_eq!(reply["pending"], true);
    assert_eq!(reply["transcripts"].as_array().unwrap().len(), 1);
    assert_eq!(reply["transcripts"][0]["limit"], 10);
    assert_eq!(
        queued.recv_timeout(WAIT).unwrap().unwrap(),
        json!({"transcripts": [], "truncated": true, "pending": true})
    );
    // The running scan goes on to its end, and no request is answered twice.
    release.send(()).unwrap();
    let next = ask(&scanner, cwd("/c"), 10);
    // /c beginning means /a has ended and answered whoever still waited: no one. /b, which no
    // one waited for any more, never ran.
    assert_eq!(starts.recv_timeout(WAIT).unwrap().scope, cwd("/c"));
    assert!(running.try_recv().is_err());
    assert!(queued.try_recv().is_err());
    release.send(()).unwrap();
    let reply = next.recv_timeout(WAIT).unwrap().unwrap();
    assert!(
        reply.get("pending").is_none(),
        "a finished scan's reply: {reply}"
    );
    assert_eq!(scanner.scans(), 2);
}

#[test]
fn a_queued_scan_no_one_waits_for_gives_its_place_up() {
    let (started, starts) = channel();
    let (release, released) = channel();
    let scanner = Scanner::new(Duration::from_millis(150), 1, held_scan(started, released));
    let running = ask(&scanner, cwd("/a"), 10);
    assert_eq!(starts.recv_timeout(WAIT).unwrap().scope, cwd("/a"));
    let queued = ask(&scanner, cwd("/b"), 10);
    // Both are answered at their deadline, and /b's scan leaves the queue with its last waiter.
    assert_eq!(
        running.recv_timeout(WAIT).unwrap().unwrap()["pending"],
        true
    );
    assert_eq!(queued.recv_timeout(WAIT).unwrap().unwrap()["pending"], true);
    // So the one place is free for another scope.
    let other = ask(&scanner, cwd("/c"), 10);
    release.send(()).unwrap();
    assert_eq!(starts.recv_timeout(WAIT).unwrap().scope, cwd("/c"));
    release.send(()).unwrap();
    assert!(other.recv_timeout(WAIT).unwrap().is_ok(), "not busy");
    assert_eq!(scanner.scans(), 2);
}

#[test]
fn a_reply_is_cut_to_each_request_s_limit() {
    let scanner = Scanner::new(
        WAIT,
        8,
        Box::new(|_, _| json!({"transcripts": [1, 2, 3], "truncated": false})),
    );
    let reply = ask(&scanner, Scope::All, 2).recv_timeout(WAIT).unwrap();
    assert_eq!(reply, Ok(json!({"transcripts": [1, 2], "truncated": true})));
    let reply = ask(&scanner, Scope::All, 3).recv_timeout(WAIT).unwrap();
    assert_eq!(
        reply,
        Ok(json!({"transcripts": [1, 2, 3], "truncated": false}))
    );
}

#[test]
fn a_scan_that_panics_is_unavailable_and_the_next_one_runs() {
    let scanner = Scanner::new(
        WAIT,
        8,
        Box::new(|request, _| {
            assert!(request.scope != cwd("/panic"), "a scan's bug");
            json!({"transcripts": [], "truncated": false})
        }),
    );
    let reply = ask(&scanner, cwd("/panic"), 1).recv_timeout(WAIT).unwrap();
    assert_eq!(reply, Err("unavailable"));
    let reply = ask(&scanner, cwd("/fine"), 1).recv_timeout(WAIT).unwrap();
    assert!(reply.is_ok());
}
