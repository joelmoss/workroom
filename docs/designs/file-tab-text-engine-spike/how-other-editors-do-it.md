# How other editors build their text engine

Researched 2026-12-08. Facts come from source code and first-party writing, each with a link. Where I could not find a primary source, the text says "unverified" or "not public". Source repositories were read at the commits named in the sources list. Recommendations are kept in the last section, apart from the facts.

## Summary

The fast editors in this survey (Zed, VS Code, Runestone, CodeEditTextView) mostly follow one pattern, and every one of them stores colour somewhere outside the text itself, with one exception. CodeEditSourceEditor builds a side table of colour ranges and then copies the result into the text storage anyway. The pattern has five parts.

1. The text lives in its own buffer (a tree of chunks, a piece table, or a red-black tree of lines), not in a general-purpose attributed string.
2. Only the lines on screen are laid out and drawn. Each line is laid out on its own, and laid-out lines are cached.
3. Syntax colour is a separate layer. Zed and VS Code keep colour outside the text, computed for the visible part and recomputed after an edit. VS Code stores per-line tokens and per-line parser state. Zed caches highlight runs in chunks of 50 rows and throws the cache away after each re-parse.
4. Very long lines are capped. VS Code stops rendering a line after 10,000 characters and stops tokenizing at 20,000. Zed cuts a line at 1,024 bytes when it lays out a line for drawing. Nova raised its limit above 10,000 characters only recently.
5. The editors that use Apple's text system (CotEditor, STTextView) avoid its cost by drawing colour as temporary or rendering attributes, which are not stored in the text. CotEditor does this on TextKit 1. STTextView does it on TextKit 2 and the author says TextKit 2 may not be the best tool for editing.

Two things are hard to get from the OS once you leave it: input method (IME) support and accessibility. Zed and Runestone both wrote these by hand, and Runestone's own notes say real VoiceOver and third-party input method checks are still manual.

---

## Zed (GPUI)

