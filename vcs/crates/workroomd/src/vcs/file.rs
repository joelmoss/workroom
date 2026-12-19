//! `Service::File`: directory listing, raw file reads, saves and change notification, served by the
//! host that owns the files. Requests and replies start with JSON on the same chunked envelope as
//! `Service::Vcs` (first payload byte 0 = continuation, 1 = final). A request is one envelope, or,
//! like a VCS request, a run of `rpc::REQUEST_CHUNK_MARKER` chunks reassembled up to
//! `rpc::MAX_REQUEST` (16 MiB): an 8 MiB save is 10.7 MiB of base64, and one envelope carries 1 MiB.
//!
//! **Why this is not the exec service.** `Service::Vcs`'s exec runs `git` with arbitrary argv,
//! which is arbitrary code execution by construction. File access has to be its own, narrower
//! service, because a transport that has to authenticate peers will authenticate them differently:
//! shell grade for exec, repository grade for this. So listing takes NO argv from the client — the
//! command is fixed here (git) — and reads take a repository-relative path that
//! is resolved and verified on this host.
//!
//! Methods:
//!
//! - `capabilities` — this service's version and limits. Probed on THIS service and never through the
//!   VCS `capabilities` reply, whose `reads` count is compared for equality by an older client.
//! - `list` — run the fixed git listing command and return its raw result.
//! - `list_ignored` — run the fixed git listing of ignored files, each ignored folder named once
//!   (#901), and return its raw result.
//! - `list_directory` — one level of a folder under the root, read from disk: an ignored folder's
//!   contents, as the app's tree opens it (#901).
//! - `read` — return one regular file's bytes under the requested symlink policy, with
//!   their SHA-256, the file's permission bits and whether a save could replace it. From version 6,
//!   omit the bytes if the caller already has them.
//! - `read_configs` — read up to 16 `.editorconfig` files in one request, from version 6.
//! - `write` — save a file tab's buffer over an existing file, atomically and only when the file
//!   still hashes to what the app loaded (#896, ADR 0088). Version 2 only.
//! - `resolve` — resolve a relative path that may hold `..` ON THIS HOST, through any symlink on
//!   the way, and return the repository-relative path it names (#327).
//! - `stat` — whether a path under the root is a file, a folder or nothing, following links, and
//!   a file's size (#906). Version 4 only.
//! - `create_file`, `create_directory`, `rename`, `duplicate`, `delete` — the Files tree's file
//!   operations (#902): make an empty file or a folder (and any folders missing on the way),
//!   rename without ever replacing, copy an item beside itself under Finder's `copy` names, and
//!   delete permanently. Version 5 only; see `operations.rs`.
//! - `watch` / `unwatch` — subscribe to filesystem changes; see `watch.rs`.
//! - `search` / `cancel_search` — stream matching lines from git grep; see `search.rs`.
//!
//! **Errors are this crate's own [`FileError`]**, not `wr_vcs_model::VcsError`: it is a type only this
//! daemon and its Swift client care about.

use crate::daemon::rpc::SharedWriter;
use crate::daemon::rpc::{self, Permit};
use crate::exec;
use crate::vcs::watch::Subscriptions;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::Read;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use wr_protocol::envelope::{Envelope, Service};
use wr_protocol::reply::Reply;
use wr_vcs_model::VcsError;

/// The newest wire version of this service. Separate from `PROTOCOL_VERSION`, which says whether
/// the service exists at all. Version 2 adds `write` (#896). Version 3 adds `write`'s
/// `expect_absent`, which creates a file that must not exist (#897). Version 4 adds `stat`, which
/// tells a file from a folder or nothing (#906). Version 5 adds the Files tree's file operations
/// (#902): `create_file`, `create_directory`, `rename` (with its `to`), `duplicate` and `delete`,
/// and the `Exists` error a name clash answers. Version 6 adds `read`'s `known_sha256` and
/// `read_configs`. Version 7 permits binary `read` replies and `write` requests:
/// JSON, one NUL, then raw bytes or a single raw LZ4 block. Sizes and hashes always
/// name the original bytes. Errors and unchanged replies remain JSON alone. Version 8
/// adds `delta` writes against `expected_sha256`, with the final file's size and hash.
/// Version 9 adds `search` and `cancel_search` (#904), whose results come as stream-0 events.
///
/// **Each request is answered in the version it was asked in**, from `MIN_FILE_SERVICE_VERSION` up
/// to this: the reply envelope's `version`, and `capabilities`' own `version`, are the request's.
/// Every app shipped before version 2 requires exactly 1 in both places (`DaemonWire.swift`,
/// `DaemonClient`'s capabilities probe), and an older app can meet a newer daemon: a stable app
/// beside a Nightly one on the same host, or a second Mac. A plain bump would take that app's file
/// service away. A newer app can probe `capabilities` and fall back when an older daemon answers
/// `Unsupported`.
pub const FILE_SERVICE_VERSION: u32 = 9;

/// The oldest wire version this daemon still answers, and the version a request that can't be
/// parsed is answered at (it has no version of its own to echo).
pub const MIN_FILE_SERVICE_VERSION: u32 = 1;

/// The largest read the service performs. A request for more is REJECTED, not clamped: a clamped
/// read would hand the caller a silently short file, and the viewer's "too large" state is a
/// decision the caller has to make itself. 8 MiB is `FileContentLoader.maxBytes`; its base64 form
/// (10.7 MiB) stays under the 16 MiB reply ceiling, which is what lets `send`'s oversize branch be
/// unreachable for this service.
pub const MAX_READ_BYTES: u64 = 8 * 1024 * 1024;

/// A whole `read_configs` holds at most 1 MiB before base64, even when every file is at the limit.
pub(crate) const MAX_CONFIG_PATHS: usize = 16;
pub(crate) const MAX_CONFIG_BYTES: u64 = 64 * 1024;

/// Reads in flight at once. Each buffers up to `MAX_READ_BYTES` and then its base64, so this bounds
/// the daemon's worst-case read memory at roughly 4 × (8 + 10.7) MiB rather than 32 ×. A `resolve`
/// takes a slot too, though it buffers nothing; like a read it holds the slot until its reply is
/// written, and a hung walk can't stretch that past `FILESYSTEM_TIMEOUT`.
const MAX_CONCURRENT_READS: usize = 4;

/// Duplicates and deletes in flight at once, in a pool of their own. Their recursive work over a big
/// folder is not bounded by `FILESYSTEM_TIMEOUT` (see `file::operations`), so in the read slots two
/// long ones would hold half of them, and four every one, for as long as the folders take.
const MAX_CONCURRENT_TREE_OPERATIONS: usize = 2;

/// How long path resolution and file opening wait before answering that they timed out (#334/#343).
/// The same 10s as a listing, and well under `DaemonClient.fileRequest`'s 45s, so the app
/// hears this answer rather than its own timeout.
const FILESYSTEM_TIMEOUT: Duration = Duration::from_secs(10);

/// How a `resolve` answer that hit `FILESYSTEM_TIMEOUT` begins. The app matches it
/// (`DaemonFileProvider.resolveTimedOut`) and ends that click: its other candidates resolve the same
/// prefix, or open through the same link (#343), and would hang the same way.
const RESOLVE_TIMED_OUT: &str = "resolving timed out";
/// A read whose file cannot be opened and checked before the deadline returns this error.
const READ_OPEN_TIMED_OUT: &str = "opening file timed out";
/// A resolve refused at `MAX_ABANDONED_FILESYSTEM_OPERATIONS`. The app matches this text exactly
/// (`DaemonFileProvider.resolveWalksBusy`), so it keeps its #334 wording although stalled opens now
/// count towards the cap as well: a new daemon must still end an older app's click.
const RESOLVE_WALKS_BUSY: &str = "too many earlier resolves are still walking";
/// A save whose folder cannot be opened and checked before the deadline returns this error.
const WRITE_OPEN_TIMED_OUT: &str = "opening file for writing timed out";
/// A read refused at the same cap (`DaemonFileProvider.filesystemOperationsBusy`).
const FILESYSTEM_OPERATIONS_BUSY: &str = "too many earlier filesystem operations are still pending";

/// Filesystem operations still running after their request gave up on them. A walk or file open
/// through a link onto a hung mount can block in the kernel for as long as the mount does, and Rust
/// can't stop a thread, so each one left behind is a parked thread. Once this many are counted,
/// `resolve` and `read` answer `Busy` without starting another. The check isn't an atomic admit:
/// operations already waiting when the count reaches it can still be left behind, so up to
/// `MAX_ABANDONED_FILESYSTEM_OPERATIONS - 1 + MAX_CONCURRENT_READS + MAX_CONCURRENT_TREE_OPERATIONS`
/// (9) can be parked, a duplicate's or delete's lookups counting as a read's do. While they
/// are parked, a filesystem request that would have been quick is refused too.
const MAX_ABANDONED_FILESYSTEM_OPERATIONS: usize = 4;

static ABANDONED_FILESYSTEM_OPERATIONS: AtomicUsize = AtomicUsize::new(0);

/// Matches `StatusCommandRunner`'s 10s listing timeout, so a slow tree fails the same way on both
/// paths.
const LIST_TIMEOUT: Duration = Duration::from_secs(10);

/// What a File request can fail with. Externally tagged with a string payload for every variant
/// (`{"Refused": "…"}`), so the Swift decoder has one shape to handle.
#[derive(Debug, Serialize, PartialEq)]
pub enum FileError {
    /// A request this service does not understand: bad JSON, wrong version, unknown method, a
    /// missing or invalid parameter.
    Unsupported(String),
    /// A search's regular expression or file pattern is invalid.
    InvalidPattern(String),
    Io(String),
    NotFound(String),
    /// Containment refused it: a path escaping the repository root, a symlink under the `refuse`
    /// policy, or something that is not a regular file (a FIFO, a device, a directory).
    Refused(String),
    /// The file is larger than the caller's `max_bytes`.
    TooLarge(String),
    /// The listing did not fit the 4 MiB capture cap. Never returned as a cut-off list: a truncation
    /// can land mid-filename, and a tree missing files without saying so is worse than no tree.
    ListingTruncated(String),
    /// The 32-slot request budget is spent.
    LockContention(String),
    /// A per-service cap was hit (concurrent reads, subscriptions).
    Busy(String),
    /// Version 7: no read/write slot, so no write worker has started.
    WriteSlotBusy(String),
    /// A save found the file changed since the app loaded it: it no longer hashes to the request's
    /// `expected_sha256`. The payload is exactly the lowercase hex SHA-256 of the bytes on disk now
    /// and nothing else, so the app can send it back as `expected_sha256` to overwrite them.
    Conflict(String),
    /// The name a `create_file`, `create_directory`, `rename` or `duplicate` would make is taken
    /// (version 5). The payload is exactly the repository-relative path that is taken, as the
    /// request wrote it.
    Exists(String),
}

impl From<VcsError> for FileError {
    fn from(error: VcsError) -> Self {
        FileError::Io(format!("{error:?}"))
    }
}

impl From<std::io::Error> for FileError {
    fn from(error: std::io::Error) -> Self {
        match error.kind() {
            std::io::ErrorKind::NotFound => FileError::NotFound(error.to_string()),
            _ => FileError::Io(error.to_string()),
        }
    }
}

