import AppKit
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomSystem

/// Which search Find in Workroom keeps (#904): one per target and the repository it searches.
/// Not the whole `GoToFileScope`: a terminal's title changes while a program runs or on a rename,
/// and its folder moves within one repository, none of which starts a new search.
struct FindInWorkroomKey: Hashable {
  let target: TargetID
  /// A terminal's folder is replaced by the repository holding it, once git has said which.
  let repository: GoToFileScope.Repository
}

@MainActor
final class FindInWorkroomPresenter: ObservableObject {
  static let shared = FindInWorkroomPresenter()
  static let width: CGFloat = 760

  struct Shown {
    weak var window: NSWindow?
    let model: FindInWorkroomModel
    let open: GoToFilePresenter.Open
  }

  @Published private(set) var shown: Shown?
  @Published private(set) var keysWithResults: Set<FindInWorkroomKey> = []
  private(set) var models: [FindInWorkroomKey: FindInWorkroomModel] = [:]
  private var recent: [FindInWorkroomKey] = []
  private var opening: Task<Void, Never>?
  private var stepping: Task<Void, Never>?
  private var stepKey: FindInWorkroomKey?
  private var directions: [Bool] = []
  private let dismissal = BoxDismissal()
  private let resolveContaining: @Sendable (String) async -> GitRepositoryProbe.Discovery
  private let makeModel: @MainActor (GoToFileScope) -> FindInWorkroomModel
  var boxFrame = CGRect.zero
  var model: FindInWorkroomModel? { shown?.model }

  init(
    resolveContaining: @escaping @Sendable (String) async -> GitRepositoryProbe.Discovery = {
      await ShellEnvironment.settled()
      return await GitRepositoryProbe().discoverRepository(containing: $0)
    },
    makeModel: @escaping @MainActor (GoToFileScope) -> FindInWorkroomModel = {
      FindInWorkroomModel(scope: $0)
    }
  ) {
    self.resolveContaining = resolveContaining
    self.makeModel = makeModel
  }

  func isShown(in window: NSWindow?) -> Bool {
    guard let window else { return false }
    return shown?.window === window
  }

  /// Whether Next and Previous Result have something to step through in `window`. A terminal's
  /// folder isn't resolved here: any search of its target counts, and stepping checks the
  /// repository.
  func hasResults(for window: NSWindow?) -> Bool {
    guard let scope = GoToFile.context(for: window)?.scope else { return false }
    return hasResults(for: scope)
  }

  func hasResults(for scope: GoToFileScope) -> Bool {
    if case .containing = scope.repository {
      return keysWithResults.contains { $0.target == scope.target.id }
    }
    return keysWithResults.contains(Self.key(scope))
  }

  private static func key(_ scope: GoToFileScope) -> FindInWorkroomKey {
    FindInWorkroomKey(target: scope.target.id, repository: scope.repository)
  }

  /// `scope` with a terminal's folder replaced by the repository holding it, as the inspector's
  /// own lookup gives it, so both find the same search. A folder git couldn't tell about stays a
  /// folder, for the model to try again.
  func resolved(_ scope: GoToFileScope) async -> GoToFileScope {
    guard case .containing(let folder) = scope.repository else { return scope }
    switch await resolveContaining(folder) {
    case .repository(let repository):
      return GoToFileScope(
        repository: .folder(repository.root), target: scope.target, root: repository.root)
    case .notARepository:
      return GoToFileScope(repository: .none, target: scope.target)
    case .unknown:
      return scope
    }
  }

  /// The search kept for `scope`, without resolving a terminal's folder: nil for one.
  func cachedModel(for scope: GoToFileScope) -> FindInWorkroomModel? {
    if case .containing = scope.repository { return nil }
    return models[Self.key(scope)]
  }

  private func remember(_ scope: GoToFileScope, replacingWith draft: FindInWorkroomModel? = nil)
    -> FindInWorkroomModel
  {
    let key = Self.key(scope)
    recent.removeAll { $0 == key }
    recent.append(key)
    if draft == nil, let model = models[key] { return model }
    keysWithResults.remove(key)
    if recent.count > 8 {
      let oldest = recent.removeFirst()
      models.removeValue(forKey: oldest)
      keysWithResults.remove(oldest)
    }
    let model = draft ?? makeModel(scope)
    model.onResultsChanged = { [weak self] available in
      if available {
        self?.keysWithResults.insert(key)
      } else {
        self?.keysWithResults.remove(key)
      }
    }
    models[key] = model
    return model
  }

