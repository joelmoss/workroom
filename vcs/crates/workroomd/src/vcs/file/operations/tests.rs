use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};

/// A directory of this run's own, removed when the test ends, symlink-resolved (/tmp is a link on
/// macOS).
fn scratch(name: &str) -> crate::commands::Scratch {
    crate::commands::Scratch::resolved(&format!("wr-file-op-test-{name}"))
}

/// A request as `dispatch` answers it, without a socket.
fn execute(request: &Value) -> Value {
    match parse(&serde_json::to_vec(request).unwrap()) {
        Ok(request) => reply(request.version, handle(&request)),
        Err(error) => reply(MIN_FILE_SERVICE_VERSION, Err(error)),
    }
}

/// `method` on `path` under `root`, at version 5.
fn operate(root: &Path, method: &str, path: &str) -> Value {
    execute(&json!({"version": 5, "method": method, "root": root.to_str().unwrap(), "path": path}))
}

fn rename(root: &Path, path: &str, to: &str) -> Value {
    execute(
        &json!({"version": 5, "method": "rename", "root": root.to_str().unwrap(),
                    "path": path, "to": to}),
    )
}

fn mode_of(path: &Path) -> u32 {
    std::fs::symlink_metadata(path)
        .unwrap()
        .permissions()
        .mode()
        & 0o7777
}

fn names(folder: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(folder)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    names
}

fn make_fifo(path: &Path) {
    let path = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: `path` is NUL-terminated and outlives the call.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o644) }, 0);
}

const METHODS: [&str; 5] = [
    "create_file",
    "create_directory",
    "rename",
    "duplicate",
    "delete",
];

// MARK: The version gate and the wire

#[test]
fn every_new_method_needs_version_five() {
    let root = scratch("gate");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    for method in METHODS {
        for version in 1..5 {
            let answer = execute(&json!({"version": version, "method": method,
                "root": root.to_str().unwrap(), "path": "a.txt", "to": "b.txt"}));
            assert_eq!(answer["version"], version, "{answer}");
            assert_eq!(
                answer["error"]["Unsupported"],
                format!("{method} needs file service version 5"),
                "{answer}"
            );
        }
    }
    // Nothing was touched.
    assert_eq!(names(&root), ["a.txt"]);
}

#[test]
fn version_five_is_answered_in_five_and_six_is_foreign() {
    let five = execute(&json!({"version": 5, "method": "capabilities"}));
    assert_eq!(five["version"], 5);
    assert_eq!(five["result"]["version"], 5);
    let six = execute(&json!({"version": 6, "method": "capabilities"}));
    assert_eq!(
        six["error"]["Unsupported"],
        "unsupported file service version"
    );
}

#[test]
fn an_exists_error_is_externally_tagged_with_the_path() {
    let root = scratch("exists-wire");
    std::fs::write(root.join("a.txt"), b"").unwrap();
    let answer = operate(&root, "create_file", "a.txt");
    assert_eq!(answer, json!({"version": 5, "error": {"Exists": "a.txt"}}));
}

#[test]
fn a_missing_path_or_destination_is_unsupported() {
    let root = scratch("missing-params");
    for method in METHODS {
        let answer =
            execute(&json!({"version": 5, "method": method, "root": root.to_str().unwrap()}));
        assert_eq!(answer["error"]["Unsupported"], "missing path", "{answer}");
    }
    std::fs::write(root.join("a"), b"").unwrap();
    let answer = operate(&root, "rename", "a");
    assert_eq!(answer["error"]["Unsupported"], "missing to", "{answer}");
}

// MARK: Containment

#[test]
fn a_path_out_of_the_root_or_into_git_is_refused_for_every_method() {
    let root = scratch("contain");
    let outside = scratch("contain-outside");
    std::fs::write(outside.join("secret"), b"top").unwrap();
    std::fs::create_dir(root.join(".git")).unwrap();
    std::fs::write(root.join(".git/config"), b"c").unwrap();
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    symlink(&*outside, root.join("out")).unwrap();
    let refused = |answer: &Value, reason: &str| {
        assert_eq!(answer["error"]["Refused"], reason, "{answer}");
    };
    for method in METHODS {
        let act = |path: &str| {
            if method == "rename" {
                rename(&root, path, "moved")
            } else {
                operate(&root, method, path)
            }
        };
        refused(&act("../x"), "outside the repository root");
        refused(&act("a/../../x"), "outside the repository root");
        refused(&act("/etc/hosts"), "outside the repository root");
        refused(&act(".git/config"), "inside .git");
        refused(&act(".GIT/config"), "inside .git");
        refused(&act("sub/.Git"), "inside .git");
        refused(&act("out/secret"), "outside the repository root");
        refused(&act("out/new"), "outside the repository root");
    }
    // The destination of a rename is judged alike.
    refused(
        &rename(&root, "a.txt", "../x"),
        "outside the repository root",
    );
    refused(
        &rename(&root, "a.txt", "/tmp/x"),
        "outside the repository root",
    );
    refused(&rename(&root, "a.txt", ".git/x"), "inside .git");
    refused(&rename(&root, "a.txt", ".GIT"), "inside .git");
    refused(
        &rename(&root, "a.txt", "out/x"),
        "outside the repository root",
    );
    assert_eq!(names(&outside), ["secret"]);
    assert_eq!(std::fs::read(outside.join("secret")).unwrap(), b"top");
    assert!(root.join("a.txt").exists());
    assert_eq!(names(&root.join(".git")), ["config"]);
}

