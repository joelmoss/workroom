import XCTest

@testable import Workroom

/// Reading one variable from another process's exec-time environment (`KERN_PROCARGS2`), as
/// workroomd does for a pane's Claude profile.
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
    XCTAssertEqual(
      ProcessEnvironment.value("HOME", pid: getpid()), ProcessInfo.processInfo.environment["HOME"])
    XCTAssertNil(ProcessEnvironment.value("HOME", pid: 0))
  }

  func testOnlyTheForegroundAgentsOwnEnvironmentNamesItsProfile() {
    let environment = ["CODEX_HOME=/work", "CLAUDE_CONFIG_DIR=/personal"]
    let wrapped = procargs(["node", "/bin/codex", "CODEX_HOME=/wrong"], environment: environment)
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: wrapped)?.profile, "/work")
    let claude = procargs(["/bin/claude"], environment: environment)
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: claude)?.profile, "/personal")
    let npm = procargs(["node", "/bin/claude"], environment: environment)
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: npm)?.profile, "/personal")
    let unset = procargs(["codex"], environment: ["PATH=/bin"])
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: unset)?.profile, "")
    let shell = procargs(["zsh", "-lc", "codex"], environment: environment)
    XCTAssertNil(ProcessEnvironment.foreground(inProcargs: shell)?.profile)
    XCTAssertNil(ProcessEnvironment.foreground(inProcargs: [1, 0]))
  }

  func testAlternateHomeCannotClaimTheDefaultCodexLogin() {
    let local = FileManager.default.homeDirectoryForCurrentUser.path
    let alternate = ["HOME=\(local)/other"]
    for settings in [[], ["CODEX_HOME="]] {
      let buffer = procargs(["codex"], environment: alternate + settings)
      let foreground = ProcessEnvironment.foreground(inProcargs: buffer)
      XCTAssertEqual(foreground?.command, "codex")
      XCTAssertNil(foreground?.profile)
      let standard = procargs(["codex"], environment: ["HOME=\(local)"] + settings)
      XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: standard)?.profile, "")
    }
    let explicit = procargs(["codex"], environment: alternate + ["CODEX_HOME=/work"])
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: explicit)?.profile, "/work")
    let claude = procargs(["claude"], environment: alternate)
    XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: claude)?.profile, "")
  }

  func testFallbackMarkerCannotOverrideAnAttachedSessionID() {
    let env = ["CODEX_HOME=/local"]
    let inherited = env + ["WORKROOM_SESSION_FALLBACK=1", "WORKROOM_SESSION_ID=id"]
    let attached = procargs(["workroom", "attach"], environment: inherited)
    XCTAssertNil(ProcessEnvironment.foreground(inProcargs: attached, requiringFallback: true))
    let local = procargs(["codex"], environment: env + ["WORKROOM_SESSION_FALLBACK=1"])
    XCTAssertEqual(
      ProcessEnvironment.foreground(inProcargs: local, requiringFallback: true)?.profile, "/local")
  }

  func testOnlyThePlatformLoginShellCanProveFallbackWithoutAMarker() {
    let shell = procargs(["-zsh"], environment: [], path: "/bin/zsh")
    XCTAssertEqual(
      ProcessEnvironment.foreground(inProcargs: shell, requiringFallback: true)?.command, "-zsh")
    let relay = "/Applications/Workroom.app/Contents/Resources/workroom"
    for buffer in [
      procargs(["-\(relay)", "attach", "--no-create"], environment: [], path: relay),
      procargs(["-workroom-session", "attach"], environment: [], path: "/bin/workroom-session"),
      procargs(
        ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(relay) attach"],
        environment: [], path: "/bin/bash"),
      procargs(["-zsh", "-c", "echo hi"], environment: [], path: "/bin/zsh"),
      procargs(["-zsh"], environment: [], path: relay),
      procargs(["-zsh"], environment: ["WORKROOM_SESSION_ID=id"], path: "/bin/zsh"),
      procargs(["codex"], environment: []),
    ] {
      XCTAssertNil(ProcessEnvironment.foreground(inProcargs: buffer, requiringFallback: true))
    }
  }

  func testShellWrapperKeepsItsCommandWithoutClaimingItsChildsProfile() {
    let configured = ["CODEX_HOME=/wrapper", "CLAUDE_CONFIG_DIR=/wrapper"]
    for interpreter in ["/bin/sh", "bash", "/usr/local/bin/Zsh5.9", "fish", "dash"] {
      for environment in [configured, ["PATH=/bin"]] {
        for script in ["/bin/codex", "/bin/claude"] {
          let buffer = procargs([interpreter, script], environment: environment)
          let foreground = ProcessEnvironment.foreground(inProcargs: buffer)
          XCTAssertEqual(foreground?.command, script)
          XCTAssertNil(foreground?.profile)
        }
      }
    }
  }

  func testMissingProcessAndWithheldEnvironmentNeverReportTheDefaultLogin() {
    XCTAssertNil(ProcessEnvironment.foreground(pid: 0))
    XCTAssertNil(ProcessEnvironment.foreground(pid: .max), "sysctl cannot inspect this PID")
    for agent in ["claude", "codex"] {
      let withheld = procargs([agent], environment: [])
      XCTAssertNil(ProcessEnvironment.foreground(inProcargs: withheld)?.profile)
      let readable = procargs([agent], environment: ["PATH=/bin"])
      XCTAssertEqual(ProcessEnvironment.foreground(inProcargs: readable)?.profile, "")
    }
  }
}
