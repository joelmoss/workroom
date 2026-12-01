// The docs' search box: ⌘K (or Ctrl-K, or /) opens a dialog that searches /docs/search.json.
// The markup is the layout's `[data-docs-search]` dialog; this only drives it.
import { buildIndex, search } from './docs-search-index.js'

const dialog = document.querySelector('[data-docs-search]')
const input = dialog?.querySelector('[data-docs-search-input]')
const list = dialog?.querySelector('[data-docs-search-results]')
let indexPromise
let results = []
let selected = 0

const loadIndex = () => {
  indexPromise ||= fetch('/docs/search.json')
    .then((response) => response.json())
    .then(buildIndex)
    .catch((error) => {
      indexPromise = null
      throw error
    })
  return indexPromise
}

const openSearch = () => {
  if (!dialog || dialog.open) return
  loadIndex().catch(() => {})
  dialog.showModal()
  input.select()
}

const render = () => {
  list.replaceChildren(...results.map((result, i) => {
    const item = document.createElement('li')
    item.role = 'option'
    item.id = `docs-search-result-${i}`
    item.ariaSelected = String(i === selected)
    const link = document.createElement('a')
    link.href = result.url
    const title = document.createElement('strong')
    title.textContent = result.heading ? `${result.page} › ${result.heading}` : result.page
    const excerpt = document.createElement('span')
    excerpt.textContent = result.excerpt
    link.append(title, excerpt)
    item.append(link)
    return item
  }))
  if (input.value.trim() && !results.length) {
    const empty = document.createElement('li')
    empty.className = 'search-empty'
    empty.textContent = `Nothing matches “${input.value.trim()}”.`
    list.append(empty)
  }
  input.setAttribute('aria-activedescendant', results.length ? `docs-search-result-${selected}` : '')
}

if (dialog) {
  input.addEventListener('input', async () => {
    const query = input.value
    let index
    try {
      index = await loadIndex()
    } catch {
      return // offline: the box stays empty
    }
    if (query !== input.value) return // a later keystroke owns the list
    results = search(index, query)
    selected = 0
    render()
  })

  input.addEventListener('keydown', (event) => {
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault()
      if (!results.length) return
      selected = (selected + (event.key === 'ArrowDown' ? 1 : -1) + results.length) % results.length
      render()
      list.children[selected]?.scrollIntoView({ block: 'nearest' })
    } else if (event.key === 'Enter' && results[selected]) {
      event.preventDefault()
      dialog.close()
      window.location.href = results[selected].url
    }
  })

  // A click on the backdrop (the dialog element itself, outside its content) closes it, and so does
  // following a result: one on this page only changes the hash, which would leave the dialog open.
  dialog.addEventListener('click', (event) => {
    if (event.target === dialog || event.target.closest('a')) dialog.close()
  })
}

document.querySelectorAll('[data-docs-search-open]').forEach((button) => {
  button.addEventListener('click', openSearch)
})

document.addEventListener('keydown', (event) => {
  const typing = event.target.closest?.('input, textarea, select, [contenteditable]')
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    event.preventDefault()
    openSearch()
  } else if (event.key === '/' && !typing && !event.metaKey && !event.ctrlKey && !event.altKey) {
    event.preventDefault()
    openSearch()
  }
})
