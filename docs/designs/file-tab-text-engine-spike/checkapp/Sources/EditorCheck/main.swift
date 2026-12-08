// Q35 check app: CodeEditTextView with draw-time colour (left) beside a plain NSTextView (right),
// for checking input methods, dead keys, press-and-hold accents, dictation and VoiceOver by hand.
import AppKit
import CodeEditTextView

let sample = """
// Editor check: type below each comment.
import Foundation

// 1. Dead keys: ⌥E then E should give é; ⌥U then O should give ö.
let cafe = "cafe"

// 2. Press and hold: hold E, then press 2 in the accent menu.
let resume = "resume"

// 3. Japanese (Romaji): type nihongo, press Space to convert, Return to commit.
let japanese = ""

// 4. VoiceOver: read this line, then move by word and by character.
struct Point { var x: Double; var y: Double }

// Existing non-ASCII text: 日本語のコメント 🚀 émigré Ελληνικά ✅
func greet(_ name: String) -> String {
  return "Hello, \\(name)!"
}

"""

final class Controller: NSObject, NSApplicationDelegate, TextViewDelegate {
  var window: NSWindow!
  let table = ColourTable()
  var renderer: ColourRenderDelegate!
  var cetv: TextView!
  var reference: NSTextView!
  let status = NSTextField(labelWithString: "")

  func applicationDidFinishLaunching(_ notification: Notification) {
    buildMenu()
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1400, height: 820),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "Editor check"
    window.center()

    let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)

    // Left: CodeEditTextView, colour from the side table at draw time.
    cetv = TextView(string: "", font: font, wrapLines: true, delegate: self)
    cetv.setAccessibilityIdentifier("cetv")
    table.lineRange = { [unowned self] off in
      cetv.layoutManager.textLineForOffset(off)?.range ?? NSRange(location: off, length: 0)
    }
    table.text = { [unowned self] r in (cetv.textStorage.string as NSString).substring(with: r) }
    renderer = ColourRenderDelegate(table: table)
    cetv.layoutManager.renderDelegate = renderer
    cetv.setText(sample)
    let leftScroll = NSScrollView()
    leftScroll.hasVerticalScroller = true
    leftScroll.documentView = cetv
    cetv.updateFrameIfNeeded()

    // Right: the system text view, for comparison.
    let rightScroll = NSTextView.scrollableTextView()
    reference = (rightScroll.documentView as! NSTextView)
    reference.font = font
    reference.isRichText = false
    reference.allowsUndo = true
    reference.isAutomaticQuoteSubstitutionEnabled = false
    reference.isAutomaticSpellingCorrectionEnabled = false
    reference.string = sample
    reference.setAccessibilityIdentifier("reference")

    let leftLabel = NSTextField(labelWithString: "CodeEditTextView (draw-time colour)")
    let rightLabel = NSTextField(labelWithString: "NSTextView (reference)")
    for l in [leftLabel, rightLabel] { l.font = .boldSystemFont(ofSize: 13) }
    status.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    status.setAccessibilityIdentifier("status")

    let left = NSStackView(views: [leftLabel, leftScroll])
    let right = NSStackView(views: [rightLabel, rightScroll])
    for s in [left, right] {
      s.orientation = .vertical
      s.alignment = .leading
      s.spacing = 6
    }
    leftScroll.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
    rightScroll.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
    let columns = NSStackView(views: [left, right])
    columns.distribution = .fillEqually
    columns.spacing = 16
    let root = NSStackView(views: [columns, status])
    root.orientation = .vertical
    root.alignment = .leading
    root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    columns.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24).isActive = true
    window.contentView = root

    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(cetv)
    NSApp.activate()
    Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.updateStatus() }
    }
  }

  func updateStatus() {
    let sel = cetv.selectionManager.textSelections.first?.range ?? NSRange(location: NSNotFound, length: 0)
    let marked = cetv.hasMarkedText() ? NSStringFromRange(cetv.markedRange()) : "none"
    let ref = reference.hasMarkedText() ? NSStringFromRange(reference.markedRange()) : "none"
    status.stringValue =
      "CETV: length \(cetv.textStorage.length)  selection \(NSStringFromRange(sel))  marked \(marked)   |   "
      + "NSTextView: selection \(NSStringFromRange(reference.selectedRange()))  marked \(ref)"
  }

  func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
    table.clear()
  }

  func buildMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    main.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit Editor check", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    let editItem = NSMenuItem()
    main.addItem(editItem)
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    edit.addItem(.separator())
    // AppKit adds Start Dictation and Emoji & Symbols to a menu titled "Edit".
    editItem.submenu = edit
    NSApp.mainMenu = main
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = Controller()
app.delegate = controller
app.run()
