// The docs sidebar's collapsed groups are written by js/site.js and read back by js/nav.js, a
// separate blocking script. They agree on one storage key, which the sidebar template names in a
// data attribute, and on the group attribute the template sets. Run with `make site-js-test`.
import { describe, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8')
const sidebar = read('../../vcs/crates/wr-site/templates/partials/sidebar.html')
const scripts = { 'js/site.js': read('../assets/js/site.js'), 'js/nav.js': read('../assets/js/nav.js') }

describe('docs sidebar groups', () => {
  test('the template names the storage key and each group', () => {
    assert.match(sidebar, /id="docs-sidebar"[^>]*data-docs-nav-collapsed-key="[a-z-]+"/)
    assert.match(sidebar, /<details[^>]*data-docs-nav-group="/)
  })

  for (const [name, source] of Object.entries(scripts)) {
    test(`${name} reads the key and the group name from the sidebar, spelling neither`, () => {
      assert.match(source, /dataset\.docsNavCollapsedKey/)
      assert.match(source, /dataset\.docsNavGroup/)
      assert.doesNotMatch(source, /['"`]docs-nav-collapsed['"`]/)
    })
  }
})
