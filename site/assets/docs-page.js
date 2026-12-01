// What a docs page does in the browser besides search (docs-search.js): the "Copy page" and
// per-code-block copy buttons, and marking the section being read in "On this page".

import { copyPage, copyText } from '/assets/js/copy-page.js'

const codeOf = (pre) => pre.querySelector('code')?.textContent ?? pre.textContent

// --- Copy buttons ---

const copied = (button, label) => {
  button.textContent = 'Copied'
  setTimeout(() => { button.textContent = label }, 1500)
}

document.querySelectorAll('[data-docs-copy-page]').forEach((button) => {
  button.addEventListener('click', async () => {
    // On a failure the button stays as it was.
    if (await copyPage(button.dataset.docsCopyPage)) copied(button, 'Copy page')
  })
})

document.querySelectorAll('.prose pre').forEach((pre) => {
  const button = document.createElement('button')
  button.type = 'button'
  button.className = 'copy-code'
  button.textContent = 'Copy'
  button.addEventListener('click', async () => {
    // On a failure the button stays as it was.
    if (await copyText(codeOf(pre))) copied(button, 'Copy')
  })
  pre.append(button)
})

// --- On this page: mark the section being read ---

// The current section is the last heading scrolled past the header: the first one above that, and
// the last one at the bottom of the page, whose short final sections never reach the top.
const root = document.documentElement
const tocLinks = [...document.querySelectorAll('.docs-toc a')]
const headings = tocLinks.map((link) => document.getElementById(decodeURIComponent(link.hash.slice(1))))
if (tocLinks.length && !headings.includes(null)) {
  const markCurrent = () => {
    const line = (parseFloat(getComputedStyle(root).scrollPaddingTop) || 0) + 1
    const atBottom = window.innerHeight + window.scrollY >= root.scrollHeight - 2
    let index = atBottom ? headings.length - 1 : 0
    if (!atBottom) headings.forEach((heading, i) => { if (heading.getBoundingClientRect().top <= line) index = i })
    tocLinks.forEach((link, i) => {
      if (i === index) link.setAttribute('aria-current', 'true')
      else link.removeAttribute('aria-current')
    })
  }
  let queued = false
  const queue = () => {
    if (queued) return
    queued = true
    requestAnimationFrame(() => { queued = false; markCurrent() })
  }
  window.addEventListener('scroll', queue, { passive: true })
  window.addEventListener('resize', queue)
  markCurrent()
}
