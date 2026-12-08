import CryptoKit
import Foundation

enum DevToolKind: String, CaseIterable, Identifiable, Sendable {
  case docker, pnpm, uv

  var id: String { rawValue }

  var title: String {
    switch self {
    case .docker: "Docker Build Cache"
    case .pnpm: "pnpm Store"
    case .uv: "uv Cache"
    }
  }

  var engineID: String { "devtool." + rawValue }

  var protectionNote: String {
    switch self {
    case .docker: String(appLocalized: "仅统计与清理本地上下文的 Build Cache；不触碰容器、镜像、数据卷或远程上下文。")
    case .pnpm: String(appLocalized: "仅通过 pnpm store prune 移除全局内容寻址仓库中未被任何项目引用的包，不影响现有工程依赖。")
    case .uv: String(appLocalized: "仅通过 uv cache prune 清理未被引用的缓存 wheel 与构建产物，不影响当前虚拟环境。")
    }
  }

  var commandSummary: String {
    switch self {
    case .docker: "docker builder prune --force"
    case .pnpm: "pnpm store prune"
    case .uv: "uv cache prune"
    }
  }
}

struct DevToolPreview: Identifiable, Equatable, Sendable {
  let id: UUID
  let kind: DevToolKind
  let installed: Bool
  let version: String?
  let contextOrPath: String?
  let estimatedBytes: UInt64?
  let reclaimableBytes: UInt64?
  let canExecute: Bool
  let restriction: String?
  let statusMessage: String
  let createdAt: Date
  let fingerprint: String
}

enum DevToolSizeParser {
  private static let sizeRegex = try! NSRegularExpression(
    pattern: #"([0-9]+(?:\.[0-9]+)?)\s*([KMGT]i?B|B)"#
  )

  static func parseBytes(_ text: String) -> UInt64? {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty,
          let match = sizeRegex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
          let numberRange = Range(match.range(at: 1), in: cleaned),
          let unitRange = Range(match.range(at: 2), in: cleaned),
          let value = Double(cleaned[numberRange]) else {
      return nil
    }
    let unit = String(cleaned[unitRange])
    let multiplier: Double
    switch unit {
    case "B": multiplier = 1
    case "KB": multiplier = 1_000
    case "KiB": multiplier = 1_024
    case "MB": multiplier = 1_000_000
    case "MiB": multiplier = 1_048_576
    case "GB": multiplier = 1_000_000_000
    case "GiB": multiplier = 1_073_741_824
    case "TB": multiplier = 1_000_000_000_000
    case "TiB": multiplier = 1_099_511_627_776
    default: return nil
    }
    let bytes = value * multiplier
    guard bytes.isFinite, bytes >= 0, bytes < Double(UInt64.max) else { return nil }
    return UInt64(bytes)
  }

  static func fingerprint(_ parts: [String]) -> String {
    let joined = parts.joined(separator: "\n")
    return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static func directoryBytes(at url: URL, scanner: DiskUsageScanner = DiskUsageScanner(maximumEntries: 50_000, maximumDuration: 6)) async -> (bytes: UInt64?, incomplete: Bool) {
    let standardized = url.standardizedFileURL
    guard FileManager.default.fileExists(atPath: standardized.path),
          standardized.resolvingSymlinksInPath().path == standardized.path else {
      return (nil, true)
    }
    do {
      let snapshot = try await scanner.scan(standardized)
      return (snapshot.root.allocatedBytes, snapshot.root.incomplete)
    } catch {
      return (nil, true)
    }
  }
}

enum DevToolCleanupError: LocalizedError, Equatable {
  case notInstalled(String)
  case remoteContext(String)
  case stalePreview
  case commandFailed(String)

