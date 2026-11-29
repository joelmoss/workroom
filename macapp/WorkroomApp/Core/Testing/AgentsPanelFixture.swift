import Foundation

// Debug only, as the rest of the fixture (`UITestFixture.swift`, ADR 0022).
#if DEBUG

  extension UITestFixture {
    /// The fixture agents' screens (`-WorkroomUITestAgents 1`), for the Agents panel's preview
    /// (#764) with no daemon: what each would show in its terminal, as `terminal.capture` reads it.
    /// The working one's moves on each read, so a look by eye sees it live.
    @MainActor
    final class AgentsScreens: AgentScreenCapturing {
      private var reads: [UUID: Int] = [:]

      func capture(_ session: AgentSession) async -> String? {
        let count = reads[session.id, default: 0]
        reads[session.id] = count + 1
        return Self.screen(for: session.id, read: count)
      }

      /// The screen `id` shows on its `read`th read; nil for a session the fixture doesn't know.
      nonisolated static func screen(for id: UUID, read: Int) -> String? {
        switch id {
        case AgentID.permission:
          return """
            ⏺ The login test waits on the session cookie before the redirect lands, so one run in
              five reads it too early. I've moved the wait onto the response instead.

            ⏺ Update(test/system/login_test.rb)
              ⎿  Updated test/system/login_test.rb with 3 additions and 1 removal

            ⏺ Now I'll run the suite to check it passes.

            ╭──────────────────────────────────────────────────────────────╮
            │ Bash command                                                 │
            │                                                              │
            │   npm test -- --watch=false                                  │
            │                                                              │
            │ Do you want to proceed?                                      │
            │ ❯ 1. Yes                                                     │
            │   2. Yes, and don't ask again for npm test commands          │
            │   3. No, and tell Claude what to do differently (esc)        │
            ╰──────────────────────────────────────────────────────────────╯
            """
        case AgentID.question:
          return """
            ⏺ The region column is empty on 1.2M rows. Each lookup is one indexed read, so the
              cost is in the writes.

            ╭──────────────────────────────────────────────────────────────╮
            │ Should the backfill run in batches of 500 or 1000?           │
            │                                                              │
            │ ❯ 1. 500   Slower, lighter on the database                   │
            │   2. 1000  Twice as fast                                     │
            ╰──────────────────────────────────────────────────────────────╯
            """
        case AgentID.working:
          let files = [
            "app/services/rate_limiter.rb", "app/services/backoff.rb",
            "test/services/rate_limiter_test.rb", "config/initializers/rack_attack.rb",
          ]
          let lines = (0...(read % 4)).map { "  ⎿  Read \(files[$0])" }
          return
            (["⏺ Explore(Find every caller of the backoff)"] + lines + [
              "", "⏺ Grep(waitForURL)", "  ⎿  Found 7 files", "",
              "✻ Thinking… (\(12 + read)s · esc to interrupt)",
            ]).joined(separator: "\n")
        case AgentID.failed:
          return """
            ⏺ Reading the reattach path in DaemonConnection.

            ⎿  API Error: 529 Overloaded. Retrying in 32 seconds… (attempt 10/10)
            ⎿  API Error: 529 Overloaded. Retrying failed after 10 attempts
            """
        case AgentID.finished:
          return """
            ⏺ Fixed the flaky SwitcherRail snapshot test: the card width was measured before the
              rail had its final size.

              3 files changed, tests pass.

            >
            """
        case AgentID.idle:
          return "╭─ OpenAI Codex ─╮\n│ model: gpt-5    │\n╰─────────────────╯\n\n▌ "
        case AgentID.ended:
          return "⏺ Spike notes written to docs/spikes/quic.md\n\n$ "
        default:
          return nil
        }
      }
    }
  }

#endif
