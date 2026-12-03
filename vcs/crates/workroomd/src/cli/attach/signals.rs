//! Says in the pane which signal ended `workroom attach`, and who sent it, before the signal ends
//! it.
//!
//! A pane's attach that is killed leaves only the terminal's own "Process exited", while its
//! session lives on in the daemon, so the pane reads as a daemon crash. On 2026-12-03 a `pkill`
//! whose options came after its pattern SIGTERMed every pane's `login` at once, and nothing said
//! so: the sender had to be dug out of launchd's log. This line names it.
//!
//! The daemon's own fatal signals are handled the same way (`crate::daemon::log`): the handler
//! only records the signal and wakes a thread, which writes the line, then restores the default
//! action and raises the signal again, so whoever waits on this process still sees it killed by
//! that signal.

use std::sync::atomic::{AtomicI32, Ordering};

/// The signals whose default action ends an attach, and that something else sends it.
const WATCHED: [libc::c_int; 4] = [libc::SIGHUP, libc::SIGINT, libc::SIGQUIT, libc::SIGTERM];

/// The write end of the pipe that wakes the reporting thread; -1 before `report` set it up.
static PIPE: AtomicI32 = AtomicI32::new(-1);
/// The first watched signal to arrive, 0 until one does.
static SIGNAL: AtomicI32 = AtomicI32::new(0);
/// The pid that sent it, 0 when the kernel did (a terminal hanging up) or no pid came with it.
static SENDER: AtomicI32 = AtomicI32::new(0);

extern "C" fn caught(signal: libc::c_int, info: *mut libc::siginfo_t, _: *mut libc::c_void) {
    // Only async-signal-safe work: atomics and one `write`.
    let sender = if info.is_null() {
        0
    } else {
        // SAFETY: the kernel passes a live siginfo to an SA_SIGINFO handler.
        unsafe { (*info).si_pid() }
    };
    if SIGNAL
        .compare_exchange(0, signal, Ordering::SeqCst, Ordering::SeqCst)
        .is_ok()
    {
        SENDER.store(sender, Ordering::SeqCst);
        let byte = 1u8;
        // SAFETY: one byte from a live local into the pipe `report` made; a failed write only
        // means the line goes unsaid.
        unsafe { libc::write(PIPE.load(Ordering::SeqCst), (&byte as *const u8).cast(), 1) };
    }
}