#[test]
fn the_root_itself_is_refused() {
    let parent = scratch("root-itself");
    let root = parent.join("repo");
    std::fs::create_dir(&root).unwrap();
    // A folder in the root whose parent leads above it: `up/repo` names the root.
    symlink("..", root.join("up")).unwrap();
    for method in METHODS {
        let answer = if method == "rename" {
            rename(&root, "up/repo", "x")
        } else {
            operate(&root, method, "up/repo")
        };
        assert_eq!(
            answer["error"]["Refused"], "the repository root itself",
            "{method}: {answer}"
        );
    }
    assert_eq!(
        rename(&root, "up", "up/repo")["error"]["Refused"],
        "the repository root itself"
    );
    assert!(root.is_dir());
}

// MARK: create_file and create_directory

#[test]
fn create_file_makes_an_empty_file_with_mode_0644_and_any_missing_folders() {
    let root = scratch("create-file");
    // A umask that would take bits off both modes, were they not set with `fchmod`. Only the
    // "other" bits, so another test running in this process meanwhile still writes its files.
    // SAFETY: `umask` has no preconditions; restored below.
    let old = unsafe { libc::umask(0o027) };
    let answer = operate(&root, "create_file", "components/ui/Button.tsx");
    let flat = operate(&root, "create_file", "top.txt");
    // SAFETY: as above.
    unsafe { libc::umask(old) };
    assert_eq!(
        answer,
        json!({"version": 5, "result": {"path": "components/ui/Button.tsx"}})
    );
    assert_eq!(flat["result"]["path"], "top.txt", "{flat}");
    let file = root.join("components/ui/Button.tsx");
    assert!(std::fs::symlink_metadata(&file).unwrap().is_file());
    assert_eq!(std::fs::read(&file).unwrap(), b"");
    assert_eq!(mode_of(&file), 0o644);
    assert_eq!(mode_of(&root.join("top.txt")), 0o644);
    assert_eq!(mode_of(&root.join("components")), 0o755);
    assert_eq!(mode_of(&root.join("components/ui")), 0o755);
}

#[test]
fn create_directory_makes_a_folder_with_mode_0755_and_any_missing_folders() {
    let root = scratch("create-dir");
    let answer = operate(&root, "create_directory", "a/b/c");
    assert_eq!(answer, json!({"version": 5, "result": {"path": "a/b/c"}}));
    for folder in ["a", "a/b", "a/b/c"] {
        assert!(root.join(folder).is_dir(), "{folder}");
        assert_eq!(mode_of(&root.join(folder)), 0o755, "{folder}");
    }
}

#[test]
fn creating_over_any_existing_name_is_exists_and_changes_nothing() {
    let root = scratch("create-exists");
    std::fs::write(root.join("file"), b"keep").unwrap();
    std::fs::create_dir(root.join("folder")).unwrap();
    symlink("nowhere", root.join("dangling")).unwrap();
    for method in ["create_file", "create_directory"] {
        for name in ["file", "folder", "dangling"] {
            let answer = operate(&root, method, name);
            assert_eq!(answer["error"]["Exists"], name, "{method} {name}: {answer}");
        }
    }
    // Even when the file there is empty, as the new one would be.
    std::fs::write(root.join("empty"), b"").unwrap();
    assert_eq!(
        operate(&root, "create_file", "empty")["error"]["Exists"],
        "empty"
    );
    assert_eq!(std::fs::read(root.join("file")).unwrap(), b"keep");
    assert_eq!(
        std::fs::read_link(root.join("dangling")).unwrap(),
        Path::new("nowhere")
    );
    assert!(!root.join("nowhere").exists());
}

#[test]
fn creating_under_a_file_is_refused() {
    let root = scratch("create-under-file");
    std::fs::write(root.join("file"), b"").unwrap();
    let answer = operate(&root, "create_file", "file/x");
    assert_eq!(answer["error"]["Refused"], "not a folder", "{answer}");
}

#[test]
fn creating_through_a_link_to_a_folder_inside_the_root_follows_it() {
    let root = scratch("create-through-link");
    std::fs::create_dir(root.join("real")).unwrap();
    symlink("real", root.join("alias")).unwrap();
    let answer = operate(&root, "create_file", "alias/new.txt");
    assert_eq!(answer["result"]["path"], "alias/new.txt", "{answer}");
    assert!(root.join("real/new.txt").is_file());
}

