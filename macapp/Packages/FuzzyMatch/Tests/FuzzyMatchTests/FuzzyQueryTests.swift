import FuzzyMatch
import XCTest

final class FuzzyQueryTests: XCTestCase {
  func testSpacesSplitTermsAndEmptyOnesAreDropped() {
    let query = FuzzyQuery("  app   store ")
    XCTAssertEqual(query.terms, ["app", "store"])
    XCTAssertFalse(query.isEmpty)
  }

  func testAllLowercaseIgnoresCaseAndOneCapitalMakesTheWholeQuerySensitive() {
    XCTAssertFalse(FuzzyQuery("app store").isCaseSensitive)
    XCTAssertTrue(FuzzyQuery("app Store").isCaseSensitive)
    XCTAssertTrue(FuzzyQuery("Ünï").isCaseSensitive)
    XCTAssertFalse(FuzzyQuery("ünï").isCaseSensitive)
  }

  func testATrailingLineIsStrippedAndReturned() {
    let query = FuzzyQuery("AppStore.swift:120")
    XCTAssertEqual(query.terms, ["AppStore.swift"])
    XCTAssertEqual(query.line, 120)
    XCTAssertNil(query.column)
  }

  func testATrailingLineAndColumnAreStrippedAndReturned() {
    let query = FuzzyQuery("store:12:5")
    XCTAssertEqual(query.terms, ["store"])
    XCTAssertEqual(query.line, 12)
    XCTAssertEqual(query.column, 5)
  }

  /// Typing `path:line:column` passes through `path:` and `path:line:`; the results stay put.
  func testATrailingColonBeingTypedIsDropped() {
    XCTAssertEqual(FuzzyQuery("store:"), FuzzyQuery("store"))
    let line = FuzzyQuery("store:12:")
    XCTAssertEqual(line.terms, ["store"])
    XCTAssertEqual(line.line, 12)
    XCTAssertNil(line.column)
  }

  func testOnlyTheTrailingSuffixCounts() {
    let inside = FuzzyQuery("a:b.swift")
    XCTAssertEqual(inside.terms, ["a:b.swift"])
    XCTAssertNil(inside.line)

    let three = FuzzyQuery("a:1:2:3")
    XCTAssertEqual(three.terms, ["a:1"])
    XCTAssertEqual(three.line, 2)
    XCTAssertEqual(three.column, 3)
  }

  func testABareLineHasNoTerms() {
    let query = FuzzyQuery(":42")
    XCTAssertTrue(query.isEmpty)
    XCTAssertEqual(query.line, 42)
    XCTAssertNil(query.column)
  }

  func testLineAndColumnAreKeptAsTypedWithoutClamping() {
    let query = FuzzyQuery("x:0:0")
    XCTAssertEqual(query.line, 0)
    XCTAssertEqual(query.column, 0)
  }

  func testANumberTooLargeForAnIntIsNotASuffix() {
    let query = FuzzyQuery("x:99999999999999999999")
    XCTAssertEqual(query.terms, ["x:99999999999999999999"])
    XCTAssertNil(query.line)
  }

  func testTrailingWhitespaceBeforeTheSuffixCheckIsIgnored() {
    let query = FuzzyQuery("store:7 ")
    XCTAssertEqual(query.terms, ["store"])
    XCTAssertEqual(query.line, 7)
  }

  func testAnEmptyQueryIsEmpty() {
    XCTAssertTrue(FuzzyQuery("").isEmpty)
    XCTAssertTrue(FuzzyQuery("   ").isEmpty)
  }
}
