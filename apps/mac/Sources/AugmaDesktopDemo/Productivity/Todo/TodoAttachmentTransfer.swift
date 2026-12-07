import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Security
import Synchronization
import UniformTypeIdentifiers

struct TodoCloudAttachment: Codable, Equatable, Hashable, Identifiable, Sendable {
  static let maxUploadBytes = 10 * 1024 * 1024
  static let maxAttachmentsPerTask = 20
  static let allowedContentTypes: Set<String> = [
    "image/png",
    "image/jpeg",
    "image/webp",
    "image/heic",
    "image/gif",
  ]

  let id: String
  let name: String
  let contentType: String
  let size: Int
  let sha256: String
  let width: Int?
  let height: Int?
  let createdAt: String?

  init(
    id: String,
    name: String,
    contentType: String,
    size: Int,
    sha256: String,
    width: Int? = nil,
    height: Int? = nil,
    createdAt: String? = nil
  ) {
    self.id = id
    self.name = name
    self.contentType = contentType.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? contentType.lowercased()
    self.size = size
    self.sha256 = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    self.width = width
    self.height = height
    self.createdAt = createdAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, contentType, size, sha256, width, height, createdAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawID = try container.decode(String.self, forKey: .id).trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isValidAttachmentID(rawID) else {
      throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Invalid attachment id")
    }
    let rawName = try container.decode(String.self, forKey: .name)
    let rawContentType = try container.decode(String.self, forKey: .contentType)
    let cleanMime = Self.normalizedMIME(rawContentType)
    guard Self.allowedContentTypes.contains(cleanMime) else {
      throw DecodingError.dataCorruptedError(forKey: .contentType, in: container, debugDescription: "Unsupported attachment contentType")
    }
    let size = try container.decode(Int.self, forKey: .size)
    guard size > 0, size <= TodoCloudAttachment.maxUploadBytes else {
      throw DecodingError.dataCorruptedError(forKey: .size, in: container, debugDescription: "Invalid attachment size")
    }
    let rawSHA = try container.decode(String.self, forKey: .sha256)
    guard let normalizedSHA = Self.normalizedSHA256(rawSHA) else {
      throw DecodingError.dataCorruptedError(forKey: .sha256, in: container, debugDescription: "Invalid attachment sha256")
    }
    let width = try container.decodeIfPresent(Int.self, forKey: .width)
    let height = try container.decodeIfPresent(Int.self, forKey: .height)
    let createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)

    self.id = rawID
    self.name = rawName
    self.contentType = cleanMime
    self.size = size
    self.sha256 = normalizedSHA
    self.width = width
    self.height = height
    self.createdAt = createdAt
  }

  init?(json: TodoJSON) {
    guard let fields = json.fields,
          let rawID = fields["id"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
          Self.isValidAttachmentID(rawID),
          let rawName = fields["name"]?.text,
          let rawContentType = fields["contentType"]?.text else {
      return nil
    }
    let cleanMime = Self.normalizedMIME(rawContentType)
    guard Self.allowedContentTypes.contains(cleanMime),
          let size = Self.intValue(from: fields["size"]),
          size > 0,
          size <= TodoCloudAttachment.maxUploadBytes,
          let rawSHA = fields["sha256"]?.text,
          let normalizedSHA = Self.normalizedSHA256(rawSHA) else {
      return nil
    }
    let width: Int?
    if let rawWidth = fields["width"], rawWidth != .null {
      guard let parsed = Self.intValue(from: rawWidth) else { return nil }
      width = parsed
    } else {
      width = nil
    }
    let height: Int?
    if let rawHeight = fields["height"], rawHeight != .null {
      guard let parsed = Self.intValue(from: rawHeight) else { return nil }
      height = parsed
    } else {
      height = nil
    }
    let createdAt = fields["createdAt"]?.text

    self.id = rawID
    self.name = rawName
    self.contentType = cleanMime
    self.size = size
    self.sha256 = normalizedSHA
    self.width = width
    self.height = height
    self.createdAt = createdAt
  }

  var filename: String {
    let clean = name.replacingOccurrences(of: "\\", with: "/")
      .components(separatedBy: "/").last?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if clean.isEmpty || clean == "." || clean == ".." {
      return String(appLocalized: "图片附件")
    }
    return clean
  }

  var utType: UTType {
    Self.utType(forMIME: contentType) ?? .data
  }

  var isImage: Bool {
    Self.utType(forMIME: contentType) != nil
  }

  var validatedExtension: String {
    if let mimeType = Self.utType(forMIME: contentType),
       let preferred = mimeType.preferredFilenameExtension {
      return preferred
    }
    let rawExt = (filename as NSString).pathExtension.lowercased()
    let allowed = rawExt.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    if !rawExt.isEmpty && rawExt.count <= 12 && allowed {
      return rawExt
    }
    return "bin"
  }

  var formattedSize: String {
    ByteCountFormatter.string(fromByteCount: Int64(max(0, size)), countStyle: .file)
  }

  var normalizedSHA256: String? {
    Self.normalizedSHA256(sha256)
  }

  var verificationIdentity: String {
    "\(id):\(normalizedSHA256 ?? sha256.lowercased()):\(size):\(Self.normalizedMIME(contentType))"
  }

  func matchesVerifiedMetadata(_ other: TodoCloudAttachment) -> Bool {
    id == other.id
      && (normalizedSHA256 ?? sha256.lowercased()) == (other.normalizedSHA256 ?? other.sha256.lowercased())
      && size == other.size
      && Self.normalizedMIME(contentType) == Self.normalizedMIME(other.contentType)
  }

  func verify(bytes: Data) -> Bool {
    guard size > 0,
          size <= TodoCloudAttachment.maxUploadBytes,
          bytes.count == size,
          let expectedSHA = normalizedSHA256 else {
      return false
    }
    return TodoImagePreparer.sha256Hex(bytes) == expectedSHA
  }

  static func isValidAttachmentID(_ raw: String) -> Bool {
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, clean.count <= 128 else { return false }
    return clean.unicodeScalars.allSatisfy { scalar in
      (48...57).contains(scalar.value)
        || (65...90).contains(scalar.value)
        || (97...122).contains(scalar.value)
        || scalar == "-"
        || scalar == "_"
    }
  }

  static func normalizedMIME(_ raw: String) -> String {
    raw.split(separator: ";").first?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
  }

  static func utType(forMIME mime: String) -> UTType? {
    switch normalizedMIME(mime) {
    case "image/png": .png
    case "image/jpeg": .jpeg
    case "image/webp": .webP
    case "image/heic": .heic
    case "image/gif": .gif
    default: nil
    }
  }

  static func normalizedSHA256(_ raw: String) -> String? {
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard clean.count == 64,
          clean.unicodeScalars.allSatisfy({
            (48...57).contains($0.value) || (97...102).contains($0.value)
          }) else {
      return nil
    }
    return clean
  }

  private static func intValue(from json: TodoJSON?) -> Int? {
    guard case .number(let decimal)? = json,
          !decimal.isNaN,
          decimal.isFinite else {
      return nil
    }
    var source = decimal
    var rounded = Decimal()
    NSDecimalRound(&rounded, &source, 0, .plain)
    guard rounded == decimal,
          decimal >= Decimal(Int.min),
          decimal <= Decimal(Int.max) else {
      return nil
    }
    return Int(NSDecimalNumber(decimal: decimal).stringValue)
  }
}