  var errorDescription: String? {
    switch self {
    case .notInstalled(let name): String(format: String(appLocalized: "未检测到 %@；请按需自行安装后再检查。"), name)
    case .remoteContext(let name): String(format: String(appLocalized: "检测到非本机 Docker 上下文（%@），出于安全考虑仅提供只读提示，禁止清理。"), name)
    case .stalePreview: String(appLocalized: "开发工具预览已变化或过期，请重新检查后再确认。")
    case .commandFailed(let detail): detail
    }
  }
}

actor DockerBuildCacheClient: CleanupEngine {
  typealias Run = @Sendable (URL, [String], Duration) async throws -> CleanupCommandResult
  typealias Capacity = @Sendable () async -> Int64?

  private let discoverExecutable: @Sendable () -> URL?
  private let run: Run
  private let capacity: Capacity
  private var latestPreview: DevToolPreview?
  private var preparedPlans: [UUID: CleanupPlan] = [:]
  private var executedPlanIDs: Set<UUID> = []
  private var busy = false

  init(
    discoverExecutable: @escaping @Sendable () -> URL? = {
      [
        "/opt/homebrew/bin/docker",
        "/usr/local/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
      ].first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(filePath: $0) }
    },
    run: @escaping Run = { executable, arguments, timeout in
      try await CleanupCommandProcess(timeout: timeout, maximumOutput: 262_144)
        .run(executable: executable, arguments: arguments, environment: HomebrewCleanupClient.environment())
    },
    capacity: @escaping Capacity = { CleanupVolumeSpace.availableBytes() }
  ) {
    self.discoverExecutable = discoverExecutable
    self.run = run
    self.capacity = capacity
  }

  func capabilities() async -> CleanupEngineCapabilities {
    let installed = discoverExecutable() != nil
    return CleanupEngineCapabilities(
      id: DevToolKind.docker.engineID,
      name: DevToolKind.docker.title,
      installed: installed,
      version: latestPreview?.version,
      supportedActions: installed ? [.toolManagedCleanup] : [.reviewOnly],
      supportsReadOnlyScan: installed,
      supportsStructuredPreview: installed,
      supportsObjectExecution: false,
      supportsSourceExecution: installed,
      restriction: installed ? latestPreview?.restriction : String(appLocalized: "未安装 Docker CLI")
    )
  }

  func preview() async throws -> DevToolPreview {
    guard !busy else { throw DevToolCleanupError.stalePreview }
    busy = true
    defer { busy = false }
    let preview = try await capturePreview()
    latestPreview = preview
    return preview
  }

  func cleanup(previewID: UUID) async throws -> CleanupReceipt {
    guard !busy, let expected = latestPreview, expected.id == previewID,
          Date().timeIntervalSince(expected.createdAt) < 300,
          expected.canExecute else {
      throw DevToolCleanupError.stalePreview
    }
    busy = true
    defer { busy = false }
    let refreshed = try await capturePreview()
    guard refreshed.canExecute, refreshed.fingerprint == expected.fingerprint else {
      throw DevToolCleanupError.stalePreview
    }
    guard let executable = discoverExecutable() else {
      throw DevToolCleanupError.notInstalled(DevToolKind.docker.title)
    }
    let before = await capacity()
    let result = try await run(executable, ["builder", "prune", "--force"], .seconds(60))
    let after = await capacity()
    guard result.status == 0 else {
      throw DevToolCleanupError.commandFailed(Self.combined(result))
    }
    let toolBytes = Self.parseReclaimedSpace(from: Self.combined(result))
    latestPreview = nil
    return CleanupReceipt(
      planID: previewID,
      engineID: DevToolKind.docker.engineID,
      executedAt: .now,
      actionKind: .toolManagedCleanup,
      succeededCount: 1,
      skippedCount: 0,
      failedCount: 0,
      toolReportedBytes: toolBytes,
      availableSpaceBefore: before,
      availableSpaceAfter: after,
      availableSpaceDelta: CleanupVolumeSpace.delta(before: before, after: after),
      failures: [],
      summary: String(appLocalized: "Docker Build Cache 清理完成（容器、镜像与数据卷未触碰）。")
    )
  }