/// Required on a listing, as before #266, but only `git` deserializes: kept as a wire gate, so an
/// older app's `jj` listing is refused rather than run, and nothing varies on it.
#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Backend {
    Git,
}

/// How a read treats symbolic links. Both verify the descriptor that was actually opened, so a
/// path swapped for a link between a check and the open cannot escape.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Symlinks {
    /// The file viewer: follow links, but only to a target inside the root.
    FollowWithinRoot,
    /// A file tab (#896): follow links wherever they lead. A target outside the root is read, and
    /// answered as unwritable (`"outside"`): `write` refuses it.
    Follow,
    /// Diff highlighting: a link's diff is its target's PATH TEXT, not its contents, so a leaf link
    /// is refused outright (and an intermediate directory link must still stay inside the root).
    Refuse,
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum Payload {
    Raw,
    Lz4,
    Delta,
}

impl Payload {
    /// The client asks for LZ4 only over a remote link. Small or poorly compressible
    /// files use raw bytes even then, as in DaemonFileProvider.
    fn encode(self, bytes: Vec<u8>) -> (Self, Vec<u8>) {
        if matches!(self, Self::Lz4) && bytes.len() >= 64 * 1024 {
            let compressed = lz4_flex::block::compress(&bytes);
            if compressed.len() <= bytes.len() * 9 / 10 {
                return (Self::Lz4, compressed);
            }
        }
        (Self::Raw, bytes)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    version: u32,
    method: String,
    #[serde(default)]
    backend: Option<Backend>,
    #[serde(default)]
    root: Option<String>,
    /// Accepted and ignored: the app still sends a repository's shared root, which only the
    /// removed jj listing read.
    ///
    /// ponytail: kept only so `deny_unknown_fields` does not reject the app's request. Prune once
    /// a protocol gate or a stable hand-off covers app/daemon skew (see TODOS.md).
    #[serde(default, rename = "shared_root")]
    _shared_root: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    symlinks: Option<Symlinks>,
    #[serde(default)]
    max_bytes: Option<u64>,
    /// The bytes the caller already has, for a conditional `read` from version 6.
    #[serde(default, deserialize_with = "known_hash")]
    known_sha256: Option<String>,
    /// `read_configs` only, from version 6.
    #[serde(default, deserialize_with = "config_paths")]
    paths: Option<Vec<String>>,
    #[serde(default)]
    subscription: Option<u64>,
    #[serde(default)]
    query: Option<String>,
    #[serde(default)]
    case_sensitive: Option<bool>,
    #[serde(default)]
    whole_word: Option<bool>,
    #[serde(default)]
    regex: Option<bool>,
    #[serde(default)]
    include_ignored: Option<bool>,
    #[serde(default)]
    globs: Option<Vec<String>>,
    /// A save's new bytes, standard base64 with padding.
    #[serde(default)]
    content: Option<String>,
    /// v7: acceptable read encoding, or the actual encoding of the attached write body.
    payload: Option<Payload>,
    payload_size: Option<u64>,
    payload_sha256: Option<String>,
    #[serde(skip)]
    body: Option<Vec<u8>>,
    /// A save's guard: the lowercase hex SHA-256 of the bytes the app loaded.
    #[serde(default)]
    expected_sha256: Option<String>,
    /// A save's other guard, from version 3: there must be no file at `path`, which is created
    /// in its folder (a file deleted under its file tab, #897). Excludes `expected_sha256`.
    #[serde(default)]
    expect_absent: Option<bool>,
    /// With `expect_absent`: the permission bits the file had when the app read it, which the
    /// created file gets back (its setuid, setgid and sticky bits never), so a private file stays
    /// private. Without it the file is made `0o644`.
    #[serde(default)]
    mode: Option<u32>,
    /// A `rename`'s destination, from version 5: a repository-relative path, judged as `path` is.
    #[serde(default)]
    to: Option<String>,
}

/// Optional, but when present it must be a string, never `null`.
fn known_hash<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    String::deserialize(deserializer).map(Some)
}

/// Stop at the limit during decoding: a 16 MiB request of tiny strings could otherwise allocate
/// millions of `String`s on the connection thread before the request even takes a slot.
fn config_paths<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Vec<String>>, D::Error> {
    struct Paths;
    impl<'de> serde::de::Visitor<'de> for Paths {
        type Value = Vec<String>;

        fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            write!(formatter, "1 to {MAX_CONFIG_PATHS} config paths")
        }

        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            let mut paths = Vec::new();
            while let Some(path) = seq.next_element::<String>()? {
                if paths.len() == MAX_CONFIG_PATHS {
                    return Err(serde::de::Error::invalid_length(paths.len() + 1, &self));
                }
                paths.push(path);
            }
            if paths.is_empty() {
                return Err(serde::de::Error::invalid_length(0, &self));
            }
            Ok(paths)
        }
    }
    deserializer.deserialize_seq(Paths).map(Some)
}

/// What a save requires of the file it replaces.
enum Guard<'a> {
    /// That it hashes to this, the bytes the app loaded.
    Hash(&'a str),
    /// That there is none.
    Absent,
}

fn unsupported(detail: &str) -> FileError {
    FileError::Unsupported(detail.into())
}

fn root_of(request: &Request) -> Result<PathBuf, FileError> {
    let root = request
        .root
        .as_deref()
        .ok_or_else(|| unsupported("missing root"))?;
    exec::absolute(root).map_err(|_| unsupported("invalid absolute root"))
}

/// The reply envelope, at `version`: the request's own, or `MIN_FILE_SERVICE_VERSION` for one that
/// couldn't be parsed (see `FILE_SERVICE_VERSION`).
fn reply(version: u32, result: Result<Value, FileError>) -> Value {
    json!(Reply::new(version, result))
}

/// A File reply over the 16 MiB ceiling becomes `FileError::TooLarge`. The service bounds its own
/// replies below it by construction (an 8 MiB read is 10.7 MiB of base64), so it is never sent; it
/// exists so that if one ever were, the client gets an error it can decode.
fn too_large(version: u32) -> impl FnOnce() -> Value {
    move || {
        json!(Reply::error(
            version,
            FileError::TooLarge("File reply exceeds 16 MiB".into())
        ))
    }
}

/// A request that broke the chunk framing, as a `FileError`: the reassembler speaks `VcsError`,
/// whose `From` conversion would bury the reason in an `Io` string.
fn reassembly_error(error: VcsError) -> FileError {
    match error {
        VcsError::LockContention => {
            FileError::LockContention("too many chunked requests in flight".into())
        }
        VcsError::PartialData(message) if message == "truncated request chunk" => {
            FileError::Unsupported(message)
        }
        VcsError::PartialData(message) => FileError::TooLarge(message.replace("VCS", "File")),
        other => other.into(),
    }
}

/// Handle one envelope. Requests that do real work run on their own thread holding a `Permit`, like
/// `vcs::service::dispatch`; `watch`/`unwatch` are answered inline because they only register with the
/// connection's `Subscriptions` (and deliberately take no permit — see `watch.rs`). A `search` is
/// refused inline when malformed, and otherwise answered by its own thread once it has looked its
/// root up (see `search::start`); `cancel_search` is answered inline.
///
/// `partial` is the connection's own buffer of chunked File requests, kept apart from the VCS and
/// Layout services' (see `PartialRequests`).
pub fn dispatch(
    partial: &mut rpc::PartialRequests,
    envelope: &Envelope,
    writer: &SharedWriter,
    subscriptions: &Subscriptions,
    searches: &search::Searches,
) {
    // Stream 0 belongs to the daemon: it is where events go, never where a request arrives.
    if envelope.stream == 0 {
        return;
    }
    let stream = envelope.stream;
    let send = |version: u32, value: Value| {
        rpc::send_with(writer, Service::File, stream, value, too_large(version));
    };
    let bytes = match rpc::reassemble(partial, envelope) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return,
        Err(error) => {
            send(
                MIN_FILE_SERVICE_VERSION,
                reply(MIN_FILE_SERVICE_VERSION, Err(reassembly_error(error))),
            );
            return;
        }
    };
    // Even a binary write starts with a JSON object.
    if bytes.first() != Some(&b'{') {
        send(
            MIN_FILE_SERVICE_VERSION,
            reply(
                MIN_FILE_SERVICE_VERSION,
                Err(unsupported("file requests are a JSON object")),
            ),
        );
        return;
    }
    let request = match parse(&bytes) {
        Ok(request) => request,
        Err(error) => {
            send(
                MIN_FILE_SERVICE_VERSION,
                reply(MIN_FILE_SERVICE_VERSION, Err(error)),
            );
            return;
        }
    };
    // Drop the reassembly buffer before starting a worker.
    drop(bytes);
    let version = request.version;
    match request.method.as_str() {
        "search" => {
            let answer = {
                let writer = std::sync::Arc::clone(writer);
                move |result| {
                    rpc::send_with(
                        &writer,
                        Service::File,
                        stream,
                        reply(version, result),
                        too_large(version),
                    );
                }
            };
            if let Err(error) = search::start(&request, searches, answer) {
                send(version, reply(version, Err(error)));
            }
        }
        "cancel_search" => send(version, reply(version, search::cancel(&request, searches))),
        "watch" => send(version, reply(version, subscribe(&request, subscriptions))),
        "unwatch" => send(
            version,
            reply(version, unsubscribe(&request, subscriptions)),
        ),
        _ => {
            let Some(permit) = Permit::acquire() else {
                send(
                    version,
                    reply(
                        version,
                        Err(FileError::LockContention(
                            "too many requests in flight".into(),
                        )),
                    ),
                );
                return;
            };
            // A read holds its slot until its reply has been WRITTEN, not merely built: the base64
            // value and its serialized copy are the memory the cap exists to bound, and they live
            // until `send` returns (which can block behind a slow reader for a long while). A
            // resolve or file open holds one just as long; a filesystem operation hung on a mount
            // can't stretch that past `FILESYSTEM_TIMEOUT` (see `resolve` and `read_file_with`). It
            // buffers nothing, so the memory rationale is a read's alone. A save takes one as a read
            // does: it holds up to `MAX_READ_BYTES` and the base64 they came in. A short file
            // operation (version 5: create, rename) takes one too: its lookups run under the
            // deadline as a save's do. A duplicate or delete of a big folder works on its request
            // thread for as long as the folder takes, so those two take a slot of their own pool
            // (`MAX_CONCURRENT_TREE_OPERATIONS`) instead: a long one never holds up a read, a save
            // or a rename (`slot_pool`).
            let slot = match slot_pool(request.method.as_str()) {
                Some((counter, max, busy)) => match ReadSlot::acquire_in(counter, max, busy) {
                    Ok(slot) => Some(slot),
                    Err(error) => {
                        // Distinguish this refusal from a busy filesystem on the worker.
                        let error = match error {
                            FileError::Busy(message)
                                if version >= 7 && request.method == "write" =>
                            {
                                FileError::WriteSlotBusy(message)
                            }
                            other => other,
                        };
                        send(version, reply(version, Err(error)));
                        return;
                    }
                },
                None => None,
            };
            let writer = std::sync::Arc::clone(writer);
            std::thread::spawn(move || {
                let _permit = permit;
                let _slot = slot;
                let (result, body) = handle(&request);
                rpc::send_with_body(
                    &writer,
                    Service::File,
                    stream,
                    reply(version, result),
                    body,
                    too_large(version),
                );
            });
        }
    }
}

