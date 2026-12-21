# QA Checklist — libghostty migration

Manual QA for the SwiftTerm → libghostty migration (commits `b81d5c6d` migration +
the code-review fixes on top). Run against a Debug build: `make app-run`.

🔧 = regression-tests a specific code-review fix. If something fails, the 🔧 items are
the likeliest suspects.

## A. Launch & engine
- [ ] `make app-run` → app launches, sidebar shows projects.
- [ ] Select a **project root** → a live shell spawns in the root dir (`pwd` confirms).
- [ ] Select a **workroom** → a live shell spawns in the *workroom's* dir, not the root.
- [ ] 🔧 *(optional, fail-soft A2)* Rename `Workroom.app/Contents/Resources/ghostty` aside →
      relaunch → clear "engine unavailable" placeholder, **not a crash**. Restore it after.

## B. Core terminal fidelity
- [ ] Type and run commands; output renders correctly.
- [ ] Run a full-screen TUI (`vim` or `htop`) → draws correctly; **resize the window** →
      reflows cleanly.
- [ ] Scroll back through history (trackpad + ⌘-scroll), then scroll to bottom.
- [ ] `echo $TERM` → `xterm-256color`, or `xterm-ghostty` with Settings ▸ Terminal ▸ Report
      terminal as Ghostty on (confirms the generated config's `term` line reached the shell).

## C. IME / keyboard (the cost center)
- [ ] **Dead keys**: `⌥e` then `e` → `é`.
- [ ] **CJK IME**: switch to a Pinyin/Japanese IME, type → candidate window appears *at the
      cursor*, selection inserts correctly.
- [ ] **Emoji picker** (`⌃⌘Space`) → inserts.
- [ ] **option-as-alt**: `⌥b` / `⌥f` move by word in a shell with readline.
- [ ] 🔧 During active marked (pre-edit) text, hold ⌘ → cursor still updates
      (flagsChanged-during-IME fix).
- [ ] 🔧 **TUI selection prompt in a fresh/just-mounted pane**: start `claude` (or another TUI with
      an ↑/↓ selection prompt) in a newly-opened tab or split pane, trigger the prompt → arrow keys
      and letter keys (e.g. `N`) work immediately without needing to click the pane first
      (createSurface focus-sync — surface created after the pane took first responder).

## D. Shortcuts
- [ ] `⌘T` → new terminal tab in the selected target.
- [ ] `⌘W` → closes the current tab (shell terminated).
- [ ] `⌘1`…`⌘9` → focus the Nth tab.
- [ ] `⌘O` → Add Project sheet.
- [ ] 🔧 **`⌘N`** → reaches the *terminal* (not swallowed by the app); in a shell/TUI that
      binds ⌘N it behaves normally. (⌘N was removed from the app-shortcut allowlist.)
- [ ] `⌘C` / `⌘V` pass through to the terminal (copy/paste work).

## E. Links / ⌘-click
- [ ] **⌘-hover a real file path** (after `ls` in a dir) → hand cursor **+ underline**.
- [ ] **⌘-click a relative path** → opens in the configured editor at the right file (cwd
      resolved via `GHOSTTY_ACTION_PWD` — `cd` into a subdir first to prove it tracks).
- [ ] **⌘-click an absolute path** → opens (always works, even without shell integration).
- [ ] **⌘-click a URL**
      (`printf '\e]8;;https://example.com\e\\link\e]8;;\e\\\n'`) → opens in browser.
- [ ] 🔧 **⌘-click on a non-file word** → does **not** get swallowed; normal text selection
      still happens.
- [ ] **Pointer shape (OSC 22, #466)**: over a pane the pointer is the I-beam;
      `printf '\e]22;pointer\e\\'` → pointing hand, `printf '\e]22;text\e\\'` → I-beam again. The
      shape follows the pane under the pointer (another pane's shape, or a split divider's resize
      cursor, never sticks).
- [ ] 🔧 **Arrow over app overlays (#466)**: the ⌘F find bar, a dialog or sheet, a toast, a pane's
      go-to-bottom button and notice, and a revealed edge sidebar all show the arrow, not the
      terminal's shape beneath them.
- [ ] 🔧 **Pointer position on entry (#466)**: in a mouse-reporting TUI (`htop`, or `vim` with
      `:set mouse=a`), move the pointer out of the pane and back in, then scroll the wheel → the TUI
      scrolls. Same with the window in the background (wheel over an unfocused window).

## F. Selection / copy-on-select
- [ ] Copy-on-select **on**: drag-select → text is on the clipboard (paste elsewhere); no ⌘C.
- [ ] Copy-on-select **off** (toggle in settings): drag-select does **not** auto-copy; ⌘C works.
- [ ] 🔧 **⌘-click a real file**, then immediately drag-select something else → the
      post-file-click mouseUp doesn't suppress the next selection's copy
      (`suppressNextMouseUp` only fires for the file click itself).
- [ ] 🔧 **Right-click** → context menu appears, and afterward the terminal still responds to
      the next click/drag (balancing RELEASE after the menu).

## G. Bell 🔧 (critical regression — was silent)
- [ ] `printf '\a'` (or `tput bel`) → **system beep sounds**.
- [ ] Confirm the bell does **not** create a notification entry in the panel (content-free
      signal, intentionally not logged).

## H. Notifications
- [x] `printf '\e]9;Build finished\a'` in an **unfocused** tab → tab/sidebar **badge**;
      panel shows the entry with title. ✅ verified end-to-end.
- [x] OSC 777: `printf '\e]777;notify;Title;Body text\a'` → entry with title **and** body. ✅ verified.
- N/A OSC 99: `printf '\e]99;;Hello from 99\a'` → not supported by ghostty yet. Verified against
      ghostty `main`: no OSC-99 parser (only OSC 9 / 777 notify; "99" → invalid and dropped), so it
      never reaches the app. **Do not expect the open PR to fix this on its own** — #10467 adds only
      a *parser*, and files the command in the branch that logs "unimplemented OSC callback" and
      discards it; the stream dispatch, apprt action and `ghostty_action_*` tag an embedder would
      need do not exist as PRs. Nor would building our own xcframework from a ref including #10467
      change that. Re-check when **ghostty 1.4.0** ships (issue #5634 is milestoned there). OSC 9/777 cover the common cases meanwhile; SwiftTerm parsed OSC 99
      itself, so this remains a minor regression.
- [ ] Fire an OSC 9 in the **focused/active** tab → **no** notification (focus suppression).
- [ ] **Background the app** (⌘-Tab away), fire an OSC 9 → **system banner** appears.
- [ ] **Click the system banner** → app comes forward and jumps to the **exact tab/target**.
- [ ] Empty-title: `printf '\e]9;\a'` → entry shows "Notification" fallback (not blank).

## I. Theming 🔧
- [ ] Under the **"System"** theme setting, toggle **System Settings → Appearance → Dark**
      while the app is open → **all terminals re-theme**, including **hidden/background tabs**
      (switch to them after and confirm). *(System-mode observer fix.)*
- [ ] Force the app to a fixed Light/Dark theme → terminals match; flipping the OS appearance
      does **not** thrash them (reloadConfig coalesces to a no-op).
- [ ] The rounded-corner container fill matches the terminal background.

## J. Surface budget (perf)
- [ ] Open **50–100 tabs** across projects/workrooms.
- [ ] In Activity Monitor / Instruments: CPU, GPU, and memory stay reasonable.
- [ ] 🔧 Confirm **occluded (background) tabs idle** — no per-frame GPU work for tabs you're
      not looking at; switching away from an animating TUI (`htop`) drops its render cost.

## K. Lifecycle 🔧
- [ ] **Close a tab** → its shell is terminated (no leftover shell process in Activity
      Monitor), no leak.
- [ ] **Delete a workroom** → its tabs are reaped and its badges/history clear.
- [ ] **Detach/remount**: switch away from a tab and back repeatedly → no flicker/blank Metal
      layer (occlusion re-attach is clean).
- [ ] **Quit** (`⌘Q`) → confirm dialog; on Quit, surfaces are reaped then the runtime shuts
      down cleanly (no crash on exit — `applicationWillTerminate` teardown).

## L. Clipboard / OSC 52
- [ ] 🔧 A program writing the clipboard via OSC 52 with `text/plain` → succeeds; non-text
      mime is ignored (no garbage on the pasteboard).
- [ ] OSC 52 **read** works (permissive default — deferred-policy item; just confirm it
      doesn't crash/hang).

## M. Scrollback find (⌘F)
- [ ] `⌘F` (or Edit ▸ Find…) → a find bar appears top-right over the focused terminal; the field
      is focused and ready to type.
- [ ] Type a term present in the scrollback → matches highlight in the viewport and the bar shows
      "n / total"; an absent term shows **No results**.
- [ ] **Next / Previous**: `⌘G` / `⇧⌘G` (and the bar's ▲/▼ buttons, and ↩/⇧↩) step through matches
      and the "n /" index updates; it **wraps** at the ends (next past the last → first, previous
      before the first → last), with no visible flicker through the in-between matches. The wrap is
      synthesized host-side (the engine doesn't wrap), so verify it on a needle with **many** matches.
- [ ] `⌘G` / `⇧⌘G` with **no find bar open** → no-op (the menu command is app-owned, so the key is
      consumed rather than reaching the terminal). Find Next / Previous still shown in Edit ▸ Find.
- [ ] **Esc** (or the ✕ button) closes the bar and clears the highlights; focus returns to the
      terminal.
- [ ] Clear the field → highlights clear (empty needle cancels the search) without closing the bar.
- [ ] **Find from selection**: select text, then start search → the bar opens pre-filled with the
      selection (if wired to `search_selection`).
- [ ] **Per-surface isolation**: open a search in one tab, switch to another → the second tab has no
      bar; switching back restores the first tab's search state. Same across split panes (only the
      **focused** pane shows the bar).
- [ ] Find disabled when no terminal is focused (Edit ▸ Find… greyed; ⌘F a no-op).

## N. Engine bump smoke (run on EVERY libghostty pin change)

**Run this section against the *current* engine first and record the result.** Half of these items
have no correct absolute answer — only "same as before the bump" — so a baseline taken after the
bump is worthless.

**Procedure (learned on the 1.3.2 and 1.5.20260903 bumps; the TODOS entries that held it were removed
2026-10-11, see git history):**
- Bump `GHOSTTY_SHA` in `vcs/scripts/build-ghostty-vt.sh`, and `ZIG_VERSION` to `build.zig.zon`'s
  `minimum_zig_version` at that sha. Both the app and the daemon's shadow terminal build from that one
  pin. A new Zig also means its checksums in `.github/workflows/ci-rust.yml` (Linux),
  `.github/actions/setup-daemon-build/action.yml` (macOS, for CI, the nightly and the release) and
  `vcs/scripts/linux-lint/Dockerfile`, from ziglang.org/download/index.json.
- Sweep the whole of `include/ghostty.h` with `diff -u` between the two refs, then grep `WorkroomApp*`
  for every removed or changed symbol. The 1.5.20260903 bump rewrote the clipboard API wholesale.
- A `BUILD SUCCEEDED` straight after the bump proves nothing: Xcode does not recompile Swift
  when only the binary artifact's header changed. `touch` every file that imports GhosttyKit
  (`grep -rl 'import GhosttyKit' macapp`, tests included) and rebuild, or do a clean build.
  Going back to an older pin in the same checkout (to take a baseline) also fails with
  "ghostty.h has been modified since the module file … was built": `rm -rf
  macapp/DerivedData/Build` and build again. Removing only the precompiled-module folders leaves
  the build graph pointing at files that are gone.
- Since the vt-1.0.0 bump, ghostty.h declares pointer nullability, so `ghostty_runtime_config_s`
  has no empty initializer. Build it from callbacks held in typed constants
  (`let wakeup: ghostty_runtime_wakeup_cb = …`), as `GhosttyApp.initialize` does. With the closures
  written inline as arguments of the initializer, inside that main-actor method, every test that
  opened a run tab aborted the test host (`EXC_BREAKPOINT` in libdispatch, with the stack through
  `closure #1 in GhosttyApp.initialize()`). The closures apparently took the main actor's isolation
  and trapped on the first callback from libghostty's own threads; typed constants do not.
- Regenerate `Resources/ghostty/` (terminfo via `infocmp`/`tic`, `shell-integration/`) from the
  pinned commit; see `Resources/ghostty/SOURCE.md`.
- Refresh `Resources/fonts/` (the variable JetBrains Mono files Settings ▸ Terminal registers for
  a weight or italic on the built-in font) from the new sha's `jetbrains_mono_variable` and
  `jetbrains_mono_variable_italic` sources (`src/build/SharedDeps.zig`), so they match the font the
  engine embeds, and update the version in `third-party/components.json`.
- Check whether ghostty#14444 (the pane-close freeze, #547) has merged, and whether the new sha holds
  it. We take that fix only through a bump (ADR 0061).
- Check whether upstream now accepts an initial surface size or exposes the presented image. Retire
  each patch it replaces. The kit build checks the PTY grid, the first image before any resize and
  access to the presented texture (ADR 0094).
- Check the app's terminal still ignores OSC 7501: `src/termio/stream_handler.zig` at the new sha
  must keep `.program_status` a no-op. The daemon answers a program's probe for every daemon-backed
  pane (#358), so if the app's terminal starts answering too, the program reads two replies. If it
  does, stop the daemon answering for panes the app shows, or the app answering for daemon panes.
- Check upstream still skips Apple's bash: `detectShell` in `src/termio/shell_integration.zig` at
  the new sha must still return no integration for `/bin/bash` on Darwin. `workroomd`'s
  `shell::invocation` mirrors that skip by hand, so if upstream changes it, change both.
- Check `include/module.modulemap` at the new sha. (An older step here pointed at a modulemap
  workaround in `macapp/AGENTS.md`; it was for the jj-era `wr_vcs_uniffiFFI` xcframework, which went
  with jj in b26f5415, and the section with it.)
- The bake gate (how many clean nightlies before the bump enters a `pre` tag) has never been decided.
- Rollback is not one line: revert, `rm -rf macapp/DerivedData/SourcePackages`, rebuild. CI's
  `spm-`/`xcbuild-` cache `restore-keys` can restore a mixed state.

**Scope note:** the risk in a bump is not the C enum. A mid-enum `ghostty_action_tag_e` insert
renumbers tags, but header and static archive ship together and `GhosttyRuntimeAdapter.handleAction`
dispatches on symbolic labels — don't spend the retest budget there.

### IO layer
- [ ] **Surface churn**: open/close ~20 panes in one workroom (⌘T then ⌘W, repeatedly) → no crash,
      no beachball. Record RSS before and after (Activity Monitor or `vmmap`), note the delta — not
      just "roughly its starting point," so a slow leak across future bumps is comparable, not
      eyeballed.
- [ ] **Split churn**: ⌘D / ⌘⇧D and close, repeatedly, including closing the *focused* pane of a
      split → the survivor stays mounted and full-size (never blank).
- [ ] **Workroom switch**: cycle between three workrooms ~10× → each returns to its own live panes;
      no surface renders another workroom's content.
- [ ] **Workroom delete** with live panes in it → panes tear down, app stays up.
      (`EngineBumpSmokeUITests.testDeletingAWorkroomWithLivePanesTearsThemDown` automates it.)
- [ ] **Orphan check** (the one that catches a bad IO patch): a bare shell-name grep
      (`ps -ax | grep zsh`) always matches unrelated shells on the machine — false positive/negative
      both ways. Spawn the pane's shell with a unique marker instead (e.g.
      `MARKER=qa-orphan-$$ zsh -c 'export MARKER; exec zsh'`, or a distinctive argv0), quit the app,
      then `ps -eo pid,command -ax | grep -- "$MARKER"` → no match. Record RSS before/after alongside
      the process check. Repeat after a **force-quit** (`kill -9` the app PID, not ⌘Q, so a stuck
      System-Events dialog can't eat the keystroke).
- [ ] **Run tab**: start a run command, stop it, start it again → no "A server is already running",
      no orphan on the port (`lsof -i :<port>`), and the exit code reported matches reality.
- [ ] **Quit with a live TUI**: `vim` open in one pane, `htop` in another, ⌘Q → clean exit, no
      `EXC_BAD_ACCESS` (see `WorkroomApp.swift:665-678`).
- [ ] **Scrollback-click race** (new 2026-08-12, targets a `mouseButtonCallback`/scrollback-pruning
      use-after-free fixed upstream between our pin and the bump target): select/click a link or text
      while scrollback is actively producing output (e.g. `yes` piped to a pane) → no crash, no
      corrupted selection. Record RSS before/after.
- [ ] **`free_text` leak spot-check** (new 2026-08-12, targets a `ghostty_surface_free_text` fix —
      the function was silently not freeing memory before this pin): loop
      `readFullSurface`/`readSelectionText` (`GhosttySurfaceView.swift:792-857`) a few hundred times
      via the inline-agent or accessibility read path. RSS alone can't distinguish a real leak from
      normal allocator retention at this volume — use Xcode's Instruments (Leaks template) or a
      scripted `leaks <pid>` run around the loop, not just Activity Monitor.

### Behaviour keyed to engine internals (assert *no change*, not correctness)
- [ ] **⌘F wrap + ordering** — `TerminalSearch.navigationPlan` inverts the engine's direction and
      synthesizes wrap host-side. On a needle with many matches: Find Next must walk **down** the
      screen and the counter must count **up**. If either reversed, the engine's ordering moved and
      `navigationPlan` is now wrong, not merely redundant. Re-run §M in full. Source re-read on
      v1.4.0: `src/terminal/search/` and `navigate_search` select in the same directions as before.
- [ ] **Backspace** erases exactly one character. We forward `0x7f` as text, as upstream's
      `ghosttyCharacters` does, and the encoder gives it the same `\x7f` as the keycode-only path
      (`isControl` in `src/input/key_encode.zig`, checked on v1.4.0). If that stops being true,
      `filterSpecialCharacters` needs another look.
- [ ] **⌃Tab** does nothing in a TUI in a single-pane workroom. The engine has bytes for the key, but
      Ghostty's default `next_tab` binding consumes it first and Workroom ignores that action. We
      keep it that way: unbinding it puts `;5;9~` on a shell prompt (#555, won't fix). If it starts
      reaching a TUI, the engine's default binding changed.
- [ ] **Scrollbar overlay** — scroll a long buffer to the middle, to the top, to the bottom → the
      overlay tracks without jumping or sticking.

### Resource contract (silent-failure class)
- [ ] `echo $TERM` → `xterm-256color` by default, `infocmp xterm-ghostty >/dev/null` succeeds, and
      `top` runs (`EngineBumpSmokeUITests` automates all three).
- [ ] **OSC 7 still lands**: `cd` somewhere, then ⌘-click a *relative* path in the output → resolves
      against the new cwd. (Nothing logs when this breaks — it just stops working.)
- [ ] **OSC 133 still lands**: run a long command → the tab title tracks it and clears when it
      ends. A command doesn't make the tab busy by itself: only OSC 9;4 does, so run
      `printf '\033]9;4;1;50\007'; sleep 6` → the busy indicator animates, then clears when the
      command ends (OSC 133;D), well before the 30 s stale-progress timeout.
      (`EngineBumpSmokeUITests.testShellIntegrationTracksAndEndsACommand` automates the title and
      the busy state this way; look at the animation yourself.)
- [ ] **bash exit status reaches the app** (#465): with Homebrew bash (4.4+) as the login shell, run
      `( exit 7 )` → the inline agent banner shows (or auto-diagnose runs, if on); `true` → no
      banner. Exit 7 rather than `false`'s 1, so the code that arrives is plainly the command's.
      Before ghostty#14250, OSC 133;D reported 0 for every bash 4.4+ command. Don't use macOS
      `/bin/bash` (3.2): the integration never loads there, so no banner is the expected result.
      (`EngineBumpSmokeUITests.testBashExitStatusReachesTheApp` automates it in the VM, whose base
      image has Homebrew bash; it skips on a Mac without it.)
- [ ] If `shell-integration/` was regenerated, `make app-test` covers the bytes
      (`GhosttyResourcesTests`) but **not** the contract — both boxes above are the contract.
- [ ] **ssh integration.** We now ship the CLI the wrapper needs: `Contents/MacOS/ghostty` is a
      relative symlink to the app binary (see `ghostty/SOURCE.md`). The parts that are automated —
      the symlink's shape, `+ssh-cache` dispatch, and `GHOSTTY_BIN_DIR` resolving in a live pane —
      are covered by `GhosttyCLITests` and `GhosttyCLIUITests`; **what is left here is the part that
      needs a real remote host.**

      Both ssh features are off by default, and Workroom has no way to turn them on: it doesn't load
      `~/.config/ghostty/config`, and it rewrites its generated config. For this test, add
      `export GHOSTTY_SHELL_FEATURES=cursor,title,path,ssh-env,ssh-terminfo` to your `~/.zshrc` or
      `~/.bash_profile` (the integration reads the variable after those files run, and a pane's
      bash is a login shell, so `~/.bashrc` only counts if that profile sources it), then open a
      new pane and confirm `echo $GHOSTTY_SHELL_FEATURES` lists them. Remove the line when you're done.
      Then `type ssh` → must report a shell *function*, not `/usr/bin/ssh` (that's what proves the
      wrapper loaded at all). `ssh <a host you control> env | grep -E 'COLORTERM|TERM_PROGRAM'` →
      the variables arrive. **Do not** assert merely on the absence of "command not found": a failing
      call is redirected to `/dev/null`, so silence is exactly what a broken wrapper looks like.
- [ ] **ssh cache memoisation** (the thing the symlink actually bought). With `ssh-terminfo` on,
      `ssh <host>` twice. The first connect installs terminfo; the second should skip it, and
      `~/.local/state/ghostty/ssh_cache` should hold a `host|timestamp|xterm-ghostty` line. Before
      the symlink shipped, that file was never written at all.
- [ ] **Shell matrix.** The wrapper is defined in five shells with three different guard styles
      (bash/zsh call the binary bare; fish guards with `test -x`; elvish wraps in `?(…)`; nushell
      uses `^$ghostty … | complete`). Only **bash and zsh** are installed on the current dev machine
      — `nu` on PATH is `@antfu/ni`, not nushell — so **fish, elvish and nushell are UNTESTED**, not
      passing. Nushell is the one to prioritise if it ever gets installed: its `complete` catches
      exit codes, and it is unverified whether it also catches a spawn failure, which is what the
      missing binary used to produce.

### Build shapes CI doesn't cover
- [ ] **Release build links**: `nightly.yml` builds Release-style daily, so this is covered. To see
      it before pushing: `xcodebuild -configuration Release build`.
- [ ] **Bake gate**: N clean nightlies before this enters a `pre` tag.

## O. Config defaults reviewed (Ghostty 1.4.0, #553)

Checked at pin 83fb95624 against the previous pin, 1e9e14af5 (1.3.2-dev). None of these differs
between the two, so Ghostty's 1.4 release notes overstate what changed for us: they compare against
the 1.3 release. Workroom loads only its generated config, so every setting not written there stays
at the engine's default. On a pin change, check each of these still holds.

| Setting | Decision | Why |
|---|---|---|
| `vt-window-resize-allowed` | Keep off | A program must not resize the window from a pane. |
| `vt-xt-checksum-report` | Keep off | Nothing we run uses DECRQCRA. |
| `link-osc8` | Keep on | ⌘-click leaves OSC 8 links to the engine's `OPEN_URL` action and only resolves files for other words. |
| `clipboard-write-limit-bytes` | Keep 64 MiB | It applies only to Kitty clipboard writes, not OSC 52, and `writeClipboard` handles that size. |
| `copy-on-select` | Leave unset | The macOS default is `none`, so the engine can't double up with our own copy-on-select. |
| `scrollback-limit` | Nothing to do | We don't write the old name. `scrollback-limit-bytes` defaults to 50 MB, matching `SCROLLBACK_MAX_BYTES`. |
| ⌘↑ / ⌘↓ | Keep scroll to top and bottom | Decided in #42 and shown in the Go menu. The engine binds them to `jump_to_prompt`, but `handleScrollKeyEquivalent` runs first. ⇧⌘↑ / ⇧⌘↓ fall through to the engine's own `jump_to_prompt` (read from the source, not pressed). |
| `GHOSTTY_SURFACE_ID` | No use | Daemon panes appear to get the creating surface's ID, stale after a reattach. Its only reader is `ghostty +new-tab`, and the embedded runtime's IPC returns false. |
