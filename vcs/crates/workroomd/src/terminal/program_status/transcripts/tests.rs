//! The scanner against the hand-built trees in `testdata/agent-transcripts/`, copied into a
//! throwaway home with the modification times each test needs (git keeps none).

use super::*;
use crate::commands::Scratch;
use std::time::{Duration, SystemTime};

const FIXTURES: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../testdata/agent-transcripts"
);

const LOGIN: &str = "11111111-1111-4111-8111-111111111111";
const SUB: &str = "22222222-2222-4222-8222-222222222222";
const OTHER: &str = "33333333-3333-4333-8333-333333333333";
const CODEX_LEGACY: &str = "55555555-5555-4555-8555-555555555555";
const CODEX_ITEMS: &str = "66666666-6666-4666-8666-666666666666";

/// A throwaway home holding the fixtures as `.claude` and `.codex`, newest first in the order the
/// tests expect: LOGIN, CODEX_ITEMS, SUB, CODEX_LEGACY, OTHER, then the rest.
struct Home {
    _scratch: Scratch,
    home: PathBuf,
}

impl Home {
    fn new(name: &str) -> Home {
        let scratch = Scratch::resolved(&format!("wr-transcripts-{name}"));
        let home = scratch.0.clone();
        copy_tree(&Path::new(FIXTURES).join("claude"), &home.join(".claude"));
        copy_tree(&Path::new(FIXTURES).join("codex"), &home.join(".codex"));
        let order = [LOGIN, CODEX_ITEMS, SUB, CODEX_LEGACY, OTHER];
        for path in every_file(&home) {
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let rank = order
                .iter()
                .position(|id| name.contains(id))
                .unwrap_or(order.len());
            set_age(&path, 100 + 10 * rank as u64);
        }
        Home {
            _scratch: scratch,
            home,
        }
    }

    fn roots(&self) -> Roots {
        Roots::new(&self.home, None, None, Profiles::default())
    }

    fn claude(&self, project: &str, id: &str) -> PathBuf {
        self.home
            .join(".claude/projects")
            .join(project)
            .join(format!("{id}.jsonl"))
    }
}

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap().flatten() {
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).unwrap();
        }
    }
}

fn every_file(dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(dir).unwrap().flatten() {
        let kind = entry.file_type().unwrap();
        if kind.is_dir() {
            out.extend(every_file(&entry.path()));
        } else if kind.is_file() {
            out.push(entry.path());
        }
    }
    out
}

/// Sets `path`'s modification time to `seconds` ago.
fn set_age(path: &Path, seconds: u64) {
    let file = File::options().append(true).open(path).unwrap();
    file.set_modified(SystemTime::now() - Duration::from_secs(seconds))
        .unwrap();
}

/// [`super::list_with`] with no hooks.
fn list_with(request: &Request, roots: &Roots, cache: &Cache, caps: Caps) -> Value {
    super::list_with(request, roots, cache, caps, Hooks::default())
}

fn request(value: Value) -> Request {
    Request::parse(&value).expect("a well-formed request")
}

fn ids(reply: &Value) -> Vec<String> {
    reply["transcripts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["sessionId"].as_str().unwrap().to_owned())
        .collect()
}

fn row<'a>(reply: &'a Value, id: &str) -> &'a Value {
    reply["transcripts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["sessionId"] == id)
        .unwrap_or_else(|| panic!("no row {id} in {reply}"))
}

#[test]
fn lists_every_conversation_newest_first_with_its_fields() {
    let home = Home::new("all");
    let reply = list(&request(json!({})), &home.roots(), &Cache::new());
    // Not the file whose name is no UUID, the one with no messages, or Codex's sub-agent thread.
    assert_eq!(
        ids(&reply),
        [LOGIN, CODEX_ITEMS, SUB, CODEX_LEGACY, OTHER],
        "{reply}"
    );
    assert_eq!(reply["truncated"], false);

    let login = row(&reply, LOGIN);
    let path = home.claude("-work-app", LOGIN);
    assert_eq!(
        *login,
        json!({
            "program": "claude",
            "sessionId": LOGIN,
            "cwd": "/work/app",
            // The first non-empty one.
            "branch": "main",
            "model": "claude-opus-4-5",
            // The user's title wins over every one Claude made, before or after it.
            "title": "My login work",
            // Every user and assistant line: the meta line, the command's echo, the tool result
            // and both parts of the one reply too.
            "messages": 6,
            "messagesCapped": false,
            // Not the meta caveat or the command's echo.
            "firstPrompt": "Fix the failing login test",
            "updatedAt": login["updatedAt"],
            "transcriptPath": path.to_string_lossy(),
            "resume": {"argv": ["claude", "--resume", LOGIN], "env": {}},
        })
    );
    let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
    let ms = modified
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    assert_eq!(login["updatedAt"], ms);

    let legacy = row(&reply, CODEX_LEGACY);
    assert_eq!(legacy["program"], "codex");
    assert_eq!(legacy["cwd"], "/work/app");
    assert_eq!(legacy["branch"], "codex-branch");
    assert_eq!(legacy["model"], "gpt-5-codex");
    assert_eq!(legacy["title"], Value::Null);
    // From the user-message event after Codex's prefix, never the injected context.
    assert_eq!(legacy["firstPrompt"], "Add a health check endpoint");
    assert_eq!(legacy["messages"], 3);
    assert_eq!(
        legacy["resume"],
        json!({"argv": ["codex", "resume", CODEX_LEGACY], "env": {}})
    );
    assert!(legacy.get("codexHome").is_none());

    let items = row(&reply, CODEX_ITEMS);
    assert_eq!(items["cwd"], "/work/other", "trailing slash dropped");
    assert_eq!(items["branch"], Value::Null);
    assert_eq!(items["model"], "gpt-5.1");
    assert_eq!(items["firstPrompt"], "Speed up the build");
    assert_eq!(items["messages"], 2);
}

#[test]
fn text_from_a_transcript_is_made_safe_and_malformed_lines_are_skipped() {
    let home = Home::new("safe");
    let reply = list(
        &request(json!({"cwd": "/work/other"})),
        &home.roots(),
        &Cache::new(),
    );
    let other = row(&reply, OTHER);
    // The direction overrides go; the bell and the line break are spaces.
    assert_eq!(other["firstPrompt"], "Rename the widget  and ship it");
    assert_eq!(other["branch"], "feature/x");
    // Claude's `<synthetic>` model is not a model.
    assert_eq!(other["model"], "claude-haiku-4-5");
    // The line that isn't JSON and the cut-off one are neither parsed nor counted; the cut-off
    // one's `cwd` is not taken.
    assert_eq!(other["messages"], 3);
    assert_eq!(other["cwd"], "/work/other");
}

