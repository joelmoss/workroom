import CryptoKit
import Darwin
import Defaults
import Foundation

/// Which login a linked Codex folder holds, as one-way hashes (ADR 0093). Compare them only.
/// Never keep, log or show a token, an account ID or the file's contents.
struct CodexLogin: Codable, Equatable, Sendable {
  /// The ChatGPT user and workspace. A token refresh or another sign-in to the same account keeps
  /// it. Empty when the folder has no login file: signed out, or the login is in the keychain.
  let account: String
  /// One completed sign-in to that account. Codex keeps its ID when it refreshes tokens. Older
  /// versions have none, so this then only distinguishes accounts.
  let signIn: String

  static let noFile = Self(account: "", signIn: "")

  private struct File: Decodable {
    struct Tokens: Decodable {
      let idToken: String?
      let accountId: String?
      let loginOwnerId: String?
    }
    let authMode: String?
    let tokens: Tokens?
  }

  private struct Claims: Decodable {
    struct Auth: Decodable {
      let chatgptUserId: String?
      let userId: String?
      let chatgptAccountId: String?
    }
    let auth: Auth?

    private enum CodingKeys: String, CodingKey { case auth = "https://api.openai.com/auth" }
  }

  private static func decode<Value: Decodable>(_ data: Data) -> Value? {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try? decoder.decode(Value.self, from: data)
  }

  /// Nil when the file exists but can't be read or identifies nobody, which proves nothing.
  init?(_ data: Data) {
    guard let file: File = Self.decode(data) else { return nil }
    let mode = file.authMode?.lowercased() ?? (file.tokens == nil ? "apikey" : "chatgpt")
    guard mode.hasPrefix("chatgpt") else {
      // An API key, or a sign-in method that names no account here. Only the method is compared.
      account = Self.hash(["mode", mode])
      signIn = account
      return
    }
    let claims = file.tokens?.idToken.flatMap(Self.claims)
    let user = claims?.chatgptUserId ?? claims?.userId ?? ""
    let workspace = file.tokens?.accountId ?? claims?.chatgptAccountId ?? ""
    guard !user.isEmpty || !workspace.isEmpty else { return nil }
    account = Self.hash(["chatgpt", user, workspace])
    signIn = Self.hash([account, file.tokens?.loginOwnerId ?? ""])
  }

  private init(account: String, signIn: String) {
    self.account = account
    self.signIn = signIn
  }

  /// Follows a symlinked login file, but never waits on a pipe or reads an unbounded file.
  static func read(folder: String) -> Self? {
    let descriptor = open(folder + "/auth.json", O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return errno == ENOENT ? noFile : nil }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    let limit = 1024 * 1024
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
      let data = try? handle.read(upToCount: limit)
    else { return nil }
    return Self(data)
  }

  private static func claims(_ token: String) -> Claims.Auth? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var payload = parts[1].replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    let decoded: Claims? = Data(base64Encoded: payload).flatMap(Self.decode)
    return decoded?.auth
  }

  private static func hash(_ parts: [String]) -> String {
    let digest = SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

/// The Codex command running in a pane: where it runs, and the login its folder held as it started.
struct CodexRun: Equatable {
  let pane: UUID
  /// Nil until read, when the folder wasn't linked yet, or when Workroom didn't see it start.
  let login: CodexLogin?
}

/// The login each running Codex session started with, for a session that outlives the app.
struct CodexSessionLogins: Codable, Equatable, Sendable, Defaults.Serializable {
  private struct Entry: Codable, Equatable {
    let session: UUID
    let login: CodexLogin
  }

  private static let limit = 200
  private var entries: [Entry] = []

  subscript(session: UUID) -> CodexLogin? {
    get { entries.last { $0.session == session }?.login }
    set {
      entries.removeAll { $0.session == session }
      if let newValue { entries.append(Entry(session: session, login: newValue)) }
      entries.removeFirst(max(0, entries.count - Self.limit))
    }
  }
}
