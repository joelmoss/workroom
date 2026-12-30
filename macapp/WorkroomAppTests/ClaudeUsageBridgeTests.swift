import AppKit
import CryptoKit
import Foundation
import XCTest

@testable import Workroom

@MainActor
final class ClaudeUsageBridgeTests: XCTestCase {
  private var root: URL!
  private var settings: URL!
  private var support: URL!
  private let prior: [String: Any] = [
    "type": "command", "command": "printf 'hello'", "padding": 7, "future": ["x": true],
  ]

  override func setUp() async throws {
    try await super.setUp()
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    settings = root.appendingPathComponent(".claude/settings.json")
    support = root.appendingPathComponent("Application Support/Workroom/Agent Usage")
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
    try await super.tearDown()
  }

  func testNightlyFollowsStablesChangesOnActivationAndMakesNone() throws {
    let notifications = NotificationCenter()
    let nightly = ClaudeUsageBridge(
      settingsURL: settings, directoryURL: support, nightly: true,
      notificationCenter: notifications)
    XCTAssertEqual(nightly.recovery, .none)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

    let stable = try connect()
    let connected = try Data(contentsOf: settings)
    notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(nightly.recovery, .shared)
    for change in [nightly.disable, nightly.repair] {
      XCTAssertThrowsError(try change()) { error in
        XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .sharedBridge)
      }
    }
    try nightly.restoreForStableCutover()
    XCTAssertEqual(try Data(contentsOf: settings), connected)

