import Foundation
import OSLog

indirect enum TodoJSON: Codable, Equatable, Sendable {
  case null, bool(Bool), number(Decimal), string(String), array([TodoJSON]), object([String: TodoJSON])

  init(from decoder: Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() { self = .null }
    else if let item = try? value.decode(Bool.self) { self = .bool(item) }
    else if let item = try? value.decode(String.self) { self = .string(item) }
    else if let item = try? value.decode(Decimal.self) { self = .number(item) }
    else if let item = try? value.decode([TodoJSON].self) { self = .array(item) }
    else { self = .object(try value.decode([String: TodoJSON].self)) }
  }

  func encode(to encoder: Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .null: try value.encodeNil()
    case .bool(let item): try value.encode(item)
    case .number(let item): try value.encode(item)
    case .string(let item): try value.encode(item)
    case .array(let item): try value.encode(item)
    case .object(let item): try value.encode(item)
    }
  }

  var text: String? { if case .string(let text) = self { text } else { nil } }
  var fields: [String: TodoJSON]? { if case .object(let values) = self { values } else { nil } }
  var items: [TodoJSON]? { if case .array(let values) = self { values } else { nil } }
}

struct YunleTodoRecord: Codable, Equatable, Identifiable, Sendable {
  enum Kind: String, Codable, Sendable { case list, task }
  let id: UUID
  let kind: Kind
  let version: Int
  let value: [String: TodoJSON]?
  let deletedAt: String?
  let createdAt: String?
  let updatedAt: String?

  init(id: UUID,
       kind: Kind,
       version: Int,
       value: [String: TodoJSON]?,
       deletedAt: String?,
       createdAt: String? = nil,
       updatedAt: String? = nil) {
    self.id = id
    self.kind = kind
    self.version = version
    self.value = value
    self.deletedAt = deletedAt
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  var title: String { value?["title"]?.text ?? "" }
  var completed: Bool { value?["status"]?.text == "completed" }
  var important: Bool { value?["importance"]?.text == "high" }
  var listID: UUID? { value?["listId"]?.text.flatMap(UUID.init(uuidString:)) }
  var body: String? { value?["body"]?.fields?["content"]?.text }
  var bodyIsHTML: Bool { value?["body"]?.fields?["contentType"]?.text?.lowercased() == "html" }
  var due: String? { value?["dueDateTime"]?.fields?["dateTime"]?.text }
}

struct YunleTodoMutation: Codable, Equatable, Sendable {
  let mutationId: UUID
  let id: UUID
  let kind: YunleTodoRecord.Kind
  let version: Int
  let value: [String: TodoJSON]?

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(mutationId.uuidString.lowercased(), forKey: .mutationId)
    try c.encode(id.uuidString.lowercased(), forKey: .id)
    try c.encode(kind, forKey: .kind)
    try c.encode(version, forKey: .version)
    try c.encode(value, forKey: .value)
  }
  private enum CodingKeys: String, CodingKey { case mutationId, id, kind, version, value }
}

struct YunleTodoPage: Decodable, Sendable {
  let records: [YunleTodoRecord]
  let cursor: String
  let hasMore: Bool
}

struct YunleAccount: Codable, Equatable, Sendable {
  let uid: String
  let label: String
  let access: String
  let refresh: String
  let expires: Date
  let issuer: String
  let clientID: String
  var displayName: String? = nil
  var avatarURL: String? = nil
  var profileUpdatedAt: Date? = nil
  var matchesIssuer: Bool { issuer == YunleTodoOAuth.issuer && clientID == YunleTodoOAuth.clientID }
  var effectiveLabel: String {
    if let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
      return trimmed
    }
    return label
  }
}

struct TodoAttachmentPresignRequest: Encodable, Equatable, Sendable {
  let mutationId: UUID
  let filename: String
  let contentType: String
  let size: Int
  let sha256: String
  let width: Int
  let height: Int

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(mutationId.uuidString.lowercased(), forKey: .mutationId)
    try c.encode(filename, forKey: .filename)
    try c.encode(contentType, forKey: .contentType)
    try c.encode(size, forKey: .size)
    try c.encode(sha256, forKey: .sha256)
    try c.encode(width, forKey: .width)
    try c.encode(height, forKey: .height)
  }

  private enum CodingKeys: String, CodingKey {
    case mutationId, filename, contentType, size, sha256, width, height
  }
}

