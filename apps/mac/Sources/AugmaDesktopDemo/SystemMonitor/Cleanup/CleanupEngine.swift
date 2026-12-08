import Foundation

enum CleanupActionKind: String, Codable, Hashable, Sendable {
  case reviewOnly
  case moveToTrash
  case toolManagedCleanup

  var title: String {
    switch self {
    case .reviewOnly: String(appLocalized: "仅查看")
    case .moveToTrash: String(appLocalized: "移入废纸篓")
    case .toolManagedCleanup: String(appLocalized: "工具专项清理")
    }
  }
}

struct CleanupEngineCapabilities: Identifiable, Codable, Equatable, Sendable {
  let id: String
  let name: String
  let installed: Bool
  let version: String?
  let supportedActions: [CleanupActionKind]
  let supportsReadOnlyScan: Bool
  let supportsStructuredPreview: Bool
  let supportsObjectExecution: Bool
  let supportsSourceExecution: Bool
  let restriction: String?
}

struct CleanupSourceSummary: Identifiable, Codable, Equatable, Sendable {
  let id: String
  let title: String
  let candidateCount: Int
  let estimatedBytes: UInt64
  let incomplete: Bool
  let incompleteReason: String?
}

struct CleanupPlanItem: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let sourceID: String
  let title: String
  let category: String
  let bytes: UInt64
  let actionKind: CleanupActionKind
  let reason: String
  let rebuildCost: String
  let ageDays: Int?
  let path: String?
}

struct CleanupScanReport: Sendable {
  let scanID: UUID
  let engineID: String
  let scannedAt: Date
  let items: [CleanupPlanItem]
  let sourceSummaries: [CleanupSourceSummary]
  let incomplete: Bool
}

struct CleanupPlan: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let scanID: UUID
  let engineID: String
  let createdAt: Date
  let expiresAt: Date
  let items: [CleanupPlanItem]
  let sourceSummaries: [CleanupSourceSummary]
  let incomplete: Bool
  let totalEstimatedBytes: UInt64

  func isExpired(at date: Date = .now) -> Bool {
    date >= expiresAt
  }
}

struct CleanupReceipt: Codable, Equatable, Sendable {
  let planID: UUID
  let engineID: String
  let executedAt: Date
  let actionKind: CleanupActionKind
  let succeededCount: Int
  let skippedCount: Int
  let failedCount: Int
  let toolReportedBytes: UInt64?
  let availableSpaceBefore: Int64?
  let availableSpaceAfter: Int64?
  let availableSpaceDelta: Int64?
  let failures: [String]
  let summary: String
}

enum CleanupEngineError: LocalizedError, Equatable {
  case scanNotFound
  case emptySelection
  case planNotFound
  case planExpired
  case alreadyExecuted
  case unsupportedAction(String)

  var errorDescription: String? {
    switch self {
    case .scanNotFound: String(appLocalized: "清理扫描结果已失效，请重新扫描。")
    case .emptySelection: String(appLocalized: "请先选择至少一个待清理项目。")
    case .planNotFound: String(appLocalized: "未找到对应的清理计划，请重新预览。")
    case .planExpired: String(appLocalized: "清理计划已过期，请重新扫描并确认。")
    case .alreadyExecuted: String(appLocalized: "该清理计划已执行过，请重新预览。")
    case .unsupportedAction(let detail): detail
    }
  }
}

protocol CleanupEngine: Sendable {
  func capabilities() async -> CleanupEngineCapabilities
  func scan() async throws -> CleanupScanReport
  func prepare(scanID: UUID, selectedIDs: Set<UUID>) async throws -> CleanupPlan
  func run(approvedPlanID: UUID) async throws -> CleanupReceipt
}

enum CleanupVolumeSpace {
  static func availableBytes(at url: URL = FileManager.default.homeDirectoryForCurrentUser) -> Int64? {
    (try? FileManager.default.attributesOfFileSystem(forPath: url.path)[.systemFreeSize] as? NSNumber)?.int64Value
  }

  static func delta(before: Int64?, after: Int64?) -> Int64? {
    guard let before, let after else { return nil }
    return after - before
  }
}

