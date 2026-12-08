import Combine
import SwiftUI

@MainActor
final class DevToolCleanupStore: ObservableObject {
  enum Phase: Equatable {
    case idle
    case scanning
    case cleaning(DevToolKind)
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var previews: [DevToolKind: DevToolPreview] = [:]
  @Published private(set) var receipts: [DevToolKind: CleanupReceipt] = [:]
  @Published private(set) var error: String?

  private let docker: DockerBuildCacheClient
  private let pnpm: DirectoryCacheToolClient
  private let uv: DirectoryCacheToolClient
  private var request: Task<Void, Never>?
  private var generation = 0

  var isBusy: Bool { phase != .idle }
  var isCleaning: Bool {
    if case .cleaning = phase { return true }
    return false
  }

  init(
    docker: DockerBuildCacheClient = DockerBuildCacheClient(),
    pnpm: DirectoryCacheToolClient = .pnpm(),
    uv: DirectoryCacheToolClient = .uv()
  ) {
    self.docker = docker
    self.pnpm = pnpm
    self.uv = uv
  }

  func scanAll() {
    guard !isBusy else { return }
    phase = .scanning
    error = nil
    receipts = [:]
    generation += 1
    let token = generation
    request = Task { [weak self, docker, pnpm, uv] in
      do {
        async let d = docker.preview()
        async let p = pnpm.preview()
        async let u = uv.preview()
        let results = try await [d, p, u]
        guard let self, self.generation == token, !Task.isCancelled else { return }
        self.previews = Dictionary(uniqueKeysWithValues: results.map { ($0.kind, $0) })
        self.phase = .idle
      } catch is CancellationError {
        guard let self, self.generation == token else { return }
        self.phase = .idle
      } catch {
        guard let self, self.generation == token else { return }
        self.error = error.localizedDescription
        self.phase = .idle
      }
    }
  }

  func cleanup(preview: DevToolPreview) {
    guard !isBusy, preview.canExecute else { return }
    phase = .cleaning(preview.kind)
    error = nil
    request = Task { [weak self, docker, pnpm, uv] in
      do {
        let receipt: CleanupReceipt
        switch preview.kind {
        case .docker: receipt = try await docker.cleanup(previewID: preview.id)
        case .pnpm: receipt = try await pnpm.cleanup(previewID: preview.id)
        case .uv: receipt = try await uv.cleanup(previewID: preview.id)
        }
        guard let self else { return }
        self.receipts[preview.kind] = receipt
        self.previews.removeValue(forKey: preview.kind)
        self.phase = .idle
      } catch {
        guard let self else { return }
        self.error = error.localizedDescription
        self.phase = .idle
      }
    }
  }

  func cancel() {
    guard !isCleaning else { return }
    generation += 1
    request?.cancel()
    request = nil
    phase = .idle
  }

  func capabilitiesList() async -> [CleanupEngineCapabilities] {
    await [docker.capabilities(), pnpm.capabilities(), uv.capabilities()]
  }

  deinit { request?.cancel() }
}

struct DevToolCleanupSection: View {
  @ObservedObject var store: DevToolCleanupStore
  let disabled: Bool
  @State private var pendingCleanup: DevToolPreview?

  var body: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        Text("仅检测本机已安装的 Docker / pnpm / uv 官方缓存命令，按需只读统计并在单独确认后执行 prune；未安装不占用后台资源。")
          .font(.caption)
          .foregroundStyle(.secondary)
        HStack {
          Button(store.previews.isEmpty ? "检查开发工具缓存" : "重新检查开发工具", systemImage: "wrench.and.screwdriver") {
            store.scanAll()
          }
          .disabled(disabled || store.isBusy)
          .accessibilityIdentifier("cleanup-devtools-scan")
          if store.phase == .scanning {
            ProgressView().controlSize(.small)
            Button("取消") { store.cancel() }
          }
        }
        ForEach(DevToolKind.allCases) { kind in
          toolRow(for: kind)
        }
        if let error = store.error {
          Text(error)
            .font(.caption)
            .foregroundStyle(.red)
            .textSelection(.enabled)
        }
      }
      .padding(NativePageLayout.itemSpacing)
      .frame(maxWidth: .infinity, alignment: .leading)
    } label: {
      Label("开发工具缓存（Docker / pnpm / uv）", systemImage: "shippingbox").font(.headline)
    }
    .confirmationDialog(
      pendingCleanup.map { String(format: String(appLocalized: "执行 %@？"), $0.kind.commandSummary) } ?? "",
      isPresented: Binding(get: { pendingCleanup != nil }, set: { if !$0 { pendingCleanup = nil } }),
      titleVisibility: .visible,
      presenting: pendingCleanup
    ) { target in
      Button("执行官方清理", role: .destructive) {
        store.cleanup(preview: target)
        pendingCleanup = nil
      }
    } message: { target in
      Text(target.kind.protectionNote)
    }
  }

  @ViewBuilder
  private func toolRow(for kind: DevToolKind) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(kind.title).font(.callout.weight(.medium))
        if let preview = store.previews[kind], let version = preview.version {
          Text(version)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        if let preview = store.previews[kind], preview.canExecute {
          executeButton(for: preview)
        } else if store.phase == .cleaning(kind) {
          ProgressView().controlSize(.small)
        }
      }
      if let preview = store.previews[kind] {
        Text(preview.statusMessage)
          .font(.caption)
          .foregroundStyle(.secondary)
        if let path = preview.contextOrPath {
          Text(path)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      if let receipt = store.receipts[kind] {
        VStack(alignment: .leading, spacing: 2) {
          Text(receipt.summary)
            .font(.caption.weight(.medium))
          if let reported = receipt.toolReportedBytes {
            Text(String(format: String(appLocalized: "工具统计变化：%@"), SystemMetricFormat.bytes(reported)))
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }
          if let delta = receipt.availableSpaceDelta {
            let signed = (delta >= 0 ? "+" : "-") + SystemMetricFormat.bytes(UInt64(abs(delta)))
            Text(String(format: String(appLocalized: "同卷可用空间变化：%@"), signed))
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
      }
      Text(kind.protectionNote)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private func executeButton(for preview: DevToolPreview) -> some View {
    switch preview.kind {
    case .docker:
      Button("清理缓存…") { pendingCleanup = preview }
        .disabled(disabled || store.isBusy)
        .accessibilityIdentifier("cleanup-devtool-execute-docker")
    case .pnpm:
      Button("清理仓库…") { pendingCleanup = preview }
        .disabled(disabled || store.isBusy)
        .accessibilityIdentifier("cleanup-devtool-execute-pnpm")
    case .uv:
      Button("清理缓存…") { pendingCleanup = preview }
        .disabled(disabled || store.isBusy)
        .accessibilityIdentifier("cleanup-devtool-execute-uv")
    }
  }
}
