import AppKit
import SwiftUI

enum TodoAvatarImageRenderer {
  @MainActor
  static func renderCircularAvatar(from data: Data, pointSize: CGFloat, scale: CGFloat = 2) -> NSImage? {
    guard let source = NSImage(data: data) else { return nil }
    return renderCircularAvatar(from: source, pointSize: pointSize, scale: scale)
  }

  @MainActor
  static func renderCircularAvatar(from source: NSImage, pointSize: CGFloat, scale: CGFloat = 2) -> NSImage? {
    guard pointSize > 0, scale >= 1 else { return nil }

    let sourceSize: CGSize
    if source.size.width > 0 && source.size.height > 0 {
      sourceSize = source.size
    } else if let rep = source.representations.first, rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
      sourceSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    } else {
      return nil
    }

    let effectiveScale = max(1, scale)
    let pixelDimension = max(1, Int((pointSize * effectiveScale).rounded()))

    guard let context = CGContext(
      data: nil,
      width: pixelDimension,
      height: pixelDimension,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      return nil
    }

    context.interpolationQuality = .high
    let canvas = CGRect(x: 0, y: 0, width: pixelDimension, height: pixelDimension)
    context.addEllipse(in: canvas)
    context.clip()

    let fillScale = max(CGFloat(pixelDimension) / sourceSize.width, CGFloat(pixelDimension) / sourceSize.height)
    let drawWidth = sourceSize.width * fillScale
    let drawHeight = sourceSize.height * fillScale
    let drawRect = CGRect(
      x: (CGFloat(pixelDimension) - drawWidth) / 2,
      y: (CGFloat(pixelDimension) - drawHeight) / 2,
      width: drawWidth,
      height: drawHeight
    )

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    defer { NSGraphicsContext.restoreGraphicsState() }

    source.draw(
      in: drawRect,
      from: .zero,
      operation: .sourceOver,
      fraction: 1.0,
      respectFlipped: true,
      hints: [.interpolation: NSImageInterpolation.high]
    )

    guard let cgImage = context.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pointSize, height: pointSize)

    let rendered = NSImage(size: NSSize(width: pointSize, height: pointSize))
    rendered.addRepresentation(rep)
    rendered.isTemplate = false
    return rendered
  }
}

@MainActor
final class TodoAccountAvatarCache: ObservableObject {
  static let shared = TodoAccountAvatarCache()
  nonisolated private static let maxAvatarBytes = 5 * 1024 * 1024
  private static let maxEntries = 32
  private static let retryCooldown: TimeInterval = 30

  struct CacheKey: Hashable {
    let url: URL
    let pointSize: Int
  }

  @Published private(set) var images: [CacheKey: NSImage] = [:]

  private let dataLoader: @Sendable (URL) async throws -> Data
  private let backingScaleProvider: @MainActor () -> CGFloat
  private var inFlight: Set<CacheKey> = []
  private var failedAt: [CacheKey: Date] = [:]
  private var insertionOrder: [CacheKey] = []

  init(
    dataLoader: (@Sendable (URL) async throws -> Data)? = nil,
    backingScaleProvider: (@MainActor () -> CGFloat)? = nil
  ) {
    self.dataLoader = dataLoader ?? { url in
      let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
      let (data, response) = try await URLSession.shared.data(for: request)
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw URLError(.badServerResponse)
      }
      if data.count > Self.maxAvatarBytes {
        throw URLError(.dataLengthExceedsMaximum)
      }
      return data
    }
    self.backingScaleProvider = backingScaleProvider ?? {
      max(2, NSScreen.main?.backingScaleFactor ?? 2)
    }
  }

  func image(for url: URL?, size: CGFloat) -> NSImage? {
    guard let url else { return nil }
    return images[key(for: url, size: size)]
  }

  func loadIfNeeded(url: URL?, size: CGFloat) async {
    guard let url else { return }
    let cacheKey = key(for: url, size: size)
    if images[cacheKey] != nil || inFlight.contains(cacheKey) {
      return
    }
    if let lastFailure = failedAt[cacheKey], Date().timeIntervalSince(lastFailure) < Self.retryCooldown {
      return
    }

    inFlight.insert(cacheKey)
    defer { inFlight.remove(cacheKey) }

    let scale = max(1, backingScaleProvider())
    do {
      let data = try await dataLoader(url)
      guard data.count <= Self.maxAvatarBytes,
            let rendered = TodoAvatarImageRenderer.renderCircularAvatar(
              from: data,
              pointSize: CGFloat(cacheKey.pointSize),
              scale: scale
            ) else {
        failedAt[cacheKey] = Date()
        return
      }
      failedAt.removeValue(forKey: cacheKey)
      storeImage(rendered, for: cacheKey)
    } catch {
      failedAt[cacheKey] = Date()
    }
  }

  private func key(for url: URL, size: CGFloat) -> CacheKey {
    CacheKey(url: url, pointSize: max(1, Int(size.rounded())))
  }

  private func storeImage(_ image: NSImage, for key: CacheKey) {
    if images[key] == nil {
      while insertionOrder.count >= Self.maxEntries {
        let evicted = insertionOrder.removeFirst()
        images.removeValue(forKey: evicted)
      }
      insertionOrder.append(key)
    }
    images[key] = image
  }
}

