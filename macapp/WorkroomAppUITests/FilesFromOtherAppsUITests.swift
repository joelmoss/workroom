import AppKit
import CoreServices
import UniformTypeIdentifiers
import XCTest

/// Opening a file from another app (#949, ADR 0092), as Finder and `open` do it: Launch Services
/// launches Workroom with the file, rather than `XCUIApplication.launch()` starting it bare. A file
/// handed over that way once went into the restored window before it was on screen, and its tab
/// never loaded. Run in the VM, this class only (`make app-uitest-vm`).
final class FilesFromOtherAppsUITests: XCTestCase {
  private var app: XCUIApplication?
  private var folder: URL?
  private var launchArguments = [
    "-WorkroomUITestFixture", "1", "-WorkroomUITestNoRunCommand", "1",
    "-ApplePersistenceIgnoreState", "YES",
  ]

  override func setUpWithError() throws {
    continueAfterFailure = false
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("files-from-other-apps-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    self.folder = folder
  }

  override func tearDownWithError() throws {
    app?.terminate()
    if let folder { try? FileManager.default.removeItem(at: folder) }
  }

  /// The app under test, beside this test's runner in the build products.
  private func appURL() throws -> URL {
    // …/Products/Debug/WorkroomAppUITests-Runner.app/Contents/PlugIns/WorkroomAppUITests.xctest
    let products = Bundle(for: Self.self).bundleURL
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let apps = try FileManager.default.contentsOfDirectory(
      at: products, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasSuffix("-Runner.app") }
    return try XCTUnwrap(
      apps.first {
        Bundle(url: $0)?.bundleIdentifier?.hasPrefix("com.developwithstyle.workroom") == true
      }, "no app beside the runner in \(products.path)")
  }

  private func prepareForColdOpen() throws -> (XCUIApplication, URL, String) {
    let url = try appURL()
    let id = try XCTUnwrap(Bundle(url: url)?.bundleIdentifier)
    let app = XCUIApplication(bundleIdentifier: id)
    self.app = app
    app.terminate()
    return (app, url, id)
  }

  /// A text file holding `marker`, outside every project.
  private func file(_ name: String, marker: String) throws -> URL {
    let url = try XCTUnwrap(folder).appendingPathComponent(name)
    try "\(marker)\n".write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  /// Hands `url` to the app as Finder does, launching it when it isn't running. macOS ignores
  /// `arguments` from a sandboxed caller, which this runner is, so an app launched here is not in
  /// fixture mode: it has this Mac's own settings, and on a new install those are flat tabs.
  private func open(_ url: URL, with appURL: URL) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = launchArguments
    configuration.activates = true
    configuration.addsToRecentItems = false
    let opened = expectation(description: "Launch Services opened \(url.lastPathComponent)")
    NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) {
      _, error in
      XCTAssertNil(error, "Launch Services couldn't open \(url.lastPathComponent)")
      opened.fulfill()
    }
    wait(for: [opened], timeout: 30)
  }

  private func shows(_ app: XCUIApplication, _ marker: String) -> XCUIElement {
    app.textViews.matching(NSPredicate(format: "value CONTAINS %@", marker)).firstMatch
  }