// MARK: rename

#[test]
fn rename_moves_a_file_and_a_folder() {
    let root = scratch("rename");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    std::fs::create_dir_all(root.join("dir/inner")).unwrap();
    std::fs::create_dir(root.join("other")).unwrap();
    assert_eq!(
        rename(&root, "a.txt", "b.txt"),
        json!({"version": 5, "result": {"path": "b.txt"}})
    );
    assert_eq!(std::fs::read(root.join("b.txt")).unwrap(), b"a");
    assert!(!root.join("a.txt").exists());
    assert_eq!(
        rename(&root, "dir", "other/moved")["result"]["path"],
        "other/moved"
    );
    assert!(root.join("other/moved/inner").is_dir());
}

#[test]
fn rename_never_replaces() {
    let root = scratch("rename-excl");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    std::fs::write(root.join("b.txt"), b"b").unwrap();
    std::fs::create_dir(root.join("dir")).unwrap();
    symlink("nowhere", root.join("dangling")).unwrap();
    for to in ["b.txt", "dir", "dangling"] {
        assert_eq!(rename(&root, "a.txt", to)["error"]["Exists"], to, "{to}");
    }
    assert_eq!(std::fs::read(root.join("a.txt")).unwrap(), b"a");
    assert_eq!(std::fs::read(root.join("b.txt")).unwrap(), b"b");
}

#[test]
fn rename_of_a_missing_source_or_into_a_missing_folder_is_not_found() {
    let root = scratch("rename-missing");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    assert!(rename(&root, "gone.txt", "b.txt")["error"]["NotFound"].is_string());
    assert!(rename(&root, "a.txt", "no/such/b.txt")["error"]["NotFound"].is_string());
    assert!(!root.join("no").exists());
}

#[test]
fn rename_of_a_link_moves_the_link() {
    let root = scratch("rename-link");
    std::fs::write(root.join("target.txt"), b"t").unwrap();
    symlink("target.txt", root.join("link")).unwrap();
    assert_eq!(rename(&root, "link", "moved")["result"]["path"], "moved");
    assert_eq!(
        std::fs::read_link(root.join("moved")).unwrap(),
        Path::new("target.txt")
    );
    assert!(root.join("target.txt").is_file());
}

/// Whether `folder` is on a case-insensitive filesystem.
fn case_insensitive(folder: &Path) -> bool {
    std::fs::write(folder.join("probe-case"), b"").unwrap();
    let insensitive = folder.join("PROBE-CASE").exists();
    std::fs::remove_file(folder.join("probe-case")).unwrap();
    insensitive
}

#[test]
fn a_case_only_rename_succeeds_on_a_case_insensitive_filesystem() {
    let root = scratch("rename-case");
    if !case_insensitive(&root) {
        eprintln!("skipped: the temporary directory is case-sensitive");
        return;
    }
    std::fs::write(root.join("readme.md"), b"r").unwrap();
    std::fs::create_dir(root.join("docs")).unwrap();
    assert_eq!(
        rename(&root, "readme.md", "README.md")["result"]["path"],
        "README.md"
    );
    assert_eq!(rename(&root, "docs", "Docs")["result"]["path"], "Docs");
    assert_eq!(names(&root), ["Docs", "README.md"]);
}

#[test]
fn a_rename_onto_a_hard_link_of_itself_is_exists() {
    let root = scratch("rename-hardlink");
    std::fs::write(root.join("a"), b"a").unwrap();
    std::fs::hard_link(root.join("a"), root.join("b")).unwrap();
    assert_eq!(rename(&root, "a", "b")["error"]["Exists"], "b");
    assert_eq!(names(&root), ["a", "b"]);
}

// MARK: duplicate

#[test]
fn duplicate_names_copies_as_finder_does() {
    for (name, folder, expected) in [
        (
            "name.ext",
            false,
            ["name copy.ext", "name copy 2.ext", "name copy 3.ext"],
        ),
        (
            "Makefile",
            false,
            ["Makefile copy", "Makefile copy 2", "Makefile copy 3"],
        ),
        (".env", false, [".env copy", ".env copy 2", ".env copy 3"]),
        (
            ".env.local",
            false,
            [".env copy.local", ".env copy 2.local", ".env copy 3.local"],
        ),
        (
            "a.tar.gz",
            false,
            ["a.tar copy.gz", "a.tar copy 2.gz", "a.tar copy 3.gz"],
        ),
        (
            "my.folder",
            true,
            ["my.folder copy", "my.folder copy 2", "my.folder copy 3"],
        ),
    ] {
        let names: Vec<String> = (1..=3)
            .map(|n| String::from_utf8(copy_name(name.as_bytes(), folder, n)).unwrap())
            .collect();
        assert_eq!(names, expected, "{name}");
    }
}

