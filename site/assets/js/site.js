// The site's behaviour beyond the theme (js/theme.js), search (docs-search.js) and the docs
// page's own (docs-page.js): the docs sidebar on small screens, and its remembered scroll and
// collapsed groups. A module, so deferred: none of it is needed before the first paint.

const root = document.documentElement

// --- The sidebar on small screens ---

const sidebarToggle = document.querySelector('[data-docs-sidebar-toggle]')

const setSidebar = (open) => {
  sidebarToggle?.setAttribute('aria-expanded', String(open))
  root.toggleAttribute('data-docs-sidebar-open', open)
}

sidebarToggle?.addEventListener('click', () => {
  setSidebar(sidebarToggle.getAttribute('aria-expanded') !== 'true')
})

document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && root.hasAttribute('data-docs-sidebar-open')) {
    setSidebar(false)
    sidebarToggle?.focus()
  }
})

// Growing past the phone layout closes it, so it isn't open behind the desktop sidebar.
matchMedia('(max-width: 48rem)').addEventListener('change', (event) => {
  if (!event.matches) setSidebar(false)
})

// --- The sidebar's scroll and groups ---

// Keep the sidebar's scroll across page loads. When that would hide the current page (a fresh
// visit, or arriving from Previous/Next or search), centre it instead.
const sidebar = document.getElementById('docs-sidebar')
if (sidebar) {
  try {
    sidebar.scrollTop = Number(sessionStorage.getItem('docs-sidebar-scroll'))
  } catch {}
  const current = sidebar.querySelector('[aria-current="page"]')?.getBoundingClientRect()
  const box = sidebar.getBoundingClientRect()
  if (current && box.height && (current.top < box.top || current.bottom > box.bottom)) {
    sidebar.scrollTop += current.top - box.top - sidebar.clientHeight / 2
  }

  window.addEventListener('pagehide', () => {
    try {
      sessionStorage.setItem('docs-sidebar-scroll', String(sidebar.scrollTop))
    } catch {}
  })

  // Remember which groups are collapsed; js/nav.js closes them on the next page, except the one
  // holding that page.
  const groups = [...sidebar.querySelectorAll('details')]
  groups.forEach((group) => {
    group.addEventListener('toggle', () => {
      const collapsed = groups.filter((d) => !d.open).map((d) => d.dataset.docsNavGroup)
      try {
        localStorage.setItem(sidebar.dataset.docsNavCollapsedKey,JSON.stringify(collapsed))
      } catch {}
    })
  })
}
