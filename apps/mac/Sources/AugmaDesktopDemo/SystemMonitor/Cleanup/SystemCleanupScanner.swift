import CryptoKit
import Darwin
import Foundation

enum CleanupCategory: String, CaseIterable, Sendable {
  case installers, xcode

  var title: String {
    switch self {
    case .installers: String(appLocalized: "旧安装包")
    case .xcode: String(appLocalized: "Xcode 构建缓存")
    }
  }

  var rebuildCostDescription: String {
    switch self {
    case .installers: String(appLocalized: "移入废纸篓；如需安装需保留或重新下载镜像。")
    case .xcode: String(appLocalized: "移入废纸篓；相关工程下次打开需重新编译构建。")
    }
  }
}

struct CleanupCandidate: Identifiable, Sendable {
  let id: UUID
  let url: URL
  let category: CleanupCategory
  let bytes: UInt64
  let fingerprint: String
  var ageDays: Int = 7
  var reason: String = ""
  var rebuildCost: String = ""
}

struct CleanupScan: Sendable {
  var scanID: UUID = UUID()
  var scannedAt: Date = .now
  var candidates: [CleanupCandidate]
  var sourceSummaries: [CleanupSourceSummary] = []
  var incomplete = false
}

struct CleanupOutcome: Sendable {
  var moved: Set<UUID> = []
  var failures: [String] = []
  var availableSpaceBefore: Int64? = nil
  var availableSpaceAfter: Int64? = nil
  var availableSpaceDelta: Int64? { CleanupVolumeSpace.delta(before: availableSpaceBefore, after: availableSpaceAfter) }
}

