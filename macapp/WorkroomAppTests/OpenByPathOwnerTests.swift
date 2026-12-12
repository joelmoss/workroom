import WorkroomDomain
import XCTest

@testable import Workroom

/// Which target a file opened by path belongs to (#906, ADR 0091).
final class OpenByPathOwnerTests: XCTestCase {
  private let root = TargetID.root(project: "/dev/app")
  private let room = TargetID.workroom(project: "/dev/app", name: "fix-bug")
  private let other = TargetID.workroom(project: "/dev/app", name: "other")

  private var candidates: [OpenByPathOwner.Candidate] {
    [
      .init(id: root, folder: "/dev/app", root: nil),
      .init(id: room, folder: "/dev/app/.workrooms/fix-bug/", root: "/dev/app"),
      .init(id: other, folder: "/work/other", root: "/dev/app"),
    ]
  }

  private func owner(_ path: String, worktree: String? = nil) -> OpenByPathOwner.Owned? {
    OpenByPathOwner.owner(of: path, among: candidates) { _, _ in worktree }
  }

  func testTheDeepestWorkingTreeOwnsAPathAndNamesItRelative() {
    XCTAssertEqual(owner("/dev/app/src/a.rb"), .init(id: root, relative: "src/a.rb"))
    XCTAssertEqual(
      owner("/dev/app/.workrooms/fix-bug/lib/b.rb"), .init(id: room, relative: "lib/b.rb"),
      "a workroom inside its root's folder is deeper, so it owns its files")
  }

  func testAPathInNoWorkingTreeHasNoOwner() {
    XCTAssertNil(owner("/tmp/notes.txt"))
    XCTAssertNil(owner("/dev/application/x"), "a folder name's prefix is not its folder")
  }

  func testARootsGitFolderIsTheRootsAndOpensByPath() {
    XCTAssertEqual(owner("/dev/app/.git/COMMIT_EDITMSG"), .init(id: root, relative: nil))
  }

  func testAWorktreesGitFolderIsItsWorkroomsByTheGitdirFile() {
    XCTAssertEqual(
      owner("/dev/app/.git/worktrees/wt7/COMMIT_EDITMSG", worktree: "/work/other"),
      .init(id: other, relative: nil))
  }

  func testWithoutAGitdirTheWorkroomNamedLikeTheWorktreeOwnsIt() {
    XCTAssertEqual(
      owner("/dev/app/.git/worktrees/fix-bug/COMMIT_EDITMSG"), .init(id: room, relative: nil))
  }

  func testAWorktreeNoWorkroomMatchesStaysTheRoots() {
    XCTAssertEqual(
      owner("/dev/app/.git/worktrees/gone/COMMIT_EDITMSG"), .init(id: root, relative: nil))
  }
}
