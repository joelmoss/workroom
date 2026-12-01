// The docs' copy buttons' work: put text on the clipboard, or fetch a page's Markdown and put that
// there.

// Returns true once the text is on the clipboard, false when the clipboard refuses.
export const copyText = async (text, { clipboard = navigator.clipboard } = {}) => {
  try {
    await clipboard.writeText(text)
    return true
  } catch {
    // The clipboard refused.
    return false
  }
}

// Returns true once the Markdown is copied. An error response (a 404 or 500 page) is not the
// page, so it is never copied: this returns false, and so does a failed fetch or clipboard write.
export const copyPage = async (url, { fetch = globalThis.fetch, clipboard = navigator.clipboard } = {}) => {
  try {
    const response = await fetch(url)
    if (!response.ok) return false
    return await copyText(await response.text(), { clipboard })
  } catch {
    // Offline.
    return false
  }
}
