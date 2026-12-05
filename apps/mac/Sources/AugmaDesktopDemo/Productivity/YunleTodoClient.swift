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
  var matchesIssuer: Bool { issuer == YunleTodoOAuth.issuer && clientID == YunleTodoOAuth.clientID }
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
    case (409, _): String(appLocalized: "待办已在其他设备更新。已刷新数据，请核对后重试。")
    case (429, _): String(appLocalized: "操作过于频繁，请稍后重试。")
    case (400, _), (413, _): String(appLocalized: "请求内容无效或过长。")
    default: String(appLocalized: "暂时无法连接云乐坊待办，请稍后重试。")
    }
  }
}

struct YunleTodoClient: Sendable {
  private static let logger = Logger(subsystem: "cn.yunyoujun.augma.desktop-demo", category: "YunleTodoClient")
  private struct Failure: Decodable { let error: String? }
  #if AUGMA_TODO_DEVELOPMENT
  static let api = URL(string: "https://todo-api.yunle.localhost:3461")!
  #else
  static let api = URL(string: "https://todo-api.yunle.fun")!
  #endif
  static let web = URL(string: "https://todo.yunle.fun")!
  var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(transport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) {
    if let transport { self.transport = transport }
    else {
      let config = URLSessionConfiguration.ephemeral
      config.httpShouldSetCookies = false
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = 20
      config.timeoutIntervalForResource = 30
      let session = URLSession(configuration: config, delegate: TodoRedirectPolicy(), delegateQueue: nil)
      self.transport = { try await session.data(for: $0) }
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
                                              data: JSONEncoder().encode(mutation))
      return response.record
    } catch let error as YunleTodoError {
      let keys = mutation.value?.keys.sorted().joined(separator: ",") ?? "nil"
      Self.logger.error("Mutation failed status=\(error.status) kind=\(mutation.kind.rawValue, privacy: .public) version=\(mutation.version) keys=[\(keys, privacy: .public)]")
      throw error
    }
  }

  private func request<T: Decodable>(_ url: URL, token: String, data: Data? = nil,
                                     expectedSubject: String? = nil) async throws -> T {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let data {
      request.httpMethod = "POST"
      request.httpBody = data
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (body, response) = try await transport(request)
    guard let status = (response as? HTTPURLResponse)?.statusCode else { throw YunleTodoError(status: 502, code: nil) }
    guard (200..<300).contains(status) else {
      let code = (try? JSONDecoder().decode(Failure.self, from: body))?.error
      let snippet = String(decoding: body.prefix(256), as: UTF8.self)
      Self.logger.error("HTTP \(status, privacy: .public) on \(url.path, privacy: .public): \(snippet, privacy: .public)")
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
