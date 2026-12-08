import AppKit
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import AugmaDesktopDemo

private actor TestIssuer {
  private let key = Curve25519.Signing.PrivateKey()
  private(set) var exchanges = 0
  private(set) var userInfoRequests = 0
  var idSubject = "Old-UID.A"
  var userInfoStatus = 200
  var userInfoPayload: [String: Any] = [
    "sub": "Old-UID.A",
    "name": "云小乐",
    "nickname": "XiaoLe",
    "preferred_username": "xiaole",
    "picture": "https://cdn.yunle.fun/avatar.png",
  ]

  func changeIDSubject(_ subject: String) { idSubject = subject }
  func setUserInfo(status: Int = 200, payload: [String: Any]) {
    userInfoStatus = status
    userInfoPayload = payload
  }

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
    var status = 200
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
    case "/api/auth/oauth2/userinfo":
      userInfoRequests += 1
      status = userInfoStatus
      json = status == 200 ? userInfoPayload : ["error": "insufficient_scope"]
    case "/v1/todos/sync":
      headers["Yunle-Todo-Subject"] = "Old-UID.A"
      json = ["cursor": "0", "hasMore": false, "records": []]
    default: throw URLError(.unsupportedURL)
    }
    return try (JSONSerialization.data(withJSONObject: json), XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)))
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

  func testAuthorizeURLRequestsProfileScopeAndDistinguishesSwitchAccountPrompt() throws {
    let defaultURL = YunleTodoOAuth.authorizeURL(state: "s", nonce: "n", verifier: "v", switchAccount: false)
    let defaultItems = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: defaultURL, resolvingAgainstBaseURL: false)?.queryItems)
      .compactMap { item in item.value.map { (item.name, $0) } })
    XCTAssertTrue((defaultItems["scope"] ?? "").split(separator: " ").contains("profile"))
    XCTAssertEqual(defaultItems["prompt"], "consent")

    let switchURL = YunleTodoOAuth.authorizeURL(state: "s", nonce: "n", verifier: "v", switchAccount: true)
    let switchItems = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: switchURL, resolvingAgainstBaseURL: false)?.queryItems)
      .compactMap { item in item.value.map { (item.name, $0) } })
    XCTAssertEqual(switchItems["prompt"], "login consent select_account")
  }

  func testSanitizeAvatarURLFiltersUnsafeAndOversizedURLs() {
    XCTAssertEqual(YunleTodoOAuth.sanitizeAvatarURL("https://cdn.yunle.fun/avatar.png"), "https://cdn.yunle.fun/avatar.png")
    XCTAssertEqual(YunleTodoOAuth.sanitizeAvatarURL("  https://cdn.yunle.fun/a.jpg  "), "https://cdn.yunle.fun/a.jpg")
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL("http://cdn.yunle.fun/avatar.png"))
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL("javascript:alert(1)"))
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL("data:image/png;base64,AAA"))
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL("https://user:pass@cdn.yunle.fun/a.png"))
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL(nil))
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL("   "))
    let oversized = "https://cdn.yunle.fun/" + String(repeating: "a", count: 500)
    XCTAssertNil(YunleTodoOAuth.sanitizeAvatarURL(oversized))
  }

  func testFetchUserInfoExtractsDisplayNamePrioritySanitizesAvatarAndRejectsSubjectMismatch() async throws {
    let issuer = TestIssuer()
    let oauth = YunleTodoOAuth { try await issuer.send($0) }

    let full = try await oauth.fetchUserInfo(accessToken: "token", expectedSubject: "Old-UID.A")
    XCTAssertEqual(full.displayName, "云小乐")
    XCTAssertEqual(full.avatarURL, "https://cdn.yunle.fun/avatar.png")
    XCTAssertTrue(full.hasProfileClaims)

    await issuer.setUserInfo(payload: [
      "sub": "Old-UID.A",
      "name": "   ",
      "nickname": "小乐昵称",
      "preferred_username": "xiaole",
      "picture": "javascript:alert(1)",
    ])
    let fallback = try await oauth.fetchUserInfo(accessToken: "token", expectedSubject: "Old-UID.A")
    XCTAssertEqual(fallback.displayName, "小乐昵称")
    XCTAssertNil(fallback.avatarURL)
    XCTAssertTrue(fallback.hasProfileClaims)

    await issuer.setUserInfo(payload: [
      "sub": "Old-UID.A",
      "preferred_username": "xiaole",
    ])
    let usernameOnly = try await oauth.fetchUserInfo(accessToken: "token", expectedSubject: "Old-UID.A")
    XCTAssertEqual(usernameOnly.displayName, "xiaole")

    do {
      _ = try await oauth.fetchUserInfo(accessToken: "token", expectedSubject: "Old-UID.B")
      XCTFail("Accepted userinfo for mismatched subject")
    } catch let error as YunleTodoError {
      XCTAssertEqual(error.status, 401)
    }
  }

  func testRefreshPreservesCachedProfileAcrossTokenRotation() async throws {
    let issuer = TestIssuer()
    let oauth = YunleTodoOAuth { try await issuer.send($0) }
    let cachedDate = Date(timeIntervalSince1970: 1_700_000_000)
    let account = YunleAccount(
      uid: "Old-UID.A",
      label: "Old-UID.A",
      access: "expired-access",
      refresh: "initial-refresh",
      expires: .now.addingTimeInterval(-60),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID,
      displayName: "云小乐",
      avatarURL: "https://cdn.yunle.fun/avatar.png",
      profileUpdatedAt: cachedDate
    )
    let refreshed = try await oauth.refresh(account)
    XCTAssertEqual(refreshed.refresh, "rotated")
    XCTAssertEqual(refreshed.displayName, "云小乐")
    XCTAssertEqual(refreshed.avatarURL, "https://cdn.yunle.fun/avatar.png")
    XCTAssertEqual(refreshed.profileUpdatedAt, cachedDate)
  }

  @MainActor
  func testStoreRefreshProfileCachesWithinTTLAndHandlesLegacySessionsGracefully() async throws {
    let suite = "todo.profile.tests." + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

    let issuer = TestIssuer()
    let account = YunleAccount(
      uid: "Old-UID.A",
      label: "Old-UID.A",
      access: "valid-access",
      refresh: "initial-refresh",
      expires: .now.addingTimeInterval(900),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let vault = MemoryYunleAccount(account)
    let client = YunleTodoClient { try await issuer.send($0) }
    let store = YunleTodoStore(defaults: prefs, vault: vault, client: client, pendingDirectory: dir)
    store.restore()

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    await store.refreshProfileIfNeeded(now: t0)
    XCTAssertEqual(store.accountLabel, "云小乐")
    XCTAssertEqual(store.accountAvatarURL?.absoluteString, "https://cdn.yunle.fun/avatar.png")
    XCTAssertEqual(vault.value?.displayName, "云小乐")
    var requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 1)

    // Within 15-minute TTL, skips network.
    await store.refreshProfileIfNeeded(now: t0.addingTimeInterval(60))
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 1)

    // Past 15-minute TTL, fetches updated profile.
    await issuer.setUserInfo(payload: ["sub": "Old-UID.A", "name": "云大乐", "picture": "https://cdn.yunle.fun/new.png"])
    await store.refreshProfileIfNeeded(now: t0.addingTimeInterval(16 * 60))
    XCTAssertEqual(store.accountLabel, "云大乐")
    XCTAssertEqual(store.accountAvatarURL?.absoluteString, "https://cdn.yunle.fun/new.png")
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 2)

    // Legacy 200 without profile claims keeps existing display/fallback and throttles within TTL.
    let legacyVault = MemoryYunleAccount(account)
    let legacyStore = YunleTodoStore(defaults: prefs, vault: legacyVault, client: client, pendingDirectory: dir)
    legacyStore.restore()
    await issuer.setUserInfo(status: 200, payload: ["sub": "Old-UID.A"])
    await legacyStore.refreshProfileIfNeeded(now: t0)
    XCTAssertEqual(legacyStore.accountLabel, "Old-UID.A")
    XCTAssertNil(legacyStore.accountAvatarURL)
    XCTAssertNil(legacyStore.error)
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 3)

    await legacyStore.refreshProfileIfNeeded(now: t0.addingTimeInterval(60))
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 3)

    // Legacy 403 insufficient_scope fails silently and throttles within TTL.
    let scopeErrorVault = MemoryYunleAccount(account)
    let scopeErrorStore = YunleTodoStore(defaults: prefs, vault: scopeErrorVault, client: client, pendingDirectory: dir)
    scopeErrorStore.restore()
    await issuer.setUserInfo(status: 403, payload: [:])
    await scopeErrorStore.refreshProfileIfNeeded(now: t0)
    XCTAssertEqual(scopeErrorStore.accountLabel, "Old-UID.A")
    XCTAssertNil(scopeErrorStore.accountAvatarURL)
    XCTAssertNil(scopeErrorStore.error)
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 4)

    await scopeErrorStore.refreshProfileIfNeeded(now: t0.addingTimeInterval(60))
    requestCount = await issuer.userInfoRequests
    XCTAssertEqual(requestCount, 4)
  }

  func testLegacyYunleAccountJSONDecodesWithNilProfileFields() throws {
    let account = YunleAccount(
      uid: "UID-1",
      label: "UID-1",
      access: "access",
      refresh: "refresh",
      expires: Date(timeIntervalSince1970: 1_700_000_000),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let raw = try JSONEncoder().encode(account)
    let decoded = try JSONDecoder().decode(YunleAccount.self, from: raw)
    XCTAssertNil(decoded.displayName)
    XCTAssertNil(decoded.avatarURL)
    XCTAssertNil(decoded.profileUpdatedAt)
    XCTAssertEqual(decoded.effectiveLabel, "UID-1")
  }

  @MainActor
  func testCircularAvatarRendererResizesNonSquareImageAndAppliesCircularMask() throws {
    let source = Self.makeTestLandscapeImage(width: 600, height: 400)
    let rendered = try XCTUnwrap(
      TodoAvatarImageRenderer.renderCircularAvatar(from: source, pointSize: 16, scale: 2)
    )

    XCTAssertEqual(rendered.size, NSSize(width: 16, height: 16))
    XCTAssertFalse(rendered.isTemplate)

    let rep = try XCTUnwrap(rendered.representations.first as? NSBitmapImageRep)
    XCTAssertEqual(rep.pixelsWide, 32)
    XCTAssertEqual(rep.pixelsHigh, 32)
    XCTAssertEqual(rep.size, NSSize(width: 16, height: 16))

    let corner = try XCTUnwrap(rep.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(corner.alphaComponent, 0, accuracy: 0.01)

    let center = try XCTUnwrap(rep.colorAt(x: 16, y: 16)?.usingColorSpace(.deviceRGB))
    XCTAssertGreaterThan(center.alphaComponent, 0.99)
    XCTAssertGreaterThan(center.greenComponent, 0.9)
    XCTAssertLessThan(center.redComponent, 0.1)
    XCTAssertLessThan(center.blueComponent, 0.1)
  }

  @MainActor
  func testAvatarCacheLoadsOnceDeduplicatesAndIgnoresInvalidImageData() async throws {
    let pngData = try Self.makeTestLandscapePNGData(width: 600, height: 400)
    let avatarURL = try XCTUnwrap(URL(string: "https://cdn.yunle.fun/wide-avatar.png"))
    let badURL = try XCTUnwrap(URL(string: "https://cdn.yunle.fun/bad-avatar.png"))

    actor Counter {
      var counts: [URL: Int] = [:]
      func record(_ url: URL) -> Int {
        let next = (counts[url] ?? 0) + 1
        counts[url] = next
        return next
      }
      func count(for url: URL) -> Int { counts[url] ?? 0 }
    }
    let counter = Counter()

    let cache = TodoAccountAvatarCache(
      dataLoader: { url in
        _ = await counter.record(url)
        if url == avatarURL { return pngData }
        return Data("not-an-image".utf8)
      },
      backingScaleProvider: { 2 }
    )

    await cache.loadIfNeeded(url: avatarURL, size: 16)
    let cached = try XCTUnwrap(cache.image(for: avatarURL, size: 16))
    XCTAssertEqual(cached.size, NSSize(width: 16, height: 16))
    let firstCount = await counter.count(for: avatarURL)
    XCTAssertEqual(firstCount, 1)

    await cache.loadIfNeeded(url: avatarURL, size: 16)
    let secondCount = await counter.count(for: avatarURL)
    XCTAssertEqual(secondCount, 1)

    await cache.loadIfNeeded(url: badURL, size: 16)
    XCTAssertNil(cache.image(for: badURL, size: 16))
  }

  @MainActor
  func testMenuLabelWithRenderedCircularAvatarKeepsCompactControlSize() throws {
    let source = Self.makeTestLandscapeImage(width: 600, height: 400)
    let renderedAvatar = try XCTUnwrap(
      TodoAvatarImageRenderer.renderCircularAvatar(from: source, pointSize: 16, scale: 2)
    )

    let menu = Menu {
      Button("Item") {}
    } label: {
      Label {
        Text("云游君")
      } icon: {
        Image(nsImage: renderedAvatar)
          .renderingMode(.original)
      }
    }

    let hostingView = NSHostingView(rootView: menu)
    hostingView.layoutSubtreeIfNeeded()
    let fittingSize = hostingView.fittingSize
    XCTAssertLessThan(fittingSize.width, 200)
    XCTAssertLessThan(fittingSize.height, 40)
  }

  private static func makeTestLandscapeImage(width: Int, height: Int) -> NSImage {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }

    NSColor(calibratedRed: 0, green: 1, blue: 0, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()

    NSColor(calibratedRed: 1, green: 0, blue: 0, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: width / 6, height: height).fill()

    NSColor(calibratedRed: 0, green: 0, blue: 1, alpha: 1).setFill()
    NSRect(x: width - width / 6, y: 0, width: width / 6, height: height).fill()

    let image = NSImage(size: NSSize(width: width, height: height))
    image.addRepresentation(rep)
    return image
  }

  private static func makeTestLandscapePNGData(width: Int, height: Int) throws -> Data {
    let image = makeTestLandscapeImage(width: width, height: height)
    let rep = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
    return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
  }
}