enum CleanupRuleRanker {
  static func rank(candidates: [CleanupCandidate]) -> [CleanupCandidate] {
    candidates.sorted { lhs, rhs in
      let leftPriority = lhs.category == .installers ? 0 : 1
      let rightPriority = rhs.category == .installers ? 0 : 1
      if leftPriority != rightPriority { return leftPriority < rightPriority }
      if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
      if lhs.ageDays != rhs.ageDays { return lhs.ageDays > rhs.ageDays }
      return lhs.id.uuidString < rhs.id.uuidString
    }
  }

  static func rank(items: [CleanupPlanItem]) -> [CleanupPlanItem] {
    items.sorted { lhs, rhs in
      let leftPriority = lhs.actionKind == .moveToTrash ? 0 : 1
      let rightPriority = rhs.actionKind == .moveToTrash ? 0 : 1
      if leftPriority != rightPriority { return leftPriority < rightPriority }
      if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
      let leftAge = lhs.ageDays ?? 0
      let rightAge = rhs.ageDays ?? 0
      if leftAge != rightAge { return leftAge > rightAge }
      return lhs.id.uuidString < rhs.id.uuidString
    }
  }

  static func offlineSummary(for candidates: [CleanupCandidate], incomplete: Bool) -> String {
    guard !candidates.isEmpty else {
      return incomplete
        ? String(appLocalized: "部分目录受限，未发现可确认的本地清理项。")
        : String(appLocalized: "当前未发现超过 7 天未修改的旧安装包或 DerivedData 缓存。")
    }
    let ranked = rank(candidates: candidates)
    let installers = ranked.filter { $0.category == .installers }
    let xcode = ranked.filter { $0.category == .xcode }
    var parts: [String] = []
    if !installers.isEmpty {
      let bytes = installers.reduce(UInt64(0)) { $0 + $1.bytes }
      parts.append(String(
        format: String(appLocalized: "优先检查 %1$lld 个旧安装包（约 %2$@，重建代价低）"),
        Int64(installers.count),
        SystemMetricFormat.bytes(bytes)
      ))
    }
    if !xcode.isEmpty {
      let bytes = xcode.reduce(UInt64(0)) { $0 + $1.bytes }
      parts.append(String(
        format: String(appLocalized: "其次可核对 %1$lld 个闲置 Xcode DerivedData（约 %2$@，清理后需重新编译）"),
        Int64(xcode.count),
        SystemMetricFormat.bytes(bytes)
      ))
    }
    if incomplete {
      parts.append(String(appLocalized: "部分来源扫描不完整"))
    }
    return parts.joined(separator: "；") + "。"
  }
}

