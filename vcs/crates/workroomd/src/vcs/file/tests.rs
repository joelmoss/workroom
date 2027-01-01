use super::*;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::process::Command;

/// A read as `read` makes it, with the daemon's own deadline, count and open.
fn read_file(
    root: &Path,
    relative: &str,
    mode: Symlinks,
    max_bytes: u64,
) -> Result<Vec<u8>, FileError> {
    read_file_with(
        root,
        relative,
        mode,
        max_bytes,
        FILESYSTEM_TIMEOUT,
        &ABANDONED_FILESYSTEM_OPERATIONS,
        open_read_file,
    )
    .map(|file| file.bytes)
}

/// Everything that is a plain request/reply, without a socket, answered in the version asked as
/// `dispatch` answers it.
fn execute(bytes: &[u8]) -> Value {
    match parse(bytes) {
        Ok(request) => reply(request.version, handle(&request).0),
        Err(error) => reply(MIN_FILE_SERVICE_VERSION, Err(error)),
    }
}

fn send_binary(header: &Value, data: &[u8]) -> Value {
    let mut bytes = serde_json::to_vec(header).unwrap();
    bytes.push(0);
    bytes.extend_from_slice(data);
    execute(&bytes)
}

// Value: protects=an invalid or truncated binary save never reaches a filesystem mutation;
// fails_when=decoding trusts a declared size, mixed representation, hash or stale disk guard;
// seam=the same parse and request worker as dispatch, with real replacements in a scratch repo
#[test]
fn binary_saves_validate_the_body_before_atomic_replacement() {
    let root = scratch("binary-save");
    let path = root.join("file");
    std::fs::write(&path, b"base").unwrap();
    let next = b"new\0bytes".repeat(20_000);
    let compressed = lz4_flex::block::compress(&next);
    let header = json!({
        "version": 7, "method": "write", "root": root, "path": "file",
        "expected_sha256": sha256_hex(b"base"), "payload": "lz4",
        "payload_size": next.len(), "payload_sha256": sha256_hex(&next),
    });
    for (key, value) in [
        ("version", json!(6)),
        ("content", json!("")),
        ("payload", json!("raw")),
        ("payload_sha256", json!(sha256_hex(b"other"))),
        ("payload_size", json!(next.len() - 1)),
        ("payload_size", json!(next.len() + 1)),
        ("payload_size", json!(u64::MAX)),
    ] {
        let mut bad = header.clone();
        bad[key] = value;
        assert!(
            send_binary(&bad, &compressed).get("error").is_some(),
            "{bad}"
        );
    }
    assert!(
        send_binary(&header, &compressed[..10])
            .get("error")
            .is_some()
    );
    assert!(
        execute(&serde_json::to_vec(&header).unwrap())
            .get("error")
            .is_some()
    );
    let mut conflict = header.clone();
    conflict["expected_sha256"] = json!(sha256_hex(b"stale"));
    assert_eq!(
        send_binary(&conflict, &compressed)["error"]["Conflict"],
        sha256_hex(b"base")
    );
    assert_eq!(std::fs::read(&path).unwrap(), b"base");
    assert_eq!(
        send_binary(&header, &compressed)["result"]["sha256"],
        sha256_hex(&next)
    );
    assert_eq!(std::fs::read(&path).unwrap(), next);
}

fn delta_header(root: &Path, base: &[u8], target: &[u8]) -> Value {
    json!({
        "version": 8, "method": "write", "root": root, "path": "file",
        "expected_sha256": sha256_hex(base), "payload": "delta",
        "payload_size": target.len(), "payload_sha256": sha256_hex(target),
    })
}

fn edit(start: u32, end: u32, replacement: &[u8]) -> Vec<u8> {
    let mut bytes = start.to_be_bytes().to_vec();
    bytes.extend(end.to_be_bytes());
    bytes.extend((replacement.len() as u32).to_be_bytes());
    bytes.extend_from_slice(replacement);
    bytes
}

// Value: protects=disjoint changes use original byte offsets and a lost reply is safe to retry;
// fails_when=an earlier insertion shifts a later range, the link is replaced, or a retry
// applies the same edits again; seam=real atomic replacement through a symlink
#[test]
fn a_delta_replaces_the_link_target_once_and_preserves_its_mode() {
    use std::os::unix::fs::MetadataExt;
    let root = scratch("delta-save");
    let path = root.join("target");
    let base = b"abCDxy98765tail";
    let target = b"!ab\0xytail";
    std::fs::write(&path, base).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o750)).unwrap();
    symlink("target", root.join("file")).unwrap();
    let original = path.metadata().unwrap().ino();
    let header = delta_header(&root, base, target);
    let body = [edit(0, 0, b"!"), edit(2, 4, b"\0"), edit(6, 11, b"")].concat();
    let reply = send_binary(&header, &body);
    assert_eq!(
        reply,
        json!({"version": 8, "result": {
            "size": target.len(), "sha256": sha256_hex(target), "mode": 0o750,
        }})
    );
    assert!(root.join("file").is_symlink());
    let saved = path.metadata().unwrap();
    assert_ne!(saved.ino(), original);
    assert_eq!(saved.mode() & 0o7777, 0o750);
    assert_eq!(std::fs::read(&path).unwrap(), target);
    // The last deletion now extends beyond EOF. Only the original base had those bytes.
    assert_eq!(send_binary(&header, &body), reply);
    let mut wrong_size = header.clone();
    wrong_size["payload_size"] = json!(target.len() + 1);
    assert!(send_binary(&wrong_size, &body)["error"]["Unsupported"].is_string());
    let truncated = &body[..body.len() - 1];
    assert!(send_binary(&header, truncated)["error"]["Unsupported"].is_string());
    assert_eq!(path.metadata().unwrap().ino(), saved.ino());
}

// Value: protects=only a version 8 save against an existing file can use a delta;
// fails_when=read negotiation, a version 7 request or an absent guard admits it;
// seam=the wire parser and save worker
#[test]
fn deltas_require_version_eight_write_and_a_base_hash() {
    let root = scratch("delta-version");
    let mut header = delta_header(&root, b"", b"new");
    let body = edit(0, 0, b"new");
    let read = json!({
        "version": 8, "method": "read", "root": root, "path": "file",
        "symlinks": "follow", "max_bytes": MAX_READ_BYTES, "payload": "delta",
    });
    assert!(execute(&serde_json::to_vec(&read).unwrap())["error"]["Unsupported"].is_string());
    for (key, value) in [
        ("version", json!(7)),
        ("expected_sha256", json!(null)),
        ("expected_sha256", json!("bad")),
        ("expect_absent", json!(true)),
        ("content", json!("")),
    ] {
        let mut bad = header.clone();
        bad[key] = value;
        assert!(send_binary(&bad, &body)["error"]["Unsupported"].is_string());
    }
    assert!(send_binary(&header, &body)["error"]["NotFound"].is_string());
    header.as_object_mut().unwrap().remove("expected_sha256");
    header["expect_absent"] = json!(true);
    assert!(send_binary(&header, &body)["error"]["Unsupported"].is_string());
    assert!(!root.join("file").exists());
}