struct TodoAttachmentPresignResponse: Decodable, Equatable, Sendable {
  let attachmentId: String
  let uploadUrl: String
  let method: String?
  let headers: [String: String]?
  let expiresAt: String?
}

struct TodoAttachmentCommitResponse: Decodable, Equatable, Sendable {
  let attachment: TodoCloudAttachment
  let record: YunleTodoRecord
}

struct TodoAttachmentDownloadResponse: Decodable, Equatable, Sendable {
  let url: String
  let expiresAt: String?
}

struct TodoAttachmentDeleteResponse: Decodable, Equatable, Sendable {
  let record: YunleTodoRecord
}

struct TodoAttachmentQuota: Decodable, Equatable, Sendable {
  enum UsageLevel: Equatable, Sendable {
    case normal
    case high
    case exceeded
  }

  let quotaBytes: Int64
  let usedBytes: Int64
  let reservedBytes: Int64
  let availableBytes: Int64
  let isOverQuota: Bool
  let membershipActive: Bool

  static func formatByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .binary)
  }

  var formattedUsedBytes: String {
    Self.formatByteCount(usedBytes)
  }

  var formattedQuotaBytes: String {
    Self.formatByteCount(quotaBytes)
  }

  var usageFraction: Double {
    guard quotaBytes > 0 else {
      return (isOverQuota || usedBytes > 0) ? 1 : 0
    }
    return min(1, max(0, Double(max(0, usedBytes)) / Double(quotaBytes)))
  }

  var usageLevel: UsageLevel {
    if isOverQuota || (quotaBytes > 0 && usedBytes >= quotaBytes) {
      return .exceeded
    }
    if usageFraction >= 0.8 {
      return .high
    }
    return .normal
  }
}

struct YunleMicrosoftSyncSummary: Codable, Equatable, Sendable {
  let syncedAt: String
  let newLists: Int
  let newTasks: Int
  let skippedDuplicates: Int
  let filteredCompleted: Int
  let oversizedTasks: Int
}

struct YunleMicrosoftStatus: Decodable, Equatable, Sendable {
  let enabled: Bool
  let connected: Bool
  let includeCompleted: Bool
  let connectedAt: String?
  let lastSyncedAt: String?
  let lastSyncSummary: YunleMicrosoftSyncSummary?
}

struct YunleMicrosoftConnectResponse: Decodable, Equatable, Sendable {
  let authorizeUrl: String
}

private struct YunleMicrosoftDisconnectResponse: Decodable {
  let ok: Bool
}