#[test]
fn a_long_prompt_is_cut_and_an_overlong_line_is_counted_but_not_parsed() {
    let home = Home::new("long");
    let path = home.claude("-work-long", "88888888-8888-4888-8888-888888888888");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let line = |text: &str| {
        json!({"type": "user", "cwd": "/work/long", "message": {"role": "user", "content": text}})
            .to_string()
    };
    let huge = line(&"x".repeat(MAX_LINE + 10));
    let long = line(&"é".repeat(400));
    std::fs::write(&path, format!("{huge}\n{long}\n")).unwrap();
    let reply = list(
        &request(json!({"cwd": "/work/long"})),
        &home.roots(),
        &Cache::new(),
    );
    let long = row(&reply, "88888888-8888-4888-8888-888888888888");
    assert_eq!(long["messages"], 2);
    let prompt = long["firstPrompt"].as_str().unwrap();
    assert_eq!(
        prompt.len(),
        512,
        "cut at 512 bytes, on a character boundary"
    );
    assert!(prompt.chars().all(|c| c == 'é'));
}

#[test]
fn a_slash_command_is_a_first_prompt_with_its_arguments_or_when_nothing_else_is() {
    let home = Home::new("commands");
    let user = |text: &str| {
        json!({"type": "user", "cwd": "/work/cmd", "message": {"role": "user", "content": text}})
            .to_string()
    };
    let write = |id: &str, lines: &[String]| {
        let path = home.claude("-work-cmd", id);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, lines.join("\n") + "\n").unwrap();
    };
    let review = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    let alone = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
    let later = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
    let model = user("<command-name>/model</command-name>\n<command-args></command-args>");
    write(
        review,
        &[user(
            "<command-message>review</command-message>\n<command-name>/review</command-name>\n\
             <command-args>the auth module</command-args>",
        )],
    );
    write(
        alone,
        &[
            user("<command-name>/login</command-name>"),
            user("<local-command-stdout>Logged in</local-command-stdout>"),
        ],
    );
    write(later, &[model, user("The real question")]);
    let reply = list(
        &request(json!({"cwd": "/work/cmd"})),
        &home.roots(),
        &Cache::new(),
    );
    assert_eq!(
        row(&reply, review)["firstPrompt"],
        "/review the auth module"
    );
    assert_eq!(row(&reply, alone)["firstPrompt"], "/login");
    assert_eq!(row(&reply, later)["firstPrompt"], "The real question");
}

#[test]
fn a_marker_split_across_reads_is_counted_once() {
    let line = br#"{"cwd":"/w","type":"assistant","message":{}}"#;
    let marker = line.windows(8).position(|w| w == b"\"type\":\"").unwrap();
    // Every split point, some in the marker, and one byte at a time.
    for at in 0..=line.len() {
        let mut reader = Reader::new(Program::Claude);
        reader.push(&line[..at]);
        reader.push(&line[at..]);
        reader.push(b"\n");
        assert_eq!(
            reader.found.messages, 1,
            "split at {at} (marker at {marker})"
        );
    }
    let mut reader = Reader::new(Program::Claude);
    for byte in line.iter().chain(b"\n").chain(line).chain(b"\n") {
        reader.push(std::slice::from_ref(byte));
    }
    assert_eq!(reader.found.messages, 2);
    // A marker's halves on two lines are not one.
    let mut reader = Reader::new(Program::Claude);
    reader.push(b"{\"type\":\"ass\n");
    reader.push(b"istant\"}\n");
    assert_eq!(reader.found.messages, 0);
}

#[test]
fn a_session_seen_twice_keeps_its_newest_file_and_a_spent_budget_truncates() {
    let home = Home::new("dupes");
    // The same conversation under another project folder, older than the original.
    let copy = home.claude("-work-copy", LOGIN);
    std::fs::create_dir_all(copy.parent().unwrap()).unwrap();
    std::fs::copy(home.claude("-work-app", LOGIN), &copy).unwrap();
    set_age(&copy, 1000);
    let roots = home.roots();
    let reply = list(&request(json!({})), &roots, &Cache::new());
    let rows: Vec<&Value> = reply["transcripts"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["sessionId"] == LOGIN)
        .collect();
    assert_eq!(rows.len(), 1);
    assert_eq!(
        rows[0]["transcriptPath"],
        home.claude("-work-app", LOGIN).to_string_lossy().as_ref()
    );

    // A budget spent on the newest file stops the list there.
    let spent = Caps {
        budget: 1,
        ..Caps::DAEMON
    };
    let cache = Cache::new();
    let reply = list_with(&request(json!({})), &roots, &cache, spent);
    assert_eq!(reply["truncated"], true);
    assert!(ids(&reply).len() <= 1, "{reply}");
    // The next request, with a budget, lists them all.
    let reply = list(&request(json!({})), &roots, &cache);
    assert_eq!(ids(&reply).len(), 5);
    assert_eq!(reply["truncated"], false);
}

#[test]
fn scopes_match_the_cwd_exactly_or_under_a_path() {
    let home = Home::new("scope");
    let roots = home.roots();
    let cache = Cache::new();
    let get = |value: Value| ids(&list(&request(value), &roots, &cache));
    assert_eq!(get(json!({"cwd": "/work/app"})), [LOGIN, CODEX_LEGACY]);
    assert_eq!(get(json!({"cwd": "/work/app/"})), [LOGIN, CODEX_LEGACY]);
    assert_eq!(
        get(json!({"under": ["/work/app"]})),
        [LOGIN, SUB, CODEX_LEGACY]
    );
    assert_eq!(
        get(json!({"under": ["/work/app/sub", "/work/other"]})),
        [CODEX_ITEMS, SUB, OTHER]
    );
    // A path's prefix that isn't a folder above it is not under it.
    assert!(get(json!({"under": ["/work/ap"]})).is_empty());
    assert!(get(json!({"cwd": "/work"})).is_empty());
}

#[test]
fn a_request_is_parsed_strictly() {
    let bad = [
        json!({"cwd": "/a", "under": ["/b"]}),
        json!({"cwd": "relative"}),
        json!({"cwd": 3}),
        json!({"under": "/a"}),
        json!({"under": ["/a", "b"]}),
        json!({"limit": "10"}),
        json!({"limit": -1}),
    ];
    for request in bad {
        assert_eq!(Request::parse(&request), None, "{request}");
    }
    assert_eq!(request(json!({})).limit, DEFAULT_LIMIT);
    assert_eq!(request(json!({"limit": 0})).limit, 1);
    assert_eq!(request(json!({"limit": 1_000_000})).limit, MAX_LIMIT);
    assert_eq!(request(json!({"cwd": "/"})).scope, Scope::Cwd("/".into()));
}

