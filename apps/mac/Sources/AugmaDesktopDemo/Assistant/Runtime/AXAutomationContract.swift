import Foundation

struct AXContractDocument: Codable, Equatable, Sendable {
  struct RuntimeVerification: Codable, Equatable, Sendable {
    let axTreeOperatedInAcceptance: Bool
    let acceptanceEvidence: String
    let requiresTrustedAccessibilityProcess: Bool
    let voiceOverAnnouncementVerified: Bool
    let unitTestReadsAXTree: Bool
    let note: String
  }

  let schemaVersion: Int
  let app: String
  let platform: String
  let identifierAttribute: String
  let description: String
  let reviewPolicy: String
  let scenes: [String: String]
  let roles: [String]
  let actions: [String]
  let accessLevels: [String]
  let runtimeVerification: RuntimeVerification
  let elements: [AXContractElement]
}

struct AXContractElement: Codable, Equatable, Sendable {
  let id: String?
  let pattern: String?
  let role: String
  let label: String?
  let scene: String
  let actions: [String]
  let access: String
  let preconditions: [String]
  let disabledWhen: String?
  let idempotent: Bool
  let reviewed: Bool
  let declaredVia: String
  let source: String
  let notes: String

  var key: String { id ?? pattern ?? "" }
  var hasDynamicID: Bool { pattern?.contains("{id}") == true }
}

struct AXSnapshotElement: Codable, Equatable, Sendable {
  let id: String
  let contractKey: String
  let scene: String
  let role: String
  let label: String?
  let access: String
  let reviewed: Bool
  let enabled: Bool
  let value: String?
}

struct AXWindowSnapshot: Codable, Equatable, Sendable {
  let capturedAt: String
  let presentation: String
  let activeModule: String?
  let activeScene: String
  let hudVisible: Bool
  let visibleScenes: [String]
  let elements: [AXSnapshotElement]
}

enum AXContractError: Error, LocalizedError, Equatable {
  case contractNotFound
  case unsupportedSchema(Int)
  case invalidAttribute(String)

  var errorDescription: String? {
    switch self {
    case .contractNotFound: "AX contract file could not be located."
    case .unsupportedSchema(let version): "Unsupported AX contract schemaVersion: \(version)."
    case .invalidAttribute(let attribute): "Unexpected identifierAttribute: \(attribute)."
    }
  }
}

struct AXContractCatalog: Sendable {
  let document: AXContractDocument

  init(document: AXContractDocument) throws {
    guard document.schemaVersion == 1 else {
      throw AXContractError.unsupportedSchema(document.schemaVersion)
    }
    guard document.identifierAttribute == "AXIdentifier" else {
      throw AXContractError.invalidAttribute(document.identifierAttribute)
    }
    self.document = document
  }

  static func loadDefault(bundle: Bundle = .main, filePath: String = #filePath) throws -> AXContractCatalog {
    if let bundledURL = bundle.url(forResource: "ax-contract", withExtension: "json"),
       let data = try? Data(contentsOf: bundledURL) {
      let doc = try JSONDecoder().decode(AXContractDocument.self, from: data)
      return try AXContractCatalog(document: doc)
    }

    var candidates: [URL] = []
    var cursor = URL(fileURLWithPath: filePath).deletingLastPathComponent()
    for _ in 0..<10 {
      candidates.append(cursor.appendingPathComponent("apps/mac/docs/ax-contract.json"))
      cursor.deleteLastPathComponent()
    }
    var cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<6 {
      candidates.append(cwd.appendingPathComponent("apps/mac/docs/ax-contract.json"))
      cwd.deleteLastPathComponent()
    }
    for url in candidates where FileManager.default.fileExists(atPath: url.path) {
      let data = try Data(contentsOf: url)
      let doc = try JSONDecoder().decode(AXContractDocument.self, from: data)
      return try AXContractCatalog(document: doc)
    }
    throw AXContractError.contractNotFound
  }

  func element(for concreteID: String) -> AXContractElement? {
    if let exact = document.elements.first(where: { $0.id == concreteID }) {
      return exact
    }
    let candidates = document.elements.compactMap { element -> (Int, AXContractElement)? in
      guard let pattern = element.pattern else { return nil }
      let parts = pattern.components(separatedBy: "{id}")
      guard parts.count == 2,
            concreteID.hasPrefix(parts[0]),
            concreteID.hasSuffix(parts[1]),
            concreteID.count > parts[0].count + parts[1].count else {
        return nil
      }
      return (parts[0].count, element)
    }
    return candidates.max(by: { $0.0 < $1.0 })?.1
  }