fn subscribe(request: &Request, subscriptions: &Subscriptions) -> Result<Value, FileError> {
    let id = request
        .subscription
        .ok_or_else(|| unsupported("missing subscription"))?;
    let root = root_of(request)?;
    subscriptions.subscribe(id, &root)?;
    Ok(json!({"subscription": id}))
}

fn unsubscribe(request: &Request, subscriptions: &Subscriptions) -> Result<Value, FileError> {
    let id = request
        .subscription
        .ok_or_else(|| unsupported("missing subscription"))?;
    subscriptions.unsubscribe(id);
    Ok(json!({"subscription": id}))
}

/// Parse one request and check its version. The single place either happens, so `dispatch` and the
/// tests' `execute` cannot disagree about what a malformed or foreign-version request is.
fn parse(bytes: &[u8]) -> Result<Request, FileError> {
    let (header, body) = match memchr::memchr(0, bytes) {
        Some(n) => (&bytes[..n], Some(&bytes[n + 1..])),
        None => (bytes, None),
    };
    let mut request = serde_json::from_slice::<Request>(header)
        .map_err(|error| FileError::Unsupported(error.to_string()))?;
    if !(MIN_FILE_SERVICE_VERSION..=FILE_SERVICE_VERSION).contains(&request.version) {
        return Err(unsupported("unsupported file service version"));
    }
    if request.method != "search"
        && (request.query.is_some()
            || request.case_sensitive.is_some()
            || request.whole_word.is_some()
            || request.regex.is_some()
            || request.include_ignored.is_some()
            || request.globs.is_some())
    {
        return Err(unsupported("search options are only valid for search"));
    }
    if request.payload.is_some()
        || body.is_some()
        || request.payload_size.is_some()
        || request.payload_sha256.is_some()
    {
        if request.version < 7 || request.payload.is_none() || request.content.is_some() {
            return Err(unsupported("invalid binary file request"));
        }
        if matches!(request.payload, Some(Payload::Delta))
            && (request.version < 8 || request.method != "write")
        {
            return Err(unsupported("delta requires a version 8 write"));
        }
        match (
            request.method.as_str(),
            body,
            request.payload_size,
            request.payload_sha256.as_deref(),
        ) {
            ("read", None, None, None) => {}
            ("write", Some(data), Some(size), Some(hash)) if is_sha256_hex(hash) => {
                if matches!(request.payload, Some(Payload::Delta)) && data.len() > delta::MAX_BODY {
                    return Err(FileError::TooLarge("delta exceeds 64 KiB".into()));
                }
                if size > MAX_READ_BYTES || data.len() as u64 > MAX_READ_BYTES {
                    return Err(FileError::TooLarge("binary file exceeds size limit".into()));
                }
                request.body = Some(data.to_vec());
            }
            _ => return Err(unsupported("invalid binary file metadata")),
        }
    }
    if request.known_sha256.is_some() && request.method != "read" {
        return Err(unsupported("known_sha256 is only valid for read"));
    }
    if request.paths.is_some() && request.method != "read_configs" {
        return Err(unsupported("paths is only valid for read_configs"));
    }
    Ok(request)
}

fn handle(request: &Request) -> (Result<Value, FileError>, Option<Vec<u8>>) {
    handle_with(request, &ABANDONED_FILESYSTEM_OPERATIONS)
}