  func scan() async throws -> CleanupScanReport {
    let preview = try await preview()
    preparedPlans.removeAll()
    let items: [CleanupPlanItem] = preview.canExecute || preview.estimatedBytes != nil
      ? [CleanupPlanItem(
          id: preview.id,
          sourceID: DevToolKind.docker.rawValue,
          title: preview.contextOrPath ?? "Docker Build Cache",
          category: DevToolKind.docker.title,
          bytes: preview.reclaimableBytes ?? preview.estimatedBytes ?? 0,
          actionKind: preview.canExecute ? .toolManagedCleanup : .reviewOnly,
          reason: preview.statusMessage,
          rebuildCost: String(appLocalized: "下次 docker build 需重新构建部分缓存层。"),
          ageDays: nil,
          path: nil
        )]
      : []
    let summary = CleanupSourceSummary(
      id: DevToolKind.docker.rawValue,
      title: DevToolKind.docker.title,
      candidateCount: items.count,
      estimatedBytes: preview.reclaimableBytes ?? preview.estimatedBytes ?? 0,
      incomplete: !preview.canExecute,
      incompleteReason: preview.restriction
    )
    return CleanupScanReport(
      scanID: preview.id,
      engineID: DevToolKind.docker.engineID,
      scannedAt: preview.createdAt,
      items: items,
      sourceSummaries: [summary],
      incomplete: !preview.canExecute
    )
  }

  func prepare(scanID: UUID, selectedIDs: Set<UUID>) async throws -> CleanupPlan {
    guard let preview = latestPreview, preview.id == scanID else { throw CleanupEngineError.scanNotFound }
    guard preview.canExecute else {
      throw CleanupEngineError.unsupportedAction(preview.restriction ?? preview.statusMessage)
    }
    guard selectedIDs.contains(preview.id) else { throw CleanupEngineError.emptySelection }
    let bytes = preview.reclaimableBytes ?? preview.estimatedBytes ?? 0
    let item = CleanupPlanItem(
      id: preview.id,
      sourceID: DevToolKind.docker.rawValue,
      title: preview.contextOrPath ?? "Docker Build Cache",
      category: DevToolKind.docker.title,
      bytes: bytes,
      actionKind: .toolManagedCleanup,
      reason: preview.statusMessage,
      rebuildCost: String(appLocalized: "仅清理构建缓存；下次构建可能变慢。"),
      ageDays: nil,
      path: nil
    )
    let plan = CleanupPlan(
      id: preview.id,
      scanID: preview.id,
      engineID: DevToolKind.docker.engineID,
      createdAt: preview.createdAt,
      expiresAt: preview.createdAt.addingTimeInterval(300),
      items: [item],
      sourceSummaries: [CleanupSourceSummary(
        id: DevToolKind.docker.rawValue,
        title: DevToolKind.docker.title,
        candidateCount: 1,
        estimatedBytes: bytes,
        incomplete: false,
        incompleteReason: nil
      )],
      incomplete: false,
      totalEstimatedBytes: bytes
    )
    preparedPlans[plan.id] = plan
    return plan
  }

  func run(approvedPlanID: UUID) async throws -> CleanupReceipt {
    if executedPlanIDs.contains(approvedPlanID) { throw CleanupEngineError.alreadyExecuted }
    guard let plan = preparedPlans.removeValue(forKey: approvedPlanID) else { throw CleanupEngineError.planNotFound }
    guard !plan.isExpired() else { throw CleanupEngineError.planExpired }
    executedPlanIDs.insert(approvedPlanID)
    return try await cleanup(previewID: approvedPlanID)
  }

