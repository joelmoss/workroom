import Defaults
import UniformTypeIdentifiers
import XCTest

@testable import Workroom

/// Settings ▸ Editor's Open text files in Workroom (#949, ADR 0092), against a fake Launch
/// Services: turning it on keeps each type's app, turning it off gives each back (or TextEdit), and
/// what it shows is what Launch Services says now.
@MainActor
final class TextFileDefaultsTests: XCTestCase {
  private let workroom = URL(fileURLWithPath: "/Applications/Workroom.app")
  private let nightly = URL(fileURLWithPath: "/Applications/Workroom Nightly.app")
  private let zed = URL(fileURLWithPath: "/Applications/Zed.app")
  private let xcode = URL(fileURLWithPath: "/Applications/Xcode.app")
  private let gone = URL(fileURLWithPath: "/Applications/Gone.app")

  /// Launch Services as the fake holds it: each type's app.
  private var handlers: [String: URL] = [:]
  private var failing: Set<String> = []
  private var key = Defaults.Key<[String: String]>(
    "textFileAppsBeforeTest", default: [:], suite: .app)

  override func setUp() {
    super.setUp()
    key = Defaults.Key<[String: String]>(
      "textFileAppsBefore-\(UUID().uuidString)", default: [:], suite: .app)
  }

  private func defaults(
    _ types: [UTType] = [.plainText, .json, .swiftSource],
    appID: String = "com.developwithstyle.workroom"
  ) -> TextFileDefaults {
    var defaults = TextFileDefaults()
    let ids: [URL: String] = [
      workroom: "com.developwithstyle.workroom", nightly: "com.developwithstyle.workroom.nightly",
      zed: "dev.zed.Zed", xcode: "com.apple.dt.Xcode",
      TextFileDefaults.textEdit: "com.apple.TextEdit",
    ]
    defaults.services = .init(
      handler: { [unowned self] in handlers[$0.identifier] },
      setHandler: { [unowned self] app, type in
        if failing.contains(type.identifier) { throw CocoaError(.featureUnsupported) }
        handlers[type.identifier] = app
      },
      bundleID: { ids[$0] },
      exists: { [gone] in $0 != gone })
    defaults.app = workroom
    defaults.appID = appID
    defaults.types = types
    defaults.saved = key
    return defaults
  }

  func testOnMakesWorkroomTheDefaultAndOffGivesEachTypeBack() async {
    handlers = [UTType.plainText.identifier: zed, UTType.json.identifier: xcode]
    let defaults = defaults()
    XCTAssertEqual(defaults.state, .off)

    let failedOn = await defaults.turnOn()
    XCTAssertEqual(failedOn, 0)
    XCTAssertEqual(defaults.state, .on)
    XCTAssertEqual(Set(handlers.values), [workroom])

    let failedOff = await defaults.turnOff()
    XCTAssertEqual(failedOff, 0)
    XCTAssertEqual(handlers[UTType.plainText.identifier], zed)
    XCTAssertEqual(handlers[UTType.json.identifier], xcode)
    XCTAssertEqual(
      handlers[UTType.swiftSource.identifier], TextFileDefaults.textEdit,
      "a type that had no app goes to TextEdit")
    XCTAssertEqual(defaults.state, .off)
    XCTAssertEqual(Defaults[key], [:], "nothing is kept once every type is given back")
  }

  /// An app that has gone since is no app to give a type back to.
  func testOffGivesATypeWhoseAppIsGoneToTextEdit() async {
    handlers = [UTType.plainText.identifier: gone]
    let defaults = defaults([.plainText])
    await defaults.turnOn()
    await defaults.turnOff()
    XCTAssertEqual(handlers[UTType.plainText.identifier], TextFileDefaults.textEdit)
  }

  /// Turning it on again, or setting the rest from a mixed state, never keeps Workroom as the
  /// app a type had: off would then give the type back to Workroom.
  func testOnAgainNeverKeepsWorkroomAsTheEarlierApp() async {
    handlers = [UTType.plainText.identifier: zed, UTType.json.identifier: nightly]
    let defaults = defaults([.plainText, .json])
    await defaults.turnOn()
    XCTAssertEqual(Defaults[key][UTType.plainText.identifier], zed.path)
    XCTAssertNil(Defaults[key][UTType.json.identifier], "another Workroom build is not kept")
    await defaults.turnOn()
    XCTAssertEqual(Defaults[key][UTType.plainText.identifier], zed.path)
  }

