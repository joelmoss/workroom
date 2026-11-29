import Foundation

// `terminal.capture` on `Service::TerminalApi` (ADR 0079), as the app asks it: one session's
// visible screen as plain text, soft-wrapped lines joined, for the Agents panel's live preview
// (#764). The daemon's side is `terminal.capture` in `vcs/crates/workroomd/src/terminal/api.rs`.

/// One session's visible screen, as `terminal.capture` read it.
public struct TerminalScreenCapture: Sendable, Equatable {
  /// The rows, one line each, soft-wrapped lines joined, with no final newline.
  public let text: String
  /// A full-screen program has the alternate screen up.
  public let alternateScreen: Bool
  /// The pane's width and height, in cells.
  public let columns: Int
  public let rows: Int

  public init(text: String, alternateScreen: Bool = false, columns: Int = 0, rows: Int = 0) {
    self.text = text
    self.alternateScreen = alternateScreen
    self.columns = columns
    self.rows = rows
  }
}

/// How a `terminal.capture` went.
public enum TerminalCaptureOutcome: Sendable, Equatable {
  case captured(TerminalScreenCapture)
  /// Refused, with its error's `kind` and `message`: `TargetNotFound` or `SessionEnded` once the
  /// session has gone.
  case refused(kind: String, message: String)
  /// The daemon has no `terminal.capture`: it predates the terminal API.
  case unsupported

  /// The request for `session`'s visible screen: by its full id, which only it matches, with the
  /// pane's soft-wrapped lines joined so the preview can wrap them at its own width.
  public static func request(session: UUID) -> Data {
    struct Params: Encodable {
      let target: String
      let unwrap = true
    }
    struct Request: Encodable {
      let method = "terminal.capture"
      let params: Params
    }
    let request = Request(params: Params(target: session.uuidString.lowercased()))
    // Encoding a string and a flag can't fail.
    return (try? JSONEncoder().encode(request)) ?? Data()
  }

  /// Reads `terminal.capture`'s reply. Throws only for a payload that is no reply at all.
  public static func decode(reply payload: Data) throws -> TerminalCaptureOutcome {
    struct Wire: Decodable {
      struct Size: Decodable {
        let columns: Int?
        let rows: Int?
      }
      struct Result: Decodable {
        let text: String?
        let alternateScreen: Bool?
        let size: Size?

        enum CodingKeys: String, CodingKey {
          case text, size
          case alternateScreen = "alternate_screen"
        }
      }
      struct Failure: Decodable {
        let kind: String?
        let message: String?
      }
      let result: Result?
      let error: Failure?
    }
    let wire = try JSONDecoder().decode(Wire.self, from: payload)
    if let error = wire.error {
      return .refused(kind: error.kind ?? "", message: error.message ?? "")
    }
    guard let result = wire.result, let text = result.text else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "no result"))
    }
    return .captured(
      TerminalScreenCapture(
        text: text, alternateScreen: result.alternateScreen ?? false,
        columns: result.size?.columns ?? 0, rows: result.size?.rows ?? 0))
  }
}
