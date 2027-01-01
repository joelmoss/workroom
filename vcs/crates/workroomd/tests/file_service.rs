//! `Service::File` over a real connection: the wire shape, the watch lifecycle, and the coalescing
//! bound. The unit tests in `file.rs` and `watch.rs` cover the pieces; this covers the seams — the
//! envelope, chunked replies, events on stream 0, and a subscription's life inside one connection.

#[allow(dead_code)] // not every helper is used here
mod common;

use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::Write;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};
use wr_protocol::envelope::{Envelope, Service};

struct Client {
    rpc: common::RpcClient,
    events: VecDeque<Value>,
    server: Option<std::thread::JoinHandle<()>>,
}

impl std::ops::Deref for Client {
    type Target = common::RpcClient;
    fn deref(&self) -> &common::RpcClient {
        &self.rpc
    }
}

impl std::ops::DerefMut for Client {
    fn deref_mut(&mut self) -> &mut common::RpcClient {
        &mut self.rpc
    }
}

impl Client {
    fn connect() -> Client {
        let (rpc, server) = common::RpcClient::connect("file-test", Duration::from_millis(200));
        Client {
            rpc,
            events: VecDeque::new(),
            server: Some(server),
        }
    }

    /// The next whole envelope, or `None` when nothing arrived within the read timeout.
    fn envelope(&mut self) -> Option<Envelope> {
        self.rpc.next(Duration::from_millis(200))
    }

    fn send(&mut self, request: &Value) -> u32 {
        let stream = self.rpc.take_stream();
        self.send_raw(stream, serde_json::to_vec(request).unwrap());
        stream
    }

    fn send_raw(&mut self, stream: u32, payload: Vec<u8>) {
        self.rpc.send_payload(Service::File, stream, payload);
    }

    /// Send a request and wait for its reply, setting aside any events that arrive first.
    fn request(&mut self, request: &Value) -> Value {
        let stream = self.send(request);
        self.reply(stream)
    }

    fn reply(&mut self, stream: u32) -> Value {
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut assembled = Vec::new();
        while Instant::now() < deadline {
            let Some(envelope) = self.envelope() else {
                continue;
            };
            assert_eq!(envelope.service, Service::File);
            let (flag, body) = envelope.payload.split_first().unwrap();
            if envelope.stream == 0 {
                assert_eq!(*flag, 1, "an event is always one final envelope");
                self.events.push_back(serde_json::from_slice(body).unwrap());
            } else if envelope.stream == stream {
                assembled.extend_from_slice(body);
                if *flag == 1 {
                    return serde_json::from_slice(&assembled).unwrap();
                }
            } else {
                panic!("reply on a stream nobody asked on: {}", envelope.stream);
            }
        }
        panic!("no reply on stream {stream}");
    }

    /// The next event for `subscription` within `wait`, ignoring other subscriptions'.
    fn event(&mut self, subscription: u64, wait: Duration) -> Option<Value> {
        let deadline = Instant::now() + wait;
        loop {
            if let Some(index) = self
                .events
                .iter()
                .position(|event| event["subscription"] == subscription)
            {
                return self.events.remove(index);
            }
            if Instant::now() >= deadline {
                return None;
            }
            if let Some(envelope) = self.envelope() {
                assert_eq!(envelope.stream, 0, "only events arrive unasked");
                self.events
                    .push_back(serde_json::from_slice(&envelope.payload[1..]).unwrap());
            }
        }
    }

    fn watch(&mut self, subscription: u64, root: &Path) -> Value {
        self.request(&json!({
            "version": 1, "method": "watch", "subscription": subscription, "root": root,
        }))
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = self.rpc.writer.shutdown(std::net::Shutdown::Both);
        if let Some(server) = self.server.take() {
            let _ = server.join();
        }
    }
}

/// A directory of this run's own, symlink-resolved, removed when the test ends.
fn scratch(name: &str) -> common::Workspace {
    let mut root = common::Workspace::under(&std::env::temp_dir(), &format!("wr-file-it-{name}"));
    root.dir = std::fs::canonicalize(&root.dir).unwrap();
    root
}

/// Real OS watch registration queued ahead of an independent VCS read on the same connection.
/// Opt-in: records the lifecycle cost without imposing platform timing thresholds on normal CI.
#[test]
#[ignore = "performance measurement: run explicitly with --ignored --nocapture"]
fn watch_registration_does_not_starve_other_requests() {
    let workspace = common::Workspace::new("watch-registration-bench");
    let mut roots = Vec::new();
    for index in 0..16 {
        let root = workspace.dir.join(format!("project-{index}"));
        std::fs::create_dir_all(&root).unwrap();
        for args in [
            vec!["init", "-b", "main"],
            vec![
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "-c",
                "core.hooksPath=/dev/null",
                "commit",
                "--allow-empty",
                "-m",
                "fixture",
            ],
        ] {
            let result = Command::new("git")
                .args(args)
                .current_dir(&root)
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .output()
                .unwrap();
            assert!(result.status.success(), "{result:?}");
        }
        roots.push(root);
    }
    let mut client = Client::connect();
    let start = Instant::now();
    for (index, root) in roots.iter().enumerate() {
        client.send(
            &json!({"version": 1, "method": "watch", "subscription": index + 1,
                           "root": root.join(".git")}),
        );
    }
    let probe_stream = 17;
    client
        .writer
        .write_all(
            &Envelope::new(
                Service::Vcs,
                probe_stream,
                serde_json::to_vec(
                    &json!({"version":1,"method":"working_status","backend":"git",
                                   "root":roots[0]}),
                )
                .unwrap(),
            )
            .encode(),
        )
        .unwrap();
    let mut acknowledgements = Vec::new();
    let mut probe_ms = None;
    let deadline = start + Duration::from_secs(60);
    while Instant::now() < deadline && (acknowledgements.len() < 16 || probe_ms.is_none()) {
        let Some(envelope) = client.envelope() else {
            continue;
        };
        if envelope.stream == 0 {
            continue;
        }
        assert_eq!(envelope.payload[0], 1, "small replies must be final");
        let reply: Value = serde_json::from_slice(&envelope.payload[1..]).unwrap();
        assert!(reply.get("error").is_none(), "{reply}");
        let elapsed = start.elapsed().as_secs_f64() * 1000.0;
        if envelope.service == Service::Vcs && envelope.stream == probe_stream {
            probe_ms = Some(elapsed);
        } else {
            assert_eq!(envelope.service, Service::File);
            acknowledgements.push(elapsed);
        }
    }
    println!(
        "watch registration benchmark: {}",
        json!({
            "watch_ack_ms": acknowledgements, "working_status_ms": probe_ms,
            "total_ms": start.elapsed().as_secs_f64()*1000.0,
        })
    );
    assert_eq!(acknowledgements.len(), 16, "all watches must become live");
    let probe_ms = probe_ms.expect("the VCS request must answer");
    assert!(
        probe_ms < 1000.0,
        "watch registration delayed a VCS read by {probe_ms:.1} ms"
    );
}