/// `handle`, with the count of filesystem workers left behind passed in, so a test can hold a count
/// at its cap without refusing other tests' reads and resolves.
fn handle_with(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> (Result<Value, FileError>, Option<Vec<u8>>) {
    let mut body = None;
    let result = match request.method.as_str() {
        // The version asked in, not `FILE_SERVICE_VERSION`: an app before #896 requires exactly 1.
        "capabilities" => Ok(json!({
            "version": request.version,
            "max_read_bytes": MAX_READ_BYTES,
            "max_subscriptions": crate::vcs::watch::MAX_SUBSCRIPTIONS,
        })),
        "list" => list(request),
        "list_ignored" => list_ignored(request),
        "list_directory" => list_directory(request, abandoned),
        "read" => read(request, abandoned, &mut body),
        "read_configs" => read_configs(request, abandoned),
        "resolve" => resolve(request, abandoned),
        "write" => write(request, abandoned),
        "stat" => stat(request, abandoned),
        "create_file" => operations::create_file(request, abandoned),
        "create_directory" => operations::create_directory(request, abandoned),
        "rename" => operations::rename(request, abandoned),
        "duplicate" => operations::duplicate(request, abandoned),
        "delete" => operations::delete(request, abandoned),
        _ => Err(unsupported("unsupported file method")),
    };
    (result, body)
}

// MARK: Listing

/// The git listing command, FIXED here. `FileListing.command` (Swift) builds the same
/// one for the native path; `DaemonFileIntegrationTests` lists one repository through both and
/// compares, so the two cannot drift apart unnoticed.
///
/// - git: tracked plus untracked-but-not-ignored, NUL-separated so a name with a newline survives.
fn listing_command() -> (&'static str, Vec<String>) {
    git_ls_files(&["--cached", "--others", "--exclude-standard", "-z"])
}

/// The ignored listing, FIXED here like `listing_command`; `FileListing.ignoredCommand` (Swift) is
/// the native path's copy (#901).
///
/// `--directory` names an ignored folder once, with a trailing `/`, and never walks into it, so a
/// big `node_modules` or `target` costs one entry: what keeps this listing within the capture cap.
/// Its contents are read one level at a time by `list_directory`, when the app's tree opens it.
/// Not `--no-empty-directory`, which also drops real ignored files inside an untracked folder
/// (measured with git 2.54).
fn ignored_listing_command() -> (&'static str, Vec<String>) {
    git_ls_files(&[
        "--others",
        "--ignored",
        "--exclude-standard",
        "--directory",
        "-z",
    ])
}

fn git_ls_files(options: &[&str]) -> (&'static str, Vec<String>) {
    // `--others` refreshes the fsmonitor state, which runs a repository-configured
    // `core.fsmonitor` command (measured). `.git/config` is not trusted.
    let args = ["-c", "core.fsmonitor=", "ls-files"]
        .iter()
        .chain(options)
        .map(|arg| String::from(*arg))
        .collect();
    ("git", args)
}

/// The child's environment: the host's cached login profile on a remote daemon, or the app-supplied
/// inherited environment locally, with the same pins and scrubs as other git reads.
/// The pins and scrubs keep the read's repository and output stable:
/// `LC_ALL=C` so a translated git cannot change a message a caller matches on, and no `GIT_DIR` family
/// so an inherited override cannot list a different repository than the one asked about.
fn listing_environment() -> Vec<(String, String)> {
    crate::host::environment::host_read_environment()
        .into_iter()
        .collect()
}

fn list(request: &Request) -> Result<Value, FileError> {
    // Required as before; only `git` deserializes (see `Backend`), so the listing never varies on it.
    request
        .backend
        .ok_or_else(|| unsupported("missing backend"))?;
    let root = root_of(request)?;
    let mut reply = run_listing(&root, listing_command())?;
    if reply["exit_code"] == 0
        && let Some(listed) = reply["stdout"]
            .as_str()
            .and_then(|stdout| without_deleted(&root, stdout))
    {
        reply["stdout"] = Value::String(listed);
    }
    Ok(reply)
}

/// The tracked files deleted from the working tree, FIXED here like `listing_command`;
/// `FileListing.deletedCommand` (Swift) is the native path's copy (#902).
fn deleted_listing_command() -> (&'static str, Vec<String>) {
    git_ls_files(&["--deleted", "-z"])
}

/// `listed` without the tracked files deleted from the working tree, which `--cached` still names
/// until the deletion is committed: a file deleted from Files, or a shell, goes from the tree at
/// once (#902). `None` keeps the listing as it is, when the deleted ones can't be read.
fn without_deleted(root: &Path, listed: &str) -> Option<String> {
    let (executable, args) = deleted_listing_command();
    let environment = listing_environment();
    let env: Vec<(&str, &str)> = environment
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let captured = exec::run_exec(root, executable, &args, LIST_TIMEOUT, None, &env).ok()?;
    if captured.exit_code != 0 || captured.timed_out || captured.stdout_truncated {
        return None;
    }
    if captured.stdout.is_empty() {
        return Some(listed.to_owned());
    }
    let deleted: std::collections::HashSet<&[u8]> = captured
        .stdout
        .split(|&byte| byte == 0)
        .filter(|path| !path.is_empty())
        .collect();
    let mut kept = String::with_capacity(listed.len());
    for path in listed.split('\0').filter(|path| !path.is_empty()) {
        if !deleted.contains(path.as_bytes()) {
            kept.push_str(path);
            kept.push('\0');
        }
    }
    Some(kept)
}

/// The repository's ignored files and folders (#901), in the same reply shape as `list`. A folder
/// is one entry ending in `/`. Takes no `backend`: no app that predates it sends it.
fn list_ignored(request: &Request) -> Result<Value, FileError> {
    run_listing(&root_of(request)?, ignored_listing_command())
}

fn run_listing(
    root: &Path,
    (executable, args): (&'static str, Vec<String>),
) -> Result<Value, FileError> {
    let environment = listing_environment();
    let env: Vec<(&str, &str)> = environment
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let captured = exec::run_exec(root, executable, &args, LIST_TIMEOUT, None, &env)?;
    if captured.stdout_truncated {
        return Err(FileError::ListingTruncated(
            "listing exceeds the 4 MiB capture cap".into(),
        ));
    }
    let stdout = String::from_utf8_lossy(&captured.stdout);
    let stderr = String::from_utf8_lossy(&captured.stderr);
    // JSON escaping can multiply a control-heavy listing (NUL separators are six bytes each), so the
    // raw cap above does not bound the reply. Refuse rather than let `send` replace the whole reply
    // with an error the caller cannot tell from a real failure.
    if rpc::escaped_len(&stdout) + rpc::escaped_len(&stderr)
        > rpc::MAX_RESPONSE - rpc::EXEC_REPLY_RESERVE
    {
        return Err(FileError::ListingTruncated(
            "listing exceeds the reply ceiling once escaped".into(),
        ));
    }
    Ok(json!({
        "stdout": stdout,
        "stderr": stderr,
        "exit_code": captured.exit_code,
        "timed_out": captured.timed_out,
        "signaled": captured.signaled,
    }))
}

// MARK: Listing one folder

/// The most entries `list_directory` answers with. A folder holding more is refused as
/// `ListingTruncated`, never cut short. 20,000 names stay far below the reply ceiling, and above
/// any folder a person scrolls through (the app's tree renders 4,000 rows).
pub const MAX_DIRECTORY_ENTRIES: usize = 20_000;

/// A folder listing that could not open and read its folder before the deadline returns this error.
const LIST_DIRECTORY_TIMED_OUT: &str = "listing a folder timed out";

/// One entry of a folder, as `list_directory` answers it.
#[derive(Debug, PartialEq)]
pub(crate) struct DirectoryEntry {
    pub(crate) name: String,
    /// Opens as a folder: a folder, or a link to a folder inside the root (pnpm's `node_modules`
    /// is made of them).
    pub(crate) directory: bool,
    /// Set when the entry is a symbolic link: where it leads.
    pub(crate) link: Option<DirectoryLink>,
}

/// Where a link in a folder leads (#901).
#[derive(Debug, PartialEq)]
pub(crate) enum DirectoryLink {
    /// To something inside the root, other than the root itself: followed. Its target is the
    /// root-relative real path, so the app can watch it.
    Inside(String),
    /// Out of the root, or to the root itself: never followed. Its target is the link's own text.
    Outside(String),
    /// To nothing, or round a loop of links. Its target is the link's own text.
    Broken(String),
}

impl DirectoryLink {
    fn json(&self) -> Value {
        let (kind, target) = match self {
            DirectoryLink::Inside(target) => ("inside", target),
            DirectoryLink::Outside(target) => ("outside", target),
            DirectoryLink::Broken(target) => ("broken", target),
        };
        json!({"kind": kind, "target": target})
    }
}

/// One level of a folder under the root, read from disk (#901): the contents of an ignored folder,
/// which git's `--directory` listing names once and never walks. Everything under an ignored folder
/// is ignored too (git cannot re-include a file inside one), so a plain read answers it exactly.
///
/// Containment is the file viewer's `read`: the path takes `exec::relative`'s rule, links on the
/// way and at the leaf are followed, and the DESCRIPTOR's real path must lie under the root's and
/// not be the root itself. So a link that stays inside the root opens (pnpm's packages), and one
/// that leaves it is refused, whatever the path says. Each link entry says where it leads. Like a read's open, it runs under `FILESYSTEM_TIMEOUT` and counts towards the
/// cap on workers left behind. It takes no `ReadSlot`: it buffers at most
/// `MAX_DIRECTORY_ENTRIES` names, and a tree restoring several open folders asks for each at once.
fn list_directory(request: &Request, abandoned: &'static AtomicUsize) -> Result<Value, FileError> {
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    let relative = exec::relative(relative.trim_end_matches('/'))
        .map_err(|_| unsupported("invalid relative folder path"))?
        .to_owned();
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    let entries = with_deadline(
        FILESYSTEM_TIMEOUT,
        LIST_DIRECTORY_TIMED_OUT,
        abandoned,
        move || read_directory(&root, &relative, MAX_DIRECTORY_ENTRIES),
    )?;
    let entries: Vec<Value> = entries
        .into_iter()
        .map(|entry| {
            let mut value = json!({"name": entry.name, "directory": entry.directory});
            if let Some(link) = &entry.link {
                value["link"] = link.json();
            }
            value
        })
        .collect();
    Ok(json!({ "entries": entries }))
}

/// `relative`'s entries under `root`, sorted by name, without `.` and `..`. More than `limit` is
/// `ListingTruncated`.
pub(crate) fn read_directory(
    root: &Path,
    relative: &str,
    limit: usize,
) -> Result<Vec<DirectoryEntry>, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let path = root.join(relative);
    let directory = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(&path)
        .map_err(|error| match error.raw_os_error() {
            Some(libc::ENOTDIR) => FileError::Refused("not a folder".into()),
            // A loop of links.
            Some(libc::ELOOP) => FileError::Refused("symbolic link".into()),
            _ => error.into(),
        })?;
    let real_path = descriptor_path(directory.as_raw_fd())?;
    let inside = real_path
        .strip_prefix(&real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?;
    if inside.as_os_str().is_empty() {
        return Err(FileError::Refused("the repository root itself".into()));
    }
    let mut entries = read_entries(directory, limit)?;
    for entry in &mut entries {
        if entry.link.is_some() {
            let (link, directory) = where_link_leads(&real_path.join(&entry.name), &real_root);
            entry.link = Some(link);
            entry.directory = directory;
        }
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(entries)
}

/// Read every entry of an open folder. `fdopendir` rather than `read_dir(path)`, so what is read is
/// the folder whose descriptor was checked, not whatever the path names by now.
fn read_entries(directory: std::fs::File, limit: usize) -> Result<Vec<DirectoryEntry>, FileError> {
    use std::os::fd::IntoRawFd;
    let fd = directory.into_raw_fd();
    // SAFETY: `fd` is an open folder descriptor this function now owns; `fdopendir` takes it over
    // and `closedir` below closes it. On failure it is still ours to close.
    let stream = unsafe { libc::fdopendir(fd) };
    if stream.is_null() {
        let error = std::io::Error::last_os_error();
        // SAFETY: `fdopendir` failed, so `fd` was not taken over.
        unsafe { libc::close(fd) };
        return Err(error.into());
    }
    struct Stream(*mut libc::DIR);
    impl Drop for Stream {
        fn drop(&mut self) {
            // SAFETY: the stream came from a successful `fdopendir` and is closed once.
            unsafe { libc::closedir(self.0) };
        }
    }
    let stream = Stream(stream);
    let mut entries = Vec::new();
    loop {
        // SAFETY: `readdir` on a live stream; the entry it returns is read before the next call.
        let entry = unsafe { libc::readdir(stream.0) };
        if entry.is_null() {
            break;
        }
        // SAFETY: `d_name` is a NUL-terminated name inside the entry `readdir` just returned.
        let (name, kind) = unsafe {
            (
                std::ffi::CStr::from_ptr((*entry).d_name.as_ptr()),
                (*entry).d_type,
            )
        };
        let bytes = name.to_bytes();
        if bytes == b"." || bytes == b".." {
            continue;
        }
        let kind = match kind {
            libc::DT_UNKNOWN => entry_type(stream.0, name),
            kind => kind,
        };
        if entries.len() == limit {
            return Err(FileError::ListingTruncated(format!(
                "the folder holds more than {limit} entries"
            )));
        }
        entries.push(DirectoryEntry {
            name: String::from_utf8_lossy(bytes).into_owned(),
            directory: kind == libc::DT_DIR,
            // Marked here; where it leads is looked at once the folder is read.
            link: (kind == libc::DT_LNK).then(|| DirectoryLink::Broken(String::new())),
        });
    }
    Ok(entries)
}

/// `name`'s type in the open folder `stream` as a `DT_` value, not following a link: for a
/// filesystem whose `readdir` reports no type.
fn entry_type(stream: *mut libc::DIR, name: &std::ffi::CStr) -> u8 {
    // SAFETY: `stream` is live, `name` NUL-terminated, and `stat` is written before it is read.
    let mode = unsafe {
        let mut stat: libc::stat = std::mem::zeroed();
        if libc::fstatat(
            libc::dirfd(stream),
            name.as_ptr(),
            &mut stat,
            libc::AT_SYMLINK_NOFOLLOW,
        ) != 0
        {
            return libc::DT_UNKNOWN;
        }
        stat.st_mode & libc::S_IFMT
    };
    match mode {
        libc::S_IFDIR => libc::DT_DIR,
        libc::S_IFLNK => libc::DT_LNK,
        _ => libc::DT_REG,
    }
}

/// Where the link at `path` leads, and whether it opens as a folder: only a folder inside
/// `real_root` does. The tree reads one level at a time, so a link back up the tree makes a deeper
/// path on each open, never a loop.
fn where_link_leads(path: &Path, real_root: &Path) -> (DirectoryLink, bool) {
    let text = std::fs::read_link(path)
        .map(|target| target.to_string_lossy().into_owned())
        .unwrap_or_default();
    let Ok(resolved) = std::fs::canonicalize(path) else {
        return (DirectoryLink::Broken(text), false);
    };
    match resolved.strip_prefix(real_root) {
        Ok(inside) if !inside.as_os_str().is_empty() => (
            DirectoryLink::Inside(inside.to_string_lossy().into_owned()),
            resolved.is_dir(),
        ),
        _ => (DirectoryLink::Outside(text), false),
    }
}

// MARK: Reading

static READS: AtomicUsize = AtomicUsize::new(0);

static TREE_OPERATIONS: AtomicUsize = AtomicUsize::new(0);

/// What a request refused by the read slots' cap is told.
const READS_BUSY: &str = "too many reads in flight";
/// What a duplicate or delete refused by `MAX_CONCURRENT_TREE_OPERATIONS` is told.
const TREE_OPERATIONS_BUSY: &str = "too many duplicates and deletes in flight";

/// The slots a request's method takes, if any: its counter, its cap and what a refused request is
/// told. See `dispatch` for why each takes what it does.
fn slot_pool(method: &str) -> Option<(&'static AtomicUsize, usize, &'static str)> {
    match method {
        "read" | "read_configs" | "resolve" | "write" | "stat" | "create_file"
        | "create_directory" | "rename" => Some((&READS, MAX_CONCURRENT_READS, READS_BUSY)),
        "duplicate" | "delete" => Some((
            &TREE_OPERATIONS,
            MAX_CONCURRENT_TREE_OPERATIONS,
            TREE_OPERATIONS_BUSY,
        )),
        _ => None,
    }
}

struct ReadSlot(&'static AtomicUsize);

impl ReadSlot {
    /// A read slot, as `dispatch` takes one through `slot_pool`.
    #[cfg(test)]
    fn acquire() -> Result<Self, FileError> {
        Self::acquire_from(&READS, MAX_CONCURRENT_READS)
    }

    /// Take a slot from `counter` if fewer than `max` are held. Split out so a test can exercise the
    /// cap against its own counter instead of racing every other read test for the shared one.
    #[cfg(test)]
    fn acquire_from(counter: &'static AtomicUsize, max: usize) -> Result<Self, FileError> {
        Self::acquire_in(counter, max, READS_BUSY)
    }

    /// `acquire_from`, refusing with `busy`.
    fn acquire_in(
        counter: &'static AtomicUsize,
        max: usize,
        busy: &'static str,
    ) -> Result<Self, FileError> {
        counter
            .try_update(Ordering::AcqRel, Ordering::Acquire, |count| {
                (count < max).then_some(count + 1)
            })
            .map(|_| ReadSlot(counter))
            .map_err(|_| FileError::Busy(busy.into()))
    }
}

impl Drop for ReadSlot {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

fn read(
    request: &Request,
    abandoned: &'static AtomicUsize,
    body: &mut Option<Vec<u8>>,
) -> Result<Value, FileError> {
    if let Some(known) = &request.known_sha256 {
        if request.version < 6 {
            return Err(unsupported("known_sha256 needs file service version 6"));
        }
        if !is_sha256_hex(known) {
            return Err(unsupported("known_sha256 is not 64 lowercase hex digits"));
        }
    }
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    let relative =
        exec::relative(relative).map_err(|_| unsupported("invalid relative file path"))?;
    let mode = request
        .symlinks
        .ok_or_else(|| unsupported("missing symlinks mode"))?;
    let max_bytes = request
        .max_bytes
        .ok_or_else(|| unsupported("missing max_bytes"))?;
    if max_bytes > MAX_READ_BYTES {
        return Err(unsupported("max_bytes exceeds the service ceiling"));
    }
    let file = read_file_with(
        &root,
        relative,
        mode,
        max_bytes,
        FILESYSTEM_TIMEOUT,
        abandoned,
        open_read_file,
    )?;
    // `sha256` is what a save sends back as `expected_sha256`; `writable` says whether to offer one.
    // Both are answered at every version: an older app ignores keys it doesn't know.
    let sha256 = sha256_hex(&file.bytes);
    let unchanged = request.known_sha256.as_ref() == Some(&sha256);
    let mut value = json!({
        "size": file.bytes.len(),
        "sha256": sha256,
        "mode": file.mode,
        "writable": file.unwritable.is_none(),
    });
    if unchanged {
        value["unchanged"] = Value::Bool(true);
    } else if let Some(payload) = request.payload {
        let (encoding, data) = payload.encode(file.bytes);
        value["payload"] = json!(encoding);
        *body = Some(data);
    } else {
        value["content"] = Value::String(crate::util::base64(&file.bytes));
    }
    if let Some(reason) = file.unwritable {
        value["unwritable"] = json!(reason.as_str());
    }
    Ok(value)
}

/// One slot and one deadline for the whole batch, including the small payload reads. A hung mount
/// can leave behind only one counted worker, which won't start another path when it returns.
/// As with the app's individual `follow` reads, an unreadable file contributes no rules.
fn read_configs(request: &Request, abandoned: &'static AtomicUsize) -> Result<Value, FileError> {
    if request.version < 6 {
        return Err(unsupported("read_configs needs file service version 6"));
    }
    let root = root_of(request)?;
    let paths = request
        .paths
        .as_ref()
        .ok_or_else(|| unsupported("missing paths"))?;
    for path in paths {
        if exec::relative(path).is_err() || path.rsplit('/').next() != Some(".editorconfig") {
            return Err(unsupported("expected a relative .editorconfig path"));
        }
    }
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    read_config_batch(paths.clone(), FILESYSTEM_TIMEOUT, abandoned, move |path| {
        let read = open_read_file(&root, path, Symlinks::Follow, MAX_CONFIG_BYTES)
            .and_then(|opened| opened.read(MAX_CONFIG_BYTES));
        read.ok().map(|file| crate::util::base64(&file.bytes))
    })
}

fn read_config_batch(
    paths: Vec<String>,
    timeout: Duration,
    abandoned: &'static AtomicUsize,
    read: impl Fn(&str) -> Option<String> + Send + 'static,
) -> Result<Value, FileError> {
    const TIMED_OUT: &str = "reading config files timed out";
    let count = paths.len();
    // Publish each answer before starting the next potentially blocking open. The
    // receiver never waits on the stalled worker, even to recover the completed prefix.
    let (send, received) = std::sync::mpsc::channel();
    let deadline = std::time::Instant::now() + timeout;
    let result = with_deadline(timeout, TIMED_OUT, abandoned, move || {
        for path in paths {
            if std::time::Instant::now() >= deadline {
                break;
            }
            let entry = read(&path);
            if std::time::Instant::now() >= deadline || send.send(entry).is_err() {
                break;
            }
        }
        Ok(())
    });
    match result {
        Ok(()) => {}
        Err(FileError::Io(reason)) if reason.starts_with(TIMED_OUT) => {}
        Err(error) => return Err(error),
    }
    // Don't pad unchecked paths with null: a client expecting one entry per
    // path must reject the short reply rather than infer those files are absent.
    let contents: Vec<_> = received.try_iter().collect();
    let completed = contents.len();
    let mut reply = json!({"contents": contents});
    if completed < count {
        reply["completed"] = json!(completed);
    }
    Ok(reply)
}

// MARK: Resolving

/// A remote pane's ⌘-click names `link/../file.rb`, and only this host knows where `link` points
/// (#327): resolved on the Mac, the `..` lands beside the link instead of beside its target. So the
/// app sends the path with its `..` and reads whatever this answers.
///
/// `read`'s path rule (`exec::relative`) refuses `.` and `..` before any I/O, and this one keeps
/// that guarantee for every path that climbs out of the root as WRITTEN: one that does is refused
/// here, before anything is looked up. What is left leaves the root only through a symlink inside
/// it. Only the part through the last `..` is looked up, so a `..` after a link out of the root
/// can say whether that directory exists (`Refused` when it does, `NotFound` when not), and never
/// what follows. That is not a new capability: the VCS service's `stat` reports existence for any
/// absolute path.
///
/// The path walk runs on its own thread, and this answers after `FILESYSTEM_TIMEOUT` whether or not
/// it has returned (#334): a committed link can lead onto a hung network mount, and the app starts a
/// new click without waiting for the last one. Its request thread holds a `ReadSlot` and a `Permit`
/// until its reply is written, and a hung walk holds neither, so it can't keep reads out, or keep
/// the daemon from exiting idle. A walk only reads, so leaving it behind cuts nothing off
/// mid-change. `read_file_with` uses the same deadline for canonicalization, opening and descriptor
/// checks. The bounded payload read stays on the request thread so a stalled worker cannot retain
/// its 8 MiB buffer after the slot is released.
///
/// What the deadline doesn't bound is the walk's thread itself
/// (`MAX_ABANDONED_FILESYSTEM_OPERATIONS` caps how many), and a kill doesn't always end it: an NFS
/// hard mount waits killably, but a FUSE request the daemon has already read waits uninterruptibly
/// until the daemon answers (`request_wait_answer` in Linux's `fs/fuse/dev.c`). A hand-off's
/// `execve` waits for every other thread to die, so it would freeze every terminal on the host
/// behind such a walk; `crate::daemon::handoff` refuses while any walk is left behind
/// (`filesystem_operations_left_behind`). Idle exit is unaffected: it lets go of the lock and the
/// listener before the process ends.
fn resolve(request: &Request, abandoned: &'static AtomicUsize) -> Result<Value, FileError> {
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    if !stays_under_root(relative) {
        return Err(unsupported("invalid relative file path"));
    }
    // The app ends the click on this, as on a timeout: its other candidates could open through the
    // same hung link.
    if let Some(error) = filesystem_capacity_error(abandoned, RESOLVE_WALKS_BUSY) {
        return Err(error);
    }
    let shown = format!("{relative} under {}", root.display());
    let relative = relative.to_owned();
    let path = with_deadline(
        FILESYSTEM_TIMEOUT,
        RESOLVE_TIMED_OUT,
        abandoned,
        move || resolve_path(&root, &relative),
    )
    .inspect_err(|error| {
        if matches!(error, FileError::Io(message) if message.starts_with(RESOLVE_TIMED_OUT)) {
            crate::note!("resolve of {shown} timed out; its walk is left behind (#334)");
        }
    })?;
    Ok(json!({"path": path}))
}

/// A stat that could not look the path up before the deadline returns this error.
const STAT_TIMED_OUT: &str = "looking a path up timed out";

/// `work`, run as this service runs its own filesystem calls (#906): on its own thread under
/// `FILESYSTEM_TIMEOUT`, counted with them while left behind (so a hand-off waits for it), and
/// refused once too many are. For a caller outside the service, such as the terminal API's
/// `file.open`, whose path may be on a mount that has stopped answering. Err is why it didn't
/// answer.
pub(crate) fn bounded<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, String> {
    let abandoned = &ABANDONED_FILESYSTEM_OPERATIONS;
    if filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY).is_some() {
        return Err(FILESYSTEM_OPERATIONS_BUSY.into());
    }
    with_deadline(FILESYSTEM_TIMEOUT, STAT_TIMED_OUT, abandoned, move || {
        Ok(work())
    })
    .map_err(|error| match error {
        FileError::Unsupported(message)
        | FileError::InvalidPattern(message)
        | FileError::Io(message)
        | FileError::NotFound(message)
        | FileError::Refused(message)
        | FileError::TooLarge(message)
        | FileError::ListingTruncated(message)
        | FileError::LockContention(message)
        | FileError::Busy(message)
        | FileError::WriteSlotBusy(message)
        | FileError::Conflict(message)
        | FileError::Exists(message) => message,
    })
}

/// What is at a path under the root (#906): `{"kind": "file"|"directory"|"missing", "size",
/// "real"}`, `real` being the absolute path it resolves to, links followed (null when missing).
/// ⌘-click on a host asks it to tell a folder, which the Files tree reveals, from a missing path,
/// which does nothing; the app asks with the path's own folder as the root and its name as the
/// path. Version 4 only.
///
/// The path takes `read`'s rule (`exec::relative`): relative, with no `.` or `..`. Links are
/// followed wherever they lead, at the leaf and on the way, since it says only what is there, as
/// the VCS service's `stat` does for any absolute path. A link to nothing, or round a loop, is
/// `missing`. Anything there that is not a folder is a `file` (a FIFO, a socket or a device too,
/// which a `read` then refuses as not a regular file), with its size; `size` is null for the
/// others. The lookup runs under `FILESYSTEM_TIMEOUT` and counts towards the cap on workers left
/// behind, as a read's open does.
fn stat(request: &Request, abandoned: &'static AtomicUsize) -> Result<Value, FileError> {
    if request.version < 4 {
        return Err(unsupported("stat needs file service version 4"));
    }
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    let path =
        root.join(exec::relative(relative).map_err(|_| unsupported("invalid relative file path"))?);
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    with_deadline(FILESYSTEM_TIMEOUT, STAT_TIMED_OUT, abandoned, move || {
        // Where the path really is, its links followed: a file tab reads a file within its root,
        // so the app opens a link that leads out of it by where it leads.
        let real = || {
            std::fs::canonicalize(&path)
                .ok()
                .map(|real| real.to_string_lossy().into_owned())
        };
        Ok(match std::fs::metadata(&path) {
            Ok(metadata) if metadata.is_dir() => {
                json!({"kind": "directory", "size": null, "real": real()})
            }
            Ok(metadata) => json!({"kind": "file", "size": metadata.len(), "real": real()}),
            Err(error)
                if error.kind() == std::io::ErrorKind::NotFound
                    || matches!(error.raw_os_error(), Some(libc::ENOTDIR | libc::ELOOP)) =>
            {
                json!({"kind": "missing", "size": null, "real": null})
            }
            Err(error) => return Err(error.into()),
        })
    })
}

/// Filesystem workers left behind at their deadline and still running. `crate::daemon::handoff`
/// refuses while this is nonzero: see `resolve` and `read_file_with`.
pub(crate) fn filesystem_operations_left_behind() -> usize {
    ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire)
}

/// `work`'s answer if it arrives within `timeout`, run on its own thread; otherwise an `Io` error
/// starting with `timeout_message` (`RESOLVE_TIMED_OUT` or `READ_OPEN_TIMED_OUT`, which the app
/// takes as the end of that click), with the thread left to finish on its own and counted in
/// `abandoned` until it does.
///
/// The worker and this caller agree through one state word on which of them saw the deadline
/// first, so the count goes up exactly once for an operation that is left behind and down exactly
/// once when it returns, and never goes below zero.
fn with_deadline<T: Send + 'static>(
    timeout: Duration,
    timeout_message: &'static str,
    abandoned: &'static AtomicUsize,
    work: impl FnOnce() -> Result<T, FileError> + Send + 'static,
) -> Result<T, FileError> {
    const RUNNING: u8 = 0;
    const FINISHED: u8 = 1;
    const ABANDONED: u8 = 2;
    let state = std::sync::Arc::new(std::sync::atomic::AtomicU8::new(RUNNING));
    let (answer, answered) = std::sync::mpsc::sync_channel(1);
    let worker_state = std::sync::Arc::clone(&state);
    // `Builder`, not `thread::spawn`: a thread the OS refuses would panic here, on the request's
    // thread, and the app would wait out its own 45s for an answer that never comes.
    let spawned = std::thread::Builder::new().spawn(move || {
        // A panic still ends in the state change below, or a worker left behind would stay counted.
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(work))
            .unwrap_or_else(|_| Err(FileError::Io("the filesystem worker panicked".into())));
        let _ = answer.send(result);
        let left_behind = worker_state
            .compare_exchange(RUNNING, FINISHED, Ordering::AcqRel, Ordering::Acquire)
            .is_err();
        if left_behind {
            abandoned.fetch_sub(1, Ordering::AcqRel);
            crate::note!("a filesystem operation left behind at its deadline has returned");
        }
    });
    if let Err(error) = spawned {
        return Err(FileError::Busy(format!(
            "cannot start a filesystem worker: {error}"
        )));
    }
    match answered.recv_timeout(timeout) {
        Ok(result) => result,
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => Err(FileError::Io(
            "the filesystem worker ended without an answer".into(),
        )),
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
            // Counted before it is marked, so the walk can only take back a count already there.
            abandoned.fetch_add(1, Ordering::AcqRel);
            let marked = state
                .compare_exchange(RUNNING, ABANDONED, Ordering::AcqRel, Ordering::Acquire)
                .is_ok();
            if marked {
                return Err(FileError::Io(format!(
                    "{timeout_message} after {}s",
                    timeout.as_secs()
                )));
            }
            // It finished in the meantime, so it isn't left behind, and its answer is waiting.
            abandoned.fetch_sub(1, Ordering::AcqRel);
            answered.try_recv().unwrap_or_else(|_| {
                Err(FileError::Io(
                    "the filesystem worker ended without an answer".into(),
                ))
            })
        }
    }
}

