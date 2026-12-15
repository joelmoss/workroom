import DaemonConnection
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// What a LOCAL host does when its daemon fails. Native listing and reading are the fallback for a
/// transport-level failure of an idempotent request; a real answer from a healthy daemon is never
/// second-guessed; and a persistently absent daemon must not cost every call a spawn-and-handshake wait.
final class LocalFileFallbackTests: XCTestCase {
  private let location = try! RepositoryLocation.remote(host: UUID(), path: "/private/tmp")

  private var context: FileContext { FileContext(location: location, sharedLocation: nil) }

  /// A provider that answers, or fails, exactly as scripted.
  private struct Scripted: FileProviding {
    let context: FileContext
    var listing: Result<CommandResult, Error> = .success(
      CommandResult(stdout: "daemon", stderr: "", exitCode: 0, timedOut: false))
    var content: Result<Data, Error> = .success(Data("daemon".utf8))

    func list() async throws -> CommandResult { try listing.get() }
    func listIgnored() async throws -> CommandResult { try listing.get() }
    func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
      [FileDirectoryEntry(name: try listing.get().stdout, directory: false)]
    }
    func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
      try content.get()
    }
    func resolve(path: String) async throws -> String {
      String(decoding: try content.get(), as: UTF8.self)
    }
    func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
      -> FileWatchHandle?
    { nil }
  }

  private func native(_ text: String) -> Scripted {
    Scripted(
      context: context,
      listing: .success(CommandResult(stdout: text, stderr: "", exitCode: 0, timedOut: false)),
      content: .success(Data(text.utf8)))
  }

  func testEveryTransportFailureFallsBack() async throws {
    let failures: [HostConnectionError] = [
      .connectionLost, .notDispatched, .requestTimedOut, .staleGeneration, .mismatchedContext,
      .serviceUnavailable("Invalid file response"),
    ]
    for failure in failures {
      let files = LocalFallbackFileProvider(
        primary: Scripted(context: context, listing: .failure(failure), content: .failure(failure)),
        fallback: native("native"))
      let listing = try await files.list()
      XCTAssertEqual(listing.stdout, "native", "\(failure)")
      let data = try await files.read(path: "a", symlinks: .refuse, maxBytes: 1)
      XCTAssertEqual(data, Data("native".utf8), "\(failure)")
      let check = try await files.checkContents(
        path: "a", maxBytes: 100, knownSHA256: FileContents.sha256(of: data))
      XCTAssertEqual(check, .unchanged(mode: nil, access: .writable), "\(failure)")
      let configs = try await files.readConfigs(paths: [".editorconfig"])
      XCTAssertEqual(configs, [data], "\(failure)")
      let resolved = try await files.resolve(path: "a/../b")
      XCTAssertEqual(resolved, "native", "\(failure)")
    }
  }

  /// A healthy daemon's answer is the answer. Re-running these natively would either repeat the same
  /// verdict or, worse, override a refusal the daemon enforced on purpose.
  func testASemanticAnswerFromAHealthyDaemonIsNeverRetriedNatively() async {
    let answers: [Error] = [
      FileServiceError.refused("outside the repository root"), FileServiceError.tooLarge,
      FileServiceError.notFound("gone"), FileServiceError.listingTruncated,
      FileServiceError.failed("busy"), VCSError.lockContention,
      RepositoryRoutingError.registrationRequired,
    ]
    for answer in answers {
      let files = LocalFallbackFileProvider(
        primary: Scripted(context: context, listing: .failure(answer), content: .failure(answer)),
        fallback: native("native"))
      do {
        _ = try await files.list()
        XCTFail("\(answer) must propagate from list")
      } catch { XCTAssertEqual("\(error)", "\(answer)") }
      do {
        _ = try await files.read(path: "a", symlinks: .refuse, maxBytes: 1)
        XCTFail("\(answer) must propagate from read")
      } catch { XCTAssertEqual("\(error)", "\(answer)") }
      do {
        _ = try await files.resolve(path: "a/../b")
        XCTFail("\(answer) must propagate from resolve")
      } catch { XCTAssertEqual("\(error)", "\(answer)") }
    }
  }

  /// #901: a local daemon still running from before the ignored listing answers its methods as
  /// unknown, and the files are this Mac's, so they are listed natively. Any other answer stands.
  func testTheIgnoredListingAndFolderReadFallBackOnlyOnTransportOrAnUnknownMethod() async throws {
    let fallbacks: [Error] = [
      HostConnectionError.connectionLost,
      FileServiceError.failed(DaemonFileProvider.unknownMethod),
    ]
    for failure in fallbacks {
      let files = LocalFallbackFileProvider(
        primary: Scripted(context: context, listing: .failure(failure)),
        fallback: native("native"))
      let ignored = try await files.listIgnored()
      XCTAssertEqual(ignored.stdout, "native", "\(failure)")
      let entries = try await files.listDirectory(path: "node_modules")
      XCTAssertEqual(entries.map(\.name), ["native"], "\(failure)")
    }
    let truncated = LocalFallbackFileProvider(
      primary: Scripted(context: context, listing: .failure(FileServiceError.listingTruncated)),
      fallback: native("native"))
    do {
      _ = try await truncated.listDirectory(path: "node_modules")
      XCTFail("a healthy daemon's answer must propagate")
    } catch { XCTAssertEqual(error as? FileServiceError, .listingTruncated) }
  }

  func testAHealthyDaemonIsUsedAndCancellationPropagates() async throws {
    let healthy = LocalFallbackFileProvider(
      primary: Scripted(context: context), fallback: native("native"))
    let listing = try await healthy.list()
    XCTAssertEqual(listing.stdout, "daemon")

    let cancelled = LocalFallbackFileProvider(
      primary: Scripted(
        context: context, listing: .failure(CancellationError()),
        content: .failure(CancellationError())),
      fallback: native("native"))
    do {
      _ = try await cancelled.list()
      XCTFail("a cancelled request must not be retried")
    } catch { XCTAssertTrue(error is CancellationError) }
    do {
      _ = try await cancelled.readConfigs(paths: [".editorconfig"])
      XCTFail("cancellation must not look like missing rules or retry natively")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  /// A dead daemon must not cost every file call a spawn-and-handshake wait: after a failed
  /// acquisition, the FILE service fails fast for the cooldown (VCS reads and writes are unaffected —
  /// they never consult it).
  func testAFailedAcquisitionMakesFilesFailFastForTheCooldown() async throws {
    let attempts = Counter()
    let daemon = LocalDaemonVCS(
      manager: HostConnectionManager(),
      resolveSocketPath: {
        attempts.add()
        return "/private/tmp/definitely-not-a-socket-\(UUID().uuidString)"
      },
      binaryURL: { nil })
    let root = try await RepositoryLocation.local(NSTemporaryDirectory())
    let context = FileContext(location: root, sharedLocation: nil)

    do {
      _ = try await daemon.files(context: context)
      XCTFail("no daemon can be reached")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(.local)) }
    XCTAssertEqual(attempts.count, 1)

    let started = Date()
    do {
      _ = try await daemon.files(context: context)
      XCTFail("still no daemon")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(.local)) }
    XCTAssertEqual(attempts.count, 1, "inside the cooldown nothing is attempted")
    XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
  }
}