#[test]
fn limit_and_caps_truncate_newest_first() {
    let home = Home::new("caps");
    let roots = home.roots();
    let reply = list(&request(json!({"limit": 2})), &roots, &Cache::new());
    assert_eq!(ids(&reply), [LOGIN, CODEX_ITEMS]);
    assert_eq!(reply["truncated"], true);

    let caps = |files| Caps {
        files,
        ..Caps::DAEMON
    };
    let reply = list_with(&request(json!({})), &roots, &Cache::new(), caps(3));
    assert_eq!(ids(&reply), [LOGIN, CODEX_ITEMS, SUB]);
    assert_eq!(reply["truncated"], true);

    // Rows stop before the reply passes its size.
    let one = serde_json::to_vec(&row(&reply, LOGIN)).unwrap().len();
    let small = Caps {
        reply: one + 1,
        ..Caps::DAEMON
    };
    let reply = list_with(&request(json!({})), &roots, &Cache::new(), small);
    assert_eq!(ids(&reply), [LOGIN]);
    assert_eq!(reply["truncated"], true);
}

#[test]
fn a_count_stops_at_the_file_cap_and_at_the_budget_uncached() {
    let home = Home::new("bytes");
    let roots = home.roots();
    let only = || request(json!({"cwd": "/work/app"}));
    let size = std::fs::metadata(home.claude("-work-app", LOGIN))
        .unwrap()
        .len();
    // The first four lines: the meta line, the echo and the prompt are user lines.
    let first_four = std::fs::read_to_string(home.claude("-work-app", LOGIN))
        .unwrap()
        .lines()
        .take(4)
        .map(|line| line.len() as u64 + 1)
        .sum::<u64>();
    let capped = Caps {
        file_bytes: first_four,
        ..Caps::DAEMON
    };
    let cache = Cache::new();
    let reply = list_with(&only(), &roots, &cache, capped);
    let login = row(&reply, LOGIN);
    assert_eq!(login["messages"], 3);
    assert_eq!(login["messagesCapped"], true);
    assert_eq!(login["firstPrompt"], "Fix the failing login test");
    // A count cut by the file cap is the file's for good: cached.
    let opened = cache.opened();
    list_with(&only(), &roots, &cache, capped);
    assert_eq!(cache.opened(), opened);

    // One cut by the request's budget is read again by the next request, which finishes it.
    let cache = Cache::new();
    let starved = Caps {
        budget: size / 2,
        ..Caps::DAEMON
    };
    let reply = list_with(&only(), &roots, &cache, starved);
    assert_eq!(row(&reply, LOGIN)["messagesCapped"], true);
    let reply = list(&only(), &roots, &cache);
    assert_eq!(row(&reply, LOGIN)["messagesCapped"], false);
    assert_eq!(row(&reply, LOGIN)["messages"], 6);
}

#[test]
fn files_are_read_once_until_they_change() {
    let home = Home::new("cache");
    let roots = home.roots();
    let cache = Cache::new();
    let all = request(json!({}));
    list(&all, &roots, &cache);
    // Every candidate once (four Claude files with UUID names, three Codex rollouts), the ones
    // not listed too.
    let first = cache.opened();
    assert_eq!(first, 7);
    list(&all, &roots, &cache);
    assert_eq!(cache.opened(), first, "nothing changed, nothing reread");

    let path = home.claude("-work-app", LOGIN);
    let mut text = std::fs::read_to_string(&path).unwrap();
    text.push_str(
        &json!({"type": "assistant", "cwd": "/work/app", "message": {"model": "m"}}).to_string(),
    );
    text.push('\n');
    std::fs::write(&path, text).unwrap();
    set_age(&path, 1);
    let reply = list(&all, &roots, &cache);
    assert_eq!(cache.opened(), first + 1, "only the changed file");
    assert_eq!(row(&reply, LOGIN)["messages"], 7);

    // A filtered request reads only the head of a file it won't list, and caches that.
    let cache = Cache::new();
    list(&request(json!({"cwd": "/work/none"})), &roots, &cache);
    let probed = cache.opened();
    list(&request(json!({"cwd": "/work/none"})), &roots, &cache);
    assert_eq!(cache.opened(), probed);
}