/// Standard base64 decoder for tests, so a corrupted chunk is caught by CONTENT, not just length.
fn base64_decode(text: &str) -> Vec<u8> {
    let value = |c: u8| match c {
        b'A'..=b'Z' => c - b'A',
        b'a'..=b'z' => c - b'a' + 26,
        b'0'..=b'9' => c - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => panic!("not base64: {c}"),
    };
    let mut out = Vec::new();
    for chunk in text.as_bytes().chunks(4) {
        let n = chunk
            .iter()
            .take_while(|&&c| c != b'=')
            .fold(0u32, |acc, &c| acc << 6 | value(c) as u32)
            << (6 * (4 - chunk.iter().take_while(|&&c| c != b'=').count()));
        out.extend_from_slice(
            &n.to_be_bytes()[1..1 + chunk.iter().take_while(|&&c| c != b'=').count() * 6 / 8],
        );
    }
    out
}

fn touched(event: &Value, name: &str) -> bool {
    event["paths"]
        .as_array()
        .unwrap()
        .iter()
        .any(|path| path.as_str().unwrap().ends_with(name))
}

#[test]
fn capabilities_list_and_read_round_trip_over_the_wire() {
    let root = scratch("roundtrip");
    assert!(
        Command::new("git")
            .args(["init", "-q", "-b", "main"])
            .current_dir(&root)
            .status()
            .unwrap()
            .success()
    );
    std::fs::write(root.join("hello.txt"), b"hello wire").unwrap();

    let mut client = Client::connect();
    let capabilities = client.request(&json!({"version": 1, "method": "capabilities"}));
    assert_eq!(capabilities["result"]["version"], 1);
    assert_eq!(capabilities["result"]["max_read_bytes"], 8 * 1024 * 1024);

    let listing = client.request(&json!({
        "version": 1, "method": "list", "backend": "git", "root": root,
    }));
    assert_eq!(listing["result"]["exit_code"], 0, "{listing}");
    assert_eq!(listing["result"]["stdout"], "hello.txt\0");

    let read = client.request(&json!({
        "version": 1, "method": "read", "root": root, "path": "hello.txt",
        "symlinks": "follow_within_root", "max_bytes": 1024,
    }));
    assert_eq!(read["result"]["size"], 10);
    assert_eq!(read["result"]["content"], "aGVsbG8gd2lyZQ==");
}

#[test]
fn a_large_read_arrives_intact_across_chunked_envelopes() {
    let root = scratch("chunked");
    // Three envelopes' worth of base64, and every byte value, so a chunk boundary in the wrong
    // place corrupts something visible.
    let bytes: Vec<u8> = (0..2_500_000u32).map(|n| (n % 251) as u8).collect();
    std::fs::write(root.join("big.bin"), &bytes).unwrap();
    let mut client = Client::connect();
    let read = client.request(&json!({
        "version": 1, "method": "read", "root": root, "path": "big.bin",
        "symlinks": "refuse", "max_bytes": 8 * 1024 * 1024,
    }));
    assert_eq!(read["result"]["size"], bytes.len());
    // Content, not length: a reordered, duplicated or corrupted chunk keeps the length.
    assert_eq!(
        base64_decode(read["result"]["content"].as_str().unwrap()),
        bytes
    );
}

#[test]
fn a_listing_over_the_capture_cap_is_a_typed_failure_not_a_short_list() {
    let root = scratch("truncated");
    assert!(
        Command::new("git")
            .args(["init", "-q", "-b", "main"])
            .current_dir(&root)
            .status()
            .unwrap()
            .success()
    );
    // 22,000 names of 200 bytes is 4.4 MB of `ls-files` output, past the 4 MiB cap.
    let padding = "n".repeat(190);
    for index in 0..22_000 {
        std::fs::write(root.join(format!("{padding}{index:010}")), b"").unwrap();
    }
    let mut client = Client::connect();
    let reply = client.request(&json!({
        "version": 1, "method": "list", "backend": "git", "root": root,
    }));
    assert!(
        reply["error"]["ListingTruncated"].is_string(),
        "expected a typed truncation failure, got {}",
        &reply.to_string()[..reply.to_string().len().min(200)]
    );
}