actor NativeFileCleanupEngine: CleanupEngine {
  static let engineID = "augma.native"
  private let scanner: SystemCleanupScanner
  private let planTTL: TimeInterval
  private var latestScan: (id: UUID, scan: CleanupScan)?
  private var preparedPlans: [UUID: (plan: CleanupPlan, itemIDs: Set<UUID>)] = [:]
  private var executedPlanIDs: Set<UUID> = []

  init(scanner: SystemCleanupScanner = SystemCleanupScanner(), planTTL: TimeInterval = 300) {
    self.scanner = scanner
    self.planTTL = planTTL
  }

  func capabilities() async -> CleanupEngineCapabilities {
    CleanupEngineCapabilities(
      id: Self.engineID,
      name: String(appLocalized: "Augma 原生文件清理"),
      installed: true,
      version: "1.0",
      supportedActions: [.moveToTrash],
      supportsReadOnlyScan: true,
      supportsStructuredPreview: true,
      supportsObjectExecution: true,
      supportsSourceExecution: false,
      restriction: nil
    )
  }

  func scan() async throws -> CleanupScanReport {
    let result = try await scanner.scan()
    latestScan = (result.scanID, result)
    preparedPlans.removeAll()
    let items = CleanupRuleRanker.rank(candidates: result.candidates).map { candidate in
      CleanupPlanItem(
        id: candidate.id,
        sourceID: candidate.category.rawValue,
        title: candidate.url.lastPathComponent,
        category: candidate.category.title,
        bytes: candidate.bytes,
        actionKind: .moveToTrash,
        reason: candidate.reason,
        rebuildCost: candidate.rebuildCost,
        ageDays: candidate.ageDays,
        path: candidate.url.path
      )
    }
    return CleanupScanReport(
      scanID: result.scanID,
      engineID: Self.engineID,
      scannedAt: result.scannedAt,
      items: items,
      sourceSummaries: result.sourceSummaries,
      incomplete: result.incomplete
    )
  }

  func prepare(scanID: UUID, selectedIDs: Set<UUID>) async throws -> CleanupPlan {
    guard let latestScan, latestScan.id == scanID else {
      throw CleanupEngineError.scanNotFound
    }
    guard !selectedIDs.isEmpty else {
      throw CleanupEngineError.emptySelection
    }
    let candidateSet = Dictionary(uniqueKeysWithValues: latestScan.scan.candidates.map { ($0.id, $0) })
    let selectedCandidates = selectedIDs.compactMap { candidateSet[$0] }
    guard !selectedCandidates.isEmpty else {
      throw CleanupEngineError.scanNotFound
    }
    let ranked = CleanupRuleRanker.rank(candidates: selectedCandidates)
    let items = ranked.map { candidate in
      CleanupPlanItem(
        id: candidate.id,
        sourceID: candidate.category.rawValue,
        title: candidate.url.lastPathComponent,
        category: candidate.category.title,
        bytes: candidate.bytes,
        actionKind: .moveToTrash,
        reason: candidate.reason,
        rebuildCost: candidate.rebuildCost,
        ageDays: candidate.ageDays,
        path: candidate.url.path
      )
    }
    let now = Date()
    let plan = CleanupPlan(
      id: UUID(),
      scanID: scanID,
      engineID: Self.engineID,
      createdAt: now,
      expiresAt: now.addingTimeInterval(planTTL),
      items: items,
      sourceSummaries: latestScan.scan.sourceSummaries,
      incomplete: latestScan.scan.incomplete,
      totalEstimatedBytes: items.reduce(0) { $0 + $1.bytes }
    )
    preparedPlans[plan.id] = (plan, Set(items.map(\.id)))
    return plan
  }

  func run(approvedPlanID: UUID) async throws -> CleanupReceipt {
    if executedPlanIDs.contains(approvedPlanID) {
      throw CleanupEngineError.alreadyExecuted
    }
    guard let entry = preparedPlans.removeValue(forKey: approvedPlanID) else {
      throw CleanupEngineError.planNotFound
    }
    guard !entry.plan.isExpired() else {
      throw CleanupEngineError.planExpired
    }
    executedPlanIDs.insert(approvedPlanID)
    let outcome = await scanner.moveToTrash(ids: entry.itemIDs)
    return CleanupReceipt(
      planID: approvedPlanID,
      engineID: Self.engineID,
      executedAt: .now,
      actionKind: .moveToTrash,
      succeededCount: outcome.moved.count,
      skippedCount: outcome.failures.count,
      failedCount: outcome.failures.count,
      toolReportedBytes: nil,
      availableSpaceBefore: outcome.availableSpaceBefore,
      availableSpaceAfter: outcome.availableSpaceAfter,
      availableSpaceDelta: outcome.availableSpaceDelta,
      failures: outcome.failures,
      summary: String(
        format: String(appLocalized: "已移入废纸篓 %lld 项，跳过 %lld 项。"),
        outcome.moved.count,
        outcome.failures.count
      )
    )
  }
}