/// On-demand, bounded metadata reads. Only candidates issued by this scanner can be trashed.
actor SystemCleanupScanner {
  typealias Trash = @Sendable (URL) throws -> Void
  private let home: URL
  private let trash: Trash
  private let maximumEntries: Int
  private let maximumDuration: TimeInterval
  private let now: @Sendable () -> Date
  private let capacity: @Sendable (URL) -> Int64?
  private var catalog: [UUID: CleanupCandidate] = [:]
  private let files = FileManager.default

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
       maximumEntries: Int = 50_000, maximumDuration: TimeInterval = 8,
       now: @escaping @Sendable () -> Date = { .now },
       capacity: @escaping @Sendable (URL) -> Int64? = { CleanupVolumeSpace.availableBytes(at: $0) },
       trash: @escaping Trash = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
    self.home = home.standardizedFileURL.resolvingSymlinksInPath()
    self.maximumEntries = maximumEntries
    self.maximumDuration = maximumDuration
    self.now = now
    self.capacity = capacity
    self.trash = trash
  }

  func scan() throws -> CleanupScan {
    catalog = [:]
    let scanDate = now()
    var allCandidates: [CleanupCandidate] = []
    var summaries: [CleanupSourceSummary] = []
    var anyIncomplete = false

    for category in CleanupCategory.allCases {
      let root = root(for: category)
      guard files.fileExists(atPath: root.path) else {
        summaries.append(CleanupSourceSummary(
          id: category.rawValue,
          title: category.title,
          candidateCount: 0,
          estimatedBytes: 0,
          incomplete: false,
          incompleteReason: nil
        ))
        continue
      }

      var sourceCandidates: [CleanupCandidate] = []
      var sourceIncomplete = false
      var incompleteReason: String?
      // Independent per-source budget so one huge directory never starves other sources.
      var budget = Budget(remaining: maximumEntries, deadline: .now.advanced(by: .seconds(maximumDuration)))
      do {
        try checkLocation(root)
        var unreadable = false
        guard let items = files.enumerator(at: root, includingPropertiesForKeys: nil,
          options: [.skipsSubdirectoryDescendants], errorHandler: { _, _ in unreadable = true; return false }) else {
          throw Failure.unreadable
        }
        for case let url as URL in items {
          try budget.consume()
          guard accepts(url, category: category) else { continue }
          do {
            let measurement = try measure(url, budget: &budget)
            guard measurement.latest < scanDate.addingTimeInterval(-7 * 86_400), measurement.bytes > 0 else { continue }
            let ageDays = max(7, Int(scanDate.timeIntervalSince(measurement.latest) / 86_400))
            let reason = String(format: String(appLocalized: "已超过 %lld 天未修改（%lld 天）"), Int64(ageDays), Int64(ageDays))
            let candidate = CleanupCandidate(
              id: UUID(),
              url: url,
              category: category,
              bytes: measurement.bytes,
              fingerprint: measurement.fingerprint,
              ageDays: ageDays,
              reason: reason,
              rebuildCost: category.rebuildCostDescription
            )
            sourceCandidates.append(candidate)
            if allCandidates.count + sourceCandidates.count >= 100 { throw Failure.limit }
          } catch is CancellationError { throw CancellationError() }
          catch Failure.limit { throw Failure.limit }
          catch let error {
            sourceIncomplete = true
            incompleteReason = incompleteReason ?? error.localizedDescription
          }
        }
        // FileManager enumerators can stop on an access error without throwing.
        if unreadable {
          sourceIncomplete = true
          incompleteReason = incompleteReason ?? Failure.unreadable.localizedDescription
        }
      } catch is CancellationError { throw CancellationError() }
      catch Failure.limit {
        sourceIncomplete = true
        incompleteReason = Failure.limit.localizedDescription
      }
      catch let error {
        sourceIncomplete = true
        incompleteReason = incompleteReason ?? error.localizedDescription
      }

      allCandidates.append(contentsOf: sourceCandidates)
      anyIncomplete = anyIncomplete || sourceIncomplete
      summaries.append(CleanupSourceSummary(
        id: category.rawValue,
        title: category.title,
        candidateCount: sourceCandidates.count,
        estimatedBytes: sourceCandidates.reduce(0) { $0 + $1.bytes },
        incomplete: sourceIncomplete,
        incompleteReason: incompleteReason
      ))
      if allCandidates.count >= 100 { break }
    }

    allCandidates.sort { $0.bytes > $1.bytes }
    catalog = Dictionary(uniqueKeysWithValues: allCandidates.map { ($0.id, $0) })
    return CleanupScan(
      scanID: UUID(),
      scannedAt: scanDate,
      candidates: allCandidates,
      sourceSummaries: summaries,
      incomplete: anyIncomplete
    )
  }

  func moveToTrash(ids: Set<UUID>) -> CleanupOutcome {
    let beforeSpace = capacity(home)
    var outcome = CleanupOutcome(availableSpaceBefore: beforeSpace)
    var budget = Budget(remaining: maximumEntries, deadline: .now.advanced(by: .seconds(maximumDuration)))
    for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let candidate = catalog[id] else {
        outcome.failures.append(String(appLocalized: "清理项已失效，请重新扫描。"))
        continue
      }
      do {
        let root = root(for: candidate.category)
        try checkLocation(root)
        guard candidate.url.deletingLastPathComponent().standardizedFileURL.path == root.path,
          accepts(candidate.url, category: candidate.category) else { throw Failure.changed }
        let measurement = try measure(candidate.url, budget: &budget)
        guard measurement.fingerprint == candidate.fingerprint,
          measurement.latest < now().addingTimeInterval(-7 * 86_400) else { throw Failure.changed }
        try trash(candidate.url)
        outcome.moved.insert(id)
        catalog[id] = nil
      } catch {
        outcome.failures.append(candidate.url.lastPathComponent + ": " + error.localizedDescription)
      }
    }
    outcome.availableSpaceAfter = capacity(home)
    return outcome
  }

  private func root(for category: CleanupCategory) -> URL {
    home.appendingPathComponent(category == .installers ? "Downloads" : "Library/Developer/Xcode/DerivedData")
  }

  private func accepts(_ url: URL, category: CleanupCategory) -> Bool {
    var info = stat()
    guard Darwin.lstat(url.path, &info) == 0 else { return false }
    let type = info.st_mode & S_IFMT
    switch category {
    case .installers: return type == S_IFREG && ["dmg", "pkg", "xip"].contains(url.pathExtension.lowercased())
    case .xcode: return type == S_IFDIR
    }
  }

  private func checkLocation(_ url: URL) throws {
    guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
      url.standardizedFileURL.path.hasPrefix(home.path + "/") else { throw Failure.changed }
  }

  private struct Measurement {
    var bytes: UInt64 = 0
    var latest = Date.distantPast
    var fingerprint = ""
  }

  private func measure(_ url: URL, budget: inout Budget) throws -> Measurement {
    try checkLocation(url)
    var rootInfo = stat()
    guard Darwin.lstat(url.path, &rootInfo) == 0 else { throw Failure.unreadable }
    let rootVolume = rootInfo.st_dev
    let rootType = rootInfo.st_mode & S_IFMT

    var result = Measurement()
    var records: [String] = []

    func recordEntry(path: String, info: stat) throws {
      let type = info.st_mode & S_IFMT
      let typeName: String
      switch type {
      case S_IFREG: typeName = FileAttributeType.typeRegular.rawValue
      case S_IFDIR: typeName = FileAttributeType.typeDirectory.rawValue
      case S_IFLNK: typeName = FileAttributeType.typeSymbolicLink.rawValue
      default: throw Failure.unreadable
      }
      guard info.st_dev == rootVolume else { throw Failure.unreadable }
      let mtime = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
        + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
      let btime: Date
      if info.st_birthtimespec.tv_sec > 0 {
        btime = Date(timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec)
          + TimeInterval(info.st_birthtimespec.tv_nsec) / 1_000_000_000)
      } else {
        btime = mtime
      }
      let size = UInt64(max(0, info.st_size))
      let inode = UInt64(info.st_ino)
      let destination: String
      if type == S_IFLNK {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = Darwin.readlink(path, &buffer, buffer.count - 1)
        guard length >= 0 else { throw Failure.unreadable }
        buffer[length] = 0
        let cStringLength = buffer.firstIndex(of: 0) ?? length
        let bytes = buffer[..<cStringLength].map { UInt8(bitPattern: $0) }
        destination = String(decoding: bytes, as: UTF8.self)
      } else {
        destination = ""
      }
      records.append("\(path)\u{0}\(typeName)\u{0}\(inode)\u{0}\(size)\u{0}\(mtime.timeIntervalSince1970)\u{0}\(btime.timeIntervalSince1970)\u{0}\(destination)")
      result.latest = max(result.latest, mtime, btime)
      if type == S_IFREG {
        let allocated = UInt64(max(0, info.st_blocks)) * 512
        result.bytes += allocated > 0 ? allocated : size
      }
    }

    try budget.consume()
    try recordEntry(path: url.path, info: rootInfo)

    if rootType == S_IFDIR {
      var unreadable = false
      guard let enumerator = files.enumerator(at: url, includingPropertiesForKeys: nil, options: [],
        errorHandler: { _, _ in unreadable = true; return false }) else { throw Failure.unreadable }
      for case let entry as URL in enumerator {
        // FileManager does not descend into symbolic links. Record the link itself,
        // never its destination; reject other filesystems in recordEntry().
        try budget.consume()
        var entryInfo = stat()
        guard Darwin.lstat(entry.path, &entryInfo) == 0 else { throw Failure.unreadable }
        try recordEntry(path: entry.path, info: entryInfo)
      }
      guard !unreadable else { throw Failure.unreadable }
    }
    try checkLocation(url)
    var hash = SHA256()
    for record in records.sorted() { hash.update(data: Data((record + "\n").utf8)) }
    result.fingerprint = hash.finalize().map { String(format: "%02x", $0) }.joined()
    return result
  }

  private struct Budget {
    var remaining: Int
    let deadline: ContinuousClock.Instant
    mutating func consume() throws {
      try Task.checkCancellation()
      guard remaining > 0, ContinuousClock.now < deadline else { throw Failure.limit }
      remaining -= 1
    }
  }

  private enum Failure: LocalizedError {
    case changed, unreadable, limit
    var errorDescription: String? {
      switch self {
      case .changed: String(appLocalized: "文件已变化或路径不安全，请重新扫描。")
      case .unreadable: String(appLocalized: "无法完整读取，已跳过此项。")
      case .limit: String(appLocalized: "已达到扫描上限，请稍后重新扫描。")
      }
    }
  }
}