  /// A type another app took in Get Info shows the setting as mixed, and off leaves that type to
  /// the app that took it.
  func testATypeTakenElsewhereShowsMixedAndOffLeavesIt() async {
    handlers = [UTType.plainText.identifier: zed]
    let defaults = defaults()
    await defaults.turnOn()
    handlers[UTType.json.identifier] = xcode
    XCTAssertEqual(defaults.state, .mixed(claimed: 2, of: 3))

    await defaults.turnOff()
    XCTAssertEqual(handlers[UTType.json.identifier], xcode)
    XCTAssertEqual(handlers[UTType.plainText.identifier], zed)
  }

  /// Each type's earlier app is kept before that type changes: a quit part way through still
  /// leaves every changed type able to go back.
  func testEachEarlierAppIsKeptBeforeItsTypeChanges() async {
    handlers = [UTType.plainText.identifier: zed, UTType.json.identifier: xcode]
    var defaults = defaults([.plainText, .json])
    var keptWhenChanged: [String: [String: String]] = [:]
    let set = defaults.services.setHandler
    defaults.services.setHandler = { [key] app, type in
      keptWhenChanged[type.identifier] = Defaults[key]
      try await set(app, type)
    }
    await defaults.turnOn()
    XCTAssertEqual(
      keptWhenChanged[UTType.plainText.identifier]?[UTType.plainText.identifier], zed.path)
    XCTAssertEqual(keptWhenChanged[UTType.json.identifier]?[UTType.json.identifier], xcode.path)
  }

  /// A type Launch Services refuses is counted, and kept for the next try.
  func testATypeThatCantBeSetIsCounted() async {
    handlers = [UTType.json.identifier: xcode]
    failing = [UTType.json.identifier]
    let defaults = defaults()
    let failed = await defaults.turnOn()
    XCTAssertEqual(failed, 1)
    XCTAssertEqual(defaults.state, .mixed(claimed: 2, of: 3))
  }

  /// A Dev build is never the default: working on Workroom must not take over the developer's
  /// files.
  func testADevBuildCantTurnItOn() async {
    let defaults = defaults(appID: "com.developwithstyle.workroom.dev.young-crest")
    XCTAssertFalse(defaults.isAllowed)
    let failed = await defaults.turnOn()
    XCTAssertEqual(failed, 3)
    XCTAssertTrue(handlers.isEmpty)
    XCTAssertTrue(TextFileDefaults(appID: "com.developwithstyle.workroom.nightly").isAllowed)
  }

  /// The claimed types are text: a `.ts` this Mac calls a video is never claimed, and each type
  /// is claimed once.
  func testTheClaimedTypesAreTextAndEachOnce() {
    let types = TextFileDefaults.claimedTypes
    XCTAssertTrue(types.allSatisfy { $0.conforms(to: .text) })
    XCTAssertEqual(Set(types.map(\.identifier)).count, types.count)
    XCTAssertTrue(types.contains(.plainText))
    XCTAssertTrue(types.contains(.json))
    XCTAssertFalse(types.contains { $0.conforms(to: .html) })
  }

  /// Open with Default App skips every Workroom build for the next app.
  func testTheNextAppIsNeverWorkroom() {
    let ids: [URL: String] = [
      workroom: "com.developwithstyle.workroom", nightly: "com.developwithstyle.workroom.nightly",
      zed: "dev.zed.Zed",
    ]
    XCTAssertEqual(TextFileDefaults.nextApp(for: [workroom, nightly, zed]) { ids[$0] }, zed)
    XCTAssertNil(TextFileDefaults.nextApp(for: [workroom, nightly]) { ids[$0] })
    XCTAssertTrue(TextFileDefaults.isWorkroom("com.developwithstyle.workroom.dev.abc"))
    XCTAssertFalse(TextFileDefaults.isWorkroom("com.developwithstyle.workroomx"))
  }
}
