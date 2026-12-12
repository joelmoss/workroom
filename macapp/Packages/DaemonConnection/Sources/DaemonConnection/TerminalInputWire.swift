import Foundation

// `events.subscribe` on `Service::TerminalApi` (ADR 0079), as the app reads it: `session.input`,
// the event `terminal.send` tells before it types into a session (#689), so the app can mark who
// is typing into a pane (#696); what `workroom new` and `workroom close` ask of the app (#693), a
// `session.created` with `opened` and a `session.ended` with `closed`; and each session's label,
// its tabs' name, from the snapshot and `session.labelled` (#694), with the `session.label` the
// app sends when a tab is renamed. The daemon's side is
// `vcs/crates/workroomd/src/terminal/api/events.rs` and `api/lifecycle.rs`.

/// What `workroom new` asked the app to show (#693): a `session.created`'s `opened`, with the
/// session's own fields the app needs to show it.
public struct TerminalOpenRequest: Sendable, Equatable {
  /// Where a split goes, beside the pane that asked.
  public enum Split: String, Sendable, Equatable {
    case right
    case down
  }

  /// The new session.
  public let session: UUID
  /// The session that asked for it, nil from no pane.
  public let by: UUID?
  /// The split asked for, nil for a tab.
  public let split: Split?
  /// The Mac to show it, as its pane's attach named it; nil when no pane has the asking session,
  /// and every Mac lists it as detached.
  public let hostname: String?
  /// What the session is tagged with (its scope's id), nil for none.
  public let workroom: String?
  /// Its label, the tab's name, nil for none.
  public let label: String?
  /// Whether it is a run session (`workroom new --run`).
  public let run: Bool

  public init(
    session: UUID, by: UUID?, split: Split?, hostname: String?, workroom: String?,
    label: String?, run: Bool
  ) {
    self.session = session
    self.by = by
    self.split = split
    self.hostname = hostname
    self.workroom = workroom
    self.label = label
    self.run = run
  }
}

/// What `workroom open` asked the app to open (#906): a `file.opened` event. The daemon's side is
/// `vcs/crates/workroomd/src/terminal/api/file.rs`; the contract is `docs/designs/open-by-path.md`.
public struct FileOpenRequest: Sendable, Equatable {
  /// The request's id, which the app's `file.report` names.
  public let request: String
  /// The file, an absolute path on the daemon's machine.
  public let path: String
  public let line: Int?
  public let column: Int?
  /// A split beside the asking pane, nil for a tab.
  public let split: TerminalOpenRequest.Split?
  /// Whether `workroom open --wait` waits for the file's tabs to close.
  public let wait: Bool
  /// The path doesn't exist yet: its first save creates it.
  public let newFile: Bool
  /// The session that asked, nil from no pane.
  public let by: UUID?
  /// The asking session's scope id, nil for none.
  public let workroom: String?
  /// The Mac to open it; every other Mac leaves it.
  public let hostname: String?
  /// The app on that Mac to open it (the bundle id it subscribed with); every other app leaves it.
  /// Nil when the daemon names none, which every app on the Mac takes as its own.
  public let app: String?
  /// Where the file really is, a link at its name followed; nil for a new file, or from a daemon
  /// that doesn't say. `path` keeps the name it was given.
  public let real: String?

  public init(
    request: String, path: String, line: Int?, column: Int?, split: TerminalOpenRequest.Split?,
    wait: Bool, newFile: Bool, by: UUID?, workroom: String?, hostname: String?,
    app: String? = nil, real: String? = nil
  ) {
    self.app = app
    self.real = real
    self.request = request
    self.path = path
    self.line = line
    self.column = column
    self.split = split
    self.wait = wait
    self.newFile = newFile
    self.by = by
    self.workroom = workroom
    self.hostname = hostname
  }
}

/// What the app tells the daemon of a `workroom open` (`file.report`, #906).
public enum FileOpenReport: Sendable, Equatable {
  /// A new tab shows the file, in the target whose scope id is `workroom` (nil for none).
  case opened(workroom: String?)
  /// A tab already showing it was focused.
  case focused(workroom: String?)
  /// No tab shows its buffer now, in any window; `saved` when it was saved while open.
  case closed(saved: Bool)
  /// It couldn't be opened: `kind` is `NoTarget`, `NotFound` or `InternalError`.
  case failed(kind: String, message: String)

