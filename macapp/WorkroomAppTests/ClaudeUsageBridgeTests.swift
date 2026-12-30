import AppKit
import Foundation
import XCTest

@testable import Workroom

@MainActor
final class ClaudeUsageBridgeTests: XCTestCase {
  private var root: URL!
  private var settings: URL!
  private var support: URL!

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

  func testNightlyNeverOffersOrInstallsEvenWithNoPreviousBridge() throws {
    let nightly = ClaudeUsageBridge(settingsURL: settings, directoryURL: support, nightly: true)
    XCTAssertEqual(nightly.state, .disabled)
    XCTAssertFalse(nightly.canEnable)
    XCTAssertThrowsError(try nightly.enable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .sharedBridge)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    XCTAssertTrue(makeBridge().canEnable)
  }

  func testNightlyRefreshesSharedInstallationOnActivationAfterStableChanges() throws {
    let stable = makeBridge()
    try stable.enable()
    let old = Date().addingTimeInterval(-60)
    try FileManager.default.setAttributes(
      [.modificationDate: old], ofItemAtPath: stable.metadataURL.path)
    let notifications = NotificationCenter()
    let nightly = ClaudeUsageBridge(
      settingsURL: settings, directoryURL: support, nightly: true,
      notificationCenter: notifications)
    let firstInstallation = try XCTUnwrap(nightly.installedAt)
    XCTAssertEqual(nightly.state, .enabled)

    // Stable can complete both steps while Nightly is inactive. Only the cache cutoff changes.
    try stable.disable()
    try stable.enable()
    notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(nightly.installedAt, stable.installedAt)
    XCTAssertGreaterThan(try XCTUnwrap(nightly.installedAt), firstInstallation)

    try stable.disable()
    notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(nightly.state, .disabled)
    XCTAssertEqual(nightly.recovery, .none)
    XCTAssertNil(nightly.installedAt)
    XCTAssertFalse(nightly.canEnable)

    try stable.enable()
    notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(nightly.state, .enabled)
    XCTAssertEqual(nightly.recovery, .shared)
    XCTAssertEqual(nightly.installedAt, stable.installedAt)
  }

  func testReenableHidesRetainedCacheUntilANewerReadingEvenAfterRelaunch() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let data = Data(#"{"five_hour":{"used_percentage":10,"resets_at":2000003600}}"#.utf8)
    try data.write(to: bridge.cacheURL)
    let old = Date().addingTimeInterval(-60)
    try FileManager.default.setAttributes(
      [.modificationDate: old], ofItemAtPath: bridge.cacheURL.path)
    try bridge.disable()
    try bridge.enable()
    let installedAt = try XCTUnwrap(bridge.installedAt)
    XCTAssertEqual(makeBridge().installedAt, installedAt)
    XCTAssertEqual(try Data(contentsOf: bridge.cacheURL), data)
    func reading() throws -> CodingAgentQuotaSnapshot? {
      let read = CodingAgentUsageDecoding.readClaudeSnapshot(cacheURL: bridge.cacheURL, now: Date())
      return ClaudeUsageBridge.currentSnapshot(
        try XCTUnwrap(read.snapshot), installedAt: installedAt)
    }
    XCTAssertNil(try reading())
    try FileManager.default.setAttributes(
      [.modificationDate: installedAt.addingTimeInterval(1)], ofItemAtPath: bridge.cacheURL.path)
    XCTAssertNotNil(try reading())
    try bridge.repair()
    XCTAssertEqual(bridge.installedAt, installedAt)
  }