    try stable.disable()
    notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(nightly.recovery, .none)
  }

  /// Restoring depends on recognising the script earlier releases wrote, so its text can't change.
  /// This is the hash of the one in 2.1.0 to 3.3.0, with its folder written as `SUPPORT`.
  func testRepairWritesTheScriptEarlierReleasesInstalled() throws {
    let bridge = try connect()
    let script = try String(contentsOf: bridge.wrapperURL, encoding: .utf8)
      .replacingOccurrences(of: support.path, with: "SUPPORT")
    let hash = SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(hash, "eb04e867d4803ce2e15dda7f0ed41818b59756455b570c112cff1649fd37ffc3")
    let mode = try FileManager.default.attributesOfItem(atPath: bridge.wrapperURL.path)
    XCTAssertEqual(mode[.posixPermissions] as? Int, 0o700)
  }

  func testRemoveRestoresTheExactPriorStatusLineAndKeepsOtherSettings() throws {
    try writeSettings(["other": 3])
    let bridge = try connect()
    XCTAssertEqual(bridge.recovery, .removable)
    try bridge.disable()
    XCTAssertEqual(bridge.recovery, .none)
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
    XCTAssertEqual(try readSettings()["other"] as? Int, 3)
  }

  func testUserEditedSettingsAreNeverOverwrittenAndWrapperStaysInPlace() throws {
    let bridge = try connect()
    try writeSettings(["statusLine": ["type": "command", "command": "echo mine"]])
    let edited = try Data(contentsOf: settings)
    XCTAssertThrowsError(try bridge.disable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .settingChanged)
    }
    try makeBridge().restoreForStableCutover()
    XCTAssertEqual(try Data(contentsOf: settings), edited)
    XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.wrapperURL.path))
  }

  func testMissingWrapperReportsRepairAndRepairRecreatesIt() throws {
    let bridge = try connect()
    try FileManager.default.removeItem(at: bridge.wrapperURL)
    bridge.refreshState()
    XCTAssertEqual(bridge.recovery, .repairable)
    try bridge.repair()
    XCTAssertEqual(bridge.recovery, .removable)
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bridge.wrapperURL.path))
  }

  func testEditedStatusLineEvenWithMatchingSavedRecordRequiresManualRecovery() throws {
    let bridge = try connect()
    var edited = try statusLine()
    edited["padding"] = 8
    try writeSettings(["statusLine": edited])
    try writeRecord(prior: prior, installed: edited)
    let original = try Data(contentsOf: settings)
    XCTAssertEqual(makeBridge().recovery, .manual)
    XCTAssertThrowsError(try bridge.restoreForStableCutover())
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertEqual(try Data(contentsOf: settings), original)
  }

  func testEmptyRecordCannotProvePriorAbsence() throws {
    try connect()
    try writeRecord(prior: NSNull(), installed: statusLine())
    let original = try Data(contentsOf: settings)
    let reopened = makeBridge()
    XCTAssertEqual(reopened.recovery, .manual)
    XCTAssertThrowsError(try reopened.disable())
    XCTAssertEqual(try Data(contentsOf: settings), original)
  }

  func testStableCutoverRemovesAnUneditedBridgeWithAnEmptyRecord() throws {
    let bridge = try connect()
    let line = try statusLine()
    let empty: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": line,
    ]
    let record = try canonical(empty)
    let wrapper = try Data(contentsOf: bridge.wrapperURL)
    let installed = try canonical(["statusLine": line, "theme": "dark"])
    var extended = empty
    extended["note"] = "mine"
    let edited = Data("mine".utf8)
    for (name, savedRecord, script) in [
      ("edited wrapper", record, edited), ("missing wrapper", record, nil),
      ("edited record", try canonical(extended), wrapper), ("damaged record", edited, wrapper),
    ] as [(String, Data, Data?)] {
      try installed.write(to: settings)
      try savedRecord.write(to: bridge.metadataURL)
      try? FileManager.default.removeItem(at: bridge.wrapperURL)
      try script?.write(to: bridge.wrapperURL)
      XCTAssertThrowsError(try makeBridge().restoreForStableCutover(), name)
      XCTAssertEqual(try Data(contentsOf: settings), installed, name)
    }

    try record.write(to: bridge.metadataURL)
    try wrapper.write(to: bridge.wrapperURL)
    let stable = makeBridge()
    try stable.restoreForStableCutover()
    XCTAssertEqual(stable.recovery, .none)
    XCTAssertEqual(try readSettings() as? [String: String], ["theme": "dark"])
    XCTAssertEqual(try Data(contentsOf: bridge.metadataURL), record)
    XCTAssertEqual(try Data(contentsOf: bridge.wrapperURL), wrapper)
  }

  func testRecoveryLeavesOtherFilesAndModifiedWrapperAlone() throws {
    let bridge = try connect()
    let scratch = support.appendingPathComponent("tmp/unrelated")
    let custom = Data("mine".utf8)
    try FileManager.default.createDirectory(
      at: scratch.deletingLastPathComponent(), withIntermediateDirectories: true)
    try custom.write(to: scratch)
    try custom.write(to: bridge.cacheURL)
    try custom.write(to: bridge.wrapperURL)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertEqual(try Data(contentsOf: bridge.wrapperURL), custom)
    let connected = try Data(contentsOf: settings)
    XCTAssertThrowsError(try bridge.restoreForStableCutover())
    XCTAssertEqual(try Data(contentsOf: settings), connected)
    XCTAssertEqual(bridge.recovery, .modifiedWrapper)
    try bridge.disable()
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
    XCTAssertEqual(try Data(contentsOf: bridge.wrapperURL), custom)
    XCTAssertEqual(try Data(contentsOf: bridge.cacheURL), custom)
    XCTAssertEqual(try Data(contentsOf: scratch), custom)
  }

  func testStableCutoverRestoresOnEveryUpgradeAndRollback() throws {
    try writeSettings(["theme": "new"])
    try connect()
    let stable = makeBridge()
    try stable.restoreForStableCutover()
    XCTAssertEqual(stable.recovery, .none)
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
    XCTAssertEqual(try readSettings()["theme"] as? String, "new")
    try makeBridge().restoreForStableCutover()
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
    // Someone rolls back and turns usage on again. A missing wrapper holds nobody's edits, and
    // leaves Claude with no status line until restored.
    let again = try connect()
    try FileManager.default.removeItem(at: again.wrapperURL)
    try makeBridge().restoreForStableCutover()
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
  }

  func testRestorationFailureKeepsWrapperAndMetadata() throws {
    try connect()
    let bridge = makeBridge { throw CocoaError(.fileWriteUnknown) }
    let before = try Data(contentsOf: settings)
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertEqual(try Data(contentsOf: settings), before)
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bridge.wrapperURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.metadataURL.path))
    try makeBridge().disable()
    XCTAssertEqual(try canonical(statusLine()), try canonical(prior))
  }

  func testConcurrentEditWhileStagingRestorationWins() throws {
    try connect()
    let edited = Data(#"{"theme":"blue","statusLine":{"command":"mine"}}"#.utf8)
    let bridge = makeBridge { [settings] in try edited.write(to: settings!, options: .atomic) }
    XCTAssertThrowsError(try bridge.restoreForStableCutover())
    XCTAssertEqual(try Data(contentsOf: settings), edited)
  }

  func testUnreadableSettingsNeedManualRecoveryOnlyWithBridgeEvidence() throws {
    try writeSettings([:])
    let damaged = Data("{".utf8)
    try damaged.write(to: settings)
    let bridge = makeBridge()
    XCTAssertEqual(bridge.recovery, .none)
    XCTAssertEqual(bridge.settingsIssue, .invalidSettings)
    try writeSettings([:])
    try connect()
    try damaged.write(to: settings)
    bridge.refreshState()
    XCTAssertEqual(bridge.recovery, .manual)
    XCTAssertEqual(bridge.settingsIssue, .invalidSettings)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .invalidSettings)
      XCTAssertTrue(error.localizedDescription.contains("~/.claude/settings.json"))
      XCTAssertTrue(error.localizedDescription.contains("JSON"))
    }
    XCTAssertEqual(try Data(contentsOf: settings), damaged)
    try writeSettings([:])
    bridge.refreshState()
    XCTAssertEqual(bridge.recovery, .none)
    XCTAssertNil(bridge.settingsIssue)
  }

  func testMalformedMetadataDoesNotBlameClaudeSettings() throws {
    let bridge = try connect()
    let original = try Data(contentsOf: settings)
    try Data("{".utf8).write(to: bridge.metadataURL)
    XCTAssertThrowsError(try bridge.disable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .missingMetadata)
    }
    XCTAssertEqual(bridge.recovery, .manual)
    XCTAssertNil(bridge.settingsIssue)
    XCTAssertEqual(try Data(contentsOf: settings), original)
  }

  func testLinkedSettingsAndMetadataPipeCannotBeRestored() throws {
    let bridge = try connect()
    let target = root.appendingPathComponent("original")
    try FileManager.default.moveItem(at: settings, to: target)
    try FileManager.default.createSymbolicLink(at: settings, withDestinationURL: target)
    let reopened = makeBridge()
    XCTAssertEqual(reopened.recovery, .manual)
    XCTAssertEqual(reopened.settingsIssue, .unsafeSettings)
    XCTAssertThrowsError(try bridge.disable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .unsafeSettings)
      XCTAssertTrue(error.localizedDescription.contains("~/.claude/settings.json"))
      XCTAssertFalse(error.localizedDescription.contains("Agent Usage"))
    }
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: settings.path), target.path)
    try FileManager.default.removeItem(at: settings)
    try FileManager.default.moveItem(at: target, to: settings)
    let original = try Data(contentsOf: settings)
    try FileManager.default.removeItem(at: bridge.metadataURL)
    XCTAssertEqual(mkfifo(bridge.metadataURL.path, 0o600), 0)
    XCTAssertEqual(makeBridge().recovery, .manual)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertEqual(try Data(contentsOf: settings), original)
  }

  func testRepairNeverInstallsOrRebuildsMissingOrCorruptHistory() throws {
    XCTAssertThrowsError(try makeBridge().repair())
    XCTAssertFalse(FileManager.default.fileExists(atPath: settings.path))
    let bridge = try connect()
    let original = try Data(contentsOf: settings)
    let wrapper = try Data(contentsOf: bridge.wrapperURL)
    try writeRecord(prior: NSNull(), installed: statusLine())
    let damaged = try Data(contentsOf: bridge.metadataURL)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertEqual(try Data(contentsOf: bridge.metadataURL), damaged)
    try FileManager.default.removeItem(at: bridge.metadataURL)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertFalse(FileManager.default.fileExists(atPath: bridge.metadataURL.path))
    XCTAssertEqual(try Data(contentsOf: settings), original)
    XCTAssertEqual(try Data(contentsOf: bridge.wrapperURL), wrapper)
  }

  func testEveryUpgradeIsToldOnceUnlessBothFootersWereOff() throws {
    /// Whether the first launch with CodexBar usage shows the notice. A second one never does,
    /// whatever changed in between.
    func notice(upgrade: Bool = true, _ saved: [String: Bool] = [:]) throws -> Bool {
      let suite = "workroom.tests.\(UUID())"
      let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { preferences.removePersistentDomain(forName: suite) }
      if upgrade { preferences.set("3.3.0", forKey: "app.lastSeenVersion") }
      for (key, value) in saved { preferences.set(value, forKey: key) }
      NativeUsageMigration.decideAtLaunch(in: preferences)
      // The first window writes this before its footer appears.
      preferences.set("3.4.0", forKey: "app.lastSeenVersion")
      let shown = NativeUsageMigration.takeNotice(preferences: preferences)
      for (key, value) in saved { XCTAssertEqual(preferences.bool(forKey: key), value, key) }
      preferences.set(true, forKey: "usageInPaneFooter")
      NativeUsageMigration.decideAtLaunch(in: preferences)
      XCTAssertFalse(NativeUsageMigration.takeNotice(preferences: preferences))
      return shown
    }

    XCTAssertTrue(try notice())
    XCTAssertTrue(try notice(["claudeUsageDeclined": true]))
    XCTAssertTrue(try notice(["usageInWindowFooter": false, "usageInPaneFooter": true]))
    XCTAssertFalse(try notice(["usageInWindowFooter": false]), "Both footers are off")
    XCTAssertFalse(try notice(["usageSetupDismissed": true]))
    XCTAssertFalse(try notice(upgrade: false), "New install")
  }

  private func makeBridge(beforeRestore: @escaping () throws -> Void = {}) -> ClaudeUsageBridge {
    ClaudeUsageBridge(
      settingsURL: settings, directoryURL: support, nightly: false, beforeRestore: beforeRestore)
  }

  /// Leaves what Stable 3.3.0 did when someone who had `prior` turned Claude usage on. `repair()`
  /// writes the script, and `testRepairWritesTheScriptEarlierReleasesInstalled` checks its text.
  @discardableResult
  private func connect() throws -> ClaudeUsageBridge {
    let bridge = makeBridge()
    let installed = ["type": "command", "command": "'\(bridge.wrapperURL.path)'"]
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    try writeRecord(prior: prior, installed: installed)
    var object = FileManager.default.fileExists(atPath: settings.path) ? try readSettings() : [:]
    object["statusLine"] = installed
    try writeSettings(object)
    try bridge.repair()
    return bridge
  }

  private func writeRecord(prior: Any, installed: [String: Any]) throws {
    let record: [String: Any] = [
      "version": 1, "priorStatusLine": prior, "installedStatusLine": installed,
    ]
    try canonical(record).write(to: makeBridge().metadataURL)
  }

  private func writeSettings(_ object: [String: Any]) throws {
    try FileManager.default.createDirectory(
      at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: object).write(to: settings, options: .atomic)
  }

  private func readSettings() throws -> [String: Any] {
    try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
  }

  private func statusLine() throws -> [String: Any] {
    try XCTUnwrap(readSettings()["statusLine"] as? [String: Any])
  }

  private func canonical(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  }
}