extension YunleTodoRecord {
  var cloudAttachments: [TodoCloudAttachment] {
    guard let items = value?["attachments"]?.items else { return [] }
    return items.compactMap(TodoCloudAttachment.init(json:))
  }
}

struct TodoAttachmentUpload: Identifiable, Equatable, Sendable {
  enum State: Equatable, Sendable {
    case uploading
    case failed(String)
  }

  let id: UUID
  let taskID: UUID
  let filename: String
  let contentType: String
  let size: Int
  let sha256: String
  let width: Int
  let height: Int
  var state: State

  var formattedSize: String {
    ByteCountFormatter.string(fromByteCount: Int64(max(0, size)), countStyle: .file)
  }
}

struct TodoPreparedImage: Equatable, Sendable {
  let filename: String
  let contentType: String
  let data: Data
  let sha256: String
  let width: Int
  let height: Int

  var size: Int { data.count }
}

enum TodoClipboardRawInput: Sendable {
  case data(Data, UTType?)
  case fileURL(URL)
}

enum TodoStagedDropInput: Sendable {
  case fileURL(URL)
  case stagedTempFile(URL)
}

private final class DropLoadBridge: @unchecked Sendable {
  private struct SendableProgress: @unchecked Sendable {
    let value: Progress
  }

  private struct BridgeState {
    var status: Status = .pending
    var progress: SendableProgress? = nil
    var activeStagingURL: URL? = nil
    var timeoutTask: Task<Void, Never>? = nil
  }

  private enum Status {
    case pending
    case waiting(CheckedContinuation<Result<TodoStagedDropInput, Error>?, Never>)
    case completed(Result<TodoStagedDropInput, Error>?)
    case consumed
    case cancelled(Result<TodoStagedDropInput, Error>?)
  }

  private let state = Mutex<BridgeState>(BridgeState())

  deinit {
    let cleanup = state.withLock { current -> (
      timeoutTask: Task<Void, Never>?,
      activeStagingURL: URL?,
      staged: TodoStagedDropInput?
    ) in
      let timeoutTask = current.timeoutTask
      current.timeoutTask = nil
      let activeURL = current.activeStagingURL
      current.activeStagingURL = nil
      var stagedToCleanup: TodoStagedDropInput?
      if case .completed(.success(let staged)?) = current.status {
        current.status = .consumed
        stagedToCleanup = staged
      }
      return (timeoutTask, activeURL, stagedToCleanup)
    }
    cleanup.timeoutTask?.cancel()
    if let activeURL = cleanup.activeStagingURL {
      try? FileManager.default.removeItem(at: activeURL)
    }
    if let stagedToCleanup = cleanup.staged {
      TodoImagePreparer.cleanupStagedDropInput(stagedToCleanup)
    }
  }

  var isCancelled: Bool {
    state.withLock { current in
      if case .cancelled = current.status { return true }
      return false
    }
  }

  func setProgress(_ progress: Progress) {
    let boxed = SendableProgress(value: progress)
    let shouldCancel = state.withLock { current -> Bool in
      switch current.status {
      case .pending, .waiting:
        current.progress = boxed
        return false
      case .cancelled:
        return true
      case .completed, .consumed:
        return false
      }
    }
    if shouldCancel {
      progress.cancel()
    }
  }

  func registerStagingURL(_ url: URL) -> Bool {
    state.withLock { current in
      switch current.status {
      case .pending, .waiting:
        current.activeStagingURL = url
        return true
      case .cancelled, .completed, .consumed:
        return false
      }
    }
  }

  func clearStagingURL(_ url: URL) {
    state.withLock { current in
      if current.activeStagingURL == url {
        current.activeStagingURL = nil
      }
    }
  }

