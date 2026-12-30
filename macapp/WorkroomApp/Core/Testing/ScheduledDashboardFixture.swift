#if DEBUG
  import Combine
  import Foundation
  import Observation

  extension UITestFixture {
    @MainActor static let scheduledDashboard: ScheduledDashboardFixture? = {
      let arguments = CommandLine.arguments
      guard fixtureFlag, let index = arguments.firstIndex(of: "-WorkroomUITestScheduledDashboard"),
        arguments.dropFirst(index + 1).first == "1",
        usageCodingAgentTitle == nil, usageSnapshot == nil
      else { return nil }
      return ScheduledDashboardFixture()
    }()
  }

  /// Drive the monitor's actual alarms without racing XCUITest against a timer. Start four minutes
  /// behind the view clock so both the initial reading and the three-minute retry are in the past.
  @MainActor
  @Observable
  final class ScheduledDashboardFixture {
    private var now = Date().addingTimeInterval(-240)
    private var alarms: [UUID: (Date, @MainActor () -> Void)] = [:]
    private let failure = AsyncStream<Void>.makeStream()
    private(set) var requests = 0
    var paused: Bool { alarms.isEmpty }

    func monitor() -> CodingAgentUsageMonitor {
      let source = DashboardSource(
        mode: .cached, filtering: .entry,
        stableIDs: [.init(provider: "codex", account: "fixture:blue")],
        schedule: schedule, failure: { _ in .init(reason: .offline) }, read: read)
      return CodingAgentUsageMonitor(now: { self.now }, dashboardSource: source)
    }

    private func schedule(after delay: TimeInterval, fire: @escaping @MainActor () -> Void)
      -> AnyCancellable
    {
      let id = UUID()
      alarms[id] = (now.addingTimeInterval(delay), fire)
      return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    func advance() {
      guard let alarm = alarms.values.min(by: { $0.0 < $1.0 }) else {
        now.addTimeInterval(60)
        return
      }
      now = alarm.0
      alarm.1()
    }

    func failRequest() {
      failure.continuation.yield(())
    }

    private func read(_ request: DashboardSource.Request) async -> CodexBarDashboard? {
      requests += 1
      if request.manual {
        var iterator = failure.stream.makeAsyncIterator()
        _ = await iterator.next()
        return nil
      }
      let date = now.ISO8601Format()
      let json = """
        {"schemaVersion":1,"generatedAt":"\(date)","host":{"codexBarVersion":"0.88.0"},
         "providers":[{"id":"codex","name":"Codex","enabled":true,"accounts":[
           {"id":"fixture:blue","active":true,"updatedAt":"\(date)",
            "windows":[{"kind":"session","usedPercent":\(requests == 1 ? 27 : 64)}]}]}]}
        """
      return try? CodexBarDashboard.decode(Data(json.utf8))
    }
  }
#endif
