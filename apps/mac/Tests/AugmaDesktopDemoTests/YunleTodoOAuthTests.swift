import CryptoKit
import Foundation
import XCTest
@testable import AugmaDesktopDemo

private actor TestIssuer {
  private let key = Curve25519.Signing.PrivateKey()
  private(set) var exchanges = 0
  var idSubject = "Old-UID.A"

  func changeIDSubject(_ subject: String) { idSubject = subject }

  private func encode(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  private func jwt(_ claims: [String: Any], type: String) throws -> String {
    let header = ["kid": "test", "alg": "EdDSA", "typ": type]
    let now = Int(Date().timeIntervalSince1970)
    let common: [String: Any] = ["iss": YunleTodoOAuth.issuer, "iat": now, "exp": now + 300]
    let bytes = try JSONSerialization.data(withJSONObject: common.merging(claims) { _, rhs in rhs })
    let input = try encode(JSONSerialization.data(withJSONObject: header)) + "." + encode(bytes)
    return try input + "." + encode(key.signature(for: Data(input.utf8)))
  }

  func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    var headers: [String: String] = [:]
    let json: [String: Any]
    switch url.path {
    case "/api/auth/oauth2/token":
      exchanges += 1
      try await Task.sleep(for: .milliseconds(40))
      let access = try jwt(["sub": "Old-UID.A", "aud": YunleTodoOAuth.resource, "azp": YunleTodoOAuth.clientID,
                            "client_id": YunleTodoOAuth.clientID, "scope": "todos:read todos:write"], type: "at+jwt")
      let hash = encode(Data(SHA512.hash(data: Data(access.utf8)).prefix(32)))
      let id = try jwt(["sub": idSubject, "aud": YunleTodoOAuth.clientID, "nonce": "nonce", "at_hash": hash], type: "JWT")
      json = ["access_token": access, "refresh_token": "rotated", "id_token": id, "token_type": "Bearer", "expires_in": 300]
    case "/api/auth/jwks":
      json = ["keys": [["kid": "test", "kty": "OKP", "crv": "Ed25519", "alg": "EdDSA", "x": encode(key.publicKey.rawRepresentation)]]]
    case "/v1/todos/sync":
      headers["Yunle-Todo-Subject"] = "Old-UID.A"
      json = ["cursor": "0", "hasMore": false, "records": []]
    default: throw URLError(.unsupportedURL)
    }
    return try (JSONSerialization.data(withJSONObject: json), XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)))
  }
}

final class YunleTodoOAuthTests: XCTestCase {
  @MainActor func testBrowserCallbackOnBackgroundQueueResumesOnce() async throws {
    let expected = try XCTUnwrap(URL(string: YunleTodoOAuth.callback))
    let received = try await withCheckedThrowingContinuation { continuation in
      let callback = TodoAuthCallback(continuation)
      DispatchQueue.global().async {
        callback.finish(expected, nil)
        callback.finish(nil, CancellationError())
      }
    }
    XCTAssertEqual(received, expected)
  }

  func testOnlyExactCallbackWithMatchingStateAndIssuerIsAccepted() throws {
    let callback = YunleTodoOAuth.callback
    let query = "?iss=\(YunleTodoOAuth.issuer)&state=s&code=c"
    XCTAssertEqual(try YunleTodoOAuth.code(from: XCTUnwrap(URL(string: callback + query)), state: "s"), "c")
    for url in [callback + query + "&code=other", callback + query + "#token", callback + query + "&access_token=x",
                callback + query.replacingOccurrences(of: "state=s", with: "state=other"), callback + "/other" + query,
                callback + query.replacingOccurrences(of: "auth.yunle.fun", with: "unrelated.test")] {
      XCTAssertThrowsError(try YunleTodoOAuth.code(from: XCTUnwrap(URL(string: url)), state: "s"))
    }
  }

  func testSignedIdentityAccessTokenAndResourceSubjectMustAgree() async throws {
    let issuer = TestIssuer()
    let oauth = YunleTodoOAuth { try await issuer.send($0) }
    let account = try await oauth.exchange(code: "code", verifier: "pkce", nonce: "nonce")
    XCTAssertEqual(account.uid, "Old-UID.A")
    XCTAssertTrue(account.matchesIssuer)
    await issuer.changeIDSubject("Old-UID.B")
    do {
      _ = try await oauth.exchange(code: "code", verifier: "pkce", nonce: "nonce")
      XCTFail("Accepted credentials for two different accounts")
    } catch let error as YunleTodoError { XCTAssertEqual(error.status, 401) }
    let client = YunleTodoClient { try await issuer.send($0) }
    do {
      _ = try await client.page("0", access: account.access, uid: "Old-UID.B")
      XCTFail("Accepted another account's sync page")
    } catch let error as YunleTodoError { XCTAssertEqual(error.code, "subject_mismatch") }
  }

  @MainActor func testConcurrentAndLate401RotateOnceAndV1SyncResumesAfterRestart() async throws {
    let issuer = TestIssuer()
    let suite = "todo.pilot.tests." + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
    let account = YunleAccount(uid: "Old-UID.A", label: "A", access: "expired-access", refresh: "initial-refresh",
                               expires: .now.addingTimeInterval(900), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID)
    let vault = MemoryYunleAccount(account)
    let client = YunleTodoClient { try await issuer.send($0) }
    func restoreStore() -> YunleTodoStore {
      let store = YunleTodoStore(defaults: prefs, vault: vault, client: client, pendingDirectory: dir)
      store.restore()
      return store
    }
    let store = restoreStore()
    let calls = [0, 5, 150].map { delay in
      Task { @MainActor in
        try await store.authorized { account in
          if account.access == "expired-access" {
            try await Task.sleep(for: .milliseconds(delay))
            throw YunleTodoError(status: 401, code: nil)
          }
          return account.access
        }
      }
    }
    for call in calls { let token = try await call.value; XCTAssertEqual(token, vault.value?.access) }
    let count = await issuer.exchanges
    XCTAssertEqual(count, 1)
    XCTAssertEqual(vault.value?.refresh, "rotated")
    let restarted = restoreStore()
    XCTAssertEqual(restarted.currentAccountUID, account.uid)
    let synced = await restarted.sync()
    XCTAssertTrue(synced)
    let afterRestart = await issuer.exchanges
    XCTAssertEqual(afterRestart, 1)
  }
}
