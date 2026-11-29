//! The daemon's `transcripts` requests, one scan at a time (#772).
//!
//! One worker thread runs the scans, one after another. A request joins the scan running for its
//! scope when that one lists at least as many rows, or the one queued for its scope (raising its
//! limit), or queues a new one; past [`MAX_QUEUED`] queued scans it is `busy`. So however many
//! requests come, and however long a hung filesystem holds a read, the daemon has two threads on
//! it: the worker and the timer.
//!
//! The timer answers each request [`DEADLINE`] after it came, if its scan hasn't: with the rows
//! that scan has found so far (none for a scan still queued), `truncated: true` and
//! `pending: true`. The running scan goes on and fills the cache, so the next request finds what
//! it read; a queued one that no request waits for any more is dropped, so it holds no place in
//! the queue. Whichever of the two takes a request's waiter from the state answers it, so each
//! gets exactly one reply.

use std::collections::VecDeque;
use std::panic::AssertUnwindSafe;
use std::path::Path;
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{CACHE, Caps, Hooks, Request, Roots, Scope, list_with};
use crate::util::lock_or_recover;

/// How long a request waits for its scan before it is answered with what has been found.
pub const DEADLINE: Duration = Duration::from_secs(20);
/// The most scans waiting behind the running one, each for another scope.
pub const MAX_QUEUED: usize = 8;

/// How a request is answered: its reply's result, or its error (`busy`, `unavailable`).
pub type Answer = Box<dyn FnOnce(Result<Value, &'static str>) + Send>;

/// The scan a [`Scanner`] runs: a request's reply, telling the callback each row as it is found.
pub type Scan = Box<dyn Fn(&Request, &mut dyn FnMut(&Value)) -> Value + Send + Sync>;

/// A request waiting for its scan.
struct Waiter {
    deadline: Instant,
    limit: usize,
    answer: Answer,
}

/// A scan running or queued, and the requests waiting for it.
struct Flight {
    scope: Scope,
    limit: usize,
    waiters: Vec<Waiter>,
    /// The rows found so far, newest first.
    rows: Vec<Value>,
}

#[derive(Default)]
struct State {
    running: Option<Flight>,
    queued: VecDeque<Flight>,
    /// The worker and the timer are running.
    started: bool,
    /// Scans begun, for tests.
    scans: u64,
}

/// Runs `transcripts` scans one at a time and answers each request by its deadline.
pub struct Scanner {
    state: Mutex<State>,
    /// Wakes the worker: a scan was queued.
    work: Condvar,
    /// Wakes the timer: a request came, so the next deadline may be sooner.
    timer: Condvar,
    deadline: Duration,
    max_queued: usize,
    scan: Scan,
}

/// The daemon's one scanner, over its own home's transcripts and the daemon's [`CACHE`].
pub static SCANNER: LazyLock<Arc<Scanner>> =
    LazyLock::new(|| Scanner::new(daemon_deadline(), MAX_QUEUED, Box::new(daemon_scan)));

fn daemon_scan(request: &Request, row: &mut dyn FnMut(&Value)) -> Value {
    let Some(roots) = Roots::from_env() else {
        return json!({"transcripts": [], "truncated": false});
    };
    #[cfg(feature = "test-support")]
    let reading: Option<&dyn Fn(&Path)> = Some(&test_stall);
    #[cfg(not(feature = "test-support"))]
    let reading: Option<&dyn Fn(&Path)> = None;
    list_with(
        request,
        &roots,
        &CACHE,
        Caps::DAEMON,
        Hooks {
            row: Some(row),
            reading,
        },
    )
}

/// [`DEADLINE`], or a test's (`WORKROOMD_TEST_TRANSCRIPTS_DEADLINE_MS`) in a build with
/// `test-support`.
fn daemon_deadline() -> Duration {
    #[cfg(feature = "test-support")]
    if let Some(millis) = std::env::var("WORKROOMD_TEST_TRANSCRIPTS_DEADLINE_MS")
        .ok()
        .and_then(|millis| millis.parse().ok())
    {
        return Duration::from_millis(millis);
    }
    DEADLINE
}

/// A test's stalled read: the daemon's first file read waits
/// `WORKROOMD_TEST_TRANSCRIPTS_STALL_MS`, as a read from a hung mount would. Only a build with
/// `test-support` reads it.
#[cfg(feature = "test-support")]
fn test_stall(_path: &Path) {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        if let Some(millis) = std::env::var("WORKROOMD_TEST_TRANSCRIPTS_STALL_MS")
            .ok()
            .and_then(|millis| millis.parse().ok())
        {
            std::thread::sleep(Duration::from_millis(millis));
        }
    });
}

/// `reply` with at most `limit` rows, `truncated` when it had more.
fn cut(reply: &Value, limit: usize) -> Value {
    let rows = reply["transcripts"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let truncated = reply["truncated"].as_bool().unwrap_or(false) || rows.len() > limit;
    json!({"transcripts": rows[..rows.len().min(limit)], "truncated": truncated})
}

fn wait<'a>(condvar: &Condvar, state: MutexGuard<'a, State>) -> MutexGuard<'a, State> {
    condvar.wait(state).unwrap_or_else(PoisonError::into_inner)
}

