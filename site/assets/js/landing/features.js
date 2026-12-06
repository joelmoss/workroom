/* ===== Features: the five windows, as VisPlay scripts (the kit's play-once helper, in the head).
   Each window's markup is its end state; VisPlay rewinds it and plays it once when it comes into
   view, and with reduced motion it stays still. Every rewind sets each state from scratch, so a
   replay or an ?at= jump starts clean. ===== */
(() => {
  const $$ = (root, sel) => [...root.querySelectorAll(sel)];
  const SPIN = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"];
  const off = (els) => els.forEach((el) => el.classList.add("is-off"));
  // Something comes on screen as the app draws it: at once, with a short fade.
  const on = (ctx, els) => els.forEach((el) => {
    el.classList.remove("is-off");
    if (!ctx.instant) { el.classList.remove("is-in"); void el.offsetWidth; el.classList.add("is-in"); }
  });
  const g = (root, name) => $$(root, `[data-g="${name}"]`);
  // Claude's ✻ turns while it works, and rests as ✻.
  function spin(root, ctx, run) {
    clearInterval(root._spin);
    const glyphs = $$(root, "[data-glyph]");
    glyphs.forEach((el) => { el.textContent = "✻"; });
    if (!run || ctx.instant) return;
    let i = 0;
    root._spin = ctx.every(() => { i += 1; glyphs.forEach((el) => { el.textContent = SPIN[i % SPIN.length]; }); }, 110);
  }
  // A command types itself, a key at a time, the cursor after it.
  function type(ctx, el, per) {
    const text = el.dataset.type;
    if (ctx.instant) { el.textContent = text; return; }
    let i = 0;
    el.classList.add("is-typing");
    const id = ctx.every(() => {
      i += 1;
      el.textContent = text.slice(0, i);
      if (i < text.length) return;
      clearInterval(id);
      el.classList.remove("is-typing");
    }, per);
  }

  const kinds = {
    // 01: each setup step turns from a ring to the spinner to a green tick, about 3.5s; then the
    // sidebar's spinner stops and Details say where the workroom runs.
    setup(win) {
      const steps = $$(win, "[data-step]");
      const busy = win.querySelector("[data-creating]");
      const beats = [];
      let t = 350;
      steps.forEach((s, i) => {
        beats.push([t, () => { s.dataset.step = "running"; }]);
        t += i === steps.length - 1 ? 900 : 260;
        beats.push([t, () => { s.dataset.step = "done"; }]);
      });
      beats.push([t + 250, (r, ctx) => { busy.classList.add("is-off"); off(g(r, "none")); on(ctx, g(r, "where")); }]);
      return {
        rewind(r) {
          steps.forEach((s) => { s.dataset.step = "pending"; });
          busy.classList.remove("is-off");
          g(r, "none").forEach((el) => el.classList.remove("is-off"));
          off(g(r, "where"));
        },
        beats,
      };
    },
    // 02: both agents at work (the moving lines under their tabs); Claude asks at about 2s, and
    // the hand lands on its tabs; Codex finishes at about 3.3s and its tab takes the check.
    waiting(win) {
      const waits = $$(win, "[data-wait]");
      const cx = win.querySelector('[data-agent="codex"]');
      const secs = win.querySelector("[data-secs]");
      return {
        rewind(r, ctx) {
          spin(r, ctx, false);
          clearInterval(r._tick);
          waits.forEach((t) => { t.dataset.state = "working"; });
          cx.dataset.state = "working";
          off(g(r, "ask"));
          off(g(r, "cxdone"));
          g(r, "work").concat(g(r, "cxwork")).forEach((el) => el.classList.remove("is-off"));
          secs.textContent = secs.dataset.secs;
        },
        beats: [
          [0, (r, ctx) => {
            spin(r, ctx, true);
            if (ctx.instant) return;
            let s = Number(secs.dataset.secs);
            r._tick = ctx.every(() => { s += 1; secs.textContent = String(s); }, 1000);
          }],
          [2100, (r, ctx) => {
            spin(r, ctx, false);
            off(g(r, "work"));
            on(ctx, g(r, "ask"));
            waits.forEach((t) => { t.dataset.state = "waiting"; });
          }],
          [3300, (r, ctx) => {
            clearInterval(r._tick);
            off(g(r, "cxwork"));
            on(ctx, g(r, "cxdone"));
            cx.dataset.state = "done";
          }],
        ],
      };
    },
    // 03: the window opens, each terminal's rows come back, Claude's pane says it resumed; then
    // the Run button (⌘R) starts the dev server: the run mark, "Running", the toast, the boot log.
    reopen(win) {
      const panes = $$(win, ".tm").map((tm) => $$(tm, '.r:not([data-g="boot"])'));
      const boot = g(win, "boot");
      const press = win.querySelector(".features-visual-press");
      const tabMark = win.querySelector(".pt .runplay");
      const run = (r, going) => {
        $$(r, "[data-run]").forEach((el) => el.classList.toggle("is-off", el.dataset.run !== (going ? "on" : "off")));
        tabMark.classList.toggle("stopped", !going);
      };
      const beats = [[250, (r) => { delete r.dataset.state; }]];
      panes.forEach((rows) => rows.forEach((row, i) => beats.push([750 + i * 45, (r, ctx) => on(ctx, [row])])));
      beats.push([1600, (r, ctx) => on(ctx, g(r, "note"))]);
      beats.push([2500, (r, ctx) => {
        if (ctx.instant) return;
        press.classList.remove("is-down");
        void press.offsetWidth;
        press.classList.add("is-down");
      }]);
      beats.push([2650, (r, ctx) => { run(r, true); on(ctx, g(r, "toast")); }]);
      boot.forEach((row, i) => beats.push([2800 + i * 120, (r, ctx) => on(ctx, [row])]));
      beats.push([2800 + boot.length * 120 + 700, (r) => { r.dataset.held = ""; }]);
      return {
        rewind(r) {
          r.dataset.state = "closed";
          delete r.dataset.held;
          panes.forEach((rows) => off(rows));
          off(boot);
          off(g(r, "note"));
          off(g(r, "toast"));
          press.classList.remove("is-down");
          run(r, false);
        },
        beats,
      };
    },
    // 04: four splits, one after another: acme-api's Codex pane splits right (a dev server), then
    // down (a shell), then acme-app's Claude pane does the same (a dev server, then tests). Each new
    // pane takes the focus ring and types its command; the workroom widens by its terminals. The
    // focus ends in acme-app, the workroom a phone shows.
    split(win) {
      const wrs = $$(win, ".row > .wr");
      const tabs = $$(win, ".tb [data-wr]");
      const claude = win.querySelector(".pt[data-state]");
      const focus = (pn) => {
        $$(win, ".pn").forEach((p) => {
          p.classList.toggle("is-focus", p === pn);
          p.querySelector(".tm").classList.toggle("dim", p !== pn);
        });
        const wr = pn.closest(".wr");
        wrs.forEach((w) => w.classList.toggle("is-focus", w === wr));
        tabs.forEach((t) => t.classList.toggle("is-current", t.dataset.wr === wr.dataset.wr));
        const k = pn.dataset.split || "0";
        $$(wr, ".pt").forEach((t) => t.classList.toggle("is-current", (t.dataset.split || "0") === k));
        // The focused pane's cursor is a block; the others' are hollow.
        $$(win, ".cur").forEach((c) => {
          const here = c.closest(".pn") === pn;
          c.classList.toggle("solid", here);
          c.classList.toggle("hollow", !here);
        });
      };
      const per = 24;
      const beats = [[0, (r, ctx) => spin(r, ctx, true)]];
      let t = 450;
      ["3", "4", "1", "2"].forEach((k) => {
        const els = $$(win, `[data-split="${k}"]`);
        const pn = els.find((el) => el.classList.contains("pn"));
        const wr = pn.closest(".wr");
        const cmd = pn.querySelector("[data-type]");
        const out = $$(pn, "[data-out]");
        beats.push([t, (r, ctx) => {
          wr.querySelector(".stack").classList.remove("is-off");
          wr.querySelector(".pt-group").classList.remove("is-solo");
          wr.style.setProperty("--across", 2);
          on(ctx, els);
          focus(pn);
        }]);
        beats.push([t + 200, (r, ctx) => type(ctx, cmd, per)]);
        const t0 = t + 200 + cmd.dataset.type.length * per + 120;
        out.forEach((row, i) => beats.push([t0 + i * 60, (r, ctx) => on(ctx, [row])]));
        t = t0 + out.length * 60 + 60;
      });
      beats.push([t + 300, (r, ctx) => { spin(r, ctx, false); r.dataset.held = ""; }]);
      return {
        rewind(r, ctx) {
          spin(r, ctx, false);
          delete r.dataset.held;
          wrs.forEach((w) => {
            w.style.setProperty("--across", 1);
            w.querySelector(".stack").classList.add("is-off");
            w.querySelector(".pt-group").classList.add("is-solo");
          });
          off($$(r, "[data-split], [data-out]"));
          $$(r, "[data-type]").forEach((el) => { el.textContent = ""; el.classList.remove("is-typing"); });
          claude.dataset.state = "working";
          focus(wrs[1].querySelector(".pn"));
        },
        beats,
      };
    },
    // 05: the file is chosen and its diff draws, row by row; then lint and test pass, CI says
    // passing, and the Merge button appears.
    review(win) {
      const sides = $$(win, ".features-visual-side").map((s) => $$(s, ".r"));
      const file = win.querySelector(".features-visual-fsel");
      const ci = (r, sel, s) => $$(r, sel).forEach((c) => { c.dataset.ci = s; });
      const beats = [[150, () => file.classList.add("is-sel")]];
      const n = Math.max(...sides.map((s) => s.length));
      for (let i = 0; i < n; i += 1) beats.push([350 + i * 35, (r, ctx) => on(ctx, sides.map((s) => s[i]).filter(Boolean))]);
      beats.push(
        [1300, (r, ctx) => on(ctx, g(r, "log"))],
        [1700, (r) => ci(r, '[data-n="1"]', "pass")],
        [2400, (r) => { ci(r, '[data-n="2"]', "pass"); ci(r, ".ci", "pass"); }],
        [2750, (r, ctx) => {
          delete r.dataset.merge;
          if (ctx.instant) return;
          const m = r.querySelector(".merge");
          m.classList.remove("is-in");
          void m.offsetWidth;
          m.classList.add("is-in");
        }],
      );
      return {
        rewind(r) {
          file.classList.remove("is-sel");
          sides.forEach((rows) => off(rows));
          off(g(r, "log"));
          ci(r, "[data-ci]", "run");
          r.dataset.merge = "off";
        },
        beats,
      };
    },
  };
  $$(document, "#features [data-play]").forEach((win) => VisPlay.once(win, kinds[win.dataset.play](win)));
})();
        
