import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum TodoAttachmentSource: Equatable, Hashable, Sendable {
  case migration(YunleMigrationFile)
  case cloud(TodoCloudAttachment)
}

struct TodoAttachmentItem: Identifiable, Hashable, Sendable {
  let taskID: UUID
  let source: TodoAttachmentSource

  init(taskID: UUID, file: YunleMigrationFile) {
    self.taskID = taskID
    self.source = .migration(file)
  }

  init(taskID: UUID, cloud: TodoCloudAttachment) {
    self.taskID = taskID
    self.source = .cloud(cloud)
  }

  var id: String {
    switch source {
    case .migration(let file):
      "\(taskID.uuidString.lowercased()):migration:\(file.id):\(file.sha256)"
    case .cloud(let cloud):
      "\(taskID.uuidString.lowercased()):cloud:\(cloud.verificationIdentity)"
    }
  }

  var filename: String {
    switch source {
    case .migration(let file): file.filename
    case .cloud(let cloud): cloud.filename
    }
  }

  var isImage: Bool {
    switch source {
    case .migration(let file): file.isImage
    case .cloud(let cloud): cloud.isImage
    }
  }

  var formattedSize: String {
    switch source {
    case .migration(let file): file.formattedSize
    case .cloud(let cloud): cloud.formattedSize
    }
  }

  var utType: UTType {
    switch source {
    case .migration(let file): file.utType
    case .cloud(let cloud): cloud.utType
    }
  }

  var validatedExtension: String {
    switch source {
    case .migration(let file): file.validatedExtension
    case .cloud(let cloud): cloud.validatedExtension
    }
  }

  var size: Int {
    switch source {
    case .migration(let file): file.size
    case .cloud(let cloud): cloud.size
    }
  }

  var sha256: String {
    switch source {
    case .migration(let file): file.sha256
    case .cloud(let cloud): cloud.sha256.lowercased()
    }
  }

  var isCloud: Bool {
    if case .cloud = source { return true }
    return false
  }

  var canDelete: Bool { isCloud }

  var cloudAttachment: TodoCloudAttachment? {
    if case .cloud(let cloud) = source { return cloud }
    return nil
  }

  var migrationFile: YunleMigrationFile? {
    if case .migration(let file) = source { return file }
    return nil
  }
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
  @Published private(set) var revokedAttachmentIDs: Set<String> = []
  @Published private(set) var deletingAttachmentIDs: Set<String> = []
  @Published private(set) var deleteEndGenerations: [String: Int] = [:]
  private var pendingDeleteCounts: [String: Int] = [:]
  private let thumbnailCache = NSCache<NSString, NSImage>()
  private var thumbnailKeysByItemID: [String: Set<NSString>] = [:]
  private let decodeGate = DecodeGate(limit: 2)
  private var sessionToken = UUID()
  private var migrationSessionToken = UUID()
  private var quickLookSessionID = UUID()
  private var quickLookURLsByOwner: [UUID: [String: URL]] = [:]
  private var activeQuickLookRequestByOwner: [UUID: (token: UUID, cloudSession: UUID, migrationSession: UUID)] = [:]

  private static let rootTempDirectory: URL = FileManager.default.temporaryDirectory.appending(path: "augma-todo-ql", directoryHint: .isDirectory)

  init() {
    thumbnailCache.countLimit = 160
    Task.detached(priority: .utility) {
      TodoImagePreparer.reclaimAbandonedDropStaging()
    }
  }

  private var currentSessionDirectoryName: String {
    "\(ProcessInfo.processInfo.processIdentifier)-\(quickLookSessionID.uuidString.lowercased())"
  }

  private func currentSessionToken(for source: TodoAttachmentSource) -> UUID {
    switch source {
    case .migration: migrationSessionToken
    case .cloud: sessionToken
    }
  }