#[test]
fn a_chunked_request_marker_and_stream_zero_requests_are_handled_safely() {
    let mut client = Client::connect();
    // A chunked request is reassembled and parsed like any other: `{}` names no version.
    let stream = client.take_stream();
    client.send_raw(stream, vec![0x02, 0x01, b'{', b'}']);
    let reply = client.reply(stream);
    assert!(reply["error"]["Unsupported"].is_string(), "{reply}");
    // A payload that is neither JSON nor a chunk gets a typed answer, not silence.
    let stream = client.take_stream();
    client.send_raw(stream, b"hello".to_vec());
    let reply = client.reply(stream);
    assert!(reply["error"]["Unsupported"].is_string(), "{reply}");
    // Stream 0 is the daemon's; a request on it is ignored, and the connection stays usable.
    client.send_raw(0, br#"{"version":1,"method":"capabilities"}"#.to_vec());
    let after = client.request(&json!({"version": 1, "method": "capabilities"}));
    assert_eq!(after["result"]["version"], 1);
    // ...and it was ignored, not answered: a daemon reply on stream 0 would read as an event.
    assert!(client.events.is_empty(), "{:?}", client.events);
    assert!(client.envelope().is_none());
}

#[test]
fn malformed_and_foreign_version_requests_get_typed_errors_through_dispatch() {
    let mut client = Client::connect();
    let root = scratch("malformed");
    for payload in [
        br#"{not json"#.to_vec(),
        br#"{"version":10,"method":"capabilities"}"#.to_vec(),
        // watch and unwatch skip `handle`, so they need their own version gate proof.
        br#"{"version":10,"method":"watch","subscription":1,"root":"/tmp"}"#.to_vec(),
        br#"{"version":1,"method":"watch","root":"/tmp"}"#.to_vec(),
        serde_json::to_vec(&json!({"version":1,"method":"read","root":root})).unwrap(),
        serde_json::to_vec(&json!({"version":1,"method":"list","root":root})).unwrap(),
        br#"{"version":1,"method":"list","backend":"git","root":"relative/path"}"#.to_vec(),
    ] {
        let stream = client.take_stream();
        client.send_raw(stream, payload.clone());
        let reply = client.reply(stream);
        assert!(
            reply["error"]["Unsupported"].is_string(),
            "{} -> {reply}",
            String::from_utf8_lossy(&payload)
        );
    }
}

#[test]
fn a_watch_delivers_a_leading_event_at_once_and_one_trailing_batch() {
    let root = scratch("watch");
    let mut client = Client::connect();
    assert_eq!(client.watch(7, &root)["result"]["subscription"], 7);

    // Settle: FSEvents can still be reporting the directory's own creation.
    while client.event(7, Duration::from_millis(1500)).is_some() {}

    std::fs::write(root.join("first.txt"), b"1").unwrap();
    let leading = client
        .event(7, Duration::from_secs(5))
        .expect("a leading event within the notification latency");
    assert_eq!(leading["event"], "changed");
    assert_eq!(leading["overflow"], false);
    assert!(touched(&leading, "first.txt"), "{leading}");

    // A burst inside the window: many raw notifications, few deliveries.
    for index in 0..200 {
        std::fs::write(root.join(format!("burst-{index}.txt")), b"x").unwrap();
    }
    let mut deliveries = 0;
    let mut seen_last = false;
    let deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < deadline && !seen_last {
        if let Some(event) = client.event(7, Duration::from_millis(500)) {
            deliveries += 1;
            seen_last |= touched(&event, "burst-199.txt");
        }
    }
    assert!(seen_last, "the trailing batch reports the final state");
    assert!(
        deliveries <= 3,
        "a 200-file burst must coalesce, saw {deliveries} deliveries"
    );
}

#[test]
fn one_file_save_is_one_delivery() {
    let root = scratch("one-save");
    let mut client = Client::connect();
    client.watch(3, &root);
    while client.event(3, Duration::from_millis(1500)).is_some() {}

    // An atomic save (write a temp file, rename it over the target) is several raw notifications.
    std::fs::write(root.join("doc.tmp"), b"v1").unwrap();
    std::fs::rename(root.join("doc.tmp"), root.join("doc.txt")).unwrap();
    let first = client
        .event(3, Duration::from_secs(5))
        .expect("the save is reported");
    assert!(
        touched(&first, "doc.txt") || touched(&first, "doc.tmp"),
        "{first}"
    );
    // Nothing follows: the old watcher delivered once per save, and so must this. Waits past the
    // trailing window (1s), which is where the duplicate used to arrive.
    assert!(
        client.event(3, Duration::from_millis(2500)).is_none(),
        "one save must not be reported twice"
    );
}

#[test]
fn an_unwatched_subscription_goes_quiet_and_other_subscriptions_are_unaffected() {
    let quiet = scratch("unwatch-a");
    let live = scratch("unwatch-b");
    let mut client = Client::connect();
    client.watch(1, &quiet);
    client.watch(2, &live);
    while client.event(1, Duration::from_millis(1500)).is_some() {}
    while client.event(2, Duration::from_millis(100)).is_some() {}

    let reply = client.request(&json!({"version": 1, "method": "unwatch", "subscription": 1}));
    assert_eq!(reply["result"]["subscription"], 1);
    // Unwatching twice, or an id that never existed, is not an error.
    let again = client.request(&json!({"version": 1, "method": "unwatch", "subscription": 1}));
    assert!(again["result"].is_object());

    std::fs::write(quiet.join("ignored.txt"), b"x").unwrap();
    std::fs::write(live.join("seen.txt"), b"x").unwrap();
    let event = client.event(2, Duration::from_secs(5)).expect("live watch");
    assert!(touched(&event, "seen.txt"));
    assert!(
        client.event(1, Duration::from_millis(1500)).is_none(),
        "an unsubscribed id delivers nothing"
    );
}

/// The cap itself is a unit test in `watch.rs` (`subscription_ids_are_unique_and_the_count_is_capped`
/// there): reaching it over real watchers cost ~1s each on macOS, 48s for the one test.
#[test]
fn subscription_ids_are_unique_and_an_unwatch_frees_one() {
    let root = scratch("ids");
    let mut client = Client::connect();
    assert!(client.watch(1, &root)["result"].is_object());
    assert!(
        client.watch(1, &root)["error"]["Unsupported"]
            .as_str()
            .unwrap()
            .contains("already in use")
    );
    assert!(client.watch(2, &root)["result"].is_object());
    // Freeing one makes its id usable again.
    client.request(&json!({"version": 1, "method": "unwatch", "subscription": 2}));
    assert!(client.watch(2, &root)["result"].is_object());
}

#[test]
fn watching_something_that_is_not_a_directory_is_not_found() {
    let root = scratch("not-a-dir");
    std::fs::write(root.join("file"), b"x").unwrap();
    let mut client = Client::connect();
    assert!(client.watch(1, &root.join("file"))["error"]["NotFound"].is_string());
    assert!(client.watch(2, &root.join("absent"))["error"]["NotFound"].is_string());
}

#[test]
fn a_watched_root_that_is_deleted_ends_the_subscription_with_a_typed_event() {
    let parent = scratch("root-removed");
    let root = parent.join("watched");
    std::fs::create_dir_all(&root).unwrap();
    let mut client = Client::connect();
    client.watch(9, &root);
    while client.event(9, Duration::from_millis(1500)).is_some() {}

    std::fs::remove_dir_all(&root).unwrap();
    let mut ended = None;
    let deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < deadline && ended.is_none() {
        if let Some(event) = client.event(9, Duration::from_millis(500))
            && event["event"] == "ended"
        {
            ended = Some(event);
        }
    }
    assert_eq!(ended.expect("an `ended` event")["reason"], "root_removed");
}

// MARK: Saving (#896)

/// Standard base64 with padding, the encoding `write`'s `content` takes.
fn base64_encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16
            | (*chunk.get(1).unwrap_or(&0) as u32) << 8
            | *chunk.get(2).unwrap_or(&0) as u32;
        for (index, shift) in [18, 12, 6, 0].into_iter().enumerate() {
            out.push(if index <= chunk.len() {
                ALPHABET[(n >> shift) as usize & 63] as char
            } else {
                '='
            });
        }
    }
    out
}

