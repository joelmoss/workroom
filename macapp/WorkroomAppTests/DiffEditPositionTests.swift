import WorkroomGit
import XCTest

@testable import Workroom

/// Where the diff viewer's Edit File puts the caret (#906): the clicked line's new side, a removed
/// line's place in the new file, else the first changed line of the topmost hunk in view.
@MainActor
final class DiffEditPositionTests: XCTestCase {
  private let diff = UnifiedDiff.parse(
    """
    diff --git a/a.txt b/a.txt
    --- a/a.txt
    +++ b/a.txt
    @@ -1,4 +1,4 @@
     one
    -two
    +TWO
     three
     four
    @@ -20,4 +20,3 @@
     twenty
    -gone
    -also gone
    +new
     tail
    @@ -40,3 +39,2 @@
     forty
    -last removed
    """)

  func testWithNothingClickedItIsTheFirstChangedLineOfTheFirstHunk() {
    XCTAssertEqual(DiffEditPosition().line(in: diff), 2)
  }

  func testTheTopmostHunkInViewWins() {
    let position = DiffEditPosition()
    position.appeared(hunk: 2)
    position.appeared(hunk: 1)
    XCTAssertEqual(position.line(in: diff), 21, "hunk 1's first change, the removed `gone`")
    position.disappeared(hunk: 1)
    XCTAssertEqual(position.line(in: diff), 40, "a removal at the hunk's end: after its last line")
  }

  func testAClickedLineIsItsNewSideLine() {
    let position = DiffEditPosition()
    position.appeared(hunk: 2)
    position.clicked(hunk: 0, line: 3)  // ` three`
    XCTAssertEqual(position.line(in: diff), 3, "the caret beats the hunk in view")
  }

  func testAClickedRemovedLineIsWhereItWasRemoved() {
    let position = DiffEditPosition()
    position.clicked(hunk: 1, line: 2)  // `-also gone`, followed by `+new` at 21
    XCTAssertEqual(position.line(in: diff), 21)
  }

  func testACaretPastTheDiffFallsBackToTheHunkInView() {
    let position = DiffEditPosition()
    position.clicked(hunk: 9, line: 0)
    XCTAssertEqual(position.line(in: diff), 2)
  }

  /// Moving from a text file's diff to a binary file's leaves Edit File on the binary file, with no
  /// line: the text file's diff and caret don't carry over.
  func testAFileWithNoDiffOnScreenReplacesTheLastOne() {
    let position = DiffEditPosition()
    let text = DiffDescriptor(
      path: "a.txt", change: .modified, source: .gitWorktree, isPreview: true)
    let binary = DiffDescriptor(
      path: "b.bin", change: .modified, source: .gitWorktree, isPreview: true)
    position.shows(text, .loaded(diff))
    position.clicked(hunk: 0, line: 2)
    XCTAssertEqual(position.line, 2)
    position.shows(binary, .binary)
    XCTAssertEqual(position.descriptor?.path, "b.bin")
    XCTAssertNil(position.diff)
    XCTAssertNil(position.line)
  }

  func testNoHunksIsNoLine() {
    XCTAssertNil(DiffEditPosition().line(in: UnifiedDiff(hunks: [], truncated: false)))
  }
}