// Value: protects=neither malformed records nor an incorrect final size or hash can replace a file;
// fails_when=the decoder ignores a suffix, wraps a length, trusts a range or skips verification;
// seam=the request worker on a matching disk base
#[test]
fn invalid_deltas_leave_the_original_file_intact() {
    let root = scratch("delta-invalid");
    let path = root.join("file");
    std::fs::write(&path, b"base").unwrap();
    let header = delta_header(&root, b"base", b"b!e");
    let valid = edit(1, 3, b"!");
    let mut huge_count = valid.clone();
    huge_count[8..12].copy_from_slice(&u32::MAX.to_be_bytes());
    for body in [
        vec![],
        valid[..11].to_vec(),
        valid[..12].to_vec(),
        [valid.clone(), vec![0]].concat(),
        huge_count,
        edit(3, 1, b"!"),
        edit(1, 5, b"!"),
        edit(1, u32::MAX, b"!"),
        [valid.clone(), edit(2, 4, b"")].concat(),
        [valid.clone(), edit(0, 0, b"")].concat(),
    ] {
        let reply = send_binary(&header, &body);
        assert!(
            reply["error"]["Unsupported"].is_string(),
            "{body:?}: {reply}"
        );
    }
    for (key, value) in [
        ("payload_size", json!(1)),
        ("payload_size", json!(4)),
        ("payload_sha256", json!(sha256_hex(b"bad"))),
    ] {
        let mut bad = header.clone();
        bad[key] = value;
        assert!(send_binary(&bad, &valid)["error"]["Unsupported"].is_string());
    }
    let mut too_large = header;
    too_large["payload_size"] = json!(MAX_READ_BYTES + 1);
    assert!(send_binary(&too_large, &valid)["error"]["TooLarge"].is_string());
    assert_eq!(std::fs::read(&path).unwrap(), b"base");
}

// Value: protects=both delta limits are inclusive and independent of the final file size;
// fails_when=the decoder counts only replacements or accepts a 129th complete record;
// seam=valid writes differing only at each limit
#[test]
fn a_delta_accepts_at_most_128_edits_and_64_kib_including_headers() {
    let root = scratch("delta-limits");
    let path = root.join("file");
    let base = [b'a'; 129];
    std::fs::write(&path, base).unwrap();
    let edits = |count: u32| {
        (0..count)
            .flat_map(|i| edit(i, i + 1, b""))
            .collect::<Vec<_>>()
    };
    let header = delta_header(&root, &base, b"");
    assert!(send_binary(&header, &edits(129))["error"]["Unsupported"].is_string());
    let header = delta_header(&root, &base, b"a");
    assert_eq!(send_binary(&header, &edits(128))["result"]["size"], 1);
    let mut target = vec![b'x'; 64 * 1024 - 12 + 1];
    let save = |bytes: &[u8]| send_binary(&delta_header(&root, b"a", bytes), &edit(0, 1, bytes));
    assert!(save(&target)["error"]["TooLarge"].is_string());
    target.pop();
    assert_eq!(save(&target)["result"]["size"], target.len());
    assert_eq!(std::fs::read(path).unwrap(), target);
}

// Value: protects=external changes produce a usable conflict hash, even after the file grows;
// fails_when=the daemon hashes only a bounded prefix or applies stale ranges to changed bytes;
// seam=an edit inside the replaced range and an oversized file with a different final byte
#[test]
fn a_delta_checks_the_whole_base_even_when_the_disk_file_has_grown_too_large() {
    let root = scratch("delta-conflict");
    let path = root.join("file");
    let header = delta_header(&root, b"base", b"b!e");
    let body = edit(1, 3, b"!");
    // Applying the delta to these bytes would still produce the right target hash.
    std::fs::write(&path, b"bXXe").unwrap();
    let reply = send_binary(&header, &body);
    assert_eq!(reply["error"]["Conflict"], sha256_hex(b"bXXe"));
    assert_eq!(std::fs::read(&path).unwrap(), b"bXXe");
    let mut external = vec![0; MAX_READ_BYTES as usize];
    external.push(1);
    std::fs::write(&path, &external).unwrap();
    let reply = send_binary(&header, &body);
    assert_eq!(reply["error"]["Conflict"], sha256_hex(&external));
    assert_eq!(std::fs::read(path).unwrap(), external);
}

// Value: protects=only opt-in reads send a binary body and only useful compression is used;
// fails_when=a conditional match sends the bytes again or a caller gets an unrequested codec;
// seam=the read worker, before envelope chunking
#[test]
fn binary_reads_respect_the_requested_encoding_and_conditional_hash() {
    let root = scratch("binary-read");
    let path = root.join("file");
    let source = b"let answer = 42\n".repeat(10_000);
    std::fs::write(&path, &source).unwrap();
    let mut header = json!({
        "version": 7, "method": "read", "root": root, "path": "file",
        "symlinks": "follow", "max_bytes": MAX_READ_BYTES, "payload": "lz4",
    });
    let get = |header: &Value| {
        let request = parse(&serde_json::to_vec(header).unwrap()).unwrap();
        let (result, body) = handle(&request);
        (result.unwrap(), body)
    };
    let (metadata, bytes) = get(&header);
    assert!(metadata.get("content").is_none());
    assert_eq!(metadata["payload"], "lz4");
    assert_eq!(metadata["size"], source.len());
    assert_eq!(metadata["sha256"], sha256_hex(&source));
    assert_eq!(
        lz4_flex::block::decompress(&bytes.unwrap(), source.len()).unwrap(),
        source
    );
    header["payload"] = json!("raw");
    assert_eq!(get(&header).1.unwrap(), source);
    header["known_sha256"] = json!(sha256_hex(&source));
    let (same, bytes) = get(&header);
    assert_eq!(same["unchanged"], true);
    assert!(same.get("payload").is_none() && bytes.is_none());
    header["payload"] = json!("lz4");
    std::fs::write(&path, []).unwrap();
    let (empty, bytes) = get(&header);
    assert_eq!(empty["payload"], "raw");
    assert_eq!(bytes, Some(vec![]));
}

/// A directory of this run's own, removed when the test ends. The tests compare real paths, and
/// /tmp is a symlink on macOS.
fn scratch(name: &str) -> crate::commands::Scratch {
    crate::commands::Scratch::resolved(&format!("wr-file-test-{name}"))
}

fn git(root: &Path, args: &[&str]) {
    assert!(
        Command::new("git")
            .args(args)
            .current_dir(root)
            .status()
            .unwrap()
            .success()
    );
}

#[test]
fn a_regular_file_reads_under_both_policies() {
    let root = scratch("regular");
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(root.join("src/a.txt"), b"hello").unwrap();
    for mode in [Symlinks::FollowWithinRoot, Symlinks::Refuse] {
        assert_eq!(read_file(&root, "src/a.txt", mode, 100).unwrap(), b"hello");
    }
    std::fs::write(root.join("empty"), b"").unwrap();
    assert!(
        read_file(&root, "empty", Symlinks::Refuse, 100)
            .unwrap()
            .is_empty()
    );
}

#[test]
fn a_link_inside_the_root_is_followed_by_the_viewer_and_refused_for_diffs() {
    let root = scratch("inside");
    std::fs::write(root.join("real.txt"), b"data").unwrap();
    symlink("real.txt", root.join("alias.txt")).unwrap();
    assert_eq!(
        read_file(&root, "alias.txt", Symlinks::FollowWithinRoot, 100).unwrap(),
        b"data"
    );
    assert_eq!(
        read_file(&root, "alias.txt", Symlinks::Refuse, 100),
        Err(FileError::Refused("symbolic link".into()))
    );
}

#[test]
fn a_link_out_of_the_root_is_refused_under_both_policies() {
    let root = scratch("escape");
    let outside = scratch("escape-outside");
    std::fs::write(outside.join("secret"), b"top secret").unwrap();
    symlink(outside.join("secret"), root.join("notes")).unwrap();
    for mode in [Symlinks::FollowWithinRoot, Symlinks::Refuse] {
        assert!(
            matches!(
                read_file(&root, "notes", mode, 100),
                Err(FileError::Refused(_))
            ),
            "{mode:?}"
        );
    }
}