#[test]
fn links_and_fifos_below_a_root_are_never_followed() {
    let home = Home::new("links");
    let outside = home.home.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    let stray = "99999999-9999-4999-8999-999999999999";
    let target = outside.join(format!("{stray}.jsonl"));
    std::fs::write(
        &target,
        json!({"type": "user", "cwd": "/work/app", "message": {"content": "outside"}}).to_string(),
    )
    .unwrap();
    // A linked transcript, and a linked project folder holding one.
    std::os::unix::fs::symlink(&target, home.claude("-work-app", stray)).unwrap();
    std::os::unix::fs::symlink(&outside, home.home.join(".claude/projects/-linked")).unwrap();
    // A FIFO named as a transcript, which a blocking open would hang on.
    let fifo = home.claude("-work-app", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa");
    let name = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: a NUL-terminated path this test owns.
    assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
    let reply = list(&request(json!({})), &home.roots(), &Cache::new());
    assert!(!ids(&reply).iter().any(|id| id == stray), "{reply}");
    assert_eq!(ids(&reply).len(), 5);
}

#[test]
fn a_named_profile_is_resumed_with_its_variable_and_a_shared_tree_listed_once() {
    let home = Home::new("profiles");
    let alt_claude = home.home.join("alt-claude");
    let alt_codex = home.home.join("alt-codex");
    std::fs::create_dir_all(&alt_claude).unwrap();
    std::fs::rename(home.home.join(".codex"), &alt_codex).unwrap();
    // A profile that links its projects to the default's, as cswap's can.
    std::os::unix::fs::symlink(
        home.home.join(".claude/projects"),
        alt_claude.join("projects"),
    )
    .unwrap();
    let roots = Roots::new(
        &home.home,
        Some(alt_claude.clone()),
        None,
        Profiles {
            claude: Vec::new(),
            codex: vec![alt_codex.clone()],
            ..Profiles::default()
        },
    );
    let reply = list(&request(json!({})), &roots, &Cache::new());
    assert_eq!(ids(&reply).len(), 5, "{reply}");
    let login = row(&reply, LOGIN);
    let alt = alt_claude.to_string_lossy();
    assert_eq!(login["configDir"], *alt);
    assert_eq!(login["resume"]["env"], json!({"CLAUDE_CONFIG_DIR": alt}));
    let codex = row(&reply, CODEX_LEGACY);
    let alt = alt_codex.to_string_lossy();
    assert_eq!(codex["codexHome"], *alt);
    assert_eq!(codex["resume"]["env"], json!({"CODEX_HOME": alt}));
    assert!(codex.get("configDir").is_none());
}

#[test]
fn roots_take_the_variables_defaults_and_records_once() {
    let home = Path::new("/h");
    let roots = Roots::new(
        home,
        Some("/h/.claude".into()),
        Some("relative".into()),
        Profiles {
            claude: vec!["/p/claude".into(), "/h/.claude".into()],
            codex: vec!["/p/codex".into()],
            ..Profiles::default()
        },
    );
    assert_eq!(
        roots.claude,
        [("/h/.claude".into(), true), ("/p/claude".into(), false)]
    );
    assert_eq!(
        roots.codex,
        [("/h/.codex".into(), true), ("/p/codex".into(), false)]
    );
}

/// A Claude transcript at `projects/<folder>/<id>.jsonl` under `home`, recording `cwd`, with one
/// prompt and `age` seconds old.
fn claude_at(home: &Home, folder: &str, id: &str, cwd: &str, age: u64) -> PathBuf {
    let path = home.claude(folder, id);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let line = json!({"type": "user", "cwd": cwd, "message": {"role": "user", "content": "hi"}});
    std::fs::write(&path, format!("{line}\n")).unwrap();
    set_age(&path, age);
    path
}

fn uuid(n: u32) -> String {
    format!("{n:08x}-0000-4000-8000-000000000000")
}

#[test]
fn a_folder_name_is_the_cwd_as_claude_encodes_it() {
    // Pairs written out by hand from Claude Code's `cwd.replace(/[^a-zA-Z0-9]/g, "-")`: every
    // character but an ASCII letter or digit is one `-` for each UTF-16 unit.
    let pairs = [
        ("/Users/me/dev/app", "-Users-me-dev-app"),
        ("/Users/me/dev/my.app", "-Users-me-dev-my-app"),
        (
            "/Users/me/.claude/worktrees/x",
            "-Users-me--claude-worktrees-x",
        ),
        ("/w/snake_case dir", "-w-snake-case-dir"),
        ("/w/sage-perch", "-w-sage-perch"),
        ("/w/café", "-w-caf-"),
        ("/w/😀", "-w---"),
        ("/", "-"),
    ];
    for (cwd, folder) in pairs {
        assert_eq!(claude_folder(cwd), folder, "{cwd}");
        let exact = Wanted::of(&Scope::Cwd(cwd.into()));
        assert!(exact.claude_folder(folder), "{cwd} in {folder}");
    }
    let exact = Wanted::of(&Scope::Cwd("/work/app".into()));
    let under = Wanted::of(&Scope::Under(vec!["/work/app".into()]));
    assert!(!exact.claude_folder("-work-app-sub"));
    assert!(under.claude_folder("-work-app-sub"));
    assert!(under.claude_folder("-work-app"));
    // A sibling whose name starts the same is not inside it.
    assert!(!under.claude_folder("-work-apple"));
    assert!(!exact.claude_folder("-work-ap"));
    // A folder an older Claude named, replacing only `/`, compares alike.
    assert!(Wanted::of(&Scope::Cwd("/w/my.app".into())).claude_folder("-w-my.app"));
    // `under: ["/"]` is every folder.
    assert!(Wanted::of(&Scope::Under(vec!["/".into()])).claude_folder("-anything"));
}

#[test]
fn a_long_folder_name_is_matched_by_its_cut_prefix() {
    // Past 200 characters Claude keeps the first 200 and adds `-<hash of the cwd>`.
    let deep = format!("/{}/{}", "a".repeat(100), "b".repeat(150));
    let folder = format!("-{}-{}-1x2y3z", "a".repeat(100), "b".repeat(98));
    assert_eq!(folder.len(), 200 + 7);
    assert!(Wanted::of(&Scope::Cwd(deep.clone())).claude_folder(&folder));
    // Not another long cwd that differs before the cut, nor a short one.
    let other = format!("/{}/{}", "a".repeat(100), "c".repeat(150));
    assert!(!Wanted::of(&Scope::Cwd(other)).claude_folder(&folder));
    assert!(!Wanted::of(&Scope::Cwd(format!("/{}", "a".repeat(100)))).claude_folder(&folder));
    // A folder above it, short or long itself.
    let parent = format!("/{}", "a".repeat(100));
    assert!(Wanted::of(&Scope::Under(vec![parent])).claude_folder(&folder));
    let long_parent = format!("/{}/{}", "a".repeat(100), "b".repeat(120));
    assert!(Wanted::of(&Scope::Under(vec![long_parent])).claude_folder(&folder));
    let sibling = format!("/{}x", "a".repeat(100));
    assert!(!Wanted::of(&Scope::Under(vec![sibling])).claude_folder(&folder));
}

#[test]
fn the_file_cap_counts_only_what_a_scoped_request_can_list() {
    let home = Home::new("prefilter");
    // Newer than every fixture: conversations in other folders that once took the cap.
    for n in 0..5 {
        claude_at(&home, "-work-zzz", &uuid(n), "/work/zzz", 1);
    }
    let roots = home.roots();
    let cache = Cache::new();
    let one = Caps {
        files: 1,
        ..Caps::DAEMON
    };
    let reply = list_with(&request(json!({"cwd": "/work/app"})), &roots, &cache, one);
    assert_eq!(ids(&reply), [LOGIN], "{reply}");
    assert_eq!(reply["truncated"], true);
    // The other folders' files are never stat'd, nor the Codex day folder past the newest one
    // that filled the cap: LOGIN, then the two rollouts of the 21st.
    assert_eq!(cache.statted(), 3);

    // Unscoped, the newer files fill the cap.
    let reply = list_with(&request(json!({})), &roots, &Cache::new(), one);
    let listed = ids(&reply);
    assert_eq!(listed.len(), 1, "{reply}");
    assert!(
        listed[0].ends_with("-0000-4000-8000-000000000000"),
        "{reply}"
    );
}

#[test]
fn repeated_scoped_requests_reach_an_old_rollout_behind_newer_ones() {
    let home = Home::new("converge");
    // Newer rollouts in a newer day folder, from another workroom.
    let day = home.home.join(".codex/sessions/2026/11/22");
    std::fs::create_dir_all(&day).unwrap();
    for n in 0..3 {
        let id = uuid(n);
        let path = day.join(format!("rollout-2026-11-22T10-00-0{n}-{id}.jsonl"));
        let meta = json!({"type": "session_meta", "payload": {"id": id, "cwd": "/work/zzz", "source": "cli"}});
        let said =
            json!({"type": "event_msg", "payload": {"type": "user_message", "message": "hi"}});
        std::fs::write(&path, format!("{meta}\n{said}\n")).unwrap();
        set_age(&path, 50 + u64::from(n));
    }
    let roots = home.roots();
    let cache = Cache::new();
    let two = Caps {
        files: 2,
        ..Caps::DAEMON
    };
    let ask = || list_with(&request(json!({"cwd": "/work/app"})), &roots, &cache, two);
    let first = ask();
    assert!(!ids(&first).iter().any(|id| id == CODEX_LEGACY), "{first}");
    assert_eq!(first["truncated"], true);
    // Each ask reads further back, as the files whose heads it read no longer count.
    let mut asks = 1;
    let reply = loop {
        asks += 1;
        let reply = ask();
        if ids(&reply).iter().any(|id| id == CODEX_LEGACY) {
            break reply;
        }
        assert!(asks < 6, "never reached it: {reply}");
    };
    assert_eq!(ids(&reply), [LOGIN, CODEX_LEGACY]);
}

#[test]
fn a_scoped_request_keeps_the_other_folders_cached() {
    let home = Home::new("retain");
    let roots = home.roots();
    let cache = Cache::new();
    list(&request(json!({})), &roots, &cache);
    let opened = cache.opened();
    list(&request(json!({"cwd": "/work/app"})), &roots, &cache);
    list(&request(json!({})), &roots, &cache);
    assert_eq!(cache.opened(), opened, "nothing reread");
    // A file gone from a folder the request listed is forgotten.
    std::fs::remove_file(home.claude("-work-app", LOGIN)).unwrap();
    list(&request(json!({"cwd": "/work/app"})), &roots, &cache);
    assert!(
        !lock_or_recover(&cache.entries).contains_key(&home.claude("-work-app", LOGIN)),
        "forgotten"
    );
}

#[test]
fn reading_stops_at_the_line_that_shows_an_unwanted_cwd() {
    let user = |cwd: &str| {
        json!({"type": "user", "cwd": cwd, "message": {"role": "user", "content": "x"}}).to_string()
    };
    let mut bytes = String::new();
    bytes.push_str(&user("/other"));
    bytes.push('\n');
    for _ in 0..5 {
        bytes.push_str(&user("/other"));
        bytes.push('\n');
    }
    let unwanted = Wanted::of(&Scope::Cwd("/wanted".into()));
    let mut reader = Reader::scoped(Program::Claude, &unwanted);
    // One read holding every line: the first is counted and the rest left.
    reader.push(bytes.as_bytes());
    assert!(reader.unwanted());
    assert_eq!(reader.found.messages, 1);
    // A wanted one is counted to its end.
    let wanted = Wanted::of(&Scope::Cwd("/other".into()));
    let mut reader = Reader::scoped(Program::Claude, &wanted);
    reader.push(bytes.as_bytes());
    assert!(!reader.unwanted());
    assert_eq!(reader.found.messages, 6);
}

#[test]
fn a_path_through_a_link_matches_the_cwd_recorded_either_way() {
    let home = Home::new("realpath");
    let real = home.home.join("real");
    std::fs::create_dir_all(real.join("app")).unwrap();
    std::fs::create_dir_all(real.join("app2")).unwrap();
    let link = home.home.join("link");
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let real_app = real.join("app").to_string_lossy().into_owned();
    let real_app2 = real.join("app2").to_string_lossy().into_owned();
    let link_app = link.join("app").to_string_lossy().into_owned();
    // Claude recorded the resolved path, in the folder it encodes to; a sibling must not match.
    let resolved = uuid(1);
    let sibling = uuid(2);
    claude_at(&home, &claude_folder(&real_app), &resolved, &real_app, 5);
    claude_at(&home, &claude_folder(&real_app2), &sibling, &real_app2, 7);
    // Another recorded the path as the request gives it.
    let given = uuid(3);
    claude_at(&home, &claude_folder(&link_app), &given, &link_app, 6);
    let roots = home.roots();
    let get = |value: Value| ids(&list(&request(value), &roots, &Cache::new()));
    assert_eq!(
        get(json!({"cwd": link_app})),
        [resolved.clone(), given.clone()]
    );
    assert_eq!(
        get(json!({"under": [link.to_string_lossy()]})),
        [resolved.clone(), given.clone(), sibling]
    );
    // The resolved path doesn't find the one recorded through the link: only the request's
    // paths are resolved, never a transcript's.
    assert_eq!(get(json!({"cwd": real_app})), [resolved]);
    // A path that doesn't exist is matched as given.
    assert!(get(json!({"cwd": "/no/such/place"})).is_empty());
}

#[test]
fn a_stalled_read_is_answered_at_the_deadline_and_the_scan_fills_the_cache() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::sync::mpsc::channel;
    let home = Home::new("stall");
    let roots = home.roots();
    let cache = Arc::new(Cache::new());
    let (release, released) = channel::<()>();
    let released = Mutex::new(released);
    let (stalled, stalls) = channel::<()>();
    let stalled = Mutex::new(stalled);
    let reads = AtomicUsize::new(0);
    let scan_cache = Arc::clone(&cache);
    let scanner = Scanner::new(
        Duration::from_millis(200),
        super::scanner::MAX_QUEUED,
        Box::new(move |request, row| {
            // The second file's read hangs, as one on a stalled mount would, until let go.
            let reading = |_: &Path| {
                if reads.fetch_add(1, Ordering::SeqCst) == 1 {
                    let _ = lock_or_recover(&stalled).send(());
                    let _ = lock_or_recover(&released).recv();
                }
            };
            super::list_with(
                request,
                &roots,
                &scan_cache,
                Caps::DAEMON,
                Hooks {
                    row: Some(row),
                    reading: Some(&reading),
                },
            )
        }),
    );
    let ask = || {
        let (send, receive) = channel();
        scanner.ask(
            request(json!({})),
            Box::new(move |reply| {
                let _ = send.send(reply);
            }),
        );
        receive
    };
    let wait = Duration::from_secs(10);
    let first = ask();
    let reply = first.recv_timeout(wait).unwrap().unwrap();
    assert_eq!(reply["truncated"], true, "{reply}");
    // One asking once the read has stalled joins the scan and gets what it found before the
    // stall: the newest file.
    stalls.recv_timeout(wait).unwrap();
    let joined = ask();
    let reply = joined.recv_timeout(wait).unwrap().unwrap();
    assert_eq!(ids(&reply), [LOGIN]);
    assert_eq!(reply["truncated"], true);
    release.send(()).unwrap();
    // The next ask gets every one, from the cache the stalled scan went on to fill.
    let mut asks = 0;
    let reply = loop {
        asks += 1;
        let reply = ask().recv_timeout(wait).unwrap().unwrap();
        if reply["truncated"] == false || asks == 20 {
            break reply;
        }
    };
    assert_eq!(reply["truncated"], false, "{reply}");
    assert_eq!(ids(&reply).len(), 5);
    assert_eq!(cache.opened(), 7, "every file read once");
    assert!(first.try_recv().is_err(), "answered once");
    assert!(joined.try_recv().is_err(), "answered once");
}

