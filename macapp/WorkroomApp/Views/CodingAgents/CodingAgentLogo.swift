import SwiftUI
import WorkroomDomain

/// The agent's brand logo, or its name when no logo is bundled — `ToolLogoRegistry` only vends
/// entries whose imageset actually shipped, so this never renders a blank. No template-tinting
/// risk: neither agent imageset declares `template-rendering-intent`.
struct CodingAgentLogo: View {
  let backend: CodingAgent

  /// Resolve the bundled provider logos once per launch.
  private static let tools: [CodingAgent: RecognizedTool] = Dictionary(
    uniqueKeysWithValues: CodingAgent.allCases.compactMap { backend in
      ToolLogoRegistry.tool(forExecutableName: backend.executable).map { (backend, $0) }
    })

  var body: some View {
    if let tool = Self.tools[backend] {
      Image(ToolLogoRegistry.assetName(for: tool.id))
        .resizable()
        .aspectRatio(contentMode: .fit)
        .frame(width: 12, height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .accessibilityHidden(true)
    } else {
      Text(backend.displayName)
    }
  }
}