  func startTimeout(_ timeout: Duration) {
    let task = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self else { return }
      self.cancelIfPending(returning: .failure(TodoImagePreparationError.invalidImage))
    }
    let previousTask = state.withLock { current -> (previous: Task<Void, Never>?, rejectNew: Bool) in
      switch current.status {
      case .pending, .waiting:
        let previous = current.timeoutTask
        current.timeoutTask = task
        return (previous, false)
      case .completed, .consumed, .cancelled:
        return (nil, true)
      }
    }
    previousTask.previous?.cancel()
    if previousTask.rejectNew {
      task.cancel()
    }
  }

  func finish(_ result: Result<TodoStagedDropInput, Error>?) {
    let outcome = state.withLock { current -> (
      continuation: CheckedContinuation<Result<TodoStagedDropInput, Error>?, Never>?,
      cleanup: TodoStagedDropInput?,
      timeoutTask: Task<Void, Never>?
    ) in
      let timeoutTask = current.timeoutTask
      current.timeoutTask = nil
      current.activeStagingURL = nil
      switch current.status {
      case .pending:
        current.status = .completed(result)
        return (nil, nil, timeoutTask)
      case .waiting(let cont):
        current.status = .consumed
        return (cont, nil, timeoutTask)
      case .cancelled, .completed, .consumed:
        if case .success(let staged)? = result {
          return (nil, staged, timeoutTask)
        }
        return (nil, nil, timeoutTask)
      }
    }
    outcome.timeoutTask?.cancel()
    if let cleanup = outcome.cleanup {
      TodoImagePreparer.cleanupStagedDropInput(cleanup)
    }
    outcome.continuation?.resume(returning: result)
  }

  func cancel(returning result: Result<TodoStagedDropInput, Error>? = nil) {
    let outcome = state.withLock { current -> (
      continuation: CheckedContinuation<Result<TodoStagedDropInput, Error>?, Never>?,
      progress: SendableProgress?,
      activeStagingURL: URL?,
      cleanup: TodoStagedDropInput?,
      timeoutTask: Task<Void, Never>?
    ) in
      let timeoutTask = current.timeoutTask
      current.timeoutTask = nil
      let progress = current.progress
      current.progress = nil
      let activeURL = current.activeStagingURL
      current.activeStagingURL = nil
      switch current.status {
      case .pending:
        current.status = .cancelled(result)
        return (nil, progress, activeURL, nil, timeoutTask)
      case .waiting(let cont):
        current.status = .cancelled(nil)
        return (cont, progress, activeURL, nil, timeoutTask)
      case .completed(let completedResult):
        current.status = .cancelled(nil)
        if case .success(let staged)? = completedResult {
          return (nil, progress, activeURL, staged, timeoutTask)
        }
        return (nil, progress, activeURL, nil, timeoutTask)
      case .consumed, .cancelled:
        return (nil, progress, activeURL, nil, timeoutTask)
      }
    }
    outcome.timeoutTask?.cancel()
    outcome.progress?.value.cancel()
    if let activeURL = outcome.activeStagingURL {
      try? FileManager.default.removeItem(at: activeURL)
    }
    if let cleanup = outcome.cleanup {
      TodoImagePreparer.cleanupStagedDropInput(cleanup)
    }
    outcome.continuation?.resume(returning: result)
  }

  private func cancelIfPending(returning result: Result<TodoStagedDropInput, Error>?) {
    let outcome = state.withLock { current -> (
      continuation: CheckedContinuation<Result<TodoStagedDropInput, Error>?, Never>?,
      progress: SendableProgress?,
      activeStagingURL: URL?,
      timeoutTask: Task<Void, Never>?
    ) in
      let timeoutTask = current.timeoutTask
      current.timeoutTask = nil
      switch current.status {
      case .pending:
        let progress = current.progress
        current.progress = nil
        let activeURL = current.activeStagingURL
        current.activeStagingURL = nil
        current.status = .cancelled(result)
        return (nil, progress, activeURL, timeoutTask)
      case .waiting(let cont):
        let progress = current.progress
        current.progress = nil
        let activeURL = current.activeStagingURL
        current.activeStagingURL = nil
        current.status = .cancelled(nil)
        return (cont, progress, activeURL, timeoutTask)
      case .completed, .consumed, .cancelled:
        return (nil, nil, nil, timeoutTask)
      }
    }
    outcome.timeoutTask?.cancel()
    outcome.progress?.value.cancel()
    if let activeURL = outcome.activeStagingURL {
      try? FileManager.default.removeItem(at: activeURL)
    }
    outcome.continuation?.resume(returning: result)
  }

  func awaitResult() async -> Result<TodoStagedDropInput, Error>? {
    if Task.isCancelled {
      cancel()
      return nil
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let immediate = state.withLock { current -> (
          done: Bool,
          value: Result<TodoStagedDropInput, Error>?
        ) in
          switch current.status {
          case .completed(let result):
            current.status = .consumed
            return (true, result)
          case .cancelled(let result):
            current.status = .cancelled(nil)
            return (true, result)
          case .consumed:
            return (true, nil)
          case .pending:
            current.status = .waiting(continuation)
            return (false, nil)
          case .waiting:
            return (true, nil)
          }
        }
        if immediate.done {
          continuation.resume(returning: immediate.value)
        }
      }
    } onCancel: {
      self.cancel()
    }
  }
}

struct TodoStartedDropLoad: Sendable {
  private let bridge: DropLoadBridge

  fileprivate init(bridge: DropLoadBridge) {
    self.bridge = bridge
  }

  var value: Result<TodoStagedDropInput, Error>? {
    get async {
      await awaitValue()
    }
  }

  func awaitValue() async -> Result<TodoStagedDropInput, Error>? {
    await bridge.awaitResult()
  }

  func cancel() {
    bridge.cancel()
  }
}

enum TodoImagePreparationError: LocalizedError, Equatable {
  case emptyClipboard
  case unsupportedFormat
  case invalidImage
  case inputTooLarge
  case batchTooLarge
  case tooLarge

  var errorDescription: String? {
    switch self {
    case .emptyClipboard:
      String(appLocalized: "剪贴板中没有可粘贴的图片。")
    case .unsupportedFormat:
      String(appLocalized: "仅支持 PNG、JPEG、WebP、HEIC 或 GIF 图片。")
    case .invalidImage:
      String(appLocalized: "无法读取或编码该图片。")
    case .inputTooLarge:
      String(appLocalized: "图片文件超过 32 MB 读取上限，无法处理。")
    case .batchTooLarge:
      String(appLocalized: "单次粘贴图片总大小超过 64 MB 上限，部分图片未加入。")
    case .tooLarge:
      String(appLocalized: "图片体积超过 10 MB 上限，无法上传。")
    }
  }
}

enum TodoImagePreparer {
  private static let maxInputBytes = YunleMigrationFile.maxPreviewBytes
  private static let supportedPassthroughTypes: [(type: UTType, mime: String, ext: String)] = [
    (.png, "image/png", "png"),
    (.jpeg, "image/jpeg", "jpg"),
    (.webP, "image/webp", "webp"),
    (.heic, "image/heic", "heic"),
    (.gif, "image/gif", "gif"),
  ]
  private static let textPasteboardTypes: Set<NSPasteboard.PasteboardType> = [
    .string,
    .rtf,
    .rtfd,
    .html,
    NSPasteboard.PasteboardType("public.utf8-plain-text"),
    NSPasteboard.PasteboardType("public.utf16-plain-text"),
    NSPasteboard.PasteboardType("public.utf16-external-plain-text"),
    NSPasteboard.PasteboardType("public.plain-text"),
  ]

  static let maxClipboardBatchBytes = 64 * 1024 * 1024

  @MainActor
  static func extractClipboardRawInputs(
    from pasteboard: NSPasteboard = .general,
    requireImageOnly: Bool = false
  ) -> [TodoClipboardRawInput] {
    extractClipboardBatch(from: pasteboard, requireImageOnly: requireImageOnly, maxCount: Int.max).inputs
  }

