// The "Copy page" button's copy. Run with `make site-js-test` (`node --test`).
import { describe, test } from 'node:test'
import assert from 'node:assert/strict'
import { copyPage, copyText } from '../assets/js/copy-page.js'

const clipboardWith = (written) => ({ writeText: async (text) => { written.push(text) } })

describe('copyPage', () => {
  test('copies the page and says so', async () => {
    const written = []
    const fetch = async () => ({ ok: true, text: async () => '# A page' })
    assert.equal(await copyPage('/docs/a.md', { fetch, clipboard: clipboardWith(written) }), true)
    assert.deepEqual(written, ['# A page'])
  })

  test('copies nothing from an error response', async () => {
    const written = []
    const fetch = async () => ({ ok: false, status: 404, text: async () => '<h1>Not found</h1>' })
    assert.equal(await copyPage('/docs/a.md', { fetch, clipboard: clipboardWith(written) }), false)
    assert.deepEqual(written, [])
  })

  test('copies nothing when offline or the clipboard refuses', async () => {
    const offline = async () => { throw new TypeError('Failed to fetch') }
    assert.equal(await copyPage('/docs/a.md', { fetch: offline, clipboard: clipboardWith([]) }), false)
    const fetch = async () => ({ ok: true, text: async () => 'x' })
    const refusing = { writeText: async () => { throw new Error('denied') } }
    assert.equal(await copyPage('/docs/a.md', { fetch, clipboard: refusing }), false)
  })
})

describe('copyText', () => {
  test('copies a code block and says so', async () => {
    const written = []
    assert.equal(await copyText('make app-build\n', { clipboard: clipboardWith(written) }), true)
    assert.deepEqual(written, ['make app-build\n'])
  })

  test('says so when the clipboard refuses', async () => {
    const refusing = { writeText: async () => { throw new Error('denied') } }
    assert.equal(await copyText('x', { clipboard: refusing }), false)
  })
})
