import AppKit
import Testing

@testable import TextEngine

/// One buffer shown by several views (#896): each view keeps its own storage, so its own zoom,
/// and the app applies an edit made in one to the others with `applyMirroredEdit`. The undo
/// history is one per buffer, shared by its views; each view keeps its own caret and selection.
@Suite("Shared buffer")
@MainActor
struct SharedBufferTests {
  /// What the app does: an edit made in one view, by typing or by an undo replayed in it, is
  /// applied to every other view of the buffer.
  final class Mirror: TextViewDelegate {
    private struct Weak { weak var view: TextView? }
    private var views: [Weak] = []
    var replaced = 0

    func add(_ view: TextView) {
      views.append(Weak(view: view))
      view.delegate = self
    }

    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      replaced += 1
      for view in views.compactMap(\.view) where view !== textView {
        view.applyMirroredEdit(in: range, with: string)
      }
    }
  }

  private func selected(_ textView: TextView) -> [NSRange] {
    textView.selectionManager.textSelections.map(\.range)
  }

  private func type(_ text: String, in textView: TextView, at offset: Int) {
    textView.selectionManager.setSelectedRange(NSRange(location: offset, length: 0))
    textView.insertText(text)
  }

  // MARK: - Mirrored edits

  /// "0123456789", with 3..<6 replaced by "x" in the other view: a length change of -2. Each case
  /// is (location, length) before, then after.
  static let selectionCases: [((Int, Int), (Int, Int))] = [
    // A caret before the edit, or at the start of the text it replaces, stays; one after it
    // moves by the length change, as does one at its end.
    ((1, 0), (1, 0)), ((3, 0), (3, 0)), ((8, 0), (6, 0)), ((6, 0), (4, 0)),
    // A selection wholly before or after the edit keeps its length.
    ((0, 2), (0, 2)), ((0, 3), (0, 3)), ((7, 2), (5, 2)), ((6, 2), (4, 2)),
    // A selection or caret the edit overlaps becomes a caret after the new text, as in the
    // editing view.
    ((2, 3), (4, 0)), ((4, 0), (4, 0)), ((5, 4), (4, 0)),
  ]

  @Test("A mirrored edit moves this view's selections around it", arguments: selectionCases)
  func mirroredSelections(selection: ((Int, Int), (Int, Int))) {
    let (before, after) = selection
    let viewA = TextView(string: "0123456789")
    let viewB = TextView(string: "0123456789")
    let mirror = Mirror()
    mirror.add(viewA)
    mirror.add(viewB)
    viewB.selectionManager.setSelectedRange(NSRange(location: before.0, length: before.1))

    viewA.replaceCharacters(in: NSRange(location: 3, length: 3), with: "x")

    #expect(viewA.string == "012x6789")
    #expect(viewB.string == viewA.string)
    #expect(selected(viewB) == [NSRange(location: after.0, length: after.1)])
  }

  @Test("A mirrored edit keeps a view's several selections, each moved for the edit")
  func mirroredSeveralSelections() {
    let viewB = TextView(string: "0123456789")
    viewB.selectionManager.setSelectedRanges([
      NSRange(location: 0, length: 2), NSRange(location: 7, length: 2),
    ])
    viewB.applyMirroredEdit(in: NSRange(location: 4, length: 0), with: "abc")
    #expect(viewB.string == "0123abc456789")
    #expect(
      selected(viewB) == [NSRange(location: 0, length: 2), NSRange(location: 10, length: 2)])
  }

  /// A mirrored edit is the app's own: it doesn't go back to the app, nor into the undo history,
  /// and it applies to a read-only view too. Observers still hear the text changed.
  @Test("A mirrored edit registers no undo, calls no delegate and posts the text change")
  func mirroredEditIsQuiet() {
    let viewB = TextView(string: "hello")
    let mirror = Mirror()
    mirror.add(viewB)
    let manager = CEUndoManager()
    viewB.shareUndoManager(manager)
    viewB.isEditable = false
    var changes = 0
    let observer = NotificationCenter.default.addObserver(
      forName: TextView.textDidChangeNotification, object: viewB, queue: nil
    ) { _ in changes += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }

    viewB.applyMirroredEdit(in: NSRange(location: 5, length: 0), with: " world")

    #expect(viewB.string == "hello world")
    #expect(mirror.replaced == 0, "no delegate call")
    #expect(manager.undoCount == 0, "nothing to undo")
    #expect(changes == 1)
  }

  /// A mirrored edit above what a view shows leaves the same text at its top: lines added above
  /// it push it down by as much as they are tall.
  @Test("A mirrored edit above the view keeps the text at its top in place")
  func mirroredEditKeepsScroll() {
    let text = (0..<400).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text)
    let view = harness.textView
    let top = (text as NSString).range(of: "line 200").location
    harness.scroll(to: NSPoint(x: 0, y: view.layoutManager.rectForOffset(top)!.minY))
    let before = view.layoutManager.textOffsetAtPoint(view.visibleRect.origin)!

    let inserted = "new\nnew\nnew\n"
    view.applyMirroredEdit(in: NSRange(location: 0, length: 0), with: inserted)
    harness.frame()

    let after = view.layoutManager.textOffsetAtPoint(view.visibleRect.origin)!
    #expect(after == before + (inserted as NSString).length)
  }

  // MARK: - Shared undo

  /// Two views of one buffer, one history. The test holds the mirror: views hold their delegate
  /// weakly.
  private func sharedPair(_ text: String) -> (TextView, TextView, Mirror, CEUndoManager) {
    let viewA = TextView(string: text)
    let viewB = TextView(string: text)
    let mirror = Mirror()
    mirror.add(viewA)
    mirror.add(viewB)
    let manager = CEUndoManager()
    viewA.shareUndoManager(manager)
    viewB.shareUndoManager(manager)
    return (viewA, viewB, mirror, manager)
  }

  @Test("Undo in any view undoes the buffer's last edit, whichever view made it, in every view")
  func sharedUndo() {
    let (viewA, viewB, mirror, manager) = sharedPair("hello")
    defer { withExtendedLifetime(mirror) {} }
    #expect(viewA.undoManager === manager && viewB.undoManager === manager)

    type("x", in: viewA, at: 0)
    type("y", in: viewB, at: 6)
    #expect(viewA.string == "xhelloy" && viewB.string == "xhelloy")

    viewB.undo(nil)
    #expect(viewA.string == "xhello" && viewB.string == "xhello", "B's edit")
    #expect(selected(viewB) == [NSRange(location: 6, length: 0)], "the caret where it was undone")
    viewB.undo(nil)
    #expect(viewA.string == "hello" && viewB.string == "hello", "then A's")
    #expect(!manager.canUndo)

    viewB.redo(nil)
    #expect(viewA.string == "xhello" && viewB.string == "xhello")
    viewA.redo(nil)
    #expect(viewA.string == "xhelloy" && viewB.string == "xhelloy")
    #expect(!manager.canRedo)
  }

  /// Typing in one view straight after typing in another, at the very next offset, would group
  /// with it in one view; from two views they are two edits.
  @Test("Edits from two views don't group into one undo")
  func editsFromTwoViewsDontGroup() {
    let (viewA, viewB, mirror, _) = sharedPair("hello")
    defer { withExtendedLifetime(mirror) {} }
    type("a", in: viewA, at: 5)
    type("b", in: viewB, at: 6)
    #expect(viewB.string == "helloab")

    viewA.undo(nil)
    #expect(viewA.string == "helloa" && viewB.string == "helloa")
  }

  @Test("A word typed in one view is undone whole from another")
  func wordUndoneFromAnotherView() {
    let (viewA, viewB, mirror, _) = sharedPair("hello")
    defer { withExtendedLifetime(mirror) {} }
    type("a", in: viewA, at: 5)
    viewA.insertText("b")
    viewA.insertText("c")
    #expect(viewB.string == "helloabc")

    viewB.undo(nil)
    #expect(viewA.string == "hello" && viewB.string == "hello")
    #expect(selected(viewB) == [NSRange(location: 5, length: 0)])
  }

  @Test("Undo still works in a view with no shared manager")
  func ownUndo() {
    let view = TextView(string: "hello")
    type("x", in: view, at: 5)
    #expect(view.string == "hellox")
    view.undo(nil)
    #expect(view.string == "hello")
    view.redo(nil)
    #expect(view.string == "hellox")
  }

  /// A tab closed, and a new one opened on the same buffer: the history outlives the view, and the
  /// new view undoes edits it never saw made.
  @Test("The history survives a view going and a new one joining")
  func historySurvivesViews() {
    let manager = CEUndoManager()
    let mirror = Mirror()
    let viewB = TextView(string: "hello")
    mirror.add(viewB)
    viewB.shareUndoManager(manager)
    weak var gone: TextView?
    autoreleasepool {
      let viewA = TextView(string: "hello")
      mirror.add(viewA)
      viewA.shareUndoManager(manager)
      type("x", in: viewA, at: 0)
      gone = viewA
    }
    #expect(gone == nil, "the first view is gone")
    #expect(viewB.string == "xhello")

    // A new view joins: the buffer's text, then its history.
    let viewC = TextView(string: "")
    viewC.setText(viewB.string)
    mirror.add(viewC)
    viewC.shareUndoManager(manager)
    #expect(manager.canUndo, "setting the text before sharing leaves the history")

    viewC.undo(nil)
    #expect(viewC.string == "hello" && viewB.string == "hello")
    viewB.redo(nil)
    #expect(viewC.string == "xhello" && viewB.string == "xhello")
  }

  /// Text set again in a view that shares a buffer's history, as when the file is read again, can
  /// keep the history: the app says whether it is the same buffer's text.
  @Test("Setting text can keep a shared history")
  func setTextKeepingUndo() {
    let (viewA, viewB, mirror, manager) = sharedPair("hello")
    defer { withExtendedLifetime(mirror) {} }
    type("x", in: viewA, at: 0)
    viewB.setText(viewA.string, clearingUndo: false)
    #expect(manager.canUndo)
    viewB.setText(viewA.string)
    #expect(!manager.canUndo, "by default, new text clears it, as before")
  }

  @Test("An edit from outside the views, registered in one, is one undo step in every view")
  func registeredMirroredEdit() {
    let (viewA, viewB, mirror, manager) = sharedPair("one two three")
    defer { withExtendedLifetime(mirror) {} }
    viewB.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))

    // As the app formats on save: every view takes the edits, one records them.
    manager.beginUndoGrouping()
    viewA.applyMirroredEdit(in: NSRange(location: 4, length: 3), with: "TWO", registersUndo: true)
    viewB.applyMirroredEdit(in: NSRange(location: 4, length: 3), with: "TWO")
    viewA.applyMirroredEdit(in: NSRange(location: 8, length: 5), with: "3", registersUndo: true)
    viewB.applyMirroredEdit(in: NSRange(location: 8, length: 5), with: "3")
    manager.endUndoGrouping()
    #expect(viewA.string == "one TWO 3" && viewB.string == "one TWO 3")
    #expect(selected(viewB) == [NSRange(location: 1, length: 0)], "the caret stays put")
    #expect(manager.undoCount == 1)

    viewB.perform(NSSelectorFromString("undo:"), with: nil)
    #expect(viewA.string == "one two three" && viewB.string == "one two three")
  }

  @Test("An edit made while no view shows the buffer is undone by a view that shows it later")
  func detachedEdit() {
    let manager = CEUndoManager()
    // The buffer was "one two three"; a reload from disk changed it with no view open (#897).
    manager.registerBufferMutation(
      TextMutation(string: "TWO", range: NSRange(location: 4, length: 3), limit: 13),
      replaced: "two", isDiskReload: true)
    #expect(manager.undoCount == 1)
    let view = TextView(string: "one TWO three")
    view.shareUndoManager(manager)
    view.perform(NSSelectorFromString("undo:"), with: nil)
    #expect(view.string == "one two three")
  }
}
