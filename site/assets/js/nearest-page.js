// The docs page nearest a path that isn't there, for the 404 page. Pure: not-found.js feeds it
// the missing path and the docs' search index.

const IGNORED = new Set(['docs', 'workroom', 'md', 'html', 'index'])

function words(text) {
  return text.toLowerCase().split(/[^a-z0-9]+/).filter((word) => word && !IGNORED.has(word))
}

function distance(a, b) {
  let row = Array.from({ length: b.length + 1 }, (_, i) => i)
  for (let i = 1; i <= a.length; i++) {
    const next = [i]
    for (let j = 1; j <= b.length; j++) {
      next[j] = Math.min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1))
    }
    row = next
  }
  return row[b.length]
}

// How alike two words are, 0 to 1: equal words, a prefix of one in the other ("setup" in
// "setups"), or a typo or two.
function similarity(a, b) {
  if (a === b) return 1
  const longest = Math.max(a.length, b.length)
  if (Math.min(a.length, b.length) >= 3 && (a.startsWith(b) || b.startsWith(a))) return 0.8
  const alike = 1 - distance(a, b) / longest
  return alike >= 0.7 ? alike : 0
}

// The pages of a search index (its sections' urls and page titles), once each.
export function pagesOf(sections) {
  const pages = new Map()
  for (const { url, page } of sections) {
    const path = url.split('#')[0]
    if (!pages.has(path)) pages.set(path, { url: path, title: page })
  }
  return [...pages.values()]
}

// The page that best matches `path`, or null when nothing is near enough to suggest. The last
// segment of the path counts double: it names the page, where the earlier ones name its group.
export function nearest(path, sections) {
  const segments = path.split('/').filter(Boolean)
  const wanted = segments.flatMap((segment, at) => {
    const weight = at === segments.length - 1 ? 2 : 1
    return words(segment).map((word) => ({ word, weight }))
  })
  if (wanted.length === 0) return null
  const total = wanted.reduce((sum, { weight }) => sum + weight, 0)
  let best = null
  let bestScore = 0
  for (const page of pagesOf(sections)) {
    const have = [...new Set([...words(page.url), ...words(page.title)])]
    const score =
      wanted.reduce(
        (sum, { word, weight }) => sum + weight * Math.max(0, ...have.map((w) => similarity(word, w))),
        0,
      ) / total
    if (score > bestScore) {
      best = page
      bestScore = score
    }
  }
  return bestScore >= 0.5 ? best : null
}
