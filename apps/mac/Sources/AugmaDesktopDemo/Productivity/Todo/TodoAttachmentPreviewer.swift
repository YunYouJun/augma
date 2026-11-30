import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct TodoAttachmentItem: Identifiable, Hashable, Sendable {
  let taskID: UUID
  let file: YunleMigrationFile

  var id: String { "\(taskID.uuidString.lowercased()):\(file.id):\(file.sha256)" }
  var filename: String { file.filename }
  var isImage: Bool { file.isImage }
  var formattedSize: String { file.formattedSize }
  var utType: UTType { file.utType }
}

private actor DecodeGate {
  private let limit: Int
  private var active = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(limit: Int = 2) {
    self.limit = limit
  }

  func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
    await acquire()
    defer { release() }
    return try await operation()
  }

  private func acquire() async {
    if active < limit {
      active += 1
      return
    }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if !waiters.isEmpty {
      let next = waiters.removeFirst()
      next.resume()
    } else {
      active = max(0, active - 1)
    }
  }
}

@MainActor
final class TodoAttachmentPreviewer: ObservableObject {
  static let shared = TodoAttachmentPreviewer()
  nonisolated static let maxLightboxPixelSize = 4096

  private static let defaultOwnerID = UUID()
  private let thumbnailCache = NSCache<NSString, NSImage>()
  private let decodeGate = DecodeGate(limit: 2)
  private var sessionToken = UUID()
  private var quickLookSessionID = UUID()
  private var quickLookURLsByOwner: [UUID: [String: URL]] = [:]

  private static let rootTempDirectory: URL = FileManager.default.temporaryDirectory.appending(path: "augma-todo-ql", directoryHint: .isDirectory)

  init() {
    thumbnailCache.countLimit = 160
  }

  private var currentSessionDirectoryName: String {
    "\(ProcessInfo.processInfo.processIdentifier)-\(quickLookSessionID.uuidString.lowercased())"
  }

  func invalidateSession() {
    sessionToken = UUID()
    thumbnailCache.removeAllObjects()
    cleanupCurrentSession()
  }

  func cleanupStaleDirectoriesOnLaunch() {
    let fm = FileManager.default
    let current = Self.rootTempDirectory.appending(path: currentSessionDirectoryName, directoryHint: .isDirectory)
    guard let entries = try? fm.contentsOfDirectory(at: Self.rootTempDirectory, includingPropertiesForKeys: nil) else { return }
    for entry in entries where entry.standardizedFileURL != current.standardizedFileURL {
      let dirName = entry.lastPathComponent
      if let dash = dirName.firstIndex(of: "-"), let pid = Int32(dirName[..<dash]), pid > 0 {
        // Leave directories belonging to other live Augma instances untouched.
        if kill(pid, 0) == 0 || errno == EPERM {
          continue
        }
      }
      try? fm.removeItem(at: entry)
    }
  }

  func cleanupCurrentSession() {
    let currentDir = Self.rootTempDirectory.appending(path: currentSessionDirectoryName, directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: currentDir)
    quickLookURLsByOwner.removeAll()
    quickLookSessionID = UUID()
  }

  func removeQuickLookFiles(ownedBy ownerID: UUID = defaultOwnerID, except keepingURL: URL? = nil) {
    let fm = FileManager.default
    var remaining: [String: URL] = [:]
    for (key, url) in quickLookURLsByOwner[ownerID] ?? [:] {
      if let keepingURL, url.standardizedFileURL == keepingURL.standardizedFileURL {
        remaining[key] = url
        continue
      }
      try? fm.removeItem(at: url)
    }
    if remaining.isEmpty {
      quickLookURLsByOwner.removeValue(forKey: ownerID)
    } else {
      quickLookURLsByOwner[ownerID] = remaining
    }
  }

  func thumbnail(for item: TodoAttachmentItem, accountUID: String, backupToken: String) async -> NSImage? {
    guard item.isImage,
          item.file.size >= 0,
          item.file.size <= YunleMigrationFile.maxPreviewBytes else { return nil }
    let key = cacheKey(accountUID: accountUID, backupToken: backupToken, file: item.file)
    if let cached = thumbnailCache.object(forKey: key) {
      return cached
    }

    let expectedSession = sessionToken
    let file = item.file
    let decoded: NSImage? = await decodeGate.withPermit {
      await Task.detached(priority: .utility) {
        guard !Task.isCancelled, let bytes = try? file.verifiedPreviewBytes() else { return nil }
        return Self.decodeImage(from: bytes, maxPixelSize: 360)
      }.value
    }

    guard expectedSession == sessionToken, let decoded else { return nil }
    thumbnailCache.setObject(decoded, forKey: key)
    return decoded
  }

  func loadFullImage(for item: TodoAttachmentItem) async throws -> NSImage {
    let file = item.file
    let result: Result<NSImage, Error> = await decodeGate.withPermit {
      await Task.detached(priority: .userInitiated) {
        do {
          try Task.checkCancellation()
          let bytes = try file.verifiedPreviewBytes()
          try Task.checkCancellation()
          guard let image = Self.decodeImage(from: bytes, maxPixelSize: Self.maxLightboxPixelSize) else {
            return .failure(YunleMigrationFile.BackupError.unsupportedImage)
          }
          return .success(image)
        } catch {
          return .failure(error)
        }
      }.value
    }
    try Task.checkCancellation()
    return try result.get()
  }

