import Foundation

// `terminal.send` on `Service::TerminalApi` (ADR 0079), as the app asks it: text typed into one
// session, then Return, with no tab attached (#754's "Replying in your own words"). The same path
// `workroom send --enter` takes; the daemon's side is `terminal/api/send.rs`.

/// How a `terminal.send` went.
public enum TerminalSendOutcome: Sendable, Equatable {
  /// Typed: `bytes` went to the session, a bracketed paste's markers included.
  case sent(bytes: Int)
  /// Refused, with its error's `kind` and `message`: `TargetNotFound` or `SessionEnded` once the
  /// session has gone, `Busy` during a hand-off, `TooLarge` past 1 MiB.
  case refused(kind: String, message: String)
  /// The daemon has no `terminal.send`: it predates the terminal API.
  case unsupported

  /// The request typing `text` into `session`, then Return when `enter`: by its full id, which
  /// only it matches.
  public static func request(session: UUID, text: String, enter: Bool) -> Data {
    struct Params: Encodable {
      let target: String
      let text: String
      let enter: Bool
    }
    struct Request: Encodable {
      let method = "terminal.send"
      let params: Params
    }
    let request = Request(
      params: Params(target: session.uuidString.lowercased(), text: text, enter: enter))
    // Encoding strings and a flag can't fail.
    return (try? JSONEncoder().encode(request)) ?? Data()
  }

  /// Reads `terminal.send`'s reply. Throws only for a payload that is no reply at all.
  public static func decode(reply payload: Data) throws -> TerminalSendOutcome {
    struct Wire: Decodable {
      struct Result: Decodable { let bytes: Int? }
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
    guard let result = wire.result else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "no result"))
    }
    return .sent(bytes: result.bytes ?? 0)
  }
}
