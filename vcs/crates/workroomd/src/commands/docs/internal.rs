//! `reference/internal-apis.md`: everything the Mac app uses beyond the terminal API, documented
//! for anyone who finds it useful and promised to no one (ADR 0079's 2026-11-23 amendment).
//!
//! Generated where there is a registry: the services and frames from `wr_protocol`'s own enums
//! (each described by a match with no wildcard, so a new one fails to build until it is here), the
//! protocol versions from its constants, the daemon's subcommands from the binary's usage text,
//! and the hidden commands and flags from the commands table. The JSON services' methods have no
//! registry, only the `match` each service dispatches with, so their rows are written here and a
//! test reads those matches from the daemon's source and fails when a method is in one and not
//! the other ([`SERVICES`]). Every name a row quotes is checked against the fields, keys and
//! variants in that service's source, and every number is a constant read from it ([`render`]).

use super::super::{COMMANDS, Command, Flag};
use super::source::{constant, json_keys, literals, struct_fields};
use super::{HEADER, cell, escaped, front_matter};
use wr_protocol::envelope::{
    self, MIN_FILE_VERSION, MIN_FORWARD_VERSION, MIN_HANDOFF_VERSION, MIN_HOST_ATTACH_VERSION,
    MIN_LAYOUT_VERSION, MIN_PINGS_VERSION, MIN_PROGRAM_STATUS_VERSION, MIN_RETAG_VERSION,
    MIN_RUN_VERSION, MIN_SUPPORTED_VERSION, MIN_TERMINAL_API_VERSION, MIN_VCS_VERSION,
    PROTOCOL_VERSION, Service,
};
use wr_protocol::frame::{FrameKind, RunSignal};

/// The page, under `site/docs/pages`.
pub(super) const PAGE: &str = "reference/internal-apis.md";

/// The binary's usage text, which lists the daemon's subcommands (`main.rs`).
const MAIN: &str = include_str!("../../main.rs");

/// The daemon's subcommands, as `cli::route` names them.
const ROUTE: &str = include_str!("../../cli/route.rs");

/// The Terminal service's payloads, whose Attach entries are read in `AttachRequest::decode`.
const TERMINAL_PAYLOADS: &str = include_str!("../../../../wr-protocol/src/terminal.rs");

/// The VCS service, whose limits are its own constants.
const VCS_SOURCE: &str = include_str!("../../vcs/service.rs");

/// The ProgramStatus service, whose events are its `Serialize` structs.
const PROGRAM_STATUS_SOURCE: &str = include_str!("../../terminal/program_status.rs");

/// The ProgramStatus service's requests: `dispatch`, and `transcripts`'s request and rows.
const PROGRAM_STATUS_REQUESTS_SOURCE: &str = concat!(
    include_str!("../../terminal/program_status.rs"),
    include_str!("../../terminal/program_status/transcripts.rs"),
    include_str!("../../terminal/program_status/transcripts/scanner.rs"),
);

/// A `status` event's `agent`, a coding agent's hook reports.
const AGENT_SOURCE: &str = include_str!("../../terminal/program_status/agent.rs");

/// A `status` event's `held`, the request a coding agent's hook holds.
const HOLD_SOURCE: &str = include_str!("../../terminal/program_status/hold.rs");

/// The File service's watches, whose events are written in `json!`.
const WATCH_SOURCE: &str = include_str!("../../vcs/watch.rs");
const SEARCH_SOURCE: &str = include_str!("../../vcs/file/search.rs");

/// The line under every section: what this page promises.
const UNSTABLE: &str = "Internal: not covered by ADR 0079's compatibility promise, and may change in \
                        any release.";

/// A number the page quotes, by the name of the constant it is: `$n{NAME}` writes it as a number,
/// `$size{NAME}` as bytes (`4 KiB`, `16 MiB`) and `$s{NAME}` as seconds.
fn quoted_constant(name: &str) -> u64 {
    match name {
        "MAX_RESPONSE" => crate::daemon::rpc::MAX_RESPONSE as u64,
        "MAX_REQUEST" => crate::daemon::rpc::MAX_REQUEST as u64,
        "MAX_READ_BYTES" => crate::vcs::file::MAX_READ_BYTES,
        "MAX_CONFIG_PATHS" => crate::vcs::file::MAX_CONFIG_PATHS as u64,
        "MAX_CONFIG_BYTES" => crate::vcs::file::MAX_CONFIG_BYTES,
        "MAX_PAYLOAD_SIZE" => wr_protocol::frame::MAX_PAYLOAD_SIZE as u64,
        "MAX_ENVELOPE_PAYLOAD" => envelope::MAX_ENVELOPE_PAYLOAD as u64,
        "SERVICE_DEADLINE" => crate::daemon::serve::SERVICE_DEADLINE.as_secs(),
        // The app pings four times in each deadline (ADR 0075).
        "PING_INTERVAL" => crate::daemon::serve::SERVICE_DEADLINE.as_secs() / 4,
        "PROTOCOL_VERSION" => PROTOCOL_VERSION.into(),
        "MIN_TERMINAL_API_VERSION" => MIN_TERMINAL_API_VERSION.into(),
        other => constant(VCS_SOURCE, other),
    }
}

/// `text` with each `$n{…}`, `$size{…}` and `$s{…}` written as the constant it names.
fn render(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(at) = rest.find('$') {
        out += &rest[..at];
        let after = &rest[at + 1..];
        let (form, name, tail) = after
            .split_once('{')
            .and_then(|(form, more)| more.split_once('}').map(|(name, tail)| (form, name, tail)))
            .unwrap_or_else(|| panic!("a $ with no {{NAME}} in {text:?}"));
        let value = quoted_constant(name);
        out += &match form {
            "n" => value.to_string(),
            "s" => format!("{value} s"),
            "size" if value.is_multiple_of(1 << 20) => format!("{} MiB", value >> 20),
            "size" if value.is_multiple_of(1 << 10) => format!("{} KiB", value >> 10),
            "size" => format!("{value} bytes"),
            other => panic!("no ${other}{{…}} in {text:?}"),
        };
        rest = tail;
    }
    out + rest
}

/// Every service, by its byte.
fn services() -> Vec<Service> {
    (0..=u8::MAX).filter_map(Service::from_u8).collect()
}

/// A service's name, the protocol version it arrived at, and what it is for.
fn service(service: Service) -> (&'static str, String, &'static str) {
    match service {
        Service::Control => (
            "Control",
            MIN_SUPPORTED_VERSION.to_string(),
            "Session control not tied to one attach: list, kill, hand off, signal a run, \
             retag, and say the connection pings. Its frames are the Terminal service's \
             framing.",
        ),
        Service::Terminal => (
            "Terminal",
            MIN_SUPPORTED_VERSION.to_string(),
            "One attach to a session's pty: the session's output, and the client's typing and \
             size. `workroom attach`, which every pane runs, speaks it.",
        ),
        Service::Vcs => (
            "VCS",
            MIN_VCS_VERSION.to_string(),
            "A workroom's repository, read and written where its files are: Git reads \
             (history, changes, diffs, file contents), `git` runs for writes, and file stats.",
        ),
        Service::File => (
            "File",
            MIN_FILE_VERSION.to_string(),
            "A workroom's files: listing, reading, resolving paths and watching for changes.",
        ),
        Service::Status => (
            "Status",
            "4, retired".to_string(),
            "Retired. Every request is answered `{\"unsupported\": …}` for apps that still ask.",
        ),
        Service::Forward => (
            "Forward",
            MIN_FORWARD_VERSION.to_string(),
            "Port forwarding: one loopback TCP connection on the daemon's machine per stream, or \
             a listener whose connections the client claims.",
        ),
        Service::Layout => (
            "Layout",
            MIN_LAYOUT_VERSION.to_string(),
            "Each remote workroom's tabs and splits, kept on its host so every Mac opens the \
             same ones.",
        ),
        Service::ProgramStatus => (
            "ProgramStatus",
            MIN_PROGRAM_STATUS_VERSION.to_string(),
            "What each session's program reports through OSC 7501 (a coding agent working, \
             done or waiting on you), and how its shell's last long command ended.",
        ),
        Service::TerminalApi => (
            "Terminal API",
            MIN_TERMINAL_API_VERSION.to_string(),
            "The public terminal API. Not internal: see the [terminal API \
             reference](terminal-api.md).",
        ),
    }
}

/// Every frame kind, by its byte.
fn frames() -> Vec<FrameKind> {
    (0..=u8::MAX).filter_map(FrameKind::from_u8).collect()
}