  private func capturePreview() async throws -> DevToolPreview {
    guard let executable = discoverExecutable() else {
      return DevToolPreview(
        id: UUID(), kind: .docker, installed: false, version: nil, contextOrPath: nil,
        estimatedBytes: nil, reclaimableBytes: nil, canExecute: false,
        restriction: String(appLocalized: "未安装"), statusMessage: String(appLocalized: "未检测到 Docker CLI"),
        createdAt: .now, fingerprint: "missing"
      )
    }
    let versionOut = try await run(executable, ["--version"], .seconds(10))
    let version = versionOut.output.trimmingCharacters(in: .whitespacesAndNewlines)

    let contextOut = try await run(executable, ["context", "inspect", "--format", "{{.Name}} {{.Endpoints.docker.Host}}"], .seconds(10))
    let contextLine = contextOut.output.trimmingCharacters(in: .whitespacesAndNewlines)
    let contextParts = contextLine.split(separator: " ", maxSplits: 1).map(String.init)
    let contextName = contextParts.first ?? "default"
    let endpoint = contextParts.dropFirst().first ?? ""
    if contextOut.status != 0 || endpoint.isEmpty || !endpoint.hasPrefix("unix:///") {
      let restriction = String(format: String(appLocalized: "仅支持本机 unix socket 上下文（当前：%@）"), contextLine.isEmpty ? "unknown" : contextLine)
      return DevToolPreview(
        id: UUID(), kind: .docker, installed: true, version: version.isEmpty ? nil : version,
        contextOrPath: contextLine.isEmpty ? nil : contextLine, estimatedBytes: nil, reclaimableBytes: nil,
        canExecute: false, restriction: restriction, statusMessage: restriction,
        createdAt: .now, fingerprint: DevToolSizeParser.fingerprint([version, contextLine, "remote"])
      )
    }

    let dfOut = try await run(executable, ["system", "df", "--format", "{{json .}}"], .seconds(15))
    let combined = Self.combined(dfOut)
    if dfOut.status != 0 {
      let offline = combined.localizedCaseInsensitiveContains("connect")
        || combined.localizedCaseInsensitiveContains("daemon")
      let msg = offline
        ? String(appLocalized: "Docker 守护进程未运行，请启动后重新检查。")
        : String(appLocalized: "读取 Docker 空间失败：") + String(combined.prefix(200))
      return DevToolPreview(
        id: UUID(), kind: .docker, installed: true, version: version.isEmpty ? nil : version,
        contextOrPath: "\(contextName) (\(endpoint))", estimatedBytes: nil, reclaimableBytes: nil,
        canExecute: false, restriction: msg, statusMessage: msg,
        createdAt: .now, fingerprint: DevToolSizeParser.fingerprint([version, contextLine, "offline"])
      )
    }

    struct DockerDFRow: Decodable {
      let type: String
      let size: String?
      let reclaimable: String?
      let totalCount: String?

      enum CodingKeys: String, CodingKey {
        case type = "Type"
        case size = "Size"
        case reclaimable = "Reclaimable"
        case totalCount = "TotalCount"
      }
    }

    var buildCacheRow: DockerDFRow?
    for line in dfOut.output.split(separator: "\n") {
      guard let data = line.data(using: .utf8),
            let row = try? JSONDecoder().decode(DockerDFRow.self, from: data),
            row.type == "Build Cache" else {
        continue
      }
      buildCacheRow = row
      break
    }

    let sizeBytes = buildCacheRow?.size.flatMap(DevToolSizeParser.parseBytes) ?? 0
    let reclaimableBytes = buildCacheRow?.reclaimable.flatMap(DevToolSizeParser.parseBytes) ?? 0
    let canExecute = reclaimableBytes > 0
    let status = canExecute
      ? String(format: String(appLocalized: "可回收 Build Cache 约 %@（总计 %@）"),
               SystemMetricFormat.bytes(reclaimableBytes), SystemMetricFormat.bytes(sizeBytes))
      : String(appLocalized: "当前无需要清理的 Build Cache。")
    return DevToolPreview(
      id: UUID(),
      kind: .docker,
      installed: true,
      version: version.isEmpty ? nil : version,
      contextOrPath: "\(contextName) (\(endpoint))",
      estimatedBytes: sizeBytes,
      reclaimableBytes: reclaimableBytes,
      canExecute: canExecute,
      restriction: canExecute ? nil : status,
      statusMessage: status,
      createdAt: .now,
      fingerprint: DevToolSizeParser.fingerprint([version, contextLine, "\(sizeBytes)", "\(reclaimableBytes)"])
    )
  }

  private static func parseReclaimedSpace(from output: String) -> UInt64? {
    for line in output.split(separator: "\n").map(String.init) {
      if line.localizedCaseInsensitiveContains("Total reclaimed space") {
        return DevToolSizeParser.parseBytes(line)
      }
    }
    return nil
  }