fn sha256(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn mode_of(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).unwrap().permissions().mode() & 0o7777
}

fn is_root() -> bool {
    // SAFETY: `geteuid` has no preconditions.
    unsafe { libc::geteuid() == 0 }
}

/// Every name in `dir`, sorted: a temporary file left behind shows up as an extra name.
fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

fn write_request(root: &Path, path: &str, content: &[u8], expected: &str) -> Value {
    json!({
        "version": 2, "method": "write", "root": root, "path": path,
        "content": base64_encode(content), "expected_sha256": expected,
    })
}

fn read_request(root: &Path, path: &str) -> Value {
    json!({
        "version": 2, "method": "read", "root": root, "path": path,
        "symlinks": "follow_within_root", "max_bytes": 8 * 1024 * 1024,
    })
}

/// Send `request` as `rpc::REQUEST_CHUNK_MARKER` chunks of at most `chunk` bytes, as the app sends
/// one over the 1 MiB envelope ceiling.
fn request_chunked(client: &mut Client, request: &Value, chunk: usize) -> Value {
    let bytes = serde_json::to_vec(request).unwrap();
    let stream = client.take_stream();
    let pieces: Vec<&[u8]> = bytes.chunks(chunk).collect();
    for (index, piece) in pieces.iter().enumerate() {
        let mut payload = vec![0x02, u8::from(index + 1 == pieces.len())];
        payload.extend_from_slice(piece);
        client.send_raw(stream, payload);
    }
    client.reply(stream)
}

#[test]
fn a_write_replaces_the_file_and_answers_its_size_hash_and_mode() {
    let root = scratch("write-roundtrip");
    std::fs::write(root.join("a.txt"), b"old").unwrap();
    let mut client = Client::connect();
    let reply = client.request(&write_request(&root, "a.txt", b"new text", &sha256(b"old")));
    assert_eq!(reply["version"], 2, "{reply}");
    assert_eq!(reply["result"]["size"], 8, "{reply}");
    assert_eq!(reply["result"]["sha256"], sha256(b"new text"));
    assert_eq!(reply["result"]["mode"], mode_of(&root.join("a.txt")));
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"new text");
    assert_eq!(names(&root), ["a.txt"], "no temporary file is left behind");
}

#[test]
fn a_read_reply_carries_the_hash_mode_and_whether_the_file_is_writable() {
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("read-fields");
    std::fs::write(root.join("a.txt"), b"hello").unwrap();
    std::fs::set_permissions(root.join("a.txt"), std::fs::Permissions::from_mode(0o640)).unwrap();
    std::fs::create_dir_all(root.join(".git")).unwrap();
    std::fs::write(root.join(".git/config"), b"[core]").unwrap();
    let mut client = Client::connect();
    for version in 1..=9 {
        let mut request = read_request(&root, "a.txt");
        request["version"] = json!(version);
        let read = client.request(&request);
        assert_eq!(read["version"], version, "{read}");
        assert_eq!(read["result"]["size"], 5);
        assert_eq!(read["result"]["content"], "aGVsbG8=");
        assert!(read["result"].get("unchanged").is_none(), "{read}");
        assert_eq!(read["result"]["sha256"], sha256(b"hello"));
        assert_eq!(read["result"]["mode"], 0o640);
        assert_eq!(read["result"]["writable"], true);
        assert!(read["result"].get("unwritable").is_none(), "{read}");
    }
    let git = client.request(&read_request(&root, ".git/config"));
    assert_eq!(git["result"]["writable"], false, "{git}");
    assert_eq!(git["result"]["unwritable"], "git");
}

#[test]
fn a_conditional_read_refreshes_metadata_and_detects_a_same_size_rewrite() {
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("read-conditional");
    let path = root.join("a.txt");
    std::fs::write(&path, b"hello").unwrap();
    let mut client = Client::connect();
    let mut request = read_request(&root, "a.txt");
    request["version"] = json!(6);
    let first = client.request(&request);
    request["known_sha256"] = first["result"]["sha256"].clone();

    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(
        client.request(&request),
        json!({"version": 6, "result": {
            "size": 5, "sha256": sha256(b"hello"), "mode": 0o700,
            "writable": true, "unchanged": true,
        }})
    );

    std::fs::write(&path, b"world").unwrap();
    assert_eq!(
        client.request(&request),
        json!({"version": 6, "result": {
            "size": 5, "sha256": sha256(b"world"), "mode": 0o700,
            "writable": true, "content": base64_encode(b"world"),
        }})
    );
}

#[test]
fn a_full_config_batch_round_trips_across_envelopes() {
    let root = scratch("read-configs");
    let bytes = vec![b'x'; 64 * 1024];
    std::fs::write(root.join(".editorconfig"), &bytes).unwrap();
    let mut client = Client::connect();
    let reply = client.request(&json!({
        "version": 6, "method": "read_configs", "root": root, "paths": vec![".editorconfig"; 16],
    }));
    assert_eq!(reply["version"], 6);
    let contents = reply["result"]["contents"].as_array().unwrap();
    assert_eq!(contents.len(), 16);
    let expected = base64_encode(&bytes);
    assert!(contents.iter().all(|value| value == &expected));
}