/// A frame's direction, the protocol version it arrived at, its payload and what it does.
fn frame(kind: FrameKind) -> (&'static str, u16, &'static str, &'static str) {
    const TO_DAEMON: &str = "to the daemon";
    const TO_CLIENT: &str = "to the client";
    match kind {
        FrameKind::Attach => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "The 16-byte session id, then NUL-terminated `KEY=VALUE` entries (below).",
            "Attaches to the session, creating it unless `CREATE=0`. Answered `Attached`, then \
             the session's screen and its `Output`, or `Failure`.",
        ),
        FrameKind::Input => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "Bytes.",
            "Typed into the session's pty.",
        ),
        FrameKind::Resize => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "Columns and rows, then the width and height in pixels, each a big-endian `u16`.",
            "The client's window size. The session follows the size of the client that last \
             typed or clicked.",
        ),
        FrameKind::Attached => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "None.",
            "The attach was accepted.",
        ),
        FrameKind::Output => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "Bytes.",
            "What the session's program printed.",
        ),
        FrameKind::Exited => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "The shell's exit code, a big-endian `i32`.",
            "The session ended.",
        ),
        FrameKind::Failure => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "A UTF-8 reason.",
            "A request failed. `no session …` means the session is gone.",
        ),
        FrameKind::List => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "None.",
            "Lists the live sessions. Answered `Sessions`.",
        ),
        FrameKind::Info => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "None.",
            "Reserved: the app's frame decoder knows its byte, and this daemon answers nothing \
             to it.",
        ),
        FrameKind::Kill => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "The 16-byte session id.",
            "Ends the session. Answered `Acknowledged` once its processes are gone.",
        ),
        FrameKind::KillAll => (
            TO_DAEMON,
            MIN_SUPPORTED_VERSION,
            "None.",
            "Ends every session. Answered `Acknowledged`.",
        ),
        FrameKind::HandOff => (
            TO_DAEMON,
            MIN_HANDOFF_VERSION,
            "`force` as one byte, then the absolute path of a binary.",
            "Replaces the daemon's program with that binary in place, keeping every session \
             and its processes. Answered `Acknowledged` with `handing off` or `current`, or \
             `Failure` with why it was refused.",
        ),
        FrameKind::Signal => (
            TO_DAEMON,
            MIN_RUN_VERSION,
            "The 16-byte session id, then one run signal byte (below).",
            "Asks a run session's supervisor to restart, stop or quit its command. Answered \
             `Acknowledged` once sent.",
        ),
        FrameKind::Retag => (
            TO_DAEMON,
            MIN_RETAG_VERSION,
            "The 16-byte session id, then the workroom as UTF-8.",
            "Tags a live session with another workroom. Answered `Acknowledged`.",
        ),
        FrameKind::Pings => (
            TO_DAEMON,
            MIN_PINGS_VERSION,
            "None.",
            "Says the client sends something at least every $s{PING_INTERVAL}, so the daemon \
             may close the connection after $s{SERVICE_DEADLINE} of silence. Answered \
             `Acknowledged`.",
        ),
        FrameKind::Peer => (
            TO_DAEMON,
            MIN_HOST_ATTACH_VERSION,
            "NUL-terminated `KEY=VALUE` entries: the ssh login's environment.",
            "Sent by `relay` alone, right after the greeting, and never answered. Sessions \
             this connection creates from the host's environment are built from it.",
        ),
        FrameKind::Sessions => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "A count, then each session's id, pid, tty, folder, whether it is attached and its \
             metadata.",
            "The answer to `List`.",
        ),
        FrameKind::Acknowledged => (
            TO_CLIENT,
            MIN_SUPPORTED_VERSION,
            "None, or a UTF-8 word.",
            "A control request was done.",
        ),
    }
}

/// What a run signal asks a supervisor to do.
fn run_signal(signal: RunSignal) -> &'static str {
    match signal {
        RunSignal::Restart => "`SIGUSR1`: stop the command and run it again in place.",
        RunSignal::Stop => "`SIGUSR2`: stop the command and keep the pane.",
        RunSignal::Quit => "`SIGTERM`: stop the command, then end the session.",
    }
}

/// One entry an Attach can carry, and what it says.
const ATTACH_ENTRIES: &[(&str, &str)] = &[
    (
        "SHELL",
        "The shell to start, when the attach creates the session.",
    ),
    ("COMMAND", "The command to run in place of a login shell."),
    ("CWD", "The folder it starts in."),
    (
        "RESOURCES",
        "Ghostty's resources folder, whose shell integration the shell is pointed at.",
    ),
    ("COLS", "The client's columns."),
    ("ROWS", "The client's rows."),
    ("XPIXELS", "The client's width in pixels; 0 for unknown."),
    ("YPIXELS", "The client's height in pixels; 0 for unknown."),
    (
        "CREATE",
        "`0`: attach only to a session that exists, never create one. A restored pane sends it.",
    ),
    (
        "HOST",
        "`1`: build the session from the host's own environment and account (a remote pane).",
    ),
    (
        "CLIENT",
        "The client's kind, `pane`, `app` or `cli`, as `sessions --clients` reports it.",
    ),
    (
        "HOSTNAME",
        "The machine the client is on: for a pane, the Mac showing it.",
    ),
    (
        "RESUME_ARG",
        "One word of the tab's resume record's command, in order, sent only with the attach that \
         makes a restored pane's gone session again: the session's login shell runs it. A remote \
         pane sends it with its first attach, `CREATE=0` too: a gone session is then made again \
         with it, once however many clients ask, unless it is a run session or the daemon runs as \
         root, which are refused as before. Only a session that ended with its daemon or host is \
         made again: never one that ended under this daemon, killed or exited, nor, on a daemon \
         that keeps screens (`serve --screens`), one whose last screen it didn't keep. Such an \
         attach is answered as one with no record.",
    ),
    (
        "RESUME_CWD",
        "The folder the resume record's command runs in; a folder that is gone means no resume.",
    ),
    (
        "RESUME_AT",
        "When the resume record was reported, in milliseconds since the Unix epoch.",
    ),
    (
        "ENV:NAME",
        "One variable for the session's environment, the client's own, not the daemon's.",
    ),
];

/// One JSON request a service dispatches: its method (or, for VCS writes, its `kind`), what it
/// takes and answers, and when the app sends it.
struct Request {
    method: &'static str,
    shape: &'static str,
    app: &'static str,
}

/// A JSON service's requests, and where the daemon dispatches them, for the test that holds the
/// two together.
struct JsonService {
    name: &'static str,
    /// What every request and reply looks like.
    wire: &'static str,
    requests: &'static [Request],
    /// The structs the service reads its requests into, each of whose fields a row names.
    request_types: &'static [&'static str],
    /// The daemon's source, the function that dispatches, and each expression it matches the
    /// method on: the test reads every method from those.
    source: &'static str,
    function: Option<&'static str>,
    scrutinees: &'static [&'static str],
}