  private static func combined(_ result: CleanupCommandResult) -> String {
    [result.output, result.diagnostics].filter { !$0.isEmpty }.joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

actor DirectoryCacheToolClient: CleanupEngine {
  typealias Run = @Sendable (URL, [String], Duration) async throws -> CleanupCommandResult
  typealias Capacity = @Sendable () async -> Int64?
  typealias MeasureDirectory = @Sendable (URL) async -> (bytes: UInt64?, incomplete: Bool)

  let kind: DevToolKind
  private let discoverExecutable: @Sendable () -> URL?
  private let pathArguments: [String]
  private let pruneArguments: [String]
  private let run: Run
  private let capacity: Capacity
  private let measureDirectory: MeasureDirectory
  private var latestPreview: DevToolPreview?
  private var preparedPlans: [UUID: CleanupPlan] = [:]
  private var executedPlanIDs: Set<UUID> = []
  private var busy = false

  init(
    kind: DevToolKind,
    discoverExecutable: @escaping @Sendable () -> URL?,
    pathArguments: [String],
    pruneArguments: [String],
    run: @escaping Run = { executable, arguments, timeout in
      try await CleanupCommandProcess(timeout: timeout, maximumOutput: 262_144)
        .run(executable: executable, arguments: arguments, environment: HomebrewCleanupClient.environment())
    },
    capacity: @escaping Capacity = { CleanupVolumeSpace.availableBytes() },
    measureDirectory: @escaping MeasureDirectory = { await DevToolSizeParser.directoryBytes(at: $0) }
  ) {
    self.kind = kind
    self.discoverExecutable = discoverExecutable
    self.pathArguments = pathArguments
    self.pruneArguments = pruneArguments
    self.run = run
    self.capacity = capacity
    self.measureDirectory = measureDirectory
  }

  static func pnpm(
    discoverExecutable: @escaping @Sendable () -> URL? = {
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      return [
        home + "/Library/pnpm/pnpm",
        "/opt/homebrew/bin/pnpm",
        "/usr/local/bin/pnpm",
      ].first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(filePath: $0) }
    },
    run: @escaping Run = { executable, arguments, timeout in
      try await CleanupCommandProcess(timeout: timeout, maximumOutput: 262_144)
        .run(executable: executable, arguments: arguments, environment: HomebrewCleanupClient.environment())
    },
    capacity: @escaping Capacity = { CleanupVolumeSpace.availableBytes() },
    measureDirectory: @escaping MeasureDirectory = { await DevToolSizeParser.directoryBytes(at: $0) }
  ) -> DirectoryCacheToolClient {
    DirectoryCacheToolClient(
      kind: .pnpm,
      discoverExecutable: discoverExecutable,
      pathArguments: ["store", "path"],
      pruneArguments: ["store", "prune"],
      run: run,
      capacity: capacity,
      measureDirectory: measureDirectory
    )
  }

  static func uv(
    discoverExecutable: @escaping @Sendable () -> URL? = {
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      return [
        home + "/.local/bin/uv",
        home + "/.cargo/bin/uv",
        "/opt/homebrew/bin/uv",
        "/usr/local/bin/uv",
      ].first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(filePath: $0) }
    },
    run: @escaping Run = { executable, arguments, timeout in
      try await CleanupCommandProcess(timeout: timeout, maximumOutput: 262_144)
        .run(executable: executable, arguments: arguments, environment: HomebrewCleanupClient.environment())
    },
    capacity: @escaping Capacity = { CleanupVolumeSpace.availableBytes() },
    measureDirectory: @escaping MeasureDirectory = { await DevToolSizeParser.directoryBytes(at: $0) }
  ) -> DirectoryCacheToolClient {
    DirectoryCacheToolClient(
      kind: .uv,
      discoverExecutable: discoverExecutable,
      pathArguments: ["cache", "dir"],
      pruneArguments: ["cache", "prune"],
      run: run,
      capacity: capacity,
      measureDirectory: measureDirectory
    )
  }