#[test]
fn a_directory_link_out_of_the_root_is_refused_even_when_the_leaf_is_a_plain_file() {
    let root = scratch("dirlink");
    let outside = scratch("dirlink-outside");
    std::fs::write(outside.join("secret"), b"top secret").unwrap();
    symlink(&outside, root.join("linked")).unwrap();
    // The leaf `secret` is a regular file, so `O_NOFOLLOW` alone would let this through.
    for mode in [Symlinks::FollowWithinRoot, Symlinks::Refuse] {
        assert!(
            matches!(
                read_file(&root, "linked/secret", mode, 100),
                Err(FileError::Refused(_))
            ),
            "{mode:?}"
        );
    }
}

#[test]
fn a_sibling_directory_sharing_the_roots_name_prefix_is_outside_it() {
    let parent = scratch("prefix");
    let root = parent.join("repo");
    let sibling = parent.join("repo-other");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::create_dir_all(&sibling).unwrap();
    std::fs::write(sibling.join("x"), b"x").unwrap();
    symlink(sibling.join("x"), root.join("x")).unwrap();
    assert!(matches!(
        read_file(&root, "x", Symlinks::FollowWithinRoot, 100),
        Err(FileError::Refused(_))
    ));
}

#[test]
fn a_fifo_is_refused_without_blocking() {
    let root = scratch("fifo");
    let path = std::ffi::CString::new(root.join("pipe").as_os_str().as_bytes()).unwrap();
    // SAFETY: `path` is a NUL-terminated string that outlives the call.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    let started = std::time::Instant::now();
    assert_eq!(
        read_file(&root, "pipe", Symlinks::FollowWithinRoot, 100),
        Err(FileError::Refused("not a regular file".into()))
    );
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn a_directory_is_not_a_readable_file() {
    let root = scratch("directory");
    std::fs::create_dir_all(root.join("sub")).unwrap();
    assert_eq!(
        read_file(&root, "sub", Symlinks::Refuse, 100),
        Err(FileError::Refused("not a regular file".into()))
    );
}

#[test]
fn a_missing_file_is_not_found() {
    let root = scratch("missing");
    assert!(matches!(
        read_file(&root, "nope", Symlinks::Refuse, 100),
        Err(FileError::NotFound(_))
    ));
}

#[test]
fn a_file_over_max_bytes_is_too_large_and_one_at_the_limit_is_not() {
    let root = scratch("large");
    std::fs::write(root.join("f"), vec![b'x'; 11]).unwrap();
    assert!(matches!(
        read_file(&root, "f", Symlinks::Refuse, 10),
        Err(FileError::TooLarge(_))
    ));
    assert_eq!(
        read_file(&root, "f", Symlinks::Refuse, 11).unwrap().len(),
        11
    );
}

#[test]
fn a_read_ceiling_above_the_services_is_rejected_not_clamped() {
    let root = scratch("ceiling");
    std::fs::write(root.join("f"), b"x").unwrap();
    let request = json!({
        "version": 1, "method": "read", "root": root, "path": "f",
        "symlinks": "refuse", "max_bytes": MAX_READ_BYTES + 1,
    });
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert!(
        reply["error"]["Unsupported"]
            .as_str()
            .unwrap()
            .contains("ceiling")
    );
}

#[test]
fn read_replies_carry_the_size_and_base64_content() {
    let root = scratch("reply");
    std::fs::write(root.join("f"), b"foobar").unwrap();
    let request = json!({
        "version": 1, "method": "read", "root": root, "path": "f",
        "symlinks": "follow_within_root", "max_bytes": 100,
    });
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert_eq!(reply["result"]["size"], 6);
    assert_eq!(reply["result"]["content"], "Zm9vYmFy");
}

#[test]
fn conditional_reads_and_config_batches_need_version_six() {
    let root = scratch("read-versions");
    std::fs::write(root.join("f"), b"x").unwrap();
    for version in 1..6 {
        for request in [
            json!({
                "version": version, "method": "read", "root": root, "path": "f",
                "symlinks": "follow", "max_bytes": 1, "known_sha256": sha256_hex(b"x"),
            }),
            json!({
                "version": version, "method": "read_configs", "root": root,
                "paths": [".editorconfig"],
            }),
        ] {
            let reply = execute(&serde_json::to_vec(&request).unwrap());
            assert_eq!(reply["version"], version, "{reply}");
            assert!(reply["error"]["Unsupported"].is_string(), "{reply}");
        }
    }
}

#[test]
fn a_conditional_read_requires_a_valid_hash_and_still_checks_size() {
    let root = scratch("read-known-hash");
    std::fs::write(root.join("f"), b"x").unwrap();
    let mut request = json!({
        "version": 6, "method": "read", "root": root, "path": "f",
        "symlinks": "follow", "max_bytes": 1,
    });
    for hash in [json!(null), json!(1), json!(""), json!("A".repeat(64))] {
        request["known_sha256"] = hash;
        let reply = execute(&serde_json::to_vec(&request).unwrap());
        assert!(reply["error"]["Unsupported"].is_string(), "{request}");
    }
    request["known_sha256"] = json!(sha256_hex(b"x"));
    request["max_bytes"] = json!(0);
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert!(reply["error"]["TooLarge"].is_string(), "{reply}");
}

#[test]
fn a_config_batch_requires_one_to_sixteen_relative_editorconfig_paths() {
    let root = scratch("config-paths");
    let mut request = json!({"version": 6, "method": "read_configs", "root": root});
    let refused = |request: &Value| {
        let reply = execute(&serde_json::to_vec(request).unwrap());
        assert!(reply["error"]["Unsupported"].is_string(), "{request}");
    };
    refused(&request);
    for paths in [
        json!([]),
        json!(vec![".editorconfig"; 17]),
        json!(".editorconfig"),
        json!([null]),
        json!([".editorconfig", "x.editorconfig"]),
        json!(["/.editorconfig"]),
        json!(["a/../.editorconfig"]),
        json!(["a/./.editorconfig"]),
        json!(["a\0/.editorconfig"]),
        json!([".editorconfig/"]),
    ] {
        request["paths"] = paths;
        refused(&request);
    }
    request["paths"] = json!([".editorconfig"]);
    request["root"] = json!("relative");
    refused(&request);
}

#[test]
fn a_config_batch_follows_links_and_keeps_a_place_for_each_unreadable_file() {
    let root = scratch("config-files");
    let outside = scratch("config-link");
    std::fs::write(outside.join("target"), b"shared").unwrap();
    symlink(outside.join("target"), root.join(".editorconfig")).unwrap();
    for folder in ["broken", "large", "empty", "pipe", "sub"] {
        std::fs::create_dir(root.join(folder)).unwrap();
    }
    symlink("missing", root.join("broken/.editorconfig")).unwrap();
    std::fs::write(root.join("large/.editorconfig"), vec![0; 64 * 1024 + 1]).unwrap();
    std::fs::write(root.join("empty/.editorconfig"), b"").unwrap();
    let fifo =
        std::ffi::CString::new(root.join("pipe/.editorconfig").as_os_str().as_bytes()).unwrap();
    // SAFETY: `fifo` is NUL-terminated and outlives the call.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    std::fs::write(root.join("sub/.editorconfig"), b"\xff").unwrap();
    let request = json!({
        "version": 6, "method": "read_configs", "root": root,
        "paths": ["broken/.editorconfig", ".editorconfig", "missing/.editorconfig",
                  "large/.editorconfig", "empty/.editorconfig", "pipe/.editorconfig",
                  "sub/.editorconfig"],
    });
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert_eq!(
        reply,
        json!({"version": 6, "result": {
            "contents": [null, "c2hhcmVk", null, null, "", null, "/w=="],
        }})
    );
}

#[test]
fn concurrent_reads_are_capped_and_a_finished_read_frees_its_slot() {
    static LOCAL: AtomicUsize = AtomicUsize::new(0);
    let held: Vec<_> = (0..MAX_CONCURRENT_READS)
        .map(|_| ReadSlot::acquire_from(&LOCAL, MAX_CONCURRENT_READS).unwrap())
        .collect();
    assert!(matches!(
        ReadSlot::acquire_from(&LOCAL, MAX_CONCURRENT_READS),
        Err(FileError::Busy(_))
    ));
    drop(held);
    assert!(ReadSlot::acquire_from(&LOCAL, MAX_CONCURRENT_READS).is_ok());
}

#[test]
fn a_full_tree_operation_pool_leaves_the_read_slots_free() {
    // The read slots are the shared `READS`, which the resolve cap test fills while it holds this.
    let _walks = walks_lock();
    let (tree, tree_max, tree_busy) = slot_pool("duplicate").unwrap();
    assert_eq!(tree_max, MAX_CONCURRENT_TREE_OPERATIONS);
    let held: Vec<_> = (0..tree_max)
        .map(|_| ReadSlot::acquire_in(tree, tree_max, tree_busy).unwrap())
        .collect();
    for method in ["duplicate", "delete"] {
        let (counter, max, busy) = slot_pool(method).unwrap();
        assert!(
            matches!(
                ReadSlot::acquire_in(counter, max, busy),
                Err(FileError::Busy(message)) if message == TREE_OPERATIONS_BUSY
            ),
            "{method} waits on the full tree pool"
        );
    }
    for method in [
        "read",
        "read_configs",
        "resolve",
        "write",
        "stat",
        "create_file",
        "create_directory",
        "rename",
    ] {
        let (counter, max, busy) = slot_pool(method).unwrap();
        assert!(
            ReadSlot::acquire_in(counter, max, busy).is_ok(),
            "{method} still gets a slot"
        );
    }
    drop(held);
    assert!(slot_pool("list").is_none());
}

#[test]
fn a_relative_path_that_climbs_is_rejected_before_any_io() {
    let root = scratch("climb");
    for path in ["../x", "a/../../x", "/etc/passwd", "", "a\0b"] {
        let request = json!({
            "version": 1, "method": "read", "root": root, "path": path,
            "symlinks": "refuse", "max_bytes": 10,
        });
        let reply = execute(&serde_json::to_vec(&request).unwrap());
        assert!(reply["error"]["Unsupported"].is_string(), "{path:?}");
    }
}

/// Every test that resolves, or moves `ABANDONED_FILESYSTEM_OPERATIONS`, takes this: `resolve`
/// reads the count, so one test holding it at the cap would refuse the others' resolves.
static WALKS_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn walks_lock() -> std::sync::MutexGuard<'static, ()> {
    WALKS_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn resolve_request(root: &Path, path: &str) -> Value {
    let _walks = walks_lock();
    let request = json!({"version": 1, "method": "resolve", "root": root, "path": path});
    execute(&serde_json::to_vec(&request).unwrap())
}

// Value: protects=a walk that hangs (a link onto a dead mount, #334) is answered at its
// deadline, with the text the app stops a click on, and the walk stays counted until it
// returns; fails_when=`with_deadline` waits for the walk, or miscounts one left
// behind; why_new=no other test makes a walk outlive its request; seam=none (the closure is
// the walk itself, as `resolve` passes it)
#[test]
fn a_walk_past_its_deadline_is_answered_then_and_counted_until_it_returns() {
    let _walks = walks_lock();
    let before = ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire);
    let (release, released) = std::sync::mpsc::channel::<()>();
    let started = std::time::Instant::now();
    // The walk waits for the release, but not forever: if `with_deadline` waited for it, the
    // test would fail on its elapsed time instead of hanging.
    let result = with_deadline(
        Duration::from_millis(100),
        RESOLVE_TIMED_OUT,
        &ABANDONED_FILESYSTEM_OPERATIONS,
        move || {
            let _ = released.recv_timeout(Duration::from_secs(5));
            Ok("late")
        },
    );
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "it waited for the walk"
    );
    // The literal, not `RESOLVE_TIMED_OUT`: the app matches this text
    // (`DaemonFileProvider.resolveTimedOut`), so changing it has to fail here.
    assert!(
        matches!(&result, Err(FileError::Io(message)) if message.starts_with("resolving timed out")),
        "{result:?}"
    );
    assert_eq!(
        ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire),
        before + 1
    );
    assert_eq!(filesystem_operations_left_behind(), before + 1);
    release.send(()).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire) != before
        && std::time::Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire),
        before,
        "a returned walk is still counted"
    );
    assert_eq!(
        with_deadline(
            Duration::from_secs(5),
            RESOLVE_TIMED_OUT,
            &ABANDONED_FILESYSTEM_OPERATIONS,
            || Ok(7)
        )
        .unwrap(),
        7
    );
    assert_eq!(
        ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire),
        before
    );
}