const SERVICES: &[JsonService] = &[
    JsonService {
        name: "VCS",
        wire: "JSON on the chunked envelope: each payload starts with one byte, `0` for a \
               continuation and `1` for the last, and a reply is at most $size{MAX_RESPONSE}. A read is \
               `{\"version\": 1, \"root\", \"backend\": \"git\", \"method\", …}` with `limit`, \
               `revision`, `path` and `base` as it needs them; a write or a stat names its \
               `kind` instead. A reply is `{\"version\": 1, \"result\": …}` or `{\"version\": 1, \
               \"error\": …}`. The app sends it to the daemon where a workroom's files are: \
               this Mac's for a local workroom, which falls back to the Mac's own Git when that \
               daemon can't answer, and its host's for a remote one.",
        requests: &[
            Request {
                method: "capabilities",
                shape: "→ `{version, reads, exec}`: the read version, how many reads, and the \
                        exec service's version.",
                app: "Before anything else on a connection.",
            },
            Request {
                method: "log",
                shape: "`limit` (at most $n{MAX_HISTORY_LIMIT}) → a page of history.",
                app: "Showing a workroom's history.",
            },
            Request {
                method: "changeset",
                shape: "`revision` → one commit's files and stats.",
                app: "Selecting a commit.",
            },
            Request {
                method: "current_ref",
                shape: "→ the branch and commit checked out.",
                app: "The branch shown for the workroom.",
            },
            Request {
                method: "working_status",
                shape: "→ uncommitted changes.",
                app: "Showing a workroom's changes.",
            },
            Request {
                method: "file_diff",
                shape: "`revision`, `path` → one file's diff in a commit.",
                app: "A file's diff in a commit.",
            },
            Request {
                method: "working_file_diff",
                shape: "`path`, `base: working_copy` → one file's uncommitted diff.",
                app: "A changed file's diff.",
            },
            Request {
                method: "file_content",
                shape: "`revision`, `path` → a file's contents at a commit.",
                app: "Showing a file as it was.",
            },
            Request {
                method: "commit_parent_file_content",
                shape: "`revision`, `path` → the file in the commit's parent.",
                app: "The left side of a commit's diff.",
            },
            Request {
                method: "working_base_file_content",
                shape: "`path`, `base: working_copy` → the file at `HEAD`.",
                app: "The left side of an uncommitted diff.",
            },
            Request {
                method: "exec",
                shape: "`kind: exec`, `executable: git`, `args`, `dir`, `timeout_ms`, and \
                        optional `stdin`, `env` and `host_environment` → `stdout`, `stderr`, \
                        `exit_code`, `timed_out`, `signaled`.",
                app: "Git writes (commit, push, pull and the rest), whose output the app reads \
                      as it would a `git` it ran itself.",
            },
            Request {
                method: "stat",
                shape: "`kind: stat`, `paths` (at most $n{MAX_STAT_PATHS}), `read` → each \
                        path's `exists`, `is_dir`, `modified_at` and, for a file of at most \
                        $size{MAX_STAT_TEXT} in `read`, its `text`.",
                app: "Checking whether paths exist on a host, and reading small files there.",
            },
        ],
        request_types: &["Request", "ExecRequest", "StatRequest"],
        source: VCS_SOURCE,
        function: None,
        scrutinees: &["request.method.as_str()", "value.get(\"kind\")"],
    },
    JsonService {
        name: "File",
        wire: "JSON on the VCS service's chunked envelope: \
               `{\"version\": 1, \"method\", \"root\", …}` with `path`, `symlinks`, `max_bytes`, \
               `known_sha256`, `paths`, `subscription`, `content`, `expected_sha256`, \
               `expect_absent`, `mode`, `to`, `query`, `case_sensitive`, `whole_word`, `regex`, \
               `include_ignored` and `globs` as it needs them. Paths are relative \
               to the repository and resolved where its files are. The app sends it as it sends VCS \
               requests, falling back to reading a local workroom's files itself; saves, file \
               operations and searches have no such fallback. Nightly only: the daemon takes versions 1 to 9 (2 \
               adds `write`, 3 its `expect_absent`, 4 `stat`, 5 the file operations \
               `create_file`, `create_directory`, `rename`, `duplicate` and `delete`, 6 \
               `known_sha256` and `read_configs`, 7 binary file transfers, 8 delta writes and \
               9 `search` and `cancel_search`) and \
               answers each request in the version it was asked in, so an app that knows only 1 \
               still gets 1; a request it can't parse is answered at 1. A request too large for one \
               envelope may come in chunks, as a VCS request does: each payload starts `0x02`, then \
               `1` on the last chunk and `0` before it, up to $size{MAX_REQUEST} in all. \
               A binary transfer appends one NUL byte to the JSON, then the file bytes \
               (`payload: raw`) or one raw LZ4 block (`payload: lz4`). Sizes and SHA-256 \
               hashes refer to the uncompressed bytes.",
        requests: &[
            Request {
                method: "capabilities",
                shape: "→ the service's `version` (the version asked in), `max_read_bytes` and \
                        `max_subscriptions`.",
                app: "Before the first file request on a connection.",
            },
            Request {
                method: "list",
                shape: "`root` → the repository's files, from a fixed `git` listing.",
                app: "Listing a workroom's files.",
            },
            Request {
                method: "list_ignored",
                shape: "Nightly only. `root` → the repository's ignored files, from a fixed `git` \
                        listing in \
                        `list`'s shape, each ignored folder named once with a trailing `/` and \
                        never walked.",
                app: "Listing a workroom's files, beside `list`.",
            },
            Request {
                method: "list_directory",
                shape: "Nightly only. `root`, `path` → `entries`: one level of a folder in the \
                        repository, \
                        each `{name, directory}`, read from disk. A link also has `link`: \
                        `{kind, target}`, where `kind` is `inside` (followed; `target` is the \
                        repository path it leads to, and `directory` says whether that is a \
                        folder), `outside` (out of the repository, or to its root) or `broken`, \
                        whose `target` is the link's own text. A path through a link is read only \
                        when it leads inside the repository; a folder of more than 20,000 \
                        entries is refused.",
                app: "Opening an ignored folder in the Files tree.",
            },
            Request {
                method: "read",
                shape: "`root`, `path`, `max_bytes`, and `symlinks`: \
                        `follow_within_root` (the file viewer: a link is followed only to a \
                        target inside the root), `refuse` (a diff, where a link is its target's \
                        path) or, Nightly only, `follow` (a file tab: a link is followed \
                        anywhere, and a target outside the root reads as unwritable) → one \
                        file's bytes, base64, as `size` and `content`. Nightly only: also \
                        `sha256` (of those bytes, lowercase hex), `mode` (the file's permission \
                        bits), `writable`, and, when it isn't, `unwritable`: `git` (the file is \
                        inside `.git`), `file` (the file isn't writable), `folder` (its folder \
                        isn't, and a save renames into it) or `outside` (a link led outside the \
                        root). Version 6 takes an optional `known_sha256` (lowercase hex). If \
                        the bytes still match, the reply has `unchanged: true` instead of \
                        `content`, with the file's current metadata. Version 7 accepts \
                        `payload: raw` or `payload: lz4` to request a binary body instead of \
                        `content`. The reply names the actual `payload` (possibly `raw` even \
                        when LZ4 was requested). Unchanged replies and errors have no body.",
                app: "Opening or rechecking a file, and reading the files of a diff.",
            },
            Request {
                method: "read_configs",
                shape: "Nightly only. Version 6. `root`, `paths` (1 to $n{MAX_CONFIG_PATHS} \
                        relative paths named .editorconfig) → `contents`, in request order: \
                        each file's bytes in base64, or `null` for a missing or unreadable \
                        file or one larger than $size{MAX_CONFIG_BYTES}. If the batch times \
                        out, `contents` stops at the last completed read and `completed` \
                        gives the number of paths checked. Links are followed \
                        as in a `read` with `follow`.",
                app: "Reading the EditorConfig files that apply to a file tab.",
            },
            Request {
                method: "write",
                shape: "Nightly only. Version 2. `root`, `path`, `content` (base64, at most \
                        $size{MAX_READ_BYTES}) and `expected_sha256` (the `sha256` the file was \
                        read with) → `size`, `sha256` and `mode` of what is now on disk. Replaces \
                        an existing regular file atomically: a temporary file in its folder, \
                        given its permission bits and renamed over it; a link's target is \
                        written and the link kept. A file that no longer hashes to \
                        `expected_sha256` is a `Conflict` error whose text is the hash on disk, \
                        unless it already holds `content`. A path out of the repository or \
                        through `.git` is refused, and a missing file is not created. Version 3 \
                        takes `expect_absent: true` in place of `expected_sha256`: the file is \
                        created, with the permission bits in `mode` (the file's when it was read; \
                        0644 without it), only where none exists, by linking a temporary \
                        file into its folder, so one that appears meanwhile is never replaced. A \
                        file found there is a `Conflict` with its hash, unless it holds `content`; \
                        a missing folder is `NotFound`. Version 7 also accepts a binary body \
                        instead of `content`, with `payload`, `payload_size` and \
                        `payload_sha256` (lowercase hex). Version 8 accepts `payload: delta` \
                        with `expected_sha256`. The body holds 1 to 128 ordered, non-overlapping \
                        replacements in at most 64 KiB. Each starts with three big-endian \
                        unsigned 32-bit integers: start and exclusive end byte offsets in the \
                        original, then the number of replacement bytes that follow. The daemon \
                        checks the original hash and verifies the complete result's size and hash \
                        before replacing the file. From version 7, `WriteSlotBusy` \
                        means the daemon refused the write before starting a worker because \
                        every read and write slot was occupied.",
                app: "Saving a file tab, and saving one whose file was deleted.",
            },
            Request {
                method: "resolve",
                shape: "`root`, `path` → the repository path a path with `..` or links names, \
                        resolved where the files are.",
                app: "Opening a file path clicked in a terminal.",
            },
            Request {
                method: "stat",
                shape: "Nightly only. Version 4. `root`, `path` (relative, `read`'s rule) → \
                        `kind` (`file`, `directory` or `missing`), `size` (a file's bytes, \
                        else null) and `real` (the absolute path it resolves to, else null). \
                        Links are followed wherever they lead; a link to nothing is \
                        `missing`, and anything there that is no folder is a `file`.",
                app: "Telling a folder from a missing path when a path is ⌘-clicked on a host, \
                      asked with the path's own folder as `root`, and opening a link that \
                      leads out of the working tree by where it leads.",
            },
            Request {
                method: "create_file",
                shape: "Nightly only. Version 5. `root`, `path` → `path`: makes an empty file, \
                        permission bits 0644, and any folders missing on the way. Anything \
                        already by that name is an `Exists` error whose text is `path`. A path \
                        out of the repository, through `.git`, or naming the repository itself \
                        is refused; only the folder a path is in is resolved through links, \
                        never its last name, so every file operation acts on a link itself.",
                app: "Making a new file in the Files tree.",
            },
            Request {
                method: "create_directory",
                shape: "Nightly only. Version 5. `root`, `path` → `path`: makes a folder, \
                        permission bits 0755, and any folders missing on the way. Anything \
                        already by that name is an `Exists` error.",
                app: "Making a new folder in the Files tree.",
            },
            Request {
                method: "rename",
                shape: "Nightly only. Version 5. `root`, `path`, `to` → `path` (the new one): \
                        renames without ever replacing; a name already taken is an `Exists` \
                        error whose text is `to`, except a change of case alone on a \
                        filesystem that ignores case. The folder `to` names must exist.",
                app: "Renaming an item in the Files tree.",
            },
            Request {
                method: "duplicate",
                shape: "Nightly only. Version 5. `root`, `path` → `path` of the copy, made beside \
                        the item and named as Finder names a copy: the word copy before the \
                        extension (what follows the last dot that doesn't lead the name; a \
                        folder has none), then copy 2 and on, at the first number free. A \
                        file keeps its permission bits, never set-user-ID or set-group-ID; a \
                        folder is copied whole, a link as a link. The copy is made under a \
                        hidden name and appears at its own name only once it is whole. A FIFO, \
                        socket or device in it is refused, and the partial copy removed.",
                app: "Duplicating an item in the Files tree.",
            },
            Request {
                method: "delete",
                shape: "Nightly only. Version 5. `root`, `path` → `path`: deletes permanently, a \
                        folder with everything in it. A link is deleted, never followed. A \
                        folder that is a mount, or holds one, is refused before anything is \
                        deleted. A folder too big to delete within the app's wait still finishes.",
                app: "Deleting an item in the Files tree.",
            },
            Request {
                method: "watch",
                shape: "`root`, `subscription` → changes, sent on stream 0 until `unwatch`.",
                app: "Refreshing what the app shows of a workroom when its files change.",
            },
            Request {
                method: "unwatch",
                shape: "`subscription` → stops it.",
                app: "Closing what watched.",
            },
            Request {
                method: "search",
                shape: "Nightly only. Version 9. `root`, `subscription`, `query` (1 to 1,024 bytes, \
                        one line), and optional `case_sensitive`, `whole_word`, `regex` (POSIX \
                        extended, as git's `-E`), `include_ignored` and `globs` (up to 32; a \
                        leading `!` excludes, and a glob with no `/` matches at any depth) → \
                        `subscription`. Runs `git grep` over tracked and untracked files, and \
                        ignored ones when asked. Never searches links, submodules, nested \
                        repositories or binary files. Results follow as `search_results` events on \
                        stream 0, then one `search_ended`. At most 5,000 matches, 60 s and 4 \
                        searches per connection. A bad pattern or glob is `InvalidPattern`.",
                app: "Find in Workroom (⇧⌘F).",
            },
            Request {
                method: "cancel_search",
                shape: "Nightly only. Version 9. `subscription` → `subscription`. Ends the search \
                        and its `git`, with no further events. Idempotent.",
                app: "A new query, or closing the box.",
            },
        ],
        request_types: &["Request"],
        source: concat!(
            include_str!("../../vcs/file.rs"),
            "\n",
            include_str!("../../vcs/file/search.rs")
        ),
        function: None,
        scrutinees: &["request.method.as_str()"],
    },
    JsonService {
        name: "Layout",
        wire: "JSON on the chunked envelope. The daemon never parses a layout: it is the app's \
               own JSON, kept as bytes beside `serve --screens`. A daemon with no screens folder \
               keeps none and says so.",
        requests: &[
            Request {
                method: "capabilities",
                shape: "→ `{version, available, maxBlobBytes, maxKeys}`.",
                app: "Before reading a remote workroom's layout.",
            },
            Request {
                method: "get",
                shape: "`key` → `{revision, blob}`; revision 0 and no blob for a key never \
                        written.",
                app: "Opening a remote workroom.",
            },
            Request {
                method: "put",
                shape: "`key`, `expected` (the revision read), `blob` → `{revision}`, or a \
                        `stale` error with the current one.",
                app: "Saving a remote workroom's tabs and splits when they change.",
            },
        ],
        request_types: &[],
        source: include_str!("../../host/layout.rs"),
        function: Some("handle"),
        scrutinees: &["method"],
    },
    JsonService {
        name: "Forward",
        wire: "Each payload is one opcode byte, then a body: `0x01` OPEN (the JSON request, \
               once), `0x02` REPLY (`{\"version\": 1, \"result\" | \"error\"}`), `0x03` DATA \
               (the connection's bytes), `0x04` EOF (a half-close), `0x05` CLOSE (the stream is \
               done; the daemon's is always its last word on it), `0x06` ACCEPTED (a listener \
               has a connection to claim).",
        requests: &[
            Request {
                method: "open",
                shape: "`host` (a loopback address), `port` → `{opened: true}`, then DATA both \
                        ways.",
                app: "A port forwarded from a remote workroom, one stream per connection to \
                      it.",
            },
            Request {
                method: "listen",
                shape: "`port` → a listener on the host's loopback, which sends ACCEPTED per \
                        connection.",
                app: "Forwarding a port from the Mac to the host, such as Git's credential \
                      relay.",
            },
            Request {
                method: "accept",
                shape: "`listener` → claims one waiting connection on a new stream.",
                app: "Each ACCEPTED connection.",
            },
        ],
        request_types: &["Request"],
        source: include_str!("../../host/forward.rs"),
        function: Some("request"),
        scrutinees: &["request.method.as_str()"],
    },
    JsonService {
        name: "ProgramStatus",
        wire: "JSON, one envelope per request, each answered `{\"version\": 1, \"result\" | \
               \"error\"}`. Events go to stream 0, as the next section shows. What programs \
               send is OSC 7501, described in the repository's \
               [docs/program-status.md](https://github.com/joelmoss/workroom/blob/master/docs/program-status.md).",
        requests: &[
            Request {
                method: "subscribe",
                shape: "optional `answers` → `{available: true}`, then the events. A daemon \
                        built without its terminal state answers `available: false`. With \
                        `answers: true` the app answers held requests: while it is subscribed, \
                        every session's coding agent's permission requests are held for it.",
                app: "On every daemon connection, for the tabs' status marks and alerts; with \
                      `answers` while Settings ▸ Labs ▸ Agents is on.",
            },
            Request {
                method: "unsubscribe",
                shape: "→ `{ok: true}`.",
                app: "When the app stops listening.",
            },
            Request {
                method: "seen",
                shape: "`session`, `revision`, optional `states` → drops the `done` and \
                        `error` reports shown as of `revision`.",
                app: "You looked at the pane.",
            },
            Request {
                method: "clear",
                shape: "`session` → drops every report.",
                app: "Clear Status.",
            },
            Request {
                method: "answer",
                shape: "`session`, `held` (the held request's id), `decision` (\"allow\", \
                        \"always\", \"deny\", or {\"option\": <index>} for a question) → \
                        `{ok: true}`, handing the coding agent's hook its decision. The first \
                        answer wins: one for a request no longer held is `stale`, and one the \
                        request doesn't offer (Always allow where the held table's label is \
                        null, an option on a permission or on a question Workroom can't answer, \
                        a plain allow on a question) is `unsupported` and leaves it held.",
                app: "An answer button in the Agents tab, the panel or a notification.",
            },
            Request {
                method: "releaseForTerminal",
                shape: "Nightly only. `session`, `held` → `{ok: true}`. Ends only the named \
                        request without a decision. A request no longer held is `stale`. One \
                        the terminal cannot show is `unsupported` and stays held.",
                app: "The terminal has keyboard focus and the program needs its hook to return \
                      before it can show its own prompt.",
            },
            Request {
                method: "release",
                shape: "`session` →`{ok: true}`; its held request, if any, ends with no \
                        decision, so its program's own prompt asks. `all: true`, with no \
                        `session`, does so for every session on the daemon and drops every \
                        Codex Always allow rule it keeps.",
                app: "Turning Settings ▸ Labs ▸ Agents off sends `all: true`.",
            },
            Request {
                method: "transcripts",
                shape: "Optional `cwd` (one path) or `under` (paths), optional `limit` (200 by \
                        default, at most 1000) → `{transcripts, truncated, pending?}`: Claude Code \
                        and Codex conversations recorded on the daemon's machine, newest first. \
                        The recorded folder must match `cwd` or be at or under a path in `under`. \
                        With neither, all folders match. Each row: `program`, `sessionId`, `cwd`, \
                        `branch`, `model`, `title`, `messages`, `messagesCapped`, `firstPrompt`, \
                        `updatedAt` (ms), `transcriptPath`, `configDir` or `codexHome` for a \
                        nondefault profile, and `resume` `{argv, env}` to run in `cwd`. \
                        Nightly only. Pi and Oh My Pi conversations are included too. For a \
                        nondefault agent folder, `agentDir` and `PI_CODING_AGENT_DIR` in the \
                        resume environment name that folder. A live conversation has `running`: \
                        `{pid, session?}` with the Workroom terminal session it runs in, or `{}` \
                        without a known process. Absent means not known to run. The daemon checks on each \
                        reply and omits `running` if the check takes over 2 s. `truncated` says \
                        older ones may exist. A path matches as given and as it resolves \
                        through symlinks. One scan runs at a time: a request joins its scope's, and \
                        one not done in 20 s gets the rows found so far with `truncated` and \
                        `pending: true` (absent otherwise), and a queued scan no request waits \
                        for any more is dropped; with 8 scans queued it is `busy`. Malformed \
                        fields are `unsupported`, as an \
                        older daemon answers the method.",
                app: "The Agents tab's Ended and Running elsewhere groups. The tab refreshes \
                      every 30 s while open and sooner while it shows Looking… for a pending reply.",
            },
        ],
        request_types: &[],
        source: PROGRAM_STATUS_REQUESTS_SOURCE,
        function: Some("dispatch"),
        scrutinees: &["request.get(\"method\").and_then(Value::as_str)"],
    },
];

