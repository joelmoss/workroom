// The 404 page: suggests the docs page nearest the address that wasn't found, from the docs'
// search index. Without the index, or a page near enough, the suggestion stays hidden.
import { nearest } from '/assets/js/nearest-page.js'

const suggestion = document.querySelector('[data-nearest]')
if (suggestion) {
  try {
    const response = await fetch('/docs/search.json')
    if (response.ok) {
      const page = nearest(location.pathname, await response.json())
      if (page) {
        const link = suggestion.querySelector('a')
        link.href = page.url
        link.textContent = page.title
        suggestion.hidden = false
      }
    }
  } catch {
    // The links on the page are enough.
  }
}