  @MainActor
  static func extractClipboardBatch(
    from pasteboard: NSPasteboard = .general,
    requireImageOnly: Bool = false,
    maxCount: Int,
    maxInputBytes: Int = TodoImagePreparer.maxInputBytes,
    maxTotalBytes: Int = TodoImagePreparer.maxClipboardBatchBytes
  ) -> (inputs: [TodoClipboardRawInput], exceededLimit: Bool, tooLargeError: TodoImagePreparationError?) {
    guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
      return ([], false, nil)
    }

    if requireImageOnly && pasteboardContainsTextContent(items: items) {
      return ([], false, nil)
    }

    let preferredImageTypes: [UTType] = [.png, .jpeg, .heic, .webP, .gif, .tiff]
    let clampedMax = max(0, maxCount)
    let clampedMaxItemBytes = max(0, maxInputBytes)
    let clampedMaxBytes = max(0, maxTotalBytes)
    var inputs: [TodoClipboardRawInput] = []
    var readPayloadBytes = 0
    var exceededLimit = false
    var rejectedItemTooLarge = false
    var rejectedBatchTooLarge = false

    for item in items {
      // Classify candidates strictly from advertised types before requesting any image representation payload.
      let advertisedTypes = Set(item.types)
      let matchedCandidate = preferredImageTypes.first {
        advertisedTypes.contains(NSPasteboard.PasteboardType($0.identifier))
      }
      let advertisesFileURL = advertisedTypes.contains(.fileURL)
      guard matchedCandidate != nil || advertisesFileURL else {
        continue
      }

      if let candidateType = matchedCandidate {
        if inputs.count >= clampedMax {
          exceededLimit = true
          break
        }
        if readPayloadBytes >= clampedMaxBytes {
          rejectedBatchTooLarge = true
          break
        }
        let pbType = NSPasteboard.PasteboardType(candidateType.identifier)
        if let data = item.data(forType: pbType), !data.isEmpty {
          readPayloadBytes += data.count
          if data.count > clampedMaxItemBytes {
            rejectedItemTooLarge = true
            continue
          }
          if readPayloadBytes > clampedMaxBytes {
            rejectedBatchTooLarge = true
            break
          }
          inputs.append(.data(data, candidateType))
          continue
        }
      }
      if advertisesFileURL {
        if readPayloadBytes >= clampedMaxBytes {
          rejectedBatchTooLarge = true
          break
        }
        if let rawURL = item.string(forType: .fileURL),
           let fileURL = URL(string: rawURL),
           fileURL.isFileURL,
           isSupportedImageFileURL(fileURL) {
          if inputs.count >= clampedMax {
            exceededLimit = true
            break
          }
          inputs.append(.fileURL(fileURL))
        }
      }
    }