  /// The `file.report` request for `request`.
  public func request(_ request: String) -> Data {
    var params: [String: Any] = ["request": request]
    switch self {
    case .opened(let workroom):
      params["state"] = "opened"
      params["workroom"] = workroom ?? NSNull()
    case .focused(let workroom):
      params["state"] = "focused"
      params["workroom"] = workroom ?? NSNull()
    case .closed(let saved):
      params["state"] = "closed"
      params["saved"] = saved
    case .failed(let kind, let message):
      params["state"] = "failed"
      params["error"] = ["kind": kind, "message": message]
    }
    let body: [String: Any] = ["method": "file.report", "params": params]
    return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
  }
}

/// What the app hears of the terminal API's events.
public enum TerminalInputEvent: Sendable, Equatable {
  /// `sender` is typing into `session`: the session the send came from, or nil for a send from no
  /// pane (a script outside Workroom).
  case input(session: UUID, sender: UUID?)
  /// `workroom new` made a session and asks the app to show it (#693).
  case opened(TerminalOpenRequest)
  /// `workroom close` ended `session`: the app closes its tab or split (#693).
  case closed(session: UUID)
  /// `session` was given another label, its tabs' name, or none (`session.labelled`, #694): by
  /// `session.label`, which a tab renamed on any Mac sends too.
  case labelled(session: UUID, label: String?)
  /// `session`'s label as a snapshot gives it (its `session` event), when the subscription starts
  /// or after it fell behind (#694): what a Mac that wasn't listening catches up from.
  case listed(session: UUID, label: String?)
  /// `workroom open` asks the app to open a file (#906).
  case fileOpened(FileOpenRequest)
  /// The connection ended. Never on the wire: delivered once by the connection itself, as
  /// `ProgramStatusEvent.lost` is, so the subscriber knows to subscribe again on the next one.
  case lost

  /// One reply of the subscription's stream, `{"revision", "result" | "error", "more"}`.
  public enum Reply: Sendable, Equatable {
    /// An event: `event` is nil for one the app does not read (`snapshot-complete`, `place`, any
    /// other type, or one a newer daemon adds).
    case event(TerminalInputEvent?, more: Bool)
    /// The daemon refused the subscription, with its error's `kind` and `message`. Ends the stream.
    case refused(kind: String, message: String)
  }