/// A file tab follows a link out of the workroom (`"follow"`) and opens its target read-only;
/// the viewer's `follow_within_root` still refuses it, and a save through it is refused.
#[test]
fn a_link_out_of_the_root_reads_its_target_as_unwritable_when_followed() {
    let outside = scratch("read-outside-target");
    std::fs::write(outside.join("shared.txt"), b"shared").unwrap();
    let root = scratch("read-outside");
    std::os::unix::fs::symlink(outside.join("shared.txt"), root.join("link.txt")).unwrap();
    let mut client = Client::connect();

    let mut follow = read_request(&root, "link.txt");
    follow["symlinks"] = json!("follow");
    let read = client.request(&follow);
    assert_eq!(read["result"]["content"], "c2hhcmVk", "{read}");
    assert_eq!(read["result"]["writable"], false);
    assert_eq!(read["result"]["unwritable"], "outside");

    let within = client.request(&read_request(&root, "link.txt"));
    assert!(within["error"]["Refused"].is_string(), "{within}");
    follow["version"] = json!(6);
    follow["known_sha256"] = read["result"]["sha256"].clone();
    let unchanged = client.request(&follow);
    assert_eq!(unchanged["result"]["unchanged"], true, "{unchanged}");
    assert!(unchanged["result"].get("content").is_none());
    assert_eq!(unchanged["result"]["writable"], false);
    assert_eq!(unchanged["result"]["unwritable"], "outside");
    for policy in ["follow_within_root", "refuse"] {
        follow["symlinks"] = json!(policy);
        let refused = client.request(&follow);
        assert!(refused["error"]["Refused"].is_string(), "{refused}");
    }
    let write = client.request(&write_request(&root, "link.txt", b"x", &sha256(b"shared")));
    assert!(write["error"]["Refused"].is_string(), "{write}");
    assert_eq!(
        std::fs::read(outside.join("shared.txt")).unwrap(),
        b"shared"
    );
}

#[test]
fn an_unwritable_file_or_folder_is_reported_on_read() {
    use std::os::unix::fs::PermissionsExt;
    if is_root() {
        return;
    }
    let root = scratch("unwritable");
    std::fs::write(root.join("locked.txt"), b"x").unwrap();
    std::fs::set_permissions(
        root.join("locked.txt"),
        std::fs::Permissions::from_mode(0o444),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("sealed")).unwrap();
    std::fs::write(root.join("sealed/inner.txt"), b"x").unwrap();
    std::fs::set_permissions(root.join("sealed"), std::fs::Permissions::from_mode(0o555)).unwrap();
    struct Restore<'a>(&'a Path);
    impl Drop for Restore<'_> {
        fn drop(&mut self) {
            let _ = std::fs::set_permissions(self.0, std::fs::Permissions::from_mode(0o755));
        }
    }
    let _restore = Restore(&root.join("sealed"));
    let mut client = Client::connect();
    let file = client.request(&read_request(&root, "locked.txt"));
    assert_eq!(file["result"]["writable"], false, "{file}");
    assert_eq!(file["result"]["unwritable"], "file");
    let folder = client.request(&read_request(&root, "sealed/inner.txt"));
    assert_eq!(folder["result"]["writable"], false, "{folder}");
    assert_eq!(folder["result"]["unwritable"], "folder");
}

#[test]
fn a_write_keeps_the_files_permission_bits() {
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("write-mode");
    let mut client = Client::connect();
    for (name, mode) in [("script.sh", 0o755), ("secret.txt", 0o600)] {
        std::fs::write(root.join(name), b"before").unwrap();
        std::fs::set_permissions(root.join(name), std::fs::Permissions::from_mode(mode)).unwrap();
        let reply = client.request(&write_request(&root, name, b"after", &sha256(b"before")));
        assert_eq!(reply["result"]["mode"], mode, "{reply}");
        assert_eq!(mode_of(&root.join(name)), mode, "{name}");
        assert_eq!(std::fs::read(root.join(name)).unwrap(), b"after");
    }
}

/// A file made read-only after its tab opened, its bytes unchanged: the hash guard passes, and
/// the rename would need only the folder's permission, but the save is refused and the file kept.
#[test]
fn a_file_made_read_only_since_it_was_read_is_not_replaced() {
    use std::os::unix::fs::PermissionsExt;
    if is_root() {
        return;
    }
    let root = scratch("write-now-read-only");
    std::fs::write(root.join("a.txt"), b"loaded").unwrap();
    std::fs::set_permissions(root.join("a.txt"), std::fs::Permissions::from_mode(0o444)).unwrap();
    let mut client = Client::connect();
    let reply = client.request(&write_request(&root, "a.txt", b"mine", &sha256(b"loaded")));
    assert_eq!(reply["error"]["Refused"], "not writable", "{reply}");
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"loaded");
    assert_eq!(mode_of(&root.join("a.txt")), 0o444);
    assert_eq!(names(&root), ["a.txt"]);
}

#[test]
fn a_changed_file_is_a_conflict_carrying_its_hash_and_an_overwrite_with_that_hash_saves() {
    let root = scratch("write-conflict");
    std::fs::write(root.join("a.txt"), b"theirs").unwrap();
    let mut client = Client::connect();
    let reply = client.request(&write_request(&root, "a.txt", b"mine", &sha256(b"loaded")));
    assert_eq!(reply["error"]["Conflict"], sha256(b"theirs"), "{reply}");
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"theirs");
    assert_eq!(names(&root), ["a.txt"]);

    let disk = reply["error"]["Conflict"].as_str().unwrap().to_owned();
    let overwrite = client.request(&write_request(&root, "a.txt", b"mine", &disk));
    assert_eq!(
        overwrite["result"]["sha256"],
        sha256(b"mine"),
        "{overwrite}"
    );
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"mine");
}

#[test]
fn a_retry_whose_content_is_already_on_disk_succeeds() {
    let root = scratch("write-retry");
    std::fs::write(root.join("a.txt"), b"loaded").unwrap();
    let mut client = Client::connect();
    let request = write_request(&root, "a.txt", b"saved", &sha256(b"loaded"));
    assert!(client.request(&request)["result"].is_object());
    // The app never heard the first answer, so it sends the same request again.
    let retry = client.request(&request);
    assert_eq!(retry["result"]["sha256"], sha256(b"saved"), "{retry}");
    assert_eq!(retry["result"]["size"], 5);
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"saved");
}

#[test]
fn a_write_outside_the_root_is_refused() {
    let root = scratch("write-escape");
    let outside = scratch("write-escape-outside");
    std::fs::write(outside.join("secret"), b"top secret").unwrap();
    std::os::unix::fs::symlink(outside.join("secret"), root.join("link")).unwrap();
    let absolute = outside.join("secret").to_string_lossy().into_owned();
    let mut client = Client::connect();
    for path in ["../write-escape-outside/secret", absolute.as_str(), "link"] {
        let reply = client.request(&write_request(&root, path, b"x", &sha256(b"top secret")));
        assert!(reply["error"]["Refused"].is_string(), "{path}: {reply}");
    }
    assert_eq!(
        std::fs::read(outside.join("secret")).unwrap(),
        b"top secret"
    );
    assert_eq!(names(&outside), ["secret"]);
}