    let tooLargeError: TodoImagePreparationError? = rejectedBatchTooLarge
      ? .batchTooLarge
      : (rejectedItemTooLarge ? .inputTooLarge : nil)
    return (inputs, exceededLimit, tooLargeError)
  }

  static let defaultDropLoadTimeout: Duration = .seconds(15)

  private static var dropStagingRoot: URL {
    FileManager.default.temporaryDirectory.appending(path: "augma-todo-drop", directoryHint: .isDirectory)
  }

  private static let processStagingDirName = "pid-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.lowercased().prefix(8))"

  private static var dropStagingDirectory: URL {
    dropStagingRoot.appending(path: processStagingDirName, directoryHint: .isDirectory)
  }

  static var dropStagingDirectoryForTesting: URL { dropStagingDirectory }

  static func reclaimAbandonedDropStaging(
    in root: URL? = nil,
    currentProcessID: Int32 = ProcessInfo.processInfo.processIdentifier,
    currentSessionDirName: String? = nil,
    isProcessAlive: ((Int32) -> Bool)? = nil
  ) {
    let fm = FileManager.default
    let targetRoot = root ?? dropStagingRoot
    let activeDirName = currentSessionDirName ?? processStagingDirName
    let aliveCheck = isProcessAlive ?? { pid in
      pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
    guard let entries = try? fm.contentsOfDirectory(
      at: targetRoot,
      includingPropertiesForKeys: [.isDirectoryKey]
    ) else {
      return
    }
    for entry in entries {
      let name = entry.lastPathComponent
      if name == activeDirName { continue }
      let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
      if !isDirectory {
        try? fm.removeItem(at: entry)
        continue
      }
      if name.hasPrefix("pid-") {
        let parts = name.split(separator: "-")
        if parts.count >= 2, let pid = Int32(parts[1]) {
          if pid == currentProcessID || !aliveCheck(pid) {
            try? fm.removeItem(at: entry)
          }
          continue
        }
      }
      try? fm.removeItem(at: entry)
    }
  }

  private static func stageBoundedTempCopy(
    from sourceURL: URL,
    preferredExtension: String,
    bridge: DropLoadBridge? = nil,
    onChunkWrittenForTesting: (@Sendable () -> Void)? = nil
  ) throws -> URL {
    if bridge?.isCancelled == true {
      throw CancellationError()
    }
    let accessing = sourceURL.startAccessingSecurityScopedResource()
    defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

    let values = try? sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    if let isRegular = values?.isRegularFile, !isRegular {
      throw TodoImagePreparationError.unsupportedFormat
    }
    if let fileSize = values?.fileSize, fileSize > maxInputBytes {
      throw TodoImagePreparationError.inputTooLarge
    }

    let handle = try FileHandle(forReadingFrom: sourceURL)
    defer { try? handle.close() }

    let fm = FileManager.default
    try fm.createDirectory(at: dropStagingRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: dropStagingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let cleanExt = preferredExtension.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) } && !preferredExtension.isEmpty
      ? preferredExtension
      : "img"
    let destURL = dropStagingDirectory
      .appending(path: UUID().uuidString.lowercased())
      .appendingPathExtension(cleanExt)
    guard fm.createFile(atPath: destURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
      throw TodoImagePreparationError.invalidImage
    }
    if let bridge, !bridge.registerStagingURL(destURL) {
      try? fm.removeItem(at: destURL)
      throw CancellationError()
    }
    do {
      let outHandle = try FileHandle(forWritingTo: destURL)
      defer { try? outHandle.close() }
      var total = 0
      while true {
        if bridge?.isCancelled == true {
          throw CancellationError()
        }
        let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
        if bridge?.isCancelled == true {
          throw CancellationError()
        }
        if chunk.isEmpty { break }
        total += chunk.count
        if total > maxInputBytes {
          throw TodoImagePreparationError.inputTooLarge
        }
        try outHandle.write(contentsOf: chunk)
        onChunkWrittenForTesting?()
      }
      if total == 0 {
        throw TodoImagePreparationError.invalidImage
      }
      return destURL
    } catch {
      bridge?.clearStagingURL(destURL)
      try? fm.removeItem(at: destURL)
      throw error
    }
  }

  static let maxDropFileURLProbes = 64
  static let maxDropImageProbes = 20

  static func selectDropProvidersForLoading(
    _ providers: [NSItemProvider],
    remainingCapacity: Int,
    maxFileURLProbes: Int = TodoImagePreparer.maxDropFileURLProbes,
    maxImageProbes: Int = TodoImagePreparer.maxDropImageProbes
  ) -> (providersToLoad: [NSItemProvider], preExceededLimit: Bool) {
    let imageTypes: [UTType] = [.png, .jpeg, .heic, .webP, .gif, .tiff, .image]
    let matching = providers.filter { provider in
      provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        || imageTypes.contains(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) })
    }
    guard !matching.isEmpty else {
      return ([], false)
    }
    let clampedCapacity = max(0, remainingCapacity)
    guard clampedCapacity > 0 else {
      return ([], true)
    }
    let fileURLProbeLimit = max(clampedCapacity, maxFileURLProbes)
    let imageProbeLimit = max(clampedCapacity, maxImageProbes)
    var fileURLProbeCount = 0
    var imageProbeCount = 0
    var selected: [NSItemProvider] = []
    var preExceededLimit = false
    for provider in matching {
      if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        if fileURLProbeCount < fileURLProbeLimit {
          selected.append(provider)
          fileURLProbeCount += 1
        } else {
          preExceededLimit = true
        }
      } else {
        if imageProbeCount < imageProbeLimit {
          selected.append(provider)
          imageProbeCount += 1
        } else {
          preExceededLimit = true
        }
      }
    }
    return (selected, preExceededLimit)
  }

  /// Begins loading an `NSItemProvider` synchronously (required inside SwiftUI's `onDrop` callback
  /// before the provider expires) while bounding staged temp copies to `maxInputBytes`.
  @MainActor
  static func startItemProviderLoad(
    _ provider: NSItemProvider,
    timeout: Duration = TodoImagePreparer.defaultDropLoadTimeout,
    onStageCopyChunkForTesting: (@Sendable () -> Void)? = nil
  ) -> TodoStartedDropLoad {
    let bridge = DropLoadBridge()
    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        if bridge.isCancelled { return }
        let resolved: URL?
        if let directURL = item as? URL {
          resolved = directURL
        } else if let nsURL = item as? NSURL {
          resolved = nsURL as URL
        } else if let data = item as? Data {
          resolved = URL(dataRepresentation: data, relativeTo: nil)
        } else {
          resolved = nil
        }
        guard let resolved, isSupportedImageFileURL(resolved) else {
          bridge.finish(nil)
          return
        }
        bridge.finish(.success(.fileURL(resolved)))
      }
      bridge.startTimeout(timeout)
    } else {
      let imageTypes: [UTType] = [.png, .jpeg, .heic, .webP, .gif, .tiff, .image]
      if let matchedType = imageTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) {
        let progress = provider.loadFileRepresentation(forTypeIdentifier: matchedType.identifier) { tempURL, _ in
          if bridge.isCancelled { return }
          guard let tempURL else {
            bridge.finish(.failure(TodoImagePreparationError.invalidImage))
            return
          }
          do {
            let ext = tempURL.pathExtension.isEmpty ? (matchedType.preferredFilenameExtension ?? "img") : tempURL.pathExtension
            let stagedURL = try stageBoundedTempCopy(
              from: tempURL,
              preferredExtension: ext,
              bridge: bridge,
              onChunkWrittenForTesting: onStageCopyChunkForTesting
            )
            bridge.finish(.success(.stagedTempFile(stagedURL)))
          } catch {
            if !bridge.isCancelled {
              bridge.finish(.failure(error))
            }
          }
        }
        bridge.setProgress(progress)
        bridge.startTimeout(timeout)
      } else {
        bridge.finish(nil)
      }
    }
    return TodoStartedDropLoad(bridge: bridge)
  }

  static func cleanupStagedDropInput(_ input: TodoStagedDropInput) {
    if case .stagedTempFile(let stagedURL) = input {
      try? FileManager.default.removeItem(at: stagedURL)
    }
  }

  static func prepareStagedDropInput(
    _ input: TodoStagedDropInput,
    usedFilenames: inout Set<String>,
    now: Date = .now
  ) throws -> TodoPreparedImage {
    defer { cleanupStagedDropInput(input) }
    switch input {
    case .fileURL(let url):
      return try prepareOne(.fileURL(url), usedFilenames: &usedFilenames, now: now)
    case .stagedTempFile(let url):
      return try prepareOne(.fileURL(url), usedFilenames: &usedFilenames, now: now)
    }
  }

  @MainActor
  static func prepareFromItemProvider(
    _ provider: NSItemProvider,
    usedFilenames: Set<String>,
    now: Date = .now
  ) async -> Result<(TodoPreparedImage, Set<String>), Error>? {
    let loadTask = startItemProviderLoad(provider)
    guard let loaded = await loadTask.value else {
      return nil
    }
    switch loaded {
    case .failure(let error):
      return .failure(error)
    case .success(let staged):
      return await Task.detached(priority: .userInitiated) {
        var nextUsed = usedFilenames
        do {
          let prepared = try prepareStagedDropInput(staged, usedFilenames: &nextUsed, now: now)
          return .success((prepared, nextUsed))
        } catch {
          return .failure(error)
        }
      }.value
    }
  }

  @MainActor
  private static func pasteboardContainsTextContent(items: [NSPasteboardItem]) -> Bool {
    for item in items {
      for type in item.types {
        if textPasteboardTypes.contains(type) {
          return true
        }
        if let ut = UTType(type.rawValue), ut.conforms(to: .text) {
          return true
        }
      }
    }
    return false
  }

  static func isSupportedImageFileURL(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    let accessing = url.startAccessingSecurityScopedResource()
    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .contentTypeKey]),
          values.isDirectory != true,
          values.isRegularFile == true else {
      return false
    }
    if let resourceType = values.contentType {
      return resourceType.conforms(to: .image)
    }
    let ext = url.pathExtension.lowercased()
    guard !ext.isEmpty, let extType = UTType(filenameExtension: ext) else { return false }
    return extType.conforms(to: .image)
  }

  static func isSupportedDownloadedImage(_ data: Data, expectedContentType: String) -> Bool {
    guard !data.isEmpty,
          data.count <= YunleMigrationFile.maxPreviewBytes,
          let expectedUTType = TodoCloudAttachment.utType(forMIME: expectedContentType),
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let detectedIdentifier = CGImageSourceGetType(source) as String?,
          let detectedUTType = UTType(detectedIdentifier),
          detectedUTType.conforms(to: expectedUTType),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0,
          width <= YunleMigrationFile.maxImageDimension,
          height <= YunleMigrationFile.maxImageDimension else {
      return false
    }
    return verifyDecodableImage(
      source: source,
      expectedWidth: width,
      expectedHeight: height,
      detectedType: detectedUTType,
      data: data
    )
  }

  static func prepareAll(
    _ inputs: [TodoClipboardRawInput],
    now: Date = .now
  ) -> [Result<TodoPreparedImage, Error>] {
    var usedFilenames: Set<String> = []
    return inputs.map { input in
      Result {
        try prepareOne(input, usedFilenames: &usedFilenames, now: now)
      }
    }
  }

  static func prepareOne(
    _ input: TodoClipboardRawInput,
    usedFilenames: inout Set<String>,
    now: Date = .now
  ) throws -> TodoPreparedImage {
    var prepared: TodoPreparedImage
    switch input {
    case .data(let data, let hint):
      prepared = try prepare(data: data, suggestedFilename: nil, utTypeHint: hint, now: now)
    case .fileURL(let url):
      prepared = try prepare(fileURL: url, now: now)
    }
    let deduplicatedName = uniqueFilename(prepared.filename, used: &usedFilenames)
    if deduplicatedName != prepared.filename {
      prepared = TodoPreparedImage(
        filename: deduplicatedName,
        contentType: prepared.contentType,
        data: prepared.data,
        sha256: prepared.sha256,
        width: prepared.width,
        height: prepared.height
      )
    }
    return prepared
  }

  static func prepare(fileURL: URL, now: Date = .now) throws -> TodoPreparedImage {
    guard fileURL.isFileURL else { throw TodoImagePreparationError.unsupportedFormat }
    let accessing = fileURL.startAccessingSecurityScopedResource()
    defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }

    let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentTypeKey])
    if let isRegular = values?.isRegularFile {
      guard isRegular else { throw TodoImagePreparationError.unsupportedFormat }
    } else if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType != .typeRegular {
      throw TodoImagePreparationError.unsupportedFormat
    }
    if let fileSize = values?.fileSize, fileSize > maxInputBytes {
      throw TodoImagePreparationError.inputTooLarge
    }
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxInputBytes + 1) ?? Data()
    guard !data.isEmpty else { throw TodoImagePreparationError.invalidImage }
    guard data.count <= maxInputBytes else { throw TodoImagePreparationError.inputTooLarge }
    return try prepare(
      data: data,
      suggestedFilename: fileURL.lastPathComponent,
      utTypeHint: values?.contentType,
      now: now
    )
  }

  static func prepare(
    data: Data,
    suggestedFilename: String? = nil,
    utTypeHint: UTType? = nil,
    now: Date = .now
  ) throws -> TodoPreparedImage {
    guard !data.isEmpty else { throw TodoImagePreparationError.invalidImage }
    guard data.count <= maxInputBytes else { throw TodoImagePreparationError.inputTooLarge }

    var sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    if let utTypeHint {
      sourceOptions[kCGImageSourceTypeIdentifierHint] = utTypeHint.identifier
    }

    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
          let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
          rawWidth > 0, rawHeight > 0,
          rawWidth <= YunleMigrationFile.maxImageDimension,
          rawHeight <= YunleMigrationFile.maxImageDimension else {
      throw TodoImagePreparationError.invalidImage
    }

    let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
    let swapsAxes = (5...8).contains(orientation)
    let orientedWidth = swapsAxes ? rawHeight : rawWidth
    let orientedHeight = swapsAxes ? rawWidth : rawHeight

    let detectedType = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) } ?? utTypeHint
    guard verifyDecodableImage(
      source: source,
      expectedWidth: rawWidth,
      expectedHeight: rawHeight,
      detectedType: detectedType,
      data: data
    ) else {
      throw TodoImagePreparationError.invalidImage
    }
    if let detectedType,
       let passthrough = supportedPassthroughTypes.first(where: { detectedType.conforms(to: $0.type) }),
       data.count <= TodoCloudAttachment.maxUploadBytes {
      let filename = sanitizedFilename(suggestedFilename, defaultExtension: passthrough.ext, now: now)
      return TodoPreparedImage(
        filename: filename,
        contentType: passthrough.mime,
        data: data,
        sha256: sha256Hex(data),
        width: orientedWidth,
        height: orientedHeight
      )
    }

    let encoded = try reencodeToFitLimit(source: source, maxSourceSide: max(orientedWidth, orientedHeight))
    let filename = sanitizedFilename(suggestedFilename, defaultExtension: encoded.ext, now: now)
    return TodoPreparedImage(
      filename: filename,
      contentType: encoded.mime,
      data: encoded.data,
      sha256: sha256Hex(encoded.data),
      width: encoded.width,
      height: encoded.height
    )
  }

  private static func reencodeToFitLimit(
    source: CGImageSource,
    maxSourceSide: Int
  ) throws -> (data: Data, mime: String, ext: String, width: Int, height: Int) {
    let initialMaxSide = min(maxSourceSide, TodoAttachmentPreviewer.maxLightboxPixelSize)
    if let fullCG = decodeTransformedCGImage(source: source, maxPixelSize: initialMaxSide) {
      if hasAlpha(fullCG),
         let pngData = encodeImage(fullCG, type: .png, quality: nil),
         pngData.count <= TodoCloudAttachment.maxUploadBytes {
        return (pngData, "image/png", "png", fullCG.width, fullCG.height)
      }
      if !hasAlpha(fullCG),
         max(fullCG.width, fullCG.height) <= 2560,
         let pngData = encodeImage(fullCG, type: .png, quality: nil),
         pngData.count <= 4 * 1024 * 1024 {
        return (pngData, "image/png", "png", fullCG.width, fullCG.height)
      }
      for quality in [0.88, 0.78, 0.65] {
        if let jpegData = encodeImage(fullCG, type: .jpeg, quality: quality),
           jpegData.count <= TodoCloudAttachment.maxUploadBytes {
          return (jpegData, "image/jpeg", "jpg", fullCG.width, fullCG.height)
        }
      }
    }

    for targetSide in [2560, 1920] where targetSide < initialMaxSide {
      guard let resized = decodeTransformedCGImage(source: source, maxPixelSize: targetSide) else { continue }
      for quality in [0.82, 0.7] {
        if let jpegData = encodeImage(resized, type: .jpeg, quality: quality),
           jpegData.count <= TodoCloudAttachment.maxUploadBytes {
          return (jpegData, "image/jpeg", "jpg", resized.width, resized.height)
        }
      }
    }

    throw TodoImagePreparationError.tooLarge
  }

  private static func hasCompletePNGStructure(_ data: Data) -> Bool {
    let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard data.count >= 8, data.prefix(8).elementsEqual(signature) else {
      return false
    }
    var offset = 8
    var sawIDAT = false
    while offset <= data.count - 12 {
      let chunkLength = (Int(data[offset]) << 24)
        | (Int(data[offset + 1]) << 16)
        | (Int(data[offset + 2]) << 8)
        | Int(data[offset + 3])
      guard chunkLength >= 0, chunkLength <= data.count - offset - 12 else {
        return false
      }
      let b0 = data[offset + 4]
      let b1 = data[offset + 5]
      let b2 = data[offset + 6]
      let b3 = data[offset + 7]
      if b0 == 0x49 && b1 == 0x44 && b2 == 0x41 && b3 == 0x54 { // IDAT
        sawIDAT = true
      } else if b0 == 0x49 && b1 == 0x45 && b2 == 0x4E && b3 == 0x44 { // IEND
        return chunkLength == 0 && sawIDAT
      }
      offset += 12 + chunkLength
    }
    return false
  }

  private static let maxValidationDecodePixelSize = 512

  private static func verifyDecodableImage(
    source: CGImageSource,
    expectedWidth: Int,
    expectedHeight: Int,
    detectedType: UTType?,
    data: Data
  ) -> Bool {
    guard expectedWidth > 0,
          expectedHeight > 0,
          CGImageSourceGetStatus(source) == .statusComplete,
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
      return false
    }
    if detectedType?.conforms(to: .png) == true, !hasCompletePNGStructure(data) {
      return false
    }
    let boundedMaxSide = max(1, min(max(expectedWidth, expectedHeight), maxValidationDecodePixelSize))
    let decodeOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: boundedMaxSide,
    ]
    guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeOptions as CFDictionary),
          decoded.width > 0,
          decoded.height > 0,
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
      return false
    }
    return true
  }

  private static func decodeTransformedCGImage(source: CGImageSource, maxPixelSize: Int) -> CGImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  private static func encodeImage(_ image: CGImage, type: UTType, quality: Double?) -> Data? {
    let mutableData = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(mutableData, type.identifier as CFString, 1, nil) else {
      return nil
    }
    var properties: [CFString: Any] = [:]
    if let quality {
      properties[kCGImageDestinationLossyCompressionQuality] = quality
    }
    CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return mutableData as Data
  }

  private static func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
      return true
    case .none, .noneSkipFirst, .noneSkipLast:
      return false
    @unknown default:
      return false
    }
  }

  private static func sanitizedFilename(_ raw: String?, defaultExtension: String, now: Date) -> String {
    let clean = raw?
      .replacingOccurrences(of: "\\", with: "/")
      .components(separatedBy: "/").last?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if clean.isEmpty || clean == "." || clean == ".." {
      return defaultPastedFilename(extension: defaultExtension, now: now)
    }
    let stem = (clean as NSString).deletingPathExtension
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let safeStem = stem.isEmpty || stem == "." || stem == ".." ? "pasted" : String(stem.prefix(120))
    return "\(safeStem).\(defaultExtension)"
  }

  private static func defaultPastedFilename(extension ext: String, now: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return "pasted-\(formatter.string(from: now)).\(ext)"
  }

  private static func uniqueFilename(_ candidate: String, used: inout Set<String>) -> String {
    if used.insert(candidate).inserted {
      return candidate
    }
    let ns = candidate as NSString
    let ext = ns.pathExtension
    let stem = ns.deletingPathExtension
    var index = 2
    while true {
      let next = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
      if used.insert(next).inserted {
        return next
      }
      index += 1
    }
  }

  static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

