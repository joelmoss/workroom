/* ===== How it works: steps 1 to 4, as VisPlay scripts (the kit's play-once helper, in the head).
   Each window's markup is its end state; VisPlay rewinds it and plays it once when it comes into
   view, and with reduced motion it stays still. Rewinds can run twice, so each one sets every
   state from scratch. ===== */
(() => {
  const $$ = (root, sel) => [...root.querySelectorAll(sel)];
  const SPIN = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"];
  // Rows come in as a terminal prints them.
  const show = (ctx, rows) => rows.forEach((r) => {
    r.classList.remove("is-off");
    if (!ctx.instant) { r.classList.remove("is-in"); void r.offsetWidth; r.classList.add("is-in"); }
  });
  // Claude's ✻ turns while it works, and rests as ✻.
  function spin(root, ctx, on) {
    const g = root.querySelector("[data-glyph]");
    clearInterval(root._spin);
    g.textContent = "✻";
    if (!on || ctx.instant) return;
    let i = 0;
    root._spin = ctx.every(() => { g.textContent = SPIN[(i += 1) % SPIN.length]; }, 110);
  }
  const visible = (el) => getComputedStyle(el).display !== "none";

  const kinds = {
    // Step 1: each setup step turns from a ring to the spinner to a green tick, about 3.5s. The
    // steps a small frame hides are done at once.
    setup(win) {
      const steps = $$(win, "[data-step]");
      const beats = [];
      let t = 200;
      steps.forEach((s, i) => {
        const shown = visible(s);
        beats.push([t, () => { s.dataset.step = "running"; }]);
        if (shown) t += i === steps.length - 1 ? 1000 : 420;
        beats.push([t, () => { s.dataset.step = "done"; }]);
      });
      return { rewind() { steps.forEach((s) => { s.dataset.step = "pending"; }); }, beats };
    },
    // Step 2: the prompt types itself, the tab takes Claude's title and its working line, then
    // "Read 1 file" and the Cogitating line come in and the count runs up. Then it holds.
    agent(win) {
      const typed = $$(win, "[data-type]");
      const titles = $$(win, "[data-title]");
      const tab = win.querySelector(".pt[data-state]");
      const counts = $$(win, "[data-count]");
      const per = 24;
      const start = 250;
      const end = start + typed.reduce((n, el) => n + el.dataset.type.length, 0) * per + 200;
      titles.forEach((el) => { el.dataset.end = el.textContent; });
      return {
        rewind(r, ctx) {
          spin(r, ctx, false);
          delete r.dataset.phase;
          delete r.dataset.held;
          typed.forEach((el) => { el.textContent = ""; el.classList.remove("is-typing"); });
          titles.forEach((el) => { el.textContent = el.dataset.title; });
          counts.forEach((el) => { el.textContent = "1"; });
          $$(r, "[data-g]").forEach((row) => row.classList.add("is-off"));
          tab.dataset.state = "";
        },
        beats: [
          [start, (r, ctx) => {
            if (ctx.instant) { typed.forEach((el) => { el.textContent = el.dataset.type; }); return; }
            r.dataset.phase = "typing";
            let k = 0;
            let i = 0;
            typed[0].classList.add("is-typing");
            const id = ctx.every(() => {
              const el = typed[k];
              i += 1;
              el.textContent = el.dataset.type.slice(0, i);
              if (i < el.dataset.type.length) return;
              el.classList.remove("is-typing");
              k += 1;
              i = 0;
              if (k < typed.length) typed[k].classList.add("is-typing");
              else clearInterval(id);
            }, per);
          }],
          [end, (r) => {
            delete r.dataset.phase;
            titles.forEach((el) => { el.textContent = el.dataset.end; });
            tab.dataset.state = "working";
          }],
          [end + 350, (r, ctx) => show(ctx, $$(r, '[data-g="read"]'))],
          [end + 750, (r, ctx) => {
            show(ctx, $$(r, '[data-g="spin"]'));
            spin(r, ctx, true);
            if (ctx.instant) { counts.forEach((el) => { el.textContent = el.dataset.count; }); return; }
            const t0 = performance.now();
            const id = ctx.every(() => {
              const p = Math.min(1, (performance.now() - t0) / 1600);
              counts.forEach((el) => { el.textContent = String(Math.max(1, Math.round(p * Number(el.dataset.count)))); });
              if (p >= 1) clearInterval(id);
            }, 40);
          }],
          [end + 2450, (r, ctx) => { spin(r, ctx, false); r.dataset.held = ""; }],
        ],
      };
    },
    // Step 3: Claude at work, its tabs' working line moving; after about 2s it asks, and the
    // hand comes onto its tab and its workroom's tab, with the amber line.
    waiting(win) {
      const waits = $$(win, "[data-wait]");
      const sp = win.querySelector("[data-spin]");
      const ask = $$(win, '[data-g="ask"]');
      return {
        rewind(r, ctx) {
          spin(r, ctx, false);
          waits.forEach((t) => { t.dataset.state = "working"; });
          ask.forEach((row) => row.classList.add("is-off"));
          sp.hidden = false;
        },
        beats: [
          [0, (r, ctx) => spin(r, ctx, true)],
          [2200, (r, ctx) => {
            spin(r, ctx, false);
            sp.hidden = true;
            show(ctx, ask);
            waits.forEach((t) => { t.dataset.state = "waiting"; });
          }],
        ],
      };
    },
    // Step 4: the window fades up (the app reopening), then the conversation is back row by row.
    reopen(win) {
      const rows = $$(win, ".tm .r");
      const beats = [[250, (r) => { delete r.dataset.state; }]];
      rows.forEach((row, i) => beats.push([800 + i * 70, (r, ctx) => show(ctx, [row])]));
      return {
        rewind(r) { r.dataset.state = "closed"; rows.forEach((row) => row.classList.add("is-off")); },
        beats,
      };
    },
  };
  $$(document, "#how-it-works [data-play]").forEach((win) => VisPlay.once(win, kinds[win.dataset.play](win)));
})();
        