  func prepareQuickLookURL(for item: TodoAttachmentItem, ownerID: UUID = defaultOwnerID) throws -> URL {
    if let existing = quickLookURLsByOwner[ownerID]?[item.id], FileManager.default.fileExists(atPath: existing.path) {
      return existing
    }
    let bytes = try item.file.verifiedPreviewBytes()
    if item.isImage {
      guard Self.validateImageBounds(bytes: bytes) else {
        throw YunleMigrationFile.BackupError.unsupportedImage
      }
    }
    let fm = FileManager.default
    try fm.createDirectory(at: Self.rootTempDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let sessionDir = Self.rootTempDirectory.appending(path: currentSessionDirectoryName, directoryHint: .isDirectory)
    try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let tempURL = sessionDir.appending(path: UUID().uuidString.lowercased()).appendingPathExtension(item.file.validatedExtension)
    try bytes.write(to: tempURL, options: .atomic)
    quickLookURLsByOwner[ownerID, default: [:]][item.id] = tempURL
    return tempURL
  }

  private func cacheKey(accountUID: String, backupToken: String, file: YunleMigrationFile) -> NSString {
    // Bind cache identity to payload bytes and declared size so corrupt/mismatched entries cannot hit cache.
    let payloadDigest = SHA256.hash(data: Data(file.contentBytes.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    return "\(accountUID):\(backupToken):\(file.sha256):\(payloadDigest):\(file.size)" as NSString
  }

  nonisolated static func validateImageBounds(bytes: Data) -> Bool {
    guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0,
          width <= YunleMigrationFile.maxImageDimension,
          height <= YunleMigrationFile.maxImageDimension else {
      return false
    }
    return true
  }

  nonisolated static func decodeImage(from bytes: Data, maxPixelSize: Int?) -> NSImage? {
    guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0,
          width <= YunleMigrationFile.maxImageDimension,
          height <= YunleMigrationFile.maxImageDimension else {
      return nil
    }

    let targetMax = min(maxPixelSize ?? maxLightboxPixelSize, max(width, height))
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: targetMax,
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      return nil
    }
    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
  }
}

struct TodoLightboxPresentation: Identifiable {
  let id = UUID()
  let items: [TodoAttachmentItem]
  var index: Int

  var current: TodoAttachmentItem? {
    guard items.indices.contains(index) else { return nil }
    return items[index]
  }
}

struct TodoImageLightboxView: View {
  @State var presentation: TodoLightboxPresentation
  let onSave: (TodoAttachmentItem) -> Void
  let onQuickLook: (TodoAttachmentItem) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var image: NSImage?
  @State private var loadError: String?
  @State private var zoomScale: CGFloat = 1.0

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        if let current = presentation.current {
          VStack(alignment: .leading, spacing: 2) {
            Text(current.filename).font(.headline).lineLimit(1)
            Text(current.formattedSize).font(.caption).foregroundStyle(.secondary).monospacedDigit()
          }
        }
        Spacer()
        if presentation.items.count > 1 {
          HStack(spacing: 6) {
            Button { step(-1) } label: { Image(systemName: "chevron.left") }
              .disabled(presentation.index <= 0)
              .accessibilityLabel("上一张附件图片")
            Text("\(presentation.index + 1) / \(presentation.items.count)")
              .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Button { step(1) } label: { Image(systemName: "chevron.right") }
              .disabled(presentation.index >= presentation.items.count - 1)
              .accessibilityLabel("下一张附件图片")
          }
        }
        Divider().frame(height: 16)
        Button { adjustZoom(-0.25) } label: { Image(systemName: "minus.magnifyingglass") }
          .help("缩小")
        Text("\(Int(zoomScale * 100))%").font(.caption).monospacedDigit().frame(minWidth: 42)
        Button { adjustZoom(0.25) } label: { Image(systemName: "plus.magnifyingglass") }
          .help("放大")
        Button("适应窗口") { zoomScale = 1.0 }
        if let current = presentation.current {
          Button("拷贝", systemImage: "doc.on.doc") { copyCurrentImage() }
            .disabled(image == nil)
          Button("Quick Look", systemImage: "eye") { onQuickLook(current) }
          Button("另存为…", systemImage: "square.and.arrow.down") { onSave(current) }
        }
        Button("关闭") { dismiss() }
          .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)

      Divider()

      ZStack {
        Color(nsColor: .underPageBackgroundColor)
        if let loadError {
          ContentUnavailableView("无法预览图片", systemImage: "photo.badge.exclamationmark", description: Text(loadError))
        } else if let image {
          ScrollView([.horizontal, .vertical]) {
            Image(nsImage: image)
              .resizable()
              .aspectRatio(contentMode: .fit)
              .frame(
                width: max(200, image.size.width * zoomScale * fitMultiplier(for: image.size)),
                height: max(200, image.size.height * zoomScale * fitMultiplier(for: image.size))
              )
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .padding(20)
          }
        } else {
          ProgressView("正在解码图片…")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 680, minHeight: 500)
    .task(id: presentation.current?.id) {
      await loadCurrent()
    }
  }

  private func fitMultiplier(for size: NSSize) -> CGFloat {
    let maxSide = max(size.width, size.height, 1)
    return min(1.0, 560.0 / maxSide)
  }

  private func adjustZoom(_ delta: CGFloat) {
    zoomScale = min(4.0, max(0.5, zoomScale + delta))
  }

  private func step(_ delta: Int) {
    let next = presentation.index + delta
    guard presentation.items.indices.contains(next) else { return }
    zoomScale = 1.0
    presentation.index = next
  }

  private func copyCurrentImage() {
    guard let image else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([image])
  }

  private func loadCurrent() async {
    image = nil
    loadError = nil
    guard let current = presentation.current else { return }
    do {
      let decoded = try await TodoAttachmentPreviewer.shared.loadFullImage(for: current)
      guard !Task.isCancelled, presentation.current?.id == current.id else { return }
      image = decoded
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, presentation.current?.id == current.id else { return }
      loadError = error.localizedDescription
    }
  }
}