#[test]
fn no_home_folder_lists_nothing() {
    let roots = Roots::new(
        Path::new("/nonexistent-home"),
        None,
        None,
        Default::default(),
    );
    let reply = list(&request(json!({})), &roots, &Cache::new());
    assert_eq!(reply, json!({"transcripts": [], "truncated": false}));
}

// MARK: - pi and oh-my-pi

const PI_ONE: &str = "77777777-7777-4777-8777-777777777777";
const PI_SUB: &str = "88888888-8888-4888-8888-888888888888";
const OMP_ONE: &str = "0196fdb1-1111-7000-8000-aaaaaaaaaaaa";

/// Writes a pi or oh-my-pi session of `lines` at `<agent folder>/sessions/<folder>/<time>_<id>
/// .jsonl`, `age` seconds old.
fn pi_session(agent: &Path, folder: &str, id: &str, lines: &[Value], age: u64) -> PathBuf {
    let dir = agent.join("sessions").join(folder);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(format!("2026-12-01T10-00-00-000Z_{id}.jsonl"));
    let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
    std::fs::write(&path, text).unwrap();
    set_age(&path, age);
    path
}

/// A pi session's lines in `cwd`: its header, a prompt, a reply and a tool's result.
fn pi_lines(id: &str, cwd: &str, said: &str) -> Vec<Value> {
    vec![
        json!({"type": "session", "version": 3, "id": id, "timestamp": "2026-12-01T10:00:00.000Z", "cwd": cwd}),
        json!({"type": "message", "id": "a1", "parentId": null, "message": {"role": "user", "content": said}}),
        json!({"type": "message", "id": "a2", "parentId": "a1", "message": {"role": "assistant", "content": [{"type": "text", "text": "On it."}], "provider": "anthropic", "model": "claude-sonnet-5-5"}}),
        json!({"type": "message", "id": "a3", "parentId": "a2", "message": {"role": "toolResult", "toolName": "bash", "content": [{"type": "text", "text": "ok"}]}}),
    ]
}