/// Who runs each of the daemon's subcommands, and when.
const SUBCOMMANDS: &[(&str, &str)] = &[
    (
        "serve",
        "The app, on the Mac when it first needs a daemon; a host's supervisor, on a host. A \
         hand-off starts the next program as `serve --handoff <table>`.",
    ),
    (
        "attach",
        "Every pane: it is what libghostty forks; with `--dial`, a remote pane's.",
    ),
    (
        "relay",
        "A host driver, on the far side of ssh or a container's exec.",
    ),
    (
        "list",
        "The app's host bootstrap, to check a host's daemon and its sessions.",
    ),
    (
        "program-status",
        "Nobody: it is for a person, to see what the app is told.",
    ),
    (
        "hand-off",
        "The app, to update a running daemon in place, on the Mac and on hosts.",
    ),
    (
        "handoff-check",
        "The daemon handing off, against the binary it would become, before it replaces \
         itself.",
    ),
    (
        "credential",
        "Git, as a local container workroom's credential helper; `credential relay` is set up \
         when the container is.",
    ),
    (
        "run-script",
        "The app, to run a remote workroom's setup and teardown scripts on its host.",
    ),
    (
        "run-supervisor",
        "The daemon: it is what a run session's pty runs around its command.",
    ),
    (
        "resume-launch",
        "The daemon: a resuming session's own shell runs it at its first prompt, through \
         Workroom's zsh or bash hook, as its first job: it runs the program the tab's resume \
         record names, in its folder, and says so when that fails. With `--hook-loaded`, the \
         same shell runs it as the hook loads, before the user's startup files, to report that \
         the hook is there, so the daemon waits for it however late the first prompt comes.",
    ),
    (
        "protocol",
        "The app, to ask a binary which protocol it speaks before using it.",
    ),
];

/// When the app runs each hidden command, by its command path (`hidden_commands`).
const HIDDEN: &[(&str, &str)] = &[
    (
        "add-project",
        "Adding a project, and with `--clone`, cloning one from a URL first.",
    ),
    (
        "agent-hooks",
        "Settings ▸ Labs ▸ Agents and each host's bootstrap. Nightly only. The same install, \
         removal and status check also cover the shared extension for Pi and Oh My Pi.",
    ),
    (
        "claim-provisioned",
        "At launch, moving the remote workrooms a build made into its own config.",
    ),
    ("delete-project", "Removing a project."),
    (
        "hook",
        "The hooks installed in Claude Code and Codex (`claude` or `codex`) through Settings ▸ \
         Labs ▸ Agents. Nightly only. The extension for Pi and Oh My Pi (`pi` or `omp`) also \
         reports events this way.",
    ),
    (
        "host",
        "Storing or clearing a project's or a remote workroom's host descriptor.",
    ),
    (
        "include-archive",
        "Creating a remote workroom: the project's `.worktreeinclude` files, packed to copy over.",
    ),
    (
        "resume-hook",
        "Claude Code's `SessionStart` hook, to report how to resume its conversation (`report`); \
         Settings ▸ Terminal, and each host's bootstrap, to install or remove that hook.",
    ),
    (
        "skill",
        "Settings ▸ AI Agents, and each host's bootstrap, to install or remove the Workroom skill.",
    ),
];

/// The usage text of `workroomd`'s subcommands, as the binary prints it.
fn usage() -> &'static str {
    let start = MAIN.find("\"usage:\n").expect("main.rs's usage text") + "\"usage:\n".len();
    let end = MAIN[start..].find("\n\"\n").expect("the usage text's end") + start;
    &MAIN[start..end]
}

/// The daemon's subcommands, as `cli::route` lists them, and `list`, which is the daemon's with
/// `--socket`.
pub(super) fn daemon_subcommands() -> Vec<String> {
    let start = ROUTE
        .find("const DAEMON_SUBCOMMANDS: &[&str] = &[")
        .expect("cli::route's DAEMON_SUBCOMMANDS");
    let end = ROUTE[start..].find("];").expect("its end") + start;
    let mut names = literals(&ROUTE[start..end]);
    names.push("list".to_string());
    names
}