  func testEnableWithNoPriorStatusLineAndDisableRestoresAbsence() throws {
    try writeSettings(["theme": "dark"])
    let bridge = makeBridge()
    try bridge.enable()
    XCTAssertEqual(bridge.state, .enabled)
    XCTAssertEqual(try statusLine()["type"] as? String, "command")
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bridge.wrapperURL.path))
    XCTAssertEqual(permissions(bridge.wrapperURL), 0o700)
    XCTAssertEqual(permissions(bridge.metadataURL), 0o600)

    try bridge.disable()
    XCTAssertEqual(bridge.state, .disabled)
    XCTAssertNil(try readSettings()["statusLine"])
  }

  func testArbitraryPriorObjectIsRestoredExactlyAndRepeatedEnableDoesNotReplaceIt() throws {
    let prior: [String: Any] = [
      "type": "command", "command": "printf 'hello'", "padding": 7, "future": ["x": true],
    ]
    try writeSettings(["statusLine": prior, "other": 3])
    let bridge = makeBridge()
    try bridge.enable()
    try bridge.enable()
    try bridge.disable()
    XCTAssertEqual(try canonical(readSettings()["statusLine"]!), try canonical(prior))
    XCTAssertEqual(try readSettings()["other"] as? Int, 3)
  }

  func testWrapperCachesOnlyRateLimitsAndForwardsOriginalJSONToPriorCommand() throws {
    try writeSettings(["statusLine": ["type": "command", "command": "/bin/cat"]])
    let bridge = makeBridge()
    try bridge.enable()
    let input =
      #"{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":2000003600}},"secret":"not cached"}"#
    let result = try run(bridge.wrapperURL, stdin: input)
    XCTAssertEqual(result.code, 0)
    XCTAssertEqual(result.stdout, input)
    let cache = try String(contentsOf: bridge.cacheURL, encoding: .utf8)
    XCTAssertTrue(cache.contains("five_hour"))
    XCTAssertFalse(cache.contains("model"))
    XCTAssertFalse(cache.contains("secret"))
    XCTAssertEqual(permissions(bridge.cacheURL), 0o600)
  }

  func testUserEditedSettingsAreNeverOverwrittenAndWrapperStaysInPlace() throws {
    try writeSettings(["statusLine": ["type": "command", "command": "echo prior"]])
    let bridge = makeBridge()
    try bridge.enable()
    let edited: [String: Any] = ["type": "command", "command": "echo mine"]
    var object = try readSettings()
    object["statusLine"] = edited
    try writeSettings(object)

    XCTAssertThrowsError(try bridge.disable()) { error in
      XCTAssertEqual(error as? ClaudeUsageBridge.BridgeError, .settingChanged)
    }
    XCTAssertEqual(try canonical(readSettings()["statusLine"]!), try canonical(edited))
    XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.wrapperURL.path))
  }

  func testMissingWrapperReportsRepairAndRepairRecreatesIt() throws {
    try writeSettings([:])
    let bridge = makeBridge()
    try bridge.enable()
    try FileManager.default.removeItem(at: bridge.wrapperURL)
    bridge.refreshState()
    XCTAssertEqual(bridge.state, .needsRepair)
    XCTAssertEqual(bridge.recovery, .repairable)
    try bridge.repair()
    XCTAssertEqual(bridge.state, .enabled)
    XCTAssertEqual(bridge.recovery, .removable)
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bridge.wrapperURL.path))
  }

  func testEditedStatusLineEvenWithMatchingSavedRecordRequiresManualRecovery() throws {
    let bridge = makeBridge()
    try bridge.enable()
    var edited = try statusLine()
    edited["padding"] = 8
    try writeSettings(["statusLine": edited])
    let legacy: [String: Any] = [
      "version": 1, "installedStatusLine": edited,
      "priorStatusLine": ["type": "command", "command": "echo previous"],
    ]
    try canonical(legacy).write(to: bridge.metadataURL)
    let original = try Data(contentsOf: settings)
    XCTAssertEqual(makeBridge().recovery, .manual)
    XCTAssertThrowsError(try bridge.restoreForStableCutover())
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertEqual(try Data(contentsOf: settings), original)
  }

  func testLegacyRepairRecordCannotProvePriorAbsence() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let installed = try statusLine()
    let legacy: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": installed,
    ]
    try canonical(legacy).write(to: bridge.metadataURL)
    let reopened = makeBridge()
    XCTAssertEqual(reopened.state, .needsRepair)
    XCTAssertEqual(reopened.recovery, .manual)
    XCTAssertThrowsError(try reopened.disable())
    XCTAssertEqual(try canonical(statusLine()), try canonical(installed))
  }

  func testStableCutoverRemovesAnUneditedBridgeWithAnEmptyLegacyRecord() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let line = try statusLine()
    let legacy: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": line,
    ]
    let record = try canonical(legacy)
    let wrapper = try Data(contentsOf: bridge.wrapperURL)
    let installed = try canonical(["statusLine": line, "theme": "dark"])
    var extended = legacy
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

  func testExplicitEnableAfterManualDisconnectPreservesUncertainHistory() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let legacy: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": try statusLine(),
    ]
    let record = bridge.metadataURL
    let wrapper = bridge.wrapperURL
    let script = try Data(contentsOf: wrapper)
    let prior = ["type": "command", "command": "/bin/cat"]
    for damaged in [try canonical(legacy), Data("broken".utf8)] {
      try damaged.write(to: record)
      try writeSettings(["statusLine": prior])
      let disconnected = makeBridge()
      XCTAssertThrowsError(try disconnected.repair())
      XCTAssertThrowsError(
        try ClaudeUsageBridge(settingsURL: settings, directoryURL: support, nightly: true).enable())
      try disconnected.enable()
      XCTAssertEqual(try Data(contentsOf: record), damaged)
      XCTAssertEqual(try Data(contentsOf: wrapper), script)
      let reopened = makeBridge()
      XCTAssertEqual(reopened.recovery, .removable)
      XCTAssertEqual(try run(reopened.wrapperURL, stdin: "{}").stdout, "{}")
      try reopened.disable()
      XCTAssertEqual(try statusLine() as? [String: String], prior)
    }
  }

  func testRecoveryLeavesOtherFilesAndModifiedWrapperAlone() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let scratch = support.appendingPathComponent("tmp/unrelated")
    let custom = Data("mine".utf8)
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
    XCTAssertEqual(try Data(contentsOf: bridge.wrapperURL), custom)
    XCTAssertEqual(try Data(contentsOf: bridge.cacheURL), custom)
    XCTAssertEqual(try Data(contentsOf: scratch), custom)
  }

  func testOnlyExplicitEnableAfterRemovingModifiedWrapperInstallsSeparatePair() throws {
    let bridge = makeBridge()
    try bridge.enable()
    let wrapper = bridge.wrapperURL
    let record = bridge.metadataURL
    let original = try Data(contentsOf: record)
    let edited = Data("my changes".utf8)
    try edited.write(to: wrapper)
    bridge.refreshState()
    XCTAssertEqual(bridge.recovery, .modifiedWrapper)
    XCTAssertThrowsError(try bridge.enable())
    try bridge.disable()
    XCTAssertThrowsError(try bridge.repair())
    let prior = ["type": "command", "command": "/bin/cat"]
    try writeSettings(["statusLine": prior])
    try bridge.enable()
    let reopened = makeBridge()
    XCTAssertEqual(reopened.recovery, .removable)
    XCTAssertNotEqual(reopened.wrapperURL, wrapper)
    XCTAssertNotEqual(reopened.metadataURL, record)
    XCTAssertEqual(try run(reopened.wrapperURL, stdin: "{}").stdout, "{}")
    try reopened.disable()
    XCTAssertEqual(try statusLine() as? [String: String], prior)
    XCTAssertEqual(try Data(contentsOf: wrapper), edited)
    XCTAssertEqual(try Data(contentsOf: record), original)
  }

  func testStableCutoverAcrossSkippedUpgradeAndRollbackLeavesNightlyReadOnly() throws {
    let original = ["type": "command", "command": "echo before"]
    try writeSettings(["statusLine": original])
    let bridge = makeBridge()
    try bridge.enable()
    let legacy: [String: Any] = [
      "version": 1, "priorStatusLine": original, "installedStatusLine": try statusLine(),
    ]
    try canonical(legacy).write(to: bridge.metadataURL)
    try writeSettings(["statusLine": try statusLine(), "theme": "new"])
    let before = try Data(contentsOf: settings)
    let nightly = ClaudeUsageBridge(settingsURL: settings, directoryURL: support, nightly: true)
    XCTAssertEqual(nightly.recovery, .shared)
    XCTAssertThrowsError(try nightly.disable())
    XCTAssertThrowsError(try nightly.repair())
    try nightly.restoreForStableCutover()
    XCTAssertEqual(try Data(contentsOf: settings), before)
    let stable = makeBridge()
    try stable.restoreForStableCutover()
    XCTAssertEqual(stable.recovery, .none)
    XCTAssertEqual(try statusLine() as? [String: String], original)
    XCTAssertEqual(try readSettings()["theme"] as? String, "new")
    try makeBridge().restoreForStableCutover()
    XCTAssertEqual(try statusLine() as? [String: String], original)
    try bridge.enable()
    try bridge.disable()
    XCTAssertEqual(try statusLine() as? [String: String], original)
    // A missing wrapper holds nobody's edits, and leaves Claude with no status line until restored.
    try bridge.enable()
    try FileManager.default.removeItem(at: bridge.wrapperURL)
    try makeBridge().restoreForStableCutover()
    XCTAssertEqual(try statusLine() as? [String: String], original)
  }

  func testRestorationFailureKeepsWrapperAndMetadata() throws {
    try writeSettings(["statusLine": ["type": "command", "command": "echo prior"]])
    let bridge = ClaudeUsageBridge(
      settingsURL: settings, directoryURL: support, nightly: false,
      beforeRestore: { throw CocoaError(.fileWriteUnknown) })
    try bridge.enable()
    let before = try Data(contentsOf: settings)
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertEqual(try Data(contentsOf: settings), before)
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bridge.wrapperURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.metadataURL.path))
    try makeBridge().disable()
    XCTAssertEqual(try statusLine()["command"] as? String, "echo prior")
  }

  func testConcurrentEditWhileStagingRestorationWins() throws {
    let edited = Data(#"{"theme":"blue","statusLine":{"command":"mine"}}"#.utf8)
    let bridge = ClaudeUsageBridge(
      settingsURL: settings, directoryURL: support, nightly: false,
      beforeRestore: { [settings] in try edited.write(to: settings!, options: .atomic) })
    try bridge.enable()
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
    try bridge.enable()
    try damaged.write(to: settings)
    bridge.refreshState()
    XCTAssertEqual(bridge.recovery, .manual)
    XCTAssertEqual(bridge.settingsIssue, .invalidSettings)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable())
    XCTAssertThrowsError(try bridge.enable()) { error in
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
    let bridge = makeBridge()
    try bridge.enable()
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
    let bridge = makeBridge()
    try bridge.enable()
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
    try FileManager.default.removeItem(at: bridge.metadataURL)
    XCTAssertEqual(mkfifo(bridge.metadataURL.path, 0o600), 0)
    XCTAssertEqual(makeBridge().recovery, .manual)
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertThrowsError(try bridge.disable())
    try writeSettings([:])
    XCTAssertThrowsError(try bridge.enable())
    XCTAssertNil(try readSettings()["statusLine"])
  }

  func testRepairNeverInstallsOrRebuildsMissingOrCorruptHistory() throws {
    let bridge = makeBridge()
    XCTAssertThrowsError(try bridge.repair())
    XCTAssertFalse(FileManager.default.fileExists(atPath: settings.path))
    try writeSettings(["statusLine": ["type": "command", "command": "echo prior"]])
    try bridge.enable()
    let original = try Data(contentsOf: settings)
    let wrapper = try Data(contentsOf: bridge.wrapperURL)
    var record = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: bridge.metadataURL)) as? [String: Any])
    record["priorStatusLine"] = NSNull()
    let damaged = try canonical(record)
    try damaged.write(to: bridge.metadataURL)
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

  private func makeBridge() -> ClaudeUsageBridge {
    ClaudeUsageBridge(settingsURL: settings, directoryURL: support, nightly: false)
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

  private func permissions(_ url: URL) -> Int {
    let value = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
    return (value as? NSNumber)?.intValue ?? -1
  }

  private func run(_ executable: URL, stdin: String) throws -> (stdout: String, code: Int32) {
    let process = Process()
    process.executableURL = executable
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    input.fileHandleForWriting.write(Data(stdin.utf8))
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
  }
}