/// A home with nothing of Claude's or Codex's: only what a test writes.
fn empty_home(name: &str) -> (Scratch, PathBuf) {
    let scratch = Scratch::resolved(&format!("wr-transcripts-{name}"));
    let home = scratch.0.clone();
    (scratch, home)
}

/// Value: protects=a pi and an oh-my-pi conversation are listed with their id, cwd, title, model,
/// first prompt and message count, and resumed with `--session <id>` by their own program;
/// fails_when=either program's sessions folder isn't walked, a field is read from the wrong key,
/// a tool's result is counted as a message, a title set later doesn't win, or oh-my-pi's
/// subagent transcripts or a file that names no session are listed; why_new=pi and oh-my-pi are
/// new to the scanner; seam=none
#[test]
fn pi_and_oh_my_pi_conversations_are_listed_with_their_fields() {
    let (_scratch, home) = empty_home("pi");
    let pi = home.join(".pi/agent");
    let omp = home.join(".omp/agent");
    let mut lines = pi_lines(PI_ONE, "/work/app", "Fix the flaky login test");
    lines.push(json!({"type": "session_info", "id": "a4", "parentId": "a3", "name": "Login test"}));
    let pi_path = pi_session(&pi, "--work-app--", PI_ONE, &lines, 100);
    // oh-my-pi: the title slot first, then the header, and its content as parts.
    let omp_lines = vec![
        json!({"type": "title", "v": 1, "title": "Tidy the parser  ", "updatedAt": "2026-12-01T10:00:00.000Z", "pad": "   "}),
        json!({"type": "session", "id": OMP_ONE, "cwd": "/work/other/", "title": "an older title"}),
        json!({"type": "model_change", "model": "openai/gpt-6-luna"}),
        json!({"type": "message", "message": {"role": "user", "content": [{"type": "text", "text": "Tidy the parser"}]}}),
        json!({"type": "message", "message": {"role": "assistant", "content": [{"type": "text", "text": "Done."}], "model": "ignored-after-the-first"}}),
    ];
    let omp_path = pi_session(&omp, "-work-other", OMP_ONE, &omp_lines, 200);
    // A subagent's transcript, a folder below its conversation's, and a file that isn't a session.
    let nested = omp
        .join("sessions/-work-other")
        .join(format!("2026-12-01T10-00-00-000Z_{OMP_ONE}"));
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::write(
        nested.join(format!("2026-12-01T10-00-01-000Z_{PI_SUB}.jsonl")),
        format!(
            "{}\n",
            json!({"type": "session", "id": PI_SUB, "cwd": "/work/other"})
        ),
    )
    .unwrap();
    std::fs::write(omp.join("sessions/-work-other/notes.jsonl"), "{}\n").unwrap();

    let roots = Roots::new(&home, None, None, Profiles::default());
    let reply = list(&request(json!({})), &roots, &Cache::new());
    assert_eq!(ids(&reply), [PI_ONE, OMP_ONE], "{reply}");
    assert_eq!(reply["truncated"], false);

    let row_pi = row(&reply, PI_ONE);
    assert_eq!(row_pi["program"], "pi");
    assert_eq!(row_pi["cwd"], "/work/app");
    assert_eq!(row_pi["title"], "Login test");
    assert_eq!(row_pi["model"], "claude-sonnet-5-5");
    assert_eq!(row_pi["firstPrompt"], "Fix the flaky login test");
    assert_eq!(row_pi["messages"], 2);
    assert_eq!(row_pi["transcriptPath"], *pi_path.to_string_lossy());
    assert_eq!(row_pi["resume"]["argv"], json!(["pi", "--session", PI_ONE]));
    assert_eq!(row_pi["resume"]["env"], json!({}));
    for absent in ["agentDir", "configDir", "codexHome"] {
        assert!(row_pi.get(absent).is_none(), "{absent}");
    }

    let row_omp = row(&reply, OMP_ONE);
    assert_eq!(row_omp["program"], "omp");
    assert_eq!(row_omp["cwd"], "/work/other");
    assert_eq!(row_omp["title"], "Tidy the parser");
    assert_eq!(row_omp["model"], "openai/gpt-6-luna");
    assert_eq!(row_omp["firstPrompt"], "Tidy the parser");
    assert_eq!(row_omp["messages"], 2);
    assert_eq!(row_omp["transcriptPath"], *omp_path.to_string_lossy());
    assert_eq!(
        row_omp["resume"]["argv"],
        json!(["omp", "--session", OMP_ONE])
    );
}