  /// Reads one reply. Throws only for a payload that is no reply at all.
  public static func decode(reply payload: Data) throws -> Reply {
    let wire = try JSONDecoder().decode(Wire.self, from: payload)
    if let error = wire.error {
      return .refused(kind: error.kind ?? "", message: error.message ?? "")
    }
    guard let result = wire.result else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "no result"))
    }
    return .event(result.input, more: wire.more ?? false)
  }

  /// The subscribe request: every session's typing, creations, ends and labels, whatever scope the
  /// daemon finds the app's process in (a Dev app started from a pane descends from that pane's
  /// shell), and no `since`, so nothing typed, opened or closed before the app subscribed is
  /// replayed as happening now; the snapshot that starts it says each session's label as it is.
  /// A daemon that knows one of the types refuses the whole of it as bad input; the connection
  /// then asks it which it knows (`describeEventsRequest`) and subscribes to those
  /// (`subscribeRequest(types:)`), so a daemon from before `session.labelled` (#694) still tells
  /// its typing, `new` and `close`.
  public static let subscribeRequest = subscribeRequest(types: subscribedTypes)

  /// Every event type the app reads, in the order it asks for them.
  public static let subscribedTypes = [
    "session.input", "session.created", "session.ended", "session.labelled",
  ]

  /// Every event type the app reads when it names its Mac (`hostname`): `subscribedTypes`, and
  /// `file.opened`.
  public static func subscribedTypes(hostname: String?) -> [String] {
    hostname == nil ? subscribedTypes : subscribedTypes + [fileOpenedType]
  }

  /// `workroom open`'s event (#906), which only an app that names its Mac listens for.
  public static let fileOpenedType = "file.opened"

  /// The subscribe request for `types` alone, as `subscribeRequest` asks for them all. With
  /// `file.opened` among them it names this Mac (`hostname`) and this app on it (`app`, its
  /// bundle id), which makes the app one the daemon asks to open files: a daemon that knows the
  /// type knows the fields.
  public static func subscribeRequest(
    types: [String], hostname: String? = nil, app: String? = nil
  ) -> Data {
    struct Params: Encodable {
      let all = true
      let types: [String]
      let hostname: String?
      let app: String?
    }
    struct Request: Encodable {
      let method = "events.subscribe"
      let params: Params
    }
    let listening = types.contains(fileOpenedType) && hostname != nil
    let params = Params(
      types: types, hostname: listening ? hostname : nil, app: listening ? app : nil)
    // Encoding strings can't fail.
    return (try? JSONEncoder().encode(Request(params: params))) ?? Data()
  }

  /// `api.describe` for `events.subscribe`: what its `types` may name on the daemon asked.
  public static let describeEventsRequest = Data(
    #"{"method":"api.describe","params":{"method":"events.subscribe"}}"#.utf8)

  /// The event types `events.subscribe` takes, from `describeEventsRequest`'s reply: its input
  /// schema's `types` enum. Nil for a reply that doesn't say, or is refused.
  public static func eventTypes(described payload: Data) -> [String]? {
    struct Wire: Decodable {
      struct Result: Decodable { let methods: [Method]? }
      struct Method: Decodable {
        let name: String?
        let input: Schema?
      }
      struct Schema: Decodable { let properties: Properties? }
      struct Properties: Decodable { let types: Types? }
      struct Types: Decodable { let items: Items? }
      struct Items: Decodable {
        let `enum`: [String]?
      }
      let result: Result?
    }
    let wire = try? JSONDecoder().decode(Wire.self, from: payload)
    return wire?.result?.methods?.first { $0.name == "events.subscribe" }?.input?.properties?
      .types?.items?.enum
  }

  /// The request that labels `session` (`session.label`, #694): its tab was renamed, to `label`,
  /// or its name cleared with nil. By the session's full id, which only it matches.
  public static func labelRequest(session: UUID, label: String?) -> Data {
    struct Params: Encodable {
      let target: String
      let label: String?

      func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(target, forKey: .target)
        // Null, not left out: `session.label` needs `label`, and null clears it.
        try container.encode(label, forKey: .label)
      }

      enum CodingKeys: String, CodingKey { case target, label }
    }
    struct Request: Encodable {
      let method = "session.label"
      let params: Params
    }
    let request = Request(
      params: Params(target: session.uuidString.lowercased(), label: label))
    // Encoding two strings can't fail.
    return (try? JSONEncoder().encode(request)) ?? Data()
  }

  /// The request that ends this connection's subscription on `stream` on the daemon
  /// (`events.unsubscribe`, #696).
  public static func unsubscribeRequest(stream: UInt32) -> Data {
    Data(#"{"method":"events.unsubscribe","params":{"stream":\#(stream)}}"#.utf8)
  }

  private struct Wire: Decodable {
    let result: Event?
    let error: Failure?
    let more: Bool?
  }

  private struct Failure: Decodable {
    let kind: String?
    let message: String?
  }

  private struct Event: Decodable {
    let event: String?
    let session: String?
    let sender: String?
    let scope: Scope?
    let label: String?
    let run: Bool?
    let opened: Opened?
    let closed: Bool?
    // `file.opened` (#906).
    let request: String?
    let path: String?
    let real: String?
    let line: Int?
    let column: Int?
    let split: String?
    let wait: Bool?
    let newFile: Bool?
    let by: String?
    let workroom: String?
    let hostname: String?
    let app: String?

    enum CodingKeys: String, CodingKey {
      case event, session, sender, scope, label, run, opened, closed, request, path, line, column
      case split, wait, by, workroom, hostname, app, real
      case newFile = "new_file"
    }

    struct Scope: Decodable {
      let id: String?
    }

    /// A `file.opened`, which names no session of its own.
    var fileOpened: TerminalInputEvent? {
      guard let request, let path, path.hasPrefix("/") else { return nil }
      return .fileOpened(
        FileOpenRequest(
          request: request, path: path, line: line, column: column,
          split: split.flatMap(TerminalOpenRequest.Split.init(rawValue:)), wait: wait ?? false,
          newFile: newFile ?? false, by: by.flatMap(UUID.init(uuidString:)), workroom: workroom,
          hostname: hostname, app: app, real: real?.hasPrefix("/") == true ? real : nil))
    }

    struct Opened: Decodable {
      let by: String?
      let split: String?
      let hostname: String?
    }

    var input: TerminalInputEvent? {
      if event == TerminalInputEvent.fileOpenedType { return fileOpened }
      guard let session = session.flatMap(UUID.init(uuidString:)) else { return nil }
      switch event {
      case "session.input":
        return .input(session: session, sender: sender.flatMap(UUID.init(uuidString:)))
      // Only a session `workroom new` made: the app's own say nothing of `opened`.
      case "session.created":
        guard let opened else { return nil }
        return .opened(
          TerminalOpenRequest(
            session: session, by: opened.by.flatMap(UUID.init(uuidString:)),
            split: opened.split.flatMap(TerminalOpenRequest.Split.init(rawValue:)),
            hostname: opened.hostname, workroom: scope?.id, label: label, run: run ?? false))
      // Only a session `workroom close` ended: one whose shell exited keeps its pane.
      case "session.ended" where closed == true:
        return .closed(session: session)
      case "session.labelled":
        return .labelled(session: session, label: label)
      case "session":
        return .listed(session: session, label: label)
      default:
        return nil
      }
    }
  }
}