// Value: protects=a walk that panics is answered as an `Io` error naming the panic, rather than
// as a vanished thread or a hung request; fails_when=`with_deadline` stops catching the walk's
// panic (the answer becomes "ended without an answer"); why_new=no other test makes a walk
// panic; seam=none (the closure is the walk itself)
#[test]
fn a_walk_that_panics_is_answered_as_an_io_error() {
    let _walks = walks_lock();
    let before = ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire);
    let result: Result<u8, FileError> = with_deadline(
        Duration::from_secs(5),
        RESOLVE_TIMED_OUT,
        &ABANDONED_FILESYSTEM_OPERATIONS,
        || panic!("walk exploded"),
    );
    assert!(
        matches!(&result, Err(FileError::Io(message)) if message.contains("panicked")),
        "{result:?}"
    );
    assert_eq!(
        ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire),
        before
    );
}

// Value: protects=a walk that panics AFTER it was left behind still comes off the count, so one
// bad walk can't hold a hand-off off, or the resolve cap shut, until the daemon restarts;
// fails_when=the panic skips the state change that takes the count back; why_new=the
// returned-walk test only covers a walk that ends normally; seam=none
#[test]
fn a_walk_that_panics_after_its_deadline_is_still_taken_off_the_count() {
    let _walks = walks_lock();
    let before = ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire);
    let (release, released) = std::sync::mpsc::channel::<()>();
    let result: Result<u8, FileError> = with_deadline(
        Duration::from_millis(100),
        RESOLVE_TIMED_OUT,
        &ABANDONED_FILESYSTEM_OPERATIONS,
        move || {
            let _ = released.recv_timeout(Duration::from_secs(5));
            panic!("walk exploded late")
        },
    );
    assert!(
        matches!(&result, Err(FileError::Io(message)) if message.starts_with(RESOLVE_TIMED_OUT)),
        "{result:?}"
    );
    assert_eq!(filesystem_operations_left_behind(), before + 1);
    release.send(()).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire) != before
        && std::time::Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        ABANDONED_FILESYSTEM_OPERATIONS.load(Ordering::Acquire),
        before,
        "a panicked walk is still counted"
    );
}

