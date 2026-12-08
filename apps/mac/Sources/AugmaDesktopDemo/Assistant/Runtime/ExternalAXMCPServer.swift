import AppKit
import Combine
import Foundation
import MCP

struct AXExternalToolDescriptor: Equatable {
  let tool: Tool
  let contractElement: AXContractElement?
}

enum AXExternalToolRegistry {
  static let v1Scenes: Set<String> = [
    "main-window",
    "panel:assistant",
    "settings:assistant",
    "panel:space",
    "panel:browser",
    "panel:project-regions",
    "panel:storage-analysis",
  ]

  static let v1SafeWriteKeys: Set<String> = [
    "main-go-home",
    "main-layout-toggle",
    "main-quick-capture",
    "main-open-todo",
    "native-assistant-input",
    "native-assistant-cancel",
    "native-space-scene",
    "native-space-scan",
    "native-space-landmark",
    "native-space-pin",
    "native-space-route-start",
    "native-space-route-advance",
    "native-space-route-end",
    "native-space-zoom-in",
    "native-space-zoom-out",
    "native-space-reset-view",
    "native-space-hud",
    "native-space-show-hud",
    "native-browser-address",
    "native-browser-go",
    "native-browser-back",
    "native-browser-forward",
    "native-browser-reload",
    "native-browser-new-tab",
    "native-browser-tab-{id}",
    "project-select-{id}",
  ]

  private static let blockedKeywords = ["confirm", "execute", "remove", "clear", "delete", "disconnect", "rebuild"]

  static func toolName(for key: String) -> String {
    let base = key
      .replacingOccurrences(of: "-{id}", with: "")
      .replacingOccurrences(of: "-", with: "_")
    return "ax_" + base
  }

  static func isSafeV1WriteElement(_ element: AXContractElement) -> Bool {
    let key = element.key
    guard element.reviewed,
          element.access == "write",
          v1Scenes.contains(element.scene),
          v1SafeWriteKeys.contains(key) else {
      return false
    }
    if blockedKeywords.contains(where: { key.contains($0) }) {
      return false
    }
    if key.contains("reset") && key != "native-space-reset-view" {
      return false
    }
    return true
  }