/// A hidden command's flags, hidden ones included, as a table.
fn flags_table(flags: &[Flag]) -> String {
    if flags.is_empty() {
        return "No flags.\n".to_string();
    }
    let mut text = String::from(
        "| Flag | Takes a value | Required | Usage |\n| ---- | ---- | ---- | ---- |\n",
    );
    for flag in flags {
        text += &format!(
            "| `--{}` | {} | {} | {} |\n",
            flag.name,
            if flag.takes_value { "yes" } else { "" },
            if flag.required { "yes" } else { "" },
            cell(flag.usage)
        );
    }
    text
}

/// Every hidden command, at any depth, by command path (`host`, or a hidden subcommand under a
/// public command): the outermost hidden one of each branch, whose section holds those under it.
fn hidden_commands() -> Vec<(String, &'static Command)> {
    fn walk(command: &'static Command, path: String, out: &mut Vec<(String, &'static Command)>) {
        if command.hidden {
            out.push((path, command));
            return;
        }
        for sub in command.subcommands {
            walk(sub, format!("{path} {}", sub.name), out);
        }
    }
    let mut out = Vec::new();
    for command in COMMANDS {
        walk(command, command.name.to_string(), &mut out);
    }
    out
}

/// The hidden commands no stable release has yet, and the subcommands new to one a stable release
/// has, each by its path: their sections end with `{nightly}`.
const NIGHTLY_HIDDEN: &[&str] = &["hook pi", "hook omp"];

/// A hidden command's section at `path`, with `app` saying when the app runs it, and its
/// subcommands' below it.
fn hidden_section(command: &Command, path: &str, app: &str, sub: bool) -> String {
    let level = if sub { "####" } else { "###" };
    // A command no stable release has yet is marked Nightly, and its subcommands sit inside its
    // mark; a subcommand is marked itself when it is the one that is new.
    let nightly = if NIGHTLY_HIDDEN.contains(&path) {
        " {nightly}"
    } else {
        ""
    };
    let mut text = format!(
        "{level} `workroom {path}`{nightly}\n\n{}.",
        escaped(command.short)
    );
    if !app.is_empty() {
        text += &format!(" The app runs it for: {}", escaped(app));
    }
    text += "\n\n";
    if let Some(long) = command.long {
        text += &escaped(long);
        text += "\n\n";
    }
    // A command only a person may run says so first: under a coding agent its refusal comes
    // before `MacOnly` (#793).
    let says = (!sub)
        .then(|| super::super::needs_the_user::says(command.name))
        .flatten();
    if let Some(says) = &says {
        text += &escaped(says);
        text += "\n\n";
    }
    if !sub && command.mac_only {
        text += if says.is_some() {
            "Otherwise it runs on a Mac only.\n\n"
        } else {
            "Runs on a Mac only.\n\n"
        };
    }
    text += &format!("```text\nworkroom {}\n```\n\n", command.usage);
    // A subcommand that takes its parent's flags lists them; its parent, with none of its own, says
    // so only when it has no subcommands either.
    if !(command.flags.is_empty() && !command.subcommands.is_empty()) {
        text += &flags_table(command.flags);
        text += "\n";
    }
    for each in command.subcommands {
        text += &hidden_section(each, &format!("{path} {}", each.name), "", true);
    }
    text
}

/// The hidden flags of public commands, and their public subcommands', by command path.
fn hidden_flags() -> Vec<(String, &'static Flag)> {
    fn walk(command: &'static Command, path: &str, out: &mut Vec<(String, &'static Flag)>) {
        if command.hidden {
            return;
        }
        for flag in command.flags.iter().filter(|flag| flag.hidden) {
            out.push((path.to_string(), flag));
        }
        for sub in command.subcommands {
            walk(sub, &format!("{path} {}", sub.name), out);
        }
    }
    let mut out = Vec::new();
    for command in COMMANDS {
        walk(command, command.name, &mut out);
    }
    out
}

/// One kind of event a service sends on stream 0, and what each of its fields says. Its fields
/// are read from the code that writes it (`read`), and each needs a line here.
struct StreamEvent {
    /// Its section's heading.
    heading: &'static str,
    says: &'static str,
    read: fn() -> Vec<String>,
    fields: &'static [(&'static str, &'static str)],
}