1. **Buffer.** A rope, which is a B+ tree (a SumTree) of chunks. Leaves hold at most `2 * CHUNK_BASE` characters, 64 in release builds. Each node stores a summary (byte length, UTF-16 length, line and column info), so a lookup by offset or row is O(log n). Nodes are reference counted so snapshots are cheap and can go to a background thread for parsing. [Zed Decoded: Rope & SumTree](https://zed.dev/blog/zed-decoded-rope-sumtree).
2. **Layout and rendering.** Zed does not use the OS text system for layout or drawing. It uses its own GPU UI framework, GPUI. On macOS GPUI asks CoreText to shape and rasterise glyphs ([`CTLine::new_with_attributed_string` in gpui_apple text_system.rs line 664](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/gpui_apple/src/text_system.rs#L664)), then caches glyph bitmaps in a GPU atlas and draws all glyphs in one instanced draw call. The post says the 120 Hz budget is 8.33 ms a frame. [Leveraging Rust and the GPU to render user interfaces at 120 FPS](https://zed.dev/blog/videogame). Shaped lines are cached between frames in `LineLayoutCache`, which keeps a previous-frame and a current-frame map and drops entries not used ([line_layout.rs, line 669 on](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/gpui/src/text_system/line_layout.rs#L669)). Only visible rows are turned into chunks and laid out ([editor/src/element.rs line 3283 on](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/editor/src/element.rs#L3283)). Soft wrap, folds and tabs are handled by a "display map" that sits between buffer and screen (the Rope post mentions it; the post defers the details).
3. **Syntax colour.** Side table, not in the buffer. Tree-sitter parses on a background thread from a buffer snapshot. After an edit the foreground thread waits for the parse for up to 1 ms, then carries on and shows the result when it arrives ([buffer.rs line 1844 on](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/language/src/buffer.rs#L1844)). Highlight runs are computed per chunk of up to 50 rows and cached in `highlights_by_chunks` ([buffer.rs lines 150 to 175](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/language/src/buffer.rs#L150-L175)). Invalidation is blunt: after a reparse `invalidate_tree_sitter_data` clears the whole cache ([buffer.rs line 1831](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/language/src/buffer.rs#L1831)). The cache is cheap to rebuild because it is only filled for chunks that are asked for, meaning visible ones.
4. **Long lines and big files.** `MAX_LINE_LEN = 1024` in the editor ([editor.rs line 306](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/editor/src/editor.rs#L306)); `from_chunks` stops adding text to a line once it would pass that length ([element.rs line 7680](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/editor/src/element.rs#L7680)). A chunk of more than `MAX_BYTES_TO_HIGHLIGHT_IN_A_CHUNK` (64 KiB, which is 4 times `MAX_BYTES_TO_QUERY` of 16 KiB) is not highlighted at all ([buffer.rs line 4161](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/language/src/buffer.rs#L4161)). I did not read how the cut-off line is presented to the user (unverified).
5. **IME and accessibility.** The macOS window view declares `NSTextInputClient` and registers `setMarkedText`, `insertText` and `firstRectForCharacterRange` ([gpui_macos window.rs lines 214 to 241](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/gpui_macos/src/window.rs#L214)). The editor tracks marked text ranges ([editor/src/input.rs](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/editor/src/input.rs#L2835)). GPUI has an AccessKit based accessibility layer ([_accessibility.rs](https://github.com/zed-industries/zed/blob/b918b8eb8585e6bde4576d3ccbc18537355f1e73/crates/gpui/src/_accessibility.rs)). I found no text-range accessibility code in `crates/editor/src` (grep for a11y/accesskit only hit IME comments), so whether VoiceOver can read and navigate the code text is unverified.

## VS Code and Monaco

1. **Buffer.** A piece table kept in a red-black tree, called the piece tree. Each node stores subtree length and line-break counts, so lookups by offset or line are O(log n). The old line array used about 600 MB for a 35 MB file with 13.7 million lines, roughly 20 times the file size; the piece tree is "close to the size of the document" right after load. [Text Buffer Reimplementation](https://code.visualstudio.com/blogs/2018/03/23/text-buffer-reimplementation).
2. **Layout and rendering.** Browser DOM. Only visible lines exist as DOM nodes (`VisibleLinesCollection` in [viewLines.ts](https://github.com/microsoft/vscode/blob/main/src/vs/editor/browser/viewParts/viewLines/viewLines.ts)). The browser, not VS Code, lays out and rasterises each line. Not directly comparable to a native view.
3. **Syntax colour.** Stored as per-line token arrays in the model, plus a per-line tokenizer state store. `TokenizerWithStateStore` keeps the end state of each line, and edits call `invalidateEndStateRange` so tokenization restarts at the first changed line and stops once a line's end state matches the old one ([textModelTokens.ts](https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/model/textModelTokens.ts), lines 27 to 60 and 259). Tokenizing runs in the background; a line shorter than 2,048 characters that is the first invalid line can be tokenized at once, which is how typing stays instant (`CHEAP_TOKENIZATION_LENGTH_LIMIT`, same file, lines 24 and 135). The default engine is TextMate grammars, not Tree-sitter; Tree-sitter exists in the tree for some languages ([treeSitterTokenizationImpl.ts](https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/model/tokens/treeSitter/treeSitterTokenizationImpl.ts)).
4. **Long lines and big files.**
   - `editor.maxTokenizationLineLength` defaults to 20,000: lines above it are not tokenized ([editorConfigurationSchema.ts](https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/config/editorConfigurationSchema.ts), lines 95 to 98).
   - `stopRenderingLineAfter` defaults to 10,000: "Performance guard: Stop rendering a line after x characters" ([editorOptions.ts](https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/config/editorOptions.ts), near line 6956).
   - Large-file optimisations: a model over 20 MB or over 300,000 lines is never tokenized, decided once when the model is created (`LARGE_FILE_SIZE_THRESHOLD`, `LARGE_FILE_LINE_COUNT_THRESHOLD`, [textModel.ts lines 188 to 191 and 335 to 346](https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/model/textModel.ts)). Over 256 million characters it is treated as too large for heap operations. A `showLongLineWarning` hover tells the user when tokenization was skipped or rendering paused.
5. **IME and accessibility.** Not read in this survey (unverified). VS Code uses a hidden textarea for input and has its own screen reader mode; I did not open the source for either.

## Sublime Text (closed source)

1. **Buffer.** Not public. I found no first-party statement.
2. **Layout and rendering.** A fully custom UI framework with its own renderer. Sublime Text 4 added GPU rendering through OpenGL 4.1, after ruling out Metal and Direct2D because the team wanted one implementation on every platform. Batching glyphs gave large gains in their tests (frame time 52 ms unbatched to 3 ms batched on one test machine). [Sublime blog, April 2021](https://www.sublimetext.com/blog/articles/2021/04), [GPU rendering docs](https://www.sublimetext.com/docs/gpu_rendering.html). Text layout details are not public.
3. **Syntax colour.** First-party docs say regexes run against one line at a time and branch rewinds are capped at 128 lines ([syntax docs](https://www.sublimetext.com/docs/syntax.html)). A forum post says the parser caches its state at the start of each line and restarts from the first changed line ([forum, comment 12 by ThomSmith, staff status not shown](https://forum.sublimetext.com/t/sublime-syntax-add-support-for-peeking-doing-lookahead-to-the-next-line/33064)). I treat that as unofficial.
4. **Long lines.** Not found in first-party sources. (The syntect project, a Rust re-implementation, says Sublime skips highlighting very long lines; that is second hand and unverified.)
5. **IME and accessibility.** Not public.

## Xcode (closed source)

I found no first-party description of the source editor's buffer, layout or colour design. Everything here is unknown. Apple forum threads about TextKit 2 slowness exist ([example](https://developer.apple.com/forums/thread/729491)) but say nothing about what Xcode itself uses.

## Nova (Panic, closed source)

1. **Buffer, layout.** Not public. A third-party review says Panic wrote its own text editing engine ([review](https://coyotetracks.org/blog/panic-nova/)); that is a review, not a Panic statement.
2. **Colour.** Nova 10 moved to Tree-sitter for grammars ([release notes 10.1](https://nova.app/releases/10.1/)).
3. **Long lines.** The same release notes say "Syntax highlighting of lines containing more than 10,000 characters is now supported with Tree-sitter based grammars". That implies the earlier engine stopped highlighting around that length, though the note does not say so directly. I could not tell from the fetched page whether this line sits under 10.0 or 10.1.
4. **IME and accessibility.** Not public.

## BBEdit (closed source)

1. Not public. Bare Bones says only that "the low-level text rendering in BBEdit's editing engine has been reworked to improve performance and OS compatibility" in 14.6 ([release notes](https://barebones.com/support/bbedit/notes-14.6.html)). It does not name the text system it uses.
2. Large files: 12.1 raised the limit for opening and bulk operations beyond 1.5 GB ([12.1 notes](https://barebones.com/support/bbedit/notes-12.1.html), as summarised by search; I did not read the page in full). Forum posts report slow response with a single huge line and suggest soft wrap ([BBEdit group thread](https://groups.google.com/g/bbedit/c/hi4fXwOOmqY)). Those are user reports, not product statements.

## CotEditor

1. **Buffer.** `NSTextStorage`. The editor is an `NSTextView` subclass, `EditorTextView` ([EditorTextView.swift](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Document%20Window/Text%20View/EditorTextView.swift#L51)).
2. **Layout.** TextKit 1. It builds its own `NSLayoutManager` subclass ([LayoutManager.swift line 32](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Document%20Window/Text%20View/LayoutManager.swift#L32)) and turns on `allowsNonContiguousLayout` ([line 96](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Document%20Window/Text%20View/LayoutManager.swift#L96)). The one `NSTextLayoutManager` code path I found is the background-highlight helper that handles either engine, plus a SwiftUI token field ([NSTextView+RenderingAttributes.swift](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Document%20Window/Text%20View/NSTextView%2BRenderingAttributes.swift)). I did not find a changelog line that states why it stays on TextKit 1.
3. **Colour.** Tree-sitter for incremental parsing, but colours go in as TextKit 1 **temporary attributes** (`addTemporaryAttribute(.foregroundColor ...)`), grouped in `groupTemporaryAttributesUpdate`, so the text storage stays plain ([NSLayoutManager+SyntaxHighlight.swift](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Models/Syntax/NSLayoutManager%2BSyntaxHighlight.swift)). After an edit it records an invalid range, waits 50 ms (debounce), re-parses and re-applies only that range, plus a buffer ([SyntaxController.swift lines 158 to 320](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CotEditor/Sources/Models/Syntax/SyntaxController.swift#L158)). It highlights the invalid range, not only the visible range. Our spike found temporary attributes slow TextKit 1 when they pile up; CotEditor's changelog shows repeated work on "syntax highlighting in large documents" ([CHANGELOG](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CHANGELOG.md), lines 59, 105, 124).
4. **Long lines.** The changelog notes a past hang when opening a large document without line breaks ([CHANGELOG line 2441](https://github.com/coteditor/CotEditor/blob/457f069b03856b1a0cc5c9ee73c0517d85c290d7/CHANGELOG.md)). I found no cap in the highlighter.
5. **IME and accessibility.** Both come free from `NSTextView`.

## CodeEdit: CodeEditTextView and CodeEditSourceEditor

1. **Buffer.** An `NSTextStorage` holds the text, with a separate red-black tree of lines, `TextLineStorage`, for fast line lookup ([TextLineStorage.swift](https://github.com/CodeEditApp/CodeEditTextView/blob/d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec/Sources/CodeEditTextView/TextLineStorage/TextLineStorage.swift#L26)).
2. **Layout.** Own layout manager on CoreText (`CTTypesetter`, `CTLine`, see `TextLine/Typesetter/`), drawn by its own line fragment views, viewport only. No cap on line length that I found (grep for max-line limits found none).
3. **Colour.** CodeEditSourceEditor keeps a side table of styled ranges, `StyledRangeContainer`, fed by Tree-sitter, and a `VisibleRangeProvider` so only visible ranges are queried. Then `Highlighter` writes the result into the text storage with `setAttributes` inside `beginEditing/endEditing` ([Highlighter.swift lines 258 to 271](https://github.com/CodeEditApp/CodeEditSourceEditor/blob/1fa4d3c3ffba007482111466cb9721416f97ae00/Sources/CodeEditSourceEditor/Highlighting/Highlighter.swift#L258)). This final write is what our spike found slow. The side table is there; the draw path just doesn't read from it.
4. **Long lines.** Our spike found 2 s per key on a 4 MB line without wrap.
5. **IME and accessibility.** `TextView` conforms to `NSTextInputClient` ([TextView+NSTextInput.swift](https://github.com/CodeEditApp/CodeEditTextView/blob/d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec/Sources/CodeEditTextView/TextView/TextView%2BNSTextInput.swift)) with a separate marked text manager, and a 168-line accessibility file that covers value, selected range(s), line for index, range for line, visible range and frame for range ([TextView+Accessibility.swift](https://github.com/CodeEditApp/CodeEditTextView/blob/d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec/Sources/CodeEditTextView/TextView/TextView%2BAccessibility.swift)). Whether it works in practice with VoiceOver or CJK input is unverified; I did not run it. Last commit July 2025.

## Runestone (simonbs) and its macOS work

1. **Buffer.** The document is a string viewed through `StringView`; lines are tracked by a red-black tree following AvalonEdit's design, which the README credits for performance ([README, Performance](https://github.com/simonbs/Runestone/blob/7a6d485f2a27711f8954b9060b0ca8054c18f8e9/README.md)).
2. **Layout.** Not TextKit. Each logical line has a `LineController` that builds an attributed string, typesets it with CoreText and draws line fragments in views, only for the lines in view ([LineController.swift](https://github.com/simonbs/Runestone/blob/7a6d485f2a27711f8954b9060b0ca8054c18f8e9/Sources/Runestone/TextView/LineController/LineController.swift)). The editor is UIKit (iOS). The repo now also holds `RunestoneAppKit`, a **macOS 26** AppKit and CoreText document view, which is read-only plus an opt-in editable attachment that the host app enables ([NativeMacIntegration.md](https://github.com/simonbs/Runestone/blob/7a6d485f2a27711f8954b9060b0ca8054c18f8e9/Documentation/NativeMacIntegration.md)).
3. **Colour.** Per line, applied to that line's attributed string just before it is typeset. A line's string is rebuilt and its highlighting marked invalid when the line changes (`isSyntaxHighlightingInvalid`, `updateStringIfNecessary` in LineController.swift lines 280 to 297). Highlighting can run asynchronously and be staged so old colours stay visible until new ones are ready. The text storage never holds the colour, since there is no global attributed string.
4. **Long lines and big files.** The macOS notes are candid. A 10,000-line, 10 MB test file was prepared; the test "does not test ... view layout or performance". They state that initial copying, line indexing, rebuilds, or one very long wrapped line are not claimed to be bounded by document length. A benchmark run found an **80.5 second** traversal of one long wrapped line, caused by repeated paragraph-wide CoreText/ICU word-break work. A special-case fix for printable ASCII brought a 1,096,249-unit fixture down to a 122.674 ms median; Unicode and bidi text keep the slow path ([NativeMacIntegration.md, "Scale evidence"](https://github.com/simonbs/Runestone/blob/7a6d485f2a27711f8954b9060b0ca8054c18f8e9/Documentation/NativeMacIntegration.md)). This is the best primary evidence in the survey of what a custom CoreText view costs on a long line.
5. **IME and accessibility.** It implements `NSTextInputClient` and `NSAccessibility` itself (`RunestoneAppKit/DocumentInputClient.swift`, `AccessibilityTextGeometry.swift`). Its own notes say automated checks used "direct protocol calls" and synthetic events, and that physical keyboard, third-party input methods, VoiceOver, the Emoji panel and real pasteboard behaviour "remain manual obligations". Accessibility reports an editable text role, but "role-change notifications and real VoiceOver behavior remain unverified". Undo, find, spelling, Writing Tools and text services were each hand-built (see the same file). That is a long list.

## STTextView (krzyzanowskim)

1. **Buffer.** `NSTextStorage` through `NSTextContentStorage`, with a subclass that works around bugs in `replaceContents` (see the comments citing FB9925647) ([STTextContentStorage.swift](https://github.com/krzyzanowskim/STTextView/blob/c7d519318b06ebb7a99a641e4aa8831105d3b7d4/Sources/STTextViewCommon/STTextContentStorage.swift)).
2. **Layout.** TextKit 2 (`NSTextLayoutManager`, viewport layout). Apple's design: layout is non-contiguous and always viewport based, and "layout information for elements outside the viewport might not be accurate unless you explicitly ask", which "can be expensive, especially for large documents" ([WWDC21 10061](https://developer.apple.com/videos/play/wwdc2021/10061/)). The author's own account: sizes outside the viewport are estimates, `usageBoundsForTextContainer` is "unstable", scroll bars jump, jumping to the end needs fragile workarounds, regressions are common, and his conclusion is that "TextKit 2 might not be the best tool for text layout, especially when it comes to text editing UI" ([TextKit 2 - the promised land](https://blog.krzyzanowskim.com/2025/08/14/textkit-2-the-promised-land/)).
3. **Colour.** Rendering attributes, `textLayoutManager.addRenderingAttribute` ([STTextView.swift line 1079 on](https://github.com/krzyzanowskim/STTextView/blob/c7d519318b06ebb7a99a641e4aa8831105d3b7d4/Sources/STTextViewAppKit/STTextView.swift#L1079)). The highlighter is a plugin. Our spike found rendering attributes the cheapest colour path in TextKit 2, but TextKit 2 edit cost was the problem.
4. **Long lines.** His page lists bug FB9886911, "NSTextView can't properly layout and display long lines" (from the search snippet of the STTextView page; I did not fetch the bug list itself).
5. **IME and accessibility.** `NSTextInputClient` is implemented ([STTextView+NSTextInputClient.swift](https://github.com/krzyzanowskim/STTextView/blob/c7d519318b06ebb7a99a641e4aa8831105d3b7d4/Sources/STTextViewAppKit/STTextView%2BNSTextInputClient.swift)) with marked text drawn with `markedTextAttributes`. A 235-line accessibility file covers number of characters, selected text and ranges, insertion point line, visible character range, line for index, range for line, frame for range, and range for point ([STTextView+Accessibility.swift](https://github.com/krzyzanowskim/STTextView/blob/c7d519318b06ebb7a99a641e4aa8831105d3b7d4/Sources/STTextViewAppKit/STTextView%2BAccessibility.swift)). Real VoiceOver behaviour is unverified.

## Others (only what they add)

- **Neon (ChimeHQ), the highlighting library behind several of the above.** Its README says visible-range highlighting is "surprisingly challenging to do correctly with TextKit 1, and extremely hard with TextKit 2", that flicker-free on-keypress highlighting is hard in NSTextStorage-backed views, and that the author has not found a TextKit 2 solution ([README](https://github.com/ChimeHQ/Neon)).
- **Lapce, Helix, Ghostty:** not read. They add nothing I could verify in the time box.

## Apple's own guidance

- **TextKit 2 is built for viewport layout.** WWDC21 10061 says layout is always non-contiguous and can handle "documents that are hundreds of megabytes ... at interactive rates", and tells you to avoid asking for layout outside the viewport ([session](https://developer.apple.com/videos/play/wwdc2021/10061/)). The transcript, as I could read it, says nothing about edit cost, rendering attributes versus stored attributes, or long lines. Our spike's finding that edits slow down as more of the document has been laid out is not addressed there.
- **Touching `layoutManager` drops an NSTextView to TextKit 1 for good.** WWDC22 10090: "the number one reason for a text view to enter compatibility mode is accessing the text view's layoutManager property", and the switch is one-way ([session](https://developer.apple.com/videos/play/wwdc2022/10090/)). Apple also says future work will focus on TextKit 2.
- **Custom views.** `NSTextInputClient` is the protocol for a custom text view. It has 12 required methods (marked text, selected range, attributed substring, character index for a point, first rect for a range, `doCommand(by:)`) and a few optional ones ([doc](https://developer.apple.com/documentation/appkit/nstextinputclient)). For accessibility, `NSAccessibilityNavigableStaticText` is the protocol for longer text, and `NSAccessibilityStaticText` is for short labels ([doc](https://developer.apple.com/documentation/appkit/nsaccessibilitystatictext)). I did not find an Apple sample for a full custom code editor.
- **Rendering attributes.** `NSTextLayoutManager.addRenderingAttribute` passes attributes "to the layout and rendering engine" without changing the document ([doc](https://developer.apple.com/documentation/appkit/nstextlayoutmanager/addrenderingattribute(_:value:for:))). WWDC21 shows the sample app changing the look of comments "without having to alter the font or color of the underlying text storage". Apple's page does not say whether rendering attributes avoid re-layout.
- The TextKit 1 delegate method `layoutManager(_:shouldUseTemporaryAttributes:forDrawingToScreen:atCharacterIndex:effectiveRange:)` named in the spike is real Apple API, but I could not fetch its page, so what it guarantees is unverified here.

---

## Comparison

| Editor | Buffer | Layout and draw | Colour lives in | Long line handling | IME and accessibility |
|---|---|---|---|---|---|
| Zed | Rope (B+ tree, SumTree) | Own GPU renderer; CoreText for shaping; visible rows only; per-line layout cache | Side table: highlight runs per 50-row chunk, cache cleared on reparse | 1,024 byte cut when laying out a line; no highlight for chunks over 64 KiB | `NSTextInputClient` by hand; editor VoiceOver text support unverified |
| VS Code | Piece tree | Browser DOM, visible lines only | Per-line token arrays plus per-line parser state | No tokenize over 20,000 chars; stop render at 10,000; no tokenizing over 20 MB or 300k lines | Not read |
| Sublime | Not public | Own renderer, OpenGL | Not public (one-line-at-a-time regexes; unofficial per-line state cache) | Not public | Not public |
| Xcode | Not public | Not public | Not public | Not public | Not public |
| Nova | Not public | Own engine (per a review) | Tree-sitter | Raised past 10,000 chars with Tree-sitter | Not public |
| BBEdit | Not public | Not public | Not public | Not public (users report single huge lines are slow) | Not public |
| CotEditor | `NSTextStorage` | TextKit 1, non-contiguous | Temporary attributes, set on the invalid range after a 50 ms debounce | Past hang on no-newline file; no cap found | Free from `NSTextView` |
| CodeEditTextView / SourceEditor | `NSTextStorage` + red-black line tree | Own CoreText layout, viewport only | Side table, then copied into text storage attributes | None found; 4 MB line is slow | `NSTextInputClient` and 168-line accessibility file; practice unverified |
| Runestone | String + red-black line tree (AvalonEdit design) | Own CoreText, per-line controllers, visible lines only | Applied to each line's attributed string just before typesetting, async option | No cap; 80.5 s long-wrapped-line case found and patched for ASCII | Hand-built; real VoiceOver and third-party IME still manual |
| STTextView | `NSTextStorage` via `NSTextContentStorage` | TextKit 2 viewport | Rendering attributes | Apple bug FB9886911 listed; no cap | `NSTextInputClient` and 235-line accessibility file; VoiceOver unverified |

---

## What this means for Workroom

This section is my reading of the facts above, not a finding.

**Which option the evidence supports.**

- **Own viewport view on CoreText (option 3)** matches what Zed, VS Code and Runestone do: own buffer, visible lines only, colour kept outside the text, long-line caps. It is the only option where the long-line problem can be fixed by design, because we decide how a line is cut. It is also the most work. Runestone's macOS notes are a warning, not a recipe: its CoreText view is explicitly not at "agreed memory/latency tolerances", needed a special fast path to avoid an 80 s long-line case, and is still waiting for real VoiceOver and IME checks.
- **CodeEditTextView fork with colour from a side table (option 2)** is a smaller version of option 3. CETV already has the line tree, CoreText typesetter, viewport layout, `NSTextInputClient` and accessibility code. Its authors already built the side table (`StyledRangeContainer`) and then copy it into the text storage, which our spike found slow. Reading colour at draw time is the change every fast editor in this survey makes. The cost is owning a fork of a project quiet since July 2025.
- **TextKit 1 with draw-time colour (option 1)** is what CotEditor ships, minus the draw-time part: it uses temporary attributes on a TextKit 1 view with non-contiguous layout. That shows TextKit 1 is a workable shipping base, and it is the only option that gets IME and accessibility free from the system. The evidence does not show the delegate hook avoids the cost our spike saw, because I found no editor that uses it and Apple's page was not fetchable. It also leaves the TK1 no-wrap scroll and jump failures from pass 3.
- **TextKit 2** is not supported by anything here. Its own most active third-party author advises against it for editing, and our spike found the edit cost.

On this evidence the ranking by "matches how fast editors work" is option 3, then option 2, then option 1, while the ranking by "least work and least IME/accessibility risk" is the reverse. The spike's measurements should decide between them, since none of the sources here measured draw-time colour in TextKit 1 or a CETV fork.

**What we would build ourselves if we go custom (options 2 or 3).** Everything below is free in `NSTextView` and must be written or inherited:

- `NSTextInputClient`: marked text drawn with an underline, replacement ranges, first rect for the candidate window, `doCommand(by:)`, dead keys, CJK composition, and cancelling composition on focus loss. Both Runestone and CETV implement it by hand and neither claims a real third-party input method pass.
- Accessibility: the editable text role, value, selected ranges, number of characters, visible range, line for index, range for line, frame for range, and notifications on change. Runestone says its role-change notifications and VoiceOver behaviour are unverified, so a person must test at a real window.
- Also by hand: undo grouping, find (`NSTextFinder` client), spelling, text services and dictation, drag and drop, and the context menu. Runestone's list shows each one is real work.
- A person must test IME and VoiceOver, as the spike already says. No source in this survey claims otherwise.

**How others limit long lines.** Every editor with a stated policy caps by line length, not file size alone:

- VS Code: stop rendering at 10,000 characters, stop tokenizing at 20,000, and skip tokenizing whole files over 20 MB or 300,000 lines.
- Zed: stop adding text to a laid-out line at 1,024 bytes, skip highlight for chunks over 64 KiB.
- Nova: 10,000 characters was a limit, now lifted for Tree-sitter grammars.
- Runestone: no cap, and it measured an 80 s case.

A cap of the VS Code kind (render a long line only up to N characters with a visible "line truncated" marker, and skip colour past a smaller N) is what a 4 MB single-line file needs. It is a product decision, as the spike noted. What the user sees for a cut line in Zed or VS Code I did not verify.

---

## Sources

Source code was cloned shallowly on 2026-12-08 and read at these commits.

- Zed: https://github.com/zed-industries/zed at b918b8eb8585e6bde4576d3ccbc18537355f1e73
- Runestone: https://github.com/simonbs/Runestone at 7a6d485f2a27711f8954b9060b0ca8054c18f8e9
- STTextView: https://github.com/krzyzanowskim/STTextView at c7d519318b06ebb7a99a641e4aa8831105d3b7d4
- CotEditor: https://github.com/coteditor/CotEditor at 457f069b03856b1a0cc5c9ee73c0517d85c290d7
- CodeEditTextView: https://github.com/CodeEditApp/CodeEditTextView at d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec
- CodeEditSourceEditor: https://github.com/CodeEditApp/CodeEditSourceEditor at 1fa4d3c3ffba007482111466cb9721416f97ae00
- VS Code: https://github.com/microsoft/vscode, main branch files fetched 2026-12-08 (no commit pinned)
- Neon: https://github.com/ChimeHQ/Neon
- https://zed.dev/blog/zed-decoded-rope-sumtree
- https://zed.dev/blog/videogame
- https://code.visualstudio.com/blogs/2018/03/23/text-buffer-reimplementation
- https://www.sublimetext.com/blog/articles/2021/04
- https://www.sublimetext.com/docs/gpu_rendering.html
- https://www.sublimetext.com/docs/syntax.html
- https://forum.sublimetext.com/t/sublime-syntax-add-support-for-peeking-doing-lookahead-to-the-next-line/33064
- https://nova.app/releases/10.1/
- https://coyotetracks.org/blog/panic-nova/
- https://barebones.com/support/bbedit/notes-14.6.html
- https://barebones.com/support/bbedit/notes-12.1.html
- https://groups.google.com/g/bbedit/c/hi4fXwOOmqY
- https://blog.krzyzanowskim.com/2025/08/14/textkit-2-the-promised-land/
- https://developer.apple.com/videos/play/wwdc2021/10061/
- https://developer.apple.com/videos/play/wwdc2022/10090/
- https://developer.apple.com/documentation/appkit/nstextinputclient
- https://developer.apple.com/documentation/appkit/nsaccessibilitystatictext
- https://developer.apple.com/documentation/appkit/nstextlayoutmanager/addrenderingattribute(_:value:for:)
- https://developer.apple.com/forums/thread/729491

Method note: web pages were read through a summarising fetch tool, so quotes from web pages are only as exact as that tool; where I quote code I read the file directly.