#[test]
fn duplicate_copies_a_file_with_its_permission_bits_and_numbers_further_copies() {
    let root = scratch("dup-file");
    std::fs::create_dir(root.join("src")).unwrap();
    std::fs::write(root.join("src/run.sh"), b"#!/bin/sh\n").unwrap();
    std::fs::set_permissions(
        root.join("src/run.sh"),
        std::fs::Permissions::from_mode(0o6750),
    )
    .unwrap();
    let first = operate(&root, "duplicate", "src/run.sh");
    assert_eq!(
        first,
        json!({"version": 5, "result": {"path": "src/run copy.sh"}})
    );
    assert_eq!(
        operate(&root, "duplicate", "src/run.sh")["result"]["path"],
        "src/run copy 2.sh"
    );
    // A gap is not filled before a later number: the first free name is taken.
    std::fs::write(root.join("src/run copy 4.sh"), b"other").unwrap();
    assert_eq!(
        operate(&root, "duplicate", "src/run.sh")["result"]["path"],
        "src/run copy 3.sh"
    );
    assert_eq!(
        operate(&root, "duplicate", "src/run.sh")["result"]["path"],
        "src/run copy 5.sh"
    );
    let copy = root.join("src/run copy.sh");
    assert_eq!(std::fs::read(&copy).unwrap(), b"#!/bin/sh\n");
    // The permission bits, never setuid or setgid.
    assert_eq!(mode_of(&copy), 0o750);
    assert_eq!(
        std::fs::read(root.join("src/run copy 4.sh")).unwrap(),
        b"other"
    );
}