/// How a `session.label` went (#694).
public enum TerminalLabelOutcome: Sendable, Equatable {
  /// Labelled; `changed` is false when the session had that label already, and nothing was told.
  case labelled(changed: Bool)
  /// Refused, with its error's `kind` and `message`: `TargetNotFound` once the session has gone,
  /// `Busy` while the daemon is being handed off.
  case refused(kind: String, message: String)
  /// The daemon has no `session.label`: it predates the terminal API, or the method (which it
  /// refuses as `InvalidRequest`, a request this app builds being well-formed).
  case unsupported

  /// Reads `session.label`'s reply. Throws only for a payload that is no reply at all.
  public static func decode(reply payload: Data) throws -> TerminalLabelOutcome {
    struct Wire: Decodable {
      struct Result: Decodable { let changed: Bool? }
      struct Failure: Decodable {
        let kind: String?
        let message: String?
      }
      let result: Result?
      let error: Failure?
    }
    let wire = try JSONDecoder().decode(Wire.self, from: payload)
    if let error = wire.error {
      if error.kind == "InvalidRequest" { return .unsupported }
      return .refused(kind: error.kind ?? "", message: error.message ?? "")
    }
    guard let result = wire.result else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "no result"))
    }
    return .labelled(changed: result.changed ?? true)
  }
}

/// A live subscription to who types where: `end()` ends it, here and on the daemon, which frees
/// its place there (a connection holds 8). Its subscriber ends it when it stops listening (its
/// task cancelled, or its host forgotten); otherwise it lasts as long as the connection.
public struct TerminalInputSubscription: Sendable, Equatable {
  /// The stream it was asked on, which names it to `events.unsubscribe`.
  public let stream: UInt32
  private let ending: @Sendable () -> Void

  public init(stream: UInt32, end: @escaping @Sendable () -> Void) {
    self.stream = stream
    ending = end
  }

  public func end() { ending() }

  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.stream == rhs.stream }
}

/// How a subscription to the terminal API's events ended.
public enum TerminalInputAvailability: Sendable, Equatable {
  /// Subscribed: live events follow on the handler until the subscription ends.
  case available(TerminalInputSubscription)
  /// The daemon refused it, with its error's message (`Busy` past its subscription limits).
  case refused(String)
  /// The daemon has no typing to tell: it predates the terminal API, or `session.input`.
  case unsupported
}
