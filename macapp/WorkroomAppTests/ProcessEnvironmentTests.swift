import XCTest

@testable import Workroom

/// Reading a process's command and environment as it was started (`KERN_PROCARGS2`), and telling
/// from them that a pane's relay fell back to a plain shell.
final class ProcessEnvironmentTests: XCTestCase {
  /// argc, exec path + padding, the argv strings, then the environment and trailing padding.
  private func procargs(_ argv: [String], environment: [String], path: String = "/bin/exec")
    -> [UInt8]
  {
    var argc = Int32(argv.count)
    var buffer = withUnsafeBytes(of: &argc) { Array($0) }
    buffer += Array(path.utf8) + [0, 0, 0]
    for string in argv + environment { buffer += Array(string.utf8) + [0] }
    return buffer + [0, 0]
  }

  func testFindsTheKeyAfterArgv() {
    let buffer = procargs(
      ["claude", "CLAUDE_CONFIG_DIR=/argv-not-env"],
      environment: ["PATH=/bin", "CLAUDE_CONFIG_DIR=/x/sessions/2-a@b.c", "CLAUDE=no"])
    XCTAssertEqual(
      ProcessEnvironment.value("CLAUDE_CONFIG_DIR", inProcargs: buffer), "/x/sessions/2-a@b.c",
      "argv that looks like an entry is skipped")
    XCTAssertNil(ProcessEnvironment.value("CLAUDE_CONFIG", inProcargs: buffer), "whole key only")
    XCTAssertEqual(
      ProcessEnvironment.value(
        "CLAUDE_CONFIG_DIR", inProcargs: procargs(["claude"], environment: ["CLAUDE_CONFIG_DIR="])),
      "", "set empty is not unset")
    XCTAssertNil(ProcessEnvironment.value("PATH", inProcargs: [1, 0]), "a short buffer")
  }

  func testReadsALiveProcess() {
    XCTAssertEqual(ProcessEnvironment.command(pid: getpid()), CommandLine.arguments[0])
    XCTAssertNil(ProcessEnvironment.command(pid: 0))
    XCTAssertNil(ProcessEnvironment.command(pid: .max), "sysctl cannot inspect this PID")
    XCTAssertNil(ProcessEnvironment.command(inProcargs: [1, 0]), "a short buffer")
  }

  func testFallbackMarkerCannotOverrideAnAttachedSessionID() {
    let marked = ["PATH=/bin", "WORKROOM_SESSION_FALLBACK=1"]
    let attached = procargs(
      ["workroom", "attach"], environment: marked + ["WORKROOM_SESSION_ID=id"])
    XCTAssertNil(ProcessEnvironment.command(inProcargs: attached, requiringFallback: true))
    let local = procargs(["claude"], environment: marked)
    XCTAssertEqual(
      ProcessEnvironment.command(inProcargs: local, requiringFallback: true), "claude")
  }

  func testOnlyThePlatformLoginShellCanProveFallbackWithoutAMarker() {
    let shell = procargs(["-zsh"], environment: [], path: "/bin/zsh")
    XCTAssertEqual(
      ProcessEnvironment.command(inProcargs: shell, requiringFallback: true), "-zsh")
    let relay = "/Applications/Workroom.app/Contents/Resources/workroom"
    for buffer in [
      procargs(["-\(relay)", "attach", "--no-create"], environment: [], path: relay),
      procargs(
        ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(relay) attach"],
        environment: [], path: "/bin/bash"),
      procargs(["-zsh", "-c", "echo hi"], environment: [], path: "/bin/zsh"),
      procargs(["-zsh"], environment: [], path: relay),
      procargs(["-zsh"], environment: ["WORKROOM_SESSION_ID=id"], path: "/bin/zsh"),
      procargs(["codex"], environment: []),
    ] {
      XCTAssertNil(ProcessEnvironment.command(inProcargs: buffer, requiringFallback: true))
    }
  }

  func testAShellRunningAScriptIsNamedByTheScript() {
    for interpreter in ["/bin/sh", "bash", "/usr/local/bin/Zsh5.9", "fish", "dash"] {
      let buffer = procargs([interpreter, "/bin/claude"], environment: ["PATH=/bin"])
      XCTAssertEqual(ProcessEnvironment.command(inProcargs: buffer), "/bin/claude", interpreter)
    }
  }
}