// Value: protects=a read whose open stalls on a mount answers at its deadline, so the request
// thread, and the permit and read slot `dispatch` holds for it, is freed; the open left behind
// stays counted until it returns (#343); fails_when=`read_file_with` runs the open on the
// request thread, or does not count the stalled one; seam=the open is passed in and blocks on a
// channel, so no hung mount is needed, and the count is the test's own
#[test]
fn a_read_whose_open_stalls_answers_at_its_deadline() {
    static COUNT: AtomicUsize = AtomicUsize::new(0);
    let root = scratch("read-open-stall");
    let (release, released) = std::sync::mpsc::channel::<()>();
    let (answer, answered) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let result = read_file_with(
            &root,
            "f",
            Symlinks::FollowWithinRoot,
            10,
            Duration::from_millis(100),
            &COUNT,
            move |_: &Path, _: &str, _: Symlinks, _: u64| {
                let _ = released.recv_timeout(Duration::from_secs(10));
                Err(FileError::Io("the stalled open returned".into()))
            },
        );
        let _ = answer.send(result);
    });
    let result = answered
        .recv_timeout(Duration::from_secs(3))
        .expect("the read waited for its stalled open");
    assert!(
        matches!(&result, Err(FileError::Io(message)) if message.starts_with(READ_OPEN_TIMED_OUT)),
        "{result:?}"
    );
    assert_eq!(
        COUNT.load(Ordering::Acquire),
        1,
        "the stalled open is not counted"
    );
    release.send(()).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while COUNT.load(Ordering::Acquire) != 0 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        COUNT.load(Ordering::Acquire),
        0,
        "a returned open is still counted"
    );
}

// Value: protects=an ancestor on a stalled mount can't discard the nearer configuration;
// fails_when=the batch returns only the timeout; seam=block one read until after the reply.
#[test]
fn a_stalled_ancestor_keeps_completed_config_reads_and_stops_the_walk() {
    static COUNT: AtomicUsize = AtomicUsize::new(0);
    let (release, released) = std::sync::mpsc::channel::<()>();
    let (visited, visits) = std::sync::mpsc::channel();
    let result = read_config_batch(
        vec![
            "nearest".into(),
            "root".into(),
            "hung".into(),
            "unused".into(),
        ],
        Duration::from_secs(3),
        &COUNT,
        move |path| {
            visited.send(path.to_string()).unwrap();
            match path {
                "root" => Some(crate::util::base64(b"root=true\n")),
                "hung" => {
                    let _ = released.recv_timeout(Duration::from_secs(15));
                    None
                }
                _ => None,
            }
        },
    );
    assert_eq!(
        COUNT.load(Ordering::Acquire),
        1,
        "stalled worker not counted"
    );
    release.send(()).unwrap();
    assert_eq!(
        visits.into_iter().collect::<Vec<_>>(),
        ["nearest", "root", "hung"]
    );
    let reply = result.expect("the earlier config must survive the ancestor timeout");
    assert_eq!(reply["completed"], 2);
    assert_eq!(
        reply["contents"],
        json!([null, crate::util::base64(b"root=true\n")])
    );
}

// Value: protects=at the cap of workers left behind, resolves, reads and config batches are
// refused before they start another worker and go through again once one returns;
// fails_when=a method skips the cap, or the cap is not lifted;
// seam=the count is passed in, so the shared one other tests read is never moved
#[test]
fn at_the_worker_cap_resolves_and_reads_are_refused_until_one_returns() {
    static COUNT: AtomicUsize = AtomicUsize::new(0);
    let root = scratch("worker-cap");
    std::fs::create_dir_all(root.join("sub")).unwrap();
    std::fs::write(root.join("f"), b"hi").unwrap();
    let ask = |request: &Value| {
        let request = parse(&serde_json::to_vec(request).unwrap()).unwrap();
        reply(request.version, handle_with(&request, &COUNT).0)
    };
    let resolve = json!({"version": 1, "method": "resolve", "root": root, "path": "sub/../f"});
    let read = json!({
        "version": 1, "method": "read", "root": root, "path": "f",
        "symlinks": "follow_within_root", "max_bytes": 10,
    });
    let configs = json!({
        "version": 6, "method": "read_configs", "root": root, "paths": [".editorconfig"],
    });

    COUNT.store(MAX_ABANDONED_FILESYSTEM_OPERATIONS, Ordering::Release);
    // The literal texts, not the constants: the app matches them (`DaemonFileProvider`).
    assert_eq!(
        ask(&resolve)["error"]["Busy"],
        "too many earlier resolves are still walking"
    );
    assert_eq!(
        ask(&read)["error"]["Busy"],
        "too many earlier filesystem operations are still pending"
    );
    assert_eq!(
        ask(&configs)["error"]["Busy"],
        "too many earlier filesystem operations are still pending"
    );

    COUNT.store(MAX_ABANDONED_FILESYSTEM_OPERATIONS - 1, Ordering::Release);
    assert_eq!(ask(&resolve)["result"]["path"], "f");
    assert_eq!(ask(&read)["result"]["size"], 2);
    assert_eq!(ask(&configs)["result"]["contents"], json!([null]));
}

/// #327: `link/..` is the link TARGET's parent, which only the host can know.
#[test]
fn resolve_follows_a_link_before_its_parent_traversal() {
    let root = scratch("resolve-link");
    std::fs::create_dir_all(root.join("nested/dir")).unwrap();
    std::fs::write(root.join("nested/file.rb"), b"x").unwrap();
    std::fs::write(root.join("file.rb"), b"decoy").unwrap();
    symlink("nested/dir", root.join("link")).unwrap();
    assert_eq!(
        resolve_request(&root, "link/../file.rb")["result"]["path"],
        "nested/file.rb"
    );
    assert_eq!(
        resolve_request(&root, "./nested/./dir/../file.rb")["result"]["path"],
        "nested/file.rb"
    );
}

#[test]
fn resolve_refuses_a_path_that_climbs_the_root_before_any_io() {
    // The root does not exist, so any lookup would answer `NotFound`: `Unsupported` means
    // the path was refused before one.
    let root = std::env::temp_dir().join("wr-file-test-resolve-no-such-root");
    for path in [
        "..",
        "../x",
        "a/../../x",
        "./../x",
        "/etc/passwd",
        "",
        "a\0b",
    ] {
        let reply = resolve_request(&root, path);
        assert!(
            reply["error"]["Unsupported"].is_string(),
            "{path:?}: {reply}"
        );
    }
}

#[test]
fn resolve_refuses_a_link_out_of_the_root_and_the_root_itself() {
    let root = scratch("resolve-escape");
    let outside = scratch("resolve-escape-outside");
    std::fs::create_dir_all(outside.join("dir")).unwrap();
    std::fs::write(outside.join("secret"), b"top secret").unwrap();
    symlink(outside.join("dir"), root.join("out")).unwrap();
    std::fs::create_dir_all(root.join("sub")).unwrap();
    for path in ["out/../secret", "sub/.."] {
        let reply = resolve_request(&root, path);
        assert!(reply["error"]["Refused"].is_string(), "{path:?}: {reply}");
    }
}