/// Whether `relative` is a relative path that, taken lexically, never climbs above the root it is
/// joined to. `.`, `..` and empty components are allowed; `..` past the root is not.
fn stays_under_root(relative: &str) -> bool {
    if relative.is_empty() || relative.starts_with('/') || relative.contains('\0') {
        return false;
    }
    let mut depth = 0usize;
    for part in relative.split('/') {
        match part {
            "" | "." => {}
            ".." => match depth.checked_sub(1) {
                Some(up) => depth = up,
                None => return false,
            },
            _ => depth += 1,
        }
    }
    true
}

/// `relative` resolved on this host, as a path under the root's real path. A path that leaves the
/// root through a link is refused, and so is the root itself, which is not a file.
///
/// Only the part up to the last `..` is resolved, through any link in it: that is the part only
/// this host can answer. What follows is kept as written, as `read` keeps it, so a link after the
/// `..` keeps its own name: `link/../current.rb` stays `current.rb` when that is a link to
/// `v2.rb`, as a click on `nested/current.rb` would. `read` then judges the rest.
fn resolve_path(root: &Path, relative: &str) -> Result<String, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let parts: Vec<&str> = relative
        .split('/')
        .filter(|part| !part.is_empty() && *part != ".")
        .collect();
    let rest = parts
        .iter()
        .rposition(|part| *part == "..")
        .map_or(0, |last| last + 1);
    let mut real_path = std::fs::canonicalize(root.join(parts[..rest].join("/")))?;
    real_path.extend(&parts[rest..]);
    // `strip_prefix` compares by component, so `/a/bc` is not inside `/a/b`.
    let inside = real_path
        .strip_prefix(&real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?;
    if inside.as_os_str().is_empty() {
        return Err(FileError::Refused("the repository root itself".into()));
    }
    inside
        .to_str()
        .map(String::from)
        .ok_or_else(|| FileError::Refused("the resolved path is not UTF-8".into()))
}