#[test]
fn duplicate_copies_a_folder_recursively_keeping_links_as_links() {
    let root = scratch("dup-folder");
    let outside = scratch("dup-folder-outside");
    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
    std::fs::write(root.join("pkg/a.txt"), b"a").unwrap();
    std::fs::write(root.join("pkg/sub/b.sh"), b"b").unwrap();
    std::fs::set_permissions(
        root.join("pkg/sub/b.sh"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::set_permissions(root.join("pkg/sub"), std::fs::Permissions::from_mode(0o750)).unwrap();
    symlink("a.txt", root.join("pkg/alias")).unwrap();
    symlink(&*outside, root.join("pkg/out")).unwrap();
    let answer = operate(&root, "duplicate", "pkg");
    assert_eq!(answer["result"]["path"], "pkg copy", "{answer}");
    let copy = root.join("pkg copy");
    assert_eq!(names(&copy), ["a.txt", "alias", "out", "sub"]);
    assert_eq!(std::fs::read(copy.join("a.txt")).unwrap(), b"a");
    assert_eq!(std::fs::read(copy.join("sub/b.sh")).unwrap(), b"b");
    assert_eq!(mode_of(&copy.join("sub/b.sh")), 0o700);
    assert_eq!(mode_of(&copy.join("sub")), 0o750);
    assert_eq!(
        std::fs::read_link(copy.join("alias")).unwrap(),
        Path::new("a.txt")
    );
    assert_eq!(std::fs::read_link(copy.join("out")).unwrap(), outside.0);
    // The link out was never followed.
    assert!(names(&outside).is_empty());
}

#[test]
fn duplicate_of_a_link_copies_the_link() {
    let root = scratch("dup-link");
    std::fs::write(root.join("target.txt"), b"t").unwrap();
    symlink("target.txt", root.join("alias.txt")).unwrap();
    let answer = operate(&root, "duplicate", "alias.txt");
    assert_eq!(answer["result"]["path"], "alias copy.txt", "{answer}");
    assert_eq!(
        std::fs::read_link(root.join("alias copy.txt")).unwrap(),
        Path::new("target.txt")
    );
}

#[test]
fn duplicate_refuses_a_fifo_and_leaves_no_copy() {
    let root = scratch("dup-fifo");
    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
    std::fs::write(root.join("pkg/a.txt"), b"a").unwrap();
    make_fifo(&root.join("pkg/sub/pipe"));
    let answer = operate(&root, "duplicate", "pkg");
    assert_eq!(
        answer["error"]["Refused"], "pkg/sub/pipe is not a regular file, folder or link",
        "{answer}"
    );
    assert_eq!(names(&root), ["pkg"]);
    make_fifo(&root.join("top"));
    assert_eq!(
        operate(&root, "duplicate", "top")["error"]["Refused"],
        "top is not a regular file, folder or link"
    );
    assert_eq!(names(&root), ["pkg", "top"]);
}

/// A duplicate gives each copied folder its source's bits as it finishes it, so the copy it then
/// removes can hold a read-only folder with files in it.
#[test]
fn removing_a_failed_copy_removes_its_read_only_folders_too() {
    let root = scratch("dup-cleanup");
    std::fs::create_dir_all(root.join("pkg copy/sealed")).unwrap();
    std::fs::write(root.join("pkg copy/sealed/a"), b"a").unwrap();
    std::fs::set_permissions(
        root.join("pkg copy/sealed"),
        std::fs::Permissions::from_mode(0o555),
    )
    .unwrap();
    let folder = File::open(&*root).unwrap();
    let identity = identity_at(&folder, c"pkg copy").unwrap();
    {
        let _copy = Copy {
            folder: &folder,
            name: c"pkg copy",
            identity,
            kept: false,
        };
    }
    assert!(names(&root).is_empty());
}

/// A staging entry moved aside, with something else put at its name, is not this call's to remove.
#[test]
fn a_failed_copy_never_removes_what_was_put_at_its_name() {
    let root = scratch("dup-replaced");
    std::fs::create_dir(root.join("pkg copy")).unwrap();
    let folder = File::open(&*root).unwrap();
    let identity = identity_at(&folder, c"pkg copy").unwrap();
    std::fs::rename(root.join("pkg copy"), root.join("moved")).unwrap();
    std::fs::create_dir(root.join("pkg copy")).unwrap();
    std::fs::write(root.join("pkg copy/mine"), b"mine").unwrap();
    {
        let _copy = Copy {
            folder: &folder,
            name: c"pkg copy",
            identity,
            kept: false,
        };
    }
    assert_eq!(names(&root.join("pkg copy")), ["mine"]);
    assert_eq!(names(&root), ["moved", "pkg copy"]);
}

/// What `operate` sends, parsed, for calling an operation's `_with` form directly.
fn request(root: &Path, method: &str, path: &str) -> Request {
    parse(
        &serde_json::to_vec(
            &json!({"version": 5, "method": method, "root": root.to_str().unwrap(), "path": path}),
        )
        .unwrap(),
    )
    .unwrap()
}

#[test]
fn a_successful_duplicate_leaves_no_staging_entry() {
    let root = scratch("dup-no-staging");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
    std::fs::write(root.join("pkg/sub/b"), b"b").unwrap();
    symlink("a.txt", root.join("alias")).unwrap();
    for path in ["a.txt", "pkg", "alias"] {
        assert!(operate(&root, "duplicate", path)["result"].is_object());
    }
    // `names` lists hidden entries too.
    assert_eq!(
        names(&root),
        [
            "a copy.txt",
            "a.txt",
            "alias",
            "alias copy",
            "pkg",
            "pkg copy"
        ]
    );
    assert_eq!(names(&root.join("pkg copy")), ["sub"]);
}

#[test]
fn a_failed_duplicate_leaves_no_staging_entry_and_no_copy() {
    let root = scratch("dup-failed-staging");
    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
    std::fs::write(root.join("pkg/a.txt"), b"a").unwrap();
    make_fifo(&root.join("pkg/sub/pipe"));
    let answer = operate(&root, "duplicate", "pkg");
    assert!(answer["error"]["Refused"].is_string(), "{answer}");
    assert_eq!(names(&root), ["pkg"], "no staging entry and no `pkg copy`");
}

/// The copy is published under the first name free once it is whole, not the one free when it
/// started: a `pkg copy` made meanwhile is left alone and the copy becomes `pkg copy 2`.
#[test]
fn a_name_taken_while_the_copy_is_made_publishes_under_the_next() {
    let root = scratch("dup-taken");
    std::fs::create_dir(root.join("pkg")).unwrap();
    std::fs::write(root.join("pkg/a"), b"a").unwrap();
    std::fs::write(root.join("notes.txt"), b"n").unwrap();
    let take = |name: &'static str| {
        let root = root.to_path_buf();
        move || {
            std::fs::create_dir(root.join(name)).unwrap();
            std::fs::write(root.join(name).join("mine"), b"mine").unwrap();
        }
    };
    let folder = duplicate_with(
        &request(&root, "duplicate", "pkg"),
        &ABANDONED_FILESYSTEM_OPERATIONS,
        &take("pkg copy"),
        &rename_exclusive,
    )
    .unwrap();
    assert_eq!(folder["path"], "pkg copy 2");
    let file = duplicate_with(
        &request(&root, "duplicate", "notes.txt"),
        &ABANDONED_FILESYSTEM_OPERATIONS,
        &take("notes copy.txt"),
        &rename_exclusive,
    )
    .unwrap();
    assert_eq!(file["path"], "notes copy 2.txt");
    assert_eq!(names(&root.join("pkg copy")), ["mine"]);
    assert_eq!(names(&root.join("pkg copy 2")), ["a"]);
    assert_eq!(std::fs::read(root.join("notes copy 2.txt")).unwrap(), b"n");
    assert_eq!(
        names(&root),
        [
            "notes copy 2.txt",
            "notes copy.txt",
            "notes.txt",
            "pkg",
            "pkg copy",
            "pkg copy 2"
        ]
    );
}

/// `duplicate` on a volume whose exclusive rename fails with `code`, as NFS's does.
fn duplicate_without_exclusive_rename(root: &Path, path: &str, code: i32) -> Value {
    duplicate_with(
        &request(root, "duplicate", path),
        &ABANDONED_FILESYSTEM_OPERATIONS,
        &|| {},
        &|_, _, _, _| Err(std::io::Error::from_raw_os_error(code)),
    )
    .unwrap()
}

/// Without an exclusive rename, a file and a link are published by hard link and a folder by a
/// checked rename, each skipping a taken name and replacing nothing.
#[test]
fn a_volume_without_an_exclusive_rename_still_duplicates_without_replacing() {
    let root = scratch("dup-no-excl");
    std::fs::write(root.join("a.sh"), b"#!/bin/sh\n").unwrap();
    std::fs::set_permissions(root.join("a.sh"), std::fs::Permissions::from_mode(0o750)).unwrap();
    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
    std::fs::write(root.join("pkg/sub/b"), b"b").unwrap();
    std::fs::write(root.join("target.txt"), b"t").unwrap();
    symlink("target.txt", root.join("alias")).unwrap();
    // Each first name is taken: a file by a file, a folder's by a folder with something in it and
    // its second by a file, a link's by an empty folder.
    std::fs::write(root.join("a copy.sh"), b"mine").unwrap();
    std::fs::create_dir(root.join("pkg copy")).unwrap();
    std::fs::write(root.join("pkg copy/mine"), b"mine").unwrap();
    std::fs::write(root.join("pkg copy 2"), b"mine").unwrap();
    std::fs::create_dir(root.join("alias copy")).unwrap();

    assert_eq!(
        duplicate_without_exclusive_rename(&root, "a.sh", libc::EINVAL)["path"],
        "a copy 2.sh"
    );
    assert_eq!(
        duplicate_without_exclusive_rename(&root, "pkg", libc::ENOTSUP)["path"],
        "pkg copy 3"
    );
    assert_eq!(
        duplicate_without_exclusive_rename(&root, "alias", libc::ENOSYS)["path"],
        "alias copy 2"
    );

    assert_eq!(
        std::fs::read(root.join("a copy 2.sh")).unwrap(),
        b"#!/bin/sh\n"
    );
    assert_eq!(mode_of(&root.join("a copy 2.sh")), 0o750);
    assert_eq!(names(&root.join("pkg copy 3")), ["sub"]);
    assert_eq!(std::fs::read(root.join("pkg copy 3/sub/b")).unwrap(), b"b");
    // The link was linked as a link, never followed to its target.
    assert!(
        std::fs::symlink_metadata(root.join("alias copy 2"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(
        std::fs::read_link(root.join("alias copy 2")).unwrap(),
        Path::new("target.txt")
    );
    // What had the names is as it was, and no staging name is left.
    assert_eq!(std::fs::read(root.join("a copy.sh")).unwrap(), b"mine");
    assert_eq!(names(&root.join("pkg copy")), ["mine"]);
    assert_eq!(std::fs::read(root.join("pkg copy 2")).unwrap(), b"mine");
    assert!(names(&root.join("alias copy")).is_empty());
    assert_eq!(
        names(&root),
        [
            "a copy 2.sh",
            "a copy.sh",
            "a.sh",
            "alias",
            "alias copy",
            "alias copy 2",
            "pkg",
            "pkg copy",
            "pkg copy 2",
            "pkg copy 3",
            "target.txt"
        ]
    );
    // The copied file is a file of its own, not a second name of the source.
    use std::os::unix::fs::MetadataExt;
    assert_eq!(
        std::fs::metadata(root.join("a copy 2.sh")).unwrap().nlink(),
        1
    );
}

/// A failure other than the volume lacking an exclusive rename is not a reason to fall back.
#[test]
fn another_publish_failure_removes_the_staging_entry_and_publishes_nothing() {
    let root = scratch("dup-publish-fails");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    let answer = duplicate_with(
        &request(&root, "duplicate", "a.txt"),
        &ABANDONED_FILESYSTEM_OPERATIONS,
        &|| {},
        &|_, _, _, _| Err(std::io::Error::from_raw_os_error(libc::EACCES)),
    );
    assert!(
        matches!(&answer, Err(FileError::Refused(reason)) if reason == "not writable"),
        "{answer:?}"
    );
    assert_eq!(names(&root), ["a.txt"]);
}

#[test]
fn duplicate_of_a_missing_item_is_not_found() {
    let root = scratch("dup-missing");
    assert!(operate(&root, "duplicate", "gone")["error"]["NotFound"].is_string());
    assert!(operate(&root, "duplicate", "no/gone")["error"]["NotFound"].is_string());
    assert!(names(&root).is_empty());
}

// MARK: delete

#[test]
fn delete_removes_a_file_and_a_folder_recursively() {
    let root = scratch("delete");
    std::fs::write(root.join("a.txt"), b"a").unwrap();
    std::fs::create_dir_all(root.join("dir/sub/deeper")).unwrap();
    std::fs::write(root.join("dir/sub/b"), b"b").unwrap();
    make_fifo(&root.join("dir/sub/pipe"));
    std::fs::set_permissions(
        root.join("dir/sub/deeper"),
        std::fs::Permissions::from_mode(0o555),
    )
    .unwrap();
    assert_eq!(
        operate(&root, "delete", "a.txt"),
        json!({"version": 5, "result": {"path": "a.txt"}})
    );
    assert_eq!(operate(&root, "delete", "dir")["result"]["path"], "dir");
    assert!(names(&root).is_empty());
}

#[test]
fn delete_of_a_link_removes_the_link_and_keeps_its_target() {
    let root = scratch("delete-link");
    let outside = scratch("delete-link-outside");
    std::fs::write(outside.join("keep"), b"k").unwrap();
    std::fs::create_dir(root.join("real")).unwrap();
    std::fs::write(root.join("real/x"), b"x").unwrap();
    symlink("real", root.join("alias")).unwrap();
    symlink(&*outside, root.join("out")).unwrap();
    assert_eq!(operate(&root, "delete", "alias")["result"]["path"], "alias");
    assert_eq!(operate(&root, "delete", "out")["result"]["path"], "out");
    assert_eq!(names(&root), ["real"]);
    assert_eq!(names(&root.join("real")), ["x"]);
    assert_eq!(names(&outside), ["keep"]);
}

#[test]
fn delete_of_a_folder_holding_a_link_out_leaves_the_outside_folder_intact() {
    let root = scratch("delete-folder-link");
    let outside = scratch("delete-folder-link-outside");
    std::fs::create_dir_all(outside.join("nested")).unwrap();
    std::fs::write(outside.join("nested/keep"), b"k").unwrap();
    std::fs::create_dir(root.join("dir")).unwrap();
    symlink(&*outside, root.join("dir/out")).unwrap();
    symlink(outside.join("nested/keep"), root.join("dir/file-link")).unwrap();
    assert_eq!(operate(&root, "delete", "dir")["result"]["path"], "dir");
    assert!(names(&root).is_empty());
    assert_eq!(names(&outside), ["nested"]);
    assert_eq!(std::fs::read(outside.join("nested/keep")).unwrap(), b"k");
}

#[test]
fn delete_removes_a_nested_folder_and_a_nested_git_repository() {
    let root = scratch("delete-nested");
    std::fs::create_dir_all(root.join("dir/a/b/c")).unwrap();
    std::fs::write(root.join("dir/a/b/c/f"), b"f").unwrap();
    std::fs::create_dir_all(root.join("dir/vendor/lib/.git/objects")).unwrap();
    std::fs::write(root.join("dir/vendor/lib/.git/HEAD"), b"ref").unwrap();
    assert_eq!(
        find_mount(
            &File::open(&*root).unwrap(),
            c"dir",
            identity_of(&File::open(&*root).unwrap()).unwrap().0,
            &is_mount,
        )
        .unwrap(),
        Mount::None,
        "one filesystem holds no mount"
    );
    assert_eq!(operate(&root, "delete", "dir")["result"]["path"], "dir");
    assert!(names(&root).is_empty());
}

/// A different device or a mount root can't be made portably in a test, so the walk is driven
/// with a check that names one folder by its inode as the mount.
#[test]
fn delete_refuses_a_folder_that_is_or_holds_a_mount_and_removes_nothing() {
    use std::os::unix::fs::MetadataExt;
    let root = scratch("delete-mount");
    std::fs::create_dir_all(root.join("app/node_modules/pkg")).unwrap();
    std::fs::write(root.join("app/index.js"), b"i").unwrap();
    std::fs::write(root.join("app/node_modules/pkg/x.js"), b"x").unwrap();
    // A link to the mount is never followed: only the folder itself counts.
    symlink("node_modules", root.join("app/alias")).unwrap();
    let mount = std::fs::metadata(root.join("app/node_modules"))
        .unwrap()
        .ino();
    let mounted = move |_: &File, _: &CStr, entry: &Entry, _: u64| Ok(entry.inode == mount);
    let delete = |path: &str| {
        delete_with(
            &request(&root, "delete", path),
            &ABANDONED_FILESYSTEM_OPERATIONS,
            &mounted,
        )
    };
    let refused = |result: Result<Value, FileError>| match result {
        Err(FileError::Refused(reason)) => reason,
        other => panic!("{other:?}"),
    };
    assert_eq!(
        refused(delete("app")),
        "“app” has a mounted folder inside it, which Files won't delete"
    );
    assert_eq!(
        refused(delete("app/node_modules")),
        "“node_modules” is a mounted folder"
    );
    assert_eq!(
        names(&root.join("app")),
        ["alias", "index.js", "node_modules"]
    );
    assert_eq!(names(&root.join("app/node_modules/pkg")), ["x.js"]);
    // What holds no mount is deleted as ever, a link to the mount included.
    assert_eq!(delete("app/alias").unwrap()["path"], "app/alias");
    assert_eq!(delete("app/index.js").unwrap()["path"], "app/index.js");
    assert_eq!(names(&root.join("app")), ["node_modules"]);
}

#[test]
fn a_folder_on_another_device_is_a_mount() {
    let root = scratch("mount-device");
    std::fs::create_dir(root.join("dir")).unwrap();
    let folder = File::open(&*root).unwrap();
    let entry = entry_at(&folder, c"dir").unwrap().unwrap();
    assert!(!is_mount(&folder, c"dir", &entry, entry.device).unwrap());
    assert!(is_mount(&folder, c"dir", &entry, entry.device.wrapping_add(1)).unwrap());
}

/// `/proc` is a mount root in any Linux system or container; a folder this test makes is not. A
/// kernel too old to report the attribute (`None`) is skipped, as `is_mount_root` then is.
#[cfg(target_os = "linux")]
#[test]
fn statx_tells_a_mount_root_from_an_ordinary_folder() {
    let slash = File::open("/").unwrap();
    let proc_root = mount_root_attribute(&slash, c"proc").unwrap();
    eprintln!("statx mount root of /proc: {proc_root:?}");
    assert_ne!(proc_root, Some(false));
    let root = scratch("mount-root");
    std::fs::create_dir(root.join("dir")).unwrap();
    let folder = File::open(&*root).unwrap();
    assert_ne!(mount_root_attribute(&folder, c"dir").unwrap(), Some(true));
}

#[test]
fn delete_of_a_missing_item_is_not_found() {
    let root = scratch("delete-missing");
    assert!(operate(&root, "delete", "gone")["error"]["NotFound"].is_string());
    assert!(operate(&root, "delete", "no/gone")["error"]["NotFound"].is_string());
}

#[test]
fn delete_in_an_unwritable_folder_is_refused_as_not_writable() {
    // SAFETY: `geteuid` has no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let root = scratch("delete-sealed");
    std::fs::create_dir(root.join("sealed")).unwrap();
    std::fs::write(root.join("sealed/a"), b"a").unwrap();
    std::fs::set_permissions(root.join("sealed"), std::fs::Permissions::from_mode(0o555)).unwrap();
    let answer = operate(&root, "delete", "sealed/a");
    let created = operate(&root, "create_file", "sealed/b");
    std::fs::set_permissions(root.join("sealed"), std::fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!(answer["error"]["Refused"], "not writable", "{answer}");
    assert_eq!(created["error"]["Refused"], "not writable", "{created}");
    assert_eq!(names(&root.join("sealed")), ["a"]);
}

#[test]
fn duplicating_an_unreadable_item_says_it_is_not_readable_and_leaves_no_copy() {
    // SAFETY: `geteuid` has no preconditions.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let root = scratch("duplicate-unreadable");
    std::fs::write(root.join("secret"), b"s").unwrap();
    std::fs::set_permissions(root.join("secret"), std::fs::Permissions::from_mode(0o000)).unwrap();
    std::fs::create_dir_all(root.join("tree/locked")).unwrap();
    std::fs::write(root.join("tree/locked/a"), b"a").unwrap();
    std::fs::set_permissions(
        root.join("tree/locked"),
        std::fs::Permissions::from_mode(0o000),
    )
    .unwrap();
    let file = operate(&root, "duplicate", "secret");
    let folder = operate(&root, "duplicate", "tree");
    std::fs::set_permissions(root.join("secret"), std::fs::Permissions::from_mode(0o644)).unwrap();
    std::fs::set_permissions(
        root.join("tree/locked"),
        std::fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    assert_eq!(file["error"]["Refused"], "secret is not readable", "{file}");
    assert_eq!(
        folder["error"]["Refused"], "tree/locked is not readable",
        "{folder}"
    );
    assert_eq!(names(&root), ["secret", "tree"], "no partial copy is left");
}

#[test]
fn a_volume_without_an_exclusive_rename_says_so() {
    for code in [libc::EINVAL, libc::ENOTSUP, libc::ENOSYS] {
        let error = rename_error(std::io::Error::from_raw_os_error(code));
        assert_eq!(
            serde_json::to_value(&error).unwrap()["Refused"],
            "this volume can't rename without risking replacing a file"
        );
    }
    let denied = rename_error(std::io::Error::from_raw_os_error(libc::EACCES));
    assert_eq!(
        serde_json::to_value(&denied).unwrap()["Refused"],
        "not writable"
    );
}