#[test]
fn a_link_inside_the_root_writes_its_target_and_stays_a_link() {
    let root = scratch("write-link");
    std::fs::create_dir_all(root.join("real")).unwrap();
    std::fs::write(root.join("real/target.txt"), b"old").unwrap();
    std::os::unix::fs::symlink("real/target.txt", root.join("alias.txt")).unwrap();
    let mut client = Client::connect();
    let reply = client.request(&write_request(&root, "alias.txt", b"new", &sha256(b"old")));
    assert!(reply["result"].is_object(), "{reply}");
    assert!(
        std::fs::symlink_metadata(root.join("alias.txt"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(std::fs::read(root.join("real/target.txt")).unwrap(), b"new");
    assert_eq!(names(&root.join("real")), ["target.txt"]);
}

#[test]
fn a_write_into_git_metadata_is_refused_whatever_its_case() {
    let root = scratch("write-git");
    std::fs::create_dir_all(root.join(".git")).unwrap();
    std::fs::write(root.join(".git/config"), b"[core]").unwrap();
    std::os::unix::fs::symlink(".git/config", root.join("config-link")).unwrap();
    let mut client = Client::connect();
    for path in [".git/config", ".GIT/config", "config-link"] {
        let reply = client.request(&write_request(&root, path, b"x", &sha256(b"[core]")));
        assert!(reply["error"]["Refused"].is_string(), "{path}: {reply}");
    }
    assert_eq!(std::fs::read(root.join(".git/config")).unwrap(), b"[core]");
    assert_eq!(names(&root.join(".git")), ["config"]);
}

#[test]
fn a_write_to_a_missing_file_is_not_found_and_creates_nothing() {
    let root = scratch("write-missing");
    let mut client = Client::connect();
    let reply = client.request(&write_request(&root, "absent.txt", b"x", &sha256(b"")));
    assert!(reply["error"]["NotFound"].is_string(), "{reply}");
    assert!(names(&root).is_empty());
}

fn create_request(root: &Path, path: &str, content: &[u8]) -> Value {
    json!({
        "version": 3, "method": "write", "root": root, "path": path,
        "content": base64_encode(content), "expect_absent": true,
    })
}

// Value: protects=a file deleted under its file tab can be saved back (#897); fails_when=a write
// expecting no file still requires one, or leaves its temporary file; seam=the wire
#[test]
fn a_write_expecting_no_file_creates_it_in_its_folder() {
    let root = scratch("write-create");
    std::fs::create_dir_all(root.join("lib")).unwrap();
    let mut client = Client::connect();
    let reply = client.request(&create_request(&root, "lib/back.txt", b"again"));
    assert_eq!(reply["version"], 3, "{reply}");
    assert_eq!(reply["result"]["sha256"], sha256(b"again"), "{reply}");
    assert_eq!(reply["result"]["mode"], 0o644);
    assert_eq!(std::fs::read(root.join("lib/back.txt")).unwrap(), b"again");
    assert_eq!(mode_of(&root.join("lib/back.txt")), 0o644);
    assert_eq!(names(&root.join("lib")), ["back.txt"]);
}

// Value: protects=a private file saved back stays private (#897 review); fails_when=a create
// ignores the mode it was given, or keeps setuid; seam=the wire
#[test]
fn a_write_expecting_no_file_gives_it_back_its_mode_without_special_bits() {
    let root = scratch("write-create-mode");
    let mut client = Client::connect();
    let mut request = create_request(&root, ".env", b"SECRET=1");
    request["mode"] = json!(0o4600);
    let reply = client.request(&request);
    assert_eq!(reply["result"]["mode"], 0o600, "{reply}");
    assert_eq!(mode_of(&root.join(".env")), 0o600);
}

// Value: protects=a save never brings back a folder that was removed (#897); fails_when=missing
// folders are created; seam=the wire
#[test]
fn a_write_expecting_no_file_into_a_missing_folder_is_not_found() {
    let root = scratch("write-create-no-folder");
    let mut client = Client::connect();
    let reply = client.request(&create_request(&root, "gone/back.txt", b"x"));
    assert!(reply["error"]["NotFound"].is_string(), "{reply}");
    assert!(names(&root).is_empty());
}

// Value: protects=a file made since the buffer saw it deleted is never replaced unasked (#897);
// fails_when=an existing file is overwritten, or a retry that already landed fails; seam=the wire
#[test]
fn a_write_expecting_no_file_finds_one_is_a_conflict_unless_it_already_holds_the_content() {
    let root = scratch("write-create-exists");
    std::fs::write(root.join("a.txt"), b"theirs").unwrap();
    let mut client = Client::connect();
    let reply = client.request(&create_request(&root, "a.txt", b"mine"));
    assert_eq!(reply["error"]["Conflict"], sha256(b"theirs"), "{reply}");
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"theirs");

    let retry = client.request(&create_request(&root, "a.txt", b"theirs"));
    assert_eq!(retry["result"]["sha256"], sha256(b"theirs"), "{retry}");

    std::os::unix::fs::symlink("a.txt", root.join("link.txt")).unwrap();
    let link = client.request(&create_request(&root, "link.txt", b"x"));
    assert!(link["error"]["Refused"].is_string(), "{link}");
}

// Value: protects=the version-3 field is refused where it can't be honoured, and a write names
// exactly one guard; fails_when=a version-2 request may create, or both or neither guard pass;
// seam=the wire
#[test]
fn expecting_no_file_needs_version_three_and_excludes_a_hash() {
    let root = scratch("write-create-malformed");
    let mut client = Client::connect();
    let mut v2 = create_request(&root, "a.txt", b"x");
    v2["version"] = json!(2);
    let refused = client.request(&v2);
    assert_eq!(
        refused["error"]["Unsupported"], "expect_absent needs file service version 3",
        "{refused}"
    );
    let mut both = create_request(&root, "a.txt", b"x");
    both["expected_sha256"] = json!(sha256(b""));
    let neither = json!({"version": 3, "method": "write", "root": root, "path": "a.txt",
                         "content": "eA=="});
    for request in [both, neither] {
        let reply = client.request(&request);
        assert!(reply["error"]["Unsupported"].is_string(), "{reply}");
    }
    assert!(names(&root).is_empty());
}

#[test]
fn a_write_over_the_read_ceiling_is_too_large() {
    let root = scratch("write-too-large");
    std::fs::write(root.join("a.txt"), b"x").unwrap();
    let mut client = Client::connect();
    let content = vec![b'y'; 8 * 1024 * 1024 + 1];
    let reply = request_chunked(
        &mut client,
        &write_request(&root, "a.txt", &content, &sha256(b"x")),
        512 * 1024,
    );
    assert!(reply["error"]["TooLarge"].is_string(), "{reply}");
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"x");
}

#[test]
fn a_write_over_one_envelope_arrives_chunked() {
    let root = scratch("write-chunked");
    std::fs::write(root.join("big.bin"), b"small").unwrap();
    let bytes: Vec<u8> = (0..3_000_000u32).map(|n| (n % 251) as u8).collect();
    let mut client = Client::connect();
    let reply = request_chunked(
        &mut client,
        &write_request(&root, "big.bin", &bytes, &sha256(b"small")),
        512 * 1024,
    );
    assert_eq!(reply["result"]["size"], bytes.len(), "{reply}");
    assert_eq!(reply["result"]["sha256"], sha256(&bytes));
    assert_eq!(std::fs::read(root.join("big.bin")).unwrap(), bytes);
    assert_eq!(names(&root), ["big.bin"]);
}

#[test]
fn a_malformed_write_is_unsupported() {
    let root = scratch("write-malformed");
    std::fs::write(root.join("a.txt"), b"x").unwrap();
    let mut client = Client::connect();
    let good = sha256(b"x");
    let mut cases = vec![
        json!({"version": 2, "method": "write", "root": root, "path": "a.txt",
               "expected_sha256": good}),
        json!({"version": 2, "method": "write", "root": root, "path": "a.txt", "content": "eA=="}),
        json!({"version": 2, "method": "write", "root": root, "path": "a.txt",
               "content": "not base64!", "expected_sha256": good}),
        json!({"version": 2, "method": "write", "root": root, "path": "a.txt",
               "content": "eA==", "expected_sha256": good.to_uppercase()}),
        json!({"version": 2, "method": "write", "root": root, "path": "a.txt",
               "content": "eA==", "expected_sha256": &good[1..]}),
    ];
    cases.push(json!({"version": 2, "method": "write", "path": "a.txt",
                      "content": "eA==", "expected_sha256": good}));
    for request in cases {
        let reply = client.request(&request);
        assert!(
            reply["error"]["Unsupported"].is_string(),
            "{request} -> {reply}"
        );
    }
    assert_eq!(names(&root), ["a.txt"]);
}

#[test]
fn write_needs_version_two_and_each_reply_answers_in_the_version_asked() {
    let root = scratch("write-versions");
    std::fs::write(root.join("a.txt"), b"x").unwrap();
    let mut client = Client::connect();
    let mut v1 = write_request(&root, "a.txt", b"y", &sha256(b"x"));
    v1["version"] = json!(1);
    let refused = client.request(&v1);
    assert_eq!(refused["version"], 1, "{refused}");
    assert_eq!(
        refused["error"]["Unsupported"],
        "write needs file service version 2"
    );
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"x");

    for version in 1..=9 {
        let capabilities = client.request(&json!({"version": version, "method": "capabilities"}));
        assert_eq!(capabilities["version"], version, "{capabilities}");
        assert_eq!(capabilities["result"]["version"], version);
    }
    let foreign = client.request(&json!({"version": 10, "method": "capabilities"}));
    assert_eq!(foreign["version"], 1, "{foreign}");
    assert_eq!(
        foreign["error"]["Unsupported"],
        "unsupported file service version"
    );
}