protocol TodoAttachmentKeyStorage: Sendable {
  func loadOrCreateKey(for accountUID: String) -> SymmetricKey?
  func loadKey(for accountUID: String) -> SymmetricKey?
  @discardableResult
  func removeKey(for accountUID: String) -> Bool
}

struct KeychainTodoAttachmentKeyStorage: TodoAttachmentKeyStorage {
  private var service: String {
    (Bundle.main.bundleIdentifier ?? "cn.yunyoujun.augma.desktop-demo") + ".yunle-todo-attachment-cache"
  }

  private func accountKey(_ uid: String) -> String {
    SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func baseQuery(for uid: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: accountKey(uid),
    ]
  }

  func loadKey(for accountUID: String) -> SymmetricKey? {
    var query = baseQuery(for: accountUID)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
      return nil
    }
    return SymmetricKey(data: data)
  }

  func loadOrCreateKey(for accountUID: String) -> SymmetricKey? {
    if let existing = loadKey(for: accountUID) {
      return existing
    }
    let newKey = SymmetricKey(size: .bits256)
    let rawData = newKey.withUnsafeBytes { Data($0) }
    var item = baseQuery(for: accountUID)
    item[kSecValueData as String] = rawData
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecSuccess {
      return newKey
    }
    if status == errSecDuplicateItem {
      return loadKey(for: accountUID)
    }
    return nil
  }

  @discardableResult
  func removeKey(for accountUID: String) -> Bool {
    let status = SecItemDelete(baseQuery(for: accountUID) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }
}

