// Light, dark or auto (site/DESIGN.md). Loaded in <head> as a plain blocking script, before the
// stylesheets, so a stored Light or Dark is on <html> before the first paint: a dark-mode reader
// never sees a white flash, with no inline script for the CSP to refuse.
//
// The header's theme button cycles Auto → Light → Dark. Auto stores nothing and follows the OS;
// CSS shows the icon for the current choice, so the button is right before this file's click
// handling exists.
;(() => {
  const root = document.documentElement
  const KEY = 'theme'
  const NAMES = { '': 'Auto', light: 'Light', dark: 'Dark' }
  const ORDER = Object.keys(NAMES)

  const current = () => root.dataset.theme || ''

  const stored = () => {
    try {
      const theme = localStorage.getItem(KEY) || ''
      return theme in NAMES ? theme : ''
    } catch {
      return '' // Storage refused (site data blocked): follow the OS.
    }
  }

  // The browser's own chrome (Safari's tab bar, a phone's status bar) takes the page's colour:
  // the media-keyed metas follow the OS, so a forced theme points both at its own.
  const tint = () => {
    const metas = [...document.querySelectorAll('meta[name="theme-color"][media]')]
    metas.forEach((meta) => { meta.dataset.colour ||= meta.content })
    const forced = metas.find((meta) => current() && meta.media.includes(current()))
    metas.forEach((meta) => { meta.content = (forced || meta).dataset.colour })
  }

  const label = () => {
    const name = `Theme: ${NAMES[current()]}`
    document.querySelectorAll('[data-site-theme]').forEach((button) => {
      button.setAttribute('aria-label', name)
      button.title = name
    })
  }

  const apply = (theme) => {
    if (theme) root.dataset.theme = theme
    else delete root.dataset.theme
    label()
    tint()
  }

  apply(stored())

  document.addEventListener('DOMContentLoaded', () => apply(current()))

  document.addEventListener('click', (event) => {
    if (!event.target.closest?.('[data-site-theme]')) return
    const theme = ORDER[(ORDER.indexOf(current()) + 1) % ORDER.length]
    apply(theme)
    try {
      if (theme) localStorage.setItem(KEY, theme)
      else localStorage.removeItem(KEY)
    } catch {
      // Storage refused (a private window): the choice lasts for this page only.
    }
  })

  // A choice made in another tab applies here too.
  window.addEventListener('storage', (event) => {
    if (event.key === KEY || event.key === null) apply(stored())
  })
})()
