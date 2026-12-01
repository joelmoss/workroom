// Closes the docs sidebar's groups the reader collapsed (js/site.js remembers them), except the
// one holding this page. Loaded as a plain blocking script straight after the sidebar, so a
// closed group never flashes open, and as a file, since the CSP refuses inline script.
// The storage key is the sidebar's own data attribute, which js/site.js reads too.
try {
  const sidebar = document.getElementById('docs-sidebar')
  const collapsed = JSON.parse(localStorage.getItem(sidebar.dataset.docsNavCollapsedKey) || '[]')
  sidebar.querySelectorAll('details').forEach((group) => {
    if (collapsed.includes(group.dataset.docsNavGroup) && !group.querySelector('[aria-current="page"]')) {
      group.open = false
    }
  })
} catch {
  // Storage refused, or not a list: every group stays open.
}