/// Value: protects=a session under the agent folder `PI_CODING_AGENT_DIR` names is found for both
/// programs and resumed with that variable, and a recorded folder is found without it;
/// fails_when=the variable's folder isn't a root of pi's and of oh-my-pi's, the default folder's
/// rows carry the variable, or a relative variable is taken; why_new=pi and oh-my-pi are new to
/// the scanner; seam=none
#[test]
fn the_agent_folder_variable_is_a_root_for_pi_and_oh_my_pi_and_names_the_resume() {
    let (_scratch, home) = empty_home("pi-agent-dir");
    let alt = home.join("agent-alt");
    pi_session(
        &alt,
        "--work-app--",
        PI_ONE,
        &pi_lines(PI_ONE, "/work/app", "one"),
        100,
    );
    let roots = Roots::new(&home, None, None, Profiles::default());
    assert!(ids(&list(&request(json!({})), &roots, &Cache::new())).is_empty());
    assert_eq!(roots.clone().with_agent_dir(Some("relative".into())), roots);

    let named = roots.clone().with_agent_dir(Some(alt.clone()));
    let reply = list(&request(json!({})), &named, &Cache::new());
    let row = row(&reply, PI_ONE);
    let shown = alt.to_string_lossy();
    assert_eq!(row["program"], "pi");
    assert_eq!(row["agentDir"], *shown);
    assert_eq!(row["resume"]["env"], json!({"PI_CODING_AGENT_DIR": shown}));

    let recorded = Roots::new(
        &home,
        None,
        None,
        Profiles {
            pi: vec![alt.clone()],
            ..Profiles::default()
        },
    );
    let reply = list(&request(json!({})), &recorded, &Cache::new());
    assert_eq!(reply["transcripts"][0], *row);
}

/// Value: protects=both programs' conversations in one agent folder, scoped and unscoped;
/// fails_when=pi's folder filter drops oh-my-pi sessions or the root picks one executable
/// for every session; why_new=the same cwd can have sessions from both programs; seam=none
#[test]
fn shared_agent_folders_are_scoped_by_cwd_and_resume_each_sessions_own_program() {
    let (_scratch, home) = empty_home("shared-agent");
    let alt = home.join("shared");
    let cwd = "/work/app";
    // Outside home and tmp, both use the same absolute folder encoding. Even an untitled
    // oh-my-pi session starts with a title slot.
    let mut omp = pi_lines(OMP_ONE, cwd, "untitled");
    omp.insert(
        0,
        json!({"type":"title","v":1,"title":"","updatedAt":"2026-12-01T10:00:00.000Z","pad":" "}),
    );
    pi_session(&alt, "--work-app--", OMP_ONE, &omp, 10);
    pi_session(
        &alt,
        "--work-app--",
        PI_ONE,
        &pi_lines(PI_ONE, cwd, "pi"),
        20,
    );
    let mut legacy = pi_lines(&uuid(1), cwd, "legacy");
    legacy[0]["title"] = json!("Before title slots");
    pi_session(&alt, "--work-app--", &uuid(1), &legacy, 30);
    // A home-relative folder may also contain pi sessions migrated by oh-my-pi.
    pi_session(&alt, "-app", &uuid(2), &pi_lines(&uuid(2), cwd, "omp"), 40);
    let mut moved = pi_lines(PI_SUB, cwd, "moved");
    moved.push(json!({"type":"session_info", "name":"Moved"}));
    pi_session(&alt, "-app", PI_SUB, &moved, 50);
    pi_session(
        &alt,
        "-other",
        &uuid(3),
        &pi_lines(&uuid(3), "/work/other", "not wanted"),
        60,
    );

    let roots =
        Roots::new(&home, None, None, Profiles::default()).with_agent_dir(Some(alt.clone()));
    let cache = Cache::new();
    let expected = [
        (OMP_ONE.to_owned(), "omp"),
        (PI_ONE.to_owned(), "pi"),
        (uuid(1), "omp"),
        (uuid(2), "omp"),
        (PI_SUB.to_owned(), "pi"),
    ];
    for scope in [json!({"cwd":cwd}), json!({"under":[cwd]})] {
        let reply = list(&request(scope), &roots, &cache);
        assert_eq!(ids(&reply), expected.each_ref().map(|(id, _)| id.as_str()));
        for (id, program) in &expected {
            let session = row(&reply, id);
            assert_eq!(session["program"], *program);
            assert_eq!(session["resume"]["argv"], json!([program, "--session", id]));
            assert_eq!(session["resume"]["env"], json!({"PI_CODING_AGENT_DIR":alt}));
        }
    }
    let reply = list(&request(json!({})), &roots, &cache);
    assert_eq!(row(&reply, OMP_ONE)["program"], "omp");
    assert_eq!(row(&reply, &uuid(3))["program"], "omp");
}