// Value: protects=resolving works when the root the app names is itself a link (a symlinked
// home or a macOS /tmp), answering the path under the REAL root; fails_when=`resolve_path`
// compares against the root as given instead of its real path, refusing every click as
// outside the root; why_new=`scratch` canonicalizes every root, so no test names a link;
// seam=none
#[test]
fn resolve_works_when_the_root_is_itself_a_link() {
    let real = scratch("resolve-real-root");
    std::fs::create_dir_all(real.join("nested/dir")).unwrap();
    std::fs::write(real.join("nested/file.rb"), b"x").unwrap();
    symlink("nested/dir", real.join("link")).unwrap();
    let links = scratch("resolve-alias");
    let alias = links.join("root");
    symlink(&real, &alias).unwrap();
    let reply = resolve_request(&alias, "link/../file.rb");
    std::fs::remove_file(&alias).unwrap();
    assert_eq!(reply["result"]["path"], "nested/file.rb", "{reply}");
}

/// What comes before the last `..` must exist, since only the host can say where it leads.
/// What comes after it is `read`'s to judge, as it is for a path with no `..`.
#[test]
fn resolve_reports_a_missing_directory_before_the_parent_traversal_as_not_found() {
    let root = scratch("resolve-missing");
    std::fs::create_dir_all(root.join("sub")).unwrap();
    let reply = resolve_request(&root, "nope/../x");
    assert!(reply["error"]["NotFound"].is_string(), "{reply}");
    assert_eq!(
        resolve_request(&root, "sub/../nope")["result"]["path"],
        "nope"
    );
}

// Value: protects=a link AFTER the last `..` keeps its own name, as a plain click on it would
// (links before it come back as their target); fails_when=`resolve_path` canonicalizes the
// whole path and answers the link's target; why_new=the other cases have no link after the
// `..`; seam=none
#[test]
fn resolve_keeps_what_follows_the_last_parent_traversal_as_written() {
    let root = scratch("resolve-leaf-link");
    std::fs::create_dir_all(root.join("nested/dir")).unwrap();
    std::fs::create_dir_all(root.join("real")).unwrap();
    std::fs::write(root.join("nested/v2.rb"), b"x").unwrap();
    symlink("v2.rb", root.join("nested/current.rb")).unwrap();
    symlink("nested/dir", root.join("link")).unwrap();
    symlink("real", root.join("linkdir")).unwrap();
    assert_eq!(
        resolve_request(&root, "link/../current.rb")["result"]["path"],
        "nested/current.rb"
    );
    assert!(
        resolve_request(&root, "a/../linkdir/x.rb")["error"]["NotFound"].is_string(),
        "`a` is missing, so there is nothing to resolve the `..` against"
    );
    std::fs::create_dir_all(root.join("a")).unwrap();
    assert_eq!(
        resolve_request(&root, "a/../linkdir/x.rb")["result"]["path"],
        "linkdir/x.rb"
    );
}