  /// Open the box in `window` for `scope`, or close it there. `seed` gives the query to start
  /// with, if any, from the search it reopens.
  func toggle(
    in window: NSWindow, scope: GoToFileScope, seed: @escaping (FindInWorkroomModel) -> String?,
    open: @escaping GoToFilePresenter.Open
  ) {
    if isShown(in: window) { return close() }
    GoToFilePresenter.shared.close()
    close()
    boxFrame = .zero
    dismissal.begin(
      in: window, frame: { [weak self] in self?.boxFrame ?? .zero },
      close: { [weak self] in self?.close(restoringFocus: false) })
    guard case .containing = scope.repository else {
      let model = remember(scope)
      if let seed = seed(model) { model.seed(seed) }
      shown = Shown(window: window, model: model, open: open)
      model.start()
      return
    }
    // Give the field the keyboard before git answers. Otherwise quick typing goes to the shell.
    let draft = makeModel(scope)
    shown = Shown(window: window, model: draft, open: open)
    opening = Task { [weak self, weak window] in
      guard let resolved = await self?.resolved(scope), !Task.isCancelled, let self, let window
      else { return }
      opening = nil
      let edited =
        !draft.query.isEmpty || !draft.globsText.isEmpty || draft.caseSensitive
        || draft.wholeWord || draft.regex || draft.includeIgnored
      if edited {
        draft.bindRepository(resolved)
        if let saved = cachedModel(for: resolved) {
          if draft.globsText.isEmpty { draft.globsText = saved.globsText }
          if !draft.caseSensitive { draft.caseSensitive = saved.caseSensitive }
          if !draft.wholeWord { draft.wholeWord = saved.wholeWord }
          if !draft.regex { draft.regex = saved.regex }
          if !draft.includeIgnored { draft.includeIgnored = saved.includeIgnored }
          if draft.query.isEmpty {
            if let text = seed(saved) { draft.seed(text) } else { draft.query = saved.query }
          }
        }
      }
      let model = remember(resolved, replacingWith: edited ? draft : nil)
      if !edited, let seed = seed(model) { model.seed(seed) }
      shown = Shown(window: window, model: model, open: open)
      model.start()
    }
  }

  /// Open the next or previous result of the search kept for `scope`, without the box. Returns
  /// whether there may be one: a terminal's folder is resolved first, and beeps when its
  /// repository has none.
  @discardableResult
  func step(forward: Bool, scope: GoToFileScope, open: @escaping GoToFilePresenter.Open) -> Bool {
    let key = Self.key(scope)
    if stepKey == key {
      directions.append(forward)
      return true
    }
    cancelSteps()
    guard hasResults(for: scope) else { return false }
    guard case .containing = scope.repository else {
      return step(forward: forward, resolved: scope, open: open)
    }
    stepKey = key
    directions = [forward]
    stepping = Task { [weak self] in
      guard let resolved = await self?.resolved(scope), !Task.isCancelled, let self else { return }
      let requested = directions
      directions = []
      stepKey = nil
      stepping = nil
      for direction in requested {
        guard step(forward: direction, resolved: resolved, open: open) else {
          NSSound.beep()
          break
        }
      }
    }
    return true
  }

  private func step(
    forward: Bool, resolved scope: GoToFileScope, open: GoToFilePresenter.Open
  ) -> Bool {
    let key = Self.key(scope)
    guard keysWithResults.contains(key), let model = models[key], let result = model.step(forward)
    else { return false }
    open(result.path, model.fileRoot, result.reveal)
    return true
  }

  func open(rowID: Int) {
    guard let shown, let result = shown.model.open(rowID: rowID) else { return }
    close()
    shown.open(result.path, shown.model.fileRoot, result.reveal)
  }

  private func cancelSteps() {
    stepping?.cancel()
    stepping = nil
    directions = []
    stepKey = nil
  }

  func close(restoringFocus: Bool = true) {
    cancelSteps()
    opening?.cancel()
    opening = nil
    guard let shown else { return }
    self.shown = nil
    shown.model.stop()
    dismissal.end(window: shown.window, restoringFocus: restoringFocus)
  }

  /// ⌥⌘C, ⌥⌘W and ⌥⌘R switch the box's options while it is open in `window`. Read as a chord, so
  /// Caps Lock doesn't matter and a non-Latin layout uses its ⌘ layer, as menus do.
  func handleBoxKey(_ chord: KeyChord, in window: NSWindow?) -> Bool {
    guard isShown(in: window), let model, chord.modifiers == [.command, .option] else {
      return false
    }
    switch chord.character {
    case "c": model.caseSensitive.toggle()
    case "w": model.wholeWord.toggle()
    case "r": model.regex.toggle()
    default: return false
    }
    return true
  }
}

struct FindInWorkroomSlot: View {
  @ObservedObject private var presenter = FindInWorkroomPresenter.shared
  @State private var window: NSWindow?
  @State private var width = FindInWorkroomPresenter.width
  @State private var height: CGFloat?

  var body: some View {
    GeometryReader { proxy in
      if let shown = presenter.shown, let window, shown.window === window {
        FindInWorkroomBox(
          model: shown.model,
          available: CGSize(
            width: proxy.size.width, height: max(0, proxy.size.height - Spacing.m - Spacing.xxl)),
          width: $width, height: $height,
          onOpen: { presenter.open(rowID: $0) }, onClose: { presenter.close() },
          onFrame: { presenter.boxFrame = $0 }
        )
        .id(ObjectIdentifier(shown.model))
        .frame(maxWidth: width)
        .frame(maxWidth: .infinity)
        .padding(.top, Spacing.m)
      }
    }
    // GeometryReader fills the whole window. The AppKit bridge must never intercept a click
    // meant for the content below it, even while the box is closed.
    .background(WindowAccessor { window = $0 }.frame(width: 0, height: 0).allowsHitTesting(false))
  }
}