  func elements(in scene: String) -> [AXContractElement] {
    document.elements.filter { $0.scene == scene }
  }
}

@MainActor
enum AXWindowSnapshotBuilder {
  static func activeScene(for model: NativeDemoModel) -> String {
    switch model.selection {
    case .commands: "panel:assistant"
    case .browser: "panel:browser"
    case .space:
      switch model.space.sceneID {
      case .projects: "panel:project-regions"
      case .workspace: "panel:application-district"
      case .garden, .city: "panel:space"
      }
    case .monitor: "panel:system-monitor"
    case .notes: "panel:quick-capture"
    case .todo: "panel:todo"
    case .navigation: "panel:map"
    case .notifications: "panel:notifications"
    case .device: "panel:device"
    case .audio: "panel:audio"
    case .market: model.market.section == .plugins ? "panel:plugins" : "panel:market"
    case .library: "panel:application-library"
    case .plugin: "panel:plugins"
    case .settings: "settings:appearance"
    case .weather, .focus, .actions, .camera, nil: "main-window"
    }
  }

  static func visibleScenes(for model: NativeDemoModel) -> [String] {
    let baseScene = model.isImmersive ? "immersive" : "main-window"
    let active = activeScene(for: model)
    var scenes = [baseScene]
    if !scenes.contains(active) {
      scenes.append(active)
    }
    if (active == "panel:project-regions" || active == "panel:application-district") && !scenes.contains("panel:space") {
      scenes.append("panel:space")
    }
    return scenes
  }

  static func snapshot(
    for model: NativeDemoModel,
    sceneFilter: String? = nil,
    catalog: AXContractCatalog? = nil
  ) -> AXWindowSnapshot {
    let resolvedCatalog = catalog ?? (try? AXContractCatalog.loadDefault())
    let active = activeScene(for: model)
    let visible = visibleScenes(for: model)
    let targetScenes: [String]
    if let sceneFilter, !sceneFilter.isEmpty {
      targetScenes = [sceneFilter]
    } else {
      targetScenes = visible
    }

    var snapshotElements: [AXSnapshotElement] = []
    if let resolvedCatalog {
      for scene in targetScenes {
        for element in resolvedCatalog.elements(in: scene) {
          snapshotElements.append(contentsOf: materialize(element, model: model))
        }
      }
    }

    return AXWindowSnapshot(
      capturedAt: Date.now.ISO8601Format(),
      presentation: model.isImmersive ? "immersive" : "main",
      activeModule: model.selection?.rawValue,
      activeScene: active,
      hudVisible: model.preferences.value.showHud,
      visibleScenes: visible,
      elements: snapshotElements
    )
  }

  static func readElement(
    id concreteID: String,
    model: NativeDemoModel,
    catalog: AXContractCatalog? = nil
  ) -> AXSnapshotElement? {
    let resolvedCatalog = catalog ?? (try? AXContractCatalog.loadDefault())
    guard let contractElement = resolvedCatalog?.element(for: concreteID) else { return nil }
    let materialized = materialize(contractElement, model: model, requestedID: concreteID)
    return materialized.first(where: { $0.id == concreteID }) ?? materialized.first
  }

  private static func materialize(
    _ element: AXContractElement,
    model: NativeDemoModel,
    requestedID: String? = nil
  ) -> [AXSnapshotElement] {
    switch element.key {
    case "native-browser-tab-{id}":
      return model.browser.tabs.map { tab in
        makeSnapshotElement(
          id: "native-browser-tab-" + tab.id.uuidString,
          element: element,
          enabled: true,
          value: tab.id == model.browser.activeTabID ? "active:\(tab.displayTitle)" : tab.displayTitle
        )
      }
    case "native-browser-tab-close-{id}":
      return model.browser.tabs.map { tab in
        makeSnapshotElement(
          id: "native-browser-tab-close-" + tab.id.uuidString,
          element: element,
          enabled: model.browser.tabs.count > 1 || tab.hasPage,
          value: tab.displayTitle
        )
      }
    case "project-select-{id}":
      return model.space.projects.regions.sorted { $0.slot < $1.slot }.map { region in
        makeSnapshotElement(
          id: "project-select-" + region.id.uuidString,
          element: element,
          enabled: true,
          value: model.space.selectedProjectID == region.id
            ? "selected:\(model.space.projects.displayName(region))"
            : model.space.projects.displayName(region)
        )
      }
    case "immersive-dock-{id}":
      return model.dock.displayedItems.map { item in
        makeSnapshotElement(
          id: "immersive-dock-" + item.id,
          element: element,
          enabled: true,
          value: item.title
        )
      }
    default:
      let concreteID = requestedID ?? element.id ?? element.key
      return [makeSnapshotElement(
        id: concreteID,
        element: element,
        enabled: isEnabled(element.key, model: model),
        value: safeValue(element.key, model: model)
      )]
    }
  }

