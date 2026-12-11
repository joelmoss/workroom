# Vendored Markdown-preview libraries

Bundled into this directory and loaded offline by `template.html` (see `MarkdownWebView.swift`).
**Do not edit these files by hand.** Refresh with `macapp/Scripts/vendor-markdown.sh`.
DOMPurify sanitizes untrusted Markdown before it hits the DOM, so keep it current.

`pele.global.js`, the diagram engine, is the exception: it is NOT in `template.html`. At 0.7 MB
it is most of the bundled script and almost no file has a diagram, so `render.js` injects it
on demand, the first time a document actually contains a \`\`\`mermaid fence.

| File | Package | Version | SHA-256 | Source |
|------|---------|---------|---------|--------|
| `dompurify.min.js` | dompurify | 3.5.1 | `a13be6d8a4a810f42894a3112b219d642e403146100afee22d923a0ae9476d64` | https://cdn.jsdelivr.net/npm/dompurify@3.5.1/dist/purify.min.js |
| `marked.min.js` | marked | 18.4.1 | `321b576ac674bf65e15027bc0e9cf1a5496ff5606502861bc350f21bb2c8f2cb` | https://cdn.jsdelivr.net/npm/marked@18.4.1/lib/marked.umd.min.js |
| `pele.global.js` | pele | 1.13.0 | `0b0a46c57a5a6971670c09f5ec4066705bd78505f90fd11adf6260325efa0910` | https://cdn.jsdelivr.net/npm/pele@1.13.0/dist/pele.global.js |