  /// The standalone terminals, by their sidebar rows: a title-bar tab's identifier says it is one
  /// only in grouped tabs, and a cold open may show flat ones.
  private func standaloneTerminals(_ app: XCUIApplication) -> XCUIElementQuery {
    app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "sidebar.open.workroom.standalone:"))
  }

  private func poll(timeout: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
    return condition()
  }

  private func terminalShows(_ app: XCUIApplication, _ text: String) -> Bool {
    let surfaces = app.descendants(matching: .any).matching(identifier: "terminal.surface")
    return poll {
      surfaces.allElementsBoundByIndex.contains {
        (($0.value as? String) ?? "").contains(text)
      }
    }
  }

  /// Workroom launched by opening a file shows the file's text in a file tab, and a file opened
  /// into it after that does too.
  func testAFileThatLaunchesWorkroomOpensAndLoads() throws {
    let (app, appURL, _) = try prepareForColdOpen()

    open(try file("first.txt", marker: "FIRST_FROM_FINDER"), with: appURL)
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "Workroom didn't come up")
    XCTAssertTrue(
      shows(app, "FIRST_FROM_FINDER").waitForExistence(timeout: 30),
      "the file that launched Workroom never loaded in its tab")

    open(try file("second.txt", marker: "SECOND_FROM_FINDER"), with: appURL)
    XCTAssertTrue(
      shows(app, "SECOND_FROM_FINDER").waitForExistence(timeout: 20),
      "a file opened into the running app never loaded")
  }

  func testFolderOpensColdAndWarmAndWorkroomIsAnAlternateShellHandler() throws {
    let (app, appURL, id) = try prepareForColdOpen()
    let folder = try XCTUnwrap(folder)
    let shellTypes = try ["public.unix-executable", "com.apple.terminal.shell-script"].map {
      try XCTUnwrap(UTType($0))
    }
    let workspace = NSWorkspace.shared
    let defaults = (shellTypes + [.directory]).map { ($0, workspace.urlForApplication(toOpen: $0)) }

    for (index, name) in ["Cold folder", "Warm folder"].enumerated() {
      let directory = folder.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      open(directory, with: appURL)
      XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
      let terminals = standaloneTerminals(app)
      XCTAssertTrue(
        poll { terminals.count == index + 1 }, "a fresh standalone terminal for \(name)")
      // A Launch Services cold launch doesn't expose the fixture-only terminal.surface.
      // Check the actual focused shell's output as well as the folder shown in the status bar.
      let cwd = app.buttons["terminal.statusBar.cwd"].firstMatch
      XCTAssertTrue(poll { cwd.exists && cwd.label.hasSuffix("/\(name)") })
      let result = directory.appendingPathComponent("cwd-\(UUID().uuidString)")
      app.typeText(#"echo "WRDIR=${PWD##*/}" | tee \#(result.lastPathComponent)"#)
      app.typeText("\r")
      XCTAssertTrue(
        poll { (try? String(contentsOf: result, encoding: .utf8)) == "WRDIR=\(name)\n" },
        "the focused shell opened in \(name)")
    }

    // Mirror pickers that distinguish Shell from Editor, which NSWorkspace alone can't do.
    for type in shellTypes {
      let handlers =
        LSCopyAllRoleHandlersForContentType(type.identifier as CFString, .shell)?
        .takeRetainedValue() as? [String]
      XCTAssertTrue(handlers?.contains(id) == true, "\(id) must handle \(type.identifier) as Shell")
    }
    XCTAssertTrue(
      workspace.urlsForApplications(toOpen: .directory).contains {
        Bundle(url: $0)?.bundleIdentifier == id
      }, "\(id) must handle directories")
    for (type, original) in defaults {
      XCTAssertEqual(workspace.urlForApplication(toOpen: type), original, type.identifier)
    }
  }

  private func runPrompt(_ app: XCUIApplication, for executable: URL) -> XCUIElement {
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
    let prompt = app.dialogs.containing(
      .staticText, identifier: "Run this file in a terminal?"
    ).firstMatch
    XCTAssertTrue(prompt.waitForExistence(timeout: 20), "opening an executable should ask first")
    let path = executable.resolvingSymlinksInPath().path
    XCTAssertTrue(
      prompt.staticTexts.matching(
        NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", path, path)
      ).firstMatch.exists, "the prompt should show the full resolved path")
    XCTAssertTrue(prompt.buttons["Cancel"].exists)
    XCTAssertTrue(prompt.buttons["Run"].exists)
    return prompt
  }

  func testExecutableScriptNeedsApprovalRunsOnceAndIsNotRestored() throws {
    let (app, appURL, _) = try prepareForColdOpen()
    let folder = try XCTUnwrap(folder)
    let session = folder.appendingPathComponent("session.json")
    let marker = "WRRUN\(UUID().uuidString.prefix(8))"
    let result = folder.appendingPathComponent("\(marker).txt")
    // macOS refuses to execute scripts written by the sandboxed XCTest runner. Create
    // this local script as a user would, in a separate fixture terminal with no saved session.
    let script = folder.appendingPathComponent("it's $HOME; demo.command")
    app.launchArguments = launchArguments
    app.launch()
    open(folder, with: appURL)
    XCTAssertTrue(terminalShows(app, folder.lastPathComponent))
    app.typeText(
      #"[[ ${PWD##*/} = \#(folder.lastPathComponent) ]] && "#
        + #"f='it'\''s $HOME; demo.command' && printf '%s\n' '#!/bin/sh' "#
        + #"'pwd -P >> \#(result.lastPathComponent)' 'echo \#(marker)' > "$f" && chmod 700 "$f""#)
    app.typeText("\r")
    XCTAssertTrue(poll { FileManager.default.isExecutableFile(atPath: script.path) })
    app.terminate()
    launchArguments += ["-WorkroomUITestSessionFile", session.path]
    app.launchArguments = launchArguments
    app.launch()

    for useReturn in [false, true] {
      open(script, with: appURL)
      let prompt = runPrompt(app, for: script)
      XCTAssertTrue(prompt.buttons["Edit"].exists)
      if useReturn {
        app.typeKey(.return, modifierFlags: [])
      } else {
        prompt.buttons["Cancel"].click()
      }
      XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Cancel and Return both dismiss")
      XCTAssertFalse(standaloneTerminals(app).firstMatch.exists)
      XCTAssertFalse(shows(app, marker).exists)
      XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
    }

    open(script, with: appURL)
    runPrompt(app, for: script).buttons["Edit"].click()
    XCTAssertTrue(shows(app, marker).waitForExistence(timeout: 20), "Edit opens the script")
    XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
    let beforeRun = standaloneTerminals(app).count

    open(script, with: appURL)
    let run = runPrompt(app, for: script)
    XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
    run.buttons["Run"].click()
    XCTAssertTrue(terminalShows(app, marker), "the script's output stays in the terminal")
    XCTAssertEqual(
      standaloneTerminals(app).count, beforeRun + 1, "Run opened a standalone terminal")
    let once = folder.resolvingSymlinksInPath().path + "\n"
    XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), once)

    app.terminate()
    XCTAssertTrue(poll(timeout: 10) { FileManager.default.fileExists(atPath: session.path) })
    app.launchArguments = launchArguments
    app.launch()
    XCTAssertTrue(
      shows(app, marker).waitForExistence(timeout: 30),
      "the editor tab should come back, proving the saved session was restored")
    XCTAssertEqual(
      standaloneTerminals(app).count, beforeRun, "the program's terminal must not come back")
    XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), once, "no replay on relaunch")
  }

  func testShellNamesBeforeSpacesDoNotChangeTheApprovedCommand() throws {
    let (app, appURL, _) = try prepareForColdOpen()
    let folder = try XCTUnwrap(folder)
    app.launchArguments = launchArguments
    app.launch()
    open(folder, with: appURL)
    XCTAssertTrue(terminalShows(app, folder.lastPathComponent), "fixture shell in the test folder")
    // Create both fixtures before Run takes focus away from this shell.
    app.typeText(
      #"[[ ${PWD##*/} = \#(folder.lastPathComponent) ]] && for s in bash nu; do "#
        + #"f="$s scripts.command"; printf '%s\n' '#!/bin/sh' "pwd -P > $s.result" > "$f" "#
        + #"&& chmod 700 "$f"; done"#)
    app.typeText("\r")
    for shell in ["bash", "nu"] {
      let script = folder.appendingPathComponent("\(shell) scripts.command")
      XCTAssertTrue(
        poll { FileManager.default.isExecutableFile(atPath: script.path) }, "created \(script.path)"
      )
      open(script, with: appURL)
      runPrompt(app, for: script).buttons["Run"].click()
      let result = folder.appendingPathComponent("\(shell).result")
      let expected = folder.resolvingSymlinksInPath().path + "\n"
      XCTAssertTrue(
        poll { (try? String(contentsOf: result, encoding: .utf8)) == expected },
        "\(script.lastPathComponent) ran from the approved folder")
    }
  }

  func testBinaryAsksBeforeRunningWithoutOfferingEdit() throws {
    let (app, appURL, _) = try prepareForColdOpen()
    let binary = URL(fileURLWithPath: "/usr/bin/true")
    open(binary, with: appURL)
    let prompt = runPrompt(app, for: binary)
    XCTAssertFalse(prompt.buttons["Edit"].exists)
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Escape should cancel")
    XCTAssertFalse(standaloneTerminals(app).firstMatch.exists)
  }
}