  @MainActor
  static func buildDescriptors(from catalog: AXContractCatalog) -> [AXExternalToolDescriptor] {
    var descriptors: [AXExternalToolDescriptor] = []

    if let snapshotTool = NativeToolScope.tools.first(where: { $0.name == "ax_snapshot" }) {
      descriptors.append(AXExternalToolDescriptor(tool: snapshotTool, contractElement: nil))
    }

    let readSchema: Value = .object([
      "type": .string("object"),
      "properties": .object([
        "id": .object(["type": .string("string")]),
      ]),
      "required": .array([.string("id")]),
      "additionalProperties": .bool(false),
    ])
    let readTool = Tool(
      name: "ax_read",
      description: "Read the live state and contract metadata of a declared AX identifier (supports both reviewed and unreviewed read-only lookups).",
      inputSchema: readSchema,
      annotations: .init(readOnlyHint: true, openWorldHint: false)
    )
    descriptors.append(AXExternalToolDescriptor(tool: readTool, contractElement: nil))

    for element in catalog.document.elements where isSafeV1WriteElement(element) {
      let name = toolName(for: element.key)
      var properties: [String: Value] = [:]
      var required: [String] = []
      if element.hasDynamicID {
        properties["id"] = .object(["type": .string("string")])
        required.append("id")
      }
      if !element.hasDynamicID && (element.actions.contains("setValue") || element.actions.contains("select")) {
        properties["value"] = .object(["type": .string("string")])
        required.append("value")
      }
      let schema: Value = .object([
        "type": .string("object"),
        "properties": .object(properties),
        "required": .array(required.map(Value.string)),
        "additionalProperties": .bool(false),
      ])
      var summaryParts: [String] = []
      if let label = element.label { summaryParts.append(label) }
      summaryParts.append("scene=\(element.scene)")
      summaryParts.append("key=\(element.key)")
      if !element.preconditions.isEmpty {
        summaryParts.append("preconditions=\(element.preconditions.joined(separator: "; "))")
      }
      if !element.notes.isEmpty { summaryParts.append(element.notes) }
      let tool = Tool(
        name: name,
        description: summaryParts.joined(separator: " | "),
        inputSchema: schema,
        annotations: .init(
          readOnlyHint: false,
          destructiveHint: false,
          idempotentHint: element.idempotent,
          openWorldHint: false
        )
      )
      descriptors.append(AXExternalToolDescriptor(tool: tool, contractElement: element))
    }

    let emptyObjectSchema: Value = .object([
      "type": .string("object"),
      "properties": .object([:]),
      "additionalProperties": .bool(false),
    ])

    descriptors.append(
      AXExternalToolDescriptor(
        tool: Tool(
          name: "cleanup_capabilities",
          description: "Inspect available native and external cleanup capabilities (read-only; never executes deletion).",
          inputSchema: emptyObjectSchema,
          annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        contractElement: nil
      )
    )

    descriptors.append(
      AXExternalToolDescriptor(
        tool: Tool(
          name: "cleanup_scan",
          description: "Run a read-only native cleanup scan and return anonymous candidate summaries without exposing raw paths.",
          inputSchema: emptyObjectSchema,
          annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        contractElement: nil
      )
    )

    let cleanupPlanSchema: Value = .object([
      "type": .string("object"),
      "properties": .object([
        "scanID": .object(["type": .string("string")]),
        "candidateIDs": .object([
          "type": .string("array"),
          "items": .object(["type": .string("string")]),
        ]),
      ]),
      "required": .array([.string("scanID"), .string("candidateIDs")]),
      "additionalProperties": .bool(false),
    ])
    descriptors.append(
      AXExternalToolDescriptor(
        tool: Tool(
          name: "cleanup_plan",
          description: "Prepare a read-only dry-run cleanup plan from a cleanup_scan ID and selected candidate IDs. Execution requires native UI approval.",
          inputSchema: cleanupPlanSchema,
          annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        contractElement: nil
      )
    )

    return descriptors
  }
}

@MainActor
final class ExternalAXMCPServer: ObservableObject {
  static let shared = ExternalAXMCPServer()

  @Published private(set) var isRunning = false
  @Published private(set) var endpointURL: String?
  @Published private(set) var bearerToken: String?
  @Published private(set) var exposedToolCount = 0
  @Published private(set) var lastError: String?
  @Published private(set) var lastCallSummary: String?

  var activeModelProvider: (@MainActor () -> NativeDemoModel?)?
  var toggleLayoutHandler: (@MainActor () -> Void)?
  var openTodosHandler: (@MainActor () -> Void)?
  var cleanupCapabilitiesProvider: (@Sendable () async -> [CleanupEngineCapabilities])?
  var cleanupEngine: (any CleanupEngine)?

  private let catalogOverride: AXContractCatalog?
  private var host: LoopbackMCPServerHost?
  private var sessionGeneration = 0
  private var observers: [AnyCancellable] = []

  init(
    catalog: AXContractCatalog? = nil,
    observeLifecycle: Bool = true,
    activeModelProvider: (@MainActor () -> NativeDemoModel?)? = nil,
    toggleLayoutHandler: (@MainActor () -> Void)? = nil,
    openTodosHandler: (@MainActor () -> Void)? = nil,
    cleanupCapabilitiesProvider: (@Sendable () async -> [CleanupEngineCapabilities])? = nil,
    cleanupEngine: (any CleanupEngine)? = nil
  ) {
    self.catalogOverride = catalog
    self.activeModelProvider = activeModelProvider
    self.toggleLayoutHandler = toggleLayoutHandler
    self.openTodosHandler = openTodosHandler
    self.cleanupCapabilitiesProvider = cleanupCapabilitiesProvider
    self.cleanupEngine = cleanupEngine
    if observeLifecycle {
      NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.stop() }
        .store(in: &observers)
      NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
        .sink { [weak self] _ in self?.stop() }
        .store(in: &observers)
    }
  }

  func start() async throws {
    if isRunning { return }
    lastError = nil
    do {
      let catalog = try catalogOverride ?? AXContractCatalog.loadDefault()
      let descriptors = AXExternalToolRegistry.buildDescriptors(from: catalog)
      let tools = descriptors.map(\.tool)
      let byName = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.tool.name, $0) })

      sessionGeneration &+= 1
      let activeToken = sessionGeneration
      let newHost = LoopbackMCPServerHost(name: "Augma AX MCP Adapter")
      let endpoint = try await newHost.start(
        listTools: {
          .init(tools: tools)
        },
        callTool: { [weak self] params in
          guard let self else {
            return CallTool.Result(content: [.text(text: "External AX MCP server stopped.", annotations: nil, _meta: nil)], isError: true)
          }
          return await self.handleToolCall(
            name: params.name,
            arguments: params.arguments ?? [:],
            byName: byName,
            catalog: catalog,
            expectedGeneration: activeToken
          )
        }
      )
      host = newHost
      endpointURL = endpoint.url
      bearerToken = endpoint.bearer
      exposedToolCount = tools.count
      isRunning = true
    } catch {
      lastError = error.localizedDescription
      stop()
      throw error
    }
  }

  func stop() {
    sessionGeneration &+= 1
    host?.stop()
    host = nil
    isRunning = false
    endpointURL = nil
    bearerToken = nil
    exposedToolCount = 0
  }

  func clientConfigJSON() -> String? {
    guard isRunning, let endpointURL, let bearerToken else { return nil }
    let payload: [String: Any] = [
      "mcpServers": [
        "augma": [
          "type": "http",
          "url": endpointURL,
          "headers": [
            "Authorization": "Bearer \(bearerToken)",
          ],
        ],
      ],
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
      return nil
    }
    return String(decoding: data, as: UTF8.self)
  }

  private func handleToolCall(
    name: String,
    arguments: [String: Value],
    byName: [String: AXExternalToolDescriptor],
    catalog: AXContractCatalog,
    expectedGeneration: Int
  ) async -> CallTool.Result {
    guard isRunning, sessionGeneration == expectedGeneration else {
      return errorResult("External AX MCP session was stopped or revoked.")
    }
    guard let descriptor = byName[name] else {
      return errorResult("Unknown or unexposed AX tool: \(name)")
    }

    do {
      let jsonString: String
      switch name {
      case "cleanup_capabilities":
        guard arguments.isEmpty else {
          return errorResult("cleanup_capabilities does not accept arguments.")
        }
        let capabilities: [CleanupEngineCapabilities]
        if let cleanupCapabilitiesProvider {
          capabilities = await cleanupCapabilitiesProvider()
        } else {
          let engine = resolvedCleanupEngine()
          capabilities = [await engine.capabilities()]
        }
        guard isRunning, sessionGeneration == expectedGeneration else {
          return errorResult("External AX MCP session was stopped or revoked.")
        }
        let payload = MCPCleanupCapabilitiesResponse(capabilities: capabilities)
        jsonString = String(decoding: try Self.cleanupEncoder.encode(payload), as: UTF8.self)

      case "cleanup_scan":
        guard arguments.isEmpty else {
          return errorResult("cleanup_scan does not accept arguments.")
        }
        let engine = resolvedCleanupEngine()
        let report = try await engine.scan()
        guard isRunning, sessionGeneration == expectedGeneration else {
          return errorResult("External AX MCP session was stopped or revoked.")
        }
        let payload = MCPCleanupScanResponse(
          scanID: report.scanID.uuidString,
          engineID: report.engineID,
          scannedAt: report.scannedAt,
          incomplete: report.incomplete,
          totalBytes: report.items.reduce(0) { $0 + $1.bytes },
          sourceSummaries: report.sourceSummaries,
          candidates: report.items.map { item in
            MCPCleanupCandidateSummary(
              id: item.id.uuidString,
              sourceID: item.sourceID,
              category: item.category,
              bytes: item.bytes,
              actionKind: item.actionKind,
              ageDays: item.ageDays,
              reason: item.reason,
              rebuildCost: item.rebuildCost
            )
          }
        )
        jsonString = String(decoding: try Self.cleanupEncoder.encode(payload), as: UTF8.self)

      case "cleanup_plan":
        guard Set(arguments.keys) == ["scanID", "candidateIDs"],
              let rawScanID = arguments["scanID"]?.stringValue,
              let scanID = UUID(uuidString: rawScanID),
              let rawCandidates = arguments["candidateIDs"]?.arrayValue
        else {
          return errorResult("cleanup_plan requires 'scanID' (UUID string) and 'candidateIDs' (UUID string array).")
        }
        var selectedIDs: Set<UUID> = []
        for entry in rawCandidates {
          guard let rawID = entry.stringValue, let uuid = UUID(uuidString: rawID) else {
            return errorResult("All entries in candidateIDs must be valid UUID strings.")
          }
          selectedIDs.insert(uuid)
        }
        let engine = resolvedCleanupEngine()
        let plan = try await engine.prepare(scanID: scanID, selectedIDs: selectedIDs)
        guard isRunning, sessionGeneration == expectedGeneration else {
          return errorResult("External AX MCP session was stopped or revoked.")
        }
        let payload = MCPCleanupPlanResponse(
          planID: plan.id.uuidString,
          scanID: plan.scanID.uuidString,
          engineID: plan.engineID,
          createdAt: plan.createdAt,
          expiresAt: plan.expiresAt,
          incomplete: plan.incomplete,
          totalEstimatedBytes: plan.totalEstimatedBytes,
          requiresNativeUIApproval: true,
          sourceSummaries: plan.sourceSummaries,
          items: plan.items.map { item in
            MCPCleanupPlanItemSummary(
              id: item.id.uuidString,
              sourceID: item.sourceID,
              category: item.category,
              bytes: item.bytes,
              actionKind: item.actionKind,
              ageDays: item.ageDays,
              reason: item.reason,
              rebuildCost: item.rebuildCost
            )
          }
        )
        jsonString = String(decoding: try Self.cleanupEncoder.encode(payload), as: UTF8.self)

      case "ax_snapshot":
        guard let model = activeModelProvider?() else {
          return errorResult("No active Augma main window is available.")
        }
        guard Set(arguments.keys).isSubset(of: ["scene"]) else {
          return errorResult("Unexpected arguments for ax_snapshot.")
        }
        let sceneFilter: String?
        if let rawScene = arguments["scene"] {
          guard let value = rawScene.stringValue else {
            return errorResult("scene must be a string.")
          }
          sceneFilter = value
        } else {
          sceneFilter = nil
        }
        let snapshot = AXWindowSnapshotBuilder.snapshot(for: model, sceneFilter: sceneFilter, catalog: catalog)
        jsonString = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)

      case "ax_read":
        guard let model = activeModelProvider?() else {
          return errorResult("No active Augma main window is available.")
        }
        guard Set(arguments.keys) == ["id"], let id = arguments["id"]?.stringValue, !id.isEmpty else {
          return errorResult("ax_read requires a non-empty string 'id'.")
        }
        guard let element = AXWindowSnapshotBuilder.readElement(id: id, model: model, catalog: catalog) else {
          return errorResult("Identifier '\(id)' is not declared in ax-contract.json.")
        }
        jsonString = String(decoding: try JSONEncoder().encode(element), as: UTF8.self)

      default:
        guard let model = activeModelProvider?() else {
          return errorResult("No active Augma main window is available.")
        }
        guard let contractElement = descriptor.contractElement,
              AXExternalToolRegistry.isSafeV1WriteElement(contractElement) else {
          return errorResult("Tool '\(name)' is not permitted for execution.")
        }
        jsonString = try dispatchWriteAction(
          element: contractElement,
          arguments: arguments,
          model: model,
          catalog: catalog
        )
      }

      lastCallSummary = "\(name) · \(Date.now.formatted(date: .omitted, time: .standard))"
      let structured = try JSONDecoder().decode(Value.self, from: Data(jsonString.utf8))
      return CallTool.Result(
        content: [.text(text: jsonString, annotations: nil, _meta: nil)],
        structuredContent: Optional.some(structured),
        isError: false
      )
    } catch {
      return errorResult(error.localizedDescription)
    }
  }

  private func dispatchWriteAction(
    element: AXContractElement,
    arguments: [String: Value],
    model: NativeDemoModel,
    catalog: AXContractCatalog
  ) throws -> String {
    var expectedKeys = Set<String>()
    if element.hasDynamicID { expectedKeys.insert("id") }
    let requiresValue = !element.hasDynamicID && (element.actions.contains("setValue") || element.actions.contains("select"))
    if requiresValue {
      expectedKeys.insert("value")
    }
    guard Set(arguments.keys) == expectedKeys else {
      throw DispatchError("Invalid arguments for \(element.key); expected \(expectedKeys.sorted().joined(separator: ", ")).")
    }

    let dynamicID: String?
    if element.hasDynamicID {
      guard let rawID = arguments["id"]?.stringValue, !rawID.isEmpty else {
        throw DispatchError("Missing non-empty 'id' parameter.")
      }
      dynamicID = rawID
    } else {
      dynamicID = nil
    }

    let inputValue: String?
    if requiresValue {
      guard let rawValue = arguments["value"]?.stringValue else {
        throw DispatchError("Missing string 'value' parameter.")
      }
      inputValue = rawValue
    } else {
      inputValue = nil
    }

    guard AXWindowSnapshotBuilder.isEnabled(element.key, model: model) else {
      throw DispatchError("Precondition failed: control '\(element.key)' is currently disabled.")
    }

    switch element.key {
    case "main-go-home":
      model.goHome()
    case "main-layout-toggle":
      guard let toggleLayoutHandler else {
        throw DispatchError("Layout toggle handler is unavailable.")
      }
      toggleLayoutHandler()
    case "main-quick-capture":
      model.preferences.value.showHud = true
      model.selection = .notes
    case "main-open-todo":
      guard let openTodosHandler else {
        throw DispatchError("Todo window handler is unavailable.")
      }
      openTodosHandler()
    case "native-assistant-input":
      model.selection = .commands
      model.preferences.value.showHud = true
      model.assistant.draft = inputValue ?? ""
    case "native-assistant-cancel":
      model.assistant.cancel()
    case "native-space-scene":
      guard let raw = inputValue, let scene = NativeSpaceSceneID(rawValue: raw) else {
        throw DispatchError("Unknown space scene '\(inputValue ?? "")'. Expected garden, city, workspace, or projects.")
      }
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.selectScene(scene)
    case "native-space-scan":
      model.selection = .space
      model.preferences.value.showHud = true
      if model.space.scanning { model.space.cancelScan() }
      else { model.space.scan() }
    case "native-space-landmark":
      guard let id = inputValue, model.space.scene.landmarks.contains(where: { $0.id == id }) else {
        throw DispatchError("Landmark '\(inputValue ?? "")' is not in the current scene.")
      }
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.selectLandmark(id)
    case "native-space-pin":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.togglePin()
    case "native-space-route-start":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.startRoute()
    case "native-space-route-advance":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.advanceRoute()
    case "native-space-route-end":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.cancelRoute()
    case "native-space-zoom-in":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.setView(yaw: model.space.viewYaw, pitch: model.space.viewPitch, scale: model.space.viewScale * 1.15)
    case "native-space-zoom-out":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.setView(yaw: model.space.viewYaw, pitch: model.space.viewPitch, scale: model.space.viewScale / 1.15)
    case "native-space-reset-view":
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.resetView()
    case "native-space-hud":
      model.preferences.value.showHud.toggle()
    case "native-space-show-hud":
      model.preferences.value.showHud = true
    case "native-browser-address":
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.addressInput = inputValue ?? ""
    case "native-browser-go":
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.submitAddress()
    case "native-browser-back":
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.goBack()
    case "native-browser-forward":
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.goForward()
    case "native-browser-reload":
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.reloadOrStop()
    case "native-browser-new-tab":
      model.selection = .browser
      model.preferences.value.showHud = true
      _ = model.browser.newTab()
    case "native-browser-tab-{id}":
      let trimmed = (dynamicID ?? "").replacingOccurrences(of: "native-browser-tab-", with: "")
      guard let uuid = UUID(uuidString: trimmed),
            model.browser.tabs.contains(where: { $0.id == uuid }) else {
        throw DispatchError("Browser tab '\(dynamicID ?? "")' does not exist.")
      }
      model.selection = .browser
      model.preferences.value.showHud = true
      model.browser.selectTab(uuid)
    case "project-select-{id}":
      let trimmed = (dynamicID ?? "").replacingOccurrences(of: "project-select-", with: "")
      guard let uuid = UUID(uuidString: trimmed),
            model.space.projects.regions.contains(where: { $0.id == uuid }) else {
        throw DispatchError("Project region '\(dynamicID ?? "")' does not exist.")
      }
      model.selection = .space
      model.preferences.value.showHud = true
      model.space.selectScene(.projects)
      model.space.selectedProjectID = uuid
    default:
      throw DispatchError("Action '\(element.key)' is not bound in dispatcher.")
    }

    let payload = AXActionOutcome(
      ok: true,
      tool: AXExternalToolRegistry.toolName(for: element.key),
      contractKey: element.key,
      activeScene: AXWindowSnapshotBuilder.activeScene(for: model),
      snapshot: AXWindowSnapshotBuilder.snapshot(for: model, catalog: catalog)
    )
    return String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
  }

  private func resolvedCleanupEngine() -> any CleanupEngine {
    if let cleanupEngine {
      return cleanupEngine
    }
    let fallback = NativeFileCleanupEngine()
    cleanupEngine = fallback
    return fallback
  }

  private static let cleanupEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  private func errorResult(_ message: String) -> CallTool.Result {
    CallTool.Result(
      content: [.text(text: message, annotations: nil, _meta: nil)],
      isError: true
    )
  }

  private struct MCPCleanupCapabilitiesResponse: Encodable {
    let capabilities: [CleanupEngineCapabilities]
  }

  private struct MCPCleanupCandidateSummary: Encodable {
    let id: String
    let sourceID: String
    let category: String
    let bytes: UInt64
    let actionKind: CleanupActionKind
    let ageDays: Int?
    let reason: String
    let rebuildCost: String
  }

  private struct MCPCleanupScanResponse: Encodable {
    let scanID: String
    let engineID: String
    let scannedAt: Date
    let incomplete: Bool
    let totalBytes: UInt64
    let sourceSummaries: [CleanupSourceSummary]
    let candidates: [MCPCleanupCandidateSummary]
  }

  private struct MCPCleanupPlanItemSummary: Encodable {
    let id: String
    let sourceID: String
    let category: String
    let bytes: UInt64
    let actionKind: CleanupActionKind
    let ageDays: Int?
    let reason: String
    let rebuildCost: String
  }

  private struct MCPCleanupPlanResponse: Encodable {
    let planID: String
    let scanID: String
    let engineID: String
    let createdAt: Date
    let expiresAt: Date
    let incomplete: Bool
    let totalEstimatedBytes: UInt64
    let requiresNativeUIApproval: Bool
    let sourceSummaries: [CleanupSourceSummary]
    let items: [MCPCleanupPlanItemSummary]
  }

  private struct AXActionOutcome: Encodable {
    let ok: Bool
    let tool: String
    let contractKey: String
    let activeScene: String
    let snapshot: AXWindowSnapshot
  }

  private struct DispatchError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }
}