  private static func makeSnapshotElement(
    id: String,
    element: AXContractElement,
    enabled: Bool,
    value: String?
  ) -> AXSnapshotElement {
    AXSnapshotElement(
      id: id,
      contractKey: element.key,
      scene: element.scene,
      role: element.role,
      label: element.label,
      access: element.access,
      reviewed: element.reviewed,
      enabled: enabled,
      value: value
    )
  }

  static func isEnabled(_ key: String, model: NativeDemoModel) -> Bool {
    switch key {
    case "native-assistant-input":
      return !model.assistant.isBusy
    case "native-assistant-submit":
      return !model.assistant.isBusy && !model.assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case "native-assistant-cancel":
      return model.assistant.isBusy
    case "native-assistant-record":
      return ["idle", "listening"].contains(model.assistant.phase)
    case "workspace-command-input":
      return !(model.commands.map { ["requesting", "listening", "processing"].contains($0.speechPhase) } ?? false)
    case "native-browser-back":
      return model.browser.canGoBack
    case "native-browser-forward":
      return model.browser.canGoForward
    case "native-browser-reload":
      return model.browser.hasPage
    case "native-browser-go":
      return !model.browser.addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case "native-browser-open-external":
      return model.browser.currentURL != nil
    case "native-space-pin":
      return !model.space.scanning && model.space.scanProgress >= 100
    case "native-space-route-advance", "native-space-route-end":
      return model.space.routeStep != nil
    case "native-space-zoom-out":
      return model.space.viewScale > 0.65
    case "native-space-zoom-in":
      return model.space.viewScale < 1.6
    case "native-space-show-hud":
      return !model.preferences.value.showHud
    case "project-add-folder", "project-add-craft-hub":
      return model.space.projects.editable && model.space.projects.regions.count < ProjectRegion.capacity
    case "project-choose-editor", "project-choose-browser", "project-open-workspace",
         "project-websites", "project-region-slot", "project-remove":
      return model.space.projects.editable
    case "project-region-name":
      let selected = model.space.projects.regions.first { $0.id == model.space.selectedProjectID }
        ?? model.space.projects.regions.first
      return model.space.projects.editable && selected?.craftHub == nil
    case "native-notifications-clear":
      return !model.notifications.notices.isEmpty
    default:
      return true
    }
  }

  private static func safeValue(_ key: String, model: NativeDemoModel) -> String? {
    switch key {
    case "main-go-home", "main-layout-toggle":
      return model.pageTitle
    case "native-assistant-input":
      return model.assistant.draft
    case "workspace-command-input":
      return model.commands?.query
    case "native-browser-address":
      return model.browser.addressInput
    case "native-space-scene":
      return model.space.sceneID.rawValue
    case "native-space-scan-progress":
      return "\(Int(model.space.scanProgress))%"
    case "native-space-landmark":
      return model.space.selectedID
    case "native-space-pinned-anchor":
      return model.space.pinnedLandmarkID
    case "native-space-route-instruction":
      return model.space.routeStep.map { "step:\($0)" }
    case "native-space-hud":
      return model.preferences.value.showHud ? "on" : "off"
    case "native-space-zoom-in", "native-space-zoom-out":
      return String(format: "%.2f", model.space.viewScale)
    case "project-folder-path":
      let selected = model.space.projects.regions.first { $0.id == model.space.selectedProjectID }
        ?? model.space.projects.regions.first
      return selected?.folder.displayPath
    case "project-region-name":
      let selected = model.space.projects.regions.first { $0.id == model.space.selectedProjectID }
        ?? model.space.projects.regions.first
      return selected.map { model.space.projects.displayName($0) }
    case "native-device-connection":
      return model.device.connection.title
    default:
      return nil
    }
  }
}