/// The path a descriptor actually refers to, asked of the kernel rather than reconstructed from the
/// string that was opened.
fn descriptor_path(fd: RawFd) -> std::io::Result<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::ffi::OsStrExt;
        let mut buffer = [0u8; libc::PATH_MAX as usize];
        // SAFETY: `F_GETPATH` writes at most PATH_MAX bytes, NUL-terminated, into the buffer.
        if unsafe { libc::fcntl(fd, libc::F_GETPATH, buffer.as_mut_ptr()) } < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let length = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        Ok(PathBuf::from(std::ffi::OsStr::from_bytes(
            &buffer[..length],
        )))
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::fs::read_link(format!("/proc/self/fd/{fd}"))
    }
}

/// Read one regular file under `root`, verifying the DESCRIPTOR rather than the path.
///
/// Checking a path and then opening it leaves a window in which the path can be swapped for a link
/// that leaves the root; and neither client-side check that existed before this guarded against a
/// FIFO, which blocks a plain open forever. So: open first, non-blocking (a FIFO opens at once
/// instead of waiting for a writer), and only then ask the kernel what was opened.
///
/// - `refuse` opens with `O_NOFOLLOW`, so a leaf link fails at the open (`ELOOP`).
/// - Either way the opened file's real path must lie under the root's real path — compared by path
///   COMPONENT, so `/a/bc` is not inside `/a/b`. That is what catches an intermediate directory link
///   pointing out of the root, which `O_NOFOLLOW` does not.
/// - It must be a regular file: not a directory, FIFO, socket or device.
/// - Its size is checked before any byte is read, and the read itself is bounded, so a file that
///   grows between the check and the read still cannot exceed `max_bytes`.
///
/// The deadline, the count of workers left behind and `open` are passed in, so a test can stall the
/// open without a hung mount.
///
/// Only the open and the descriptor checks run under the deadline (#343): the lookup is what a link
/// onto a hung mount blocks, and the bounded read stays on the request thread, where its slot
/// bounds the memory it buffers. A read that blocks after the open is not bounded here.
fn read_file_with(
    root: &Path,
    relative: &str,
    mode: Symlinks,
    max_bytes: u64,
    timeout: Duration,
    abandoned: &'static AtomicUsize,
    open: impl FnOnce(&Path, &str, Symlinks, u64) -> Result<OpenedRead, FileError> + Send + 'static,
) -> Result<ReadFile, FileError> {
    // Refused like a resolve at the cap: the open could be left behind as well.
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    let root = root.to_path_buf();
    let relative = relative.to_owned();
    with_deadline(timeout, READ_OPEN_TIMED_OUT, abandoned, move || {
        open(&root, &relative, mode, max_bytes)
    })?
    .read(max_bytes)
}

/// What a read answers: the bytes, and what a save of them would meet.
#[derive(Debug)]
struct ReadFile {
    bytes: Vec<u8>,
    /// The opened file's permission bits, `st_mode & 0o7777`.
    mode: u32,
    /// Why a save couldn't replace it, or `None` when it could.
    unwritable: Option<Unwritable>,
}

/// Why a file tab opens read-only (#896), checked in this order.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Unwritable {
    /// The real path runs through `.git`, which `write` refuses.
    Git,
    /// This daemon's user may not write the file.
    File,
    /// This daemon's user may not write the file's folder, which the rename over it needs.
    Folder,
    /// A link led outside the root (`Symlinks::Follow`), where `write` never goes.
    Outside,
}

impl Unwritable {
    fn as_str(self) -> &'static str {
        match self {
            Unwritable::Git => "git",
            Unwritable::File => "file",
            Unwritable::Folder => "folder",
            Unwritable::Outside => "outside",
        }
    }

    /// Why a save couldn't replace the file at `real_path`, under `real_root`. `access(2)` asks
    /// the kernel with the daemon's own ids, which is who a save runs as.
    fn of(real_path: &Path, real_root: &Path) -> Option<Unwritable> {
        let inside = real_path.strip_prefix(real_root).unwrap_or(real_path);
        if has_git_component(inside) {
            return Some(Unwritable::Git);
        }
        if !may_write(real_path) {
            return Some(Unwritable::File);
        }
        match real_path.parent() {
            Some(folder) if !may_write(folder) => Some(Unwritable::Folder),
            _ => None,
        }
    }
}

fn may_write(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: `path` is a NUL-terminated string that outlives the call.
    unsafe { libc::access(path.as_ptr(), libc::W_OK) == 0 }
}

/// `Busy` with `message` once `abandoned` workers have reached
/// `MAX_ABANDONED_FILESYSTEM_OPERATIONS`.
fn filesystem_capacity_error(abandoned: &AtomicUsize, message: &'static str) -> Option<FileError> {
    (abandoned.load(Ordering::Acquire) >= MAX_ABANDONED_FILESYSTEM_OPERATIONS)
        .then(|| FileError::Busy(message.into()))
}

/// An open, validated descriptor and the metadata taken from it.
struct OpenedRead {
    file: std::fs::File,
    size: u64,
    mode: u32,
    unwritable: Option<Unwritable>,
}

impl OpenedRead {
    /// Bound the read itself too, in case the file grew since the descriptor check.
    fn read(self, max_bytes: u64) -> Result<ReadFile, FileError> {
        let mut bytes = Vec::with_capacity(self.size as usize);
        self.file.take(max_bytes + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > max_bytes {
            return Err(FileError::TooLarge(format!("more than {max_bytes} bytes")));
        }
        Ok(ReadFile {
            bytes,
            mode: self.mode,
            unwritable: self.unwritable,
        })
    }
}

fn open_read_file(
    root: &Path,
    relative: &str,
    mode: Symlinks,
    max_bytes: u64,
) -> Result<OpenedRead, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let mut options = std::fs::OpenOptions::new();
    // `O_NOCTTY`: a committed link can point at a tty, and opening one without it can make it the
    // daemon's controlling terminal. The descriptor check refuses it afterwards, but the open itself
    // has already happened.
    options.read(true).custom_flags(
        libc::O_NONBLOCK
            | libc::O_NOCTTY
            | match mode {
                Symlinks::Refuse => libc::O_NOFOLLOW,
                Symlinks::FollowWithinRoot | Symlinks::Follow => 0,
            },
    );
    let file = options.open(root.join(relative)).map_err(|error| {
        if error.raw_os_error() == Some(libc::ELOOP) && mode == Symlinks::Refuse {
            FileError::Refused("symbolic link".into())
        } else {
            error.into()
        }
    })?;
    let real_path = descriptor_path(file.as_raw_fd())?;
    let outside = !real_path.starts_with(&real_root);
    if outside && mode != Symlinks::Follow {
        return Err(FileError::Refused("outside the repository root".into()));
    }
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(FileError::Refused("not a regular file".into()));
    }
    if metadata.len() > max_bytes {
        return Err(FileError::TooLarge(format!(
            "{} bytes exceeds {max_bytes}",
            metadata.len()
        )));
    }
    // Under the deadline with the open: `access` looks the path up again, and a hung mount would
    // block it just the same.
    Ok(OpenedRead {
        file,
        size: metadata.len(),
        mode: metadata.permissions().mode() & 0o7777,
        unwritable: if outside {
            Some(Unwritable::Outside)
        } else {
            Unwritable::of(&real_path, &real_root)
        },
    })
}

