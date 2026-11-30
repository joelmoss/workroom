import Foundation
import XCTest

@testable import WorkroomSystem

/// Value: protects=the app names this Mac without a network lookup, and with a name Railway and a
/// slug take as-is (#839); fails_when=the name comes from somewhere other than the local hostname
/// System Settings shows, such as `ProcessInfo.hostName` (a DNS/mDNS lookup that stalled the main
/// thread for 35 s and raised the Local Network prompt) or the free-text Computer Name (dots,
/// apostrophes and non-Latin text).
final class LocalHostNameTests: XCTestCase {

  func testTheNameIsTheLocalHostnameSystemSettingsShows() throws {
    let scutil = Process()
    scutil.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
    scutil.arguments = ["--get", "LocalHostName"]
    let output = Pipe()
    scutil.standardOutput = output
    try scutil.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    scutil.waitUntilExit()
    let expected = String(decoding: data, as: UTF8.self)
      .trimmingCharacters(in: .newlines)
    try XCTSkipIf(
      scutil.terminationStatus != 0 || expected.isEmpty, "this Mac has no local hostname set")

    XCTAssertEqual(LocalHostName.current, expected)
  }
}