// Value: protects=`resolve` and `read_configs` count against the same MAX_CONCURRENT_READS cap as
// `read`, because they follow links that can sit on a hung network mount;
// fails_when=`dispatch` stops taking a `ReadSlot` for either, so the request is no longer
// refused `Busy` while every slot is held; why_new=the other cap test drives `acquire_from` on
// its own counter and `execute` skips `dispatch`, so nothing pins which methods take a slot;
// seam=none (the tests that fill the shared slots hold `walks_lock`)
#[test]
fn only_version_seven_writes_get_a_distinct_refusal_while_every_read_slot_is_held() {
    // A resolve admitted here would read `ABANDONED_FILESYSTEM_OPERATIONS`, and the cap test's
    // `Busy` must not stand in for this one's.
    let _walks = walks_lock();
    #[derive(Clone, Default)]
    struct Capture(std::sync::Arc<std::sync::Mutex<Vec<u8>>>);
    impl std::io::Write for Capture {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let capture = Capture::default();
    let writer: SharedWriter =
        std::sync::Arc::new(std::sync::Mutex::new(Box::new(capture.clone())));
    let subscriptions =
        Subscriptions::new(std::sync::Arc::clone(&writer), std::sync::Arc::new(|| {}));
    let searches =
        search::Searches::new(std::sync::Arc::clone(&writer), std::sync::Arc::new(|| {}));
    let _held: Vec<_> = (0..MAX_CONCURRENT_READS)
        .map(|_| ReadSlot::acquire().unwrap())
        .collect();
    // Refuse before a worker even inspects the path or validates a write's guard.
    let root = std::env::temp_dir().join("wr-file-test-resolve-busy-no-such-root");
    for (request, kind) in [
        (
            json!({"version": 1, "method": "resolve", "root": root, "path": "f"}),
            "Busy",
        ),
        (
            json!({"version": 7, "method": "read_configs", "root": root, "paths": [".editorconfig"]}),
            "Busy",
        ),
        (
            json!({"version": 6, "method": "write", "root": root, "path": "f"}),
            "Busy",
        ),
        (
            json!({"version": 7, "method": "write", "root": root, "path": "f"}),
            "WriteSlotBusy",
        ),
    ] {
        capture.0.lock().unwrap().clear();
        let envelope = Envelope::new(Service::File, 1, serde_json::to_vec(&request).unwrap());
        dispatch(
            &mut rpc::PartialRequests::default(),
            &envelope,
            &writer,
            &subscriptions,
            &searches,
        );
        let mut decoder = wr_protocol::envelope::EnvelopeDecoder::new();
        decoder.push(&capture.0.lock().unwrap());
        let reply = decoder
            .next_envelope()
            .unwrap()
            .expect("the refusal is written before dispatch returns");
        let reply: Value = serde_json::from_slice(&reply.payload[1..]).unwrap();
        assert_eq!(reply["error"][kind], READS_BUSY, "{reply}");
    }
}

#[test]
fn unknown_fields_methods_and_versions_are_typed_errors() {
    for request in [
        json!({"version": 1, "method": "nope"}),
        json!({"version": FILE_SERVICE_VERSION + 1, "method": "capabilities"}),
        json!({"version": 0, "method": "capabilities"}),
        json!({"version": 1, "method": "capabilities", "argv": ["x"]}),
    ] {
        let reply = execute(&serde_json::to_vec(&request).unwrap());
        assert!(reply["error"]["Unsupported"].is_string(), "{request}");
        assert_eq!(reply["version"], MIN_FILE_SERVICE_VERSION, "{request}");
    }
    for version in MIN_FILE_SERVICE_VERSION..=FILE_SERVICE_VERSION {
        let reply = execute(
            &serde_json::to_vec(&json!({"version": version, "method": "capabilities"})).unwrap(),
        );
        assert_eq!(reply["version"], version);
        assert_eq!(reply["result"]["version"], version);
    }
}

// Value: protects=a save into a folder the daemon can't write is refused as not writable, and the
// refusal leaves nothing behind; fails_when=the temporary file is made somewhere else, or a
// permission failure answers `Io`; seam=a 0o555 folder
#[test]
fn a_write_into_an_unwritable_folder_is_refused_and_leaves_nothing() {
    use std::os::unix::fs::PermissionsExt;
    // SAFETY: `geteuid` has no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let root = scratch("write-sealed");
    std::fs::create_dir_all(root.join("sealed")).unwrap();
    std::fs::write(root.join("sealed/a.txt"), b"old").unwrap();
    std::fs::set_permissions(root.join("sealed"), std::fs::Permissions::from_mode(0o555)).unwrap();
    let result = write_file(
        &root,
        "sealed/a.txt",
        WriteContent::Full(std::borrow::Cow::Borrowed(b"new")),
        &sha256_hex(b"old"),
        &ABANDONED_FILESYSTEM_OPERATIONS,
    );
    std::fs::set_permissions(root.join("sealed"), std::fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(result, Err(FileError::Refused("not writable".into())));
    let names: Vec<_> = std::fs::read_dir(root.join("sealed"))
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(names, ["a.txt"]);
}

#[test]
fn a_git_component_is_found_in_any_case_and_only_as_a_whole_component() {
    for path in [".git", ".git/config", "sub/.GIT/HEAD", ".Git"] {
        assert!(has_git_component(Path::new(path)), "{path}");
    }
    for path in [
        "src/a.rs",
        ".gitignore",
        "x.git/config",
        ".github/workflows",
    ] {
        assert!(!has_git_component(Path::new(path)), "{path}");
    }
}

#[test]
fn git_listing_matches_git_ls_files_including_untracked_and_awkward_names() {
    let root = scratch("list");
    git(&root, &["init", "-q", "-b", "main"]);
    std::fs::write(root.join(".gitignore"), "ignored.txt\n").unwrap();
    std::fs::write(root.join("tracked.txt"), b"a").unwrap();
    std::fs::write(root.join("ignored.txt"), b"b").unwrap();
    std::fs::write(root.join("untracked.txt"), b"c").unwrap();
    std::fs::write(root.join("with\nnewline.txt"), b"d").unwrap();
    git(&root, &["add", ".gitignore", "tracked.txt"]);
    let request = json!({"version": 1, "method": "list", "backend": "git", "root": root});
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    let result = &reply["result"];
    assert_eq!(result["exit_code"], 0, "{reply}");
    let names: Vec<&str> = result["stdout"]
        .as_str()
        .unwrap()
        .split('\0')
        .filter(|name| !name.is_empty())
        .collect();
    assert!(names.contains(&"tracked.txt"));
    assert!(names.contains(&"untracked.txt"));
    assert!(names.contains(&"with\nnewline.txt"));
    assert!(!names.contains(&"ignored.txt"), "{names:?}");
}

/// A tracked file deleted from the working tree, which `--cached` still names, is not listed: a
/// delete from Files (or a shell) takes its row away at once (#902). A tracked file still there,
/// and an untracked one, still are.
#[test]
fn a_deleted_tracked_file_is_not_listed() {
    let root = scratch("list-deleted");
    git(&root, &["init", "-q", "-b", "main"]);
    std::fs::create_dir(root.join("src")).unwrap();
    std::fs::write(root.join("src/gone.rb"), b"a").unwrap();
    std::fs::write(root.join("kept.rb"), b"b").unwrap();
    git(&root, &["add", "src/gone.rb", "kept.rb"]);
    std::fs::remove_file(root.join("src/gone.rb")).unwrap();
    std::fs::write(root.join("new.rb"), b"c").unwrap();
    let request = json!({"version": 1, "method": "list", "backend": "git", "root": root});
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert_eq!(reply["result"]["exit_code"], 0, "{reply}");
    let mut names: Vec<&str> = reply["result"]["stdout"]
        .as_str()
        .unwrap()
        .split('\0')
        .filter(|name| !name.is_empty())
        .collect();
    names.sort_unstable();
    assert_eq!(names, ["kept.rb", "new.rb"], "{reply}");
}

/// The app still sends `shared_root` on every listing (a jj-era field the daemon ignores);
/// `Request` is `deny_unknown_fields`, so losing the ignored field would reject every listing.
#[test]
fn a_listing_naming_a_shared_root_still_runs() {
    let root = scratch("shared-root-list");
    git(&root, &["init", "-q", "-b", "main"]);
    let request = json!({
        "version": 1, "method": "list", "backend": "git", "root": root, "shared_root": root,
    });
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert_eq!(reply["result"]["exit_code"], 0, "{reply}");
}

#[test]
fn a_repository_fsmonitor_never_runs_during_a_listing() {
    let root = scratch("fsmonitor");
    git(&root, &["init", "-q", "-b", "main"]);
    std::fs::write(root.join("tracked.txt"), b"a").unwrap();
    git(&root, &["add", "tracked.txt"]);
    let marker = root.join("ran");
    let hook = root.join(".git/fsmonitor.sh");
    std::fs::write(&hook, format!("#!/bin/sh\ntouch '{}'\n", marker.display())).unwrap();
    std::fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    git(&root, &["config", "core.fsmonitor", hook.to_str().unwrap()]);
    std::fs::write(root.join("untracked.txt"), b"c").unwrap();
    let request = json!({"version": 1, "method": "list", "backend": "git", "root": root});
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    assert_eq!(reply["result"]["exit_code"], 0, "{reply}");
    assert!(
        !marker.exists(),
        "a .git/config fsmonitor ran during a listing"
    );
}

#[test]
fn listing_outside_a_repository_reports_the_tools_own_failure() {
    let root = scratch("not-a-repo");
    let request = json!({"version": 1, "method": "list", "backend": "git", "root": root});
    let reply = execute(&serde_json::to_vec(&request).unwrap());
    let exit_code = reply["result"]["exit_code"].as_i64();
    assert!(exit_code.is_some_and(|code| code != 0), "{reply}");
}

fn listed_names(reply: &Value) -> Vec<String> {
    assert_eq!(reply["result"]["exit_code"], 0, "{reply}");
    reply["result"]["stdout"]
        .as_str()
        .unwrap()
        .split('\0')
        .filter(|name| !name.is_empty())
        .map(String::from)
        .collect()
}

/// The ignored listing names each ignored folder once, however much it holds, and never the
/// tracked or untracked-but-not-ignored files `list` already names (#901).
#[test]
fn the_ignored_listing_names_ignored_files_and_each_ignored_folder_once() {
    let root = scratch("list-ignored");
    git(&root, &["init", "-q", "-b", "main"]);
    std::fs::write(
        root.join(".gitignore"),
        "node_modules/\n.env\n*.log\nbuild\n",
    )
    .unwrap();
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(root.join("src/main.rs"), b"a").unwrap();
    std::fs::write(root.join("src/debug.log"), b"b").unwrap();
    std::fs::write(root.join(".env"), b"SECRET=1").unwrap();
    std::fs::write(root.join("untracked.txt"), b"c").unwrap();
    // A big ignored folder, nested deep: one entry, whatever it holds.
    for package in 0..200 {
        let dir = root.join(format!("node_modules/pkg{package}/lib"));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("index.js"), b"x").unwrap();
    }
    // An ignored folder holding a tracked file: git walks it and names its ignored parts.
    std::fs::create_dir_all(root.join("build/out")).unwrap();
    std::fs::write(root.join("build/keep"), b"k").unwrap();
    std::fs::write(root.join("build/out/app"), b"o").unwrap();
    git(&root, &["add", ".gitignore", "src/main.rs"]);
    git(&root, &["add", "-f", "build/keep"]);
    let request = json!({"version": 1, "method": "list_ignored", "root": root});
    let mut names = listed_names(&execute(&serde_json::to_vec(&request).unwrap()));
    names.sort();
    assert_eq!(
        names,
        [".env", "build/out/", "node_modules/", "src/debug.log"],
        "tracked, untracked and the insides of an ignored folder are not ignored entries"
    );
}

#[test]
fn the_ignored_listing_never_runs_a_repository_fsmonitor() {
    let root = scratch("ignored-fsmonitor");
    git(&root, &["init", "-q", "-b", "main"]);
    let marker = root.join("ran");
    let hook = root.join(".git/fsmonitor.sh");
    std::fs::write(&hook, format!("#!/bin/sh\ntouch '{}'\n", marker.display())).unwrap();
    std::fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    git(&root, &["config", "core.fsmonitor", hook.to_str().unwrap()]);
    std::fs::write(root.join(".gitignore"), "*.log\n").unwrap();
    std::fs::write(root.join("a.log"), b"l").unwrap();
    let request = json!({"version": 1, "method": "list_ignored", "root": root});
    assert_eq!(
        listed_names(&execute(&serde_json::to_vec(&request).unwrap())),
        ["a.log"]
    );
    assert!(
        !marker.exists(),
        "a .git/config fsmonitor ran during a listing"
    );
}

fn list_directory_request(root: &Path, path: &str) -> Value {
    let request = json!({"version": 1, "method": "list_directory", "root": root, "path": path});
    execute(&serde_json::to_vec(&request).unwrap())
}

#[test]
fn a_folder_lists_one_level_with_hidden_entries_and_what_each_link_leads_to() {
    let root = scratch("list-directory");
    let outside = scratch("list-directory-elsewhere");
    let modules = root.join("node_modules");
    std::fs::create_dir_all(modules.join("left-pad/lib")).unwrap();
    std::fs::create_dir_all(modules.join(".bin")).unwrap();
    std::fs::write(modules.join(".package-lock.json"), b"{}").unwrap();
    std::fs::write(modules.join("left-pad/lib/index.js"), b"x").unwrap();
    // pnpm's layout: a package is a link into the store beside it.
    symlink("left-pad", modules.join("alias")).unwrap();
    symlink("left-pad/lib/index.js", modules.join("main.js")).unwrap();
    symlink(&*outside, modules.join("linked")).unwrap();
    symlink("gone", modules.join("dangling")).unwrap();
    symlink("..", modules.join("app")).unwrap();
    let reply = list_directory_request(&root, "node_modules/");
    assert_eq!(
        reply["result"]["entries"],
        json!([
            {"name": ".bin", "directory": true},
            {"name": ".package-lock.json", "directory": false},
            {"name": "alias", "directory": true,
             "link": {"kind": "inside", "target": "node_modules/left-pad"}},
            {"name": "app", "directory": false,
             "link": {"kind": "outside", "target": ".."}},
            {"name": "dangling", "directory": false,
             "link": {"kind": "broken", "target": "gone"}},
            {"name": "left-pad", "directory": true},
            {"name": "linked", "directory": false,
             "link": {"kind": "outside", "target": outside.to_str().unwrap()}},
            {"name": "main.js", "directory": false,
             "link": {"kind": "inside", "target": "node_modules/left-pad/lib/index.js"}},
        ]),
        "{reply}"
    );
    // A followed link reads what it leads to.
    let followed = list_directory_request(&root, "node_modules/alias/lib");
    assert_eq!(
        followed["result"]["entries"],
        json!([{"name": "index.js", "directory": false}]),
        "{followed}"
    );
    let nested = list_directory_request(&root, "node_modules/left-pad/lib");
    assert_eq!(
        nested["result"]["entries"],
        json!([{"name": "index.js", "directory": false}])
    );
}

#[test]
fn a_folder_listing_stays_inside_the_root() {
    let root = scratch("list-directory-escape");
    let outside = scratch("list-directory-outside");
    std::fs::create_dir_all(root.join("inside/real")).unwrap();
    std::fs::create_dir_all(outside.join("deeper")).unwrap();
    std::fs::write(root.join("file"), b"f").unwrap();
    symlink(&*outside, root.join("out")).unwrap();
    symlink(&*outside, root.join("inside/out")).unwrap();
    symlink("real", root.join("inside/alias")).unwrap();
    symlink("..", root.join("inside/up")).unwrap();
    for path in ["out", "inside/out"] {
        let reply = list_directory_request(&root, path);
        assert_eq!(
            reply["error"]["Refused"], "outside the repository root",
            "{path}: {reply}"
        );
    }
    // A link to the root is not followed: git lists the root.
    let reply = list_directory_request(&root, "inside/up");
    assert_eq!(
        reply["error"]["Refused"], "the repository root itself",
        "{reply}"
    );
    // A link that stays inside is followed.
    let reply = list_directory_request(&root, "inside/alias");
    assert_eq!(reply["result"]["entries"], json!([]), "{reply}");
    // A link on the way, not at the leaf: the descriptor check catches it.
    let reply = list_directory_request(&root, "out/deeper");
    assert_eq!(
        reply["error"]["Refused"], "outside the repository root",
        "{reply}"
    );
    assert!(list_directory_request(&root, "file")["error"]["Refused"].is_string());
    assert!(list_directory_request(&root, "missing")["error"]["NotFound"].is_string());
    for path in ["", "/etc", "../x", "inside/../inside", "./inside"] {
        let reply = list_directory_request(&root, path);
        assert!(reply["error"]["Unsupported"].is_string(), "{path}: {reply}");
    }
}

#[test]
fn a_folder_over_the_entry_cap_is_refused_rather_than_cut_short() {
    let root = scratch("list-directory-cap");
    std::fs::create_dir_all(root.join("many")).unwrap();
    for index in 0..5 {
        std::fs::write(root.join(format!("many/{index}")), b"").unwrap();
    }
    assert_eq!(read_directory(&root, "many", 5).unwrap().len(), 5);
    assert!(matches!(
        read_directory(&root, "many", 4),
        Err(FileError::ListingTruncated(_))
    ));
}

/// `stat` (#906) tells a file, with its size, from a folder and from nothing, following links
/// wherever they lead, a link to nothing being nothing; it takes `read`'s path rule, and needs
/// version 4.
#[test]
fn stat_tells_a_file_from_a_folder_and_from_nothing() {
    let root = scratch("stat");
    let outside = scratch("stat-outside");
    std::fs::write(root.join("a.txt"), b"hello").unwrap();
    std::fs::create_dir(root.join("src")).unwrap();
    symlink(&*outside, root.join("out")).unwrap();
    symlink(root.join("gone"), root.join("dangling")).unwrap();
    let stat = |path: &str, version: u32| {
        execute(
            &serde_json::to_vec(&json!({"version": version, "method": "stat",
                                        "root": root.to_str().unwrap(), "path": path}))
            .unwrap(),
        )
    };
    let kind = |path: &str| stat(path, 4)["result"].clone();
    let real = |path: &Path| {
        std::fs::canonicalize(path)
            .unwrap()
            .to_str()
            .unwrap()
            .to_owned()
    };
    assert_eq!(
        kind("a.txt"),
        json!({"kind": "file", "size": 5, "real": real(&root.join("a.txt"))})
    );
    assert_eq!(
        kind("src"),
        json!({"kind": "directory", "size": null, "real": real(&root.join("src"))})
    );
    // A link answers where it leads, out of the root too.
    assert_eq!(
        kind("out"),
        json!({"kind": "directory", "size": null, "real": real(&outside)})
    );
    let missing = json!({"kind": "missing", "size": null, "real": null});
    assert_eq!(kind("missing"), missing);
    assert_eq!(kind("a.txt/missing"), missing);
    assert_eq!(kind("dangling"), missing);
    for refused in ["../a.txt", "/etc/hosts", "src/../a.txt", ""] {
        assert!(
            stat(refused, 4)["error"]["Unsupported"].is_string(),
            "{refused}"
        );
    }
    // The app asks with the path's own folder as the root: a folder that is gone is nothing there.
    let gone = execute(
        &serde_json::to_vec(&json!({"version": 4, "method": "stat",
                                    "root": root.join("gone").to_str().unwrap(), "path": "a"}))
        .unwrap(),
    );
    assert_eq!(gone["result"], missing, "{gone}");
    let old = stat("a.txt", 3);
    assert_eq!(old["version"], 3);
    assert_eq!(
        old["error"]["Unsupported"],
        "stat needs file service version 4"
    );
}