/// The Files tree's operations (#902) over the daemon's own socket: each answers its path, a name
/// clash is `Exists`, and version 4 doesn't know them.
#[test]
fn file_operations_round_trip_over_the_wire() {
    let root = scratch("operations");
    let mut client = Client::connect();
    let mut operate = |method: &str, path: &str, extra: Value| {
        let mut request = json!({"version": 5, "method": method, "root": root, "path": path});
        if let (Some(request), Some(extra)) = (request.as_object_mut(), extra.as_object()) {
            request.extend(extra.clone());
        }
        client.request(&request)
    };
    let ok = |reply: Value, path: &str| {
        assert_eq!(reply, json!({"version": 5, "result": {"path": path}}));
    };
    ok(operate("create_file", "src/a.txt", json!({})), "src/a.txt");
    ok(operate("create_directory", "src/lib", json!({})), "src/lib");
    assert_eq!(
        operate("create_file", "src/a.txt", json!({})),
        json!({"version": 5, "error": {"Exists": "src/a.txt"}})
    );
    ok(
        operate("duplicate", "src/a.txt", json!({})),
        "src/a copy.txt",
    );
    ok(
        operate("rename", "src/a copy.txt", json!({"to": "src/b.txt"})),
        "src/b.txt",
    );
    assert_eq!(
        operate("rename", "src/b.txt", json!({"to": "src/a.txt"}))["error"]["Exists"],
        "src/a.txt"
    );
    ok(operate("delete", "src/lib", json!({})), "src/lib");
    assert_eq!(names(&root.join("src")), ["a.txt", "b.txt"]);
    let old = operate("delete", "src/a.txt", json!({"version": 4}));
    assert_eq!(
        old,
        json!({"version": 4, "error": {"Unsupported": "delete needs file service version 5"}})
    );
    assert!(root.join("src/a.txt").exists());
}

#[test]
fn ending_the_connection_stops_its_watchers() {
    let root = scratch("teardown");
    let mut client = Client::connect();
    assert_eq!(client.watch(1, &root)["result"]["subscription"], 1);
    // Dropping the client closes the socket and joins the server thread: if a subscription kept the
    // connection alive (or its thread blocked on the dead socket) this would hang the test.
    drop(client);
}

/// `stat` over the wire (#906): the app's ⌘-click on a host asks it with the path's own folder as
/// the root, to tell a folder, which it reveals, from a missing path; a file answers its size.
#[test]
fn stat_tells_a_folder_from_a_missing_path_over_the_wire() {
    let root = scratch("stat");
    std::fs::write(root.join("notes.md"), b"twelve bytes").unwrap();
    std::fs::create_dir(root.join("src")).unwrap();
    let mut client = Client::connect();
    let mut stat = |path: &str| {
        let reply = client.request(&json!({
            "version": 4, "method": "stat", "root": root.to_str().unwrap(), "path": path,
        }));
        assert_eq!(reply["version"], 4, "{reply}");
        reply["result"].clone()
    };
    let real = |path: &str| {
        std::fs::canonicalize(root.join(path))
            .unwrap()
            .to_str()
            .unwrap()
            .to_owned()
    };
    assert_eq!(
        stat("notes.md"),
        json!({"kind": "file", "size": 12, "real": real("notes.md")})
    );
    assert_eq!(
        stat("src"),
        json!({"kind": "directory", "size": null, "real": real("src")})
    );
    assert_eq!(
        stat("nothing"),
        json!({"kind": "missing", "size": null, "real": null})
    );
}