// MARK: Saving

/// The lowercase hex SHA-256 of `bytes`: a read's `sha256`, and what a save compares.
pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    hex(ring::digest::digest(&ring::digest::SHA256, bytes).as_ref())
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    bytes.iter().fold(String::new(), |mut out, byte| {
        let _ = write!(out, "{byte:02x}");
        out
    })
}

/// Whether `text` is how this service writes a SHA-256: 64 lowercase hex digits.
fn is_sha256_hex(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Whether any component of `path` is `.git`, compared without case: APFS and HFS+ are usually
/// case-insensitive, so `.GIT/config` there is the repository's own config.
fn has_git_component(path: &Path) -> bool {
    path.components().any(|component| {
        matches!(component, std::path::Component::Normal(name)
            if name.as_encoded_bytes().eq_ignore_ascii_case(b".git"))
    })
}

/// The set-user-ID and set-group-ID bits, which a save never carries over to the new file.
const SET_ID_BITS: u32 = 0o6000;

/// Saves made by this process, for each temporary file's name.
static SAVES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// What a save answers.
#[derive(Debug, PartialEq)]
struct Written {
    size: usize,
    sha256: String,
    /// The permission bits now on the file.
    mode: u32,
}

/// Save a file tab's buffer (#896, ADR 0088). Version 2 only: an app that asks at 1 predates it.
fn write(request: &Request, abandoned: &'static AtomicUsize) -> Result<Value, FileError> {
    if request.version < 2 {
        return Err(unsupported("write needs file service version 2"));
    }
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    let guard = match (request.expected_sha256.as_deref(), request.expect_absent) {
        (Some(_), Some(true)) => {
            return Err(unsupported("expect_absent excludes expected_sha256"));
        }
        (None, Some(true)) if request.version < 3 => {
            return Err(unsupported("expect_absent needs file service version 3"));
        }
        (None, Some(true)) => Guard::Absent,
        (Some(expected), _) if is_sha256_hex(expected) => Guard::Hash(expected),
        (Some(_), _) => {
            return Err(unsupported(
                "expected_sha256 is not 64 lowercase hex digits",
            ));
        }
        (None, _) => return Err(unsupported("missing expected_sha256")),
    };
    let content = write_content(request)?;
    let relative = write_path(relative)?;
    if let WriteContent::Full(bytes) = &content
        && bytes.len() as u64 > MAX_READ_BYTES
    {
        return Err(FileError::TooLarge(format!(
            "{} bytes exceeds {MAX_READ_BYTES}",
            bytes.len()
        )));
    }
    let written = match (guard, content) {
        (Guard::Hash(expected), content) => {
            write_file(&root, relative, content, expected, abandoned)?
        }
        (Guard::Absent, WriteContent::Delta(_)) => {
            return Err(unsupported("delta requires expected_sha256"));
        }
        (Guard::Absent, WriteContent::Full(content)) => create_file(
            &root,
            relative,
            &content,
            request.mode.map_or(0o644, |mode| mode & 0o777),
            abandoned,
        )?,
    };
    Ok(json!({
        "size": written.size,
        "sha256": written.sha256,
        "mode": written.mode,
    }))
}

enum WriteContent<'a> {
    Full(std::borrow::Cow<'a, [u8]>),
    Delta(delta::Delta<'a>),
}

/// Decode only on the request worker, under the file slot limit. Never allocate
/// from an unchecked length, or replace a file with a short or corrupt payload.
fn write_content(request: &Request) -> Result<WriteContent<'_>, FileError> {
    use std::borrow::Cow;
    let Some(payload) = request.payload else {
        let content = request
            .content
            .as_deref()
            .ok_or_else(|| unsupported("missing content"))?;
        return crate::util::base64_decode(content)
            .map(|bytes| WriteContent::Full(Cow::Owned(bytes)))
            .ok_or_else(|| unsupported("content is not base64"));
    };
    let data = request
        .body
        .as_deref()
        .ok_or_else(|| unsupported("missing binary body"))?;
    let size = request
        .payload_size
        .filter(|&n| n <= MAX_READ_BYTES)
        .ok_or_else(|| unsupported("invalid binary size"))? as usize;
    let hash = request
        .payload_sha256
        .as_deref()
        .ok_or_else(|| unsupported("missing payload_sha256"))?;
    let content = match payload {
        Payload::Delta => return delta::Delta::parse(data, size, hash).map(WriteContent::Delta),
        Payload::Raw => Cow::Borrowed(data),
        Payload::Lz4 => {
            let mut bytes = vec![0; size];
            if lz4_flex::block::decompress_into(data, &mut bytes).ok() != Some(size) {
                return Err(unsupported("invalid LZ4 file payload"));
            }
            Cow::Owned(bytes)
        }
    };
    if content.len() != size || hash != sha256_hex(&content) {
        return Err(unsupported("file payload size or hash mismatch"));
    }
    Ok(WriteContent::Full(content))
}

/// A save's path, judged as written before anything is looked up. `read`'s rule
/// (`exec::relative`), except that a path that climbs out of the root, or is absolute, is
/// `Refused` rather than malformed, and so is one through `.git` in any case. Checked here as well
/// as on the real path, because on a case-sensitive filesystem `.GIT/config` is simply missing,
/// and a save into `.git` should say why it can't be done whatever the filesystem.
fn write_path(relative: &str) -> Result<&str, FileError> {
    if relative.starts_with('/') || relative.split('/').any(|part| part == "..") {
        return Err(FileError::Refused("outside the repository root".into()));
    }
    let relative =
        exec::relative(relative).map_err(|_| unsupported("invalid relative file path"))?;
    if has_git_component(Path::new(relative)) {
        return Err(FileError::Refused("inside .git".into()));
    }
    Ok(relative)
}

/// The folder a save writes into, open and checked, and the name of its file in it.
struct WriteTarget {
    folder: std::fs::File,
    leaf: std::ffi::OsString,
}

/// Replace the regular file at `relative` under `root` with `content`, if it still hashes to
/// `expected` (ADR 0088).
///
/// **Where.** A symlink is resolved first and its TARGET is written, so the link stays a link. The
/// real path must lie under the root's real path (by component) and run through no `.git`, and so
/// must the descriptor of the folder it is opened in. That folder lookup is the part a link onto a
/// hung mount blocks, so it runs under `FILESYSTEM_TIMEOUT` and counts towards the cap on workers
/// left behind, as a read's open does. Everything after it runs on the request thread and is never
/// abandoned: a save left behind mid-write would finish, or fail, after the app was told it had
/// timed out. Every later step names the file relative to that folder's descriptor, so a path
/// swapped for a link after the check can't redirect it.
///
/// **The guard.** The file is opened without following a link, hashed whole, and compared with
/// `expected`. A file that already holds `content` answers success without writing: a retry of a
/// save whose answer the app never heard converges. Any other difference is `Conflict`, carrying
/// the hash on disk. A delta is applied only to the very bytes hashed. A file changed between
/// the hash and the rename is not caught; the window includes verifying the new content,
/// one write and one rename.
///
/// **The write.** A temporary file is created exclusively (`O_EXCL`) in the same folder, given the
/// old file's permission bits less set-user-ID and set-group-ID, written, synced, and renamed over
/// the file, and the folder is synced as best it can be. A reader sees the old file or the new one,
/// never half of one. If anything fails after the temporary file exists, that one file is unlinked:
/// this call made it with `O_EXCL`, which is the proof it is ours. Nothing else is ever swept, so a
/// leftover of a daemon killed mid-save stays where it is.
///
/// **What a save doesn't keep.** The rename gives the path a new inode, so the file now belongs to
/// the user the daemon runs as, and loses the old file's extended attributes, ACLs and other hard
/// links (which keep the old content). Editors that save atomically accept the same cost.
fn write_file(
    root: &Path,
    relative: &str,
    content: WriteContent<'_>,
    expected: &str,
    abandoned: &'static AtomicUsize,
) -> Result<Written, FileError> {
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    let root = root.to_path_buf();
    let relative = relative.to_owned();
    let WriteTarget { folder, leaf } = with_deadline(
        FILESYSTEM_TIMEOUT,
        WRITE_OPEN_TIMED_OUT,
        abandoned,
        move || open_write_target(&root, &relative),
    )?;
    let leaf = c_name(&leaf)?;
    let mut current = open_at(
        &folder,
        &leaf,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY | libc::O_CLOEXEC,
        0,
    )
    .map_err(|error| match error.raw_os_error() {
        // The file became a link after the lookup.
        Some(libc::ELOOP) => FileError::Refused("symbolic link".into()),
        _ => error.into(),
    })?;
    let metadata = current.metadata()?;
    if !metadata.is_file() {
        return Err(FileError::Refused("not a regular file".into()));
    }
    let (on_disk, base, new) = match &content {
        WriteContent::Full(bytes) => (hash_reader(&mut current)?, Vec::new(), sha256_hex(bytes)),
        WriteContent::Delta(delta) => {
            let (hash, base) = delta.read_base(&mut current)?;
            (hash, base, delta.sha256.to_owned())
        }
    };
    drop(current);
    if on_disk != expected && on_disk != new {
        return Err(FileError::Conflict(on_disk));
    }
    let content = match content {
        WriteContent::Full(bytes) => bytes,
        WriteContent::Delta(delta) if on_disk == expected => delta.apply(&base)?.into(),
        // A retry: we have the target, not the original ranges' base. Check both
        // target fields against the bytes actually read before reporting success.
        WriteContent::Delta(delta) if base.len() == delta.size => base.into(),
        WriteContent::Delta(_) => return Err(unsupported("delta target size mismatch")),
    };
    let mode = metadata.permissions().mode() & 0o7777;
    if on_disk == new {
        return Ok(Written {
            size: content.len(),
            sha256: new,
            mode,
        });
    }
    // The rename needs only the folder's write permission, so a file made read-only since its tab
    // opened would be replaced: asked again here, as a read would report it.
    // SAFETY: `folder` is open and `leaf` NUL-terminated, both outliving the call.
    if unsafe { libc::faccessat(folder.as_raw_fd(), leaf.as_ptr(), libc::W_OK, 0) } != 0 {
        return Err(FileError::Refused("not writable".into()));
    }
    let mode = mode & !SET_ID_BITS;
    replace_at(&folder, &leaf, &content, mode)?;
    Ok(Written {
        size: content.len(),
        sha256: new,
        mode,
    })
}

/// Resolve and check a save's target, and open its real folder. Run under the deadline.
fn open_write_target(root: &Path, relative: &str) -> Result<WriteTarget, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let real_path = std::fs::canonicalize(root.join(relative))?;
    let inside = real_path
        .strip_prefix(&real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?;
    if inside.as_os_str().is_empty() {
        return Err(FileError::Refused("the repository root itself".into()));
    }
    if has_git_component(inside) {
        return Err(FileError::Refused("inside .git".into()));
    }
    let (Some(parent), Some(leaf)) = (real_path.parent(), real_path.file_name()) else {
        return Err(FileError::Refused("not a regular file".into()));
    };
    Ok(WriteTarget {
        folder: open_checked_folder(&real_root, parent)?,
        leaf: leaf.to_owned(),
    })
}

/// Open `parent`, a real path under `real_root`, as a folder to write in, and check the folder
/// actually opened, which a link swapped in after `canonicalize` could have moved.
fn open_checked_folder(real_root: &Path, parent: &Path) -> Result<std::fs::File, FileError> {
    let folder = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(parent)?;
    check_opened_folder(real_root, &folder)?;
    Ok(folder)
}

/// That the folder `folder` actually is lies under `real_root` (by component) and runs through no
/// `.git`, asked of its descriptor.
fn check_opened_folder(real_root: &Path, folder: &std::fs::File) -> Result<(), FileError> {
    let folder_path = descriptor_path(folder.as_raw_fd())?;
    let folder_inside = folder_path
        .strip_prefix(real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?;
    if has_git_component(folder_inside) {
        return Err(FileError::Refused("inside .git".into()));
    }
    Ok(())
}

/// Create the file at `relative` under `root` holding `content`, where there must be none: a file
/// deleted under its file tab, saved back (#897). Its folder must exist: a save never brings back
/// a folder. The same checks as `write_file` decide where; the file is made with `mode`.
///
/// A file already there is a `Conflict` carrying its hash, unless it already holds `content`, as a
/// retry whose answer the app never heard would find. A symbolic link there is refused, since what
/// it points at is no file this save created. The new file is linked into place only if the name
/// is still free (`linkat`, which never replaces), so a file made in the meantime is a conflict
/// too, not overwritten.
fn create_file(
    root: &Path,
    relative: &str,
    content: &[u8],
    mode: u32,
    abandoned: &'static AtomicUsize,
) -> Result<Written, FileError> {
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    let root = root.to_path_buf();
    let relative = relative.to_owned();
    let WriteTarget { folder, leaf } = with_deadline(
        FILESYSTEM_TIMEOUT,
        WRITE_OPEN_TIMED_OUT,
        abandoned,
        move || open_create_target(&root, &relative),
    )?;
    let leaf = c_name(&leaf)?;
    let new = sha256_hex(content);
    if let Some(written) = existing_at(&folder, &leaf, &new)? {
        return Ok(written);
    }
    // SAFETY: `folder` is open, and "." NUL-terminated, both outliving the call.
    if unsafe { libc::faccessat(folder.as_raw_fd(), c".".as_ptr(), libc::W_OK, 0) } != 0 {
        return Err(FileError::Refused("not writable".into()));
    }
    if link_new_at(&folder, &leaf, content, mode)? {
        return Ok(Written {
            size: content.len(),
            sha256: new,
            mode,
        });
    }
    // Made between the look and the link: judged as one found at the look.
    existing_at(&folder, &leaf, &new)?
        .ok_or_else(|| FileError::Refused("the file came and went while it was saved".into()))
}

/// What a create finds at `leaf`: nothing (`None`), the content it would write (success), or
/// anything else (`Conflict`, or `Refused` for what isn't a regular file).
fn existing_at(
    folder: &std::fs::File,
    leaf: &std::ffi::CStr,
    new: &str,
) -> Result<Option<Written>, FileError> {
    let mut current = match open_at(
        folder,
        leaf,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY | libc::O_CLOEXEC,
        0,
    ) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) if error.raw_os_error() == Some(libc::ELOOP) => {
            return Err(FileError::Refused("symbolic link".into()));
        }
        Err(error) => return Err(error.into()),
    };
    let metadata = current.metadata()?;
    if !metadata.is_file() {
        return Err(FileError::Refused("not a regular file".into()));
    }
    let on_disk = hash_reader(&mut current)?;
    if on_disk != new {
        return Err(FileError::Conflict(on_disk));
    }
    Ok(Some(Written {
        size: metadata.len() as usize,
        sha256: on_disk,
        mode: metadata.permissions().mode() & 0o7777,
    }))
}