final class MemoryTodoAttachmentKeyStorage: TodoAttachmentKeyStorage {
  private let keys = Mutex<[String: SymmetricKey]>([:])

  func loadKey(for accountUID: String) -> SymmetricKey? {
    keys.withLock { $0[accountUID] }
  }

  func loadOrCreateKey(for accountUID: String) -> SymmetricKey? {
    keys.withLock { store in
      if let existing = store[accountUID] { return existing }
      let created = SymmetricKey(size: .bits256)
      store[accountUID] = created
      return created
    }
  }

  @discardableResult
  func removeKey(for accountUID: String) -> Bool {
    keys.withLock { _ = $0.removeValue(forKey: accountUID) }
    return true
  }
}

actor TodoAttachmentDiskCache {
  static let maxAccountBytes: Int64 = 256 * 1024 * 1024

  private let rootDirectory: URL
  private let maxBytesPerAccount: Int64
  private let keyStorage: any TodoAttachmentKeyStorage
  private let onBeforeWrite: (@Sendable () async -> Void)?
  private let onAfterReadMiss: (@Sendable () async -> Void)?
  private let accountEpochs = Mutex<[String: UInt64]>([:])

  nonisolated func currentEpoch(for accountUID: String) -> UInt64 {
    accountEpochs.withLock { $0[accountUID] ?? 0 }
  }

  nonisolated func invalidateAccount(_ accountUID: String) {
    accountEpochs.withLock { $0[accountUID, default: 0] &+= 1 }
  }

  init(
    rootDirectory: URL,
    maxBytesPerAccount: Int64 = TodoAttachmentDiskCache.maxAccountBytes,
    keyStorage: any TodoAttachmentKeyStorage = KeychainTodoAttachmentKeyStorage(),
    onBeforeWrite: (@Sendable () async -> Void)? = nil,
    onAfterReadMiss: (@Sendable () async -> Void)? = nil
  ) {
    self.rootDirectory = rootDirectory
    self.maxBytesPerAccount = maxBytesPerAccount
    self.keyStorage = keyStorage
    self.onBeforeWrite = onBeforeWrite
    self.onAfterReadMiss = onAfterReadMiss
  }

  func readVerified(accountUID: String, attachment: TodoCloudAttachment) async -> Data? {
    let fileURL = cachedFileURL(accountUID: accountUID, attachment: attachment)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      await onAfterReadMiss?()
      return nil
    }
    guard let key = keyStorage.loadKey(for: accountUID),
          let sealedBytes = try? Data(contentsOf: fileURL) else {
      await onAfterReadMiss?()
      return nil
    }
    guard let sealedBox = try? AES.GCM.SealedBox(combined: sealedBytes),
          let plaintext = try? AES.GCM.open(sealedBox, using: key),
          attachment.verify(bytes: plaintext),
          TodoImagePreparer.isSupportedDownloadedImage(plaintext, expectedContentType: attachment.contentType) else {
      try? FileManager.default.removeItem(at: fileURL)
      await onAfterReadMiss?()
      return nil
    }
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
    return plaintext
  }

  @discardableResult
  func writeVerified(
    _ data: Data,
    accountUID: String,
    attachment: TodoCloudAttachment,
    expectedEpoch: UInt64
  ) async -> Bool {
    guard currentEpoch(for: accountUID) == expectedEpoch,
          attachment.verify(bytes: data),
          TodoImagePreparer.isSupportedDownloadedImage(data, expectedContentType: attachment.contentType),
          let key = keyStorage.loadOrCreateKey(for: accountUID),
          let sealedData = try? AES.GCM.seal(data, using: key).combined else {
      return false
    }
    if currentEpoch(for: accountUID) != expectedEpoch {
      return false
    }
    if let onBeforeWrite {
      await onBeforeWrite()
    }
    guard currentEpoch(for: accountUID) == expectedEpoch else {
      return false
    }
    let dir = accountDirectory(accountUID: accountUID)
    let fileURL = cachedFileURL(accountUID: accountUID, attachment: attachment)
    do {
      try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try sealedData.write(to: fileURL, options: .atomic)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date()], ofItemAtPath: fileURL.path)
      trimAccountDirectoryIfNeeded(dir)
      if currentEpoch(for: accountUID) != expectedEpoch {
        try? FileManager.default.removeItem(at: fileURL)
        if let remaining = try? FileManager.default.contentsOfDirectory(atPath: dir.path), remaining.isEmpty {
          try? FileManager.default.removeItem(at: dir)
        }
        return false
      }
      return FileManager.default.fileExists(atPath: fileURL.path)
    } catch {
      return false
    }
  }

  func remove(accountUID: String, attachment: TodoCloudAttachment) {
    let fileURL = cachedFileURL(accountUID: accountUID, attachment: attachment)
    try? FileManager.default.removeItem(at: fileURL)
  }

  @discardableResult
  func removeAccount(_ accountUID: String) -> Bool {
    invalidateAccount(accountUID)
    let dir = accountDirectory(accountUID: accountUID)
    let dirRemoved: Bool
    do {
      try FileManager.default.removeItem(at: dir)
      dirRemoved = true
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      dirRemoved = true
    } catch {
      dirRemoved = false
    }
    let keyRemoved = keyStorage.removeKey(for: accountUID)
    return dirRemoved && keyRemoved
  }

  private func accountDirectory(accountUID: String) -> URL {
    let hash = SHA256.hash(data: Data(accountUID.utf8)).map { String(format: "%02x", $0) }.joined()
    return rootDirectory.appending(path: hash, directoryHint: .isDirectory)
  }

  private func cachedFileURL(accountUID: String, attachment: TodoCloudAttachment) -> URL {
    let digestInput = attachment.verificationIdentity
    let fileHash = SHA256.hash(data: Data(digestInput.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    return accountDirectory(accountUID: accountUID)
      .appending(path: fileHash)
      .appendingPathExtension("enc")
  }

  private func trimAccountDirectoryIfNeeded(_ directory: URL) {
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else {
      return
    }
    var files: [(url: URL, size: Int64, mtime: Date)] = []
    var totalSize: Int64 = 0
    for url in entries {
      guard let values = try? url.resourceValues(forKeys: Set(keys)),
            values.isRegularFile == true else { continue }
      let size = Int64(values.fileSize ?? 0)
      let mtime = values.contentModificationDate ?? .distantPast
      totalSize += size
      files.append((url, size, mtime))
    }
    guard totalSize > maxBytesPerAccount else { return }
    files.sort { $0.mtime < $1.mtime }
    for file in files {
      guard totalSize > maxBytesPerAccount else { break }
      try? FileManager.default.removeItem(at: file.url)
      totalSize -= file.size
    }
  }
}
