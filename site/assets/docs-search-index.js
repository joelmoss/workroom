// The docs' full-text search: a MiniSearch index over every heading section of every page (the
// entries of /docs/search.json, built by the site generator), so a hit opens the page at the
// heading that matched. No DOM here, so it runs under `node --test` (`make site-js-test`).
// vendor/minisearch is dist/es of the npm package minisearch 7.3.0, unmodified.
import MiniSearch from './vendor/minisearch/index.js'

export function buildIndex(sections) {
  const index = new MiniSearch({
    fields: ['page', 'heading', 'text'],
    storeFields: ['url', 'page', 'heading', 'text'],
    idField: 'url',
    searchOptions: {
      boost: { page: 3, heading: 2 },
      prefix: true,
      fuzzy: 0.2,
      combineWith: 'AND',
    },
  })
  index.addAll(sections)
  return index
}

// The best results for `query`, at most `limit`, each with a short excerpt around the first match.
export function search(index, query, limit = 8) {
  const trimmed = query.trim()
  if (!trimmed) return []

  return index.search(trimmed).slice(0, limit).map((result) => ({
    url: result.url,
    page: result.page,
    heading: result.heading,
    excerpt: excerpt(result.text, result.terms),
  }))
}

export function excerpt(text, terms, radius = 60) {
  if (!text) return ''
  const lower = text.toLowerCase()
  const at = terms.map((term) => lower.indexOf(term.toLowerCase())).filter((i) => i >= 0)
  const hit = at.length ? Math.min(...at) : 0
  const start = Math.max(0, hit - radius)
  const end = Math.min(text.length, hit + radius * 2)
  return `${start > 0 ? '…' : ''}${text.slice(start, end).trim()}${end < text.length ? '…' : ''}`
}
