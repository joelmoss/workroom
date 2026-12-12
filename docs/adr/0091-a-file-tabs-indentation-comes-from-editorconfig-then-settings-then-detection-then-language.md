# A file tab's indentation comes from .editorconfig, then Settings, then detection, then its language

Decided 2026-12-12 (owner, in #900). Status: accepted.

A file tab has to know how Tab indents (tabs or spaces, and how many), how wide a tab is drawn, and whether saving trims trailing whitespace or adds a final newline. Each of these comes from the first source that sets it:

1. **The workroom's `.editorconfig` files.** Walk up from the file's folder, merging every `.editorconfig` found, nearest first, and stop at one with `root = true` or at the workroom's root, whichever comes first. `~/.editorconfig` and anything above the workroom are never read: the rules belong to the repository, so a workroom on a host and the same workroom on this Mac indent alike. Only `indent_style`, `indent_size`, `tab_width`, `insert_final_newline` and `trim_trailing_whitespace` are honoured. `end_of_line` and `charset` are ignored, because a save keeps the file's own line endings and encoding (ADR 0088). The files are read through the workroom's file service when the buffer opens and again on every save, and are not watched. A file that can't be read or parsed is skipped silently.
2. **Settings ▸ Editor**, when its value is fixed rather than Detect. Tab width has no Detect: its setting (default 4) is the fallback after `tab_width` and then `indent_size`.
3. **Detection**, once, when the file opens: tabs win if more indented lines start with a tab than with spaces; otherwise spaces, at the most common step of 2, 4 or 8. Fewer than 5 indented lines say nothing.
4. **The language default**: tabs for Go and Makefiles; 4 spaces for Python, Swift, Rust and SQL; 2 spaces for Ruby, JavaScript, TypeScript, TSX, JSON, YAML, TOML, HTML, CSS, Markdown and Bash; 4 spaces for anything else.

The on-save rules have only the first two sources, and are off unless one of them turns them on. A save that trims or adds a newline makes that change in the buffer, as one undoable step, before it writes, so the tab shows what was saved. A final newline is never removed.

The resolution lives in the `EditorRules` package (`EditorRulesResolver`), so it is tested without the app, and the app only supplies the inputs: the merged `.editorconfig` properties the buffer holds, the settings, and the detection the buffer ran when it opened. Diffs draw a file's tabs at the width its file tab would.

Rejected: a per-tab override, or an indicator showing which source won (more UI than the problem needs; `.editorconfig` or Settings is where you change it). Rejected: watching `.editorconfig` (a watcher per folder for a file that rarely changes; reading on open and save catches every change that matters). Rejected: detection overriding a fixed setting (a setting you chose should win over a guess). Rejected: walking above the workroom root or reading `~/.editorconfig` (rules from outside the repository would make the same file indent differently on different machines).
