import Foundation

struct CzkawkaInstallation: Equatable, Sendable {
  var version: String?
  var homebrewAvailable: Bool
  var supported: Bool { version == CzkawkaToolClient.supportedVersion }
}

struct CzkawkaDuplicateGroup: Identifiable, Equatable, Sendable {
  let id: String
  let fileSize: UInt64
  let files: [URL]
  var potentialSavings: UInt64 {
    guard files.count > 1 else { return 0 }
    return fileSize * UInt64(files.count - 1)
  }
}

struct CzkawkaDuplicateReport: Equatable, Sendable {
  let scope: URL
  let groups: [CzkawkaDuplicateGroup]
  let totalDuplicateFiles: Int
  let totalPotentialSavings: UInt64
  let truncated: Bool

  static func parse(data: Data, scope: URL) throws -> CzkawkaDuplicateReport {
    guard data.count <= 4_194_304,
          let raw = try? JSONSerialization.jsonObject(with: data) else {
      throw CzkawkaToolError.invalidReport
    }

    let root = scope.standardizedFileURL.resolvingSymlinksInPath().path
    let prefix = root == "/" ? "/" : root + "/"

    struct RawFile {
      let path: String
      let size: UInt64
    }

    func extractRawFile(_ item: Any) -> RawFile? {
      guard let dict = item as? [String: Any],
            let path = dict["path"] as? String else { return nil }
      let size = (dict["size"] as? NSNumber)?.uint64Value ?? 0
      return RawFile(path: path, size: size)
    }

    var rawGroups: [[RawFile]] = []
    if let bySize = raw as? [String: Any] {
      for (key, value) in bySize {
        guard let list = value as? [Any] else { continue }
        let fallbackSize = UInt64(key) ?? 0
        if let first = list.first, first is [Any] {
          for groupAny in list {
            guard let groupItems = groupAny as? [Any] else { continue }
            let files = groupItems.compactMap { extractRawFile($0) }.map {
              RawFile(path: $0.path, size: $0.size > 0 ? $0.size : fallbackSize)
            }
            if files.count > 1 { rawGroups.append(files) }
          }
        } else {
          let files = list.compactMap { extractRawFile($0) }.map {
            RawFile(path: $0.path, size: $0.size > 0 ? $0.size : fallbackSize)
          }
          if files.count > 1 { rawGroups.append(files) }
        }
      }
    } else if let array = raw as? [Any] {
      for groupAny in array {
        guard let groupItems = groupAny as? [Any] else { continue }
        let files = groupItems.compactMap(extractRawFile)
        if files.count > 1 { rawGroups.append(files) }
      }
    } else {
      throw CzkawkaToolError.invalidReport
    }

    var validatedGroups: [CzkawkaDuplicateGroup] = []
    for rawGroup in rawGroups {
      var urls: [URL] = []
      var size: UInt64 = 0
      for item in rawGroup {
        let standardized = URL(filePath: item.path).standardizedFileURL.path
        guard standardized == item.path, standardized.hasPrefix(prefix) else {
          throw CzkawkaToolError.invalidReport
        }
        urls.append(URL(filePath: standardized))
        size = max(size, item.size)
      }
      urls.sort { $0.path < $1.path }
      let id = urls.first?.path ?? UUID().uuidString
      validatedGroups.append(CzkawkaDuplicateGroup(id: id, fileSize: size, files: urls))
    }

    validatedGroups.sort {
      if $0.potentialSavings != $1.potentialSavings { return $0.potentialSavings > $1.potentialSavings }
      return $0.id < $1.id
    }

    let truncated = validatedGroups.count > 50
    let limited = Array(validatedGroups.prefix(50))
    let totalFiles = validatedGroups.reduce(0) { $0 + $1.files.count }
    let totalSavings = validatedGroups.reduce(UInt64(0)) { $0 + $1.potentialSavings }

    return CzkawkaDuplicateReport(
      scope: scope.standardizedFileURL,
      groups: limited,
      totalDuplicateFiles: totalFiles,
      totalPotentialSavings: totalSavings,
      truncated: truncated
    )
  }
}

enum CzkawkaToolError: LocalizedError, Equatable {
  case missing, unsupported, homebrewMissing, environment, invalidScope, invalidReport, failed(String)

  var errorDescription: String? {
    switch self {
    case .missing: String(appLocalized: "请先在 Augma Link 的本地工具中安装 Czkawka CLI。")
    case .unsupported: String(appLocalized: "Czkawka 版本尚未适配，请保留当前版本或检查说明。")
    case .homebrewMissing: String(appLocalized: "需要已安装的 Homebrew；Augma 不会自动安装包管理器。")
    case .environment: String(appLocalized: "检测到 Homebrew 环境配置，请在终端安装 Czkawka 后刷新。")
    case .invalidScope: String(appLocalized: "请选择有效的本地目录进行重复文件只读扫描。")
    case .invalidReport: String(appLocalized: "无法验证 Czkawka 的扫描输出，已拒绝结果。")
    case .failed(let report): String(appLocalized: "Czkawka 操作未完成：") + "\n" + String(report.prefix(2_000))
    }
  }
}