/// From here on, a watched signal prints `workroomd: killed by signal 15 (SIGTERM) from pid 83981
/// (pkill)` to the pane before it ends this process. A signal this process was started ignoring
/// stays ignored. Both ends of the pipe are close-on-exec, and an `exec` (`fall_back_to_shell`)
/// puts every caught signal back to its default, so the shell that replaces this process inherits
/// none of it.
pub(super) fn report() {
    let mut fds = [-1; 2];
    // SAFETY: `pipe` fills the two-element array it is given.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return;
    }
    for fd in fds {
        wr_exec::set_cloexec(fd, true);
    }
    let [read, write] = fds;
    // SAFETY: `getppid` takes no arguments.
    let parent = unsafe { libc::getppid() };
    let reporter = std::thread::Builder::new()
        .name("attach-signals".into())
        .spawn(move || {
            let mut byte = 0u8;
            // SAFETY: one byte into a live local, from a descriptor this thread alone reads.
            while unsafe { libc::read(read, (&mut byte as *mut u8).cast(), 1) } != 1 {}
            let signal = SIGNAL.load(Ordering::SeqCst);
            let sender = SENDER.load(Ordering::SeqCst);
            let line = describe(signal, sender, parent);
            // Written from its own thread and waited for at most a second, as the daemon's fatal
            // signals are: a pane that stopped reading (an app that hangs) must not keep the
            // signal from ending this process. `say` never panics, so a terminal that hung up
            // only loses the line.
            let (said, wait) = std::sync::mpsc::channel();
            if std::thread::Builder::new()
                .spawn(move || {
                    super::say(&line);
                    let _ = said.send(());
                })
                .is_ok()
            {
                let _ = wait.recv_timeout(std::time::Duration::from_secs(1));
            }
            // SAFETY: plain integers; the default action for every watched signal ends the
            // process.
            unsafe {
                libc::signal(signal, libc::SIG_DFL);
                libc::raise(signal);
            }
            std::process::exit(128 + signal);
        });
    if reporter.is_err() {
        // SAFETY: both descriptors are this function's own and nothing else has them.
        unsafe {
            libc::close(read);
            libc::close(write);
        }
        return;
    }
    PIPE.store(write, Ordering::SeqCst);
    for signal in WATCHED {
        // SAFETY: `sigaction` is plain old data, for which all zeroes is a valid value.
        let mut previous: libc::sigaction = unsafe { std::mem::zeroed() };
        // SAFETY: a null new action only reads the current one into the live `previous`.
        if unsafe { libc::sigaction(signal, std::ptr::null(), &mut previous) } != 0
            || previous.sa_sigaction == libc::SIG_IGN
        {
            continue;
        }
        // SAFETY: `sigaction` is plain old data, for which all zeroes is a valid value.
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction =
            caught as extern "C" fn(libc::c_int, *mut libc::siginfo_t, *mut libc::c_void) as usize;
        // SA_RESTART: the relay's blocking reads go on as before when a signal is caught.
        action.sa_flags = libc::SA_SIGINFO | libc::SA_RESTART;
        // SAFETY: `action` is a live, initialised sigaction and the old action is not asked for.
        unsafe { libc::sigaction(signal, &action, std::ptr::null_mut()) };
    }
}

/// What the pane is told: the signal, and who sent it when a pid came with it. With none, a SIGHUP
/// is the terminal hanging up, most often because the process that started this one (the pane's
/// `login`) has ended, which `parent`, the parent at the start, tells apart.
fn describe(signal: libc::c_int, sender: libc::pid_t, parent: libc::pid_t) -> String {
    let killed = crate::daemon::log::describe_status(signal);
    if sender > 0 {
        return match crate::terminal::process::executable_name(sender) {
            Some(program) => format!("{killed} from pid {sender} ({program})"),
            None => format!("{killed} from pid {sender}"),
        };
    }
    if signal == libc::SIGHUP {
        // SAFETY: `getppid` takes no arguments.
        if unsafe { libc::getppid() } != parent {
            return format!(
                "{killed}: the process that started this terminal (pid {parent}) has ended"
            );
        }
        return format!("{killed}: its terminal hung up");
    }
    killed
}

#[cfg(test)]
mod tests {
    use super::describe;

    #[test]
    fn a_signal_names_its_sender_and_the_senders_program() {
        // SAFETY: `getpid` takes no arguments.
        let me = unsafe { libc::getpid() };
        let said = describe(libc::SIGTERM, me, 1);
        assert!(
            said.starts_with(&format!("killed by signal 15 (SIGTERM) from pid {me} (")),
            "{said}"
        );
    }

    #[test]
    fn a_sender_that_is_gone_is_named_by_its_pid() {
        // The largest pid no system hands out.
        let said = describe(libc::SIGTERM, i32::MAX, 1);
        assert_eq!(
            said,
            format!("killed by signal 15 (SIGTERM) from pid {}", i32::MAX)
        );
    }

    #[test]
    fn a_hangup_with_no_sender_says_whether_the_parent_ended() {
        // SAFETY: `getppid` takes no arguments.
        let parent = unsafe { libc::getppid() };
        assert_eq!(
            describe(libc::SIGHUP, 0, parent),
            "killed by signal 1 (SIGHUP): its terminal hung up"
        );
        assert_eq!(
            describe(libc::SIGHUP, 0, parent + 1),
            format!(
                "killed by signal 1 (SIGHUP): the process that started this terminal (pid {}) \
                 has ended",
                parent + 1
            )
        );
    }
}