  func invalidateSession() {
    sessionToken = UUID()
    migrationSessionToken = UUID()
    thumbnailCache.removeAllObjects()
    thumbnailKeysByItemID.removeAll()
    revokedAttachmentIDs.removeAll()
    pendingDeleteCounts.removeAll()
    deletingAttachmentIDs.removeAll()
    deleteEndGenerations.removeAll()
    activeQuickLookRequestByOwner.removeAll()
    cleanupCurrentSession()
  }

  func invalidateMigrationSession() {
    migrationSessionToken = UUID()
    let migrationItemIDs = thumbnailKeysByItemID.keys.filter { $0.contains(":migration:") }
    for itemID in migrationItemIDs {
      if let keys = thumbnailKeysByItemID.removeValue(forKey: itemID) {
        for key in keys {
          thumbnailCache.removeObject(forKey: key)
        }
      }
    }
    revokedAttachmentIDs = revokedAttachmentIDs.filter { !$0.contains(":migration:") }
    for owner in Array(quickLookURLsByOwner.keys) {
      for itemID in Array((quickLookURLsByOwner[owner] ?? [:]).keys) where itemID.contains(":migration:") {
        if let url = quickLookURLsByOwner[owner]?.removeValue(forKey: itemID) {
          try? FileManager.default.removeItem(at: url)
        }
      }
      if quickLookURLsByOwner[owner]?.isEmpty == true {
        quickLookURLsByOwner.removeValue(forKey: owner)
      }
    }
  }

  func beginPendingDelete(_ itemID: String) {
    pendingDeleteCounts[itemID, default: 0] += 1
    deletingAttachmentIDs.insert(itemID)
  }

  func endPendingDelete(_ itemID: String) {
    let next = (pendingDeleteCounts[itemID] ?? 0) - 1
    if next > 0 {
      pendingDeleteCounts[itemID] = next
    } else {
      pendingDeleteCounts.removeValue(forKey: itemID)
      deletingAttachmentIDs.remove(itemID)
      deleteEndGenerations[itemID, default: 0] += 1
    }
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
    activeQuickLookRequestByOwner.removeAll()
    quickLookSessionID = UUID()
  }

  @discardableResult
  func beginQuickLookRequest(for ownerID: UUID) -> UUID {
    let token = UUID()
    activeQuickLookRequestByOwner[ownerID] = (
      token: token,
      cloudSession: sessionToken,
      migrationSession: migrationSessionToken
    )
    return token
  }

  func cancelPendingQuickLookRequest(for ownerID: UUID) {
    activeQuickLookRequestByOwner.removeValue(forKey: ownerID)
  }

