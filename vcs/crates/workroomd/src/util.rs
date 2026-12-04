//! Small helpers more than one context uses and none owns.

// ci/mbx-trial: a one-file change to the workroom crate, so mbx's third trial run measures a
// realistic pull request. Not for merging.

use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::panic::Location;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, LockResult, Mutex, MutexGuard, TryLockError, TryLockResult};
use std::time::{Duration, Instant};

/// One `flock(2)` call on `file` with `operation` (`LOCK_EX`, `LOCK_SH`, `LOCK_UN`, with or
/// without `LOCK_NB`), and the OS error it failed with. It waits only as `operation` says: never
/// with `LOCK_NB`.
pub(crate) fn flock(file: &File, operation: libc::c_int) -> io::Result<()> {
    // SAFETY: the descriptor belongs to `file`, open for the call; flock takes integers.
    if unsafe { libc::flock(file.as_raw_fd(), operation) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Why [`flock_until`] didn't take the lock.
#[derive(Debug)]
pub(crate) enum FlockWait {
    /// Another holder still had it at the deadline.
    TimedOut,
    /// `flock` failed for a reason other than another holder.
    Failed(io::Error),
}

/// Takes `file`'s exclusive `flock(2)` lock, trying without blocking every `pause` until
/// `deadline`, so a stuck holder can't hold the caller forever. Tried at least once, the deadline
/// passed or not. `EINTR` counts as held, though a `LOCK_NB` call never waits to be interrupted.
pub(crate) fn flock_until(
    file: &File,
    deadline: Instant,
    pause: Duration,
) -> Result<(), FlockWait> {
    loop {
        let error = match flock(file, libc::LOCK_EX | libc::LOCK_NB) {
            Ok(()) => return Ok(()),
            Err(error) => error,
        };
        let held = matches!(
            error.raw_os_error(),
            Some(code) if code == libc::EWOULDBLOCK || code == libc::EINTR
        );
        if !held {
            return Err(FlockWait::Failed(error));
        }
        if Instant::now() >= deadline {
            return Err(FlockWait::TimedOut);
        }
        std::thread::sleep(pause);
    }
}

/// This machine's hostname (`gethostname`), or none when it can't be read.
pub(crate) fn hostname() -> Option<String> {
    let mut buffer = [0u8; 256];
    // SAFETY: the buffer is valid for its length, and gethostname writes at most that.
    let result = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) };
    if result != 0 {
        return None;
    }
    let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
    Some(String::from_utf8_lossy(&buffer[..end]).into_owned())
}

/// A counted signal. `wait_past` a count read by `seen` returns once `raise` has moved it, so a
/// raise between the read and the wait is never missed.
#[derive(Default)]
pub(crate) struct Wake {
    count: Mutex<u64>,
    raised: Condvar,
}

impl Wake {
    pub(crate) fn seen(&self) -> u64 {
        *lock_or_recover(&self.count)
    }

    pub(crate) fn raise(&self) {
        *lock_or_recover(&self.count) += 1;
        self.raised.notify_all();
    }

    pub(crate) fn wait_past(&self, seen: u64) {
        let mut count = lock_or_recover(&self.count);
        while *count == seen {
            count = recover(self.raised.wait(count));
        }
    }
}

/// Locks `mutex`, recovering it if a panic poisoned it (owner decision D5): the daemon holds live
/// shells, and a panic under a lock must not stop a session draining, or fail every later caller of
/// that lock, for as long as the daemon runs. The first poisoned lock this process meets is logged,
/// once. Poison sticks, so without that every later lock of it would log again.
///
/// The one exception is a connection's writer (`SharedWriter`), whose poisoning still means the
/// connection is gone: see the lock order on `SessionStore`.
#[track_caller]
pub(crate) fn lock_or_recover<T: ?Sized>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    recover(mutex.lock())
}

/// The guard in `result`, poisoned or not: `lock_or_recover` for an `RwLock` or a `Condvar` wait.
#[track_caller]
pub(crate) fn recover<G>(result: LockResult<G>) -> G {
    let at = Location::caller();
    recover_noting(result, &POISON_NOTED, || {
        crate::note!(
            "a lock was poisoned by a panic while it was held (first at {at}); recovering it, and any other, without saying so again"
        )
    })
}

/// A `try_lock`'s guard, poisoned or not, or `None` when the lock is held: `lock_or_recover` for a
/// try.
#[track_caller]
pub(crate) fn try_recover<G>(result: TryLockResult<G>) -> Option<G> {
    match result {
        Ok(guard) => Some(guard),
        Err(TryLockError::Poisoned(poisoned)) => Some(recover(Err(poisoned))),
        Err(TryLockError::WouldBlock) => None,
    }
}

/// Whether this process has logged a poisoned lock yet.
static POISON_NOTED: AtomicBool = AtomicBool::new(false);

/// `recover`, logging through `note` only the first time `noted` sees a poisoned lock.
fn recover_noting<G>(result: LockResult<G>, noted: &AtomicBool, note: impl FnOnce()) -> G {
    result.unwrap_or_else(|poisoned| {
        if !noted.swap(true, Ordering::Relaxed) {
            note();
        }
        poisoned.into_inner()
    })
}

