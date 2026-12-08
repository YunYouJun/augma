import Combine
import Foundation

/// A window-owned, nonpersistent scan. Closing or changing scope cancels work and rejects late callbacks.
@MainActor
final class DiskUsageStore: ObservableObject {
  @Published private(set) var snapshot: DiskUsageSnapshot? {
    didSet { recomputeRankings() }
  }
  @Published private(set) var scanning = false
  @Published private(set) var progress = DiskUsageProgress()
  @Published private(set) var feedback = ""
  @Published private(set) var root: URL?
  @Published private(set) var focusedPath: String? {
    didSet { recomputeRankings() }
  }
  @Published var metric: DiskUsageMetric = .allocated {
    didSet { recomputeRankings() }
  }
  @Published private(set) var focusedNode: DiskUsageNode?
  @Published private(set) var topChildren: [DiskUsageNode] = []
  @Published private(set) var largestDirectories: [DiskUsageNode] = []
  @Published private(set) var largestFiles: [DiskUsageNode] = []
  private let scanner: any DiskUsageScanning
  private var request: Task<Void, Never>?
  private var generation = UUID()

  init(scanner: any DiskUsageScanning = DiskUsageScanner()) { self.scanner = scanner }

  private func recomputeRankings() {
    guard let snapshot else {
      focusedNode = nil
      topChildren = []
      largestDirectories = []
      largestFiles = []
      return
    }
    let node = focusedPath.flatMap { snapshot.root.find($0) } ?? snapshot.root
    focusedNode = node
    topChildren = Array(node.children.sorted {
      $0.bytes(metric) == $1.bytes(metric) ? $0.id < $1.id : $0.bytes(metric) > $1.bytes(metric)
    }.prefix(20))
    largestDirectories = node.largestDirectories(metric: metric)
    largestFiles = node.largestFiles(metric: metric)
  }

  func start(_ url: URL) {
    cancel()
    let root = url.standardizedFileURL
    self.root = root; snapshot = nil; focusedPath = nil; progress = .init(); feedback = ""
    scanning = true
    let generation = self.generation
    request = Task { [weak self, scanner] in
      do {
        let result = try await scanner.scan(root) { [weak self] update in
          Task { @MainActor [weak self] in
            guard let self, self.generation == generation, self.scanning else { return }
            self.progress = update
          }
        }
        guard let self, self.generation == generation, !Task.isCancelled else { return }
        self.snapshot = result; self.focusedPath = result.root.id; self.scanning = false
      } catch {
        guard let self, self.generation == generation, !Task.isCancelled else { return }
        self.feedback = error.localizedDescription; self.scanning = false
      }
    }
  }

  func focus(_ node: DiskUsageNode) {
    guard node.isDirectory, snapshot?.root.find(node.id) != nil else { return }
    focusedPath = node.id
  }

  func goUp() {
    guard let node = focusedNode, node.id != snapshot?.root.id,
      let parent = snapshot?.root.find(node.url.deletingLastPathComponent().path) else { return }
    focus(parent)
  }

  func cancel() {
    generation = UUID(); request?.cancel(); request = nil
    if scanning { feedback = String(appLocalized: "扫描已取消，未生成完整结果。") }
    scanning = false
  }

  deinit { request?.cancel() }
}
