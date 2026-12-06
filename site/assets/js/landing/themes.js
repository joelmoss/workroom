/* The themes burst: the live site's (site/assets/js/landing.js), its scroll progress swapped for
   a clock, so it plays once when the band comes into view, as every built visual on the page
   does, then holds. Every frame is a function of t, seconds into the video's 2.4s first beat
   (WorkroomThemes.swift, sceneHook), whose timings, easings and spiral it keeps. */
(() => {
  const scene = document.querySelector(".themes-scene");
  if (!scene || matchMedia("(prefers-reduced-motion: reduce)").matches || !("IntersectionObserver" in window)) return;
  if (new URLSearchParams(location.search).has("at")) return;
  const TIMELINE = 2.4;
  const clamp = (n) => Math.min(1, Math.max(0, n));
  const lerp = (a, b, t) => a + (b - a) * t;
  const progressOf = (t, start, length) => clamp((t - start) / length);
  const expoOut = (x) => (x >= 1 ? 1 : 1 - 2 ** (-10 * x));
  const expoIn = (x) => (x <= 0 ? 0 : 2 ** (10 * (x - 1)));
  const expoInOut = (x) => (x <= 0 ? 0 : x >= 1 ? 1 : x < 0.5 ? 2 ** (20 * x - 10) / 2 : (2 - 2 ** (-20 * x + 10)) / 2);
  // A damped spring from 0 to 1 that overshoots a little; x is normalised time (1 is settled).
  const spring = (x, bounce = 1) => (x <= 0 ? 0 : x >= 1.4 ? 1 : 1 - Math.exp(-7.5 * x) * Math.cos((10 + 6 * bounce) * x));
  // The same scatter on every load: each swatch's delay, tilt and drift from a seeded generator.
  const random = (seed) => {
    let s = seed + 0x6d2b79f5;
    return () => {
      s = Math.imul(s ^ (s >>> 15), s | 1) + 0x6d2b79f5;
      let r = Math.imul(s ^ (s >>> 7), s | 61) ^ s;
      r = (r + Math.imul(r ^ (r >>> 13), r | 1)) ^ r;
      return ((r ^ (r >>> 14)) >>> 0) / 4294967296;
    };
  };
  const motion = (index) => {
    const next = random(index + 1);
    return { delay: next() * 0.25, tilt: (next() - 0.5) * 0.9, drift: next() - 0.5 };
  };
  const field = scene.querySelector(".tm-field");
  const mock = scene.querySelector(".themes-mock");
  const shadow = mock.querySelector(".tm-shadow");
  const head = scene.querySelector(".themes-head");
  const count = mock.querySelector(".tm-count");
  const number = count.querySelector(".tm-count-number");
  const letters = [...count.querySelectorAll(".tm-count-label span")];
  const total = Number(number.textContent);
  const flakes = [...field.querySelectorAll(".tm-fs")].map((el) => ({
    el, spot: el.closest("svg"), index: Number(el.dataset.i), depth: Number(el.dataset.d), ...motion(Number(el.dataset.i)),
  }));
  let g;
  // Where a swatch is in the burst at time t, from the middle, in the video's frame (1920 by
  // 1080) scaled to the band, and how it turns.
  const burstAt = (t, index, depth, drift, tilt) => {
    const spread = expoOut(progressOf(t, 0, 1.1));
    const angle = index * 2.39996 + t * 0.25 * (depth - 0.4);
    const distance = (180 + Math.sqrt(index) * 105) * spread * depth;
    return { x: Math.cos(angle) * distance * 1.25 * g.sx, y: Math.sin(angle) * distance * 0.8 * g.sy, rotate: tilt + t * 0.3 * drift };
  };
  // Layout, measured when it plays: the pane on screen (wide, or narrow on a phone) and where
  // its middle is in the field's coordinates.
  const measure = () => {
    const settings = [...mock.querySelectorAll(".tm-settings")].find((svg) => svg.getClientRects().length);
    const view = settings.viewBox.baseVal;
    const sr = settings.getBoundingClientRect();
    const fr = field.getBoundingClientRect();
    const scale = sr.width / view.width;
    const restScale = parseFloat(getComputedStyle(field.querySelector(".tm-fs-size")).scale) || 1;
    g = {
      sx: fr.width / 1920, sy: scene.getBoundingClientRect().height / 1080,
      cx: sr.left + sr.width / 2 - fr.left, cy: sr.top + sr.height / 2 - fr.top,
      scale, view, flakeScale: ((150 / 1400) * view.width * scale * 1.15) / (150 * restScale),
      frame: settings.querySelector(".tm-frame"),
      washes: [...settings.querySelectorAll(".tm-neutral")],
      pops: [...settings.querySelectorAll(".tm-pop")],
      tiles: [...settings.querySelectorAll(".tm-tile")].map((el, n) => ({
        el, x: Number(el.dataset.x), y: Number(el.dataset.y), width: Number(el.dataset.w), index: 3 + n * 6, ...motion(1000 + n),
      })),
    };
    flakes.forEach((f) => { f.restX = f.spot.x.baseVal.value; f.restY = f.spot.y.baseVal.value; });
  };
  const render = (t) => {
    const { cx, cy, scale, view, flakeScale } = g;
    // The field: out of the middle with the burst, then easing to rest.
    const settle = expoInOut(progressOf(t, 1.0, 0.9));
    flakes.forEach(({ el, index, depth, delay, tilt, drift, restX, restY }) => {
      const appear = spring(progressOf(t, delay, 0.7), 0.6);
      const b = burstAt(t, index, depth, drift, tilt);
      const x = lerp(cx + b.x, restX, settle) - restX;
      const y = lerp(cy + b.y, restY, settle) - restY;
      el.style.opacity = clamp(appear * 4);
      el.style.transform = `translate(${x}px, ${y}px) rotate(${b.rotate * (1 - settle)}rad) scale(${Math.max(0, appear * lerp(flakeScale, 1, settle))})`;
    });
    // The tiles: in the burst like any swatch, then to their places in the grid.
    const land = expoInOut(progressOf(t, 1.05, 0.7));
    g.tiles.forEach(({ el, x, y, width, index, delay, tilt, drift }) => {
      const appear = spring(progressOf(t, delay, 0.7), 0.6);
      const b = burstAt(t, index, 1, drift, tilt);
      const dx = (view.width / 2 + b.x / scale - x) * (1 - land);
      const dy = (view.height / 2 + b.y / scale - y) * (1 - land);
      const size = lerp((150 * 1.15 * (view.width / 1400)) / width, 1, land);
      el.style.opacity = clamp(appear * 4);
      el.style.transform = land >= 1 ? "" : `translate(${dx}px, ${dy}px) rotate(${b.rotate * (1 - land)}rad) scale(${Math.max(0, appear * size)})`;
    });
    // The window resolves around the tiles as the count clears; then the previews take the
    // theme's colours and a star pops on.
    const frameIn = progressOf(t, 1.35, 0.7);
    const frameScale = frameIn >= 1 ? "" : `scale(${0.94 + 0.06 * spring(frameIn, 0.5)})`;
    g.frame.style.opacity = shadow.style.opacity = expoOut(frameIn);
    g.frame.style.transform = shadow.style.transform = frameScale;
    const wash = 1 - expoInOut(progressOf(t, 1.85, 0.4));
    g.washes.forEach((el) => { el.style.opacity = wash; });
    const pop = progressOf(t, 2.05, 0.35);
    g.pops.forEach((el) => { el.style.opacity = clamp(pop * 4); el.style.transform = pop >= 1 ? "" : `scale(${spring(pop, 1.2)})`; });
    // The head: once the window has formed, never over the burst or the count.
    const headIn = progressOf(t, 1.75, 0.45);
    head.style.opacity = expoOut(headIn);
    head.style.transform = headIn >= 1 ? "" : `translateY(${(1 - expoOut(headIn)) * 12}px)`;
    // The count pops in and runs up, then blows past the reader as the tiles land.
    const leave = progressOf(t, 0.95, 0.4);
    count.style.visibility = leave >= 1 ? "hidden" : "";
    if (leave >= 1) return;
    const popIn = spring(progressOf(t, 0, 0.6), 0.7);
    number.textContent = Math.round(total * expoOut(progressOf(t, 0.05, 0.85)));
    number.style.transform = `scale(${0.6 + 0.4 * popIn})`;
    count.style.opacity = (1 - leave) ** 2 * clamp((t - 0.04) / 0.12);
    count.style.transform = `scale(${1 + expoIn(leave) * 2.2})`;
    letters.forEach((letter, i) => {
      const p = progressOf(t - 0.3, i * 0.04, 0.55);
      letter.style.opacity = clamp(p * 4);
      letter.style.transform = `translateY(${(1 - spring(p, 0.35)) * 1.05}em)`;
    });
  };
  // Rewound before the first paint; played once when 35% of it shows (or it fills half the screen).
  scene.classList.add("is-live");
  // The head plays with the burst, not the page's reveal.
  head.removeAttribute("data-reveal");
  measure();
  render(0);
  const seen = new IntersectionObserver((entries) => {
    if (!entries.some((e) => e.isIntersecting && (e.intersectionRatio >= 0.35 || e.intersectionRect.height >= innerHeight * 0.5))) return;
    seen.disconnect();
    measure();
    let start;
    const step = (now) => {
      start ??= now;
      const t = Math.min(TIMELINE, (now - start) / 1000);
      render(t);
      if (t < TIMELINE) requestAnimationFrame(step);
    };
    requestAnimationFrame(step);
  }, { threshold: [0, 0.2, 0.35, 0.6] });
  seen.observe(scene);
  addEventListener("resize", () => { if (g) measure(); });
})();
