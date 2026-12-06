/* ===== The hero's window: what the app does, as steps. ===== */
const HeroApp = (() => {
  const $$ = (root, sel) => [...root.querySelectorAll(sel)];
  const SPIN = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"];

  // A terminal keeps its newest row in view: it scrolls once its rows outgrow it.
  function scroll(root) {
    $$(root, "[data-scroll]").forEach((rows) => {
      const tm = rows.parentElement;
      const room = tm.clientHeight - parseFloat(getComputedStyle(tm).paddingTop);
      const over = Math.max(0, rows.offsetHeight - room);
      rows.style.transform = `translateY(${-over}px)`;
    });
  }
  function show(root, ctx, group) {
    $$(root, `[data-g="${group}"]`).forEach((r) => {
      r.classList.remove("is-off");
      if (!ctx.instant) { r.classList.remove("is-in"); void r.offsetWidth; r.classList.add("is-in"); }
    });
    scroll(root);
  }
  function spin(root, ctx, on) {
    const s = root.querySelector("[data-spin]");
    if (!s) return;
    clearInterval(root._spin);
    if (!on) { s.hidden = true; scroll(root); return; }
    const next = root.querySelector('.claude [data-g].is-off');
    if (next) next.before(s);
    s.hidden = false;
    scroll(root);
    if (ctx.instant) return;
    const g = s.querySelector(".cc");
    let i = 0;
    root._spin = ctx.every(() => { g.textContent = SPIN[(i += 1) % SPIN.length]; }, 110);
  }
  const wait = (root, state) => $$(root, "[data-wait]").forEach((t) => { t.dataset.state = state; });
  const ci = (root, sel, state) => $$(root, sel).forEach((c) => { c.dataset.ci = state; });

  return {
    scroll,
    // The start: Claude has read the file and is at work (its tab's moving line); the server log
    // and the tests are already there; CI is running.
    rewind(root) {
      $$(root, "[data-g]").forEach((r) => r.classList.toggle("is-off", ["edit", "ask", "log3"].includes(r.dataset.g)));
      clearInterval(root._spin);
      const s = root.querySelector("[data-spin]");
      if (s) s.hidden = true;
      wait(root, "working");
      ci(root, "[data-ci]", "run");
      scroll(root);
    },
    // About three seconds: one more request in the log, Claude's edit and question with the hand on
    // its tabs, then the checks turn green. Then it holds.
    beats: [
      [0, (r, c) => spin(r, c, true)],
      [900, (r, c) => show(r, c, "log3")],
      [1500, (r, c) => { spin(r, c, false); show(r, c, "edit"); }],
      [1850, (r, c) => { show(r, c, "ask"); wait(r, "waiting"); }],
      [2500, (r) => ci(r, '[data-n="1"]', "pass")],
      [3200, (r) => { ci(r, '[data-n="2"]', "pass"); ci(r, ".ci", "pass"); }],
    ],
  };
})();
/* Right after the window's markup, so it rewinds before the first paint and the end state never
   flashes. VisPlay (in the head) skips the rewind with reduced motion. A resize (a phone turned,
   the layout switching to one workroom) scrolls the terminals again for their new size. */
(() => {
  const win = document.querySelector("#hero .hero-visual-win");
  VisPlay.once(win, HeroApp);
  if ("ResizeObserver" in window) new ResizeObserver(() => HeroApp.scroll(win)).observe(win);
})();
        