  func capabilities() async -> CleanupEngineCapabilities {
    let installed = discoverExecutable() != nil
    return CleanupEngineCapabilities(
      id: kind.engineID,
      name: kind.title,
      installed: installed,
      version: latestPreview?.version,
      supportedActions: installed ? [.toolManagedCleanup] : [.reviewOnly],
      supportsReadOnlyScan: installed,
      supportsStructuredPreview: installed,
      supportsObjectExecution: false,
      supportsSourceExecution: installed,
      restriction: installed ? latestPreview?.restriction : String(appLocalized: "未安装")
    )
  }

  func preview() async throws -> DevToolPreview {
    guard !busy else { throw DevToolCleanupError.stalePreview }
    busy = true
    defer { busy = false }
    let preview = try await capturePreview()
    latestPreview = preview
    return preview
  }

  func cleanup(previewID: UUID) async throws -> CleanupReceipt {
    guard !busy, let expected = latestPreview, expected.id == previewID,
          Date().timeIntervalSince(expected.createdAt) < 300,
          expected.canExecute else {
      throw DevToolCleanupError.stalePreview
    }
    busy = true
    defer { busy = false }
    let refreshed = try await capturePreview()
    guard refreshed.canExecute, refreshed.fingerprint == expected.fingerprint else {
      throw DevToolCleanupError.stalePreview
    }
    guard let executable = discoverExecutable() else {
      throw DevToolCleanupError.notInstalled(kind.title)
    }
    let before = await capacity()
    let result = try await run(executable, pruneArguments, .seconds(60))
    let after = await capacity()
    guard result.status == 0 else {
      let combined = [result.output, result.diagnostics].filter { !$0.isEmpty }.joined(separator: "\n")
      throw DevToolCleanupError.commandFailed(combined)
    }
    let afterMeasurement: (bytes: UInt64?, incomplete: Bool)?
    if let path = refreshed.contextOrPath {
      afterMeasurement = await measureDirectory(URL(filePath: path))
    } else {
      afterMeasurement = nil
    }
    let reportedDelta: UInt64?
    if let beforeBytes = refreshed.estimatedBytes, let afterBytes = afterMeasurement?.bytes, beforeBytes >= afterBytes {
      reportedDelta = beforeBytes - afterBytes
    } else {
      reportedDelta = nil
    }
    latestPreview = nil
    return CleanupReceipt(
      planID: previewID,
      engineID: kind.engineID,
      executedAt: .now,
      actionKind: .toolManagedCleanup,
      succeededCount: 1,
      skippedCount: 0,
      failedCount: 0,
      toolReportedBytes: reportedDelta,
      availableSpaceBefore: before,
      availableSpaceAfter: after,
      availableSpaceDelta: CleanupVolumeSpace.delta(before: before, after: after),
      failures: [],
      summary: String(format: String(appLocalized: "%@ 已执行官方 prune 清理。"), kind.title)
    )
  }

  func scan() async throws -> CleanupScanReport {
    let preview = try await preview()
    preparedPlans.removeAll()
    let item = CleanupPlanItem(
      id: preview.id,
      sourceID: kind.rawValue,
      title: preview.contextOrPath ?? kind.title,
      category: kind.title,
      bytes: preview.estimatedBytes ?? 0,
      actionKind: preview.canExecute ? .toolManagedCleanup : .reviewOnly,
      reason: preview.statusMessage,
      rebuildCost: kind.protectionNote,
      ageDays: nil,
      path: preview.contextOrPath
    )
    let summary = CleanupSourceSummary(
      id: kind.rawValue,
      title: kind.title,
      candidateCount: preview.installed ? 1 : 0,
      estimatedBytes: preview.estimatedBytes ?? 0,
      incomplete: !preview.canExecute,
      incompleteReason: preview.restriction
    )
    return CleanupScanReport(
      scanID: preview.id,
      engineID: kind.engineID,
      scannedAt: preview.createdAt,
      items: preview.installed ? [item] : [],
      sourceSummaries: [summary],
      incomplete: !preview.canExecute
    )
  }

