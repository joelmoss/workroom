import DaemonConnection
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

/// The scaffold for the file tab buffer's tests (#896): `FileDocuments` over the app's file router
/// and the real daemon, against a temp git repository, on this Mac and with the daemon standing in
/// as a host.
///
/// For `FileDocumentsIntegrationTests`, `FileDocumentsAutoSaveTests`, `FileDocumentsDiskTests` and
/// `FileDocumentsBackupTests`, which are split so they run on separate parallel workers: as one
/// class they held every full run open alone for its last 14 to 27 seconds.
@MainActor
class FileDocumentsTestCase: DaemonFileIntegrationTestCase {
  /// How a test reaches the file: through the local router, or as a remote host's workroom.
  enum Route { case local, host }

  /// A repository holding `files`, and a `FileDocuments` whose router reaches it by `route`.
  func documents(
    _ files: [String: Data], route: Route, backups: FileBackupStore? = nil,
    writeGate: AsyncStream<Void>? = nil
  ) async throws -> (FileDocuments, URL, RepositoryLocation?) {
    func made(_ router: RepositoryRouter) -> FileDocuments {
      FileDocuments(router: router, backups: backups, backupInterval: .milliseconds(100))
    }
    let root = try gitRepo()
    for (path, data) in files {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    }
    let connection = try await startDaemon()
    switch route {
    case .local:
      let router = RepositoryRouter(
        localFiles: { try connection.files(context: $0) },
        localFileWriter: { context in
          if let writeGate { for await _ in writeGate {} }
          return try XCTUnwrap(connection.files(context: context) as? FileWriting)
        })
      return (made(router), root, nil)
    case .host:
      let hostID = UUID()
      let manager = HostConnectionManager()
      let remote = try await DaemonClient.connect(
        host: .remote(hostID), socketPath: daemons.last!.socketPath)
      connections.append(remote)
      _ = try await manager.connect(host: .remote(hostID)) { remote }
      let router = RepositoryRouter(connections: manager)
      let location = try RepositoryLocation.remote(host: hostID, path: root.path)
      try router.register(.init(location: location, sharedLocation: location))
      return (made(router), root, location)
    }
  }

  /// The shipped daemon, and a local connection to it: `connect()`'s, on the main actor.
  func startDaemon() async throws -> DaemonClient {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let connection = try await DaemonClient.connect(host: .local, socketPath: daemon.socketPath)
    connections.append(connection)
    return connection
  }

  func key(_ path: String, _ root: URL, _ location: RepositoryLocation?)
    -> FileDocuments.Key
  {
    FileDocuments.Key(directory: root.path, path: path, location: location)
  }

  func open(
    _ path: String, _ documents: FileDocuments, _ root: URL, _ location: RepositoryLocation?
  ) async -> FileDocument {
    let document = documents.document(for: key(path, root, location))
    await document.read()
    return document
  }

  func saved(_ document: FileDocument, overwriting: String? = nil) async {
    await document.save(overwriting: overwriting)?.value
  }

  func waitUntil(_ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
  }

  func write(_ text: String, to path: String, in root: URL) throws {
    try Data(text.utf8).write(to: root.appendingPathComponent(path))
  }

  func disk(_ path: String, in root: URL) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
  }

  /// A view on a document, as `FileTextView` makes one: it shows the text, joins the buffer and
  /// hands its edits back.
  final class View: @MainActor TextViewDelegate, FileDocumentView {
    let textView: TextView
    let document: FileDocument

    init(_ document: FileDocument) {
      self.document = document
      textView = TextView(string: "")
      textView.delegate = self
      textView.setText(document.text as String)
      document.attach(textView, listener: self)
    }

    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      document.didEdit(in: range, with: string, from: textView)
    }

    func documentDidReplaceText(_ document: FileDocument) {
      textView.setText(document.text as String)
    }

    var onSyntaxChange: ((FileDocument) -> Void)?
    func documentDidChangeSyntax(_ document: FileDocument) { onSyntaxChange?(document) }
  }
}