/// Standard base64 with padding. Hand-rolled because it is fifteen lines and the crate has no other
/// use for a base64 dependency; `base64_decode` is its decoder, and `Data(base64Encoded:)` on the
/// Swift side. The File service's reads and the Kitty image chunks a reattach re-sends are both
/// encoded with it.
pub(crate) fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16
            | (*chunk.get(1).unwrap_or(&0) as u32) << 8
            | *chunk.get(2).unwrap_or(&0) as u32;
        out.push(ALPHABET[(n >> 18) as usize & 63] as char);
        out.push(ALPHABET[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 {
            ALPHABET[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            ALPHABET[n as usize & 63] as char
        } else {
            '='
        });
    }
    out
}

/// `base64`'s decoder, padding optional. `None` for anything outside the alphabet or an impossible
/// length; it accepts text that is not the canonical encoding (nonzero bits past the last byte),
/// so a caller that must refuse that compares the text with `base64` of what this returns, as the
/// resume protocol's fields do.
pub(crate) fn base64_decode(text: &str) -> Option<Vec<u8>> {
    fn value(byte: u8) -> Option<u32> {
        Some(match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        } as u32)
    }
    let trimmed = text.trim_end_matches('=');
    if text.len() - trimmed.len() > 2 || trimmed.len() % 4 == 1 {
        return None;
    }
    let mut out = Vec::with_capacity(trimmed.len() * 3 / 4);
    for chunk in trimmed.as_bytes().chunks(4) {
        let mut n = 0u32;
        for (i, &byte) in chunk.iter().enumerate() {
            n |= value(byte)? << (18 - 6 * i);
        }
        out.push((n >> 16) as u8);
        if chunk.len() > 2 {
            out.push((n >> 8) as u8);
        }
        if chunk.len() > 3 {
            out.push(n as u8);
        }
    }
    Some(out)
}

/// The SHA-256 of `bytes`, in lowercase hex: a script's approval (`trusted_scripts`) and a release
/// archive's checksum are both written this way.
pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    hex(ring::digest::digest(&ring::digest::SHA256, bytes).as_ref())
}

/// `count` bytes from the system's randomness, in lowercase hex (two digits a byte), or `None`
/// when that randomness fails: a caller decides whether to go on without it.
pub(crate) fn random_hex(count: usize) -> Option<String> {
    let mut bytes = vec![0u8; count];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut bytes).ok()?;
    Some(hex(&bytes))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Whole seconds since the Unix epoch, or `None` on a clock set before it: a caller decides what
/// such a clock means.
pub(crate) fn unix_seconds() -> Option<u64> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .map(|elapsed| elapsed.as_secs())
}

/// Milliseconds since the Unix epoch, 0 on a clock set before it: the wall-clock stamps program
/// status carries (`changed_at`, a hook's `reported_at`), where 0 means not known.
pub(crate) fn unix_millis() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| {
            u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX)
        })
}

/// This process's effective user id.
pub(crate) fn euid() -> u32 {
    // SAFETY: geteuid takes nothing and cannot fail.
    unsafe { libc::geteuid() }
}

/// Makes `dir` this user's alone, if it is not already: made `0700` when new, with any folder
/// missing above it, and an existing one must be a real folder (not a link to one) this user owns,
/// which is then set to `0700`. A resume launch file, a screen record or a layout is the user's
/// alone, even when something else made its folder first.
pub(crate) fn private_dir(dir: &std::path::Path) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    match std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
    {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e),
    }
    let meta = std::fs::symlink_metadata(dir)?;
    if !meta.is_dir() || meta.uid() != euid() {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    if meta.mode() & 0o7777 != 0o700 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Call before every `fork` this crate makes, so the child is not killed before it can exec.
///
/// On macOS, `fork` runs libSystem's child handlers, and libnotify's (`_notify_fork_child`) takes
/// libnotify's one-time setup gate. When another thread was inside that setup as the fork
/// happened, the child inherits the gate held by a thread it does not have, aborts with "os_once_t
/// is corrupt", and dies of SIGKILL before it can exec. The setup is lazy, and its usual first
/// caller is `localtime_r` (the time zone registers for change notices), which every `note!`'s
/// timestamp makes. So one thread's first log line, racing another's first `forkpty`, cost a
/// session its shell the moment it started (#638): measured, 16 forking processes in 1000 under
/// load lost a child, and none once libnotify was set up first.
///
/// Doing the setup here, before forking, closes that: a thread that finds another inside the gate
/// waits for it, and once set up it never runs again. Elsewhere it does nothing.
pub fn ready_to_fork() {
    #[cfg(target_vendor = "apple")]
    {
        static READY: std::sync::Once = std::sync::Once::new();
        unsafe extern "C" {
            // `<notify.h>`: `bool notify_is_valid_token(int val)`, in libSystem. Like every libnotify
            // call, it sets up libnotify's globals first.
            fn notify_is_valid_token(val: libc::c_int) -> bool;
        }
        READY.call_once(|| {
            // SAFETY: takes an integer, returns a bool, and only reads libnotify's own token table.
            let _ = unsafe { notify_is_valid_token(0) };
        });
    }
}

#[cfg(test)]
pub(crate) mod test_exec;
#[cfg(test)]
mod tests;
