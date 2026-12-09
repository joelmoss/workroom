import SwiftUI

/// A daemon restart's symbol (`DaemonRestart`): arrows turning while it runs, which become a green
/// checkmark when it restarted or a red cross when it didn't. With Reduce Motion on, a spinner
/// stands in for the turning arrows. Settings ▸ About ▸ Daemon's Restart row and the menu's
/// restart alert (`DaemonRestartSheet`) both show it.
struct DaemonRestartSymbol: View {
  enum Phase: Equatable { case working, done, failed }

  let phase: Phase
  var size: CGFloat = 13

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      if phase == .working && reduceMotion {
        ProgressView()
          .controlSize(size > 16 ? .regular : .small)
      } else if phase == .working {
        // Its own view: the rotation's angle would otherwise carry over to the result's symbol.
        Image(systemName: symbolName)
          .font(.system(size: size, weight: .medium))
          .foregroundStyle(color)
          .symbolEffect(.rotate, options: .repeat(.continuous))
          .transition(.opacity)
      } else {
        Image(systemName: symbolName)
          .font(.system(size: size, weight: .medium))
          .foregroundStyle(color)
          .contentTransition(.symbolEffect(.replace))
          .transition(
            reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
      }
    }
    .frame(width: size + 6, height: size + 6)
    .animation(.smooth(duration: 0.35), value: phase)
    .help(label)
    .accessibilityElement()
    .accessibilityLabel(label)
  }

  private var symbolName: String {
    switch phase {
    case .working: "arrow.triangle.2.circlepath"
    case .done: "checkmark.circle.fill"
    case .failed: "xmark.circle.fill"
    }
  }

  private var color: Color {
    switch phase {
    case .working: .secondary
    case .done: Color(nsColor: .systemGreen)
    case .failed: Color(nsColor: .systemRed)
    }
  }

  private var label: String {
    switch phase {
    case .working: "Restarting the daemon"
    case .done: "The daemon restarted"
    case .failed: "The daemon didn't restart"
    }
  }
}