fn git_init(root: &Path) {
    assert!(
        Command::new("git")
            .args(["init", "-q"])
            .current_dir(root)
            .status()
            .unwrap()
            .success()
    );
}

/// A version 9 search for `needle_xyz` over the wire: its `search_results` events in order, and the
/// `search_ended` that follows them.
fn search(client: &mut Client, id: u64, root: &Path, extra: Value) -> (Vec<Value>, Value) {
    let mut request = json!({
        "version": 9, "method": "search", "root": root, "subscription": id, "query": "needle_xyz",
    });
    for (key, value) in extra.as_object().unwrap() {
        request[key] = value.clone();
    }
    let reply = client.request(&request);
    assert_eq!(reply, json!({"version": 9, "result": {"subscription": id}}));
    let mut results = Vec::new();
    loop {
        let event = client
            .event(id, Duration::from_secs(60))
            .expect("the search ends");
        match event["event"].as_str() {
            Some("search_results") => results.push(event),
            Some("search_ended") => return (results, event),
            _ => panic!("unexpected event {event}"),
        }
    }
}

fn search_matches(results: &[Value]) -> usize {
    results
        .iter()
        .flat_map(|event| event["files"].as_array().unwrap())
        .map(|file| file["matches"].as_array().unwrap().len())
        .sum()
}

fn names_set(names: &[&str]) -> std::collections::BTreeSet<String> {
    names.iter().map(|name| name.to_string()).collect()
}

fn search_paths(results: &[Value]) -> std::collections::BTreeSet<String> {
    results
        .iter()
        .flat_map(|event| event["files"].as_array().unwrap())
        .map(|file| file["path"].as_str().unwrap().to_string())
        .collect()
}

/// Value: protects=a large result set streams in more than one batch, each one envelope on stream
/// 0, then ends `done` with every match; fails_when=results are held to the end, a batch overflows
/// an envelope, or matches are lost at batch edges; seam=the daemon's socket and a real `git grep`
#[test]
fn search_streams_batches_then_ends() {
    let root = scratch("search-stream");
    git_init(&root);
    let line = format!("needle_xyz{}\n", "x".repeat(189));
    assert_eq!(line.len(), 200);
    for n in 0..3_000 {
        std::fs::write(root.join(format!("f{n:04}.txt")), &line).unwrap();
    }
    let mut client = Client::connect();
    let (results, ended) = search(&mut client, 1, &root, json!({}));
    assert_eq!(ended["reason"], "done", "{ended}");
    assert!(results.len() >= 2, "{} batches", results.len());
    assert_eq!(search_matches(&results), 3_000);
    assert_eq!(search_paths(&results).len(), 3_000);
}

/// Value: protects=the 5,000-match cap holds over the wire and says so; fails_when=the cap is off
/// or the end reason is `done`; seam=the daemon's socket and a real `git grep`
#[test]
fn search_caps_at_5000_and_says_so() {
    let root = scratch("search-cap");
    git_init(&root);
    std::fs::write(root.join("many.txt"), "needle_xyz\n".repeat(6_000)).unwrap();
    let mut client = Client::connect();
    let (results, ended) = search(&mut client, 1, &root, json!({}));
    assert_eq!(ended["reason"], "truncated", "{ended}");
    assert_eq!(search_matches(&results), 5_000);
}

/// Value: protects=an ignored file is searched only when asked; fails_when=include_ignored is
/// dropped on the way to git or ignored files are always searched; seam=the daemon's socket
#[test]
fn search_ignored_option() {
    let root = scratch("search-ignored");
    git_init(&root);
    std::fs::write(root.join(".gitignore"), ".env\n").unwrap();
    std::fs::write(root.join(".env"), "needle_xyz=1\n").unwrap();
    std::fs::write(root.join("a.txt"), "needle_xyz\n").unwrap();
    let mut client = Client::connect();
    let (results, ended) = search(&mut client, 1, &root, json!({}));
    assert_eq!(ended["reason"], "done", "{ended}");
    assert_eq!(search_paths(&results), names_set(&["a.txt"]));
    let (results, ended) = search(&mut client, 2, &root, json!({"include_ignored": true}));
    assert_eq!(ended["reason"], "done", "{ended}");
    assert_eq!(search_paths(&results), names_set(&[".env", "a.txt"]));
}

/// Value: protects=the Files field's globs reach git: a bare name matches at any depth and `!`
/// excludes a folder's files; fails_when=globs are dropped or excludes miss nested files; a bad
/// glob is refused as `InvalidPattern`; seam=the daemon's socket
#[test]
fn search_globs() {
    let root = scratch("search-globs");
    git_init(&root);
    std::fs::create_dir_all(root.join("app/models")).unwrap();
    std::fs::create_dir_all(root.join("vendor/x")).unwrap();
    std::fs::write(root.join("app/models/a.rb"), "needle_xyz\n").unwrap();
    std::fs::write(root.join("vendor/x/v.rb"), "needle_xyz\n").unwrap();
    std::fs::write(root.join("notes.txt"), "needle_xyz\n").unwrap();
    let mut client = Client::connect();
    let (results, _) = search(&mut client, 1, &root, json!({"globs": ["*.rb"]}));
    assert_eq!(
        search_paths(&results),
        names_set(&["app/models/a.rb", "vendor/x/v.rb"])
    );
    let (results, _) = search(&mut client, 2, &root, json!({"globs": ["*.rb", "!vendor"]}));
    assert_eq!(search_paths(&results), names_set(&["app/models/a.rb"]));
    let refused = client.request(&json!({
        "version": 9, "method": "search", "root": root, "subscription": 3,
        "query": "needle_xyz", "globs": ["../x"],
    }));
    assert!(refused["error"]["InvalidPattern"].is_string(), "{refused}");
}