protocol CzkawkaToolProviding: Sendable {
  func inspect() async throws -> CzkawkaInstallation
  func install() async throws -> CzkawkaInstallation
  func scanDuplicates(in scope: URL) async throws -> CzkawkaDuplicateReport
}

/// Read-only duplicate finder integration; never invokes automatic deletion flags.
actor CzkawkaToolClient: CzkawkaToolProviding {
  static let supportedVersion = "12.0.2"
  typealias Run = @Sendable (URL, [String], Duration) async throws -> CleanupCommandResult

  private let discoverExecutable: @Sendable () -> URL?
  private let brew: URL?
  private let controlledEnvironment: @Sendable () -> Bool
  private let run: Run

  init(
    discoverExecutable: @escaping @Sendable () -> URL? = {
      ["/opt/homebrew/bin/czkawka_cli", "/usr/local/bin/czkawka_cli"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
        .map { URL(filePath: $0) }
    },
    brew: URL? = HomebrewCleanupClient.installedExecutable(),
    controlledEnvironment: @escaping @Sendable () -> Bool = HomebrewCleanupClient.environmentIsControlled,
    run: @escaping Run = { executable, arguments, timeout in
      try await CleanupCommandProcess(timeout: timeout, maximumOutput: 4_194_304)
        .run(executable: executable, arguments: arguments, environment: HomebrewCleanupClient.environment())
    }
  ) {
    self.discoverExecutable = discoverExecutable
    self.brew = brew
    self.controlledEnvironment = controlledEnvironment
    self.run = run
  }

  func inspect() async throws -> CzkawkaInstallation {
    guard let executable = discoverExecutable() else {
      return CzkawkaInstallation(version: nil, homebrewAvailable: brew != nil)
    }
    let result = try await run(executable, ["--version"], .seconds(15))
    guard result.status == 0 else {
      throw CzkawkaToolError.failed(result.diagnostics)
    }
    let regex = try NSRegularExpression(pattern: #"(?<![\d.])(\d+\.\d+\.\d+)(?![\d.])"#)
    let version = regex.firstMatch(in: result.output, range: NSRange(result.output.startIndex..., in: result.output))
      .flatMap { Range($0.range(at: 1), in: result.output) }
      .map { String(result.output[$0]) }
    guard let version else { throw CzkawkaToolError.invalidReport }
    return CzkawkaInstallation(version: version, homebrewAvailable: brew != nil)
  }

  func install() async throws -> CzkawkaInstallation {
    let before = try await inspect()
    if before.version != nil { return before }
    guard let brew else { throw CzkawkaToolError.homebrewMissing }
    guard controlledEnvironment() else { throw CzkawkaToolError.environment }

    let info = try await run(brew, ["info", "--json=v2", "homebrew/core/czkawka"], .seconds(30))
    guard info.status == 0,
          let body = try? JSONSerialization.jsonObject(with: Data(info.output.utf8)) as? [String: Any],
          let formulae = body["formulae"] as? [[String: Any]], formulae.count == 1,
          formulae[0]["name"] as? String == "czkawka",
          formulae[0]["full_name"] as? String == "czkawka",
          formulae[0]["tap"] as? String == "homebrew/core",
          let versions = formulae[0]["versions"] as? [String: Any],
          versions["stable"] as? String == Self.supportedVersion else {
      throw CzkawkaToolError.unsupported
    }
    try Task.checkCancellation()
    guard controlledEnvironment() else { throw CzkawkaToolError.environment }

    let result = try await run(brew, ["install", "--formula", "homebrew/core/czkawka"], .seconds(300))
    guard result.status == 0 else {
      throw CzkawkaToolError.failed(result.output + "\n" + result.diagnostics)
    }
    let installed = try await inspect()
    guard installed.version != nil else { throw CzkawkaToolError.missing }
    return installed
  }

  func scanDuplicates(in scope: URL) async throws -> CzkawkaDuplicateReport {
    guard let executable = discoverExecutable() else { throw CzkawkaToolError.missing }
    guard try await inspect().supported else { throw CzkawkaToolError.unsupported }

    let standardized = scope.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard standardized.isFileURL,
          FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
          isDirectory.boolValue,
          standardized.resolvingSymlinksInPath().path == standardized.path else {
      throw CzkawkaToolError.invalidScope
    }

    let reportURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("augma-czkawka-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: reportURL) }

    let result = try await run(
      executable,
      ["dup", "-d", standardized.path, "--compact-file-to-save", reportURL.path],
      .seconds(60)
    )
    guard result.status == 0 else {
      throw CzkawkaToolError.failed([result.output, result.diagnostics].filter { !$0.isEmpty }.joined(separator: "\n"))
    }
    let data = try Data(contentsOf: reportURL)
    return try CzkawkaDuplicateReport.parse(data: data, scope: standardized)
  }
}
