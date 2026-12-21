import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import WorkroomVCS
import XCTest

@testable import Workroom

/// An image file in a file tab (#1017): read-only, decoded off the main actor, never text.
@MainActor
final class FileDocumentImageTests: XCTestCase {
  static func png(width: Int, height: Int) -> Data {
    encode(.png, width: width, height: height)
  }

  static func encode(_ type: UTType, width: Int, height: Int) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(
      data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private func document(_ path: String = "shot.png") -> FileDocument {
    FileDocument(
      key: FileDocuments.Key(directory: "/tmp/r", path: path, location: nil), owner: nil)
  }

  func testAnImageDecodesReadOnlyWithNoText() async {
    let document = document()
    let prepared = await document.prepare(
      FileContents(data: Self.png(width: 3, height: 2), access: .writable))
    document.apply(prepared)
    XCTAssertEqual(document.image?.width, 3)
    XCTAssertEqual(document.image?.height, 2)
    XCTAssertEqual(document.status, .binary)
    XCTAssertFalse(document.isEditable)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(document.length, 0)
  }

  func testTwoPanesFitIndependentlyAndOnlyHiddenPixelsCanBeEvicted() throws {
    let documents = FileDocuments(byteBudget: 16)
    let key = FileDocuments.Key(directory: "/tmp/r", path: "shot.png", location: nil)
    let document = documents.document(for: key)
    document.apply(FileContents(data: Self.png(width: 100, height: 100), access: .writable))
    let a = UUID()
    let b = UUID()
    for tab in [a, b] {
      let canvas = ImageViewControls()
      canvas.load(imagePixels: CGSize(width: 100, height: 100))
      document.attachImage(in: tab, controls: canvas)
    }
    let left = try XCTUnwrap(document.imageControls[a])
    let right = try XCTUnwrap(document.imageControls[b])
    left.setViewport(CGSize(width: 50, height: 50), backingScale: 1)
    right.setViewport(CGSize(width: 25, height: 25), backingScale: 1)
    XCTAssertEqual(left.percent, 50)
    XCTAssertEqual(right.percent, 25)
    left.zoom(.actualSize)
    XCTAssertEqual(right.percent, 25)
    document.detachImage(in: a, controls: left)
    XCTAssertTrue(documents.existing(key) === document)
    document.detachImage(in: b, controls: right)
    XCTAssertNil(documents.existing(key))
  }

  func testAJPEGWithALongLeadingCommentIsNotLatin1Text() async {
    var jpeg = Self.encode(.jpeg, width: 4, height: 3)
    // A COM marker after the start of image. The segment length includes its two length bytes.
    var comment = Data([0xFF, 0xFE, 0x20, 0x03])
    comment.append(Data(repeating: 0x41, count: 8193))
    jpeg.insert(contentsOf: comment, at: 2)
    let document = document("no-extension")
    let prepared = await document.prepare(FileContents(data: jpeg, access: .writable))
    document.apply(prepared)
    XCTAssertEqual(document.image?.width, 4)
    XCTAssertEqual(document.image?.height, 3)
    XCTAssertEqual(document.length, 0)
    XCTAssertFalse(document.isEditable)
  }

  func testAnImageExtensionDoesNotOverrideTextDecoding() {
    let document = document("notes.jpg")
    document.apply(FileContents(data: Data("plain text".utf8), access: .writable))
    XCTAssertTrue(document.isEditable)
    XCTAssertEqual(document.text as String, "plain text")
    document.apply(FileContents(data: Data([0x63, 0x61, 0x66, 0xE9]), access: .writable))
    XCTAssertEqual(document.text as String, "café")
    XCTAssertEqual(document.access, .readOnly(.notUTF8))
    XCTAssertNil(document.image)
  }

  func testUndecodableBytesStayBinaryWithoutAnImage() {
    let document = document()
    document.apply(FileContents(data: Data([0, 1, 2]), access: .writable))
    XCTAssertEqual(document.status, .binary)
    XCTAssertNil(document.image)
  }

  func testAReadTakesTheNewImageAndDropsItForText() {
    let document = document()
    document.apply(FileContents(data: Self.png(width: 2, height: 2), access: .writable))
    document.apply(FileContents(data: Self.png(width: 5, height: 4), access: .writable))
    XCTAssertEqual(document.image?.width, 5)
    document.apply(FileContents(data: Data("now text\n".utf8), access: .writable))
    XCTAssertNil(document.image)
    XCTAssertEqual(document.status, .ready)
  }
}