impl Scanner {
    /// A scanner that runs `scan` and answers a request `deadline` after it came at the latest,
    /// with at most `max_queued` scans waiting. Its threads start with its first request.
    pub fn new(deadline: Duration, max_queued: usize, scan: Scan) -> Arc<Scanner> {
        Arc::new(Scanner {
            state: Mutex::new(State::default()),
            work: Condvar::new(),
            timer: Condvar::new(),
            deadline,
            max_queued,
            scan,
        })
    }

    /// Answers `request` with `answer`, once: when its scan ends, at its deadline, or at once
    /// with `busy` (the queue is full) or `unavailable` (no thread could start).
    pub fn ask(self: &Arc<Self>, request: Request, answer: Answer) {
        let waiter = Waiter {
            deadline: Instant::now() + self.deadline,
            limit: request.limit,
            answer,
        };
        let mut state = lock_or_recover(&self.state);
        if !state.started {
            if self.start().is_err() {
                drop(state);
                return (waiter.answer)(Err("unavailable"));
            }
            state.started = true;
        }
        let joins_running = state
            .running
            .as_ref()
            .is_some_and(|flight| flight.scope == request.scope && flight.limit >= request.limit);
        let queued = state
            .queued
            .iter()
            .position(|flight| flight.scope == request.scope);
        if joins_running {
            if let Some(flight) = state.running.as_mut() {
                flight.waiters.push(waiter);
            }
        } else if let Some(at) = queued {
            let flight = &mut state.queued[at];
            flight.limit = flight.limit.max(request.limit);
            flight.waiters.push(waiter);
        } else if state.queued.len() >= self.max_queued {
            drop(state);
            return (waiter.answer)(Err("busy"));
        } else {
            state.queued.push_back(Flight {
                scope: request.scope,
                limit: request.limit,
                waiters: vec![waiter],
                rows: Vec::new(),
            });
            self.work.notify_one();
        }
        self.timer.notify_one();
    }

    /// Starts the worker and the timer. A timer that can't start leaves the worker answering
    /// each request when its scan ends.
    fn start(self: &Arc<Self>) -> std::io::Result<()> {
        let worker = Arc::clone(self);
        std::thread::Builder::new()
            .name("transcripts".into())
            .spawn(move || worker.work_loop())?;
        let timer = Arc::clone(self);
        let _ = std::thread::Builder::new()
            .name("transcripts-timer".into())
            .spawn(move || timer.timer_loop());
        Ok(())
    }

    /// Scans begun so far.
    #[cfg(test)]
    pub fn scans(&self) -> u64 {
        lock_or_recover(&self.state).scans
    }

    fn work_loop(&self) {
        loop {
            let request = {
                let mut state = lock_or_recover(&self.state);
                let flight = loop {
                    match state.queued.pop_front() {
                        Some(flight) => break flight,
                        None => state = wait(&self.work, state),
                    }
                };
                let request = Request {
                    scope: flight.scope.clone(),
                    limit: flight.limit,
                };
                state.running = Some(flight);
                state.scans += 1;
                request
            };
            let mut on_row = |row: &Value| {
                if let Some(flight) = lock_or_recover(&self.state).running.as_mut() {
                    flight.rows.push(row.clone());
                }
            };
            // A scan that panics answers its requests `unavailable`, and the next one runs.
            let result =
                std::panic::catch_unwind(AssertUnwindSafe(|| (self.scan)(&request, &mut on_row)))
                    .map_err(|_| "unavailable");
            let waiters = lock_or_recover(&self.state)
                .running
                .take()
                .map(|flight| flight.waiters)
                .unwrap_or_default();
            for waiter in waiters {
                (waiter.answer)(match &result {
                    Ok(reply) => Ok(cut(reply, waiter.limit)),
                    Err(error) => Err(error),
                });
            }
        }
    }

    fn timer_loop(&self) {
        let mut state = lock_or_recover(&self.state);
        loop {
            let now = Instant::now();
            let mut due: Vec<(Waiter, Vec<Value>)> = Vec::new();
            let mut next: Option<Instant> = None;
            let State {
                running, queued, ..
            } = &mut *state;
            for flight in running.iter_mut().chain(queued.iter_mut()) {
                let mut at = 0;
                while at < flight.waiters.len() {
                    if flight.waiters[at].deadline <= now {
                        let waiter = flight.waiters.swap_remove(at);
                        let rows = flight.rows.iter().take(waiter.limit).cloned().collect();
                        due.push((waiter, rows));
                    } else {
                        let deadline = flight.waiters[at].deadline;
                        next = Some(next.map_or(deadline, |next| next.min(deadline)));
                        at += 1;
                    }
                }
            }
            // A queued scan no one waits for any more gives its place up: the next request for
            // its scope queues it again. The running one goes on, to fill the cache.
            queued.retain(|flight| !flight.waiters.is_empty());
            if !due.is_empty() {
                drop(state);
                for (waiter, rows) in due {
                    (waiter.answer)(Ok(
                        json!({"transcripts": rows, "truncated": true, "pending": true}),
                    ));
                }
                state = lock_or_recover(&self.state);
                continue;
            }
            state = match next {
                None => wait(&self.timer, state),
                Some(next) => {
                    self.timer
                        .wait_timeout(state, next.saturating_duration_since(now))
                        .unwrap_or_else(PoisonError::into_inner)
                        .0
                }
            };
        }
    }
}

#[cfg(test)]
mod tests;