struct YunleTodoError: LocalizedError, Sendable {
  let status: Int
  let code: String?
  var errorDescription: String? {
    switch (status, code) {
    case (_, "invalid_grant"), (_, "invalid_token"), (_, "unauthenticated"), (_, "access_token_expired"): String(appLocalized: "云乐坊登录已过期，请重新登录。")
    case (401, _): String(appLocalized: "云乐坊登录已过期，请重新登录。")
    case (403, _): String(appLocalized: "此云乐坊账号尚未开通待办。")
    case (409, "list_not_empty"): String(appLocalized: "请先移动或删除清单中的待办。")
    case (409, "list_not_found"): String(appLocalized: "目标清单已变更，请刷新后重新选择。")
    case (409, "attachment_limit_exceeded"): String(appLocalized: "单条待办最多保留 20 个附件。")
    case (409, "upload_incomplete"): String(appLocalized: "图片直传未完成或校验不匹配，请重试。")
    case (409, _): String(appLocalized: "待办已在其他设备更新。已刷新数据，请核对后重试。")
    case (_, "microsoft_integration_unavailable"):
      String(appLocalized: "云乐坊服务端暂未开启微软 To Do 同步集成，请确认后端已配置。")
    case (_, "microsoft_not_connected"):
      String(appLocalized: "尚未绑定微软 To Do 账号，请先完成授权绑定。")
    case (_, "microsoft_reauth_required"):
      String(appLocalized: "微软 To Do 授权已失效，请重新连接微软账号。")
    case (_, "microsoft_throttled"):
      String(appLocalized: "微软 To Do 接口请求过于频繁，请稍后重试。")
    case (_, "microsoft_auth_unavailable"), (_, "microsoft_token_error"):
      String(appLocalized: "微软授权服务暂不可用，请稍后重试。")
    case (_, "microsoft_graph_error"):
      String(appLocalized: "拉取微软 To Do 数据失败，请稍后重试。")
    case (_, "invalid_microsoft_authorize_url"):
      String(appLocalized: "微软授权链接无效，请稍后重试。")
    case (_, "attachments_unavailable"), (_, "not_implemented"), (501, _):
      String(appLocalized: "云乐坊服务端暂未开启图片附件接口，请确认后端已部署。")
    case (404, "not_found"), (404, _):
      String(appLocalized: "目标待办或附件接口不存在。")
    case (_, "attachment_too_large"), (413, _):
      String(appLocalized: "请求内容或图片体积超过上限。")
    case (_, "unsupported_media_type"), (415, _):
      String(appLocalized: "不支持的图片格式。")
    case (_, "quota_exceeded"), (402, _):
      String(appLocalized: "账号附件存储空间已满。")
    case (429, _): String(appLocalized: "操作过于频繁，请稍后重试。")
    case (408, _), (504, _), (524, _):
      String(appLocalized: "云乐坊服务响应超时，请稍后重试。")
    case (400, _): String(appLocalized: "请求内容无效或过长。")
    default: String(appLocalized: "暂时无法连接云乐坊待办，请稍后重试。")
    }
  }
}

struct YunleTodoClient: Sendable {
  private static let logger = Logger(subsystem: "cn.yunyoujun.augma.desktop-demo", category: "YunleTodoClient")
  private struct Failure: Decodable { let error: String? }
  private static let allowedCOSUploadHeaderNames: Set<String> = [
    "content-type",
    "content-length",
    "content-md5",
    "cache-control",
    "content-disposition",
    "x-cos-security-token",
    "x-cos-storage-class",
    "x-cos-content-sha256",
    "x-cos-server-side-encryption",
  ]
  static let defaultAllowedObjectHosts: Set<String> = [
    "todo-attachments.yunle.fun",
    "todo-files.yunle.fun",
    "cos-todo.yunle.fun",
    "yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com",
  ]
  private static let knownLogErrorCodes: Set<String> = [
    "invalid_grant",
    "invalid_token",
    "unauthenticated",
    "access_token_expired",
    "list_not_empty",
    "list_not_found",
    "attachment_limit_exceeded",
    "upload_incomplete",
    "attachments_unavailable",
    "not_implemented",
    "not_found",
    "attachment_too_large",
    "unsupported_media_type",
    "quota_exceeded",
    "subject_mismatch",
    "microsoft_integration_unavailable",
    "microsoft_not_connected",
    "microsoft_reauth_required",
    "microsoft_throttled",
    "microsoft_auth_unavailable",
    "microsoft_graph_error",
    "microsoft_token_error",
    "invalid_microsoft_authorize_url",
  ]
  #if AUGMA_TODO_DEVELOPMENT
  static let api = URL(string: "https://todo-api.yunle.localhost:3461")!
  #else
  static let api = URL(string: "https://todo-api.yunle.fun")!
  #endif
  static let web = URL(string: "https://todo.yunle.fun")!
  static let defaultRequestTimeout: TimeInterval = 20
  static let defaultResourceTimeout: TimeInterval = 30
  static let microsoftSyncRequestTimeout: TimeInterval = 180
  static let microsoftSyncResourceTimeout: TimeInterval = 240
  var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
  var microsoftSyncTransport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
  var objectTransport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
  let allowedObjectHosts: Set<String>
  private let objectStreamTransport: (@Sendable (URLRequest, Int) async throws -> (Data, URLResponse))?