/// Value: protects=an ambiguous session in a recorded oh-my-pi profile and a pi session in
/// the same tree; fails_when=the cached scan fixes the program or the shared variable hides
/// the record; why_new=the shared profile and records used to be folded together; seam=none
#[test]
fn a_recorded_omp_profile_still_identifies_a_shared_tree_after_a_cached_scan() {
    let (_scratch, home) = empty_home("recorded-omp");
    let alt = home.join("shared");
    let cwd = "/work/app";
    pi_session(
        &alt,
        "--work-app--",
        OMP_ONE,
        &pi_lines(OMP_ONE, cwd, "legacy"),
        10,
    );
    let mut pi = pi_lines(PI_ONE, cwd, "pi");
    pi.insert(
        1,
        json!({"type":"model_change","provider":"openai","modelId":"gpt-6-luna"}),
    );
    pi_session(&alt, "--work-app--", PI_ONE, &pi, 20);
    let cache = Cache::new();
    let scope = request(json!({"cwd":cwd}));
    let shared =
        Roots::new(&home, None, None, Profiles::default()).with_agent_dir(Some(alt.clone()));
    list(&scope, &shared, &cache);

    let roots = Roots::new(
        &home,
        None,
        None,
        Profiles {
            omp: vec![alt.clone()],
            ..Profiles::default()
        },
    )
    .with_agent_dir(Some(alt.clone()));
    let reply = list(&scope, &roots, &cache);
    let session = row(&reply, OMP_ONE);
    assert_eq!(session["program"], "omp");
    assert_eq!(
        session["resume"]["argv"],
        json!(["omp", "--session", OMP_ONE])
    );
    assert_eq!(session["agentDir"], json!(alt));
    assert_eq!(row(&reply, PI_ONE)["program"], "pi");
    assert_eq!(cache.opened(), 2);
}

/// Value: protects=each program resumes through its own profile when only sessions is linked;
/// fails_when=the first profile claims both programs or the tree is scanned twice;
/// why_new=the paths need not be spelled alike to share sessions; seam=none
#[test]
fn linked_agent_trees_are_walked_once_and_resumed_with_the_right_profile() {
    let (_scratch, home) = empty_home("linked-agent");
    let pi = home.join(".pi/agent");
    let omp = home.join("other-omp");
    let cwd = "/work/app";
    pi_session(
        &pi,
        "--work-app--",
        PI_ONE,
        &pi_lines(PI_ONE, cwd, "pi"),
        10,
    );
    pi_session(&pi, "-app", OMP_ONE, &pi_lines(OMP_ONE, cwd, "omp"), 20);
    std::fs::create_dir_all(&omp).unwrap();
    std::os::unix::fs::symlink(pi.join("sessions"), omp.join("sessions")).unwrap();
    let roots = Roots::new(
        &home,
        None,
        None,
        Profiles {
            omp: vec![omp.clone()],
            ..Profiles::default()
        },
    );
    let cache = Cache::new();
    let reply = list(&request(json!({"cwd":cwd})), &roots, &cache);
    assert_eq!(ids(&reply), [PI_ONE, OMP_ONE]);
    assert_eq!(cache.statted(), 2);
    assert_eq!(row(&reply, PI_ONE)["resume"]["env"], json!({}));
    let session = row(&reply, OMP_ONE);
    assert_eq!(session["program"], "omp");
    assert_eq!(session["resume"]["env"], json!({"PI_CODING_AGENT_DIR":omp}));
}

/// Value: protects=bounded field parsing without losing late titles or messages;
/// fails_when=a missing branch keeps the reader parsing every line or it stops counting;
/// why_new=neither pi format records a branch; seam=none
#[test]
fn pi_readers_stop_looking_for_fields_but_keep_counting_messages_and_reading_titles() {
    for program in [Program::Pi, Program::Omp] {
        let mut reader = Reader::new(program);
        for line in pi_lines(PI_ONE, "/work/app", "first") {
            reader.push(format!("{line}\n").as_bytes());
        }
        assert!(
            !reader.wants_fields(),
            "no branch to look for in {program:?}"
        );
        reader
            .push(b"{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"next\"}}\n");
        reader.push(b"{\"type\":\"title_change\",\"title\":\"Later\"}\n");
        assert_eq!(reader.found.messages, 3);
        assert_eq!(reader.found.title.as_deref(), Some("Later"));
    }
}

/// Value: protects=a scoped request opens only the pi session folders that can hold its cwd, and
/// still finds an oh-my-pi session whatever its folder is named; fails_when=pi's folder name
/// isn't the cwd as pi encodes it, a path's own folder or one inside it is left out of `under`,
/// a sibling whose name only starts alike is opened, or oh-my-pi's folders are narrowed by name;
/// why_new=pi and oh-my-pi are new to the scanner; seam=none
#[test]
fn a_scoped_request_narrows_pis_folders_by_name_and_reads_every_one_of_oh_my_pis() {
    assert_eq!(pi_folder("/work/my.app"), "--work-my.app--");
    assert_eq!(pi_folder("/work/a:b/c"), "--work-a-b-c--");
    let (_scratch, home) = empty_home("pi-scope");
    let pi = home.join(".pi/agent");
    let omp = home.join(".omp/agent");
    pi_session(
        &pi,
        "--work-app--",
        &uuid(1),
        &pi_lines(&uuid(1), "/work/app", "one"),
        100,
    );
    pi_session(
        &pi,
        "--work-app-sub--",
        &uuid(2),
        &pi_lines(&uuid(2), "/work/app/sub", "two"),
        110,
    );
    pi_session(
        &pi,
        "--work-apple--",
        &uuid(3),
        &pi_lines(&uuid(3), "/work/apple", "three"),
        120,
    );
    pi_session(
        &pi,
        "--work-other--",
        &uuid(4),
        &pi_lines(&uuid(4), "/work/other", "four"),
        130,
    );
    pi_session(
        &omp,
        "anything-at-all",
        &uuid(5),
        &pi_lines(&uuid(5), "/work/app", "five"),
        140,
    );
    pi_session(
        &omp,
        "-work-other",
        &uuid(6),
        &pi_lines(&uuid(6), "/work/other", "six"),
        150,
    );
    let roots = Roots::new(&home, None, None, Profiles::default());

    let cache = Cache::new();
    let reply = list(&request(json!({"cwd": "/work/app"})), &roots, &cache);
    assert_eq!(ids(&reply), [uuid(1), uuid(5)], "{reply}");
    // pi's one folder, and both of oh-my-pi's, whose names say nothing.
    assert_eq!(cache.opened(), 3);

    let cache = Cache::new();
    let reply = list(&request(json!({"under": ["/work/app"]})), &roots, &cache);
    assert_eq!(ids(&reply), [uuid(1), uuid(2), uuid(5)], "{reply}");
    // `--work-apple--` starts as `--work-app` does, but not as a folder inside it would.
    assert_eq!(cache.opened(), 4);

    let reply = list(&request(json!({"under": ["/"]})), &roots, &Cache::new());
    assert_eq!(ids(&reply).len(), 6, "{reply}");
}