const STREAM_EVENTS: &[StreamEvent] = &[
    StreamEvent {
        heading: "ProgramStatus `status`",
        says: "A session's records, as they are now: one per session in the snapshot that \
               follows `subscribe`, then one each time they change.",
        read: || struct_fields(PROGRAM_STATUS_SOURCE, "StatusEvent"),
        fields: &[
            ("event", "`status`."),
            ("boot", "Names the daemon's numbering of these events."),
            ("session", "The session's id."),
            (
                "revision",
                "The session's revision of its records, which `seen` names.",
            ),
            (
                "reporting",
                "Whether a program run in the session is reporting now, until its prompt, a \
                 reset or its end.",
            ),
            ("records", "Its records, each as the next table says."),
            (
                "run",
                "Only on a run session: what its supervisor last wrote, such as `running` or \
                 `exited 3`.",
            ),
            (
                "resume",
                "The session's resume record whole, as the next-but-one table says, or null for \
                 none. The app saves it in the tab's saved-layout entry. A daemon that predates \
                 resume records leaves it out, which says nothing about the tab's record.",
            ),
            (
                "resumeStarted",
                "`true`, sent only then and in every event after: the program the session was \
                 started to resume has started, its helper's report of the record accepted, so \
                 the pane says it resumed. Left out of a session that resumes nothing, or whose \
                 resume the daemon declined (`resumeDeclined`). A hand-off's next program doesn't \
                 carry it.",
            ),
            (
                "resumeDeclined",
                "`true`, sent only then and in every event after: the daemon declined the resume \
                 the session was started for, so the pane says it got a new shell and the tab \
                 forgets the record. Sent from the session's first event when the record's folder \
                 is gone or its shell has no Workroom hook (only zsh and bash have one); else, for \
                 a shell that never said the hook loaded in it (one that skipped `.zshenv` or \
                 `ENV`), at its first OSC 133 prompt when its helper had not reported, or 30 s \
                 after the session started for a shell whose prompt sends no OSC 133. A shell \
                 whose hook loaded is waited for as long as it runs, so a hook its startup files \
                 keep from running is never declined. The daemon claims the unused launch file first, so \
                 nothing starts the program later, and the record it seeded goes with it. A \
                 hand-off's next program doesn't carry it.",
            ),
            (
                "resumeFailed",
                "`true`, sent only then and in every event after: the program the session was \
                 started to resume could not start, or exited with an error within 5 s of \
                 starting, so the pane says it couldn't be resumed. It can come with \
                 `resumeStarted` or, for a program that never started, without it. A hand-off's \
                 next program doesn't carry it.",
            ),
            (
                "changedAt",
                "When the session's state last changed, in milliseconds since the Unix epoch: a \
                 record's state, a record appearing or going, the command result, or a held \
                 request starting or ending. A message or progress alone doesn't change it. 0 until the first change. Carried by a \
                 hand-off.",
            ),
            (
                "agent",
                "The coding agent's latest hook report, as the agent table below describes, or \
                 null until the first report. Experimental, behind Settings ▸ Labs. Carried by \
                 a hand-off.",
            ),
            (
                "held",
                "The coding agent's permission request Workroom holds for an answer, as the \
                 held table below says, or null for none. While one is held the session needs \
                 the user, whatever its records say. Experimental, behind Settings ▸ Labs. \
                 Never carried by a hand-off.",
            ),
            (
                "backgroundWork",
                "Sent only while there is some: the background work (a shell run in \
                 the background, a background subagent) that Claude Code's finished turn left \
                 running, which will wake it with a turn of its own. Each entry has `id`, `kind` \
                 (`shell` or `subagent`), `description`, `since` (when the turn finished, in \
                 milliseconds since the Unix epoch) and `tracked` (whether the daemon follows it to \
                 its end; false when Claude Code reports no record of it). From a Claude Code \
                 `Stop` hook that names background work until its next turn starts, its root \
                 record's `working` is sent as `done` (`idle` once the app has seen it) and each \
                 task's own `working` record is left out of `records`. \
                 Experimental, behind Settings ▸ Labs. Carried by a hand-off.",
            ),
            (
                "now",
                "The daemon's wall clock when the event was made, in milliseconds since the \
                 Unix epoch: what the app measures `changedAt` and the agent's times against, \
                 since a host's clock need not agree with the Mac's. Always the event's last \
                 field.",
            ),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `status` records",
        says: "One record of a `status` event's `records`: what one program said through OSC \
               7501, or how the shell's last long command ended.",
        read: || struct_fields(PROGRAM_STATUS_SOURCE, "WireRecord"),
        fields: &[
            (
                "id",
                "The record's id, as the program gave it; empty for its main one.",
            ),
            ("state", "`idle`, `working`, `done`, `blocked` or `error`."),
            (
                "kind",
                "What a blocked program needs: `none`, `permission`, `question` or `auth`.",
            ),
            ("progress", "Its progress in percent, or -1 for none."),
            ("app", "The program, such as `claude-code`."),
            ("title", "Its title."),
            ("message", "Its message."),
            (
                "episode",
                "Which time this record blocked, counted across the session; 0 until it first \
                 does.",
            ),
            ("notify", "Whether the app may alert for it."),
            (
                "changedAt",
                "When its state last changed, in milliseconds since the Unix epoch: a report in \
                 the state it was already in keeps it. 0 for not known, from a daemon that \
                 predates it, until the session's next change.",
            ),
            (
                "exitCode",
                "Only on the shell command's record: the command's exit code.",
            ),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `status` agent",
        says: "A `status` event's `agent` adds detail to the program's own records. Workroom's \
               hooks for Claude Code and Codex report through `workroom hook` and the terminal \
               API's `session.hook`. Nightly only. The extension for Pi and Oh My Pi reports \
               through the same API. The daemon \
               follows the session's outermost conversation: another conversation's reports (a \
               `claude -p` or `codex exec` the agent runs through its shell) are ignored until \
               the kept one ends (`SessionEnd`), its program exits, or the shell's prompt comes \
               back; then a new conversation (another `session_id` or program, or a start after \
               an end) starts it afresh, as does the kept program moving to another \
               conversation (`/clear`, `/new`, `/resume`). A report that changes nothing but \
               `reportedAt` sends no event. Texts are made safe as a record's message is.",
        read: || struct_fields(AGENT_SOURCE, "Agent"),
        fields: &[
            (
                "program",
                "`claude` or `codex`. Nightly only. Pi reports `pi` and Oh My Pi reports `omp`.",
            ),
            (
                "sessionId",
                "The program's own id for the conversation. Nightly only. Pi and Oh My Pi \
                 report an empty string until they save the conversation.",
            ),
            (
                "transcriptPath",
                "Where the program writes the conversation's transcript; null from Codex. \
                 Nightly only. Also null for unsaved Pi and Oh My Pi conversations.",
            ),
            (
                "cwd",
                "The folder the program runs in, as its latest report said, or null: where the \
                 app resumes the conversation once its terminal has ended.",
            ),
            (
                "title",
                "The conversation's title (Claude Code's `session_title`), or null.",
            ),
            (
                "prompt",
                "The last prompt submitted, cut to 512 bytes, or null.",
            ),
            (
                "tool",
                "The tool the agent is running, or null: `{name, summary, at}`, `summary` one \
                 line (the `Bash` command, a search's pattern, an edit's or read's path, a \
                 fetch's URL, else the tool's name), `at` when it started in milliseconds since \
                 the Unix epoch. Set by `PreToolUse`, cleared by its `PostToolUse` or \
                 `PostToolUseFailure` and by `Stop`.",
            ),
            (
                "subagents",
                "The subagents running, oldest first, at most 32: `{id, type, tool?}`, `tool` as \
                 the agent's own. `SubagentStart` adds one, `SubagentStop` removes it.",
            ),
            (
                "todos",
                "The session's todo list, or null until a todo tool keeps one: `{items: [{id?, \
                 subject, status, activeForm?}]}`, at most 100, from `TaskCreate` and \
                 `TaskUpdate` (with `id`), or `TodoWrite`, which replaces it whole.",
            ),
            (
                "reportedAt",
                "When the last report arrived, in milliseconds since the Unix epoch, as of the \
                 last one that changed anything else: one that changes only this sends no \
                 event.",
            ),
            ("ended", "Whether the conversation ended (`SessionEnd`)."),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `status` held",
        says: "A `status` event's `held` is the permission request or question a \
               `PermissionRequest` hook asked Workroom to hold through `session.hold`. \
               Nightly only. The Oh My Pi extension can also hold an approval. \
               `answer` returns a decision to the hook. A hold ends without a decision \
               when the terminal answers it (program status leaves `blocked`, or the tool's \
               `PostToolUse` or `PostToolUseFailure` arrives), a newer request replaces it, its \
               hook goes, no app is left to answer, `release`, or its deadline. Texts are made \
               safe as a record's message is.",
        read: || struct_fields(HOLD_SOURCE, "WireHeld"),
        fields: &[
            (
                "id",
                "Names this request, for `answer`; random, so one from before a hand-off never \
                 answers the next.",
            ),
            (
                "program",
                "`claude` or `codex`. Nightly only. Oh My Pi approvals use `omp`.",
            ),
            (
                "sessionId",
                "The conversation that asked (its `session_id`), or null when it named none. It \
                 can be another than `agent`'s: a nested run (a `claude -p` or `codex exec` the \
                 agent runs through its shell) asks in the same session, and its request is held \
                 and answered all the same.",
            ),
            (
                "tool",
                "The tool's name, such as `Bash` or `AskUserQuestion`.",
            ),
            (
                "summary",
                "One line: the tool's summary, as the agent table's, or the question. Nightly \
                 only. Oh My Pi supplies the short text of its approval dialog.",
            ),
            (
                "kind",
                "`permission`, or `question` for Claude Code's AskUserQuestion.",
            ),
            (
                "options",
                "A question's options, `[{label, description?}]`, which `{option: <index>}` \
                 answers; for several questions, the first one's. Empty for a permission.",
            ),
            (
                "answerable",
                "Whether Workroom can answer it: false for several questions or a multiple \
                 choice, which only the terminal answers.",
            ),
            (
                "releaseOnFocus",
                "Nightly only. Present and true when the focused terminal should send \
                 `releaseForTerminal` to show the program's prompt.",
            ),
            (
                "alwaysLabel",
                "What the Always allow button says, or null when it isn't offered: `Always \
                 allow` for Claude Code's rules and for Codex, `Allow all edits` for Claude \
                 Code's switch to accepting edits. It allows for this session only. Nightly only. \
                 Oh My Pi offers `Always allow` when its dialog lets you approve a tool for \
                 the session.",
            ),
            (
                "alwaysScope",
                "What Always allow covers beyond this request, for the app to show with the \
                 button, or null when it covers exactly this request (a Claude Code `Bash` rule \
                 that is the command itself, or any Codex rule). Otherwise Claude Code's rules as \
                 it writes them, joined with \", \" (such as `Bash(git commit:*)` or \
                 `WebFetch(domain:example.com)`), or `every edit this session` for Allow all \
                 edits, with `; access to <directories>` when it adds any. Rules past 2 KiB are \
                 counted (`, and 2 more`), never left out unsaid. Nightly only. Oh My Pi uses \
                 its label for approving the tool for the session without the leading verb \
                 (for example, `bash for this session`).",
            ),
            (
                "detail",
                "The request's full text, `{text, truncated}`, or null when the summary says it \
                 all (a question): a shell command whole; an edit's path, then what it replaces \
                 and with what; a write's path, then its content; an `apply_patch` patch; any \
                 other tool's input as indented JSON. Line breaks are kept. The text is cut at \
                 16 KiB on a character boundary, `truncated` saying so. Nightly only. Oh My Pi \
                 supplies its approval dialog's text: the tool, why it asks and the call's details.",
            ),
            (
                "at",
                "When the hold started, in milliseconds since the Unix epoch.",
            ),
            (
                "deadline",
                "When it gives up with no decision, in milliseconds since the Unix epoch.",
            ),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `status` resume",
        says: "A `status` event's `resume`: how the session's program last said, over OSC 7577, \
               it should be started again (ADR 0082). Only here: its arguments can hold secrets, \
               so the terminal API lists a record without them.",
        read: || struct_fields(PROGRAM_STATUS_SOURCE, "WireResume"),
        fields: &[
            ("argv", "The command, as the program reported it."),
            (
                "cwd",
                "Where it starts: the folder it reported, else its own when it reported; null \
                 when neither is known.",
            ),
            (
                "reportedAt",
                "When it reported, in milliseconds since the Unix epoch.",
            ),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `snapshot-complete`",
        says: "The snapshot's end. Live `status` events follow.",
        read: || struct_fields(PROGRAM_STATUS_SOURCE, "SnapshotComplete"),
        fields: &[
            ("event", "`snapshot-complete`."),
            ("boot", "As `status` gives it."),
            ("sessions", "The ids of the snapshot's sessions."),
        ],
    },
    StreamEvent {
        heading: "ProgramStatus `ended`",
        says: "A session ended, and its records with it.",
        read: || struct_fields(PROGRAM_STATUS_SOURCE, "EndedEvent"),
        fields: &[
            ("event", "`ended`."),
            ("boot", "As `status` gives it."),
            ("session", "The session's id."),
        ],
    },
    StreamEvent {
        heading: "File `changed`",
        says: "Files under a watched root changed.",
        read: || json_keys(WATCH_SOURCE, "\"event\": \"changed\""),
        fields: &[
            ("event", "`changed`."),
            ("subscription", "The `watch` it belongs to."),
            ("paths", "The absolute paths that changed."),
            (
                "overflow",
                "Whether more changed than were listed, so the app reads everything again.",
            ),
        ],
    },
    StreamEvent {
        heading: "File `ended`",
        says: "A watch ended without an `unwatch`.",
        read: || json_keys(WATCH_SOURCE, "\"event\": \"ended\""),
        fields: &[
            ("event", "`ended`."),
            ("subscription", "The `watch` that ended."),
            ("reason", "Why, such as `root_removed`."),
        ],
    },
    StreamEvent {
        heading: "File `search_results` {nightly}",
        says: "A batch of matching lines, grouped by file.",
        read: || struct_fields(SEARCH_SOURCE, "SearchResults"),
        fields: &[
            ("event", "`search_results`."),
            ("subscription", "The `search` it belongs to."),
            (
                "files",
                "Nightly only. Each `{path, matches}`. A match is `{line, column` (1-based UTF-16, or null)`, \
                 length` (the first match's UTF-16 length, or null)`, text` (at most 240 bytes \
                 of the line around the match)`, ranges` (`[start, end)` UTF-16 offsets in \
                 `text`)`, cut_start, cut_end}`. A file's matches may continue in the next event.",
            ),
        ],
    },
    StreamEvent {
        heading: "File `search_ended` {nightly}",
        says: "The search finished without a `cancel_search`.",
        read: || struct_fields(SEARCH_SOURCE, "SearchEnded"),
        fields: &[
            ("event", "`search_ended`."),
            ("subscription", "The `search` that ended."),
            ("reason", "`done`, `truncated`, `timed_out` or `failed`."),
            (
                "message",
                "The error when the search failed, otherwise null.",
            ),
        ],
    },
];

/// A `##` section's heading, and the line every section of this page starts with.
fn section(title: &str) -> String {
    format!("## {title}\n\n*{UNSTABLE}*\n\n")
}

/// The whole page.
pub(super) fn page() -> String {
    let mut text = front_matter(
        "Internal APIs",
        "The daemon services, frames, subcommands and hidden commands the Workroom app uses \
         beyond the terminal API, documented for anyone who finds them useful, with no promise \
         that they stay the same.",
    );
    text += "> [!WARNING]\n\
             > These are what the Workroom app uses to talk to its daemons and its CLI. They are \
             documented for anyone who finds them useful, but they are not covered by the \
             terminal API's compatibility promise, and may change in any release, without \
             notice. For anything a script or a coding agent relies on, use the [terminal \
             API](terminal-api.md), which only ever adds.\n\n\
             To notice a change, compare the protocol version and the version you built \
             against: `workroom protocol` prints the protocol that `workroom` binary speaks (a \
             daemon says its own in its greeting, below), and `workroom version` prints its \
             version. Compare the terminal API's `revision` too, which `workroom api describe` \
             shows. This page is generated from the `workroom` binary's source, so it describes \
             the build it came with.\n\n";

    text += &section("The socket");
    text += "Every daemon listens on one Unix socket. On the Mac, it is the one the app starts in \
             its Application Support folder (`<bundle>/sessions/workroomd`), or, when that path \
             is too long for a socket's name, in a folder of its own under `/tmp` \
             (`/tmp/workroom-<uid>-<bundle>`). On a host, it is the one its supervisor starts. A \
             Workroom terminal names it in `WORKROOM_DAEMON`. The socket is the only security \
             boundary: anything that can reach it can do what its user can.\n\n\
             Both sides first send a greeting, then every message is an envelope that names its \
             service and stream:\n\n\
             ```text\n\
             Hello:     \"WRA1\" | protocol_version: u16 | build_len: u8 | build: [u8]\n\
             Envelope:  service: u8 | stream: u32 | length: u32 | payload: [u8]\n\
             ```\n\n";
    text += &render(
        "Integers are big-endian, and a payload is at most $size{MAX_ENVELOPE_PAYLOAD}. Both \
         sides speak the lower of their two versions, and a client checks the daemon's own \
         version before it uses a service that arrived later, since an older daemon drops what \
         it doesn't know. This build speaks protocol $n{PROTOCOL_VERSION}. Each request opens a \
         stream of its own; a service's events, where it has any, come on stream 0.\n\n",
    );
    text += &section("Services");
    text += "| Byte | Service | Since protocol | What it is for |\n\
             | ---- | ------- | -------------- | -------------- |\n";
    for each in services() {
        let (name, since, what) = service(each);
        text += &format!(
            "| `{:#04x}` | {name} | {since} | {} |\n",
            each as u8,
            cell(what)
        );
    }

    text += "\n";
    text += &section("Terminal and Control frames");
    text += &render(
        "The Terminal and Control services carry frames: one byte of kind, a big-endian \
             `u32` length, then the payload, at most $size{MAX_PAYLOAD_SIZE}. A pane's `workroom attach` sends \
             `Attach` and then the user's typing and size; the app's own connection to each \
             daemon sends the Control frames, to list the sessions it shows as detached, close \
             one, hand the daemon off to a newer build, restart or stop a Run tab, and move a \
             session to another workroom.\n\n\
             | Byte | Frame | Direction | Since protocol | Payload | What it does |\n\
             | ---- | ----- | --------- | -------------- | ------- | ------------ |\n",
    );
    for kind in frames() {
        let (direction, since, payload, what) = frame(kind);
        text += &format!(
            "| `{:#04x}` | `{kind:?}` | {direction} | {since} | {} | {} |\n",
            kind as u8,
            cell(payload),
            cell(&render(what))
        );
    }
    text += "\n### Attach entries\n\n| Entry | What it says |\n| ----- | ------------ |\n";
    for (entry, what) in ATTACH_ENTRIES {
        text += &format!("| `{entry}` | {} |\n", cell(what));
    }
    text += "\n### Run signals\n\nThe byte a `Signal` frame carries.\n\n\
             | Byte | What it asks |\n| ---- | ------------ |\n";
    for signal in (0..=u8::MAX).filter_map(RunSignal::from_u8) {
        text += &format!("| `{}` | {} |\n", signal as u8, cell(run_signal(signal)));
    }

    text += "\n";
    text += &section("JSON services");
    for each in SERVICES {
        text += &format!("### {}\n\n{}\n\n", each.name, escaped(&render(each.wire)));
        text += "| Request | Takes and answers | When the app sends it |\n\
                 | ------- | ----------------- | --------------------- |\n";
        for request in each.requests {
            text += &format!(
                "| `{}` | {} | {} |\n",
                request.method,
                cell(&render(request.shape)),
                cell(request.app)
            );
        }
        text += "\n";
    }
    text += &section("Events on stream 0");
    text += "The ProgramStatus service sends its events to every subscribed connection, and the \
             File service sends changes for its watches and results for its searches. \
             Each table lists an event's fields as the \
             daemon writes them.\n\n";
    for each in STREAM_EVENTS {
        text += &format!(
            "### {}\n\n{}\n\n| Field | What it says |\n| ----- | ------------ |\n",
            each.heading,
            escaped(each.says)
        );
        for field in (each.read)() {
            let says = each
                .fields
                .iter()
                .find(|(name, _)| *name == field)
                .map(|(_, says)| *says)
                .unwrap_or_else(|| {
                    panic!(
                        "{} has a field `{field}` STREAM_EVENTS doesn't describe",
                        each.heading
                    )
                });
            text += &format!("| `{field}` | {} |\n", cell(says));
        }
        text += "\n";
    }
    text += "### The terminal API, as the app uses it\n\n\
             The app makes one subscription to each daemon's [terminal API](terminal-api.md): \
             `events.subscribe` with `all: true` for `session.input` (the typing marker on a pane \
             another session types into), `session.created` and `session.ended` (what `workroom \
             new` and `workroom close` ask of the app) and `session.labelled` (tab names), and \
             `events.unsubscribe` when it stops listening. It calls `session.label` when you \
             rename a tab, and `api.describe` to learn which event types an older daemon has. \
             Those are public, and described there.\n\n";

    text += &section("The daemon's subcommands");
    text += "The same binary is the daemon. These subcommands are its own, never the CLI's \
             commands, and `list` is the daemon's only with `--socket`. On a host the binary is \
             installed as `workroomd`, the name this text uses:\n\n";
    text += &format!("```text\n{}\n```\n\n", usage());
    text += "A hand-off starts the daemon's next program in place as `serve --socket <path> \
             --handoff <table>`, the table naming the sessions it takes over; nothing else passes \
             `--handoff`.\n\n";
    text += "| Subcommand | Who runs it |\n| ---------- | ----------- |\n";
    for (name, app) in SUBCOMMANDS {
        text += &format!("| `{name}` | {} |\n", cell(app));
    }

    text += "\n";
    text += &section("Hidden commands");
    text += "The CLI has commands that `workroom --help` doesn't list, because the app runs \
             them, not people. They take `--json` and keep the [JSON output \
             contract](json-output.md) like every other command, and their kinds are in its \
             tables. Shell completion runs one more, `workroom __complete ARGS… WORD` (and \
             `__completeNoDesc`), which prints what to complete.\n\n";
    for (path, command) in hidden_commands() {
        let app = HIDDEN
            .iter()
            .find(|(name, _)| *name == path)
            .map_or("", |(_, app)| *app);
        text += &hidden_section(command, &path, app, false);
    }
    text += &section("Hidden flags");
    text += "Flags of public commands that `--help` doesn't list, because the app passes them.\n\n\
             | Command | Flag | Takes a value | Usage |\n| ------- | ---- | ---- | ----- |\n";
    for (path, flag) in hidden_flags() {
        text += &format!(
            "| `workroom {path}` | `--{}` | {} | {} |\n",
            flag.name,
            if flag.takes_value { "yes" } else { "" },
            cell(flag.usage)
        );
    }
    text
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::super::source::{arm_methods, function, match_blocks};
    use super::*;

    /// Every method a service dispatches, read from its source: each match on the method, and
    /// each comparison of the method with a name.
    fn dispatched(each: &JsonService) -> BTreeSet<String> {
        let source = match each.function {
            Some(name) => function(each.source, name),
            None => each.source,
        };
        let mut methods = BTreeSet::new();
        for scrutinee in each.scrutinees {
            let blocks = match_blocks(source, scrutinee);
            assert!(
                !blocks.is_empty(),
                "{}: no `match {scrutinee}` to read its requests from",
                each.name
            );
            for block in blocks {
                methods.extend(arm_methods(block));
            }
        }
        let comparison = regex::Regex::new(r#"method\s*==\s*(?:Some\()?"([a-z_]+)""#).unwrap();
        for found in comparison.captures_iter(source) {
            methods.insert(found[1].to_string());
        }
        methods
    }

    /// The coverage test: every request each JSON service dispatches is on the page, and every
    /// request on the page is one it dispatches, so a new one can't go undocumented.
    #[test]
    fn every_request_the_daemon_dispatches_is_documented() {
        for each in SERVICES {
            let documented: BTreeSet<String> = each
                .requests
                .iter()
                .map(|request| request.method.to_string())
                .collect();
            assert_eq!(
                dispatched(each),
                documented,
                "the {} service's requests (left, read from its source) and the internal APIs \
                 page's (right) differ: document the new one in `docs::internal::SERVICES`",
                each.name
            );
        }
    }

    /// How each service's requests are documented. A match with no wildcard, so a new service
    /// can't be added without saying where its requests are.
    enum Covered {
        /// The Terminal and Control frames, from `FrameKind`.
        Frames,
        /// A JSON service, by its name in [`SERVICES`].
        Json(&'static str),
        /// Retired: it answers every request alike.
        Retired,
        /// The terminal API, on its own page.
        Public,
    }

    fn covered(service: Service) -> Covered {
        match service {
            Service::Control | Service::Terminal => Covered::Frames,
            Service::Vcs => Covered::Json("VCS"),
            Service::File => Covered::Json("File"),
            Service::Status => Covered::Retired,
            Service::Forward => Covered::Json("Forward"),
            Service::Layout => Covered::Json("Layout"),
            Service::ProgramStatus => Covered::Json("ProgramStatus"),
            Service::TerminalApi => Covered::Public,
        }
    }

    /// Every service's requests are on a page: each JSON service has its rows in [`SERVICES`],
    /// and every entry there is one.
    #[test]
    fn every_services_requests_are_documented() {
        let mut json: Vec<&str> = Vec::new();
        for each in services() {
            match covered(each) {
                Covered::Json(name) => json.push(name),
                Covered::Frames => assert!(!frames().is_empty()),
                Covered::Retired | Covered::Public => {}
            }
        }
        let mut documented: Vec<&str> = SERVICES.iter().map(|each| each.name).collect();
        json.sort_unstable();
        documented.sort_unstable();
        assert_eq!(json, documented);
    }

    /// Every entry an Attach is read for is documented, and only those.
    #[test]
    fn every_attach_entry_is_documented() {
        let decode = function(TERMINAL_PAYLOADS, "decode");
        let keys = regex::Regex::new(r#"b"([A-Z0-9_]+)" =>"#).unwrap();
        let mut read: BTreeSet<String> = keys
            .captures_iter(decode)
            .map(|found| found[1].to_string())
            .collect();
        assert!(decode.contains("strip_prefix(b\"ENV:\")"));
        read.insert("ENV:NAME".to_string());
        let documented: BTreeSet<String> = ATTACH_ENTRIES
            .iter()
            .map(|(key, _)| key.to_string())
            .collect();
        assert_eq!(read, documented);
    }

    /// Every service and frame is a row, from its enum, and the services' and frames' bytes are
    /// the ones the wire uses.
    #[test]
    fn every_service_and_frame_is_a_row() {
        let page = page();
        assert_eq!(services().len(), 9);
        for each in services() {
            assert!(page.contains(&format!("| `{:#04x}` | {} |", each as u8, service(each).0)));
        }
        for kind in frames() {
            assert!(page.contains(&format!("| `{:#04x}` | `{kind:?}` |", kind as u8)));
        }
        assert!(page.contains("| `0x08` | Terminal API |"));
        assert!(page.contains("| `0x25` | `HandOff` |"));
    }

    /// Every one of the daemon's subcommands is in the usage text and has a row, and every row is
    /// one of them.
    #[test]
    fn every_daemon_subcommand_is_documented() {
        let names: BTreeSet<String> = daemon_subcommands().into_iter().collect();
        assert!(names.contains("serve") && names.contains("hand-off"));
        let usage = format!("\n{}\n", usage());
        for name in &names {
            assert!(
                usage.contains(&format!("\n  workroomd {name} "))
                    || usage.contains(&format!("\n  workroomd {name}\n")),
                "{name} isn't in main.rs's usage text"
            );
        }
        let documented: BTreeSet<String> = SUBCOMMANDS
            .iter()
            .map(|(name, _)| name.to_string())
            .collect();
        assert_eq!(names, documented);
    }

    /// Every hidden command has a section, with its subcommands and every flag, and says when the
    /// app runs it; every hidden flag of a public command has a row.
    #[test]
    fn every_hidden_command_and_flag_is_documented() {
        // Every command and subcommand the table holds that is hidden, or under a hidden one,
        // walked here on its own rather than through `hidden_commands`.
        fn walk(command: &Command, path: String, hidden: bool, out: &mut Vec<String>) {
            let hidden = hidden || command.hidden;
            if hidden {
                out.push(path.clone());
            }
            for sub in command.subcommands {
                walk(sub, format!("{path} {}", sub.name), hidden, out);
            }
        }
        let page = page();
        let mut every = Vec::new();
        for command in COMMANDS {
            walk(command, command.name.to_string(), false, &mut every);
        }
        for path in &every {
            assert!(
                page.contains(&format!("### `workroom {path}`\n"))
                    || page.contains(&format!("### `workroom {path}` {{nightly}}\n")),
                "the hidden `workroom {path}` has no section"
            );
        }
        let outermost: BTreeSet<String> = hidden_commands()
            .into_iter()
            .map(|(path, _)| path)
            .collect();
        for name in [
            "add-project",
            "agent-hooks",
            "delete-project",
            "hook",
            "host",
            "include-archive",
            "resume-hook",
            "skill",
        ] {
            assert!(outermost.contains(name), "{name}");
        }
        let documented: BTreeSet<String> =
            HIDDEN.iter().map(|(name, _)| name.to_string()).collect();
        assert_eq!(
            outermost, documented,
            "HIDDEN must say when the app runs each one"
        );
        for (_, command) in hidden_commands() {
            for flag in command
                .flags
                .iter()
                .chain(command.subcommands.iter().flat_map(|sub| sub.flags))
            {
                assert!(
                    page.contains(&format!("| `--{}` |", flag.name)),
                    "{}",
                    flag.name
                );
            }
        }
        let flags = hidden_flags();
        assert!(!flags.is_empty());
        for (path, flag) in flags {
            assert!(page.contains(&format!("| `workroom {path}` | `--{}` |", flag.name)));
        }
    }

    #[test]
    fn the_page_says_it_promises_nothing() {
        let page = page();
        assert!(page.contains(HEADER));
        assert!(!page.contains("\nnightly: true\n"));
        assert!(page.contains("not covered by the terminal API's compatibility promise"));
        assert!(page.contains("may change in any release"));
    }

    /// Every `##` section starts with the line saying it is internal, so a reader who lands on
    /// one by its anchor (`json-output.md` links `#hidden-commands`) reads it first.
    #[test]
    fn every_section_says_it_is_internal() {
        let page = page();
        let sections: Vec<&str> = page.split("\n## ").skip(1).collect();
        assert!(sections.len() >= 8);
        for each in sections {
            let (heading, body) = each.split_once('\n').expect("a heading line");
            assert!(
                body.starts_with(&format!("\n*{UNSTABLE}*\n")),
                "## {heading} doesn't start with the internal line"
            );
        }
    }

    /// The words a row quotes (in code spans) are names its service's source has: a key or a
    /// string it writes or reads, a field of the types it reads requests into, or a variant (as
    /// `follow_within_root` is `FollowWithinRoot`). And every field of those types is quoted by
    /// some row or by the service's wire line, so none goes undescribed.
    #[test]
    fn every_name_a_row_quotes_is_in_its_services_source() {
        let span = regex::Regex::new(r"`([^`]*)`").unwrap();
        let word = regex::Regex::new(r"\b([a-z][A-Za-z0-9_]*)\b").unwrap();
        for each in SERVICES {
            let mut fields: Vec<String> = Vec::new();
            for name in each.request_types {
                fields.extend(struct_fields(each.source, name));
            }
            let known = |name: &str| {
                let camel: String = name
                    .split('_')
                    .map(|part| {
                        let mut chars = part.chars();
                        chars.next().map_or(String::new(), |first| {
                            first.to_ascii_uppercase().to_string() + chars.as_str()
                        })
                    })
                    .collect();
                ["true", "false", "null"].contains(&name)
                    || fields.iter().any(|field| field == name)
                    || each.source.contains(&format!("\"{name}\""))
                    || regex::Regex::new(&format!(r"\b{camel}\b"))
                        .unwrap()
                        .is_match(each.source)
            };
            let mut quoted: BTreeSet<String> = BTreeSet::new();
            for text in each
                .requests
                .iter()
                .map(|request| request.shape)
                .chain([each.wire])
            {
                for code in span.captures_iter(&render(text)) {
                    for name in word.captures_iter(&code[1]) {
                        quoted.insert(name[1].to_string());
                    }
                }
            }
            for request in each.requests {
                for code in span.captures_iter(&render(request.shape)) {
                    for name in word.captures_iter(&code[1]) {
                        assert!(
                            known(&name[1]),
                            "the {} service's `{}` row quotes `{}`, which its source doesn't have",
                            each.name,
                            request.method,
                            &name[1]
                        );
                    }
                }
            }
            for field in fields {
                if [
                    "version",
                    "method",
                    "kind",
                    "backend",
                    "shared_root",
                    "barrier_root",
                ]
                .contains(&field.as_str())
                {
                    continue;
                }
                assert!(
                    quoted.contains(&field),
                    "the {} service reads `{field}`, which no row describes",
                    each.name
                );
            }
        }
    }

    /// Every event on stream 0 is described with the fields its code writes, and only those.
    #[test]
    fn every_stream_event_is_described_with_its_fields() {
        for each in STREAM_EVENTS {
            let read: BTreeSet<String> = (each.read)().into_iter().collect();
            let described: BTreeSet<String> = each
                .fields
                .iter()
                .map(|(name, _)| name.to_string())
                .collect();
            assert_eq!(read, described, "{}", each.heading);
        }
        assert!(page().contains("| `exitCode` |"));
    }

    /// The two program rows differ: a coding agent can report without ever holding a request.
    #[test]
    fn documented_programs_match_reports_and_holds() {
        use crate::terminal::program_status::agent::Program;

        let page = page();
        for (event, held) in [("agent", false), ("held", true)] {
            let heading = format!("### ProgramStatus `status` {event}\n");
            let row = page
                .split_once(&heading)
                .unwrap()
                .1
                .lines()
                .take_while(|line| !line.starts_with("### "))
                .find(|line| line.starts_with("| `program` |"))
                .unwrap();
            for program in Program::ALL {
                assert_eq!(
                    row.contains(&format!("`{}`", program.name())),
                    !held || program.holds(),
                    "{event}.program: {row}"
                );
            }
        }
    }

    /// The numbers the page quotes are the constants they name.
    #[test]
    fn the_limits_are_the_constants() {
        assert_eq!(render("$n{MAX_HISTORY_LIMIT}"), "10000");
        assert_eq!(render("$size{MAX_STAT_TEXT}"), "4 KiB");
        assert_eq!(render("$size{MAX_RESPONSE}"), "16 MiB");
        assert_eq!(
            render("$s{PING_INTERVAL} and $s{SERVICE_DEADLINE}"),
            "15 s and 60 s"
        );
        let page = page();
        assert!(!page.contains("$n{") && !page.contains("$size{") && !page.contains("$s{"));
        assert!(page.contains("at most 1 MiB"));
    }
}