  init(transport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil,
       microsoftSyncTransport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil,
       objectTransport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil,
       objectSessionConfiguration: URLSessionConfiguration? = nil,
       allowedObjectHosts: Set<String> = YunleTodoClient.defaultAllowedObjectHosts) {
    self.allowedObjectHosts = Set(allowedObjectHosts.map { $0.lowercased() })

    if let transport {
      self.transport = transport
    } else {
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = Self.defaultRequestTimeout
      config.timeoutIntervalForResource = Self.defaultResourceTimeout
      let session = URLSession(configuration: config, delegate: TodoRedirectPolicy(), delegateQueue: nil)
      self.transport = { try await session.data(for: $0) }
    }

    if let microsoftSyncTransport {
      self.microsoftSyncTransport = microsoftSyncTransport
    } else if let transport {
      self.microsoftSyncTransport = transport
    } else {
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = Self.microsoftSyncRequestTimeout
      config.timeoutIntervalForResource = Self.microsoftSyncResourceTimeout
      let session = URLSession(configuration: config, delegate: TodoRedirectPolicy(), delegateQueue: nil)
      self.microsoftSyncTransport = { try await session.data(for: $0) }
    }

    if let objectTransport {
      self.objectTransport = objectTransport
      self.objectStreamTransport = nil
    } else if let transport, objectSessionConfiguration == nil {
      self.objectTransport = transport
      self.objectStreamTransport = nil
    } else {
      let config = (objectSessionConfiguration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = 30
      config.timeoutIntervalForResource = 60
      let session = URLSession(configuration: config, delegate: TodoRedirectPolicy(), delegateQueue: nil)
      let streamTransport: @Sendable (URLRequest, Int) async throws -> (Data, URLResponse) = { request, maxBytes in
        let (asyncBytes, response) = try await session.bytes(for: request)
        if maxBytes == 0 {
          asyncBytes.task.cancel()
          return (Data(), response)
        }
        if let httpResponse = response as? HTTPURLResponse {
          guard (200..<300).contains(httpResponse.statusCode) else {
            asyncBytes.task.cancel()
            return (Data(), response)
          }
          if httpResponse.expectedContentLength > Int64(maxBytes) {
            asyncBytes.task.cancel()
            throw YunleTodoError(status: 413, code: "attachment_too_large")
          }
        }
        var buffer = Data()
        if response.expectedContentLength > 0, response.expectedContentLength <= Int64(maxBytes) {
          buffer.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in asyncBytes {
          buffer.append(byte)
          if buffer.count > maxBytes {
            asyncBytes.task.cancel()
            throw YunleTodoError(status: 413, code: "attachment_too_large")
          }
        }
        return (buffer, response)
      }
      self.objectStreamTransport = streamTransport
      self.objectTransport = { try await streamTransport($0, TodoCloudAttachment.maxUploadBytes) }
    }
  }

  func page(_ cursor: String, access: String, uid: String) async throws -> YunleTodoPage {
    let url = Self.api.appending(path: "v1/todos/sync")
      .appending(queryItems: [.init(name: "cursor", value: cursor), .init(name: "limit", value: "100")])
    return try await request(url, token: access, expectedSubject: uid)
  }

  func mutate(_ mutation: YunleTodoMutation, access: String) async throws -> YunleTodoRecord {
    struct Reply: Decodable { let record: YunleTodoRecord }
    do {
      let response: Reply = try await request(Self.api.appending(path: "v1/todos/mutations"), token: access,
                                              method: "POST", data: JSONEncoder().encode(mutation))
      return response.record
    } catch let error as YunleTodoError {
      let keys = mutation.value?.keys.sorted().joined(separator: ",") ?? "nil"
      Self.logger.error("Mutation failed status=\(error.status) kind=\(mutation.kind.rawValue, privacy: .public) version=\(mutation.version) keys=[\(keys, privacy: .public)]")
      throw error
    }
  }

  func presignAttachmentUpload(taskID: UUID,
                               request payload: TodoAttachmentPresignRequest,
                               access: String,
                               uid: String) async throws -> TodoAttachmentPresignResponse {
    let url = Self.api
      .appending(path: "v1/todos/tasks")
      .appending(path: taskID.uuidString.lowercased())
      .appending(path: "attachments/presign")
    return try await request(url, token: access, method: "POST", data: JSONEncoder().encode(payload), expectedSubject: uid)
  }

  func uploadObject(to uploadURL: URL,
                    method: String = "PUT",
                    headers: [String: String]?,
                    contentType: String,
                    expiresAt: String? = nil,
                    data: Data) async throws {
    let validatedURL = try Self.validatedPresignedURL(
      uploadURL.absoluteString,
      expiresAt: expiresAt,
      allowedHosts: allowedObjectHosts
    )
    guard method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "PUT" else {
      throw YunleTodoError(status: 502, code: "invalid_presign_method")
    }
    var request = URLRequest(url: validatedURL, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = "PUT"
    request.httpBody = data
    let sanitized = try Self.sanitizedObjectUploadHeaders(
      headers,
      expectedContentType: contentType,
      expectedContentLength: data.count
    )
    for (name, value) in sanitized {
      request.setValue(value, forHTTPHeaderField: name)
    }
    let (_, response): (Data, URLResponse)
    if let objectStreamTransport {
      (_, response) = try await objectStreamTransport(request, 0)
    } else {
      (_, response) = try await objectTransport(request)
    }
    guard let status = (response as? HTTPURLResponse)?.statusCode else {
      throw YunleTodoError(status: 502, code: nil)
    }
    guard (200..<300).contains(status) else {
      Self.logger.error("COS upload failed status=\(status, privacy: .public)")
      throw YunleTodoError(status: status, code: "cos_upload_failed")
    }
  }

  func commitAttachmentUpload(taskID: UUID,
                              attachmentID: String,
                              mutationID: UUID,
                              access: String,
                              uid: String) async throws -> TodoAttachmentCommitResponse {
    let cleanID = try Self.validatedAttachmentID(attachmentID)
    struct CommitBody: Encodable {
      let mutationId: String
    }
    let url = Self.api
      .appending(path: "v1/todos/tasks")
      .appending(path: taskID.uuidString.lowercased())
      .appending(path: "attachments")
      .appending(path: cleanID)
      .appending(path: "commit")
    let body = try JSONEncoder().encode(CommitBody(mutationId: mutationID.uuidString.lowercased()))
    return try await request(url, token: access, method: "POST", data: body, expectedSubject: uid)
  }

  func presignAttachmentDownload(attachmentID: String,
                                 access: String,
                                 uid: String) async throws -> TodoAttachmentDownloadResponse {
    let cleanID = try Self.validatedAttachmentID(attachmentID)
    let url = Self.api
      .appending(path: "v1/todos/attachments")
      .appending(path: cleanID)
      .appending(path: "download-url")
    return try await request(url, token: access, method: "GET", expectedSubject: uid)
  }

  func downloadObject(from downloadURL: URL, maxBytes: Int, expiresAt: String? = nil) async throws -> Data {
    let validatedURL = try Self.validatedPresignedURL(
      downloadURL.absoluteString,
      expiresAt: expiresAt,
      allowedHosts: allowedObjectHosts
    )
    var request = URLRequest(url: validatedURL, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = "GET"
    let (body, response): (Data, URLResponse)
    if let objectStreamTransport {
      (body, response) = try await objectStreamTransport(request, maxBytes)
    } else {
      (body, response) = try await objectTransport(request)
    }
    guard let httpResponse = response as? HTTPURLResponse else {
      throw YunleTodoError(status: 502, code: nil)
    }
    let status = httpResponse.statusCode
    guard (200..<300).contains(status) else {
      Self.logger.error("COS download failed status=\(status, privacy: .public)")
      throw YunleTodoError(status: status, code: "cos_download_failed")
    }
    if httpResponse.expectedContentLength > Int64(maxBytes) {
      throw YunleTodoError(status: 413, code: "attachment_too_large")
    }
    guard body.count <= maxBytes else {
      throw YunleTodoError(status: 413, code: "attachment_too_large")
    }
    return body
  }

  func fetchAttachmentQuota(access: String, uid: String) async throws -> TodoAttachmentQuota {
    let url = Self.api.appending(path: "v1/todos/attachments/quota")
    return try await request(url, token: access, method: "GET", expectedSubject: uid)
  }

  func deleteAttachment(taskID: UUID,
                        attachmentID: String,
                        access: String,
                        uid: String) async throws -> TodoAttachmentDeleteResponse {
    let cleanID = try Self.validatedAttachmentID(attachmentID)
    let url = Self.api
      .appending(path: "v1/todos/tasks")
      .appending(path: taskID.uuidString.lowercased())
      .appending(path: "attachments")
      .appending(path: cleanID)
    return try await request(url, token: access, method: "DELETE", expectedSubject: uid)
  }

  static func validatedPresignedURL(_ raw: String,
                                    expiresAt: String?,
                                    allowedHosts: Set<String> = YunleTodoClient.defaultAllowedObjectHosts,
                                    now: Date = .now) throws -> URL {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          let rawHost = components.host, !rawHost.isEmpty,
          components.user == nil, components.password == nil else {
      throw YunleTodoError(status: 502, code: "invalid_presign_url")
    }
    let host = rawHost.lowercased()

    guard let cleanExpiry = expiresAt?.trimmingCharacters(in: .whitespacesAndNewlines),
          !cleanExpiry.isEmpty,
          let expiryDate = TodoDateCoding.parseISOInstant(cleanExpiry),
          expiryDate > now else {
      throw YunleTodoError(status: 502, code: "presign_expired")
    }

    #if AUGMA_TODO_DEVELOPMENT
    if (scheme == "http" || scheme == "https"), host == "localhost" || host == "127.0.0.1" {
      return url
    }
    #endif

    guard scheme == "https",
          components.port == nil || components.port == 443,
          isAllowedCOSOriginHost(host, allowedHosts: allowedHosts) else {
      throw YunleTodoError(status: 502, code: "invalid_presign_url")
    }
    return url
  }

  private static func isAllowedCOSOriginHost(_ host: String, allowedHosts: Set<String>) -> Bool {
    allowedHosts.contains(host)
  }

  static func sanitizedObjectUploadHeaders(_ headers: [String: String]?,
                                           expectedContentType: String,
                                           expectedContentLength: Int) throws -> [String: String] {
    var result: [String: String] = [:]
    var normalizedMap: [String: String] = [:]
    let expectedMime = TodoCloudAttachment.normalizedMIME(expectedContentType)

    for (key, value) in headers ?? [:] {
      let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
      let lower = cleanKey.lowercased()
      guard !cleanKey.isEmpty, allowedCOSUploadHeaderNames.contains(lower) else {
        continue
      }
      if let existing = normalizedMap[lower], existing != value {
        throw YunleTodoError(status: 502, code: "invalid_presign_headers")
      }
      if lower == "content-type",
         TodoCloudAttachment.normalizedMIME(value) != expectedMime {
        throw YunleTodoError(status: 502, code: "invalid_presign_headers")
      }
      if lower == "content-length",
         value.trimmingCharacters(in: .whitespacesAndNewlines) != String(expectedContentLength) {
        throw YunleTodoError(status: 502, code: "invalid_presign_headers")
      }
      normalizedMap[lower] = value
      result[cleanKey] = value
    }
    if normalizedMap["content-type"] == nil {
      result["Content-Type"] = expectedContentType
    }
    return result
  }

  static let defaultAllowedMicrosoftAuthHosts: Set<String> = [
    "login.microsoftonline.com",
    "login.microsoftonline.cn",
    "login.live.com",
  ]

  static func validatedMicrosoftAuthorizeURL(_ raw: String,
                                             allowedHosts: Set<String> = YunleTodoClient.defaultAllowedMicrosoftAuthHosts) throws -> URL {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          let rawHost = components.host, !rawHost.isEmpty,
          components.user == nil, components.password == nil else {
      throw YunleTodoError(status: 502, code: "invalid_microsoft_authorize_url")
    }
    let host = rawHost.lowercased()
    #if AUGMA_TODO_DEVELOPMENT
    if (scheme == "http" || scheme == "https"), host == "localhost" || host == "127.0.0.1" {
      return url
    }
    #endif
    guard scheme == "https",
          components.port == nil || components.port == 443,
          allowedHosts.contains(host) else {
      throw YunleTodoError(status: 502, code: "invalid_microsoft_authorize_url")
    }
    return url
  }

  func microsoftTodoStatus(access: String, uid: String) async throws -> YunleMicrosoftStatus {
    let url = Self.api.appending(path: "v1/integrations/microsoft-todo/status")
    return try await request(url, token: access, expectedSubject: uid)
  }

  func connectMicrosoftTodo(includeCompleted: Bool? = nil,
                            autoSync: Bool = true,
                            switchAccount: Bool = false,
                            access: String,
                            uid: String,
                            allowedHosts: Set<String> = YunleTodoClient.defaultAllowedMicrosoftAuthHosts) async throws -> URL {
    struct Body: Encodable {
      let includeCompleted: Bool?
      let autoSync: Bool
      let switchAccount: Bool
    }
    let url = Self.api.appending(path: "v1/integrations/microsoft-todo/connect")
    let payload = try JSONEncoder().encode(Body(
      includeCompleted: includeCompleted,
      autoSync: autoSync,
      switchAccount: switchAccount
    ))
    let response: YunleMicrosoftConnectResponse = try await request(
      url,
      token: access,
      method: "POST",
      data: payload,
      expectedSubject: uid
    )
    return try Self.validatedMicrosoftAuthorizeURL(response.authorizeUrl, allowedHosts: allowedHosts)
  }

  func syncMicrosoftTodo(includeCompleted: Bool? = nil,
                         access: String,
                         uid: String) async throws -> YunleMicrosoftSyncSummary {
    struct Body: Encodable {
      let includeCompleted: Bool?
    }
    let url = Self.api.appending(path: "v1/integrations/microsoft-todo/sync")
    let payload = try JSONEncoder().encode(Body(includeCompleted: includeCompleted))
    return try await request(
      url,
      token: access,
      method: "POST",
      data: payload,
      expectedSubject: uid,
      timeoutInterval: Self.microsoftSyncRequestTimeout,
      useTransport: microsoftSyncTransport
    )
  }

  func disconnectMicrosoftTodo(access: String, uid: String) async throws {
    let url = Self.api.appending(path: "v1/integrations/microsoft-todo")
    let _: YunleMicrosoftDisconnectResponse = try await request(
      url,
      token: access,
      method: "DELETE",
      expectedSubject: uid
    )
  }

  static func validatedAttachmentID(_ raw: String) throws -> String {
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard TodoCloudAttachment.isValidAttachmentID(clean) else {
      throw YunleTodoError(status: 400, code: "invalid_attachment_id")
    }
    return clean
  }

  private func request<T: Decodable>(_ url: URL, token: String, method: String? = nil, data: Data? = nil,
                                     expectedSubject: String? = nil,
                                     timeoutInterval: TimeInterval? = nil,
                                     useTransport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) async throws -> T {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    if let timeoutInterval {
      request.timeoutInterval = timeoutInterval
    }
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let method {
      request.httpMethod = method
    }
    if let data {
      if method == nil {
        request.httpMethod = "POST"
      }
      request.httpBody = data
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let activeTransport = useTransport ?? transport
    let (body, response): (Data, URLResponse)
    do {
      (body, response) = try await activeTransport(request)
    } catch let urlError as URLError {
      Self.logger.error("Transport URLError code=\(urlError.code.rawValue) on \(url.path, privacy: .public)")
      throw urlError
    }
    guard let status = (response as? HTTPURLResponse)?.statusCode else { throw YunleTodoError(status: 502, code: nil) }
    guard (200..<300).contains(status) else {
      let code = (try? JSONDecoder().decode(Failure.self, from: body))?.error
      let safeLogCode = code.flatMap { Self.knownLogErrorCodes.contains($0) ? $0 : "unrecognized" } ?? "none"
      Self.logger.error("HTTP \(status, privacy: .public) on \(url.path, privacy: .public) code=\(safeLogCode, privacy: .public)")
      throw YunleTodoError(status: status, code: code)
    }
    if let expectedSubject, (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Yunle-Todo-Subject") != expectedSubject {
      throw YunleTodoError(status: 403, code: "subject_mismatch")
    }
    return try JSONDecoder().decode(T.self, from: body)
  }
}

private final class TodoRedirectPolicy: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}