  func prepare(scanID: UUID, selectedIDs: Set<UUID>) async throws -> CleanupPlan {
    guard let preview = latestPreview, preview.id == scanID else { throw CleanupEngineError.scanNotFound }
    guard preview.canExecute else {
      throw CleanupEngineError.unsupportedAction(preview.restriction ?? preview.statusMessage)
    }
    guard selectedIDs.contains(preview.id) else { throw CleanupEngineError.emptySelection }
    let bytes = preview.estimatedBytes ?? 0
    let item = CleanupPlanItem(
      id: preview.id,
      sourceID: kind.rawValue,
      title: preview.contextOrPath ?? kind.title,
      category: kind.title,
      bytes: bytes,
      actionKind: .toolManagedCleanup,
      reason: kind.commandSummary,
      rebuildCost: kind.protectionNote,
      ageDays: nil,
      path: preview.contextOrPath
    )
    let plan = CleanupPlan(
      id: preview.id,
      scanID: preview.id,
      engineID: kind.engineID,
      createdAt: preview.createdAt,
      expiresAt: preview.createdAt.addingTimeInterval(300),
      items: [item],
      sourceSummaries: [CleanupSourceSummary(
        id: kind.rawValue,
        title: kind.title,
        candidateCount: 1,
        estimatedBytes: bytes,
        incomplete: false,
        incompleteReason: nil
      )],
      incomplete: false,
      totalEstimatedBytes: bytes
    )
    preparedPlans[plan.id] = plan
    return plan
  }

  func run(approvedPlanID: UUID) async throws -> CleanupReceipt {
    if executedPlanIDs.contains(approvedPlanID) { throw CleanupEngineError.alreadyExecuted }
    guard let plan = preparedPlans.removeValue(forKey: approvedPlanID) else { throw CleanupEngineError.planNotFound }
    guard !plan.isExpired() else { throw CleanupEngineError.planExpired }
    executedPlanIDs.insert(approvedPlanID)
    return try await cleanup(previewID: approvedPlanID)
  }

  private func capturePreview() async throws -> DevToolPreview {
    guard let executable = discoverExecutable() else {
      return DevToolPreview(
        id: UUID(), kind: kind, installed: false, version: nil, contextOrPath: nil,
        estimatedBytes: nil, reclaimableBytes: nil, canExecute: false,
        restriction: String(appLocalized: "未安装"), statusMessage: String(format: String(appLocalized: "未检测到 %@"), kind.title),
        createdAt: .now, fingerprint: "missing"
      )
    }
    let versionOut = try await run(executable, ["--version"], .seconds(10))
    let version = versionOut.output.trimmingCharacters(in: .whitespacesAndNewlines)
    let pathOut = try await run(executable, pathArguments, .seconds(10))
    let pathText = pathOut.output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard pathOut.status == 0, !pathText.isEmpty else {
      let msg = String(format: String(appLocalized: "无法读取 %@ 目录路径。"), kind.title)
      return DevToolPreview(
        id: UUID(), kind: kind, installed: true, version: version.isEmpty ? nil : version,
        contextOrPath: nil, estimatedBytes: nil, reclaimableBytes: nil, canExecute: false,
        restriction: msg, statusMessage: msg,
        createdAt: .now, fingerprint: DevToolSizeParser.fingerprint([version, "no-path"])
      )
    }
    let dirURL = URL(filePath: pathText)
    let measured = await measureDirectory(dirURL)
    let canExecute = (measured.bytes ?? 0) > 0
    let status: String
    if let bytes = measured.bytes {
      let prefix = measured.incomplete ? "≥ " : ""
      status = String(format: String(appLocalized: "当前目录占用 %1$@%2$@（prune 仅移除未引用缓存）"),
                      prefix, SystemMetricFormat.bytes(bytes))
    } else {
      status = String(appLocalized: "缓存目录尚未创建或无法读取。")
    }
    return DevToolPreview(
      id: UUID(),
      kind: kind,
      installed: true,
      version: version.isEmpty ? nil : version,
      contextOrPath: pathText,
      estimatedBytes: measured.bytes,
      reclaimableBytes: nil,
      canExecute: canExecute,
      restriction: canExecute ? nil : status,
      statusMessage: status,
      createdAt: .now,
      fingerprint: DevToolSizeParser.fingerprint([version, pathText, "\(measured.bytes ?? 0)"])
    )
  }
}