  func cancelQuickLookRequests(for ownerID: UUID) {
    activeQuickLookRequestByOwner.removeValue(forKey: ownerID)
    removeQuickLookFiles(ownedBy: ownerID)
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

  func revokeAttachment(_ itemID: String, ownerID: UUID? = nil) {
    revokedAttachmentIDs.insert(itemID)
    if let keys = thumbnailKeysByItemID.removeValue(forKey: itemID) {
      for key in keys {
        thumbnailCache.removeObject(forKey: key)
      }
    }
    evictAttachment(itemID, ownerID: ownerID)
  }

  func unrevokeAttachment(_ itemID: String) {
    revokedAttachmentIDs.remove(itemID)
  }

  func notifyDeleteEndedForRestoredIdentity(_ itemID: String) {
    revokedAttachmentIDs.remove(itemID)
    deleteEndGenerations[itemID, default: 0] += 1
  }

  func evictAttachment(_ itemID: String, ownerID: UUID? = nil) {
    let fm = FileManager.default
    if let ownerID {
      if let url = quickLookURLsByOwner[ownerID]?.removeValue(forKey: itemID) {
        try? fm.removeItem(at: url)
      }
      if quickLookURLsByOwner[ownerID]?.isEmpty == true {
        quickLookURLsByOwner.removeValue(forKey: ownerID)
      }
      return
    }
    for owner in Array(quickLookURLsByOwner.keys) {
      if let url = quickLookURLsByOwner[owner]?.removeValue(forKey: itemID) {
        try? fm.removeItem(at: url)
      }
      if quickLookURLsByOwner[owner]?.isEmpty == true {
        quickLookURLsByOwner.removeValue(forKey: owner)
      }
    }
  }

  func thumbnail(
    for item: TodoAttachmentItem,
    accountUID: String,
    backupToken: String,
    bytesLoader: (@MainActor () async throws -> Data)? = nil
  ) async -> NSImage? {
    guard item.isImage,
          item.size >= 0,
          item.size <= YunleMigrationFile.maxPreviewBytes,
          !revokedAttachmentIDs.contains(item.id) else { return nil }
    let key = cacheKey(accountUID: accountUID, backupToken: backupToken, item: item)
    if let cached = thumbnailCache.object(forKey: key) {
      return cached
    }

    let expectedSession = currentSessionToken(for: item.source)
    let decoded: NSImage?
    switch item.source {
    case .migration(let file):
      decoded = await decodeGate.withPermit {
        await Task.detached(priority: .utility) {
          guard !Task.isCancelled, let bytes = try? file.verifiedPreviewBytes() else { return nil }
          return Self.decodeImage(from: bytes, maxPixelSize: 360)
        }.value
      }
    case .cloud:
      guard let bytesLoader else { return nil }
      guard let bytes = try? await bytesLoader(),
            !Task.isCancelled,
            expectedSession == currentSessionToken(for: item.source),
            !revokedAttachmentIDs.contains(item.id) else { return nil }
      decoded = await decodeGate.withPermit {
        await Task.detached(priority: .utility) {
          guard !Task.isCancelled else { return nil }
          return Self.decodeImage(from: bytes, maxPixelSize: 360)
        }.value
      }
    }

    guard expectedSession == currentSessionToken(for: item.source),
          !revokedAttachmentIDs.contains(item.id),
          let decoded else { return nil }
    thumbnailCache.setObject(decoded, forKey: key)
    thumbnailKeysByItemID[item.id, default: []].insert(key)
    return decoded
  }

  func loadFullImage(
    for item: TodoAttachmentItem,
    bytesLoader: (@MainActor () async throws -> Data)? = nil
  ) async throws -> NSImage {
    let expectedSession = currentSessionToken(for: item.source)
    guard !revokedAttachmentIDs.contains(item.id) else {
      throw CancellationError()
    }
    let sourceBytes: Data
    switch item.source {
    case .migration(let file):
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
      guard expectedSession == currentSessionToken(for: item.source), !revokedAttachmentIDs.contains(item.id) else {
        throw CancellationError()
      }
      return try result.get()
    case .cloud:
      guard let bytesLoader else {
        throw YunleMigrationFile.BackupError.unsupportedImage
      }
      sourceBytes = try await bytesLoader()
      guard expectedSession == currentSessionToken(for: item.source), !revokedAttachmentIDs.contains(item.id) else {
        throw CancellationError()
      }
    }

    let result: Result<NSImage, Error> = await decodeGate.withPermit {
      await Task.detached(priority: .userInitiated) {
        do {
          try Task.checkCancellation()
          guard sourceBytes.count <= YunleMigrationFile.maxPreviewBytes else {
            return .failure(YunleMigrationFile.BackupError.previewTooLarge)
          }
          guard let image = Self.decodeImage(from: sourceBytes, maxPixelSize: Self.maxLightboxPixelSize) else {
            return .failure(YunleMigrationFile.BackupError.unsupportedImage)
          }
          return .success(image)
        } catch {
          return .failure(error)
        }
      }.value
    }
    try Task.checkCancellation()
    guard expectedSession == currentSessionToken(for: item.source), !revokedAttachmentIDs.contains(item.id) else {
      throw CancellationError()
    }
    return try result.get()
  }

  func prepareQuickLookURL(for item: TodoAttachmentItem, ownerID: UUID = defaultOwnerID) throws -> URL {
    guard case .migration(let file) = item.source else {
      throw YunleMigrationFile.BackupError.unsupportedImage
    }
    let bytes = try file.verifiedPreviewBytes()
    return try prepareQuickLookURL(for: item, bytes: bytes, ownerID: ownerID)
  }

  func prepareQuickLookURL(
    for item: TodoAttachmentItem,
    bytes: Data,
    ownerID: UUID = defaultOwnerID,
    requestToken: UUID? = nil
  ) throws -> URL {
    guard !revokedAttachmentIDs.contains(item.id) else {
      throw CancellationError()
    }
    if let requestToken {
      guard let active = activeQuickLookRequestByOwner[ownerID],
            active.token == requestToken else {
        throw CancellationError()
      }
      switch item.source {
      case .migration:
        guard active.migrationSession == migrationSessionToken else {
          throw CancellationError()
        }
      case .cloud:
        guard active.cloudSession == sessionToken else {
          throw CancellationError()
        }
      }
    }
    if let existing = quickLookURLsByOwner[ownerID]?[item.id], FileManager.default.fileExists(atPath: existing.path) {
      return existing
    }
    guard bytes.count <= YunleMigrationFile.maxPreviewBytes else {
      throw YunleMigrationFile.BackupError.previewTooLarge
    }
    if item.isImage {
      guard Self.validateImageBounds(bytes: bytes) else {
        throw YunleMigrationFile.BackupError.unsupportedImage
      }
    }
    let fm = FileManager.default
    try fm.createDirectory(at: Self.rootTempDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let sessionDir = Self.rootTempDirectory.appending(path: currentSessionDirectoryName, directoryHint: .isDirectory)
    try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let tempURL = sessionDir.appending(path: UUID().uuidString.lowercased()).appendingPathExtension(item.validatedExtension)
    try bytes.write(to: tempURL, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
    quickLookURLsByOwner[ownerID, default: [:]][item.id] = tempURL
    return tempURL
  }

  private func cacheKey(accountUID: String, backupToken: String, item: TodoAttachmentItem) -> NSString {
    switch item.source {
    case .migration(let file):
      // Bind cache identity to payload bytes and declared size so corrupt/mismatched entries cannot hit cache.
      let payloadDigest = SHA256.hash(data: Data(file.contentBytes.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
      return "\(accountUID):\(backupToken):\(file.sha256):\(payloadDigest):\(file.size)" as NSString
    case .cloud(let cloud):
      return "\(accountUID):cloud:\(cloud.verificationIdentity)" as NSString
    }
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
  var items: [TodoAttachmentItem]
  var index: Int

  var current: TodoAttachmentItem? {
    guard items.indices.contains(index) else { return nil }
    return items[index]
  }
}

struct TodoImageLightboxView: View {
  @State var presentation: TodoLightboxPresentation
  var loadBytes: (@MainActor (TodoAttachmentItem) async throws -> Data)? = nil
  var canExport: (@MainActor (TodoAttachmentItem) -> Bool)? = nil
  let onSave: (TodoAttachmentItem) -> Void
  let onQuickLook: (TodoAttachmentItem) -> Void

  @ObservedObject private var previewer = TodoAttachmentPreviewer.shared
  @Environment(\.dismiss) private var dismiss
  @State private var loadedImage: (id: String, image: NSImage)?
  @State private var loadError: String?
  @State private var zoomScale: CGFloat = 1.0
  @State private var reloadNonce = 0

  private var currentLoadedImage: NSImage? {
    guard let current = presentation.current, loadedImage?.id == current.id else { return nil }
    return loadedImage?.image
  }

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
          let copyAllowed = Self.canCopy(
            item: current,
            loadedAttachmentID: loadedImage?.id,
            revokedIDs: previewer.revokedAttachmentIDs,
            deletingIDs: previewer.deletingAttachmentIDs,
            canExport: canExport?(current) ?? true
          )
          let exportAllowed = canExportCurrent(current)
          Button("拷贝", systemImage: "doc.on.doc") { copyCurrentImage() }
            .disabled(!copyAllowed)
          Button("Quick Look", systemImage: "eye") { onQuickLook(current) }
            .disabled(!exportAllowed)
          Button("另存为…", systemImage: "square.and.arrow.down") { onSave(current) }
            .disabled(!exportAllowed)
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
        } else if let image = currentLoadedImage {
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
    .onAppear {
      pruneRevokedItems()
    }
    .onChange(of: previewer.revokedAttachmentIDs) { _, _ in
      pruneRevokedItems()
    }
    .onChange(of: previewer.deleteEndGenerations) { oldGens, newGens in
      if Self.shouldReloadAfterDeleteGenerationChanged(
        currentID: presentation.current?.id,
        loadedAttachmentID: loadedImage?.id,
        oldGenerations: oldGens,
        newGenerations: newGens,
        revokedIDs: previewer.revokedAttachmentIDs
      ) {
        reloadNonce += 1
      }
    }
    .task(id: "\(presentation.current?.id ?? ""):\(reloadNonce)") {
      await loadCurrent()
    }
  }

  private func pruneRevokedItems() {
    let revoked = previewer.revokedAttachmentIDs
    guard !revoked.isEmpty else { return }
    let currentID = presentation.current?.id
    let remaining = presentation.items.filter { !revoked.contains($0.id) }
    guard remaining.count != presentation.items.count else { return }
    if remaining.isEmpty || (currentID != nil && revoked.contains(currentID!)) {
      dismiss()
      return
    }
    presentation.items = remaining
    if let currentID, let nextIndex = remaining.firstIndex(where: { $0.id == currentID }) {
      presentation.index = nextIndex
    } else {
      presentation.index = min(presentation.index, remaining.count - 1)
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
    loadedImage = nil
    loadError = nil
    presentation.index = next
  }

  static func canCopy(
    item: TodoAttachmentItem?,
    loadedAttachmentID: String?,
    revokedIDs: Set<String>,
    deletingIDs: Set<String>,
    canExport: Bool
  ) -> Bool {
    guard let item, loadedAttachmentID == item.id else { return false }
    return !revokedIDs.contains(item.id) && !deletingIDs.contains(item.id) && canExport
  }

  static func shouldReloadAfterDeleteGenerationChanged(
    currentID: String?,
    loadedAttachmentID: String?,
    oldGenerations: [String: Int],
    newGenerations: [String: Int],
    revokedIDs: Set<String>
  ) -> Bool {
    guard let currentID else { return false }
    let oldGen = oldGenerations[currentID] ?? 0
    let newGen = newGenerations[currentID] ?? 0
    return newGen > oldGen
      && loadedAttachmentID != currentID
      && !revokedIDs.contains(currentID)
  }

  private func canExportCurrent(_ item: TodoAttachmentItem) -> Bool {
    !previewer.revokedAttachmentIDs.contains(item.id)
      && !previewer.deletingAttachmentIDs.contains(item.id)
      && (canExport?(item) ?? true)
  }

  private func copyCurrentImage() {
    guard let current = presentation.current,
          let loaded = loadedImage,
          Self.canCopy(
            item: current,
            loadedAttachmentID: loaded.id,
            revokedIDs: previewer.revokedAttachmentIDs,
            deletingIDs: previewer.deletingAttachmentIDs,
            canExport: canExport?(current) ?? true
          ) else {
      return
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([loaded.image])
  }

  private func loadCurrent() async {
    loadedImage = nil
    loadError = nil
    guard let current = presentation.current else { return }
    do {
      let bytesLoader: (@MainActor () async throws -> Data)?
      if let loadBytes {
        bytesLoader = { try await loadBytes(current) }
      } else {
        bytesLoader = nil
      }
      let decoded = try await TodoAttachmentPreviewer.shared.loadFullImage(for: current, bytesLoader: bytesLoader)
      guard !Task.isCancelled,
            presentation.current?.id == current.id,
            !previewer.revokedAttachmentIDs.contains(current.id) else { return }
      loadedImage = (id: current.id, image: decoded)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, presentation.current?.id == current.id else { return }
      loadError = error.localizedDescription
    }
  }
}