struct TodoAccountAvatarView: View {
  let url: URL?
  var size: CGFloat = 18
  @ObservedObject private var cache = TodoAccountAvatarCache.shared

  var body: some View {
    Group {
      if let image = cache.image(for: url, size: size) {
        Image(nsImage: image)
          .renderingMode(.original)
          .resizable()
          .interpolation(.high)
          .scaledToFill()
          .frame(width: size, height: size)
          .clipShape(Circle())
      } else {
        fallback
      }
    }
    .frame(width: size, height: size)
    .task(id: url) {
      await cache.loadIfNeeded(url: url, size: size)
    }
  }

  private var fallback: some View {
    Image(systemName: "person.crop.circle")
      .resizable()
      .scaledToFit()
      .foregroundStyle(.secondary)
  }
}

struct YunleConnectionControls: View {
  @ObservedObject var store: YunleTodoStore
  var sending = false
  var body: some View {
    Group {
      Button(store.connected ? String(appLocalized: "切换云乐坊账号") : String(appLocalized: "登录云乐坊")) {
        Task { await store.signIn(switchAccount: store.connected) }
      }
      .disabled(store.working || sending)
      if let label = store.accountLabel {
        HStack(spacing: 6) {
          TodoAccountAvatarView(url: store.accountAvatarURL, size: 18)
          Text(label).fontWeight(.medium)
        }
        Picker("快速记录默认清单", selection: $store.selectedListID) {
          Text("收集箱").tag("")
          if !store.selectedListID.isEmpty, !store.lists.contains(where: { $0.id.uuidString.lowercased() == store.selectedListID }) {
            Text("原清单不可用").tag(store.selectedListID)
          }
          ForEach(store.lists) { Text($0.title).tag($0.id.uuidString.lowercased()) }
        }
        HStack {
          Button("刷新清单") { Task { await store.sync() } }
            .accessibilityIdentifier("capture-refresh-todo")
          Button("断开连接") { store.disconnect() }
        }
        .disabled(store.working || sending || store.syncing)
      }
      if store.working { ProgressView().controlSize(.small) }
      if let error = store.error { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
    }
    .task {
      store.restore()
      if store.connected {
        if !store.hasSynced { await store.sync() }
        await store.refreshProfileIfNeeded()
      }
    }
  }
}

struct YunleCaptureControls: View {
  @ObservedObject var store: YunleTodoStore
  let openTodos: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: NativePageLayout.itemSpacing) { controls }.fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 8) { controls }
    }
    .task { store.restore(); if store.connected, !store.hasSynced { await store.sync() } }
  }

  @ViewBuilder private var controls: some View {
    if store.connected {
      Picker("待办清单", selection: $store.selectedListID) {
        Text("收集箱").tag("")
        if !store.selectedListID.isEmpty, !store.lists.contains(where: { $0.id.uuidString.lowercased() == store.selectedListID }) {
          Text("原清单不可用").tag(store.selectedListID)
        }
        ForEach(store.lists) { Text($0.title).tag($0.id.uuidString.lowercased()) }
      }
      .accessibilityIdentifier("capture-todo-list")
    }
    Button(store.connected ? String(appLocalized: "打开云乐坊待办") : String(appLocalized: "连接云乐坊待办"),
           systemImage: "checklist", action: openTodos)
      .accessibilityIdentifier("capture-open-todo")
  }
}
