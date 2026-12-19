use super::*;
use crate::vcs::file::parse;
use std::collections::BTreeSet;
use std::io::Cursor;
use std::process::Command;

fn scratch(name: &str) -> crate::commands::Scratch {
    crate::commands::Scratch::resolved(&format!("wr-search-test-{name}"))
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

fn query(text: &str) -> Query {
    Query {
        text: text.into(),
        case_sensitive: false,
        whole_word: false,
        regex: false,
        include_ignored: false,
        pathspecs: Vec::new(),
    }
}

fn matcher(query: &Query) -> Matcher {
    Matcher::new(query).unwrap_or_else(|_| panic!("{:?} is a valid pattern", query.text))
}

// Value: protects=bounded compilation of typed regexes; fails_when=nested repetitions reach
// libc with an excessive expansion or ordinary date patterns are refused; seam=preflight.
#[test]
fn bounds_nested_intervals_before_compiling() {
    assert!(!bounded_repetitions("(a{1,255}){1,255}"));
    assert!(!bounded_repetitions("((a{1,60}){1,60}){1,60}"));
    assert!(bounded_repetitions("[0-9]{4}-[0-9]{2}-[0-9]{2}"));
}

// Value: protects=the range cap counts characters for single-byte hits; fails_when=a dot
// consumes several slots per character; seam=the parser of git's output.
#[test]
fn byte_matches_share_one_highlight_per_scalar() {
    let q = Query {
        regex: true,
        ..query(".")
    };
    let line = "日".repeat(64);
    let hits = records(record("a", 1, 1, line.as_bytes()), &q);
    assert_eq!(
        hits[0].1.ranges,
        (0..64).map(|i| [i, i + 1]).collect::<Vec<_>>()
    );
}

fn ranges(query: &Query, line: &str) -> Vec<(usize, usize)> {
    matcher(query).ranges(line.as_bytes())
}

fn globs(globs: &[&str]) -> Result<Vec<String>, FileError> {
    pathspecs(
        &globs
            .iter()
            .map(|glob| glob.to_string())
            .collect::<Vec<_>>(),
    )
}

fn request(value: Value) -> Request {
    parse(&serde_json::to_vec(&value).unwrap()).unwrap()
}

/// One record as `git grep -z -n --column` prints it.
fn record(path: &str, line: u64, column: u64, text: &[u8]) -> Vec<u8> {
    let mut bytes = format!("{path}\0{line}\0{column}\0").into_bytes();
    bytes.extend_from_slice(text);
    bytes.push(b'\n');
    bytes
}

fn records(bytes: Vec<u8>, query: &Query) -> Vec<(String, SearchMatch)> {
    let (tx, rx) = mpsc::sync_channel(1024);
    read_records(Cursor::new(bytes), &matcher(query), tx).unwrap();
    rx.try_iter().collect()
}

fn limits() -> Limits {
    Limits {
        max_matches: 100,
        batch_bytes: 1 << 20,
        first_flush: Duration::from_millis(10),
        flush_interval: Duration::from_millis(10),
        deadline: Duration::from_secs(30),
    }
}

fn permit() -> Permit {
    Permit::acquire().expect("a free permit")
}

/// A command standing in for git: `/bin/sh -c <script>`, run in the search's root.
fn fake(script: &str) -> SearchCommand {
    SearchCommand {
        executable: "/bin/sh",
        args: vec!["-c".into(), script.into()],
        recover_from: None,
    }
}

/// A fake that prints one `foo` result for `a.txt`, then stalls.
fn stalling(root: &Path) -> SearchCommand {
    std::fs::write(root.join("stall"), record("a.txt", 1, 1, b"foo")).unwrap();
    fake("/bin/cat stall; /bin/sleep 30")
}

#[derive(Clone, Default)]
struct Capture(
    Arc<Mutex<Vec<u8>>>,
    Arc<std::sync::OnceLock<std::time::SystemTime>>,
);

impl std::io::Write for Capture {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.1.get_or_init(std::time::SystemTime::now);
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Capture {
    /// Every event written so far, for `id`.
    fn events(&self, id: u64) -> Vec<Value> {
        let mut decoder = wr_protocol::envelope::EnvelopeDecoder::new();
        decoder.push(&self.0.lock().unwrap());
        let mut events = Vec::new();
        while let Some(envelope) = decoder.next_envelope().unwrap() {
            assert_eq!(envelope.stream, 0, "search events go on stream 0");
            assert_eq!(envelope.payload[0], 1, "an event is one final envelope");
            let event: Value = serde_json::from_slice(&envelope.payload[1..]).unwrap();
            if event["subscription"] == id {
                events.push(event);
            }
        }
        events
    }

    /// The `search_results` events for `id` and its `search_ended`, waiting up to 20 s for the end.
    fn until_end(&self, id: u64) -> (Vec<Value>, Value) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let mut events = self.events(id);
            if let Some(index) = events.iter().position(|e| e["event"] == "search_ended") {
                assert_eq!(
                    index,
                    events.len() - 1,
                    "nothing follows search_ended: {events:?}"
                );
                let ended = events.pop().unwrap();
                assert!(events.iter().all(|e| e["event"] == "search_results"));
                return (events, ended);
            }
            assert!(
                Instant::now() < deadline,
                "search {id} never ended: {events:?}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// Wait up to 10 s for a first `search_results` for `id`.
    fn first_results(&self, id: u64) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !self
            .events(id)
            .iter()
            .any(|e| e["event"] == "search_results")
        {
            assert!(Instant::now() < deadline, "no results for {id}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

fn searches() -> (Searches, Capture) {
    let capture = Capture::default();
    let writer: SharedWriter = Arc::new(Mutex::new(Box::new(capture.clone())));
    (Searches::new(writer, Arc::new(|| {})), capture)
}

fn control(searches: &Searches, id: u64) -> Arc<Control> {
    searches.active.lock().unwrap()[&id].clone()
}

/// The pid of a search's git, once it has been spawned.
fn spawned_pid(control: &Control) -> i32 {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let current = *control.pid.lock().unwrap();
        if let Some(pid) = current {
            return pid;
        }
        assert!(Instant::now() < deadline, "the command never started");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Wait up to 2 s for the search thread to let go of its `Control` (it has ended) and for every
/// process in the command's group to be gone.
fn assert_ended_and_killed(control: Arc<Control>, pid: i32) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while Arc::strong_count(&control) > 1 {
        assert!(Instant::now() < deadline, "the search thread never ended");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(*control.pid.lock().unwrap(), None);
    loop {
        // SAFETY: signal 0 only probes whether the group still has a member.
        let alive = unsafe { libc::kill(-pid, 0) } == 0
            || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH);
        if !alive {
            return;
        }
        assert!(Instant::now() < deadline, "process group {pid} survived");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn match_count(results: &[Value]) -> usize {
    results
        .iter()
        .flat_map(|e| e["files"].as_array().unwrap())
        .map(|file| file["matches"].as_array().unwrap().len())
        .sum()
}

fn paths(results: &[Value]) -> Vec<String> {
    results
        .iter()
        .flat_map(|e| e["files"].as_array().unwrap())
        .map(|file| file["path"].as_str().unwrap().to_string())
        .collect()
}

// --- Matcher ---

// Value: protects=highlights agree with git's ASCII-only case folding and repeat across the line;
// fails_when=the matcher is case-sensitive by default, stops after one match, or folds Unicode
// (git under LC_ALL=C would not highlight É for é); seam=Matcher over raw bytes
#[test]
fn the_matcher_folds_ascii_case_only_and_finds_every_match() {
    assert_eq!(ranges(&query("foo"), "Foo fOO"), [(0, 3), (4, 7)]);
    assert!(ranges(&query("É"), "é").is_empty());
    assert_eq!(ranges(&query("é"), "aé"), [(1, 3)]);
    let exact = Query {
        case_sensitive: true,
        ..query("foo")
    };
    assert_eq!(ranges(&exact, "Foo foo"), [(4, 7)]);
}

// Value: protects=literal text is literal and whole-word follows git's -w rule, not regex \b;
// fails_when=metacharacters are left unescaped, `-foo` fails because `-` isn't a word character,
// or a rejected candidate stops the scan; seam=Matcher
#[test]
fn literal_and_whole_word_matching_follow_git() {
    assert_eq!(ranges(&query("a.b(c"), "axb(c a.b(c"), [(6, 11)]);
    let word = |text: &str| Query {
        whole_word: true,
        ..query(text)
    };
    assert_eq!(ranges(&word("-foo"), "a -foo b"), [(2, 6)]);
    assert!(ranges(&word("foo"), "foobar").is_empty());
    assert_eq!(ranges(&word("foo"), "foobar foo"), [(7, 10)]);
}

// Value: protects=regex mode is extended regex and a bad one is refused before git runs;
// fails_when=the pattern is escaped in regex mode or `(` builds; seam=Matcher::new
#[test]
fn regex_mode_matches_and_rejects_a_bad_pattern() {
    assert_eq!(ranges(&regex("fo+"), "fooo"), [(0, 4)]);
    assert!(Matcher::new(&regex("(")).is_err());
    assert_eq!(ranges(&query("("), "a(b"), [(1, 2)]);
}

fn regex(text: &str) -> Query {
    Query {
        regex: true,
        ..query(text)
    }
}

// Value: protects=highlights are the match git found: POSIX picks the longest alternative at the
// leftmost start; fails_when=the matcher is leftmost-first (a backtracker's or regex crate's),
// highlighting `Repo` of `Repository`; seam=Matcher over the C library's regexec
#[test]
fn regex_matches_are_leftmost_longest() {
    assert_eq!(ranges(&regex("Repo|Repository"), "a Repository"), [(2, 12)]);
    assert_eq!(ranges(&regex("a|ab|abc"), "xabc"), [(1, 4)]);
}

// Value: protects=regex mode is git's POSIX extended dialect, where a bracket expression holds
// bytes and `&` and `\` are themselves; fails_when=another dialect reads `[a&&ab]` as an
// intersection (only `a`) or `\` in a bracket as an escape; seam=Matcher::new
#[test]
fn regex_mode_speaks_posix_extended() {
    assert_eq!(ranges(&regex("[a&&ab]"), "ba"), [(0, 1), (1, 2)]);
    assert_eq!(ranges(&regex(r"[\d]"), r"x\"), [(1, 2)]);
    assert_eq!(
        ranges(&regex("^a"), "aa"),
        [(0, 1)],
        "^ holds only at the line's start"
    );
    assert!(
        ranges(&regex("É"), "é").is_empty(),
        "case folds for ASCII only"
    );
    assert_eq!(ranges(&regex("[[:digit:]]+"), "ab 123"), [(3, 6)]);
}

// Value: protects=in the C locale a regex matches bytes, as git's does, yet the highlight and
// the selection cover the whole character it touched; fails_when=`.` matches a whole emoji (not
// git's byte semantics), or the preview drops a range that splits a character, or counts its
// length in bytes; seam=Matcher then preview
#[test]
fn a_match_inside_a_character_covers_the_character() {
    let raw = "😀x".as_bytes();
    let found = matcher(&regex("^.")).ranges(raw);
    assert_eq!(found, [(0, 4)], "widen the one-byte hit to the whole emoji");
    let emoji = preview(raw, false, 1, &found);
    assert_eq!(emoji.ranges, [[0, 2]]);
    assert_eq!(emoji.column, Some(1));
    assert_eq!(emoji.length, Some(2));
    let raw = "aé😀z".as_bytes();
    let split = preview(raw, false, 2, &matcher(&regex("é.")).ranges(raw));
    assert_eq!(split.ranges, [[1, 4]], "é and 😀 whole");
    assert_eq!(split.column, Some(2));
    assert_eq!(split.length, Some(3));
}

// Value: protects=one pathological line can't produce an unbounded highlight list;
// fails_when=the MAX_RANGES cap is missing; seam=Matcher::ranges
#[test]
fn highlights_stop_at_the_range_cap() {
    let line = "a ".repeat(100);
    assert_eq!(ranges(&query("a"), &line).len(), MAX_RANGES);
}

// --- Globs ---

// Value: protects=the Files field means what the docs say (a bare name matches at any depth, `!`
// excludes, a folder matches its files); fails_when=the `**/` prefix, the `/**` twin or the
// exclude magic is wrong; seam=pathspecs
#[test]
fn globs_become_glob_pathspecs() {
    assert_eq!(
        globs(&["*.rb"]).unwrap(),
        [":(glob)**/*.rb", ":(glob)**/*.rb/**"]
    );
    assert_eq!(
        globs(&["!vendor"]).unwrap(),
        [":(glob,exclude)**/vendor", ":(glob,exclude)**/vendor/**"]
    );
    assert_eq!(
        globs(&["app/"]).unwrap(),
        [":(glob)app/**", ":(glob)app/**/**"]
    );
    assert_eq!(
        globs(&[" ./lib/x "]).unwrap(),
        [":(glob)lib/x", ":(glob)lib/x/**"]
    );
}

// Value: protects=a glob can't name a path outside the root or blow up git's argv;
// fails_when=`..`, an absolute path, an empty glob, a newline or too many globs reach git;
// seam=pathspecs
#[test]
fn globs_that_escape_or_overflow_are_invalid_patterns() {
    let long = "a".repeat(257);
    for bad in [
        "../x",
        "a/../../x",
        "/etc",
        "!/etc",
        "",
        "  ",
        "!",
        "a\nb",
        long.as_str(),
    ] {
        assert!(
            matches!(globs(&[bad]), Err(FileError::InvalidPattern(_))),
            "{bad:?}"
        );
    }
    assert!(matches!(
        globs(&["*.rb"; 33]),
        Err(FileError::InvalidPattern(_))
    ));
    assert!(globs(&["*.rb"; 32]).is_ok());
}

// --- Preview ---

// Value: protects=a long line shows a window around its match, with both cuts flagged and the
// highlight shifted into the window; fails_when=the window starts at the line's start, exceeds
// 240 bytes or leaves ranges in line offsets; seam=preview
#[test]
fn a_long_line_is_windowed_around_its_match() {
    let mut raw = vec![b'a'; 500];
    raw.extend_from_slice(b"foo");
    raw.extend(std::iter::repeat_n(b'b', 497));
    let found = matcher(&query("foo")).ranges(&raw);
    assert_eq!(found, [(500, 503)]);
    let preview = preview(&raw, false, 501, &found);
    assert!(preview.cut_start && preview.cut_end);
    assert!(preview.text.len() <= PREVIEW_BYTES);
    assert!(preview.text.starts_with(&"a".repeat(PREVIEW_LEAD_BYTES)));
    assert_eq!(
        &preview.text[PREVIEW_LEAD_BYTES..PREVIEW_LEAD_BYTES + 3],
        "foo"
    );
    let lead = PREVIEW_LEAD_BYTES as u32;
    assert_eq!(preview.ranges, [[lead, lead + 3]]);
    assert_eq!(preview.column, Some(501));
    assert_eq!(preview.length, Some(3));
}

// Value: protects=the column and ranges are UTF-16 units as the app's NSString offsets expect,
// leading indentation is dropped but counted; fails_when=offsets are bytes or chars, or the
// stripped tab shifts the column; seam=preview
#[test]
fn columns_and_ranges_are_utf16_and_count_the_stripped_indent() {
    let raw = "\tlet é = 😀foo".as_bytes();
    let found = matcher(&query("foo")).ranges(raw);
    let preview = preview(raw, false, 15, &found);
    assert_eq!(preview.text, "let é = 😀foo");
    assert!(!preview.cut_start && !preview.cut_end);
    assert_eq!(preview.column, Some(12));
    assert_eq!(preview.length, Some(3));
    assert_eq!(preview.ranges, [[10, 13]]);
}

// Value: protects=a line of invalid UTF-8 still previews with aligned highlights; fails_when=the
// invalid byte is dropped or counted as more than one unit; seam=preview
#[test]
fn invalid_utf8_becomes_one_replacement_character() {
    let raw = b"ab\xffcfoo";
    let found = matcher(&query("foo")).ranges(raw);
    assert_eq!(found, [(4, 7)]);
    let preview = preview(raw, false, 5, &found);
    assert_eq!(preview.text, "ab\u{FFFD}cfoo");
    assert_eq!(preview.ranges, [[4, 7]]);
    assert_eq!(preview.column, Some(5));
}

// Value: protects=with no highlight (git matched what the matcher can't see) the caret still
// goes to git's column; fails_when=column is null or off by one; seam=preview
#[test]
fn without_ranges_the_column_is_gits() {
    let preview = preview(b"abcdef", true, 3, &[]);
    assert_eq!(preview.column, Some(3));
    assert_eq!(preview.length, None);
    assert!(preview.ranges.is_empty());
    assert!(preview.cut_end, "a truncated line is cut at its end");
}

// --- Parser ---

// Value: protects=-z framing keeps odd paths whole and a giant line can't desynchronize records;
// fails_when=the parser splits on newline before the text, or loses the rest of a cut line into
// the next record; seam=read_records over bytes git would print
#[test]
fn records_keep_odd_paths_and_survive_a_huge_line() {
    let mut bytes = record("dir/a\nb.txt", 3, 1, b"foo");
    let mut huge = b"foo".to_vec();
    huge.extend(std::iter::repeat_n(b'x', 100 * 1024));
    bytes.extend(record("big.txt", 7, 1, &huge));
    bytes.extend(record("c.txt", 9, 2, b" foo\r"));
    let found = records(bytes, &query("foo"));
    let paths: Vec<_> = found.iter().map(|(path, _)| path.as_str()).collect();
    assert_eq!(paths, ["dir/a\nb.txt", "big.txt", "c.txt"]);
    assert_eq!(found[0].1.line, 3);
    assert!(found[1].1.cut_end);
    assert!(found[1].1.text.len() <= PREVIEW_BYTES);
    assert_eq!(found[1].1.line, 7);
    assert_eq!(found[2].1.line, 9);
    assert_eq!(found[2].1.text, "foo");
    assert!(
        !found[2].1.cut_end,
        "the trailing \\r is dropped, not a cut"
    );
    assert_eq!(found[2].1.column, Some(2));
}

// Value: protects=containment: nothing absolute, climbing, inside .git or unparseable is
// reported; fails_when=any of the drop rules is missing; seam=read_records
#[test]
fn records_outside_the_root_or_malformed_are_dropped() {
    let mut bytes = Vec::new();
    for path in ["/etc/passwd", "../x", ".git/config", "sub/.git/HEAD"] {
        bytes.extend(record(path, 1, 1, b"foo"));
    }
    bytes.extend(b"n.txt\0x\x001\0foo\n");
    bytes.extend(b"\xff.txt\x001\x001\0foo\n");
    bytes.extend(record("ok.txt", 1, 1, b"foo"));
    let found = records(bytes, &query("foo"));
    let paths: Vec<_> = found.iter().map(|(path, _)| path.as_str()).collect();
    assert_eq!(paths, ["ok.txt"]);
}

// --- The search thread, with a fake git ---

// Value: protects=a cancelled search kills git's whole process group and sends nothing more;
// fails_when=cancel only flags the thread, kills only the direct child, or still sends
// search_ended; seam=Searches::start with a stalling fake command
#[test]
fn a_cancelled_search_kills_its_group_and_goes_quiet() {
    let root = scratch("cancel");
    let (searches, capture) = searches();
    searches
        .start(
            1,
            root.to_path_buf(),
            stalling(&root),
            matcher(&query("foo")),
            limits(),
            permit(),
        )
        .unwrap();
    let control = control(&searches, 1);
    capture.first_results(1);
    let pid = spawned_pid(&control);
    searches.cancel(1);
    assert!(control.cancelled.load(std::sync::atomic::Ordering::SeqCst));
    assert_ended_and_killed(control, pid);
    assert!(searches.active.lock().unwrap().is_empty());
    let events = capture.events(1);
    assert_eq!(events.len(), 1, "{events:?}");
    assert_eq!(events[0]["event"], "search_results");
}

// Value: protects=a stalled git can't hold a search slot past its deadline; fails_when=the
// deadline isn't checked between batches or git survives it; seam=Searches::start
#[test]
fn a_search_past_its_deadline_ends_timed_out() {
    let root = scratch("deadline");
    let (searches, capture) = searches();
    let limits = Limits {
        deadline: Duration::from_millis(300),
        ..limits()
    };
    searches
        .start(
            1,
            root.to_path_buf(),
            stalling(&root),
            matcher(&query("foo")),
            limits,
            permit(),
        )
        .unwrap();
    let control = control(&searches, 1);
    let pid = spawned_pid(&control);
    let (results, ended) = capture.until_end(1);
    assert_eq!(match_count(&results), 1);
    assert_eq!(ended["reason"], "timed_out", "{ended}");
    assert_ended_and_killed(control, pid);
    assert!(searches.active.lock().unwrap().is_empty());
}

// Value: protects=the result cap holds exactly and says so; fails_when=a batch overshoots the cap
// or the end reason is `done`; seam=Searches::start
#[test]
fn a_search_stops_at_its_match_cap_and_says_truncated() {
    let root = scratch("cap");
    let bytes: Vec<u8> = (0..10)
        .flat_map(|n| record(&format!("f{n}.txt"), 1, 1, b"foo"))
        .collect();
    std::fs::write(root.join("records"), bytes).unwrap();
    let (searches, capture) = searches();
    let limits = Limits {
        max_matches: 4,
        ..limits()
    };
    searches
        .start(
            1,
            root.to_path_buf(),
            fake("/bin/cat records"),
            matcher(&query("foo")),
            limits,
            permit(),
        )
        .unwrap();
    let (results, ended) = capture.until_end(1);
    assert_eq!(match_count(&results), 4);
    assert_eq!(ended["reason"], "truncated", "{ended}");
}

// Value: protects=a batch over its byte budget is flushed at once and a file may continue into
// the next batch; fails_when=batches wait for the timer or merge across the budget;
// seam=Searches::start
#[test]
fn the_byte_budget_flushes_each_record_and_a_file_spans_batches() {
    let root = scratch("bytes");
    let mut bytes = record("a.txt", 1, 1, b"foo");
    bytes.extend(record("a.txt", 2, 1, b"foo"));
    bytes.extend(record("b.txt", 1, 1, b"foo"));
    std::fs::write(root.join("records"), bytes).unwrap();
    let (searches, capture) = searches();
    let limits = Limits {
        batch_bytes: 1,
        first_flush: Duration::from_secs(10),
        flush_interval: Duration::from_secs(10),
        ..limits()
    };
    searches
        .start(
            1,
            root.to_path_buf(),
            fake("/bin/cat records"),
            matcher(&query("foo")),
            limits,
            permit(),
        )
        .unwrap();
    let (results, ended) = capture.until_end(1);
    assert_eq!(ended["reason"], "done", "{ended}");
    assert_eq!(results.len(), 3, "{results:?}");
    assert_eq!(paths(&results), ["a.txt", "a.txt", "b.txt"]);
    assert_eq!(results[1]["files"][0]["matches"][0]["line"], 2);
}

// Value: protects=the first results go out on the short first timer and later ones on the
// interval; fails_when=the first batch waits for the interval or every record flushes alone;
// seam=Searches::start with a fake that prints records 200 ms apart (a 180 ms margin)
#[test]
fn the_first_batch_flushes_early_and_later_ones_on_the_interval() {
    let root = scratch("first");
    for (name, line) in [("r1", 1), ("r2", 2), ("r3", 3)] {
        std::fs::write(root.join(name), record("a.txt", line, 1, b"foo")).unwrap();
    }
    let (searches, capture) = searches();
    let limits = Limits {
        first_flush: Duration::from_millis(20),
        flush_interval: Duration::from_secs(10),
        ..limits()
    };
    let script =
        ": > started; /bin/cat r1; /bin/sleep 0.2; /bin/cat r2; /bin/sleep 0.2; /bin/cat r3";
    let started = Instant::now();
    searches
        .start(
            1,
            root.to_path_buf(),
            fake(script),
            matcher(&query("foo")),
            limits,
            permit(),
        )
        .unwrap();
    let (results, ended) = capture.until_end(1);
    let first = root.join("started").metadata().unwrap().modified().unwrap();
    let latency = capture.1.get().unwrap().duration_since(first).unwrap();
    assert!(
        latency < limits.first_flush + Duration::from_millis(30),
        "{latency:?}"
    );
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "the end flushed the rest"
    );
    assert_eq!(ended["reason"], "done", "{ended}");
    assert_eq!(results.len(), 2, "{results:?}");
    assert_eq!(
        match_count(&results[..1]),
        1,
        "r1 alone, before r2 was printed"
    );
    assert_eq!(match_count(&results[1..]), 2);
}

// --- Real git ---

fn git_search(
    searches: &Searches,
    capture: &Capture,
    id: u64,
    root: &Path,
    extra: Value,
) -> (Vec<Value>, Value) {
    let mut value = json!({
        "version": 9, "method": "search", "root": root, "subscription": id, "query": "needle_xyz",
    });
    for (key, option) in extra.as_object().unwrap() {
        value[key] = option.clone();
    }
    assert_eq!(
        answered(&request(value), searches),
        Ok(json!({"subscription": id}))
    );
    capture.until_end(id)
}

fn found(
    searches: &Searches,
    capture: &Capture,
    id: u64,
    root: &Path,
    extra: Value,
) -> BTreeSet<String> {
    let (results, ended) = git_search(searches, capture, id, root, extra);
    assert_eq!(ended["reason"], "done", "{ended}");
    paths(&results).into_iter().collect()
}

// Value: protects=containment and scope against real git: tracked and untracked files are
// searched, ignored ones only when asked, and links, nested repositories, binaries and .git
// never; fails_when=the argv drops --untracked, follows links, recurses into nested repos or
// misses -I or the exclude-standard switch; seam=start over a scratch repository
#[test]
fn git_searches_tracked_untracked_and_asked_for_ignored_files_only() {
    let root = scratch("git");
    let outside = scratch("git-outside");
    std::fs::write(outside.join("o.txt"), "needle_xyz\n").unwrap();
    git(&root, &["init", "-q"]);
    std::fs::write(root.join("a.txt"), "x\nneedle_xyz here\n").unwrap();
    git(&root, &["add", "a.txt"]);
    std::fs::write(root.join("u.txt"), "needle_xyz\n").unwrap();
    std::fs::write(root.join(".gitignore"), ".env\n").unwrap();
    std::fs::write(root.join(".env"), "needle_xyz=1\n").unwrap();
    std::fs::write(root.join("bin.dat"), b"needle_xyz\0\n").unwrap();
    std::fs::create_dir_all(root.join("vendor/x")).unwrap();
    std::fs::write(root.join("vendor/x/v.rb"), "needle_xyz\n").unwrap();
    std::os::unix::fs::symlink(outside.join("o.txt"), root.join("out_file")).unwrap();
    std::os::unix::fs::symlink(&*outside, root.join("out_dir")).unwrap();
    std::os::unix::fs::symlink("a.txt", root.join("in_file")).unwrap();
    std::fs::create_dir(root.join("nested")).unwrap();
    git(&root.join("nested"), &["init", "-q"]);
    std::fs::write(root.join("nested/n.txt"), "needle_xyz\n").unwrap();

    let (searches, capture) = searches();
    let set = |names: &[&str]| names.iter().map(|n| n.to_string()).collect::<BTreeSet<_>>();
    let (results, ended) = git_search(&searches, &capture, 1, &root, json!({}));
    assert_eq!(ended["reason"], "done", "{ended}");
    let default: BTreeSet<_> = paths(&results).into_iter().collect();
    assert_eq!(default, set(&["a.txt", "u.txt", "vendor/x/v.rb"]));
    let a = results
        .iter()
        .flat_map(|e| e["files"].as_array().unwrap())
        .find(|file| file["path"] == "a.txt")
        .unwrap();
    assert_eq!(
        a["matches"],
        json!([{"line": 2, "column": 1, "length": 10, "text": "needle_xyz here",
                "ranges": [[0, 10]], "cut_start": false, "cut_end": false}])
    );

    let ignored = found(
        &searches,
        &capture,
        2,
        &root,
        json!({"include_ignored": true}),
    );
    assert_eq!(ignored, set(&[".env", "a.txt", "u.txt", "vendor/x/v.rb"]));
    assert!(
        ignored
            .iter()
            .all(|path| !path.split('/').any(|part| part == ".git")),
        "{ignored:?}"
    );
    let excluded = found(&searches, &capture, 3, &root, json!({"globs": ["!vendor"]}));
    assert_eq!(excluded, set(&["a.txt", "u.txt"]));
    let ruby = found(&searches, &capture, 4, &root, json!({"globs": ["*.rb"]}));
    assert_eq!(ruby, set(&["vendor/x/v.rb"]));
}

// Value: protects=indexed files remain searchable under ignore rules; fails_when=git's directory
// traversal skips them, duplicates ordinary matches or widens literal names; seam=real git.
#[test]
fn tracked_files_matching_ignore_rules_are_searched_once() {
    let root = scratch("tracked-ignored");
    git(&root, &["init", "-q"]);
    for path in ["plain", "config[1]", "config1", "config2"] {
        std::fs::write(root.join(path), "needle_xyz\n").unwrap();
    }
    git(
        &root,
        &[
            "--literal-pathspecs",
            "add",
            "plain",
            "config[1]",
            "config2",
        ],
    );
    std::fs::write(root.join("config3"), "old").unwrap();
    git(&root, &["add", "config3"]);
    std::fs::remove_file(root.join("config3")).unwrap();
    std::fs::create_dir(root.join("config3")).unwrap();
    std::fs::write(root.join("config3/secret"), "needle_xyz\n").unwrap();
    std::fs::write(root.join(".gitignore"), "config*\n").unwrap();
    let (searches, capture) = searches();
    let (results, ended) = git_search(&searches, &capture, 1, &root, json!({}));
    assert_eq!(ended["reason"], "done", "{ended}");
    assert_eq!(match_count(&results), 3);
    assert_eq!(paths(&results), ["plain", "config2", "config[1]"]);
    let filtered = found(&searches, &capture, 2, &root, json!({"globs":["!config2"]}));
    assert_eq!(
        filtered,
        BTreeSet::from(["plain".into(), "config[1]".into()])
    );
    let (results, _) = git_search(
        &searches,
        &capture,
        3,
        &root,
        json!({"include_ignored":true}),
    );
    assert_eq!(match_count(&results), 5);
}

// Value: protects=a pattern git refuses ends `failed` with git's own message; fails_when=exit
// status 128 is read as no match, or the message is lost; seam=Searches::start with the real argv
// and a valid highlight matcher, bypassing Matcher's earlier refusal
#[test]
fn a_pattern_git_refuses_ends_failed_with_its_message() {
    let root = scratch("git-error");
    git(&root, &["init", "-q"]);
    std::fs::write(root.join("a.txt"), "(\n").unwrap();
    let (searches, capture) = searches();
    let bad = Query {
        regex: true,
        ..query("(")
    };
    searches
        .start(
            1,
            root.to_path_buf(),
            search_command(&bad),
            matcher(&query("x")),
            limits(),
            permit(),
        )
        .unwrap();
    let (results, ended) = capture.until_end(1);
    assert!(results.is_empty(), "{results:?}");
    assert_eq!(ended["reason"], "failed", "{ended}");
    let message = ended["message"].as_str().unwrap();
    assert!(message.contains("'('"), "{message}");
}

// --- Dispatch ---

fn search_request(root: &Path, id: u64) -> Value {
    json!({"version": 9, "method": "search", "root": root, "subscription": id, "query": "foo"})
}

/// `start`'s reply, whether refused at once or answered from the search's thread.
fn answered(request: &Request, searches: &Searches) -> Result<Value, FileError> {
    let (tx, rx) = mpsc::channel();
    start(request, searches, move |result| {
        let _ = tx.send(result);
    })?;
    rx.recv_timeout(Duration::from_secs(20))
        .expect("the search was answered")
}

fn cancel_request(id: u64) -> Request {
    request(json!({"version": 9, "method": "cancel_search", "subscription": id}))
}

/// Wait up to 2 s for the search thread to let go of its `Control`.
fn assert_thread_ended(control: &Arc<Control>) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while Arc::strong_count(control) > 1 {
        assert!(Instant::now() < deadline, "the search thread never ended");
        std::thread::sleep(Duration::from_millis(5));
    }
}

// Value: protects=the root lookup never runs on the connection's thread, so a mount that has
// stopped answering can't stall every other request, and a cancel that overtakes the reply still
// stops the search before its command starts; fails_when=start waits for the check, the search
// registers only after it, or a search cancelled during the check runs its command anyway;
// seam=Searches::start_admitted with a check held open
#[test]
fn the_root_check_runs_off_the_connection_and_an_early_cancel_wins() {
    let root = scratch("early-cancel");
    let (searches, capture) = searches();
    let (release, held) = mpsc::channel::<()>();
    let (tx, answer) = mpsc::channel();
    let began = Instant::now();
    searches
        .start_admitted(
            1,
            root.to_path_buf(),
            fake("/usr/bin/touch spawned"),
            matcher(&query("foo")),
            limits(),
            (
                permit(),
                move || {
                    held.recv().unwrap();
                    Ok(())
                },
                move |result: Result<Value, FileError>| tx.send(result).unwrap(),
            ),
        )
        .unwrap();
    assert!(
        began.elapsed() < Duration::from_secs(1),
        "start waited for the root check"
    );
    let control = control(&searches, 1);
    assert_eq!(
        cancel(&cancel_request(1), &searches),
        Ok(json!({"subscription": 1}))
    );
    release.send(()).unwrap();
    assert_eq!(
        answer.recv_timeout(Duration::from_secs(5)).unwrap(),
        Ok(json!({"subscription": 1}))
    );
    assert_thread_ended(&control);
    assert!(
        !root.join("spawned").exists(),
        "a cancelled search ran its command"
    );
    assert!(capture.events(1).is_empty(), "{:?}", capture.events(1));
}

// Value: protects=a cancel_search sent after the reply ends the search and kills its git, now
// that the reply comes from the search's thread; fails_when=the search unregisters before it
// replies or ignores a later cancel; seam=start_admitted, then cancel
#[test]
fn a_cancel_after_the_reply_kills_the_search() {
    let root = scratch("cancel-after-reply");
    let (searches, capture) = searches();
    let (tx, answer) = mpsc::channel();
    searches
        .start_admitted(
            1,
            root.to_path_buf(),
            stalling(&root),
            matcher(&query("foo")),
            limits(),
            (
                permit(),
                || Ok(()),
                move |result: Result<Value, FileError>| tx.send(result).unwrap(),
            ),
        )
        .unwrap();
    assert_eq!(
        answer.recv_timeout(Duration::from_secs(5)).unwrap(),
        Ok(json!({"subscription": 1}))
    );
    let control = control(&searches, 1);
    let pid = spawned_pid(&control);
    capture.first_results(1);
    assert_eq!(
        cancel(&cancel_request(1), &searches),
        Ok(json!({"subscription": 1}))
    );
    assert_ended_and_killed(control, pid);
    assert!(
        capture
            .events(1)
            .iter()
            .all(|e| e["event"] != "search_ended")
    );
}

// Value: protects=search is refused before any process starts when the request is malformed;
// fails_when=a check is missing or answers a different error kind; seam=start
#[test]
fn malformed_searches_are_refused_by_kind() {
    let root = scratch("refusals");
    git(&root, &["init", "-q"]);
    let (searches, _capture) = searches();
    let refused = |value: Value| answered(&request(value), &searches);
    let mut old = search_request(&root, 1);
    old["version"] = json!(8);
    assert!(matches!(refused(old), Err(FileError::Unsupported(_))));
    let mut missing = search_request(&root, 1);
    missing.as_object_mut().unwrap().remove("subscription");
    assert!(matches!(refused(missing), Err(FileError::Unsupported(_))));
    for query in ["", "a\nb", "a\rb", "a\0b"] {
        let mut value = search_request(&root, 1);
        value["query"] = json!(query);
        assert!(
            matches!(refused(value), Err(FileError::Unsupported(_))),
            "{query:?}"
        );
    }
    let mut regex = search_request(&root, 1);
    regex["query"] = json!("(");
    regex["regex"] = json!(true);
    assert!(matches!(refused(regex), Err(FileError::InvalidPattern(_))));
    let mut glob = search_request(&root, 1);
    glob["globs"] = json!(["../x"]);
    assert!(
        matches!(refused(glob), Err(FileError::InvalidPattern(message)) if message.starts_with("Invalid file pattern"))
    );
    let mut missing_root = search_request(&root, 1);
    missing_root["root"] = json!(root.join("missing"));
    assert!(matches!(refused(missing_root), Err(FileError::NotFound(_))));
    // A failed root check is forgotten before it is answered.
    assert!(searches.active.lock().unwrap().is_empty());
    std::fs::write(root.join("plain"), "foo\n").unwrap();
    let mut file = search_request(&root, 2);
    file["root"] = json!(root.join("plain"));
    assert!(matches!(refused(file), Err(FileError::NotFound(_))));
    assert!(searches.active.lock().unwrap().is_empty());

    let read = json!({"version": 9, "method": "read", "root": root, "path": "a", "query": "foo"});
    assert!(matches!(
        parse(&serde_json::to_vec(&read).unwrap()),
        Err(FileError::Unsupported(_))
    ));
}

// Value: protects=a connection's searches are bounded and unique, a cancel is idempotent, and
// closing the connection kills every git; fails_when=the cap or duplicate check is missing, an
// unknown cancel errors, or `Drop for Searches` leaves processes running; seam=start, cancel and
// Searches::start with stalling fakes
#[test]
fn searches_are_capped_unique_and_killed_with_their_connection() {
    let root = scratch("cap-per-connection");
    git(&root, &["init", "-q"]);
    let (searches, _capture) = searches();
    let command = stalling(&root);
    searches
        .start(
            1,
            root.to_path_buf(),
            command.clone(),
            matcher(&query("foo")),
            limits(),
            permit(),
        )
        .unwrap();
    assert!(matches!(
        answered(&request(search_request(&root, 1)), &searches),
        Err(FileError::Unsupported(_))
    ));
    for id in 2..=MAX_SEARCHES as u64 {
        searches
            .start(
                id,
                root.to_path_buf(),
                command.clone(),
                matcher(&query("foo")),
                limits(),
                permit(),
            )
            .unwrap();
    }
    assert!(matches!(
        answered(&request(search_request(&root, 99)), &searches),
        Err(FileError::Busy(_))
    ));
    assert_eq!(
        cancel(&cancel_request(42), &searches),
        Ok(json!({"subscription": 42}))
    );

    let running: Vec<_> = (1..=MAX_SEARCHES as u64)
        .map(|id| {
            let control = control(&searches, id);
            let pid = spawned_pid(&control);
            (control, pid)
        })
        .collect();
    drop(searches);
    for (control, pid) in running {
        assert_ended_and_killed(control, pid);
    }
}
