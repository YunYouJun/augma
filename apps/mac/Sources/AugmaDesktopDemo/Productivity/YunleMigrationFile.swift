import CryptoKit
import Foundation
import UniformTypeIdentifiers

struct YunleMigrationFile: Decodable, Equatable, Hashable, Identifiable, Sendable {
  static let maxBackupBytes = 256 * 1024 * 1024
  static let maxPreviewBytes = 32 * 1024 * 1024
  static let maxImageDimension = 16384

  let id: String
  let name: String
  let contentBytes: String
  let sha256: String
  let size: Int

  var filename: String {
    let clean = name.replacingOccurrences(of: "\\", with: "/")
      .components(separatedBy: "/").last ?? ""
    if clean.isEmpty || clean == "." || clean == ".." { return String(appLocalized: "迁移附件") }
    return clean
  }

  var utType: UTType {
    let ext = (filename as NSString).pathExtension.lowercased()
    if !ext.isEmpty, let resolved = UTType(filenameExtension: ext) {
      return resolved
    }
    return .data
  }

  var isImage: Bool {
    utType.conforms(to: .image)
  }

  var validatedExtension: String {
    let rawExt = (filename as NSString).pathExtension.lowercased()
    let allowed = rawExt.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    if !rawExt.isEmpty && rawExt.count <= 12 && allowed {
      return rawExt
    }
    if let preferred = utType.preferredFilenameExtension {
      return preferred
    }
    return "bin"
  }

  var formattedSize: String {
    ByteCountFormatter.string(fromByteCount: Int64(max(0, size)), countStyle: .file)
  }

  func verifiedBytes() throws -> Data {
    try verifiedBytes(maxAllowedBytes: Self.maxBackupBytes)
  }

  func verifiedPreviewBytes() throws -> Data {
    guard size <= Self.maxPreviewBytes else {
      throw BackupError.previewTooLarge
    }
    return try verifiedBytes(maxAllowedBytes: Self.maxPreviewBytes, tooLargeError: .previewTooLarge)
  }

  private func verifiedBytes(maxAllowedBytes: Int, tooLargeError: BackupError = .damagedAttachment) throws -> Data {
    guard size >= 0 else { throw BackupError.damagedAttachment }
    guard size <= maxAllowedBytes else { throw tooLargeError }
    // Bound encoded length against BOTH the declared size and maxAllowedBytes before allocating decoded Data.
    let declaredMaxEncoded = (size / 3 + 2) * 4 + 4
    let limitMaxEncoded = (maxAllowedBytes / 3 + 2) * 4 + 4
    guard contentBytes.utf8.count <= limitMaxEncoded else { throw tooLargeError }
    guard contentBytes.utf8.count <= declaredMaxEncoded else { throw BackupError.damagedAttachment }
    guard let bytes = Data(base64Encoded: contentBytes),
          bytes.count == size,
          SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == sha256.lowercased() else {
      throw BackupError.damagedAttachment
    }
    return bytes
  }

  static func readBackup(_ url: URL) throws -> [UUID: [YunleMigrationFile]] {
    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    if let isRegular = values?.isRegularFile, !isRegular {
      throw BackupError.unsupported
    }
    if let fileSize = values?.fileSize, fileSize > maxBackupBytes {
      throw BackupError.backupTooLarge
    }
    let data = try Data(contentsOf: url)
    guard data.count <= maxBackupBytes else {
      throw BackupError.backupTooLarge
    }

    struct Backup: Decodable {
      struct List: Decodable {
        struct Task: Decodable {
          let id: String
          let attachments: [YunleMigrationFile]?
        }
        let id: String
        let tasks: [Task]
      }
      let version: Int
      let format: String
      let lists: [List]
    }
    let backup = try JSONDecoder().decode(Backup.self, from: data)
    guard backup.version == 1, backup.format == "yunlefun/microsoft-todo-backup" else { throw BackupError.unsupported }
    var result: [UUID: [YunleMigrationFile]] = [:]
    for list in backup.lists {
      for task in list.tasks {
        guard let files = task.attachments, !files.isEmpty else { continue }
        let id = try migratedTaskID(format: backup.format, listID: list.id, taskID: task.id)
        result[id, default: []].append(contentsOf: files)
      }
    }
    return result
  }

  struct Bookmark: Codable, Equatable, Sendable {
    let data: Data
    let securityScoped: Bool
  }

  static func createBookmark(for url: URL) -> Bookmark? {
    let accessing = url.startAccessingSecurityScopedResource()
    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
    if let scoped = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
      return Bookmark(data: scoped, securityScoped: true)
    }
    if let regular = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
      return Bookmark(data: regular, securityScoped: false)
    }
    return nil
  }

  static func resolveBookmark(_ bookmark: Bookmark) -> (url: URL, release: () -> Void)? {
    var stale = false
    var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
    if bookmark.securityScoped { options.insert(.withSecurityScope) }
    guard let url = try? URL(resolvingBookmarkData: bookmark.data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale),
          !stale else { return nil }
    let accessing = url.startAccessingSecurityScopedResource()
    return (url, { if accessing { url.stopAccessingSecurityScopedResource() } })
  }

  private static func migratedTaskID(format: String, listID: String, taskID: String) throws -> UUID {
    // Match the stable UUID in the YunLeFun Microsoft To Do importer.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let digest = Array(SHA256.hash(data: try encoder.encode([format, "task", listID, taskID])).prefix(16))
    var bytes = digest
    bytes[6] = (bytes[6] & 0x0f) | 0x80
    bytes[8] = (bytes[8] & 0x0f) | 0xa0
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }

  enum BackupError: LocalizedError {
    case unsupported, damagedAttachment, backupTooLarge, previewTooLarge, unsupportedImage
    var errorDescription: String? {
      switch self {
      case .unsupported: String(appLocalized: "请选择云乐坊导出的 Microsoft To Do 迁移备份。")
      case .damagedAttachment: String(appLocalized: "附件校验失败，请检查原始迁移备份。")
      case .backupTooLarge: String(appLocalized: "迁移备份文件超过 256 MB 上限，无法加载。")
      case .previewTooLarge: String(appLocalized: "附件体积超过 32 MB 预览上限，请直接另存为到本机查看。")
      case .unsupportedImage: String(appLocalized: "无法预览此图片，请尝试另存为后查看。")
      }
    }
  }
}
