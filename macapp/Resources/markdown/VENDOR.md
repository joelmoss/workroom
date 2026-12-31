# Vendored Markdown-preview libraries

Bundled into this directory and loaded offline by `template.html` (see `MarkdownWebView.swift`).
**Do not edit these files by hand.** Refresh with `macapp/Scripts/vendor-markdown.sh`.
DOMPurify sanitizes untrusted Markdown before it hits the DOM, so keep it current.

`pele.global.js`, the diagram engine, is the exception: it is NOT in `template.html`. At 0.7 MB
it is most of the bundled script and almost no file has a diagram, so `render.js` injects it
on demand, the first time a document actually contains a \`\`\`mermaid fence.

| File | Package | Version | SHA-256 | Source |
|------|---------|---------|---------|--------|
| `dompurify.min.js` | dompurify | 3.5.2 | `4393b00a2550753ce7ea2b54034f88d9a0759242af9d28c4315823ee52aaf4f9` | https://cdn.jsdelivr.net/npm/dompurify@3.5.2/dist/purify.min.js |
| `marked.min.js` | marked | 18.4.4 | `1081222e529d10e471d184a6b50fda81097e158aeb5fbcfc47b52f0c20b518ad` | https://cdn.jsdelivr.net/npm/marked@18.4.4/lib/marked.umd.min.js |
| `pele.global.js` | pele | 1.13.0 | `0b0a46c57a5a6971670c09f5ec4066705bd78505f90fd11adf6260325efa0910` | https://cdn.jsdelivr.net/npm/pele@1.13.0/dist/pele.global.js |
