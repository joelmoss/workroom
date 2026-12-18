import Darwin
import Foundation

/// A sessionless pane reads its own foreground process as workroomd does for a daemon-backed pane.
enum ProcessEnvironment {
  /// `key`'s value in `pid`'s exec-time environment; nil when unset or unreadable (another user's
  /// process, or one that has exited).
  static func value(_ key: String, pid: pid_t) -> String? {
    guard pid > 0, let buffer = procargs2(pid) else { return nil }
    return value(key, inProcargs: buffer)
  }

  /// `key`'s value in a `KERN_PROCARGS2` buffer. Layout: `argc` (Int32), the exec path, NUL
  /// padding, `argc` NUL-terminated argv strings, then the environment as NUL-terminated
  /// `KEY=value` strings with no count of its own; padding after the last one never matches.
  static func value(_ key: String, inProcargs buffer: [UInt8], whenUnset: String? = nil) -> String?
  {
    guard buffer.count > 4 else { return nil }
    let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    guard argc > 0 else { return nil }
    var offset = 4
    // Skip the exec path, then the NUL padding after it, to land on argv[0].
    while offset < buffer.count, buffer[offset] != 0 { offset += 1 }
    while offset < buffer.count, buffer[offset] == 0 { offset += 1 }
    for _ in 0..<argc where offset < buffer.count {
      while offset < buffer.count, buffer[offset] != 0 { offset += 1 }
      offset += 1
    }
    // macOS can withhold the environment while still returning argv and trailing padding.
    guard offset < buffer.count, buffer[offset...].contains(UInt8(ascii: "=")) else { return nil }
    let prefix = Array(key.utf8) + [UInt8(ascii: "=")]
    for entry in buffer[offset...].split(separator: 0, omittingEmptySubsequences: true)
    where entry.starts(with: prefix) {
      return String(bytes: entry.dropFirst(prefix.count), encoding: .utf8)
    }
    return whenUnset
  }

  typealias Foreground = (command: String, profile: String?)

  static func foreground(pid: pid_t, requiringFallback: Bool = false) -> Foreground? {
    guard pid > 0, let buffer = procargs2(pid) else { return nil }
    return foreground(inProcargs: buffer, requiringFallback: requiringFallback)
  }

  /// Read argv and the profile from one snapshot. An interpreter's first argument can be a
  /// script (the npm launcher), but after flags it could just be inline code or a flag's value.
  static func foreground(inProcargs buffer: [UInt8], requiringFallback: Bool = false) -> Foreground?
  {
    let argv = argv(inProcargs: buffer)
    guard let first = argv.first, let command = command(fromArgv: argv) else { return nil }
    // attach.rs removes the session variables and marks the shell and its descendants. macOS
    // withholds platform binaries' environments, so also accept the login shell itself.
    if requiringFallback {
      guard value("WORKROOM_SESSION_ID", inProcargs: buffer) == nil,
        value("WORKROOM_SESSION_FALLBACK", inProcargs: buffer) == "1"
          || isPlatformLoginShell(argv, inProcargs: buffer)
      else { return nil }
    }
    // A wrapper can wait for a child with a different profile. Only trust direct launches
    // and the npm launcher with the script in argv[1].
    if isInterpreter(first), interpreterFamily(first) != "node" || argv[1...].first != command {
      return (command, nil)
    }
    let key: String
    switch (command as NSString).lastPathComponent {
    case "codex": key = "CODEX_HOME"
    case "claude": key = "CLAUDE_CONFIG_DIR"
    default: return (command, nil)
    }
    let profile = value(key, inProcargs: buffer, whenUnset: "")
    // Codex falls back to $HOME/.codex. Only the local default can use the empty profile key.
    if key == "CODEX_HOME", profile == "" {
      let local = FileManager.default.homeDirectoryForCurrentUser.path
      guard value("HOME", inProcargs: buffer, whenUnset: local) == local else {
        return (command, nil)
      }
    }
    return (command, profile)
  }

  /// `shell.rs` execs the interactive shell with just `-<name>` on macOS for system shells.
  /// Ghostty's temporary `/bin/bash --noprofile --norc -c …` and the relay it execs with
  /// `attach` both have arguments. Check the exec path in the same snapshot as argv.
  private static func isPlatformLoginShell(_ argv: [String], inProcargs buffer: [UInt8]) -> Bool {
    guard argv.count == 1 else { return false }
    let path = String(decoding: buffer.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self)
    switch (path, argv[0]) {
    case ("/bin/zsh", "-zsh"), ("/bin/bash", "-bash"), ("/bin/ksh", "-ksh"),
      ("/bin/dash", "-dash"), ("/bin/tcsh", "-tcsh"), ("/bin/csh", "-csh"),
      ("/bin/tcsh", "-csh"), ("/bin/sh", "-sh"), ("/bin/bash", "-sh"), ("/bin/dash", "-sh"):
      return true
    default: return false
    }
  }

  /// The command a user would recognise for `pid`, from its exec-time argv (which a program
  /// renaming itself later cannot change; `proc_name` can read Claude Code as its version string):
  /// `argv[0]`, or for an interpreter running a script ("node …/claude") the script, as workroomd
  /// reads it (`terminal/process.rs`). Nil when unreadable.
  static func command(pid: pid_t) -> String? {
    guard pid > 0, let buffer = procargs2(pid) else { return nil }
    return command(fromArgv: argv(inProcargs: buffer))
  }

  /// Interpreters whose `argv[0]` names the runtime rather than the command (workroomd's list).
  static let interpreters: Set<String> = [
    "python", "python2", "python3", "node", "deno", "bun", "ruby", "perl", "sh", "bash", "zsh",
    "fish", "dash", "env",
  ]

  /// Whether a program name or path is one of `interpreters`, a version suffix aside
  /// ("python3.12" is "python"), case aside: framework Python, which Homebrew's and Xcode's are,
  /// runs as `…/Python.app/Contents/MacOS/Python`, its `argv[0]` and `proc_name` both "Python".
  /// workroomd's `process::is_interpreter` matches the same way.
  static func isInterpreter(_ program: String) -> Bool {
    interpreters.contains(interpreterFamily(program))
  }

  private static func interpreterFamily(_ program: String) -> String {
    let name = (program as NSString).lastPathComponent.lowercased()
    return String(name.reversed().drop { $0.isNumber || $0 == "." }.reversed())
  }

  static func command(fromArgv argv: [String]) -> String? {
    guard let first = argv.first else { return nil }
    if isInterpreter(first), let script = argv.dropFirst().first(where: { !$0.hasPrefix("-") }) {
      return script
    }
    return first
  }

  /// The argv in a `KERN_PROCARGS2` buffer (layout as `value(_:inProcargs:)`).
  static func argv(inProcargs buffer: [UInt8]) -> [String] {
    guard buffer.count > 4 else { return [] }
    let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    var offset = 4
    while offset < buffer.count, buffer[offset] != 0 { offset += 1 }
    while offset < buffer.count, buffer[offset] == 0 { offset += 1 }
    var argv: [String] = []
    for _ in 0..<max(argc, 0) where offset < buffer.count {
      let start = offset
      while offset < buffer.count, buffer[offset] != 0 { offset += 1 }
      argv.append(String(decoding: buffer[start..<offset], as: UTF8.self))
      offset += 1
    }
    return argv
  }

  private static func procargs2(_ pid: pid_t) -> [UInt8]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    // Size query first: the buffer is as long as the process's argv and environment.
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
    return Array(buffer.prefix(size))
  }
}
