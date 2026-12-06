/* Motion: mark each data-reveal element, and each item of a data-reveal-row, as in once it comes
   into view, then stop watching it. The hero copy comes in on load, in CSS. Without the observer, or with
   reduced motion, everything is in at once. */
(() => {
  const root = document.documentElement;
  if (!root.classList.contains("js-motion")) return;
  const rows = [...document.querySelectorAll("[data-reveal-row]")];
  rows.forEach((row) => [...row.children].forEach((el, i) => el.style.setProperty("--reveal-i", i)));
  const targets = [...document.querySelectorAll("[data-reveal]"), ...rows.flatMap((row) => [...row.children])];
  const show = (el) => el.classList.add("in");
  if (matchMedia("(prefers-reduced-motion: reduce)").matches || !("IntersectionObserver" in window)) { targets.forEach(show); return; }
  const load = [...document.querySelectorAll("[data-reveal-load]")].flatMap((row) => [...row.children]);
  const io = new IntersectionObserver((entries) => {
    entries.forEach((e) => { if (e.isIntersecting || e.boundingClientRect.top < 0) { show(e.target); io.unobserve(e.target); } });
  }, { threshold: 0 });
  targets.filter((el) => !load.includes(el)).forEach((el) => io.observe(el));
})();

