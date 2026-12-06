/* Measurement. cta_click: every Download button, with its place (nav for the site header's, hero,
   features, pricing, final-cta). section_view: each section once, when it first shows on screen. */
(() => {
  const ph = (name, props) => window.posthog && window.posthog.capture(name, props);
  document.addEventListener("click", (e) => {
    const a = e.target.closest('a[href="/download"]');
    if (!a) return;
    const section = a.closest("section[id]");
    const place = section ? section.id : a.closest(".site-header") ? "nav" : "page";
    ph("cta_click", { place });
  });
  if (!("IntersectionObserver" in window)) return;
  const seen = new IntersectionObserver((entries) => {
    entries.forEach((e) => {
      if (!e.isIntersecting) return;
      ph("section_view", { section: e.target.id });
      seen.unobserve(e.target);
    });
  }, { threshold: 0 });
  document.querySelectorAll("section[id]").forEach((s) => seen.observe(s));
})();

