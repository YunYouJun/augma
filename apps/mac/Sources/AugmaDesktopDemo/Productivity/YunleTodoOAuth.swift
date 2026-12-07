import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security
import Synchronization

private extension Data {
  var url64: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
  init?(url64: String) {
    guard url64.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
    let base = url64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    self.init(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
  }
}

// AuthenticationServices may deliver its reply on an XPC queue, even after start() failed.
final class TodoAuthCallback: Sendable {
  private let pending: Mutex<CheckedContinuation<URL, any Error>?>

  init(_ continuation: CheckedContinuation<URL, any Error>) {
    pending = Mutex(continuation)
  }

  func finish(_ url: URL?, _ error: (any Error)?) {
    let continuation = pending.withLock { value in
      let result = value
      value = nil
      return result
    }
    if let url { continuation?.resume(returning: url) }
    else { continuation?.resume(throwing: error ?? CancellationError()) }
  }
}

@MainActor
private final class TodoAuthWindow: NSObject, ASWebAuthenticationPresentationContextProviding {
  let anchor: NSWindow
  private var session: ASWebAuthenticationSession?
  init(anchor: NSWindow) { self.anchor = anchor }
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
  func open(_ url: URL) async throws -> URL {
    defer { session = nil }
    return try await withCheckedThrowingContinuation { continuation in
      let callback = TodoAuthCallback(continuation)
      let current = ASWebAuthenticationSession(url: url, callback: .customScheme("fun.yunle.augma.todo"),
                                               completionHandler: callback.finish)
      current.presentationContextProvider = self
      session = current
      if !current.start() { callback.finish(nil, YunleTodoError(status: 503, code: nil)) }
    }
  }
}

struct YunleUserProfile: Equatable, Sendable {
  let sub: String
  let displayName: String?
  let avatarURL: String?
  let hasProfileClaims: Bool
}

struct YunleTodoOAuth {
  #if AUGMA_TODO_DEVELOPMENT
  static let issuer = "https://auth.yunle.localhost:3460/api/auth"
  #else
  static let issuer = "https://auth.yunle.fun/api/auth"
  #endif
  static let clientID = "augma-todo-macos"
  static let callback = "fun.yunle.augma.todo:/oauth/callback"
  static let resource = "https://todo-api.yunle.fun"
  static let scopes = "openid profile offline_access todos:read todos:write"
  static var invalid: YunleTodoError { YunleTodoError(status: 401, code: nil) }
  let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  private func random() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw Self.invalid }
    return Data(bytes).url64
  }

  static func code(from url: URL, state: String) throws -> String {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.fragment == nil else { throw invalid }
    let items = parts.queryItems ?? []
    parts.queryItems = nil
    guard parts.string == callback, Set(items.map(\.name)).count == items.count,
          Set(items.map(\.name)).isSubset(of: ["code", "state", "iss"]),
          items.first(where: { $0.name == "iss" })?.value == issuer,
          items.first(where: { $0.name == "state" })?.value == state,
          let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { throw invalid }
    return code
  }

  static func authorizeURL(state: String, nonce: String, verifier: String, switchAccount: Bool = false) -> URL {
    var url = URLComponents(string: Self.issuer + "/oauth2/authorize")!
    let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).url64
    let params: [(String, String)] = [
      ("client_id", Self.clientID),
      ("redirect_uri", Self.callback),
      ("response_type", "code"),
      ("code_challenge_method", "S256"),
      ("code_challenge", challenge),
      ("state", state),
      ("nonce", nonce),
      ("scope", Self.scopes),
      ("resource", Self.resource),
      ("prompt", switchAccount ? "login consent select_account" : "consent"),
    ]
    url.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
    return url.url!
  }

  @MainActor
  func login(switchAccount: Bool = false) async throws -> YunleAccount {
    guard let anchor = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
      throw YunleTodoError(status: 503, code: nil)
    }
    let verifier = try random(), state = try random(), nonce = try random()
    let authorizeURL = Self.authorizeURL(state: state, nonce: nonce, verifier: verifier, switchAccount: switchAccount)
    let returned = try await TodoAuthWindow(anchor: anchor).open(authorizeURL)
    let code = try Self.code(from: returned, state: state)
    return try await exchange(code: code, verifier: verifier, nonce: nonce)
  }

  func exchange(code: String, verifier: String, nonce: String) async throws -> YunleAccount {
    try await token(["grant_type": "authorization_code", "code_verifier": verifier, "redirect_uri": Self.callback, "code": code], nonce: nonce)
  }

  func refresh(_ current: YunleAccount) async throws -> YunleAccount {
    guard current.matchesIssuer else { throw Self.invalid }
    var next = try await token(["grant_type": "refresh_token", "refresh_token": current.refresh], nonce: nil)
    guard next.uid == current.uid else { throw Self.invalid }
    next.displayName = current.displayName
    next.avatarURL = current.avatarURL
    next.profileUpdatedAt = current.profileUpdatedAt
    return next
  }

  func fetchUserInfo(accessToken: String, expectedSubject: String) async throws -> YunleUserProfile {
    var request = URLRequest(url: URL(string: Self.issuer + "/oauth2/userinfo")!, cachePolicy: .reloadIgnoringLocalCacheData)
    request.timeoutInterval = 10
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await transport(request)
    guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Self.invalid }
    guard (200..<300).contains(http.statusCode) else { throw YunleTodoError(status: http.statusCode, code: nil) }
    guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let sub = (dict["sub"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !sub.isEmpty, sub == expectedSubject else {
      throw Self.invalid
    }
    let hasProfileClaims = dict["name"] != nil
      || dict["nickname"] != nil
      || dict["preferred_username"] != nil
      || dict["picture"] != nil
    let displayName = [dict["name"], dict["nickname"], dict["preferred_username"]]
      .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first(where: { !$0.isEmpty })
    let avatarURL = Self.sanitizeAvatarURL(dict["picture"] as? String)
    return YunleUserProfile(sub: sub, displayName: displayName, avatarURL: avatarURL, hasProfileClaims: hasProfileClaims)
  }

  static func sanitizeAvatarURL(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty,
          trimmed.count <= 512,
          let components = URLComponents(string: trimmed),
          components.user == nil,
          components.password == nil,
          let scheme = components.scheme?.lowercased(),
          let host = components.host?.lowercased(),
          !host.isEmpty else {
      return nil
    }
    if scheme == "https" {
      return components.url?.absoluteString
    }
    if scheme == "http",
       let issuerHost = URL(string: Self.issuer)?.host?.lowercased(),
       isLoopbackHost(issuerHost),
       isLoopbackHost(host) {
      return components.url?.absoluteString
    }
    return nil
  }

  private static func isLoopbackHost(_ host: String) -> Bool {
    host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
  }

  private func request<T: Decodable>(_ url: String, body: [String: String]? = nil) async throws -> T {
    var request = URLRequest(url: URL(string: Self.issuer + url)!, cachePolicy: .reloadIgnoringLocalCacheData)
    if let body {
      var form = URLComponents()
      form.queryItems = body.map { URLQueryItem(name: $0.key, value: $0.value) }
      request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
      request.httpMethod = "POST"
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await transport(request)
    guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Self.invalid }
    guard (200..<300).contains(http.statusCode) else { throw YunleTodoError(status: http.statusCode, code: nil) }
    return try JSONDecoder().decode(T.self, from: data)
  }

  private struct Reply: Decodable { let access_token, refresh_token, token_type: String; let id_token: String?; let expires_in: Int }
  private struct Keys: Decodable { let keys: [Key] }
  private struct Key: Decodable { let kid, kty: String; let x, crv, alg: String? }
  private func token(_ fields: [String: String], nonce: String?) async throws -> YunleAccount {
    var params = fields
    params["client_id"] = Self.clientID
    params["resource"] = Self.resource
    let reply: Reply = try await request("/oauth2/token", body: params)
    guard reply.token_type.lowercased() == "bearer", !reply.refresh_token.isEmpty, reply.expires_in > 0 else { throw Self.invalid }
    let keys: Keys = try await request("/jwks")
    let access = try verified(reply.access_token, keys.keys, type: "at+jwt")
    let audiences = access["aud"] as? [String] ?? [access["aud"] as? String ?? ""]
    let scopes = Set((access["scope"] as? String ?? "").split(separator: " ").map(String.init))
    guard scopes.isSuperset(of: ["todos:read", "todos:write"]), audiences.contains(Self.resource),
          Set(audiences).isSubset(of: [Self.resource, Self.issuer + "/oauth2/userinfo"]), access["azp"] as? String == Self.clientID, access["client_id"] as? String == Self.clientID,
          let sub = access["sub"] as? String, !sub.isEmpty else { throw Self.invalid }
    if let nonce {
      guard let token = reply.id_token else { throw Self.invalid }
      let id = try verified(token, keys.keys, type: "JWT")
      let audience = id["aud"] as? [String] ?? [id["aud"] as? String ?? ""]
      guard audience == [Self.clientID], id["nonce"] as? String == nonce, id["sub"] as? String == sub,
            id["at_hash"] as? String == Data(SHA512.hash(data: Data(reply.access_token.utf8)).prefix(32)).url64 else { throw Self.invalid }
    }
    return YunleAccount(uid: sub, label: sub, access: reply.access_token, refresh: reply.refresh_token,
                        expires: Date(timeIntervalSinceNow: Double(reply.expires_in)), issuer: Self.issuer, clientID: Self.clientID)
  }

  private func verified(_ token: String, _ keys: [Key], type: String) throws -> [String: Any] {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3, let h = Data(url64: parts[0]), let p = Data(url64: parts[1]), let sig = Data(url64: parts[2]),
          let header = try JSONSerialization.jsonObject(with: h) as? [String: Any], header["alg"] as? String == "EdDSA",
          header["crit"] == nil, let kid = header["kid"] as? String,
          (header["typ"] as? String == type || (type == "JWT" && header["typ"] == nil)),
          let key = keys.first(where: { $0.kid == kid && $0.kty == "OKP" && $0.crv == "Ed25519" && ($0.alg == nil || $0.alg == "EdDSA") }),
          let x = key.x.flatMap(Data.init(url64:)),
          try Curve25519.Signing.PublicKey(rawRepresentation: x).isValidSignature(sig, for: Data((parts[0] + "." + parts[1]).utf8)),
          let claims = try JSONSerialization.jsonObject(with: p) as? [String: Any], claims["iss"] as? String == Self.issuer,
          let exp = claims["exp"] as? Double, let iat = claims["iat"] as? Double,
          exp > Date.now.timeIntervalSince1970, iat <= Date.now.timeIntervalSince1970 + 30,
          (claims["nbf"] as? Double ?? 0) <= Date.now.timeIntervalSince1970 + 30 else { throw Self.invalid }
    return claims
  }
}
