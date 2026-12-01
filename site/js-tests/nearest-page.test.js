// The 404 page's nearest-page suggestion. Run with `make site-js-test` (`node --test`).
import { describe, test } from 'node:test'
import assert from 'node:assert/strict'
import { nearest } from '../assets/js/nearest-page.js'

const sections = [
  { url: '/docs/guides/prepare-a-project#run-a-setup-script', page: 'Prepare a project' },
  { url: '/docs/guides/prepare-a-project#set-a-run-command', page: 'Prepare a project' },
  { url: '/docs/remote/boxd', page: 'boxd' },
  { url: '/docs/app/terminals-and-tabs', page: 'Terminals and tabs' },
]

describe('nearest', () => {
  test('finds a page whose name was mistyped', () => {
    assert.equal(nearest('/docs/remote/boxdd', sections).url, '/docs/remote/boxd')
    assert.equal(nearest('/docs/terminal-and-tab', sections).url, '/docs/app/terminals-and-tabs')
  })

  test('finds a page by its title when its group is wrong', () => {
    assert.equal(nearest('/docs/guides/boxd', sections).url, '/docs/remote/boxd')
  })

  test('follows an old address that was not mapped', () => {
    assert.equal(nearest('/workroom/docs/guides/prepare-project.md', sections).url, '/docs/guides/prepare-a-project')
  })

  test('suggests each page once', () => {
    assert.equal(nearest('/prepare', sections).title, 'Prepare a project')
  })

  test('suggests nothing when nothing is near', () => {
    assert.equal(nearest('/pricing', sections), null)
    assert.equal(nearest('/', sections), null)
    assert.equal(nearest('/docs', sections), null)
  })
})
