/* Before the first paint: the page's motion styles apply only with this class (and without
   reduced motion). */
document.documentElement.classList.add("js-motion");

/* ===== Visuals kit: play once. A built visual's markup is its end state. Call
   VisPlay.once(root, { rewind, beats }) in an inline script right after the visual's markup: it
   rewinds the visual to its start before the first paint, and when the visual comes into view it
   plays its beats ([ms, fn(root, ctx)]) once; then it holds. With reduced motion, or no
   IntersectionObserver, nothing rewinds and the end state shows. It returns { play, jump(ms), end };
   ?at=<ms> in the page's address jumps every visual to that moment (for screenshots). Defined in
   the head so a visual's script can call it as soon as its markup is parsed. ===== */
const VisPlay = (() => {
  const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const at = new URLSearchParams(location.search).get("at");
  function player(root, script) {
    let timers = [];
    const ctx = {
      instant: false,
      later(fn, ms) { if (ctx.instant) fn(); else timers.push(setTimeout(fn, ms)); },
      every(fn, ms) { const id = setInterval(fn, ms); timers.push({ i: id }); return id; },
    };
    const stop = () => {
      timers.forEach((t) => (t && t.i ? clearInterval(t.i) : clearTimeout(t)));
      timers = [];
    };
    const run = (until) => {
      stop();
      ctx.instant = until !== undefined;
      script.rewind(root, ctx);
      if (ctx.instant) {
        root.classList.add("vis-instant");
        script.beats.forEach(([ms, fn]) => { if (ms <= until) fn(root, ctx); });
        root.getBoundingClientRect();
        requestAnimationFrame(() => requestAnimationFrame(() => root.classList.remove("vis-instant")));
      } else {
        script.beats.forEach(([ms, fn]) => timers.push(setTimeout(() => fn(root, ctx), ms)));
      }
    };
    return { play: () => run(), jump: (ms) => run(ms), end: () => run(Infinity) };
  }
  function once(root, script) {
    const p = player(root, script);
    root.visPlayer = p;
    if (reduce || !("IntersectionObserver" in window)) return p;
    if (at !== null) { p.jump(Number(at)); return p; }
    script.rewind(root, { instant: true, later() {}, every() {} });
    // In view: 35% of it shows, or it fills half the screen (a window taller than the screen,
    // as on a phone held sideways, never shows 35% of itself).
    const inView = (e) => e.isIntersecting && (e.intersectionRatio >= 0.35
      || (e.rootBounds && e.intersectionRect.height >= e.rootBounds.height * 0.5));
    const seen = new IntersectionObserver((entries) => {
      if (!entries.some(inView)) return;
      seen.disconnect();
      p.play();
    }, { threshold: [0, 0.1, 0.2, 0.35] });
    seen.observe(root);
    return p;
  }
  return { once };
})();
  