actor HomebrewCleanupEngine: CleanupEngine {
  static let engineID = "homebrew"
  private let client: HomebrewCleanupClient
  private let installed: @Sendable () -> Bool
  private var latestPreview: HomebrewCleanupPreview?
  private var preparedPlans: [UUID: CleanupPlan] = [:]
  private var executedPlanIDs: Set<UUID> = []

  init(
    client: HomebrewCleanupClient = HomebrewCleanupClient(),
    installed: @escaping @Sendable () -> Bool = { HomebrewCleanupClient.installedExecutable() != nil }
  ) {
    self.client = client
    self.installed = installed
  }

  func capabilities() async -> CleanupEngineCapabilities {
    let hasExecutable = installed()
    return CleanupEngineCapabilities(
      id: Self.engineID,
      name: "Homebrew",
      installed: hasExecutable,
      version: latestPreview?.version,
      supportedActions: hasExecutable ? [.toolManagedCleanup] : [.reviewOnly],
      supportsReadOnlyScan: hasExecutable,
      supportsStructuredPreview: hasExecutable,
      supportsObjectExecution: false,
      supportsSourceExecution: hasExecutable,
      restriction: hasExecutable ? latestPreview?.executionRestriction : String(appLocalized: "未找到 Homebrew；请自行安装后重试。")
    )
  }

  func scan() async throws -> CleanupScanReport {
    let preview = try await client.preview()
    latestPreview = preview
    preparedPlans.removeAll()
    let item = CleanupPlanItem(
      id: preview.id,
      sourceID: Self.engineID,
      title: preview.version,
      category: "Homebrew",
      bytes: preview.estimatedBytes ?? 0,
      actionKind: preview.canExecute ? .toolManagedCleanup : .reviewOnly,
      reason: preview.executionRestriction ?? String(appLocalized: "可安全清理旧版本下载包与过期缓存（已禁用自动 autoremove）。"),
      rebuildCost: String(appLocalized: "永久移除旧缓存，再次安装需重新下载。"),
      ageDays: nil,
      path: nil
    )
    let summary = CleanupSourceSummary(
      id: Self.engineID,
      title: "Homebrew",
      candidateCount: preview.itemCount,
      estimatedBytes: preview.estimatedBytes ?? 0,
      incomplete: !preview.canExecute,
      incompleteReason: preview.executionRestriction
    )
    return CleanupScanReport(
      scanID: preview.id,
      engineID: Self.engineID,
      scannedAt: preview.createdAt,
      items: preview.itemCount > 0 ? [item] : [],
      sourceSummaries: [summary],
      incomplete: !preview.canExecute
    )
  }

  func prepare(scanID: UUID, selectedIDs: Set<UUID>) async throws -> CleanupPlan {
    guard let preview = latestPreview, preview.id == scanID else {
      throw CleanupEngineError.scanNotFound
    }
    guard preview.canExecute else {
      throw CleanupEngineError.unsupportedAction(preview.executionRestriction ?? HomebrewCleanupClient.Failure.unsupported.localizedDescription)
    }
    guard selectedIDs.contains(preview.id) else {
      throw CleanupEngineError.emptySelection
    }
    let item = CleanupPlanItem(
      id: preview.id,
      sourceID: Self.engineID,
      title: preview.version,
      category: "Homebrew",
      bytes: preview.estimatedBytes ?? 0,
      actionKind: .toolManagedCleanup,
      reason: String(appLocalized: "执行 HOMEBREW_NO_AUTOREMOVE=1 brew cleanup"),
      rebuildCost: String(appLocalized: "永久移除工具管理的旧版本下载与日志。"),
      ageDays: nil,
      path: nil
    )
    let plan = CleanupPlan(
      id: preview.id,
      scanID: preview.id,
      engineID: Self.engineID,
      createdAt: preview.createdAt,
      expiresAt: preview.createdAt.addingTimeInterval(300),
      items: [item],
      sourceSummaries: [CleanupSourceSummary(
        id: Self.engineID,
        title: "Homebrew",
        candidateCount: preview.itemCount,
        estimatedBytes: preview.estimatedBytes ?? 0,
        incomplete: false,
        incompleteReason: nil
      )],
      incomplete: false,
      totalEstimatedBytes: preview.estimatedBytes ?? 0
    )
    preparedPlans[plan.id] = plan
    return plan
  }

  func run(approvedPlanID: UUID) async throws -> CleanupReceipt {
    if executedPlanIDs.contains(approvedPlanID) {
      throw CleanupEngineError.alreadyExecuted
    }
    guard let plan = preparedPlans.removeValue(forKey: approvedPlanID) else {
      throw CleanupEngineError.planNotFound
    }
    guard !plan.isExpired() else {
      throw CleanupEngineError.planExpired
    }
    executedPlanIDs.insert(approvedPlanID)
    let receipt = try await client.cleanup(previewID: approvedPlanID)
    return CleanupReceipt(
      planID: approvedPlanID,
      engineID: Self.engineID,
      executedAt: .now,
      actionKind: .toolManagedCleanup,
      succeededCount: receipt.succeeded ? 1 : 0,
      skippedCount: 0,
      failedCount: receipt.succeeded ? 0 : 1,
      toolReportedBytes: receipt.toolReportedBytes ?? plan.totalEstimatedBytes,
      availableSpaceBefore: nil,
      availableSpaceAfter: nil,
      availableSpaceDelta: receipt.availableSpaceChange,
      failures: receipt.succeeded ? [] : [receipt.report],
      summary: receipt.succeeded
        ? String(appLocalized: "Homebrew 清理完成。")
        : String(appLocalized: "Homebrew 清理未完成。")
    )
  }
}
