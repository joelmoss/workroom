// The docs' search, ported from Codaset's docs_search.test.js. Run with `make site-js-test`
// (`node --test`).
import { describe, test } from 'node:test'
import assert from 'node:assert/strict'
import { buildIndex, excerpt, search } from '../assets/docs-search-index.js'

const sections = [
  { url: '/docs/guides/prepare-a-project#run-a-setup-script', page: 'Prepare a project',
    heading: 'Run a setup script', text: 'A setup script runs inside every new workroom.' },
  { url: '/docs/guides/prepare-a-project#set-a-run-command', page: 'Prepare a project',
    heading: 'Set a run command', text: 'A run command is what you run most, such as npm run dev.' },
  { url: '/docs/remote/boxd', page: 'boxd', heading: null,
    text: 'boxd is a cloud service that runs each workroom on a machine of its own.' },
]

describe('search', () => {
  const index = buildIndex(sections)

  test('lands on the heading that matched', () => {
    assert.equal(search(index, 'setup script')[0].url, '/docs/guides/prepare-a-project#run-a-setup-script')
  })

  test('finds a page by a prefix of a word', () => {
    assert.equal(search(index, 'clou')[0].url, '/docs/remote/boxd')
  })

  test('forgives a typo', () => {
    assert.equal(search(index, 'comand')[0].heading, 'Set a run command')
  })

  test('returns nothing for a blank query', () => {
    assert.deepEqual(search(index, '   '), [])
  })
})

describe('excerpt', () => {
  test('starts near the first match', () => {
    const text = `${'x '.repeat(100)}needle here`
    assert.ok(excerpt(text, ['needle']).startsWith('…'))
    assert.ok(excerpt(text, ['needle']).includes('needle here'))
  })
})
