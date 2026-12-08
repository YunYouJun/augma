import Foundation

enum DiskUsageMetric: String, CaseIterable {
  case allocated, logical

  var title: String {
    switch self {
    case .allocated: String(appLocalized: "磁盘分配")
    case .logical: String(appLocalized: "逻辑大小")
    }
  }
}

struct DiskUsageNode: Identifiable, Equatable, Sendable {
  let url: URL
  let isDirectory: Bool
  var logicalBytes: UInt64 = 0
  var allocatedBytes: UInt64 = 0
  var fileCount = 0
  var incomplete = false
  var children: [DiskUsageNode] = []
  var id: String { url.path }

  func bytes(_ metric: DiskUsageMetric) -> UInt64 {
    metric == .allocated ? allocatedBytes : logicalBytes
  }

  func find(_ path: String) -> Self? {
    if id == path { return self }
    for child in children where child.isDirectory {
      if let found = child.find(path) { return found }
    }
    return nil
  }

  func largestDirectories(metric: DiskUsageMetric, limit: Int = 20) -> [Self] {
    Self.topNodes(limit: limit, metric: metric) { emit in
      func visit(_ node: Self) {
        for child in node.children where child.isDirectory {
          emit(child)
          visit(child)
        }
      }
      visit(self)
    }
  }

  func largestFiles(metric: DiskUsageMetric, limit: Int = 20) -> [Self] {
    Self.topNodes(limit: limit, metric: metric) { emit in
      func visit(_ node: Self) {
        for child in node.children {
          if child.isDirectory {
            visit(child)
          } else {
            emit(child)
          }
        }
      }
      visit(self)
    }
  }

  private static func isHigherRanked(_ lhs: Self, than rhs: Self, metric: DiskUsageMetric) -> Bool {
    let leftBytes = lhs.bytes(metric)
    let rightBytes = rhs.bytes(metric)
    return leftBytes == rightBytes ? lhs.id < rhs.id : leftBytes > rightBytes
  }

  private static func topNodes(
    limit: Int,
    metric: DiskUsageMetric,
    collect: ((Self) -> Void) -> Void
  ) -> [Self] {
    guard limit > 0 else { return [] }
    var top: [Self] = []
    top.reserveCapacity(limit + 1)
    collect { candidate in
      if top.count == limit, let tail = top.last, !isHigherRanked(candidate, than: tail, metric: metric) {
        return
      }
      var low = 0
      var high = top.count
      while low < high {
        let mid = (low + high) / 2
        if isHigherRanked(candidate, than: top[mid], metric: metric) {
          high = mid
        } else {
          low = mid + 1
        }
      }
      top.insert(candidate, at: low)
      if top.count > limit {
        top.removeLast()
      }
    }
    return top
  }
}

struct DiskUsageIssue: Identifiable, Equatable, Sendable {
  enum Reason: Sendable {
    case unreadable, changed, differentVolume, entryLimit, timeLimit, depthLimit

    var title: String {
      switch self {
      case .unreadable: String(appLocalized: "无法读取")
      case .changed: String(appLocalized: "扫描期间发生变化")
      case .differentVolume: String(appLocalized: "已跳过其他磁盘卷")
      case .entryLimit: String(appLocalized: "已达到条目上限")
      case .timeLimit: String(appLocalized: "已达到时间上限")
      case .depthLimit: String(appLocalized: "已达到目录深度上限")
      }
    }
  }
  let path: String
  let reason: Reason
  var id: String { path + String(describing: reason) }
}

struct DiskUsageProgress: Sendable {
  var entries = 0
  var logicalBytes: UInt64 = 0
}

struct DiskUsageSnapshot: Equatable, Sendable {
  let root: DiskUsageNode
  let checkedAt: Date
  let entries: Int
  let skippedSymlinks: Int
  let duplicateFiles: Int
  let skippedSpecialFiles: Int
  let issues: [DiskUsageIssue]
  let omittedIssues: Int
}

protocol DiskUsageScanning: Sendable {
  func scan(_ root: URL, progress: @escaping @Sendable (DiskUsageProgress) -> Void) async throws -> DiskUsageSnapshot
}

enum DiskUsageError: LocalizedError {
  case invalidRoot, unreadable
  var errorDescription: String? {
    switch self {
    case .invalidRoot: String(appLocalized: "请选择可直接访问的文件夹，符号链接不能作为扫描范围。")
    case .unreadable: String(appLocalized: "无法读取所选文件夹，请检查访问权限或重新选择。")
    }
  }
}