/// Resolve and check a create's target, whose file need not exist but whose folder must, and open
/// that folder. Run under the deadline.
fn open_create_target(root: &Path, relative: &str) -> Result<WriteTarget, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let joined = root.join(relative);
    let (Some(parent), Some(leaf)) = (joined.parent(), joined.file_name()) else {
        return Err(FileError::Refused("not a regular file".into()));
    };
    let real_parent = std::fs::canonicalize(parent)?;
    let inside = real_parent
        .join(leaf)
        .strip_prefix(&real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?
        .to_path_buf();
    if has_git_component(&inside) {
        return Err(FileError::Refused("inside .git".into()));
    }
    Ok(WriteTarget {
        folder: open_checked_folder(&real_root, &real_parent)?,
        leaf: leaf.to_owned(),
    })
}

fn c_name(name: &std::ffi::OsStr) -> Result<std::ffi::CString, FileError> {
    std::ffi::CString::new(name.as_encoded_bytes())
        .map_err(|_| unsupported("a file name holds a NUL byte"))
}

/// `openat(2)` relative to `folder`, as a `File`.
fn open_at(
    folder: &std::fs::File,
    name: &std::ffi::CStr,
    flags: libc::c_int,
    mode: libc::c_uint,
) -> std::io::Result<std::fs::File> {
    use std::os::fd::FromRawFd;
    // SAFETY: `folder` is an open descriptor and `name` a NUL-terminated string, both outliving
    // the call; `mode` is read only with `O_CREAT`.
    let fd = unsafe { libc::openat(folder.as_raw_fd(), name.as_ptr(), flags, mode) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `openat` just returned this descriptor, and nothing else owns it.
    Ok(unsafe { std::fs::File::from_raw_fd(fd) })
}

/// The SHA-256 of everything `reader` holds, read in pieces: a file on disk may be larger than a
/// read would accept, and its hash is all that is wanted of it.
fn hash_reader(reader: &mut impl Read) -> Result<String, FileError> {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    let mut buffer = vec![0u8; 64 * 1024];
    loop {
        match reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => context.update(&buffer[..count]),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(hex(context.finish().as_ref()))
}

/// A permission failure, as a save answers it.
fn write_error(error: std::io::Error) -> FileError {
    match error.raw_os_error() {
        Some(libc::EACCES | libc::EPERM | libc::EROFS) => FileError::Refused("not writable".into()),
        _ => error.into(),
    }
}

/// `.<leaf>.workroom-save-<pid>-<n>`, cut so the whole name stays within 255 bytes (`NAME_MAX`):
/// hidden, beside the file, and named after this process so a leftover says where it came from.
fn temporary_name(leaf: &std::ffi::CStr) -> std::ffi::CString {
    let suffix = format!(
        ".workroom-save-{}-{}",
        std::process::id(),
        SAVES.fetch_add(1, Ordering::Relaxed)
    );
    let leaf = leaf.to_bytes();
    let mut end = leaf.len().min(255 - 1 - suffix.len());
    // A name cut inside a UTF-8 character is not a name APFS takes.
    if let Ok(text) = std::str::from_utf8(leaf) {
        while !text.is_char_boundary(end) {
            end -= 1;
        }
    }
    let mut name = Vec::with_capacity(1 + end + suffix.len());
    name.push(b'.');
    name.extend_from_slice(&leaf[..end]);
    name.extend_from_slice(suffix.as_bytes());
    std::ffi::CString::new(name).expect("the parts hold no NUL byte")
}

/// The temporary file of one save, unlinked when dropped unless the rename took it. Made only once
/// `O_EXCL` has created the file, so it can never unlink a file this save didn't make.
struct Temporary<'a> {
    folder: &'a std::fs::File,
    name: &'a std::ffi::CStr,
    renamed: bool,
}

impl Drop for Temporary<'_> {
    fn drop(&mut self) {
        if !self.renamed {
            // SAFETY: `folder` is open and `name` NUL-terminated, both outliving the call.
            unsafe { libc::unlinkat(self.folder.as_raw_fd(), self.name.as_ptr(), 0) };
        }
    }
}

/// Write `content` to a new temporary file in `folder` with `mode`, sync it, and rename it over
/// `leaf`. See `write_file`.
fn replace_at(
    folder: &std::fs::File,
    leaf: &std::ffi::CStr,
    content: &[u8],
    mode: u32,
) -> Result<(), FileError> {
    use std::io::Write;
    let name = temporary_name(leaf);
    let mut file = open_at(
        folder,
        &name,
        libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        0o600,
    )
    .map_err(write_error)?;
    let mut temporary = Temporary {
        folder,
        name: &name,
        renamed: false,
    };
    // `fchmod`, which the umask doesn't touch.
    file.set_permissions(std::fs::Permissions::from_mode(mode))
        .map_err(write_error)?;
    file.write_all(content).map_err(write_error)?;
    file.sync_all().map_err(write_error)?;
    drop(file);
    // SAFETY: `folder` is open and both names NUL-terminated, all outliving the call.
    let renamed = unsafe {
        libc::renameat(
            folder.as_raw_fd(),
            name.as_ptr(),
            folder.as_raw_fd(),
            leaf.as_ptr(),
        )
    };
    if renamed != 0 {
        return Err(write_error(std::io::Error::last_os_error()));
    }
    temporary.renamed = true;
    // Best effort: the rename is done, and a folder that can't be synced doesn't undo it.
    let _ = folder.sync_all();
    Ok(())
}

/// Write `content` to a new temporary file in `folder` with `mode`, sync it, and link it in as
/// `leaf` only if no file has that name (`linkat` never replaces). False when one does: the
/// temporary file goes and nothing else changes. See `create_file`.
fn link_new_at(
    folder: &std::fs::File,
    leaf: &std::ffi::CStr,
    content: &[u8],
    mode: u32,
) -> Result<bool, FileError> {
    use std::io::Write;
    let name = temporary_name(leaf);
    let mut file = open_at(
        folder,
        &name,
        libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        0o600,
    )
    .map_err(write_error)?;
    // Unlinked when this returns, linked in or not: the file lives on under `leaf` if it was.
    let _temporary = Temporary {
        folder,
        name: &name,
        renamed: false,
    };
    file.set_permissions(std::fs::Permissions::from_mode(mode))
        .map_err(write_error)?;
    file.write_all(content).map_err(write_error)?;
    file.sync_all().map_err(write_error)?;
    drop(file);
    // SAFETY: `folder` is open and both names NUL-terminated, all outliving the call.
    let linked = unsafe {
        libc::linkat(
            folder.as_raw_fd(),
            name.as_ptr(),
            folder.as_raw_fd(),
            leaf.as_ptr(),
            0,
        )
    };
    if linked != 0 {
        let error = std::io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EEXIST) {
            return Ok(false);
        }
        return Err(write_error(error));
    }
    let _ = folder.sync_all();
    Ok(true)
}

mod delta;
mod operations;
pub(crate) mod search;

#[cfg(test)]
mod tests;
