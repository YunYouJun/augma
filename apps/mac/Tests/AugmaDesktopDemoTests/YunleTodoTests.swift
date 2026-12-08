import AppKit
import CryptoKit
import SwiftUI
import Synchronization
import UniformTypeIdentifiers
import UserNotifications
import XCTest
@testable import AugmaDesktopDemo

private final class StubObjectURLProtocol: URLProtocol {
  enum ResponseMode: Sendable {
    case reply(HTTPURLResponse, Data)
    case redirect(HTTPURLResponse, URL)
    case openStreamWaitingCancel(HTTPURLResponse, Data)
  }

  private struct ProtocolBox: @unchecked Sendable {
    let proto: StubObjectURLProtocol
  }

  static let handler = Mutex<(@Sendable (URLRequest) throws -> ResponseMode)?>(nil)
  static let stoppedPaths = Mutex<Set<String>>([])
  static let stopPathWaiters = Mutex<[String: [(id: UUID, cont: CheckedContinuation<Bool, Never>)]]>([:])
  private let isStopped = Mutex(false)

  static func resetStopTracking() {
    stoppedPaths.withLock { $0.removeAll() }
    let remaining = stopPathWaiters.withLock { map -> [CheckedContinuation<Bool, Never>] in
      let all = map.values.flatMap { $0.map(\.cont) }
      map.removeAll()
      return all
    }
    for cont in remaining {
      cont.resume(returning: false)
    }
  }

  static func waitForStopLoading(path: String, timeoutSeconds: Double = 1.0) async -> Bool {
    if stoppedPaths.withLock({ $0.contains(path) }) {
      return true
    }
    let waiterID = UUID()
    return await withCheckedContinuation { cont in
      let immediate = stopPathWaiters.withLock { map -> Bool in
        if stoppedPaths.withLock({ $0.contains(path) }) {
          return true
        }
        map[path, default: []].append((id: waiterID, cont: cont))
        return false
      }
      if immediate {
        cont.resume(returning: true)
        return
      }
      Task.detached {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        let timedOut = stopPathWaiters.withLock { map -> CheckedContinuation<Bool, Never>? in
          guard var entries = map[path],
                let index = entries.firstIndex(where: { $0.id == waiterID }) else {
            return nil
          }
          let entry = entries.remove(at: index)
          if entries.isEmpty {
            map.removeValue(forKey: path)
          } else {
            map[path] = entries
          }
          return entry.cont
        }
        timedOut?.resume(returning: false)
      }
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let responder = Self.handler.withLock({ $0 }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    do {
      switch try responder(request) {
      case .reply(let response, let data):
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
          let chunkSize = 64 * 1024
          var offset = 0
          while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
            offset = end
          }
        }
        client?.urlProtocolDidFinishLoading(self)
      case .redirect(let response, let targetURL):
        var redirected = URLRequest(url: targetURL)
        redirected.httpMethod = request.httpMethod
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        let box = ProtocolBox(proto: self)
        Task.detached {
          try? await Task.sleep(for: .milliseconds(25))
          guard !box.proto.isStopped.withLock({ $0 }) else { return }
          box.proto.client?.urlProtocol(box.proto, didReceive: response, cacheStoragePolicy: .notAllowed)
          box.proto.client?.urlProtocolDidFinishLoading(box.proto)
        }
      case .openStreamWaitingCancel(let response, let chunk):
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliver initial bytes without finishing so URLSession.bytes(for:) yields immediately
        // while the open stream still requires explicit task cancellation.
        client?.urlProtocol(self, didLoad: chunk)
      }
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {
    isStopped.withLock { $0 = true }
    let path = request.url?.path ?? ""
    Self.stoppedPaths.withLock { _ = $0.insert(path) }
    let waiters = Self.stopPathWaiters.withLock { $0.removeValue(forKey: path) ?? [] }
    for entry in waiters {
      entry.cont.resume(returning: true)
    }
  }
}

private actor TodoTransport {
  var requests: [URLRequest] = []
  var responses: [(Int, String)?] = []
  var responder: (@Sendable (URLRequest) -> (Int, String)?)?
  func send(_ request: URLRequest) throws -> (Data, URLResponse) {
    requests.append(request)
    let reply: (Int, String)?
    if !responses.isEmpty {
      reply = responses.removeFirst()
    } else {
      reply = responder?(request)
    }
    guard let (status, json) = reply else {
      throw URLError(.networkConnectionLost)
    }
    let uid = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer test-access-", with: "") ?? ""
    return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": uid])!)
  }
  func add(_ response: (Int, String)?) { responses.append(response) }
  func setResponder(_ handler: (@Sendable (URLRequest) -> (Int, String)?)?) { responder = handler }
}

final class YunleTodoTests: XCTestCase {
  private let first = "0c7a36c9-5acf-448d-bb1b-b21a0d104ea8"
  private let second = "0c7a36c9-5acf-448d-bb1b-b21a0d104ea9"

  @MainActor
  func testSyncPaginatesAndAppliesTombstones() async throws {
    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"3","hasMore":true,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"first","extra":{"future":[null,42]}}},
      {"id":"\(second)","kind":"task","version":1,"deletedAt":null,"value":{"title":"second"}}]}
    """))
    await transport.add((200, """
    {"cursor":"8","hasMore":false,"records":[
      {"id":"\(second)","kind":"task","version":2,"deletedAt":"2026-11-30","value":null}]}
    """))
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    await store.sync()
    XCTAssertEqual(store.tasks.map(\.title), ["first"])
    XCTAssertEqual(store.tasks.first?.value?["extra"]?.fields?["future"], .array([.null, .number(42)]))
    XCTAssertTrue(store.hasSynced)
    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap { $0.url?.query }, ["cursor=0&limit=100", "cursor=3&limit=100"])
    for request in requests {
      XCTAssertEqual(request.url?.host, "todo-api.yunle.fun")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-access-user-a")
      XCTAssertNil(request.value(forHTTPHeaderField: "X-API-Key"))
    }
  }

  @MainActor
  func testPendingEditSurvivesRestartAndRemainsBoundToAccount() async throws {
    let transport = TodoTransport()
    await transport.add(nil)
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":2,"deletedAt":null,
    "value":{"title":"updated","status":"notStarted","checklistItems":[{"id":"item","isChecked":true}]}}}
    """))
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer {
      try? FileManager.default.removeItem(at: directory)
      defaults.removePersistentDomain(forName: suite)
    }
    let client = YunleTodoClient { try await transport.send($0) }
    let firstAccount = MemoryYunleAccount(account("user-a"))
    let store = YunleTodoStore(defaults: defaults, vault: firstAccount, client: client, pendingDirectory: directory)
    store.restore()
    let record = YunleTodoRecord(id: UUID(uuidString: first)!, kind: .task, version: 1, value: ["title": .string("old")], deletedAt: nil)
    let edited = await store.update(record, value: [
      "title": .string("updated"), "status": .string("notStarted"),
      "checklistItems": .array([.object(["id": .string("item"), "isChecked": .bool(true)])]),
    ])
    XCTAssertFalse(edited)
    XCTAssertTrue(store.canRetry)
    let secondAccount = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-b")),
                                       client: client, pendingDirectory: directory)
    secondAccount.restore()
    XCTAssertFalse(secondAccount.canRetry)
    XCTAssertThrowsError(try secondAccount.prepare(store.deliveryTarget()))
    await secondAccount.retry()

    let relaunched = YunleTodoStore(defaults: defaults, vault: firstAccount, client: client, pendingDirectory: directory)
    relaunched.restore()
    XCTAssertTrue(relaunched.canRetry)
    await relaunched.retry()
    XCTAssertFalse(relaunched.canRetry)
    XCTAssertEqual(relaunched.tasks.first?.version, 2)
    let requests = await transport.requests
    let attempts = try requests.map { try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap($0.httpBody)) }
    XCTAssertEqual(attempts.count, 2)
    XCTAssertEqual(attempts.first, attempts.last)
  }

  func testAttachmentMatchesImporterIDAndVerifiesBytes() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("""
    {"format":"yunlefun/microsoft-todo-backup","version":1,"lists":[{"id":"L/1","tasks":[{"id":"T/2","attachments":[
      {"id":"attachment","name":"../source.txt","contentBytes":"aGVsbG8=","size":5,
      "sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"},
      {"id":"invalid","name":"damaged.txt","contentBytes":"aGVsbG8=","size":5,"sha256":"00"}
    ]}]}]}
    """.utf8).write(to: url)
    let files = try YunleMigrationFile.readBackup(url)
    let taskID = UUID(uuidString: "818aff5c-4732-82b8-acfe-22047fb21973")!
    let matched = try XCTUnwrap(files[taskID])
    XCTAssertEqual(matched.map(\.filename), ["source.txt", "damaged.txt"])
    XCTAssertEqual(try matched[0].verifiedBytes(), Data("hello".utf8))
    XCTAssertThrowsError(try matched[1].verifiedBytes())
  }

  private func account(_ uid: String) -> YunleAccount {
    YunleAccount(uid: uid, label: uid, access: "test-access-\(uid)", refresh: "test-refresh", expires: .now.addingTimeInterval(600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID)
  }
}

// MARK: - Queue, Patch Merging, Reminders, Recurrence & Groups

@MainActor
private final class MockTodoNotificationBackend: TodoNotificationBackend {
  var status: UNAuthorizationStatus = .authorized
  var granted = true
  var pending: [String: TodoScheduledNotification] = [:]
  var delivered: Set<String> = []
  var focusIdentifiers: Set<String> = []

  func authorizationStatus() async -> UNAuthorizationStatus { status }
  func requestAuthorization() async throws -> Bool {
    status = granted ? .authorized : .denied
    return granted
  }
  func pendingIdentifiers(prefix: String) async -> [String] {
    (Array(pending.keys) + Array(focusIdentifiers)).filter { $0.hasPrefix(prefix) }
  }
  func deliveredIdentifiers(prefix: String) async -> [String] {
    delivered.filter { $0.hasPrefix(prefix) }
  }
  func add(_ notification: TodoScheduledNotification) async throws {
    pending[notification.identifier] = notification
  }
  func removePending(identifiers: [String]) {
    for id in identifiers { pending.removeValue(forKey: id) }
  }
  func removeDelivered(identifiers: [String]) {
    for id in identifiers { delivered.remove(id) }
  }
}

extension YunleTodoTests {
  @MainActor
  func testConcurrentFieldPatchesDoNotOverwriteEachOther() async throws {
    let transport = TodoTransport()
    // Sync initial task (version 1)
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Initial","status":"notStarted","importance":"normal","extraKeep":"yes"}}]}
    """))
    // Mutation 1 ack: importance -> high (version 2)
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":2,"deletedAt":null,
      "value":{"title":"Initial","status":"notStarted","importance":"high","extraKeep":"yes"}}}
    """))
    // Mutation 2 ack: title -> Renamed (applied on top of server v2, must keep importance=high and extraKeep=yes!)
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":3,"deletedAt":null,
      "value":{"title":"Renamed","status":"notStarted","importance":"high","extraKeep":"yes"}}}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let taskID = UUID(uuidString: first)!
    store.toggleImportance(taskID)
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Renamed"))]))
    XCTAssertEqual(store.records[taskID]?.important, true)
    XCTAssertEqual(store.records[taskID]?.title, "Renamed")

    await store.waitForQueueDrain()

    let requests = await transport.requests.dropFirst() // skip sync
    let decoded = try requests.map { try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap($0.httpBody)) }
    XCTAssertEqual(decoded.count, 2)
    XCTAssertEqual(decoded[0].version, 1)
    XCTAssertEqual(decoded[0].value?["importance"]?.text, "high")
    XCTAssertEqual(decoded[1].version, 2)
    XCTAssertEqual(decoded[1].value?["importance"]?.text, "high")
    XCTAssertEqual(decoded[1].value?["title"]?.text, "Renamed")
    XCTAssertEqual(decoded[1].value?["extraKeep"]?.text, "yes")
  }

  @MainActor
  func testFailedRecurringCompletionCascadesDropToSuccessor() async throws {
    let transport = TodoTransport()
    let rule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-11-30", recurrenceTimeZone: "Asia/Shanghai")
    )
    let ruleJSON = String(data: try JSONEncoder().encode(rule.jsonValue), encoding: .utf8)!
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Daily","status":"notStarted","dueDateTime":{"dateTime":"2026-11-30T00:00:00","timeZone":"Asia/Shanghai"},"recurrence":\(ruleJSON)}}]}
    """))
    // Completion returns 409 conflict!
    await transport.add((409, #"{"error":"conflict"}"#))
    // Forced resync after 409
    await transport.add((200, """
    {"cursor":"2","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":2,"deletedAt":null,
       "value":{"title":"Daily","status":"completed"}}]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let taskID = UUID(uuidString: first)!
    store.toggleCompletion(taskID)
    // Optimistically 2 tasks exist before drain fails
    XCTAssertEqual(store.tasks.count, 2)

    await store.waitForQueueDrain()
    // After 409 on completion, successor must have been dropped and NOT created!
    XCTAssertEqual(store.tasks.count, 1)
    XCTAssertTrue(store.pendingQueue.isEmpty)
    // Requests: initial sync, completion mutation (409), conflict resync — NO create mutation!
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 3)
  }

  @MainActor
  func testReminderSchedulerRespects48LimitPreservesFocusAndCleansUpOnDisconnect() async throws {
    let backend = MockTodoNotificationBackend()
    backend.focusIdentifiers = ["augma.focus.completed"]
    let scheduler = TodoReminderScheduler(enabled: true, backend: backend)

    let now = Date(timeIntervalSince1970: 1_796_000_000)
    // Before authoritative sync, offline reconcile must not wipe pre-existing notifications.
    backend.pending["augma.todo.reminder.\(first)"] = TodoScheduledNotification(
      identifier: "augma.todo.reminder.\(first)",
      title: "Cached",
      body: "",
      fireDate: now.addingTimeInterval(600),
      categoryIdentifier: AppNotificationRouter.todoCategoryIdentifier,
      accountUID: "user-a",
      taskID: UUID(uuidString: first)!,
      reminderISO: ""
    )
    scheduler.reconcile(accountUID: "user-a", tasks: [], hasAuthoritativeData: false, now: now)
    await scheduler.waitUntilIdle()
    XCTAssertEqual(backend.pending.count, 1)

    // Schedule 55 reminders -> only nearest 48 should be scheduled, and Focus untouched.
    let tasks: [YunleTodoRecord] = (0..<55).map { idx in
      let id = UUID()
      let fire = now.addingTimeInterval(Double((55 - idx) * 60))
      return YunleTodoRecord(
        id: id,
        kind: .task,
        version: 1,
        value: [
          "title": .string("Task \(idx)"),
          "status": .string("notStarted"),
          "isReminderOn": .bool(true),
          "reminderDateTime": TodoDateCoding.makeReminderDateTimeValue(from: fire),
        ],
        deletedAt: nil
      )
    }
    scheduler.reconcile(accountUID: "user-a", tasks: tasks, hasAuthoritativeData: true, now: now)
    await scheduler.waitUntilIdle()
    XCTAssertEqual(backend.pending.count, 48)
    XCTAssertTrue(backend.focusIdentifiers.contains("augma.focus.completed"))

    // Disconnect clears both pending and delivered todo notifications, leaving focus intact.
    backend.delivered.insert("augma.todo.reminder.\(second)")
    scheduler.clearAllTodoNotifications()
    await scheduler.waitUntilIdle()
    XCTAssertTrue(backend.pending.isEmpty)
    XCTAssertTrue(backend.delivered.isEmpty)
    XCTAssertTrue(backend.focusIdentifiers.contains("augma.focus.completed"))
  }

  @MainActor
  func testNotificationActionsAreIdempotentAndAccountBound() async throws {
    let transport = TodoTransport()
    let fireISO = "2026-11-30T10:00:00.000Z"
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Remind","status":"notStarted","isReminderOn":true,"reminderDateTime":{"dateTime":"\(fireISO)","timeZone":"UTC"}}}]}
    """))
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":2,"deletedAt":null,
      "value":{"title":"Remind","status":"completed"}}}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let taskID = UUID(uuidString: first)!
    // Wrong account must be ignored.
    store.handleNotificationAction(taskID: taskID, accountUID: "user-b", reminderISO: fireISO, action: .complete)
    XCTAssertEqual(store.records[taskID]?.completed, false)

    // Complete once -> marks completed; replaying complete action must NOT toggle back to open!
    store.handleNotificationAction(taskID: taskID, accountUID: "user-a", reminderISO: fireISO, action: .complete)
    XCTAssertEqual(store.records[taskID]?.completed, true)
    await store.waitForQueueDrain()
    store.handleNotificationAction(taskID: taskID, accountUID: "user-a", reminderISO: fireISO, action: .complete)
    await store.waitForQueueDrain()
    XCTAssertEqual(store.records[taskID]?.completed, true)
  }

  @MainActor
  func testGroupsAndMyDaySuggestionsAndQuickCaptureWithPendingList() async throws {
    let transport = TodoTransport()
    // 1. Sync
    await transport.add((200, #"{"cursor":"1","hasMore":false,"records":[]}"#))
    // 2. Echo list & task mutations with the requested id & kind
    await transport.setResponder { request in
      guard let body = request.httpBody,
            let mutation = try? JSONDecoder().decode(YunleTodoMutation.self, from: body) else { return nil }
      let valueData = (try? JSONEncoder().encode(mutation.value)) ?? Data("{}".utf8)
      let valueJSON = String(data: valueData, encoding: .utf8) ?? "{}"
      return (200, #"{"record":{"id":"\#(mutation.id.uuidString.lowercased())","kind":"\#(mutation.kind.rawValue)","version":\#(mutation.version + 1),"deletedAt":null,"value":\#(valueJSON)}}"#)
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let group = store.createGroup(name: "WeChat")
    XCTAssertNotNil(group)
    let createdListID = store.createList(title: "Work", groupID: group?.id)
    XCTAssertNotNil(createdListID)
    XCTAssertEqual(store.listGroups.count, 1)

    await store.waitForQueueDrain()
    // Re-launch store with same defaults -> empty or populated group persists!
    let relaunched = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                                    pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    relaunched.restore()
    XCTAssertEqual(relaunched.listGroups.first?.name, "WeChat")

    // Quick capture delivery using NativeCaptureSender
    let wsDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: wsDir) }
    try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
    let workspace = WorkspaceStore(url: wsDir.appending(path: "workspace.json"), notifications: FocusNotifications(enabled: false), observeLifecycle: false)
    let captures = QuickCaptureStore(workspace: workspace, todos: store)
    store.selectedListID = ""
    XCTAssertTrue(captures.submit("Captured task", destination: .yunleTodo))
    if let noteID = workspace.data.notes.first?.id {
      await captures.waitForDelivery(noteID)
    }
    XCTAssertTrue(workspace.data.notes.isEmpty)
  }
}

extension YunleTodoTests {
  @MainActor
  func testUnfrozenPatchSurvivesOfflineRelaunchAndColdNotificationActionWaitsForSync() async throws {
    let transport = TodoTransport()
    let fireISO = "2026-11-30T10:00:00.000Z"
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    // Persist an unfrozen patch (frozenRequest == nil) directly on disk to simulate offline edit before first drain.
    let taskID = UUID(uuidString: first)!
    let unfrozen = TodoQueuedMutation(
      recordID: taskID,
      kind: .task,
      operation: .patch(["importance": .set(.string("high"))]),
      frozenRequest: nil
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let filename = SHA256.hash(data: Data("user-a".utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    try JSONEncoder().encode([unfrozen]).write(to: directory.appending(path: filename))
    let client = YunleTodoClient { try await transport.send($0) }

    // Relaunch with empty serverRecords; retry before sync must fetch serverRecords first and apply patch, NOT drop it!
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Offline","status":"notStarted","isReminderOn":true,"reminderDateTime":{"dateTime":"\(fireISO)","timeZone":"UTC"}}}]}
    """))
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":2,"deletedAt":null,
      "value":{"title":"Offline","status":"notStarted","importance":"high","isReminderOn":true,"reminderDateTime":{"dateTime":"\(fireISO)","timeZone":"UTC"}}}}
    """))
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":3,"deletedAt":null,
      "value":{"title":"Offline","status":"completed","importance":"high","isReminderOn":true,"reminderDateTime":{"dateTime":"\(fireISO)","timeZone":"UTC"}}}}
    """))

    let backend = MockTodoNotificationBackend()
    backend.pending["augma.todo.reminder.\(first)"] = TodoScheduledNotification(
      identifier: "augma.todo.reminder.\(first)", title: "Offline", body: "",
      fireDate: .now.addingTimeInterval(600), categoryIdentifier: AppNotificationRouter.todoCategoryIdentifier,
      accountUID: "user-a", taskID: taskID, reminderISO: fireISO
    )
    let scheduler = TodoReminderScheduler(enabled: true, backend: backend)
    let relaunched = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                                    pendingDirectory: directory, reminders: scheduler)
    // Restoring same account must NOT wipe existing scheduled notifications!
    relaunched.restore()
    await scheduler.waitUntilIdle()
    XCTAssertEqual(backend.pending.count, 1)

    // Cold-launch notification Complete arrives before first sync finishes -> must buffer until sync completes!
    relaunched.handleNotificationAction(taskID: taskID, accountUID: "user-a", reminderISO: fireISO, action: .complete)
    await relaunched.retry()
    await relaunched.waitForQueueDrain()
    XCTAssertEqual(relaunched.records[taskID]?.important, true)
    XCTAssertEqual(relaunched.records[taskID]?.completed, true)
  }

  @MainActor
  func testReopeningAndRecompletingRecurringTaskDoesNotDuplicateSuccessorAndQuickCaptureWaitsForPendingList() async throws {
    let transport = TodoTransport()
    let rule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-11-30", recurrenceTimeZone: "Asia/Shanghai")
    )
    let ruleJSON = String(data: try JSONEncoder().encode(rule.jsonValue), encoding: .utf8)!
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Daily","status":"notStarted","dueDateTime":{"dateTime":"2026-11-30T00:00:00","timeZone":"Asia/Shanghai"},"recurrence":\(ruleJSON)}}]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let taskID = UUID(uuidString: first)!
    // Complete -> creates successor (total 2 tasks)
    store.toggleCompletion(taskID)
    XCTAssertEqual(store.tasks.count, 2)
    // Reopen without Undo -> still 2 tasks
    store.toggleCompletion(taskID)
    XCTAssertEqual(store.tasks.count, 2)
    // Complete again -> must NOT create a third task!
    store.toggleCompletion(taskID)
    XCTAssertEqual(store.tasks.count, 2)

    // Pending list creation + QuickCapture waiting for drain:
    let createdListID = try XCTUnwrap(store.createList(title: "InFlightList"))
    // Re-prepare transport responses: complete (v2), create successor, reopen (v3), complete (v4), create list (v1), quick capture task (v1)
    let successorID = try XCTUnwrap(store.tasks.first(where: { $0.id != taskID })?.id)
    await transport.add((200, #"{"record":{"id":"\#(first)","kind":"task","version":2,"deletedAt":null,"value":{"title":"Daily","status":"completed"}}}"#))
    await transport.add((200, #"{"record":{"id":"\#(successorID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Daily","status":"notStarted"}}}"#))
    await transport.add((200, #"{"record":{"id":"\#(first)","kind":"task","version":3,"deletedAt":null,"value":{"title":"Daily","status":"notStarted"}}}"#))
    await transport.add((200, #"{"record":{"id":"\#(first)","kind":"task","version":4,"deletedAt":null,"value":{"title":"Daily","status":"completed"}}}"#))
    await transport.add((200, #"{"record":{"id":"\#(createdListID.uuidString.lowercased())","kind":"list","version":1,"deletedAt":null,"value":{"title":"InFlightList"}}}"#))

    let wsDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: wsDir) }
    try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
    let workspace = WorkspaceStore(url: wsDir.appending(path: "workspace.json"), notifications: FocusNotifications(enabled: false), observeLifecycle: false)
    let captures = QuickCaptureStore(workspace: workspace, todos: store)
    store.selectedListID = createdListID.uuidString.lowercased()
    XCTAssertTrue(captures.submit("Captured into pending list", destination: .yunleTodo))
    let noteID = try XCTUnwrap(workspace.data.notes.first?.id)
    await transport.add((200, #"{"record":{"id":"\#(noteID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Captured into pending list","status":"notStarted","listId":"\#(createdListID.uuidString.lowercased())"}}}"#))
    await captures.waitForDelivery(noteID)
    XCTAssertTrue(workspace.data.notes.isEmpty)
    XCTAssertNotNil(store.records[noteID])
    XCTAssertEqual(store.records[noteID]?.listID, createdListID)
  }
}

extension YunleTodoTests {
  @MainActor
  func testNotificationReplenishmentAndResolvedInstantOccurrenceValidation() async throws {
    let backend = MockTodoNotificationBackend()
    let scheduler = TodoReminderScheduler(enabled: true, backend: backend)

    let now = Date.now
    // 48 tasks due together at now + 0.12s, and a 49th due at now + 1.0s.
    var tasks: [YunleTodoRecord] = (0..<48).map { idx in
      YunleTodoRecord(
        id: UUID(),
        kind: .task,
        version: 1,
        value: [
          "title": .string("Batch \(idx)"),
          "status": .string("notStarted"),
          "isReminderOn": .bool(true),
          "reminderDateTime": TodoDateCoding.makeReminderDateTimeValue(from: now.addingTimeInterval(0.12)),
        ],
        deletedAt: nil
      )
    }
    let id49 = UUID()
    tasks.append(YunleTodoRecord(
      id: id49,
      kind: .task,
      version: 1,
      value: [
        "title": .string("Number 49"),
        "status": .string("notStarted"),
        "isReminderOn": .bool(true),
        "reminderDateTime": TodoDateCoding.makeReminderDateTimeValue(from: now.addingTimeInterval(1.0)),
      ],
      deletedAt: nil
    ))

    scheduler.reconcile(accountUID: "user-a", tasks: tasks, hasAuthoritativeData: true, now: now)
    await scheduler.waitUntilIdle()
    XCTAssertEqual(backend.pending.count, 48)
    XCTAssertNil(backend.pending[TodoReminderScheduler.identifier(for: id49)])

    // Wait past 0.12s so replenishment fires and pulls #49 into the active window.
    try await Task.sleep(for: .milliseconds(350))
    await scheduler.waitUntilIdle()
    XCTAssertNotNil(backend.pending[TodoReminderScheduler.identifier(for: id49)])

    // Clearing notifications must prevent any stale replenishment timer from resurrecting alerts.
    scheduler.clearAllTodoNotifications()
    await scheduler.waitUntilIdle()
    XCTAssertTrue(backend.pending.isEmpty)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(backend.pending.isEmpty)

    // Occurrence validation must compare resolved instants, not naive raw time strings.
    let transport = TodoTransport()
    // Task now has 09:00 America/Los_Angeles (17:00 UTC), whereas old notification was 09:00 America/New_York (14:00 UTC).
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"TZ Edit","status":"notStarted","isReminderOn":true,
                "reminderDateTime":{"dateTime":"2026-11-30T09:00:00","timeZone":"America/Los_Angeles"}}}]}
    """))
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    let taskID = UUID(uuidString: first)!
    // Stale Eastern occurrence instant (14:00Z) must be ignored even though raw "09:00:00" matches!
    store.handleNotificationAction(taskID: taskID, accountUID: "user-a", reminderISO: "2026-11-30T14:00:00.000Z", action: .complete)
    XCTAssertEqual(store.records[taskID]?.completed, false)
  }

  @MainActor
  func testCrossDeviceRecurringRecompletionAndHeldPendingListQuickCapture() async throws {
    let transport = TodoTransport()
    let rule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-11-30", recurrenceTimeZone: "Asia/Shanghai")
    )
    let ruleJSON = String(data: try JSONEncoder().encode(rule.jsonValue), encoding: .utf8)!
    let originalID = UUID(uuidString: first)!
    let deterministicSuccessor = YunleTodoRecord.deterministicSuccessorID(taskID: originalID, occurrenceKey: "2026-11-30")

    // Device B syncs already-completed original AND deterministic successor created on Device A (no UserDefaults entry on B).
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":2,"deletedAt":null,
       "value":{"title":"Daily","status":"completed","dueDateTime":{"dateTime":"2026-11-30T00:00:00","timeZone":"Asia/Shanghai"},"recurrence":\(ruleJSON)}},
      {"id":"\(deterministicSuccessor.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Daily","status":"notStarted","dueDateTime":{"dateTime":"2026-12-01T00:00:00","timeZone":"Asia/Shanghai"},"recurrence":\(ruleJSON)}}]}
    """))
    await transport.setResponder { request in
      guard let body = request.httpBody,
            let mutation = try? JSONDecoder().decode(YunleTodoMutation.self, from: body) else { return nil }
      let valueData = (try? JSONEncoder().encode(mutation.value)) ?? Data("{}".utf8)
      let valueJSON = String(data: valueData, encoding: .utf8) ?? "{}"
      return (200, #"{"record":{"id":"\#(mutation.id.uuidString.lowercased())","kind":"\#(mutation.kind.rawValue)","version":\#(mutation.version + 1),"deletedAt":null,"value":\#(valueJSON)}}"#)
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let deviceB = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                                 pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await deviceB.sync()
    XCTAssertEqual(deviceB.tasks.count, 2)
    // Reopen then re-complete on Device B -> must converge on the single deterministic successor!
    deviceB.toggleCompletion(originalID)
    deviceB.toggleCompletion(originalID)
    await deviceB.waitForQueueDrain()
    XCTAssertEqual(deviceB.tasks.count, 2)

    // Held pending list creation + Quick Capture wait verification:
    actor Gate {
      var listEntered = false
      var listWaiter: CheckedContinuation<Void, Never>?
      var releaseWaiter: CheckedContinuation<Void, Never>?
      func markListEnteredAndHold() async {
        listEntered = true
        listWaiter?.resume()
        listWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
      }
      func waitUntilListInFlight() async {
        if !listEntered { await withCheckedContinuation { listWaiter = $0 } }
      }
      func releaseList() {
        releaseWaiter?.resume()
        releaseWaiter = nil
      }
    }
    let gate = Gate()
    let gatedClient = YunleTodoClient { request in
      if let body = request.httpBody,
         let m = try? JSONDecoder().decode(YunleTodoMutation.self, from: body),
         m.kind == .list {
        await gate.markListEnteredAndHold()
      }
      return try await transport.send(request)
    }
    let gatedStore = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: gatedClient,
                                    pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    gatedStore.restore()
    let pendingListID = try XCTUnwrap(gatedStore.createList(title: "HeldList"))
    await gate.waitUntilListInFlight()

    let wsDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: wsDir) }
    try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
    let workspace = WorkspaceStore(url: wsDir.appending(path: "workspace.json"), notifications: FocusNotifications(enabled: false), observeLifecycle: false)
    let captures = QuickCaptureStore(workspace: workspace, todos: gatedStore)
    gatedStore.selectedListID = pendingListID.uuidString.lowercased()
    XCTAssertTrue(captures.submit("Wait for held list", destination: .yunleTodo))
    let noteID = try XCTUnwrap(workspace.data.notes.first?.id)

    // While list mutation is still held, capture task must NOT have been sent yet.
    try await Task.sleep(for: .milliseconds(40))
    let inFlightRequests = await transport.requests
    XCTAssertFalse(inFlightRequests.contains { req in
      guard let body = req.httpBody, let m = try? JSONDecoder().decode(YunleTodoMutation.self, from: body) else { return false }
      return m.id == noteID
    })

    // Release list acknowledgement -> capture proceeds and sends task with listId == pendingListID.
    await gate.releaseList()
    await captures.waitForDelivery(noteID)
    XCTAssertTrue(workspace.data.notes.isEmpty)
    let allRequests = await transport.requests
    let capturedMutation = allRequests.compactMap { req -> YunleTodoMutation? in
      guard let body = req.httpBody else { return nil }
      return try? JSONDecoder().decode(YunleTodoMutation.self, from: body)
    }.last { $0.id == noteID }
    XCTAssertEqual(capturedMutation?.value?["listId"]?.text, pendingListID.uuidString.lowercased())
  }

  @MainActor
  func testDockBadgeAndQuickTasksReflectMyDayOverdueCapAndFallback() async throws {
    let overdueID = first
    let todayID = second
    let dueTodayOnlyID = UUID().uuidString.lowercased()
    let regularID = UUID().uuidString.lowercased()
    let completedID = UUID().uuidString.lowercased()
    let extra1 = UUID().uuidString.lowercased()
    let extra2 = UUID().uuidString.lowercased()
    let extra3 = UUID().uuidString.lowercased()
    let extra4 = UUID().uuidString.lowercased()

    var utcCalendar = Calendar(identifier: .gregorian)
    utcCalendar.timeZone = .gmt
    let now = try XCTUnwrap(TodoDateCoding.parseISOInstant("2026-11-30T10:00:00Z"))
    let yesterday = "2026-11-29"
    let today = TodoDateCoding.localDayString(for: now, calendar: utcCalendar)

    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(overdueID)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Z Overdue","status":"notStarted","dueDateTime":{"dateTime":"\(yesterday)T00:00:00","timeZone":"UTC"}}},
      {"id":"\(todayID)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"A My Day Important","status":"notStarted","importance":"high","myDayDate":"\(today)"}},
      {"id":"\(dueTodayOnlyID)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"A Due Today Regular","status":"notStarted","dueDateTime":{"dateTime":"\(today)T00:00:00","timeZone":"UTC"}}},
      {"id":"\(extra1)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"B My Day","status":"notStarted","myDayDate":"\(today)"}},
      {"id":"\(extra2)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"C My Day","status":"notStarted","myDayDate":"\(today)"}},
      {"id":"\(extra3)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"D My Day","status":"notStarted","myDayDate":"\(today)"}},
      {"id":"\(extra4)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"E My Day","status":"notStarted","myDayDate":"\(today)"}},
      {"id":"\(regularID)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Later Important","status":"notStarted","importance":"high","dueDateTime":{"dateTime":"2026-12-10T00:00:00","timeZone":"UTC"}}},
      {"id":"\(completedID)","kind":"task","version":1,"deletedAt":null,
       "value":{"title":"Done My Day","status":"completed","myDayDate":"\(today)"}}]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    await store.sync()

    XCTAssertEqual(store.dockBadgeCount(now: now, calendar: utcCalendar), 6)
    let quick = store.dockQuickTasks(limit: 5, now: now, calendar: utcCalendar)
    XCTAssertEqual(quick.count, 5)
    XCTAssertEqual(quick.first?.id.uuidString.lowercased(), overdueID)
    XCTAssertEqual(quick.dropFirst().first?.id.uuidString.lowercased(), todayID)

    // Complete primary My Day + overdue tasks -> dockQuickTasks falls back to BOTH due-today and important tasks.
    for id in [overdueID, todayID, extra1, extra2, extra3, extra4] {
      store.toggleCompletion(UUID(uuidString: id)!, now: now)
    }
    XCTAssertEqual(store.dockBadgeCount(now: now, calendar: utcCalendar), 0)
    let fallbackQuick = store.dockQuickTasks(limit: 5, now: now, calendar: utcCalendar)
    XCTAssertEqual(fallbackQuick.map { $0.id.uuidString.lowercased() }, [regularID, dueTodayOnlyID])

    store.disconnect()
    XCTAssertEqual(store.dockBadgeCount(now: now, calendar: utcCalendar), 0)
    XCTAssertTrue(store.dockQuickTasks(limit: 5, now: now, calendar: utcCalendar).isEmpty)
  }

  @MainActor
  func testFailedRestoreRemainsRecoverableAndMultiInspectorFlushHandlersDoNotClobber() async throws {
    final class FlakyAccountVault: YunleAccountStorage {
      var failNextLoad = true
      var stored: YunleAccount?
      func load() throws -> YunleAccount? {
        if failNextLoad {
          failNextLoad = false
          throw NSError(domain: "test.keychain", code: -25300, userInfo: [NSLocalizedDescriptionKey: "Keychain locked"])
        }
        return stored
      }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = FlakyAccountVault()
    vault.stored = account("user-a")
    let store = YunleTodoStore(defaults: defaults, vault: vault, client: YunleTodoClient(),
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))

    store.restore()
    XCTAssertFalse(store.connected)
    XCTAssertEqual(store.error, "Keychain locked")

    store.restore()
    XCTAssertTrue(store.connected)
    XCTAssertNil(store.error)

    let embeddedID = UUID()
    let standaloneID = UUID()
    var embeddedFlushed = false
    var standaloneFlushed = false
    store.registerFlushDraftsHandler(id: embeddedID) { embeddedFlushed = true; return true }
    store.registerFlushDraftsHandler(id: standaloneID) { standaloneFlushed = true; return false }

    XCTAssertFalse(store.flushDrafts())
    XCTAssertTrue(embeddedFlushed)
    XCTAssertTrue(standaloneFlushed)

    store.unregisterFlushDraftsHandler(id: embeddedID)
    standaloneFlushed = false
    XCTAssertFalse(store.flushDrafts())
    XCTAssertTrue(standaloneFlushed)

    store.registerFlushDraftsHandler(id: standaloneID) { true }
    XCTAssertTrue(store.flushDrafts())

    // 4. Retained drafts survive inspector unmount & failed queue write, then flush on next flushDrafts() / retry.
    let blockingFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data("not-a-directory".utf8).write(to: blockingFile)
    defer { try? FileManager.default.removeItem(at: blockingFile) }

    let blockedTransport = TodoTransport()
    let taskUUID = UUID(uuidString: first)!
    await blockedTransport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Original"}}]}
    """))
    let blockedStore = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-b")),
                                      client: YunleTodoClient { try await blockedTransport.send($0) },
                                      pendingDirectory: blockingFile, reminders: TodoReminderScheduler(enabled: false))
    await blockedStore.sync()
    blockedStore.retainUnsavedDrafts([taskUUID: TodoDraftSnapshot(title: "Retained Title", note: "Retained Note")])
    XCTAssertFalse(blockedStore.flushDrafts(), "Retained draft flush must report failure while pendingDirectory is unwritable")
    XCTAssertEqual(blockedStore.records[taskUUID]?.title, "Original")

    try FileManager.default.removeItem(at: blockingFile)
    await blockedStore.retry()
    XCTAssertTrue(blockedStore.flushDrafts())
    XCTAssertEqual(blockedStore.records[taskUUID]?.title, "Retained Title")
    XCTAssertEqual(blockedStore.records[taskUUID]?.plainBody, "Retained Note")

    // 5. Corrupt pending queue error must NOT be cleared by restore().
    let corruptDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: corruptDir) }
    try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
    let pendingHash = SHA256.hash(data: Data("user-c".utf8)).map { String(format: "%02x", $0) }.joined()
    try Data("{corrupt-json".utf8).write(to: corruptDir.appending(path: "\(pendingHash).json"))

    let corruptStore = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-c")),
                                      client: YunleTodoClient(), pendingDirectory: corruptDir,
                                      reminders: TodoReminderScheduler(enabled: false))
    corruptStore.restore()
    XCTAssertTrue(corruptStore.canRetry)
    XCTAssertEqual(corruptStore.pendingCount, 0)
    XCTAssertNotNil(corruptStore.error)
  }

  @MainActor
  func testPerOwnerQuickLookCleanupPausedQueueRetryAfterSyncAndStandaloneFocusRouting() async throws {
    // 1. Standalone vs embedded focus routing
    XCTAssertTrue(YunleTodoView.consumesPendingFocus(for: .standaloneWindow))
    XCTAssertFalse(YunleTodoView.consumesPendingFocus(for: .embeddedMain))

    // 2. Per-owner Quick Look cleanup keeps sibling presentation file intact
    let backupURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: backupURL) }
    try Data("""
    {"format":"yunlefun/microsoft-todo-backup","version":1,"lists":[{"id":"L/1","tasks":[{"id":"T/2","attachments":[
      {"id":"a1","name":"note.txt","contentBytes":"aGVsbG8=","size":5,
      "sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}
    ]}]}]}
    """.utf8).write(to: backupURL)
    let files = try YunleMigrationFile.readBackup(backupURL)
    let migrationFile = try XCTUnwrap(files.values.first?.first)
    let item = TodoAttachmentItem(taskID: UUID(), file: migrationFile)
    let ownerA = UUID()
    let ownerB = UUID()
    let urlA = try TodoAttachmentPreviewer.shared.prepareQuickLookURL(for: item, ownerID: ownerA)
    let urlB = try TodoAttachmentPreviewer.shared.prepareQuickLookURL(for: item, ownerID: ownerB)
    defer { TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: ownerB) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: urlA.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: urlB.path))
    TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: ownerA)
    XCTAssertFalse(FileManager.default.fileExists(atPath: urlA.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: urlB.path))

    // 3. Paused mutation queue keeps canRetry and pendingCount visible even after sync() clears error
    let transport = TodoTransport()
    await transport.setResponder { request in
      if request.url?.path.contains("mutations") == true {
        return (500, #"{"error":"server busy"}"#)
      }
      return (200, #"{"cursor":"1","hasMore":false,"records":[]}"#)
    }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(defaults: defaults, vault: MemoryYunleAccount(account("user-a")), client: client,
                               pendingDirectory: directory, reminders: TodoReminderScheduler(enabled: false))
    store.restore()
    _ = store.createTask(title: "Queued Offline Task", listID: nil, important: false, dueDate: nil, reminderDate: nil, inMyDay: false)
    await store.waitForQueueDrain()
    XCTAssertTrue(store.canRetry)
    XCTAssertEqual(store.pendingCount, 1)

    let synced = await store.sync()
    XCTAssertTrue(synced)
    XCTAssertTrue(store.canRetry)
    XCTAssertEqual(store.pendingCount, 1)
  }

  @MainActor
  func testStandaloneWindowDoesNotOverflowHorizontally() async throws {
    let transport = TodoTransport()
    let listID = first
    let taskID = second
    let longListTitle = String(repeating: "下班后想做的一百件事", count: 4)
    await transport.setResponder { request in
      if request.url?.path.contains("mutations") == true {
        return (200, #"{"record":{"id":"\#(taskID)","kind":"task","version":1,"deletedAt":null,"value":{"title":"20261201-1041"}}}"#)
      }
      return (200, """
      {"cursor":"1","hasMore":false,"records":[
        {"id":"\(listID)","kind":"list","version":1,"deletedAt":null,"value":{"displayName":"\(longListTitle)"}},
        {"id":"\(taskID)","kind":"task","version":1,"deletedAt":null,"value":{"title":"20261201-1041","listId":"\(listID)"}}
      ]}
      """)
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer {
      try? FileManager.default.removeItem(at: directory)
      defaults.removePersistentDomain(forName: suite)
    }

    let client = YunleTodoClient { try await transport.send($0) }
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-layout")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()
    await store.sync()
    XCTAssertTrue(store.connected)

    for width in [CGFloat(960), CGFloat(1020)] {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: 660),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
      )
      let host = NSHostingView(rootView: YunleTodoView(store: store, presentation: .standaloneWindow))
      window.contentView = host
      window.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(50))
      window.layoutIfNeeded()

      XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1, "Standalone window fitting width overflowed at \(width)pt")
      if let splitHost = host.subviews.first {
        XCTAssertGreaterThanOrEqual(splitHost.frame.minX, -0.5, "Split view clipped on the left at \(width)pt: \(splitHost.frame)")
        XCTAssertLessThanOrEqual(splitHost.frame.maxX, host.frame.width + 0.5, "Split view clipped on the right at \(width)pt: \(splitHost.frame)")
      }
      window.contentView = nil
    }
  }

  @MainActor
  func testDiskCacheHydratesOnRestoreAndUsesIncrementalCursor() async throws {
    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"5","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Cached Task","status":"notStarted"}}]}
    """))
    await transport.add((200, """
    {"cursor":"6","hasMore":false,"records":[
      {"id":"\(second)","kind":"task","version":1,"deletedAt":null,"value":{"title":"New Task","status":"notStarted"}}]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let firstLaunch = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await firstLaunch.sync()
    XCTAssertEqual(firstLaunch.tasks.map(\.title), ["Cached Task"])

    let relaunched = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    relaunched.restore()
    XCTAssertTrue(relaunched.hasLoadedCache)
    XCTAssertTrue(relaunched.hasInitialData)
    XCTAssertFalse(relaunched.hasSynced)
    XCTAssertEqual(relaunched.tasks.map(\.title), ["Cached Task"])

    let incrementalOK = await relaunched.sync()
    XCTAssertTrue(incrementalOK)
    XCTAssertTrue(relaunched.hasSynced)
    XCTAssertEqual(relaunched.tasks.map(\.title).sorted(), ["Cached Task", "New Task"])

    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap { $0.url?.query }, ["cursor=0&limit=100", "cursor=5&limit=100"])
  }

  @MainActor
  func testDiskCacheIsolatesAccountsAndClearsOnDisconnect() async throws {
    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"4","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Private Task","status":"notStarted"}}]}
    """))
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient { try await transport.send($0) }
    let accountAVault = MemoryYunleAccount(account("user-a"))
    let storeA = YunleTodoStore(
      defaults: defaults,
      vault: accountAVault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await storeA.sync()
    XCTAssertEqual(storeA.tasks.map(\.title), ["Private Task"])

    let storeB = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-b")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    storeB.restore()
    XCTAssertFalse(storeB.hasLoadedCache)
    XCTAssertTrue(storeB.tasks.isEmpty)

    storeA.disconnect()

    let relaunchedA = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    relaunchedA.restore()
    XCTAssertFalse(relaunchedA.hasLoadedCache)
    XCTAssertTrue(relaunchedA.tasks.isEmpty)

    let resynced = await relaunchedA.sync()
    XCTAssertTrue(resynced)
    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap { $0.url?.query }, ["cursor=0&limit=100", "cursor=0&limit=100"])
  }

  @MainActor
  func testCorruptDiskCacheIsIgnoredAndRecoversFromCursorZero() async throws {
    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"2","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Recovered Task","status":"notStarted"}}]}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let cacheDir = directory.appending(path: "cache")
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let cacheHash = SHA256.hash(data: Data("user-c".utf8)).map { String(format: "%02x", $0) }.joined()
    try Data("{corrupt-cache".utf8).write(to: cacheDir.appending(path: "\(cacheHash).json"))

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-c")),
      client: YunleTodoClient { try await transport.send($0) },
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()
    XCTAssertNil(store.error)
    XCTAssertFalse(store.hasLoadedCache)
    XCTAssertTrue(store.tasks.isEmpty)

    let ok = await store.sync()
    XCTAssertTrue(ok)
    XCTAssertEqual(store.tasks.map(\.title), ["Recovered Task"])
    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap { $0.url?.query }, ["cursor=0&limit=100"])
  }

  @MainActor
  func testSyncIfStaleThrottlesRetriesOnErrorAndJoinsInFlightSync() async throws {
    let transport = TodoTransport()
    await transport.add((200, #"{"cursor":"1","hasMore":false,"records":[]}"#))
    await transport.add((200, #"{"cursor":"2","hasMore":false,"records":[]}"#))
    await transport.add(nil) // triggers failure -> clears freshness gate
    await transport.add((200, #"{"cursor":"3","hasMore":false,"records":[]}"#))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: YunleTodoClient { try await transport.send($0) },
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )

    let r1 = await store.syncIfStale(maxAge: 30)
    XCTAssertTrue(r1)
    var count = await transport.requests.count
    XCTAssertEqual(count, 1)

    // Within maxAge: skipped without hitting transport
    let r2 = await store.syncIfStale(maxAge: 30)
    XCTAssertTrue(r2)
    count = await transport.requests.count
    XCTAssertEqual(count, 1)

    // Beyond maxAge: performs sync
    let r3 = await store.syncIfStale(maxAge: 30, now: .now.addingTimeInterval(31))
    XCTAssertTrue(r3)
    count = await transport.requests.count
    XCTAssertEqual(count, 2)

    // Failed sync should allow immediate retry via syncIfStale
    let failed = await store.sync()
    XCTAssertFalse(failed)
    XCTAssertNotNil(store.error)
    let r4 = await store.syncIfStale(maxAge: 30)
    XCTAssertTrue(r4)
    count = await transport.requests.count
    XCTAssertEqual(count, 4)

    // Joining an in-flight sync
    actor Gate {
      var requestCount = 0
      private var requestReady: CheckedContinuation<Void, Never>?
      private var releaseSync: CheckedContinuation<Void, Never>?

      func waitForRequest() async {
        if requestCount > 0 { return }
        await withCheckedContinuation { requestReady = $0 }
      }

      func pauseInTransport() async {
        requestCount += 1
        requestReady?.resume()
        requestReady = nil
        await withCheckedContinuation { releaseSync = $0 }
      }

      func resume() {
        releaseSync?.resume()
        releaseSync = nil
      }
    }

    let gate = Gate()
    let gatedClient = YunleTodoClient { request in
      await gate.pauseInTransport()
      let body = Data(#"{"cursor":"1","hasMore":false,"records":[]}"#.utf8)
      let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-g"])!
      return (body, resp)
    }
    let gatedStore = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-g")),
      client: gatedClient,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    let firstTask = Task { await gatedStore.sync() }
    await gate.waitForRequest()
    let secondTask = Task { await gatedStore.syncIfStale(maxAge: 30) }
    await Task.yield()
    await gate.resume()

    let firstResult = await firstTask.value
    let secondResult = await secondTask.value
    XCTAssertTrue(firstResult)
    XCTAssertTrue(secondResult)
    let gatedRequests = await gate.requestCount
    XCTAssertEqual(gatedRequests, 1)
  }

  @MainActor
  func testPostSyncMutationUpdatesDiskCache() async throws {
    let transport = TodoTransport()
    await transport.add((200, """
    {"cursor":"1","hasMore":false,"records":[
      {"id":"\(first)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Before","status":"notStarted"}}]}
    """))
    await transport.add((200, """
    {"record":{"id":"\(first)","kind":"task","version":2,"deletedAt":null,"value":{"title":"After","status":"notStarted"}}}
    """))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: YunleTodoClient { try await transport.send($0) },
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    let taskID = UUID(uuidString: first)!
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("After"))]))
    await store.waitForQueueDrain()

    let offlineClient = YunleTodoClient { _ in throw URLError(.notConnectedToInternet) }
    let relaunched = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: offlineClient,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    relaunched.restore()
    XCTAssertTrue(relaunched.hasLoadedCache)
    XCTAssertEqual(relaunched.tasks.map(\.title), ["After"])
  }

  func testClientCOSPresignUploadCommitDownloadAndDelete() async throws {
    actor Recorder {
      var apiRequests: [URLRequest] = []
      var cosRequests: [URLRequest] = []
      func recordAPI(_ req: URLRequest) { apiRequests.append(req) }
      func recordCOS(_ req: URLRequest) { cosRequests.append(req) }
    }
    let recorder = Recorder()
    let firstID = first
    let taskID = UUID(uuidString: firstID)!
    let imageBytes = makeSolidPNG(width: 10, height: 10)
    let sha = SHA256.hash(data: imageBytes).map { String(format: "%02x", $0) }.joined()
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let pastExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(-60))
    let attachmentJSON = """
    {"id":"att-1","name":"clip.png","contentType":"image/png","size":\(imageBytes.count),"sha256":"\(sha)","width":10,"height":10}
    """

    let client = YunleTodoClient(
      transport: { request in
        await recorder.recordAPI(request)
        let path = request.url?.path ?? ""
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-1.png?sign=abc","method":"PUT","headers":{"Content-Type":"image/png","Authorization":"Bearer leak","Cookie":"bad=1","Host":"evil.com","x-cos-acl":"public-read","x-cos-storage-class":"STANDARD"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-1/commit") {
          let body = """
          {"attachment":\(attachmentJSON),"record":{"id":"\(firstID)","kind":"task","version":2,"deletedAt":null,"value":{"title":"Task","attachments":[\(attachmentJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-1/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-1.png?sign=get","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/attachments/att-1") {
          let body = """
          {"record":{"id":"\(firstID)","kind":"task","version":3,"deletedAt":null,"value":{"title":"Task","attachments":[]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        XCTFail("Unexpected API request: \(request.httpMethod ?? "") \(path)")
        throw URLError(.badURL)
      },
      objectTransport: { request in
        await recorder.recordCOS(request)
        if request.httpMethod == "PUT" {
          return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if request.httpMethod == "GET" {
          return (imageBytes, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTFail("Unexpected COS request: \(request.httpMethod ?? "")")
        throw URLError(.badURL)
      }
    )

    let mutationID = UUID()
    let presign = try await client.presignAttachmentUpload(
      taskID: taskID,
      request: TodoAttachmentPresignRequest(
        mutationId: mutationID,
        filename: "clip.png",
        contentType: "image/png",
        size: imageBytes.count,
        sha256: sha,
        width: 10,
        height: 10
      ),
      access: "test-access-user-a",
      uid: "user-a"
    )
    let uploadURL = try YunleTodoClient.validatedPresignedURL(presign.uploadUrl, expiresAt: presign.expiresAt)
    try await client.uploadObject(
      to: uploadURL,
      method: presign.method ?? "PUT",
      headers: presign.headers,
      contentType: "image/png",
      expiresAt: presign.expiresAt,
      data: imageBytes
    )
    let committed = try await client.commitAttachmentUpload(taskID: taskID, attachmentID: presign.attachmentId, mutationID: mutationID, access: "test-access-user-a", uid: "user-a")
    XCTAssertEqual(committed.attachment.id, "att-1")
    XCTAssertEqual(committed.record.cloudAttachments.count, 1)

    let download = try await client.presignAttachmentDownload(attachmentID: "att-1", access: "test-access-user-a", uid: "user-a")
    let downloadURL = try YunleTodoClient.validatedPresignedURL(download.url, expiresAt: download.expiresAt)
    let downloaded = try await client.downloadObject(from: downloadURL, maxBytes: YunleMigrationFile.maxPreviewBytes, expiresAt: download.expiresAt)
    XCTAssertEqual(downloaded, imageBytes)

    let deleted = try await client.deleteAttachment(taskID: taskID, attachmentID: "att-1", access: "test-access-user-a", uid: "user-a")
    XCTAssertTrue(deleted.record.cloudAttachments.isEmpty)

    let cosReqs = await recorder.cosRequests
    XCTAssertEqual(cosReqs.count, 2)
    for req in cosReqs {
      XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
      XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
      XCTAssertNil(req.value(forHTTPHeaderField: "Host"))
      XCTAssertNil(req.value(forHTTPHeaderField: "x-cos-acl"))
    }
    XCTAssertEqual(cosReqs[0].value(forHTTPHeaderField: "x-cos-storage-class"), "STANDARD")

    // URL, origin, expiry, header, & ID validation guards
    XCTAssertNoThrow(try YunleTodoClient.validatedPresignedURL("https://todo-attachments.yunle.fun/a.png", expiresAt: futureExpiry))
    XCTAssertNoThrow(try YunleTodoClient.validatedPresignedURL(
      "https://yunle-todo-pinned-1250000000.cos.ap-shanghai.myqcloud.com/a.png",
      expiresAt: futureExpiry,
      allowedHosts: ["yunle-todo-pinned-1250000000.cos.ap-shanghai.myqcloud.com"]
    ))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("http://todo-attachments.yunle.fun/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://user:pass@todo-attachments.yunle.fun/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://yunle-todo-attacker-9999999999.cos.ap-shanghai.myqcloud.com/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://other-bucket.cos.ap-shanghai.myqcloud.com/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://other.yunle.fun/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://todo-attachments.yunle.fun:8443/a.png", expiresAt: futureExpiry))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://todo-attachments.yunle.fun/a.png", expiresAt: nil))
    XCTAssertThrowsError(try YunleTodoClient.validatedPresignedURL("https://todo-attachments.yunle.fun/a.png", expiresAt: pastExpiry))
    XCTAssertThrowsError(try YunleTodoClient.sanitizedObjectUploadHeaders(["Content-Type": "image/png", "content-type": "image/jpeg"], expectedContentType: "image/png", expectedContentLength: 10))
    XCTAssertThrowsError(try YunleTodoClient.sanitizedObjectUploadHeaders(["Content-Length": "999"], expectedContentType: "image/png", expectedContentLength: 10))
    XCTAssertThrowsError(try YunleTodoClient.validatedAttachmentID("../etc/passwd"))
    XCTAssertThrowsError(try YunleTodoClient.validatedAttachmentID("."))
    XCTAssertThrowsError(try YunleTodoClient.validatedAttachmentID("att%201"))
  }

  @MainActor
  func testStoreCloudAttachmentUploadWaitsForPendingCreateCachesDiskAndRetries() async throws {
    actor Coordinator {
      var order: [String] = []
      var failNextPut = true
      var commitCalls = 0
      var presignMutationIDs: [String] = []
      var commitMutationIDs: [String] = []
      var createdTaskID: String?
      var serverVersion = 1
      var serverCommittedAttachment = false
      var syncCommittedResponse = false
      var pauseCommitStarted: CheckedContinuation<Void, Never>?
      var releaseCommit: CheckedContinuation<Void, Never>?

      func append(_ step: String) { order.append(step) }
      func recordPresignMutation(_ id: String) { presignMutationIDs.append(id) }
      func recordCommitMutation(_ id: String) { commitMutationIDs.append(id) }
      func setCreatedTaskID(_ id: String) { createdTaskID = id }
      func setServerVersion(_ v: Int) { serverVersion = v }
      func setSyncCommittedResponse(_ enabled: Bool) { syncCommittedResponse = enabled }
      func shouldSyncReturnCommitted() -> Bool { syncCommittedResponse }
      func currentServerVersion() -> Int { serverVersion }
      func shouldFailPut() -> Bool {
        if failNextPut {
          failNextPut = false
          return true
        }
        return false
      }
      func handleCommitAttempt() async -> (failAmbiguously: Bool, serverCommitted: Bool) {
        commitCalls += 1
        if commitCalls == 1 {
          pauseCommitStarted?.resume()
          pauseCommitStarted = nil
          await withCheckedContinuation { releaseCommit = $0 }
          // Server actually wrote attachment (bumped version to 2), but response was lost (503).
          serverCommittedAttachment = true
          serverVersion = 2
          return (true, true)
        }
        serverCommittedAttachment = true
        serverVersion = 2
        return (false, true)
      }
      func waitCommitStarted() async {
        if commitCalls > 0 { return }
        await withCheckedContinuation { pauseCommitStarted = $0 }
      }
      func resumeCommit() {
        releaseCommit?.resume()
        releaseCommit = nil
      }
    }

    let coordinator = Coordinator()
    let fallbackID = first
    let pngData = makeSolidPNG(width: 24, height: 24)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "pasted.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let attachmentJSON = """
    {"id":"att-new","name":"pasted.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
    """

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          await coordinator.append("sync")
          if await coordinator.shouldSyncReturnCommitted() {
            let id = await coordinator.createdTaskID ?? fallbackID
            let body = """
            {"cursor":"2","hasMore":false,"records":[
              {"id":"\(id)","kind":"task","version":2,"deletedAt":null,"value":{"title":"Buy milk","status":"notStarted","attachments":[\(attachmentJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          await coordinator.setCreatedTaskID(mutation.id.uuidString.lowercased())
          await coordinator.append(mutation.version == 0 ? "create-task" : "patch-v\(mutation.version)")
          let expectedVersion = await coordinator.currentServerVersion()
          if mutation.version != 0 && mutation.version != expectedVersion {
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let nextVersion = mutation.version + 1
          await coordinator.setServerVersion(nextVersion)
          let attachmentsField = mutation.version >= 2 ? ",\"attachments\":[\(attachmentJSON)]" : ""
          let title = mutation.value?["title"]?.text ?? "Buy milk"
          let body = """
          {"record":{"id":"\(mutation.id.uuidString.lowercased())","kind":"task","version":\(nextVersion),"deletedAt":null,"value":{"title":"\(title)","status":"notStarted"\(attachmentsField)}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          await coordinator.append("presign")
          if let data = request.httpBody,
             let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
             let mut = obj["mutationId"] as? String {
            await coordinator.recordPresignMutation(mut)
          }
          let body = """
          {"attachmentId":"att-new","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-new.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-new/commit") {
          await coordinator.append("commit")
          if let data = request.httpBody,
             let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
             let mut = obj["mutationId"] as? String {
            await coordinator.recordCommitMutation(mut)
          }
          let outcome = await coordinator.handleCommitAttempt()
          if outcome.failAmbiguously {
            return (Data(#"{"error":"temporary"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let id = await coordinator.createdTaskID ?? fallbackID
          let body = """
          {"attachment":\(attachmentJSON),"record":{"id":"\(id)","kind":"task","version":2,"deletedAt":null,"value":{"title":"Buy milk","status":"notStarted","attachments":[\(attachmentJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url") {
          XCTFail("Should read committed upload from local disk cache without requesting download-url")
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        await coordinator.append("cos-put")
        if await coordinator.shouldFailPut() {
          return (Data("COS error".utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()

    let taskID = try XCTUnwrap(store.createTask(title: "Buy milk"))
    await store.uploadPreparedImages([prepared], to: taskID)

    // 1. Failed at COS PUT -> .failed state, retryable
    let failedPut = store.attachmentUploads[taskID] ?? []
    XCTAssertEqual(failedPut.count, 1)
    if case .failed = failedPut[0].state {} else {
      XCTFail("Expected upload state to be .failed after PUT failure")
    }
    XCTAssertTrue(store.canRetryAttachmentUpload(failedPut[0].id))

    // 2. Retry succeeds on PUT, pauses in Commit while user queues a concurrent title edit;
    //    server commits attachment (v2) then returns 503 + sync offline -> edit must NOT 409-drop!
    let retryTask = Task { await store.retryAttachmentUpload(failedPut[0].id, taskID: taskID) }
    await coordinator.waitCommitStarted()
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Buy oat milk"))]))
    await coordinator.resumeCommit()
    await retryTask.value

    let failedCommit = store.attachmentUploads[taskID] ?? []
    XCTAssertEqual(failedCommit.count, 1)
    // Queued patch must still be preserved (not dropped on 409) waiting for resync
    XCTAssertEqual(store.pendingCount, 1)

    // 3. Once online, sync returns the server-committed attachment (v2), retry reconciles without re-uploading,
    //    and queued edit drains cleanly on v2 -> v3!
    await coordinator.setSyncCommittedResponse(true)
    await store.retry()
    await store.retryAttachmentUpload(failedCommit[0].id, taskID: taskID)
    XCTAssertNil(store.attachmentUploads[taskID])
    XCTAssertEqual(store.attachments(for: taskID).count, 1)
    XCTAssertEqual(store.records[taskID]?.title, "Buy oat milk")
    XCTAssertEqual(store.records[taskID]?.version, 3)

    let presignIDs = await coordinator.presignMutationIDs
    let commitIDs = await coordinator.commitMutationIDs
    XCTAssertEqual(Set(presignIDs).count, 1)
    XCTAssertEqual(Set(commitIDs).count, 1)
    XCTAssertEqual(presignIDs.first, commitIDs.first)

    // Immediate read hits local encrypted disk cache without hitting download-url
    let item = try XCTUnwrap(store.attachments(for: taskID).first)
    let cachedBytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(cachedBytes, prepared.data)
  }

  @MainActor
  func testStoreCloudAttachmentDownloadCacheDeduplicationSelfHealDeleteAndAccountSwitchRaces() async throws {
    actor Counter {
      var downloadURLCalls = 0
      var cosGetCalls = 0
      var pauseEachGet = true
      var releaseGet: CheckedContinuation<Void, Never>?
      var getStarted: CheckedContinuation<Void, Never>?

      func incDownloadURL() { downloadURLCalls += 1 }
      func setPauseEachGet(_ pause: Bool) { pauseEachGet = pause }
      func incCosGetAndPauseIfEnabled() async {
        cosGetCalls += 1
        if pauseEachGet {
          getStarted?.resume()
          getStarted = nil
          await withCheckedContinuation { releaseGet = $0 }
        }
      }
      func waitGetStarted(targetCount: Int) async {
        if cosGetCalls >= targetCount { return }
        await withCheckedContinuation { getStarted = $0 }
      }
      func resumeGet() {
        releaseGet?.resume()
        releaseGet = nil
      }
    }

    let counter = Counter()
    let firstID = first
    let taskID = UUID(uuidString: firstID)!
    let pngData = makeSolidPNG(width: 20, height: 20)
    let sha = SHA256.hash(data: pngData).map { String(format: "%02x", $0) }.joined()
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let attachmentJSON = """
    {"id":"att-cloud","name":"remote.png","contentType":"image/png","size":\(pngData.count),"sha256":"\(sha)","width":20,"height":20}
    """

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = directory.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(firstID)","kind":"task","version":1,"deletedAt":null,"value":{"title":"Remote","attachments":[\(attachmentJSON)]}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-cloud/download-url") {
          await counter.incDownloadURL()
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-cloud.png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/attachments/att-cloud") {
          let body = """
          {"record":{"id":"\(firstID)","kind":"task","version":2,"deletedAt":null,"value":{"title":"Remote","attachments":[]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        await counter.incCosGetAndPauseIfEnabled()
        return (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    let item = try XCTUnwrap(store.attachments(for: taskID).first)

    // 1. Deduplicate concurrent downloads of the same attachment
    let fetchA = Task { try await store.loadAttachmentBytes(for: item, forPreview: true) }
    await counter.waitGetStarted(targetCount: 1)
    let fetchB = Task { try await store.loadAttachmentBytes(for: item, forPreview: true) }
    await Task.yield()
    await counter.resumeGet()

    let bytesA = try await fetchA.value
    let bytesB = try await fetchB.value
    XCTAssertEqual(bytesA, pngData)
    XCTAssertEqual(bytesB, pngData)
    let urlCalls1 = await counter.downloadURLCalls
    let getCalls1 = await counter.cosGetCalls
    XCTAssertEqual(urlCalls1, 1)
    XCTAssertEqual(getCalls1, 1)

    // 2. Cached file on disk is AES-GCM encrypted (.enc) AND plaintext SHA-256 mismatch (same byte count) is rejected
    let accountHash = SHA256.hash(data: Data("user-a".utf8)).map { String(format: "%02x", $0) }.joined()
    let accountDir = attachmentsDir.appending(path: accountHash)
    let cachedFiles = try FileManager.default.contentsOfDirectory(at: accountDir, includingPropertiesForKeys: nil)
    XCTAssertEqual(cachedFiles.count, 1)
    XCTAssertEqual(cachedFiles[0].pathExtension, "enc")
    let key = try XCTUnwrap(keyStorage.loadKey(for: "user-a"))
    var tamperedPlaintext = pngData
    tamperedPlaintext[tamperedPlaintext.count - 1] ^= 0xFF
    let reencryptedTampered = try XCTUnwrap(AES.GCM.seal(tamperedPlaintext, using: key).combined)
    try reencryptedTampered.write(to: cachedFiles[0], options: .atomic)

    await counter.setPauseEachGet(false)
    let healedBytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(healedBytes, pngData)
    let getCalls2 = await counter.cosGetCalls
    XCTAssertEqual(getCalls2, 2)

    // 3. Delete vs in-flight GET race: late GET cannot restore deleted file and revokes previewer entry
    try FileManager.default.removeItem(at: cachedFiles[0])
    await counter.setPauseEachGet(true)
    let racedFetch = Task { try await store.loadAttachmentBytes(for: item, forPreview: true) }
    await counter.waitGetStarted(targetCount: 3)
    let cloud = try XCTUnwrap(item.cloudAttachment)
    let deleted = await store.deleteCloudAttachment(cloud, from: taskID)
    XCTAssertTrue(deleted)
    XCTAssertTrue(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id))
    await counter.resumeGet()
    do {
      _ = try await racedFetch.value
      XCTFail("Expected late GET for deleted attachment to fail")
    } catch is CancellationError {
      // Expected
    }
    let remainingAfterDelete = try FileManager.default.contentsOfDirectory(at: accountDir, includingPropertiesForKeys: nil)
    XCTAssertTrue(remainingAfterDelete.isEmpty)

    // 4. Disconnect mid-GET cancels in-flight download and wipes account attachment cache directory + key
    let directory2 = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory2) }
    let store2 = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory2,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store2.sync()
    let item2 = try XCTUnwrap(store2.attachments(for: taskID).first)
    let midDisconnectFetch = Task { try await store2.loadAttachmentBytes(for: item2, forPreview: true) }
    await counter.waitGetStarted(targetCount: 4)
    try Data("residue".utf8).write(to: accountDir.appending(path: "residue.enc"))
    store2.disconnect()
    await counter.resumeGet()
    do {
      _ = try await midDisconnectFetch.value
      XCTFail("Expected mid-disconnect GET to fail")
    } catch is CancellationError {
      // Expected
    }
    for _ in 0..<20 {
      if !FileManager.default.fileExists(atPath: accountDir.path),
         keyStorage.loadKey(for: "user-a") == nil {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: accountDir.path))
    XCTAssertNil(keyStorage.loadKey(for: "user-a"))
  }

  func testClientProductionObjectTransportBoundsAndRedirects() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubObjectURLProtocol.self]
    let client = YunleTodoClient(
      transport: { _ in throw URLError(.badURL) },
      objectSessionConfiguration: config
    )
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let targetURL = URL(string: "https://todo-attachments.yunle.fun/todo/u/att-1.png")!
    let putOpenURL = URL(string: "https://todo-attachments.yunle.fun/todo/u/put-open.png")!
    let get403OpenURL = URL(string: "https://todo-attachments.yunle.fun/todo/u/get-403-open.png")!
    let get413OpenURL = URL(string: "https://todo-attachments.yunle.fun/todo/u/get-413-open.png")!
    defer {
      StubObjectURLProtocol.handler.withLock { $0 = nil }
      StubObjectURLProtocol.resetStopTracking()
    }

    // 1. PUT receiving an open un-ended response stream returns on headers and explicitly cancels the stream task.
    StubObjectURLProtocol.resetStopTracking()
    StubObjectURLProtocol.handler.withLock { handler in
      handler = { request in
        XCTAssertEqual(request.httpMethod, "PUT")
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "text/plain", "Content-Length": "1048576"]
        )!
        return .openStreamWaitingCancel(response, Data(repeating: 0x41, count: 1024))
      }
    }
    try await client.uploadObject(
      to: putOpenURL,
      headers: ["Content-Type": "image/png"],
      contentType: "image/png",
      expiresAt: futureExpiry,
      data: makeSolidPNG(width: 8, height: 8)
    )
    let putStopped = await StubObjectURLProtocol.waitForStopLoading(path: putOpenURL.path, timeoutSeconds: 1.0)
    XCTAssertTrue(putStopped)

    // 2. PUT receiving real HTTP 302 redirect callback is aborted by TodoRedirectPolicy without contacting evil.example.
    let evilURL = URL(string: "https://evil.example/steal")!
    let requestedHosts = Mutex<[String]>([])
    StubObjectURLProtocol.handler.withLock { handler in
      handler = { request in
        requestedHosts.withLock { $0.append(request.url?.host ?? "") }
        if request.url?.host == "evil.example" {
          let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
          return .reply(ok, Data("leaked".utf8))
        }
        let redirect = HTTPURLResponse(
          url: request.url!,
          statusCode: 302,
          httpVersion: "HTTP/1.1",
          headerFields: ["Location": evilURL.absoluteString, "Content-Type": "text/plain"]
        )!
        return .redirect(redirect, evilURL)
      }
    }
    do {
      try await client.uploadObject(
        to: targetURL,
        headers: ["Content-Type": "image/png"],
        contentType: "image/png",
        expiresAt: futureExpiry,
        data: makeSolidPNG(width: 8, height: 8)
      )
      XCTFail("Expected PUT 302 redirect to fail")
    } catch {
      // Expected redirect rejection
    }
    XCTAssertEqual(requestedHosts.withLock { $0 }, ["todo-attachments.yunle.fun"])

    // 3. GET receiving real HTTP 302 redirect callback is aborted without contacting evil.example.
    requestedHosts.withLock { $0.removeAll() }
    do {
      _ = try await client.downloadObject(from: targetURL, maxBytes: 1024, expiresAt: futureExpiry)
      XCTFail("Expected GET 302 redirect to fail")
    } catch {
      // Expected redirect rejection
    }
    XCTAssertEqual(requestedHosts.withLock { $0 }, ["todo-attachments.yunle.fun"])

    // 4. Streamed GET exceeding maxBytes (without Content-Length hint) throws 413.
    let oversizedGetBody = Data(repeating: 0x42, count: 2048)
    StubObjectURLProtocol.handler.withLock { handler in
      handler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Transfer-Encoding": "chunked"]
        )!
        return .reply(response, oversizedGetBody)
      }
    }
    do {
      _ = try await client.downloadObject(from: targetURL, maxBytes: 1024, expiresAt: futureExpiry)
      XCTFail("Expected oversized GET stream to throw 413")
    } catch let err as YunleTodoError {
      XCTAssertEqual(err.status, 413)
    }

    // 5. Open-stream GET returning 403 cancels stream task explicitly without waiting for EOF.
    StubObjectURLProtocol.handler.withLock { handler in
      handler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: 403,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "text/plain", "Content-Length": "1048576"]
        )!
        return .openStreamWaitingCancel(response, Data(repeating: 0x41, count: 1024))
      }
    }
    do {
      _ = try await client.downloadObject(from: get403OpenURL, maxBytes: 1024, expiresAt: futureExpiry)
      XCTFail("Expected open-stream GET 403 to fail")
    } catch let err as YunleTodoError {
      XCTAssertEqual(err.status, 403)
    }
    let get403Stopped = await StubObjectURLProtocol.waitForStopLoading(path: get403OpenURL.path, timeoutSeconds: 1.0)
    XCTAssertTrue(get403Stopped)

    // 6. Open-stream GET exceeding maxBytes cancels stream task immediately with 413 without EOF.
    StubObjectURLProtocol.handler.withLock { handler in
      handler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/octet-stream", "Transfer-Encoding": "chunked"]
        )!
        return .openStreamWaitingCancel(response, Data(repeating: 0x43, count: 2048))
      }
    }
    do {
      _ = try await client.downloadObject(from: get413OpenURL, maxBytes: 1024, expiresAt: futureExpiry)
      XCTFail("Expected open-stream oversized GET to throw 413")
    } catch let err as YunleTodoError {
      XCTAssertEqual(err.status, 413)
    }
    let get413Stopped = await StubObjectURLProtocol.waitForStopLoading(path: get413OpenURL.path, timeoutSeconds: 1.0)
    XCTAssertTrue(get413Stopped)
  }

  @MainActor
  func testStoreTaskDeleteDuringCommitAmbiguousDeleteAndSyncRemovalCleanup() async throws {
    actor Harness {
      var taskID: UUID = UUID()
      var serverVersion = 1
      var attachments: [[String: Any]] = []
      var deleted = false
      var syncOnline = true
      var pauseCommit = false
      var commitStarted: CheckedContinuation<Void, Never>?
      var releaseCommit: CheckedContinuation<Void, Never>?
      var failDeleteAmbiguously = false
      var deleteStillDropsOnServer = false
      var pauseGet = false
      var getCount = 0
      var getStarted: CheckedContinuation<Void, Never>?
      var releaseGets: [CheckedContinuation<Void, Never>] = []
      var deleteVersionsSent: [Int] = []
      var patchVersionsSent: [Int] = []

      func reset(taskID: UUID) {
        self.taskID = taskID
        serverVersion = 1
        attachments = []
        deleted = false
        syncOnline = true
        pauseCommit = false
        failDeleteAmbiguously = false
        deleteStillDropsOnServer = false
        pauseGet = false
        getCount = 0
        deleteVersionsSent = []
        patchVersionsSent = []
      }
      func setPauseCommit(_ v: Bool) { pauseCommit = v }
      func setSyncOnline(_ v: Bool) { syncOnline = v }
      func setAmbiguousDelete(fail: Bool, serverDeletes: Bool) {
        failDeleteAmbiguously = fail
        deleteStillDropsOnServer = serverDeletes
      }
      func setPauseGet(_ v: Bool) { pauseGet = v }
      func setRemoteState(version: Int, attachments: [[String: Any]], deleted: Bool) {
        self.serverVersion = version
        self.attachments = attachments
        self.deleted = deleted
      }
      func recordMutation(_ mutation: YunleTodoMutation) -> (status: Int, version: Int) {
        if mutation.value == nil {
          deleteVersionsSent.append(mutation.version)
        } else {
          patchVersionsSent.append(mutation.version)
        }
        if mutation.version != serverVersion {
          return (409, serverVersion)
        }
        serverVersion += 1
        if mutation.value == nil {
          deleted = true
        }
        return (200, serverVersion)
      }
      func awaitCommitIfPaused() async {
        if pauseCommit {
          pauseCommit = false
          commitStarted?.resume()
          commitStarted = nil
          await withCheckedContinuation { releaseCommit = $0 }
        }
      }
      func waitCommitStarted() async {
        await withCheckedContinuation { commitStarted = $0 }
      }
      func resumeCommit() {
        releaseCommit?.resume()
        releaseCommit = nil
      }
      func handleCommit(id: String, name: String, size: Int, sha: String, width: Int, height: Int) -> Int {
        serverVersion += 1
        attachments.append([
          "id": id,
          "name": name,
          "contentType": "image/png",
          "size": size,
          "sha256": sha,
          "width": width,
          "height": height,
        ])
        return serverVersion
      }
      func handleDelete(id: String) -> (ambiguous: Bool, deletedAtVersion: Int) {
        if failDeleteAmbiguously {
          if deleteStillDropsOnServer {
            attachments.removeAll { ($0["id"] as? String) == id }
            serverVersion += 1
          }
          return (true, serverVersion)
        }
        attachments.removeAll { ($0["id"] as? String) == id }
        serverVersion += 1
        return (false, serverVersion)
      }
      func recordGetAndPauseIfNeeded() async {
        getCount += 1
        if pauseGet {
          getStarted?.resume()
          getStarted = nil
          await withCheckedContinuation { releaseGets.append($0) }
        }
      }
      func waitGetCount(_ target: Int) async {
        if getCount >= target { return }
        await withCheckedContinuation { getStarted = $0 }
      }
      func resumeNextGet() {
        if !releaseGets.isEmpty {
          releaseGets.removeFirst().resume()
        }
      }
      func recordJSON() throws -> String {
        let deletedField = deleted ? "\"2026-12-07T00:00:00Z\"" : "null"
        let attsData = try JSONSerialization.data(withJSONObject: attachments)
        let attsString = String(decoding: attsData, as: UTF8.self)
        return """
        {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(serverVersion),"deletedAt":\(deletedField),"value":{"title":"Race Task","status":"notStarted","attachments":\(attsString)}}
        """
      }
    }

    let taskID = UUID(uuidString: first)!
    let harness = Harness()
    await harness.reset(taskID: taskID)

    let pngData = makeSolidPNG(width: 16, height: 16)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "race.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = directory.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          guard await harness.syncOnline else {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let rec = try await harness.recordJSON()
          let body = """
          {"cursor":"10","hasMore":false,"records":[\(rec)]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          let outcome = await harness.recordMutation(mutation)
          if outcome.status == 409 {
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let rec = try await harness.recordJSON()
          return (Data(#"{"record":\#(rec)}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-race","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-race.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-race/commit") {
          await harness.awaitCommitIfPaused()
          let _ = await harness.handleCommit(id: "att-race", name: prepared.filename, size: prepared.size, sha: prepared.sha256, width: prepared.width, height: prepared.height)
          let rec = try await harness.recordJSON()
          let attJSON = """
          {"id":"att-race","name":"\(prepared.filename)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
          """
          return (Data(#"{"attachment":\#(attJSON),"record":\#(rec)}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", let attID = path.components(separatedBy: "/").last {
          let outcome = await harness.handleDelete(id: attID)
          if outcome.ambiguous {
            return (Data(#"{"error":"gateway_timeout"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let rec = try await harness.recordJSON()
          return (Data(#"{"record":\#(rec)}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url"), let attID = path.split(separator: "/").dropLast().last {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/\(attID).png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        if request.httpMethod == "GET" {
          await harness.recordGetAndPauseIfNeeded()
        }
        return (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()
    XCTAssertEqual(store.records[taskID]?.version, 1)

    // 1. Delete task while commit is in flight -> commit merges v2 before queued .delete freezes version -> .delete uses v2 and task stays deleted.
    await harness.setPauseCommit(true)
    let uploadTask = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()
    store.deleteTask(taskID)
    await harness.resumeCommit()
    await uploadTask.value
    _ = await store.waitForQueueDrain()

    let deleteVersions = await harness.deleteVersionsSent
    XCTAssertEqual(deleteVersions, [2])
    XCTAssertNotNil(store.records[taskID]?.deletedAt)
    XCTAssertFalse(store.tasks.contains(where: { $0.id == taskID }))
    XCTAssertNil(store.attachmentUploads[taskID])

    // 2. Ambiguous DELETE (server bumped v3->v4 and deleted att-del, response lost 503 + sync offline) + queued patch preserves pendingQueue until retry syncs.
    let cloudDel = try XCTUnwrap(TodoCloudAttachment(json: .object([
      "id": .string("att-del"),
      "name": .string("del.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(prepared.size)),
      "sha256": .string(prepared.sha256),
    ])))
    await harness.setRemoteState(
      version: 3,
      attachments: [["id": "att-del", "name": "del.png", "contentType": "image/png", "size": prepared.size, "sha256": prepared.sha256, "width": 16, "height": 16]],
      deleted: false
    )
    await store.sync()
    XCTAssertEqual(store.attachments(for: taskID).count, 1)

    await harness.setAmbiguousDelete(fail: true, serverDeletes: true)
    await harness.setSyncOnline(false)
    let delTask = Task { await store.deleteCloudAttachment(cloudDel, from: taskID) }
    await Task.yield()
    XCTAssertTrue(store.patchTask(taskID, patch: ["importance": .set(.string("high"))]))
    let delResult1 = await delTask.value
    XCTAssertFalse(delResult1)
    XCTAssertEqual(store.pendingCount, 1) // Queued patch NOT dropped on 409!

    await harness.setSyncOnline(true)
    await store.retry()
    let patchVersions = await harness.patchVersionsSent
    XCTAssertEqual(patchVersions, [4]) // Reconciled v4 cleanly!
    XCTAssertEqual(store.pendingCount, 0)
    XCTAssertTrue(store.attachments(for: taskID).isEmpty)

    // 3. Sync removal & tombstone revokes previewer and wipes encrypted cache file.
    let diskCache = TodoAttachmentDiskCache(rootDirectory: attachmentsDir, keyStorage: keyStorage)
    await harness.setRemoteState(
      version: 6,
      attachments: [["id": "att-sync", "name": "sync.png", "contentType": "image/png", "size": prepared.size, "sha256": prepared.sha256, "width": 16, "height": 16]],
      deleted: false
    )
    await store.sync()
    let syncItem = try XCTUnwrap(store.attachments(for: taskID).first)
    let syncCloud = try XCTUnwrap(syncItem.cloudAttachment)
    _ = try await store.loadAttachmentBytes(for: syncItem, forPreview: true)
    let cachedBeforeSyncRemoval = await diskCache.readVerified(accountUID: "user-a", attachment: syncCloud)
    XCTAssertNotNil(cachedBeforeSyncRemoval)

    // Cancelled download replacement test: pause GET #1, cancel via delete, start GET #2 (paused),
    // let cancelled #1 finish & unwind completely first, then start GET #3 -> #3 must still coalesce onto #2.
    await diskCache.remove(accountUID: "user-a", attachment: syncCloud)
    await harness.setAmbiguousDelete(fail: true, serverDeletes: false)
    await harness.setPauseGet(true)
    let get1 = Task { try await store.loadAttachmentBytes(for: syncItem, forPreview: true) }
    await harness.waitGetCount(1)
    _ = await store.deleteCloudAttachment(syncCloud, from: taskID)
    let get2 = Task { try await store.loadAttachmentBytes(for: syncItem, forPreview: true) }
    await harness.waitGetCount(2)
    // Unblock #1 (cancelled) FIRST and wait for it to throw CancellationError while #2 is still in flight.
    await harness.resumeNextGet()
    do {
      _ = try await get1.value
      XCTFail("Expected cancelled get1 to throw CancellationError")
    } catch is CancellationError {
      // Expected
    }
    let cachedAfterCancelledGet1 = await diskCache.readVerified(accountUID: "user-a", attachment: syncCloud)
    XCTAssertNil(cachedAfterCancelledGet1)
    // Now start #3 while #2 is still active; if #1's defer erased #2, #3 would trigger a 3rd GET.
    await harness.setPauseGet(false)
    let get3 = Task { try await store.loadAttachmentBytes(for: syncItem, forPreview: true) }
    await Task.yield()
    await harness.resumeNextGet()
    let b2 = try await get2.value
    let b3 = try await get3.value
    XCTAssertEqual(b2, pngData)
    XCTAssertEqual(b3, pngData)
    let totalGets = await harness.getCount
    XCTAssertEqual(totalGets, 2)

    // Wait for #2's cache write if needed, then verify sync removal revokes preview & clears encrypted cache.
    await diskCache.writeVerified(pngData, accountUID: "user-a", attachment: syncCloud, expectedEpoch: diskCache.currentEpoch(for: "user-a"))
    await harness.setRemoteState(version: 8, attachments: [], deleted: false)
    await store.sync()
    XCTAssertTrue(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(syncItem.id))
    let cachedAfterSyncRemoval = await diskCache.readVerified(accountUID: "user-a", attachment: syncCloud)
    XCTAssertNil(cachedAfterSyncRemoval)

    // Tombstone task removal also revokes preview & clears encrypted disk cache.
    let task2ID = UUID()
    let tombCloud = try XCTUnwrap(TodoCloudAttachment(json: .object([
      "id": .string("att-tomb"),
      "name": .string("tomb.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(prepared.size)),
      "sha256": .string(prepared.sha256),
    ])))
    let tombItem = TodoAttachmentItem(taskID: task2ID, cloud: tombCloud)
    await diskCache.writeVerified(pngData, accountUID: "user-a", attachment: tombCloud, expectedEpoch: diskCache.currentEpoch(for: "user-a"))
    await harness.reset(taskID: task2ID)
    await harness.setRemoteState(
      version: 1,
      attachments: [["id": "att-tomb", "name": "tomb.png", "contentType": "image/png", "size": prepared.size, "sha256": prepared.sha256, "width": 16, "height": 16]],
      deleted: false
    )
    await store.sync()
    await harness.setRemoteState(version: 2, attachments: [], deleted: true)
    await store.sync()
    XCTAssertTrue(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(tombItem.id))
    let cachedAfterTombstone = await diskCache.readVerified(accountUID: "user-a", attachment: tombCloud)
    XCTAssertNil(cachedAfterTombstone)
  }

  @MainActor
  func testStoreRetryIdenticalBytesTwoFilenamesFullTaskCommitAndPayloadBudget() async throws {
    actor State {
      var presignSeq = 0
      var failNextPresign = false
      var failNextCommit = false
      var serverCommitsEvenOnCommitError = false
      var failNextSync = false
      var serverVersion = 1
      var attachmentsJSON: [String] = []
      func nextID() -> (fail: Bool, id: String) {
        if failNextPresign {
          failNextPresign = false
          return (true, "")
        }
        presignSeq += 1
        return (false, "att-\(presignSeq)")
      }
      func setFailNextPresign(_ v: Bool) { failNextPresign = v }
      func setFailNextSync(_ v: Bool) { failNextSync = v }
      func consumeSyncFailure() -> Bool {
        let out = failNextSync
        failNextSync = false
        return out
      }
      func setFailNextCommit(_ v: Bool, serverCommits: Bool) {
        failNextCommit = v
        serverCommitsEvenOnCommitError = serverCommits
      }
      func consumeCommitFailure() -> (fail: Bool, serverCommits: Bool) {
        let out = (failNextCommit, serverCommitsEvenOnCommitError)
        failNextCommit = false
        serverCommitsEvenOnCommitError = false
        return out
      }
      func setAttachments(_ list: [String], version: Int) {
        attachmentsJSON = list
        serverVersion = version
      }
      func appendAttachment(_ itemJSON: String) {
        attachmentsJSON.append(itemJSON)
        serverVersion += 1
      }
      func allAttachmentsArrayJSON() -> String {
        "[\(attachmentsJSON.joined(separator: ","))]"
      }
      func version() -> Int { serverVersion }
    }

    let taskID = UUID(uuidString: first)!
    let state = State()
    let pngData = makeSolidPNG(width: 14, height: 14)
    let preparedA = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "copy-a.png")
    let preparedB = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "copy-b.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          if await state.consumeSyncFailure() {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let attsJSON = await state.allAttachmentsArrayJSON()
          let ver = await state.version()
          let body = """
          {"cursor":"\(ver)","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(ver),"deletedAt":null,"value":{"title":"Quota","attachments":\(attsJSON)}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let next = await state.nextID()
          if next.fail {
            return (Data(#"{"error":"temporary"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let body = """
          {"attachmentId":"\(next.id)","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/\(next.id).png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let attID = String(path.split(separator: "/").dropLast().last!)
          let filename = attID == "att-1" ? "copy-a.png" : (attID == "att-2" ? "copy-b.png" : "\(attID).png")
          let itemJSON = """
          {"id":"\(attID)","name":"\(filename)","contentType":"image/png","size":\(preparedA.size),"sha256":"\(preparedA.sha256)","width":\(preparedA.width),"height":\(preparedA.height)}
          """
          let failure = await state.consumeCommitFailure()
          if failure.fail {
            if failure.serverCommits {
              await state.appendAttachment(itemJSON)
            }
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          await state.appendAttachment(itemJSON)
          let attsJSON = await state.allAttachmentsArrayJSON()
          let ver = await state.version()
          let body = """
          {"attachment":\(itemJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(ver),"deletedAt":null,"value":{"title":"Quota","attachments":\(attsJSON)}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    // 1. Upload copy-a.png (att-1), then fail presign on copy-b.png (identical bytes, different filename) and retry -> must create att-2, not discard!
    await store.uploadPreparedImages([preparedA], to: taskID)
    await state.setFailNextPresign(true)
    await store.uploadPreparedImages([preparedB], to: taskID)
    let failedB = try XCTUnwrap(store.attachmentUploads[taskID]?.first)
    await store.retryAttachmentUpload(failedB.id, taskID: taskID)
    XCTAssertEqual(store.attachments(for: taskID).count, 2)
    XCTAssertNil(store.attachmentUploads[taskID])

    // 2. Failed-upload payload retention budget (>20 failed uploads evicts oldest).
    await state.setFailNextPresign(true)
    var failedIDs: [UUID] = []
    for i in 0..<22 {
      await state.setFailNextPresign(true)
      let p = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "fail-\(i).png")
      await store.uploadPreparedImages([p], to: taskID)
      if let added = store.attachmentUploads[taskID]?.last?.id {
        failedIDs.append(added)
      }
    }
    XCTAssertEqual(failedIDs.count, 22)
    XCTAssertFalse(store.canRetryAttachmentUpload(failedIDs[0]))
    XCTAssertFalse(store.canRetryAttachmentUpload(failedIDs[1]))
    XCTAssertTrue(store.canRetryAttachmentUpload(failedIDs[21]))

    // 3. 20th-attachment full-task commit reconciliation + failed rows not reserving capacity:
    //    Seed 19 server attachments, dismiss previous failed rows, fail upload-a at presign,
    //    then upload-b completes PUT + commits server-side while client sees 409; sync brings server to 20.
    //    Retrying upload-b reconciles the 20th attachment cleanly even when cloudCount == 20!
    for id in failedIDs {
      store.dismissFailedAttachmentUpload(id, taskID: taskID)
    }
    let seed19: [String] = (1...19).map { idx in
      """
      {"id":"seed-\(idx)","name":"seed-\(idx).png","contentType":"image/png","size":\(preparedA.size),"sha256":"\(preparedA.sha256)","width":\(preparedA.width),"height":\(preparedA.height)}
      """
    }
    await state.setAttachments(seed19, version: 30)
    await store.sync()
    XCTAssertEqual(store.attachments(for: taskID).count, 19)

    await state.setFailNextPresign(true)
    await store.uploadPreparedImages([preparedA], to: taskID)
    await state.setFailNextCommit(true, serverCommits: true)
    await state.setFailNextSync(true)
    await store.uploadPreparedImages([preparedB], to: taskID)

    let pendingRows = store.attachmentUploads[taskID] ?? []
    XCTAssertEqual(pendingRows.count, 2)
    let uploadRowA = pendingRows[0].id
    let uploadRowB = pendingRows[1].id

    // Sync reflects the server's 20th attachment.
    await store.sync()
    XCTAssertEqual(store.attachments(for: taskID).count, 20)

    // Retry uploadRowB (already committed 20th) -> reconciles & removes uploadRowB cleanly.
    await store.retryAttachmentUpload(uploadRowB, taskID: taskID)
    XCTAssertEqual(store.attachmentUploads[taskID]?.map(\.id), [uploadRowA])

    // Retry uploadRowA (never committed, task is full at 20) -> fails with limit exceeded.
    await store.retryAttachmentUpload(uploadRowA, taskID: taskID)
    if case .failed = store.attachmentUploads[taskID]?.first?.state {} else {
      XCTFail("Expected unpresigned retry on 20-attachment full task to fail with limit exceeded")
    }
  }

  @MainActor
  func testStoreMalformedCommitGeneric409RestartPersistenceStaleDeleteAndMultiPageSyncEviction() async throws {
    actor Coordinator {
      var taskID: UUID
      var commitMode: String = "malformed99" // malformed99 | tombstone99 | malformedSibling99 | pause409
      var syncMode: String = "v2" // v1-initial | v2 | v3 | offline | staleDelete | staleOldVersionDelete | pageSeed | multiPage
      var deleteMode: String = "malformedRaw" // malformedRaw | oldVersionEmpty
      var pauseCommitStarted: CheckedContinuation<Void, Never>?
      var releaseCommit: CheckedContinuation<Void, Never>?
      var pausePage2Started: CheckedContinuation<Void, Never>?
      var releasePage2: CheckedContinuation<Void, Never>?
      var pauseGetStarted: CheckedContinuation<Void, Never>?
      var releaseGet: CheckedContinuation<Void, Never>?
      var deleteVersionsSent: [Int] = []
      var page2Reached = false

      init(taskID: UUID) {
        self.taskID = taskID
      }

      func setModes(commit: String, sync: String, delete: String = "malformedRaw") {
        commitMode = commit
        syncMode = sync
        deleteMode = delete
      }
      func waitCommitStarted() async {
        await withCheckedContinuation { pauseCommitStarted = $0 }
      }
      func resumeCommit() {
        releaseCommit?.resume()
        releaseCommit = nil
      }
      func waitPage2Started() async {
        if page2Reached { return }
        await withCheckedContinuation { pausePage2Started = $0 }
      }
      func resumePage2() {
        releasePage2?.resume()
        releasePage2 = nil
      }
      func waitGetStarted() async {
        await withCheckedContinuation { pauseGetStarted = $0 }
      }
      func resumeGet() {
        releaseGet?.resume()
        releaseGet = nil
      }
      func handleCommit() async -> String {
        if commitMode == "pause409" {
          pauseCommitStarted?.resume()
          pauseCommitStarted = nil
          await withCheckedContinuation { releaseCommit = $0 }
          return "409"
        }
        return commitMode
      }
      func handleSyncPage2() async {
        page2Reached = true
        pausePage2Started?.resume()
        pausePage2Started = nil
        await withCheckedContinuation { releasePage2 = $0 }
      }
      func handleGet() async {
        pauseGetStarted?.resume()
        pauseGetStarted = nil
        await withCheckedContinuation { releaseGet = $0 }
      }
      func recordDeleteMutation(version: Int) {
        deleteVersionsSent.append(version)
      }
    }

    let taskID = UUID(uuidString: first)!
    let coordinator = Coordinator(taskID: taskID)
    let pngData = makeSolidPNG(width: 18, height: 18)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "check.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let goodSHA = prepared.sha256
    let wrongSHA = String(repeating: "0", count: 64)

    let attStaleJSON = """
    {"id":"att-stale","name":"stale.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(goodSHA)","width":18,"height":18}
    """
    let attPageJSON = """
    {"id":"att-page","name":"page.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(goodSHA)","width":18,"height":18}
    """

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = directory.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let query = request.url?.query ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          let mode = await coordinator.syncMode
          if mode == "offline" {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v1-initial" {
            let body = """
            {"cursor":"1","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Edge"}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v2" {
            let body = """
            {"cursor":"2","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Edge","attachments":[]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v3" {
            let body = """
            {"cursor":"3","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":3,"deletedAt":null,"value":{"title":"Edge-v3","attachments":[]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "staleDelete" {
            let body = """
            {"cursor":"5","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":5,"deletedAt":null,"value":{"title":"Edge","attachments":[\(attStaleJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "pageSeed" {
            let body = """
            {"cursor":"6","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":6,"deletedAt":null,"value":{"title":"Edge","attachments":[\(attPageJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "multiPage" {
            if query.contains("cursor=6") {
              let body = """
              {"cursor":"7","hasMore":true,"records":[
                {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":7,"deletedAt":null,"value":{"title":"Edge","attachments":[]}}]}
              """
              return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
            }
            await coordinator.handleSyncPage2()
            let body = """
            {"cursor":"8","hasMore":false,"records":[]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          await coordinator.recordDeleteMutation(version: mutation.version)
          let body = """
          {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(mutation.version + 1),"deletedAt":"2026-12-07T00:00:00Z","value":{"title":"Edge"}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-edge","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-edge.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let mode = await coordinator.handleCommit()
          if mode == "409" {
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let validAtt = """
          {"id":"att-edge","name":"check.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(goodSHA)","width":18,"height":18}
          """
          if mode == "tombstone99" {
            // Contradictory reply: valid attachment metadata, but deletedAt != nil and inflated version 99!
            let body = """
            {"attachment":\(validAtt),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":99,"deletedAt":"2026-12-07T00:00:00Z","value":{"title":"Edge","attachments":[\(validAtt)]}}}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "malformedSibling99" {
            // Contradictory reply: valid target attachment, malformed sibling in raw attachments array!
            let body = """
            {"attachment":\(validAtt),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":99,"deletedAt":null,"value":{"title":"Edge","attachments":[\(validAtt),{"id":"bad-sib","name":"x.png","sha256":"bad"}]}}}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "fractionalSibling99" {
            // Sibling attachment has fractional size 12.5 which must fail strict integer decoding.
            let body = """
            {"attachment":\(validAtt),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":99,"deletedAt":null,"value":{"title":"Edge","attachments":[\(validAtt),{"id":"frac-sib","name":"x.png","contentType":"image/png","size":12.5,"sha256":"\(goodSHA)"}]}}}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          // Malformed reply with bumped version 99 and wrong attachment SHA-256
          let badAtt = """
          {"id":"att-edge","name":"check.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(wrongSHA)","width":18,"height":18}
          """
          let body = """
          {"attachment":\(badAtt),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":99,"deletedAt":null,"value":{"title":"Edge","attachments":[\(badAtt)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/attachments/att-stale") {
          let delMode = await coordinator.deleteMode
          if delMode == "oldVersionEmpty" {
            // Stale lower-version reply (version 4 < existing version 5) claiming empty attachments.
            let body = """
            {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":4,"deletedAt":null,"value":{"title":"Edge","attachments":[]}}}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          // Reply with malformed entry carrying the target ID (would decode as absent if filtered lazily).
          let body = """
          {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":6,"deletedAt":null,"value":{"title":"Edge","attachments":[{"id":"att-stale","name":"stale.png","sha256":"bad"}]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-page.png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        if request.httpMethod == "GET" {
          await coordinator.handleGet()
        }
        return (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setModes(commit: "malformed99", sync: "v1-initial")
    await store.sync()
    XCTAssertEqual(store.records[taskID]?.version, 1)

    // 1. Contradictory tombstone / malformed-sibling / fractional-sibling / bad-sha v99 commit replies must NOT poison serverRecords; sync reconciles authoritative v2.
    for badCommitMode in ["tombstone99", "malformedSibling99", "fractionalSibling99", "malformed99"] {
      await coordinator.setModes(commit: badCommitMode, sync: "v2")
      await store.uploadPreparedImages([prepared], to: taskID)
      XCTAssertEqual(store.records[taskID]?.version, 2)
      XCTAssertNil(store.records[taskID]?.deletedAt)
      if case .failed = store.attachmentUploads[taskID]?.first?.state {} else {
        XCTFail("Expected contradictory commit reply (\(badCommitMode)) to fail without corrupting version")
      }
      if let failedID = store.attachmentUploads[taskID]?.first?.id {
        store.dismissFailedAttachmentUpload(failedID, taskID: taskID)
      }
    }

    // 2. Generic 409 on commit while deleteTask runs & sync is offline -> persisted resync flag survives restart!
    //    Advance server to v3 (distinct from cached v2) so restart MUST execute a fresh sync before draining.
    await coordinator.setModes(commit: "pause409", sync: "offline")
    let upload409 = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await coordinator.waitCommitStarted()
    store.deleteTask(taskID)
    await coordinator.resumeCommit()
    await upload409.value
    _ = await store.waitForQueueDrain()
    XCTAssertEqual(store.pendingCount, 1)
    XCTAssertTrue(store.canRetry)

    // Simulate app relaunch with fresh YunleTodoStore sharing pendingDirectory & UserDefaults.
    let restartedStore = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    restartedStore.restore()
    // Server has moved to v3 while restartedStore's local cache was only v2!
    await coordinator.setModes(commit: "malformed99", sync: "v3")
    await restartedStore.retry()
    let delVersions = await coordinator.deleteVersionsSent
    XCTAssertEqual(delVersions, [3])
    XCTAssertNotNil(restartedStore.records[taskID]?.deletedAt)

    // 3. DELETE replies with malformed target-ID entry or stale older version must fail & keep cache/preview.
    let diskCache = TodoAttachmentDiskCache(rootDirectory: attachmentsDir, keyStorage: keyStorage)
    let directory2 = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory2) }
    let store2 = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory2,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setModes(commit: "malformed99", sync: "staleDelete", delete: "malformedRaw")
    await store2.sync()
    let staleItem = try XCTUnwrap(store2.attachments(for: taskID).first)
    let staleCloud = try XCTUnwrap(staleItem.cloudAttachment)
    await diskCache.writeVerified(pngData, accountUID: "user-a", attachment: staleCloud, expectedEpoch: diskCache.currentEpoch(for: "user-a"))
    TodoAttachmentPreviewer.shared.invalidateSession()
    let malformedDelResult = await store2.deleteCloudAttachment(staleCloud, from: taskID)
    XCTAssertFalse(malformedDelResult)
    XCTAssertNotNil(store2.error)
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(staleItem.id))
    let cachedAfterMalformed = await diskCache.readVerified(accountUID: "user-a", attachment: staleCloud)
    XCTAssertNotNil(cachedAfterMalformed)

    await coordinator.setModes(commit: "malformed99", sync: "staleDelete", delete: "oldVersionEmpty")
    let staleVersionDelResult = await store2.deleteCloudAttachment(staleCloud, from: taskID)
    XCTAssertFalse(staleVersionDelResult)
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(staleItem.id))
    let cachedAfterOldVersion = await diskCache.readVerified(accountUID: "user-a", attachment: staleCloud)
    XCTAssertNotNil(cachedAfterOldVersion)

    // 4. Multi-page sync eviction: page 1 removes att-page before page 2 completes -> in-flight download fails & never recreates .enc!
    await coordinator.setModes(commit: "malformed99", sync: "pageSeed")
    await store2.sync()
    let pageItem = try XCTUnwrap(store2.attachments(for: taskID).first)
    let pageCloud = try XCTUnwrap(pageItem.cloudAttachment)
    await diskCache.remove(accountUID: "user-a", attachment: pageCloud)

    let pausedDownload = Task { try await store2.loadAttachmentBytes(for: pageItem, forPreview: true) }
    await coordinator.waitGetStarted()

    await coordinator.setModes(commit: "malformed99", sync: "multiPage")
    let multiPageSync = Task { await store2.sync() }
    await coordinator.waitPage2Started()

    // Page 1 has updated serverRecords (att-page removed), page 2 still paused -> resume download now!
    await coordinator.resumeGet()
    do {
      _ = try await pausedDownload.value
      XCTFail("Expected in-flight download evicted by page 1 of sync to fail")
    } catch is CancellationError {
      // Expected
    }
    await coordinator.resumePage2()
    _ = await multiPageSync.value
    let recreated = await diskCache.readVerified(accountUID: "user-a", attachment: pageCloud)
    XCTAssertNil(recreated)
  }

  @MainActor
  func testStoreRetryDuringMultiPageSyncAndFailedTaskDeletePreservesPreview() async throws {
    actor Coordinator {
      var taskID: UUID
      var syncPhase: String = "initial" // initial | withRetry | offline | multiPage | live
      var commitCalls = 0
      var rejectDelete409 = false
      var pausePage2Started: CheckedContinuation<Void, Never>?
      var releasePage2: CheckedContinuation<Void, Never>?
      var secondCommitStarted: CheckedContinuation<Void, Never>?
      var page2Reached = false

      init(taskID: UUID) {
        self.taskID = taskID
      }

      func setSyncPhase(_ phase: String) {
        syncPhase = phase
        page2Reached = false
      }
      func setRejectDelete409(_ val: Bool) { rejectDelete409 = val }
      func handleCommitCall() -> Int {
        commitCalls += 1
        if commitCalls >= 2 {
          secondCommitStarted?.resume()
          secondCommitStarted = nil
        }
        return commitCalls
      }
      func waitSecondCommitStarted() async {
        if commitCalls >= 2 { return }
        await withCheckedContinuation { secondCommitStarted = $0 }
      }
      func handlePage2() async {
        guard !page2Reached else { return }
        page2Reached = true
        pausePage2Started?.resume()
        pausePage2Started = nil
        await withCheckedContinuation { releasePage2 = $0 }
      }
      func waitPage2Started() async {
        if page2Reached { return }
        await withCheckedContinuation { pausePage2Started = $0 }
      }
      func resumePage2() {
        releasePage2?.resume()
        releasePage2 = nil
      }
    }

    let taskID = UUID(uuidString: first)!
    let coordinator = Coordinator(taskID: taskID)
    let pngData = makeSolidPNG(width: 14, height: 14)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "retry.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let attRetryJSON = """
    {"id":"att-retry","name":"retry.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":14,"height":14}
    """

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = directory.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let query = request.url?.query ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          let phase = await coordinator.syncPhase
          if phase == "offline" {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if phase == "initial" {
            let body = """
            {"cursor":"1","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Task"}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if phase == "withRetry" {
            let body = """
            {"cursor":"2","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Task","attachments":[\(attRetryJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if phase == "multiPage" {
            if query.contains("cursor=2") {
              let body = """
              {"cursor":"3","hasMore":true,"records":[
                {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":3,"deletedAt":null,"value":{"title":"Task","attachments":[]}}]}
              """
              return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
            }
            await coordinator.handlePage2()
            let body = """
            {"cursor":"4","hasMore":false,"records":[]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let body = """
          {"cursor":"10","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":10,"deletedAt":null,"value":{"title":"Task","attachments":[\(attRetryJSON)]}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-retry","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-retry.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-retry/commit") {
          _ = await coordinator.handleCommitCall()
          return (Data(#"{"error":"temporary"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/v1/todos/mutations"), await coordinator.rejectDelete409 {
          return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: directory,
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    // A. Upload commits server-side (off client view), sync shows att-retry, then multi-page sync evicts att-retry on page 1 while page 2 pauses.
    //    Calling retryAttachmentUpload during page 2 must NOT recreate the evicted cache file!
    await coordinator.setSyncPhase("offline")
    await store.uploadPreparedImages([prepared], to: taskID)
    let failedRowID = try XCTUnwrap(store.attachmentUploads[taskID]?.first?.id)

    await coordinator.setSyncPhase("withRetry")
    await store.sync()
    let retryCloud = try XCTUnwrap(store.attachments(for: taskID).first?.cloudAttachment)
    let diskCache = TodoAttachmentDiskCache(rootDirectory: attachmentsDir, keyStorage: keyStorage)
    await diskCache.remove(accountUID: "user-a", attachment: retryCloud)

    await coordinator.setSyncPhase("multiPage")
    let syncTask = Task { await store.sync() }
    await coordinator.waitPage2Started()
    // Page 1 removed att-retry from serverRecords while records still shows att-retry before page 2 finishes!
    // retryAttachmentUpload must NOT take the alreadyCommitted cache-write shortcut; it proceeds to commit instead.
    let retryTask = Task { await store.retryAttachmentUpload(failedRowID, taskID: taskID) }
    await coordinator.waitSecondCommitStarted()
    let cachedWhilePage2Paused = await diskCache.readVerified(accountUID: "user-a", attachment: retryCloud)
    XCTAssertNil(cachedWhilePage2Paused)
    await coordinator.resumePage2()
    _ = await syncTask.value
    await retryTask.value
    let cachedRetryAfterEviction = await diskCache.readVerified(accountUID: "user-a", attachment: retryCloud)
    XCTAssertNil(cachedRetryAfterEviction)

    // B. Failed task deletion (409 -> sync restores live task) must NOT permanently revoke previews or delete disk cache!
    await coordinator.setSyncPhase("live")
    await store.sync()
    let liveItem = try XCTUnwrap(store.attachments(for: taskID).first)
    let liveCloud = try XCTUnwrap(liveItem.cloudAttachment)
    await diskCache.writeVerified(pngData, accountUID: "user-a", attachment: liveCloud, expectedEpoch: diskCache.currentEpoch(for: "user-a"))
    TodoAttachmentPreviewer.shared.invalidateSession()

    await coordinator.setRejectDelete409(true)
    store.deleteTask(taskID)
    _ = await store.waitForQueueDrain()

    XCTAssertTrue(store.tasks.contains(where: { $0.id == taskID }))
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(liveItem.id))
    let restoredBytes = try await store.loadAttachmentBytes(for: liveItem, forPreview: true)
    XCTAssertEqual(restoredBytes, pngData)
  }

  @MainActor
  func testStoreCacheWriteFailureBackgroundSyncCancellationAndProvisionalDeleteDurability() async throws {
    actor Coordinator {
      var taskID: UUID
      var syncMode: String = "v1" // v1 | v2-with-att | malformedPage
      var commitMode: String = "ok2" // pause | ok2
      var deleteMode: String = "ok" // cancelPause | 503
      var pauseCommit = false
      var pauseCommitStarted: CheckedContinuation<Void, Never>?
      var releaseCommit: CheckedContinuation<Void, Never>?
      var commitPaused = false

      var pauseDelete = false
      var pauseDeleteStarted: CheckedContinuation<Void, Never>?
      var releaseDelete: CheckedContinuation<Void, Never>?
      var deletePaused = false

      var pauseDiskWrite = false
      var pauseDiskWriteStarted: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var releaseDiskWrite: CheckedContinuation<Void, Never>?
      var diskWritePaused = false

      var rejectMutation409 = false
      var pauseMutation409 = false
      var pauseMutation409Started: CheckedContinuation<Void, Never>?
      var releaseMutation409: CheckedContinuation<Void, Never>?
      var mutation409Paused = false
      var syncCursorsSent: [String] = []
      var capturedMutations: [YunleTodoMutation] = []
      var objectGetCount = 0

      init(taskID: UUID) {
        self.taskID = taskID
      }

      func setSyncMode(_ mode: String) { syncMode = mode }
      func setCommit(mode: String, pause: Bool) {
        commitMode = mode
        pauseCommit = pause
        commitPaused = false
      }
      func setDelete(mode: String, pause: Bool) {
        deleteMode = mode
        pauseDelete = pause
        deletePaused = false
      }
      func setPauseDiskWrite(_ pause: Bool) {
        pauseDiskWrite = pause
        diskWritePaused = false
      }
      func setRejectMutation409(_ value: Bool, pause: Bool = false) {
        rejectMutation409 = value
        pauseMutation409 = pause
        mutation409Paused = false
      }
      func waitMutation409Started() async {
        if mutation409Paused { return }
        await withCheckedContinuation { pauseMutation409Started = $0 }
      }
      func resumeMutation409() {
        pauseMutation409 = false
        releaseMutation409?.resume()
        releaseMutation409 = nil
      }
      func handleMutation409PauseIfNeeded() async {
        guard pauseMutation409 else { return }
        pauseMutation409 = false
        mutation409Paused = true
        pauseMutation409Started?.resume()
        pauseMutation409Started = nil
        await withCheckedContinuation { releaseMutation409 = $0 }
      }
      func resetObjectGetCount() { objectGetCount = 0 }
      func incrementObjectGetCount() { objectGetCount += 1 }
      func recordSyncCursor(_ cursor: String) { syncCursorsSent.append(cursor) }
      func recordMutation(_ mutation: YunleTodoMutation) { capturedMutations.append(mutation) }
      func lastMutation(for id: UUID) -> YunleTodoMutation? {
        capturedMutations.last(where: { $0.id == id })
      }

      func waitCommitStarted() async {
        if commitPaused { return }
        await withCheckedContinuation { pauseCommitStarted = $0 }
      }
      func resumeCommit() {
        pauseCommit = false
        releaseCommit?.resume()
        releaseCommit = nil
      }
      func handleCommitPauseIfNeeded() async {
        guard pauseCommit else { return }
        commitPaused = true
        pauseCommitStarted?.resume()
        pauseCommitStarted = nil
        await withCheckedContinuation { releaseCommit = $0 }
      }

      func waitDeleteStarted() async {
        if deletePaused { return }
        await withCheckedContinuation { pauseDeleteStarted = $0 }
      }
      func resumeDelete() {
        pauseDelete = false
        releaseDelete?.resume()
        releaseDelete = nil
      }
      func handleDeletePauseIfNeeded() async {
        guard pauseDelete else { return }
        deletePaused = true
        pauseDeleteStarted?.resume()
        pauseDeleteStarted = nil
        await withCheckedContinuation { releaseDelete = $0 }
      }

      @discardableResult
      func waitDiskWriteStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if diskWritePaused { return true }
        let token = UUID()
        let timeoutTask = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutDiskWriteWait(token: token)
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { continuation in
          if diskWritePaused {
            continuation.resume(returning: true)
          } else {
            pauseDiskWriteStarted = (token, continuation)
          }
        }
      }
      private func timeoutDiskWriteWait(token: UUID) {
        guard pauseDiskWriteStarted?.token == token else { return }
        let pending = pauseDiskWriteStarted
        pauseDiskWriteStarted = nil
        pending?.continuation.resume(returning: false)
      }
      func resumeDiskWrite() {
        pauseDiskWrite = false
        releaseDiskWrite?.resume()
        releaseDiskWrite = nil
      }
      func handleDiskWriteHook() async {
        guard pauseDiskWrite else { return }
        pauseDiskWrite = false
        diskWritePaused = true
        let pending = pauseDiskWriteStarted
        pauseDiskWriteStarted = nil
        pending?.continuation.resume(returning: true)
        await withCheckedContinuation { releaseDiskWrite = $0 }
      }
    }

    let taskID = UUID(uuidString: first)!
    let malformedSiblingID = UUID()
    let coordinator = Coordinator(taskID: taskID)
    let pngData = makeSolidPNG(width: 16, height: 16)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "durable.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let attDurJSON = """
    {"id":"att-dur","name":"durable.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":16,"height":16}
    """

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let query = request.url?.query ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          let cursorValue = URLComponents(string: "https://x.local?\(query)")?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          await coordinator.recordSyncCursor(cursorValue)
          let mode = await coordinator.syncMode
          if mode == "malformedPage" {
            let body = """
            {"cursor":"99","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":5,"deletedAt":null,"value":{"title":"Dur","attachments":[{"id":"att-dur","name":"durable.png","contentType":"image/png","size":12.5,"sha256":"\(prepared.sha256)"}]}},
              {"id":"\(malformedSiblingID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Healthy Sibling"}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v6-with-att" {
            let body = """
            {"cursor":"100","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":10,"deletedAt":null,"value":{"title":"Dur","attachments":[\(attDurJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v2-with-att" {
            let body = """
            {"cursor":"2","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Dur","attachments":[\(attDurJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Dur"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-dur","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-dur.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/att-dur/commit") {
          await coordinator.handleCommitPauseIfNeeded()
          let body = """
          {"attachment":\(attDurJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Dur","attachments":[\(attDurJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/attachments/att-dur") {
          await coordinator.handleDeletePauseIfNeeded()
          if Task.isCancelled {
            throw CancellationError()
          }
          return (Data(#"{"error":"temporary"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-dur.png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          if await coordinator.rejectMutation409 {
            await coordinator.handleMutation409PauseIfNeeded()
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          await coordinator.recordMutation(mutation)
          let syncMode = await coordinator.syncMode
          let attField = (mutation.id == taskID && syncMode == "malformedPage")
            ? ",\"attachments\":[{\"id\":\"att-dur\",\"name\":\"durable.png\",\"contentType\":\"image/png\",\"size\":12.5,\"sha256\":\"\(prepared.sha256)\"}]"
            : ""
          let titleVal: String = {
            if case .string(let value)? = mutation.value?["title"] { return value }
            return "Sibling Patched"
          }()
          let body = """
          {"record":{"id":"\(mutation.id.uuidString.lowercased())","kind":"task","version":\(mutation.version + 1),"deletedAt":null,"value":{"title":"\(titleVal)"\(attField)}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        if request.httpMethod == "GET" {
          await coordinator.incrementObjectGetCount()
        }
        return (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    // A. Failed cache write keeps tasksNeedingResyncBeforeDrain persisted; writable retry clears it.
    let dirA = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    let unwritableCache = dirA.appending(path: "cache-blocker")
    try Data("file".utf8).write(to: unwritableCache)
    let suiteA = UUID().uuidString
    let defaultsA = UserDefaults(suiteName: suiteA)!
    defer { try? FileManager.default.removeItem(at: dirA); defaultsA.removePersistentDomain(forName: suiteA) }

    let storeA = YunleTodoStore(
      defaults: defaultsA,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: dirA.appending(path: "pending"),
      cacheDirectory: unwritableCache,
      attachmentsDirectory: dirA.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setSyncMode("v1")
    await storeA.sync()
    await storeA.uploadPreparedImages([prepared], to: taskID)
    XCTAssertEqual(
      defaultsA.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )

    // Repair cache directory and sync: marker clears once snapshot write succeeds.
    try FileManager.default.removeItem(at: unwritableCache)
    await coordinator.setSyncMode("v2-with-att")
    await storeA.sync()
    XCTAssertNil(defaultsA.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"))

    // B & C. Background sync during in-flight commit preserves marker; cancelled DELETE keeps marker;
    //        malformed reconciliation page during DELETE throws 502 without advancing cursor or revoking preview/cache.
    let dirB = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDirB = dirB.appending(path: "attachments")
    let keyStorageB = MemoryTodoAttachmentKeyStorage()
    let diskCacheB = TodoAttachmentDiskCache(rootDirectory: attachmentsDirB, keyStorage: keyStorageB)
    let suiteB = UUID().uuidString
    let defaultsB = UserDefaults(suiteName: suiteB)!
    defer { try? FileManager.default.removeItem(at: dirB); defaultsB.removePersistentDomain(forName: suiteB) }

    let storeB = YunleTodoStore(
      defaults: defaultsB,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: dirB.appending(path: "pending"),
      attachmentsDirectory: attachmentsDirB,
      attachmentKeyStorage: keyStorageB,
      attachmentDiskCache: diskCacheB,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setSyncMode("v1")
    await storeB.sync()

    await coordinator.setCommit(mode: "ok2", pause: true)
    let uploadTaskB = Task { await storeB.uploadPreparedImages([prepared], to: taskID) }
    await coordinator.waitCommitStarted()
    // Background sync returns stale v1 while commit is in flight: must NOT clear marker!
    let bgSyncOK = await storeB.sync()
    XCTAssertTrue(bgSyncOK)
    XCTAssertEqual(
      defaultsB.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )
    await coordinator.resumeCommit()
    await uploadTaskB.value
    XCTAssertNil(defaultsB.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"))

    let itemB = try XCTUnwrap(storeB.attachments(for: taskID).first)
    let cloudB = try XCTUnwrap(itemB.cloudAttachment)

    // Cancelling in-flight DELETE retains resync marker because server state is ambiguous.
    await coordinator.setDelete(mode: "cancelPause", pause: true)
    let cancelledDeleteTask = Task { await storeB.deleteCloudAttachment(cloudB, from: taskID) }
    await coordinator.waitDeleteStarted()
    cancelledDeleteTask.cancel()
    await coordinator.resumeDelete()
    let cancelledResult = await cancelledDeleteTask.value
    XCTAssertFalse(cancelledResult)
    XCTAssertEqual(
      defaultsB.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )

    // Malformed reconciliation sync page after 503 DELETE quarantines only the invalid task record
    // while advancing the cursor, allowing unrelated sibling tasks to sync, preserving preview/cache,
    // and keeping ambiguous DELETE unconfirmed (distinct from confirmed removal).
    await coordinator.setSyncMode("v2-with-att")
    await storeB.sync()
    await diskCacheB.writeVerified(pngData, accountUID: "user-a", attachment: cloudB, expectedEpoch: diskCacheB.currentEpoch(for: "user-a"))
    TodoAttachmentPreviewer.shared.invalidateSession()
    await coordinator.setDelete(mode: "503", pause: false)
    await coordinator.setSyncMode("malformedPage")
    let failedReconcileDelete = await storeB.deleteCloudAttachment(cloudB, from: taskID)
    XCTAssertFalse(failedReconcileDelete)
    XCTAssertTrue(storeB.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertTrue(storeB.isLiveTask(malformedSiblingID))
    XCTAssertEqual(storeB.records[malformedSiblingID]?.title, "Healthy Sibling")
    XCTAssertTrue(storeB.patchTask(malformedSiblingID, patch: ["title": .set(.string("Sibling Patched"))]))
    let malformedSiblingDrained = await storeB.waitForQueueDrain()
    XCTAssertTrue(malformedSiblingDrained)
    // Normal title-only edit on the quarantined task preserves raw malformed server attachments
    // rather than re-sending synthesized display fallback attachments.
    XCTAssertTrue(storeB.patchTask(taskID, patch: ["title": .set(.string("Title Only"))]))
    let quarantinedTitleDrained = await storeB.waitForQueueDrain()
    XCTAssertTrue(quarantinedTitleDrained)
    let lastMut = await coordinator.lastMutation(for: taskID)
    let quarantinedTitleMutation = try XCTUnwrap(lastMut)
    if case .array(let mutAttachments)? = quarantinedTitleMutation.value?["attachments"],
       case .object(let firstMutAtt)? = mutAttachments.first,
       case .number(let mutSize)? = firstMutAtt["size"] {
      XCTAssertEqual(mutSize, 12.5, accuracy: 0.001)
    } else {
      XCTFail("Expected quarantined task mutation to preserve raw server attachments instead of synthesized fallback")
    }
    XCTAssertTrue(storeB.quarantinedAttachmentTaskIDs.contains(taskID))
    // Restarting from persisted snapshot preserves malformed quarantine status & display fallback.
    let restoredStoreB = YunleTodoStore(
      defaults: defaultsB,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: dirB.appending(path: "pending"),
      attachmentsDirectory: attachmentsDirB,
      attachmentKeyStorage: keyStorageB,
      attachmentDiskCache: diskCacheB,
      reminders: TodoReminderScheduler(enabled: false)
    )
    restoredStoreB.restore()
    XCTAssertTrue(restoredStoreB.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertEqual(restoredStoreB.attachments(for: taskID).map { $0.cloudAttachment?.id }, [cloudB.id])
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemB.id))
    let cacheAfterMalformedPage = await diskCacheB.readVerified(accountUID: "user-a", attachment: cloudB)
    XCTAssertEqual(cacheAfterMalformedPage, pngData)
    // Clean higher-version sync clears quarantine and confirms cursor advanced to "99".
    await coordinator.setSyncMode("v6-with-att")
    let recoveredSync = await storeB.sync()
    XCTAssertTrue(recoveredSync)
    XCTAssertFalse(storeB.quarantinedAttachmentTaskIDs.contains(taskID))
    let sentCursors = await coordinator.syncCursorsSent
    XCTAssertTrue(sentCursors.contains("2"))
    XCTAssertTrue(sentCursors.contains("99"))

    // D. Provisional deleteTask during paused disk cache write followed by 409 rejection keeps .enc cache intact.
    let dirD = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDirD = dirD.appending(path: "attachments")
    let keyStorageD = MemoryTodoAttachmentKeyStorage()
    let hookedDiskCacheD = TodoAttachmentDiskCache(
      rootDirectory: attachmentsDirD,
      keyStorage: keyStorageD,
      onBeforeWrite: {
        await coordinator.handleDiskWriteHook()
      }
    )
    let suiteD = UUID().uuidString
    let defaultsD = UserDefaults(suiteName: suiteD)!
    defer { try? FileManager.default.removeItem(at: dirD); defaultsD.removePersistentDomain(forName: suiteD) }

    let storeD = YunleTodoStore(
      defaults: defaultsD,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: dirD.appending(path: "pending"),
      attachmentsDirectory: attachmentsDirD,
      attachmentKeyStorage: keyStorageD,
      attachmentDiskCache: hookedDiskCacheD,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setSyncMode("v2-with-att")
    await storeD.sync()
    let itemD = try XCTUnwrap(storeD.attachments(for: taskID).first)
    let cloudD = try XCTUnwrap(itemD.cloudAttachment)

    await coordinator.setPauseDiskWrite(true)
    await coordinator.setRejectMutation409(true, pause: true)
    let downloadTaskD = Task { try await storeD.loadAttachmentBytes(for: itemD, forPreview: true) }
    await coordinator.waitDiskWriteStarted()
    // Provisional local deleteTask while disk cache write is paused; hold 409 response until download cancels!
    storeD.deleteTask(taskID)
    await coordinator.waitMutation409Started()
    await coordinator.resumeDiskWrite()
    do {
      _ = try await downloadTaskD.value
      XCTFail("Expected loadAttachmentBytes to throw CancellationError while task was provisionally deleted")
    } catch is CancellationError {
      // Expected while local delete is still pending before 409 completes
    }
    await coordinator.resumeMutation409()
    _ = await storeD.waitForQueueDrain()
    XCTAssertTrue(storeD.tasks.contains(where: { $0.id == taskID }))
    let cacheSurvived409 = await hookedDiskCacheD.readVerified(accountUID: "user-a", attachment: cloudD)
    XCTAssertEqual(cacheSurvived409, pngData)
    await coordinator.resetObjectGetCount()
    let cachedLoadBytes = try await storeD.loadAttachmentBytes(for: itemD, forPreview: true)
    XCTAssertEqual(cachedLoadBytes, pngData)
    let getsAfterRestore = await coordinator.objectGetCount
    XCTAssertEqual(getsAfterRestore, 0)
  }

  @MainActor
  func testStoreCycle7EdgeCasesDrainForceResyncUndoSubjectMismatchAccountSwitchNullValueAndCancelledUpload() async throws {
    actor Harness {
      var taskID: UUID
      var syncCallCount = 0
      var syncMode = "v1" // v1 | v2-with-att | recurring-v1 | recurring-v2 | nullValueLive | offline | paginated-prepub
      var pauseNextSync = false
      var pauseOnCursor: String? = nil
      var pauseSyncStarted: CheckedContinuation<Void, Never>?
      var releaseSync: CheckedContinuation<Void, Never>?
      var syncPaused = false

      var commitStatus = 200
      var commitSubject = "user-a"
      var commitThrowURLErrorCancelled = false
      var pauseCommit = false
      var pauseCommitStarted: CheckedContinuation<Void, Never>?
      var releaseCommit: CheckedContinuation<Void, Never>?
      var commitPaused = false

      var deleteStatus = 403
      var deleteSubject = "user-a"
      var pauseDeleteCount = 0
      var deletePauseEntries = 0
      var pauseDeleteStarted: CheckedContinuation<Void, Never>?
      var releaseDelete: CheckedContinuation<Void, Never>?
      var deletePaused = false

      var pauseDiskWrite = false
      var pauseDiskWriteStarted: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var releaseDiskWrite: CheckedContinuation<Void, Never>?
      var diskWritePaused = false

      var syncCursorsSent: [String] = []
      var capturedMutations: [YunleTodoMutation] = []
      var patchVersionsSent: [Int] = []
      var presignCounter = 0
      var commitVersion = 3
      var committedAttachmentsJSON: [String] = []
      var nextAttachmentName = "c7.png"
      var prepubSyncAttachmentID: String?

      init(taskID: UUID) {
        self.taskID = taskID
      }

      func setSync(mode: String, pauseNext: Bool = false, pauseOnCursor cursorMatch: String? = nil) {
        syncMode = mode
        pauseNextSync = pauseNext
        pauseOnCursor = cursorMatch
        syncPaused = false
      }
      func setCommit(status: Int = 200, subject: String = "user-a", pause: Bool = false, throwURLErrorCancelled: Bool = false) {
        commitStatus = status
        commitSubject = subject
        pauseCommit = pause
        commitThrowURLErrorCancelled = throwURLErrorCancelled
        commitPaused = false
      }
      func setDelete(status: Int = 403, subject: String = "user-a", pause: Bool = false, pauseCount: Int? = nil) {
        deleteStatus = status
        deleteSubject = subject
        pauseDeleteCount = pauseCount ?? (pause ? 1 : 0)
        deletePauseEntries = 0
        deletePaused = false
      }
      func setPauseDiskWrite(_ pause: Bool) {
        pauseDiskWrite = pause
        diskWritePaused = false
      }
      func nextPresignID() -> String {
        presignCounter += 1
        return "att-c7-up-\(presignCounter)"
      }
      func recordCommittedAttachment(json: String) -> [String] {
        committedAttachmentsJSON.append(json)
        return committedAttachmentsJSON
      }
      func currentCommittedAttachmentsJSON() -> [String] {
        committedAttachmentsJSON
      }
      func setPrepubAttachmentParams(name: String, syncAttachmentID: String?) {
        nextAttachmentName = name
        prepubSyncAttachmentID = syncAttachmentID
      }
      func currentPrepubParams() -> (name: String, syncAttachmentID: String?) {
        (nextAttachmentName, prepubSyncAttachmentID)
      }
      func bumpCommitVersion(to value: Int) {
        commitVersion = max(commitVersion, value)
      }
      func nextCommitVersion() -> Int {
        commitVersion += 1
        return commitVersion
      }
      func recordPatchVersion(_ version: Int) { patchVersionsSent.append(version) }
      func handleSyncRequest(cursor: String) async -> (mode: String, callNumber: Int) {
        syncCallCount += 1
        let num = syncCallCount
        syncCursorsSent.append(cursor)
        let shouldPause = (pauseNextSync && pauseOnCursor == nil) || (pauseOnCursor != nil && pauseOnCursor == cursor)
        if shouldPause {
          pauseNextSync = false
          pauseOnCursor = nil
          syncPaused = true
          pauseSyncStarted?.resume()
          pauseSyncStarted = nil
          await withCheckedContinuation { releaseSync = $0 }
        }
        return (syncMode, num)
      }
      func waitSyncStarted() async {
        if syncPaused { return }
        await withCheckedContinuation { pauseSyncStarted = $0 }
      }
      func resumeSync() {
        releaseSync?.resume()
        releaseSync = nil
      }

      func waitCommitStarted() async {
        if commitPaused { return }
        await withCheckedContinuation { pauseCommitStarted = $0 }
      }
      func resumeCommit() {
        pauseCommit = false
        releaseCommit?.resume()
        releaseCommit = nil
      }
      func handleCommitPauseIfNeeded() async {
        guard pauseCommit else { return }
        pauseCommit = false
        commitPaused = true
        pauseCommitStarted?.resume()
        pauseCommitStarted = nil
        await withCheckedContinuation { releaseCommit = $0 }
      }

      func waitDeleteStarted(targetEntry: Int = 1) async {
        if deletePaused && deletePauseEntries >= targetEntry { return }
        await withCheckedContinuation { pauseDeleteStarted = $0 }
      }
      func resumeDelete() {
        deletePaused = false
        releaseDelete?.resume()
        releaseDelete = nil
      }
      func handleDeletePauseIfNeeded() async {
        guard pauseDeleteCount > 0 else { return }
        pauseDeleteCount -= 1
        deletePauseEntries += 1
        deletePaused = true
        pauseDeleteStarted?.resume()
        pauseDeleteStarted = nil
        await withCheckedContinuation { releaseDelete = $0 }
      }

      @discardableResult
      func waitDiskWriteStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if diskWritePaused { return true }
        let token = UUID()
        let timeoutTask = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutDiskWriteWait(token: token)
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { continuation in
          if diskWritePaused {
            continuation.resume(returning: true)
          } else {
            pauseDiskWriteStarted = (token, continuation)
          }
        }
      }
      private func timeoutDiskWriteWait(token: UUID) {
        guard pauseDiskWriteStarted?.token == token else { return }
        let pending = pauseDiskWriteStarted
        pauseDiskWriteStarted = nil
        pending?.continuation.resume(returning: false)
      }
      func resumeDiskWrite() {
        pauseDiskWrite = false
        releaseDiskWrite?.resume()
        releaseDiskWrite = nil
      }
      func handleDiskWriteHook() async {
        guard pauseDiskWrite else { return }
        pauseDiskWrite = false
        diskWritePaused = true
        let pending = pauseDiskWriteStarted
        pauseDiskWriteStarted = nil
        pending?.continuation.resume(returning: true)
        await withCheckedContinuation { releaseDiskWrite = $0 }
      }
    }

    let taskID = UUID(uuidString: first)!
    let siblingTaskID = UUID()
    let harness = Harness(taskID: taskID)
    let pngData = makeSolidPNG(width: 12, height: 12)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "c7.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let attC7JSON = """
    {"id":"att-c7","name":"c7.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":12,"height":12}
    """

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let query = request.url?.query ?? ""
        if path.hasSuffix("/v1/todos/sync") {
          let cursorValue = URLComponents(string: "https://x.local?\(query)")?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let syncInfo = await harness.handleSyncRequest(cursor: cursorValue)
          let subjectHeader = request.value(forHTTPHeaderField: "Authorization")?.contains("tok-user-b") == true ? "user-b" : "user-a"
          if syncInfo.mode == "offline" {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "nullValueLive" {
            let body = """
            {"cursor":"99","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":9,"deletedAt":null,"value":null},
              {"id":"\(siblingTaskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Healthy Sibling"}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "v10-with-att" {
            let body = """
            {"cursor":"100","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":10,"deletedAt":null,"value":{"title":"C7","attachments":[\(attC7JSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "prepub-race" {
            let params = await harness.currentPrepubParams()
            let raceAttID = params.syncAttachmentID ?? "att-race"
            let raceAttJSON = """
            {"id":"\(raceAttID)","name":"\(params.name)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":12,"height":12}
            """
            let body = """
            {"cursor":"125","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":15,"deletedAt":null,"value":{"title":"C7","attachments":[\(attC7JSON),\(raceAttJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "paginated-existing-match" {
            if cursorValue == "205" {
              let body = """
              {"cursor":"206","hasMore":false,"records":[]}
              """
              return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
            }
            let params = await harness.currentPrepubParams()
            let raceAttID = params.syncAttachmentID ?? "att-existing"
            let raceAttJSON = """
            {"id":"\(raceAttID)","name":"\(params.name)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":12,"height":12}
            """
            let body = """
            {"cursor":"205","hasMore":true,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":25,"deletedAt":null,"value":{"title":"Concurrent","attachments":[\(attC7JSON),\(raceAttJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "paginated-prepub" {
            if cursorValue == "200" {
              let body = """
              {"cursor":"201","hasMore":false,"records":[]}
              """
              return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
            }
            let params = await harness.currentPrepubParams()
            let raceAttID = params.syncAttachmentID ?? "att-pag"
            let raceAttJSON = """
            {"id":"\(raceAttID)","name":"\(params.name)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":12,"height":12}
            """
            let body = """
            {"cursor":"200","hasMore":true,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":20,"deletedAt":null,"value":{"title":"Concurrent","attachments":[\(attC7JSON),\(raceAttJSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "recurring-v1" {
            let body = """
            {"cursor":"10","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{
                "title":"Daily C7",
                "dueDateTime":{"dateTime":"2026-12-07T00:00:00","timeZone":"UTC"},
                "recurrence":{"pattern":{"type":"daily","interval":1},"range":{"type":"noEnd","startDate":"2026-12-07","recurrenceTimeZone":"UTC"}}
              }}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "v1-then-v2" {
            let version = syncInfo.callNumber == 2 ? 1 : 2
            let body = """
            {"cursor":"\(version)","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(version),"deletedAt":null,"value":{"title":"C7-\(version)"}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "v2-with-att" {
            let body = """
            {"cursor":"12","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":6,"deletedAt":null,"value":{"title":"C7","attachments":[\(attC7JSON)]}}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          if syncInfo.mode == "tombstone" {
            let body = """
            {"cursor":"13","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":20,"deletedAt":"2026-12-07T00:00:00Z","value":null}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
          }
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"C7"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subjectHeader])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let nextID = await harness.nextPresignID()
          let body = """
          {"attachmentId":"\(nextID)","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/\(nextID).png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          await harness.handleCommitPauseIfNeeded()
          if Task.isCancelled {
            throw CancellationError()
          }
          if await harness.commitThrowURLErrorCancelled {
            throw URLError(.cancelled)
          }
          let status = await harness.commitStatus
          let subj = await harness.commitSubject
          if status != 200 {
            return (Data(#"{"error":"temp"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subj])!)
          }
          let commitAttID = path.split(separator: "/").dropLast().last.map(String.init) ?? "att-c7"
          let nextVer = await harness.nextCommitVersion()
          let attName = await harness.currentPrepubParams().name
          let commitAttJSON = """
          {"id":"\(commitAttID)","name":"\(attName)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":12,"height":12}
          """
          let cumulativeJSON = await harness.recordCommittedAttachment(json: commitAttJSON).joined(separator: ",")
          let body = """
          {"attachment":\(commitAttJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(nextVer),"deletedAt":null,"value":{"title":"C7","attachments":[\(cumulativeJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subj])!)
        }
        if request.httpMethod == "DELETE", path.hasSuffix("/attachments/att-c7") {
          await harness.handleDeletePauseIfNeeded()
          if Task.isCancelled {
            throw CancellationError()
          }
          let status = await harness.deleteStatus
          let subj = await harness.deleteSubject
          if status != 200 {
            return (Data(#"{"error":"forbidden"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subj])!)
          }
          let body = """
          {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":3,"deletedAt":null,"value":{"title":"C7","attachments":[]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": subj])!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          await harness.recordPatchVersion(mutation.version)
          let patchedTitle: String = {
            if case .string(let value)? = mutation.value?["title"] {
              return value
            }
            return "Edited"
          }()
          let existingAttachments = await harness.currentCommittedAttachmentsJSON()
          let attachmentsField = existingAttachments.isEmpty
            ? ""
            : ",\"attachments\":[\(existingAttachments.joined(separator: ","))]"
          let body = """
          {"record":{"id":"\(mutation.id.uuidString.lowercased())","kind":"task","version":\(mutation.version + 1),"deletedAt":null,"value":{"title":"\(patchedTitle)"\(attachmentsField)}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-c7.png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = dir.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let hookedDiskCache = TodoAttachmentDiskCache(
      rootDirectory: attachmentsDir,
      keyStorage: keyStorage,
      onBeforeWrite: {
        await harness.handleDiskWriteHook()
      }
    )
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: hookedDiskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )

    // 1. Drain force-resync after cancelled commit while an older background sync (returning v1) was already in flight.
    await harness.setSync(mode: "v1")
    await store.sync()
    await harness.setSync(mode: "v1-then-v2", pauseNext: true)
    let bgSyncTask = Task { await store.sync() }
    await harness.waitSyncStarted()

    await harness.setCommit(pause: true)
    let cancelledCommit = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()
    cancelledCommit.cancel()
    await harness.resumeCommit()
    await cancelledCommit.value
    // Cancelled same-session upload transitions from .uploading to retryable .failed state!
    let expectedCancelMessage = String(appLocalized: "上传已取消，可点击重试。")
    XCTAssertEqual(store.attachmentUploads[taskID]?.first?.state, .failed(expectedCancelMessage))
    let cancelledRowID = try XCTUnwrap(store.attachmentUploads[taskID]?.first?.id)

    store.patchTask(taskID, patch: ["title": .set(.string("Edited"))])
    await harness.resumeSync()
    _ = await bgSyncTask.value
    let drainedAfterCancel = await store.waitForQueueDrain()
    XCTAssertTrue(drainedAfterCancel)
    let versionsSent = await harness.patchVersionsSent
    XCTAssertEqual(versionsSent, [2])

    // Retrying the CancellationError row commits cleanly and clears the upload row.
    await store.retryAttachmentUpload(cancelledRowID, taskID: taskID)
    XCTAssertTrue((store.attachmentUploads[taskID] ?? []).isEmpty)
    XCTAssertTrue(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == "att-c7-up-1" }))

    // URLError(.cancelled) also produces the localized retryable state, and retrying commits cleanly.
    await harness.setCommit(status: 200, subject: "user-a", pause: false, throwURLErrorCancelled: true)
    await store.uploadPreparedImages([prepared], to: taskID)
    XCTAssertEqual(store.attachmentUploads[taskID]?.first?.state, .failed(expectedCancelMessage))
    let urlCancelledRowID = try XCTUnwrap(store.attachmentUploads[taskID]?.first?.id)
    await harness.setCommit(status: 200, subject: "user-a", pause: false, throwURLErrorCancelled: false)
    await store.retryAttachmentUpload(urlCancelledRowID, taskID: taskID)
    XCTAssertTrue((store.attachmentUploads[taskID] ?? []).isEmpty)
    XCTAssertTrue(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == "att-c7-up-1" }))
    XCTAssertTrue(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == "att-c7-up-2" }))

    // 2. Undo recurring completion during a FAILED drain resync must not pause the empty queue or block later edits.
    let undoDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let undoSuite = UUID().uuidString
    let undoDefaults = UserDefaults(suiteName: undoSuite)!
    defer { try? FileManager.default.removeItem(at: undoDir); undoDefaults.removePersistentDomain(forName: undoSuite) }
    let undoStore = YunleTodoStore(
      defaults: undoDefaults,
      vault: MemoryYunleAccount(account("user-a")),
      client: client,
      pendingDirectory: undoDir.appending(path: "pending"),
      attachmentsDirectory: undoDir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await harness.setSync(mode: "recurring-v1")
    await undoStore.sync()
    await harness.setCommit(pause: true)
    let prepRecCancel = Task { await undoStore.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()
    prepRecCancel.cancel()
    await harness.resumeCommit()
    await prepRecCancel.value

    await harness.setSync(mode: "offline", pauseNext: true)
    undoStore.toggleCompletion(taskID)
    await harness.waitSyncStarted()
    undoStore.undoRecurringCompletion()
    await harness.resumeSync()
    let undoDrainOK = await undoStore.waitForQueueDrain()
    XCTAssertTrue(undoDrainOK)
    XCTAssertEqual(undoStore.pendingCount, 0)
    XCTAssertFalse(undoStore.canRetry)
    XCTAssertTrue(undoStore.isLiveTask(taskID))
    await harness.setSync(mode: "tombstone")
    await undoStore.sync()
    XCTAssertFalse(undoStore.isLiveTask(taskID))

    // 3. Synthetic 403 subject_mismatch on 2xx commit/DELETE retains resync marker when sync fails.
    await harness.setSync(mode: "v2-with-att")
    await store.sync()
    await harness.setSync(mode: "offline")
    await harness.setCommit(status: 200, subject: "wrong-user", pause: false)
    await store.uploadPreparedImages([prepared], to: taskID)
    XCTAssertEqual(
      defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )
    if let failedID = store.attachmentUploads[taskID]?.first?.id {
      store.dismissFailedAttachmentUpload(failedID, taskID: taskID)
    }

    // Start DELETE subject_mismatch with a clean resync marker, and verify reconciliation sync was attempted.
    await harness.setSync(mode: "v2-with-att")
    await store.sync()
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"))

    let itemC7 = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloudC7 = try XCTUnwrap(itemC7.cloudAttachment)
    let syncCallsBeforeDelete = await harness.syncCallCount
    await harness.setSync(mode: "offline")
    await harness.setDelete(status: 200, subject: "wrong-user", pause: false)
    let delSubjectMismatch = await store.deleteCloudAttachment(cloudC7, from: taskID)
    XCTAssertFalse(delSubjectMismatch)
    let syncCallsAfterDelete = await harness.syncCallCount
    XCTAssertGreaterThan(syncCallsAfterDelete, syncCallsBeforeDelete)
    XCTAssertEqual(
      defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )

    // 4. Malformed live record (deletedAt: null, value: null) quarantines only that record without
    //    stalling unrelated sibling tasks, advancing cursor, or evicting preview/cache.
    await harness.setSync(mode: "v2-with-att")
    await store.sync()
    await hookedDiskCache.writeVerified(pngData, accountUID: "user-a", attachment: cloudC7, expectedEpoch: hookedDiskCache.currentEpoch(for: "user-a"))
    TodoAttachmentPreviewer.shared.invalidateSession()
    await harness.setSync(mode: "nullValueLive")
    let nullValueSyncOK = await store.sync()
    XCTAssertTrue(nullValueSyncOK)
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertTrue(store.isLiveTask(siblingTaskID))
    XCTAssertEqual(store.records[siblingTaskID]?.title, "Healthy Sibling")
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemC7.id))
    let cacheAfterNullValue = await hookedDiskCache.readVerified(accountUID: "user-a", attachment: cloudC7)
    XCTAssertEqual(cacheAfterNullValue, pngData)
    XCTAssertTrue(store.patchTask(siblingTaskID, patch: ["title": .set(.string("Sibling Edited"))]))
    let siblingDrained = await store.waitForQueueDrain()
    XCTAssertTrue(siblingDrained)

    // 5. Rejected overlapping DELETEs (403) keep suppression active until the last delete finishes and preserve verified .enc cache.
    await harness.setSync(mode: "v10-with-att")
    let postNullSyncOK = await store.sync()
    XCTAssertTrue(postNullSyncOK)
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))
    await hookedDiskCache.remove(accountUID: "user-a", attachment: cloudC7)
    await harness.setPauseDiskWrite(true)
    let downloadDuringDelete = Task { try await store.loadAttachmentBytes(for: itemC7, forPreview: true) }
    await harness.waitDiskWriteStarted()
    await harness.setDelete(status: 403, subject: "user-a", pauseCount: 2)
    let failingDelete1 = Task { await store.deleteCloudAttachment(cloudC7, from: taskID) }
    await harness.waitDeleteStarted(targetEntry: 1)
    let failingDelete2 = Task { await store.deleteCloudAttachment(cloudC7, from: taskID) }
    var waitedForOverlap = 0
    while store.activeDeleteCount(for: itemC7) < 2 && waitedForOverlap < 200 {
      await Task.yield()
      waitedForOverlap += 1
    }
    XCTAssertEqual(store.activeDeleteCount(for: itemC7), 2)
    XCTAssertFalse(store.canExportAttachment(itemC7))
    XCTAssertTrue(TodoAttachmentPreviewer.shared.deletingAttachmentIDs.contains(itemC7.id))
    XCTAssertFalse(TodoImageLightboxView.canCopy(
      item: itemC7,
      loadedAttachmentID: itemC7.id,
      revokedIDs: TodoAttachmentPreviewer.shared.revokedAttachmentIDs,
      deletingIDs: TodoAttachmentPreviewer.shared.deletingAttachmentIDs,
      canExport: store.canExportAttachment(itemC7)
    ))
    await harness.resumeDiskWrite()
    do {
      _ = try await downloadDuringDelete.value
      XCTFail("Expected loadAttachmentBytes to throw CancellationError while DELETE is in flight")
    } catch is CancellationError {
      // Expected presentation suppression while delete is in flight
    }
    await harness.resumeDelete()
    let rejectedDeleteResult1 = await failingDelete1.value
    XCTAssertFalse(rejectedDeleteResult1)
    await harness.waitDeleteStarted(targetEntry: 2)
    XCTAssertEqual(store.activeDeleteCount(for: itemC7), 1)
    XCTAssertFalse(store.canExportAttachment(itemC7))
    XCTAssertTrue(TodoAttachmentPreviewer.shared.deletingAttachmentIDs.contains(itemC7.id))
    do {
      _ = try await store.loadAttachmentBytes(for: itemC7, forPreview: true)
      XCTFail("Expected overlapping second DELETE to keep suppressing loadAttachmentBytes after first DELETE failed")
    } catch is CancellationError {
      // Expected while delete 2 is still in flight
    }
    await harness.resumeDelete()
    let rejectedDeleteResult2 = await failingDelete2.value
    XCTAssertFalse(rejectedDeleteResult2)
    XCTAssertEqual(store.activeDeleteCount(for: itemC7), 0)
    XCTAssertTrue(store.canExportAttachment(itemC7))
    XCTAssertFalse(TodoAttachmentPreviewer.shared.deletingAttachmentIDs.contains(itemC7.id))
    let cacheAfterRejectedDelete = await hookedDiskCache.readVerified(accountUID: "user-a", attachment: cloudC7)
    XCTAssertEqual(cacheAfterRejectedDelete, pngData)
    let restoredAfterDeletes = try await store.loadAttachmentBytes(for: itemC7, forPreview: true)
    XCTAssertEqual(restoredAfterDeletes, pngData)

    // 5b. Successful upload persists verified bytes to encrypted disk cache BEFORE publishing the new attachment,
    //     even if a concurrent sync() during commit returns a HIGHER version (making /commit reply stale)
    //     OR a concurrent patchTask() mid-write triggers rebuildEffectiveRecords(), keeping search gated until cache write finishes.
    await harness.bumpCommitVersion(to: 12)
    let nextExpectedUploadID = await harness.presignCounter + 1
    let expectedUploadedAttID = "att-c7-up-\(nextExpectedUploadID)"
    await harness.setPrepubAttachmentParams(name: "prepub-hidden.png", syncAttachmentID: expectedUploadedAttID)
    await harness.setCommit(status: 200, subject: "user-a", pause: true)
    await harness.setPauseDiskWrite(true)
    let uploadPreCacheTask = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()
    // Concurrent background sync observes version 15 with the server-side commit while /commit (returning v13) is pending.
    await harness.setSync(mode: "prepub-race")
    _ = await store.sync()
    XCTAssertFalse(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == expectedUploadedAttID }))
    XCTAssertFalse(store.attachmentNames(for: taskID).contains("prepub-hidden.png"))

    // Set offline (503) and assert failed sync BEFORE resuming stale v13 /commit:
    // verified cache write & upload completion must STILL succeed without leaving a failed upload row.
    await harness.setSync(mode: "offline")
    let offlinePreResumeOK = await store.sync()
    XCTAssertFalse(offlinePreResumeOK)
    await harness.resumeCommit()
    let prepubDiskHooked = await harness.waitDiskWriteStarted()
    if !prepubDiskHooked {
      await harness.resumeDiskWrite()
      await uploadPreCacheTask.value
      XCTFail("Expected prepub upload to reach disk write gate")
      return
    }
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Concurrent"))]))
    XCTAssertEqual(store.records[taskID]?.title, "Concurrent")
    XCTAssertFalse(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == expectedUploadedAttID }))
    XCTAssertFalse(store.attachmentNames(for: taskID).contains("prepub-hidden.png"))
    await harness.resumeDiskWrite()
    await uploadPreCacheTask.value
    XCTAssertTrue((store.attachmentUploads[taskID] ?? []).isEmpty)
    let publishedUploaded = try XCTUnwrap(
      store.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == expectedUploadedAttID })?.cloudAttachment
    )
    XCTAssertTrue(store.attachmentNames(for: taskID).contains("prepub-hidden.png"))
    XCTAssertEqual(store.records[taskID]?.title, "Concurrent")
    let cachedImmediatelyOnPublish = await hookedDiskCache.readVerified(accountUID: "user-a", attachment: publishedUploaded)
    XCTAssertEqual(cachedImmediatelyOnPublish, pngData)
    let drainedConcurrent = await store.waitForQueueDrain()
    XCTAssertTrue(drainedConcurrent)

    // 5c. Stale commit reconciled from page 1 while page 2 of a paginated sync is paused still writes
    //     verified bytes to disk cache BEFORE clearing prePublishAttachmentIDsByTask and publishing.
    await harness.bumpCommitVersion(to: 17)
    let nextPaginatedUploadID = await harness.presignCounter + 1
    let expectedPaginatedAttID = "att-c7-up-\(nextPaginatedUploadID)"
    await harness.setPrepubAttachmentParams(name: "paginated-prepub.png", syncAttachmentID: expectedPaginatedAttID)
    await harness.setCommit(status: 200, subject: "user-a", pause: true)
    await harness.setPauseDiskWrite(true)
    let uploadPaginatedTask = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()

    await harness.setSync(mode: "paginated-prepub", pauseNext: true, pauseOnCursor: "200")
    let paginatedSyncTask = Task { await store.sync() }
    await harness.waitSyncStarted()
    // Page 1 has updated serverRecords while page 2 is paused, so derived `records` lacks `expectedPaginatedAttID`.
    await harness.resumeCommit()
    let paginatedDiskHooked = await harness.waitDiskWriteStarted()
    if !paginatedDiskHooked {
      await harness.resumeSync()
      _ = await paginatedSyncTask.value
      await harness.resumeDiskWrite()
      await uploadPaginatedTask.value
      XCTFail("Expected paginated prepub upload to reach disk write gate")
      return
    }
    XCTAssertFalse(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == expectedPaginatedAttID }))
    await harness.resumeDiskWrite()
    await uploadPaginatedTask.value
    XCTAssertTrue((store.attachmentUploads[taskID] ?? []).isEmpty)
    let publishedBeforePage2 = try XCTUnwrap(
      store.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == expectedPaginatedAttID })?.cloudAttachment
    )
    let cachedBeforePage2 = await hookedDiskCache.readVerified(accountUID: "user-a", attachment: publishedBeforePage2)
    XCTAssertEqual(cachedBeforePage2, pngData)
    await harness.resumeSync()
    let paginatedSyncOK = await paginatedSyncTask.value
    XCTAssertTrue(paginatedSyncOK)

    // 5d. Retrying an upload via existingMatch while page 2 of a paginated sync completes must keep
    //     prePublishAttachmentIDsByTask active across persistVerifiedCloudAttachmentToDiskCache.
    let nextExistingUploadID = await harness.presignCounter + 1
    let expectedExistingAttID = "att-c7-up-\(nextExistingUploadID)"
    await harness.setPrepubAttachmentParams(name: "existing-match-prepub.png", syncAttachmentID: expectedExistingAttID)
    await harness.setSync(mode: "offline")
    await harness.setCommit(status: 503, subject: "user-a", pause: false)
    await store.uploadPreparedImages([prepared], to: taskID)
    let existingMatchRowID = try XCTUnwrap(store.attachmentUploads[taskID]?.first?.id)

    await harness.setSync(mode: "paginated-existing-match", pauseNext: true, pauseOnCursor: "205")
    let paginatedExistingSyncTask = Task { await store.sync() }
    await harness.waitSyncStarted()

    await harness.setPauseDiskWrite(true)
    let retryExistingTask = Task { await store.retryAttachmentUpload(existingMatchRowID, taskID: taskID) }
    let existingDiskHooked = await harness.waitDiskWriteStarted()
    if !existingDiskHooked {
      await harness.resumeSync()
      _ = await paginatedExistingSyncTask.value
      await harness.resumeDiskWrite()
      await retryExistingTask.value
      XCTFail("Expected existingMatch retry to reach disk write gate")
      return
    }

    // Finish page 2 while disk write is paused: rebuildEffectiveRecords must still hide expectedExistingAttID.
    await harness.resumeSync()
    let paginatedExistingSyncOK = await paginatedExistingSyncTask.value
    XCTAssertTrue(paginatedExistingSyncOK)
    XCTAssertFalse(store.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == expectedExistingAttID }))
    XCTAssertFalse(store.attachmentNames(for: taskID).contains("existing-match-prepub.png"))

    await harness.resumeDiskWrite()
    await retryExistingTask.value
    XCTAssertTrue((store.attachmentUploads[taskID] ?? []).isEmpty)
    let publishedExistingMatch = try XCTUnwrap(
      store.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == expectedExistingAttID })?.cloudAttachment
    )
    XCTAssertTrue(store.attachmentNames(for: taskID).contains("existing-match-prepub.png"))
    let cachedExistingMatch = await hookedDiskCache.readVerified(accountUID: "user-a", attachment: publishedExistingMatch)
    XCTAssertEqual(cachedExistingMatch, pngData)

    await harness.setPrepubAttachmentParams(name: "c7.png", syncAttachmentID: nil)

    // 6. Account switching preserves user-a's durable resync marker and blocks stale user-a reconciliation from writing user-b;
    //    disconnect() removes only the active account's marker.
    await harness.setCommit(status: 503, subject: "user-a", pause: true)
    let userAUpload = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    await harness.waitCommitStarted()
    XCTAssertEqual(
      defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )
    let userBAccount = YunleAccount(
      uid: "user-b", label: "user-b", access: "tok-user-b", refresh: "ref-b",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    store.setAccount(userBAccount, clearNotifications: true)
    await harness.resumeCommit()
    await userAUpload.value
    XCTAssertEqual(
      defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-b"))

    defaults.set([taskID.uuidString.lowercased()], forKey: "yunleTodoResyncBeforeDrain.user-b")
    store.disconnect()
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-b"))
    XCTAssertEqual(
      defaults.stringArray(forKey: "yunleTodoResyncBeforeDrain.user-a"),
      [taskID.uuidString.lowercased()]
    )
  }

  @MainActor
  func testStoreMetadataChangeDuringDownloadAndOverlappingIntakeBudget() async throws {
    let taskID = UUID()
    let pngData = makeSolidPNG(width: 10, height: 10)
    let sha = TodoImagePreparer.sha256Hex(pngData)
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))

    actor Coordinator {
      var syncMode = "v1-png"
      var pauseGet = false
      var getPaused = false
      var getStarted: CheckedContinuation<Void, Never>?
      var getRelease: CheckedContinuation<Void, Never>?
      var getCount = 0
      var deleteStatus = 200
      var deleteVersion = 8
      var deleteCallCount = 0
      var pauseDelete = false
      var deletePaused = false
      var deleteStarted: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var deleteRelease: CheckedContinuation<Void, Never>?
      var commitStatus = 200
      var serverVersion = 6
      var pauseMutation = false
      var mutationPaused = false
      var mutationStarted: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var mutationRelease: CheckedContinuation<Void, Never>?
      var mutationVersionsSent: [Int] = []
      var mutationReturnsJPEG = false
      private let oauthKey = Curve25519.Signing.PrivateKey()
      var pauseTokenRefresh = false
      var tokenRefreshPaused = false
      var tokenRefreshStarted: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var tokenRefreshRelease: CheckedContinuation<Void, Never>?

      func setSyncMode(_ mode: String) { syncMode = mode }
      func setMutationReturnsJPEG(_ value: Bool) { mutationReturnsJPEG = value }
      func setPauseTokenRefresh(_ pause: Bool) {
        pauseTokenRefresh = pause
        tokenRefreshPaused = false
      }
      @discardableResult
      func waitTokenRefreshStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if tokenRefreshPaused { return true }
        let token = UUID()
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutTokenRefreshWait(token: token)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if tokenRefreshPaused {
            continuation.resume(returning: true)
          } else {
            tokenRefreshStarted = (token, continuation)
          }
        }
      }
      private func timeoutTokenRefreshWait(token: UUID) {
        guard tokenRefreshStarted?.token == token else { return }
        let pending = tokenRefreshStarted
        tokenRefreshStarted = nil
        pending?.continuation.resume(returning: false)
      }
      func resumeTokenRefresh() {
        tokenRefreshRelease?.resume()
        tokenRefreshRelease = nil
      }
      private func url64(_ data: Data) -> String {
        data.base64EncodedString()
          .replacingOccurrences(of: "+", with: "-")
          .replacingOccurrences(of: "/", with: "_")
          .replacingOccurrences(of: "=", with: "")
      }
      func jwksData() throws -> Data {
        let jwks: [String: Any] = [
          "keys": [[
            "kid": "meta-test",
            "kty": "OKP",
            "crv": "Ed25519",
            "alg": "EdDSA",
            "x": url64(oauthKey.publicKey.rawRepresentation),
          ]]
        ]
        return try JSONSerialization.data(withJSONObject: jwks)
      }
      func handleTokenRefresh() async throws -> Data {
        if pauseTokenRefresh {
          pauseTokenRefresh = false
          tokenRefreshPaused = true
          let pending = tokenRefreshStarted
          tokenRefreshStarted = nil
          pending?.continuation.resume(returning: true)
          await withCheckedContinuation { tokenRefreshRelease = $0 }
        }
        let header = ["kid": "meta-test", "alg": "EdDSA", "typ": "at+jwt"]
        let now = Int(Date().timeIntervalSince1970)
        let claims: [String: Any] = [
          "iss": YunleTodoOAuth.issuer,
          "iat": now,
          "exp": now + 3600,
          "sub": "user-a",
          "aud": YunleTodoOAuth.resource,
          "azp": YunleTodoOAuth.clientID,
          "client_id": YunleTodoOAuth.clientID,
          "scope": "todos:read todos:write",
        ]
        let input = try url64(JSONSerialization.data(withJSONObject: header))
          + "."
          + url64(JSONSerialization.data(withJSONObject: claims))
        let sig = try url64(oauthKey.signature(for: Data(input.utf8)))
        let payload: [String: Any] = [
          "access_token": input + "." + sig,
          "refresh_token": "ref-a-rotated",
          "token_type": "Bearer",
          "expires_in": 3600,
        ]
        return try JSONSerialization.data(withJSONObject: payload)
      }
      func setDelete(status: Int, version: Int = 8, pause: Bool) {
        deleteStatus = status
        deleteVersion = version
        pauseDelete = pause
        deletePaused = false
      }
      func handleDelete() async -> (status: Int, version: Int) {
        deleteCallCount += 1
        if pauseDelete {
          pauseDelete = false
          deletePaused = true
          let pending = deleteStarted
          deleteStarted = nil
          pending?.continuation.resume(returning: true)
          await withCheckedContinuation { deleteRelease = $0 }
        }
        return (deleteStatus, deleteVersion)
      }
      @discardableResult
      func waitDeleteStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if deletePaused { return true }
        let token = UUID()
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutDeleteWait(token: token)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if deletePaused {
            continuation.resume(returning: true)
          } else {
            deleteStarted = (token, continuation)
          }
        }
      }
      private func timeoutDeleteWait(token: UUID) {
        guard deleteStarted?.token == token else { return }
        let pending = deleteStarted
        deleteStarted = nil
        pending?.continuation.resume(returning: false)
      }
      func resumeDelete() {
        deleteRelease?.resume()
        deleteRelease = nil
      }
      func setCommitStatus(_ status: Int) { commitStatus = status }
      func setServerVersion(_ version: Int) { serverVersion = version }
      func setPauseMutation(_ pause: Bool) {
        pauseMutation = pause
        mutationPaused = false
      }
      func handleMutation(_ version: Int) async -> (expected: Int, match: Bool) {
        mutationVersionsSent.append(version)
        if pauseMutation {
          pauseMutation = false
          mutationPaused = true
          let pending = mutationStarted
          mutationStarted = nil
          pending?.continuation.resume(returning: true)
          await withCheckedContinuation { mutationRelease = $0 }
        }
        let expected = serverVersion
        if version == expected {
          serverVersion += 1
          return (expected, true)
        }
        return (expected, false)
      }
      @discardableResult
      func waitMutationStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if mutationPaused { return true }
        let token = UUID()
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutMutationWait(token: token)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if mutationPaused {
            continuation.resume(returning: true)
          } else {
            mutationStarted = (token, continuation)
          }
        }
      }
      private func timeoutMutationWait(token: UUID) {
        guard mutationStarted?.token == token else { return }
        let pending = mutationStarted
        mutationStarted = nil
        pending?.continuation.resume(returning: false)
      }
      func resumeMutation() {
        mutationRelease?.resume()
        mutationRelease = nil
      }
      func setPauseGet(_ pause: Bool) {
        pauseGet = pause
        getPaused = false
      }
      func handleObjectGet() async {
        getCount += 1
        guard pauseGet else { return }
        pauseGet = false
        getPaused = true
        getStarted?.resume()
        getStarted = nil
        await withCheckedContinuation { getRelease = $0 }
      }
      func waitGetStarted() async {
        if getPaused { return }
        await withCheckedContinuation { getStarted = $0 }
      }
      func resumeGet() {
        getRelease?.resume()
        getRelease = nil
      }
    }

    final class MutableVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    let coordinator = Coordinator()
    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        if path == "/api/auth/oauth2/token" {
          let body = try await coordinator.handleTokenRefresh()
          return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if path == "/api/auth/jwks" {
          let body = try await coordinator.jwksData()
          return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if path.hasSuffix("/v1/todos/sync") {
          let mode = await coordinator.syncMode
          if mode == "offline" {
            return (Data(#"{"error":"offline"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v8-in-flight-null" {
            let body = """
            {"cursor":"8","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":8,"deletedAt":null,"value":null}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v9-null" {
            let body = """
            {"cursor":"9","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":9,"deletedAt":null,"value":null}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v14-null" {
            let body = """
            {"cursor":"14","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":15,"deletedAt":null,"value":null}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          if mode == "v15-null" {
            let body = """
            {"cursor":"17","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":17,"deletedAt":null,"value":null}]}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let pngAttJSON = """
          {"id":"att-meta","name":"meta.png","contentType":"image/png","size":\(pngData.count),"sha256":"\(sha)","width":10,"height":10}
          """
          let jpegAttJSON = """
          {"id":"att-meta","name":"meta.jpg","contentType":"image/jpeg","size":\(pngData.count),"sha256":"\(sha)","width":10,"height":10}
          """
          let body: String
          switch mode {
          case "v2-jpeg":
            body = """
            {"cursor":"2","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Meta","attachments":[\(jpegAttJSON)]}}]}
            """
          case "malformedReplace":
            let badSiblingJSON = """
            {"id":"att-bad","name":"bad.png","contentType":"image/png","size":1.5,"sha256":"\(sha)"}
            """
            body = """
            {"cursor":"3","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":3,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON),\(badSiblingJSON)]}}]}
            """
          case "v4-clean":
            body = """
            {"cursor":"4","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":4,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v5-jpeg":
            body = """
            {"cursor":"5","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":5,"deletedAt":null,"value":{"title":"Meta","attachments":[\(jpegAttJSON)]}}]}
            """
          case "v6-png":
            body = """
            {"cursor":"6","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":6,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v8-in-flight-repaired":
            body = """
            {"cursor":"8","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":8,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v10-repaired":
            body = """
            {"cursor":"10","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":10,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v12-null-repaired":
            body = """
            {"cursor":"12","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":12,"deletedAt":null,"value":null}]}
            """
          case "v13-repaired":
            body = """
            {"cursor":"13","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":13,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v14-repaired":
            body = """
            {"cursor":"15","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":16,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v16-repaired":
            body = """
            {"cursor":"18","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":18,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v14-stale-nonnull":
            body = """
            {"cursor":"17","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":14,"deletedAt":null,"value":{"title":"Stale","attachments":[\(pngAttJSON)]}}]}
            """
          case "v21-meta-replaced":
            body = """
            {"cursor":"21","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":21,"deletedAt":null,"value":{"title":"Meta","attachments":[\(jpegAttJSON)]}}]}
            """
          case "v22-meta-png":
            body = """
            {"cursor":"22","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":22,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v24-meta-png":
            body = """
            {"cursor":"24","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":24,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          case "v25-meta-replaced":
            body = """
            {"cursor":"25","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":25,"deletedAt":null,"value":{"title":"Meta","attachments":[\(jpegAttJSON)]}}]}
            """
          default:
            body = """
            {"cursor":"1","hasMore":false,"records":[
              {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Meta","attachments":[\(pngAttJSON)]}}]}
            """
          }
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if request.httpMethod == "DELETE", path.contains("/attachments/") {
          let delInfo = await coordinator.handleDelete()
          if delInfo.status != 200 {
            return (Data(#"{"error":"forbidden"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: delInfo.status, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let body = """
          {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(delInfo.version),"deletedAt":null,"value":{"title":"Meta","attachments":[]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          let outcome = await coordinator.handleMutation(mutation.version)
          guard outcome.match else {
            return (Data(#"{"error":"conflict"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let titleVal: String = {
            if case .string(let v)? = mutation.value?["title"] { return v }
            return "Meta"
          }()
          let returnsJPEG = await coordinator.mutationReturnsJPEG
          let returnedAttJSON = returnsJPEG
            ? #"{"id":"att-meta","name":"meta.jpg","contentType":"image/jpeg","size":\#(pngData.count),"sha256":"\#(sha)","width":10,"height":10}"#
            : #"{"id":"att-meta","name":"meta.png","contentType":"image/png","size":\#(pngData.count),"sha256":"\#(sha)","width":10,"height":10}"#
          let body = """
          {"record":{"id":"\(mutation.id.uuidString.lowercased())","kind":"task","version":\(mutation.version + 1),"deletedAt":null,"value":{"title":"\(titleVal)","attachments":[\(returnedAttJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-retry","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-retry.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let commitStatus = await coordinator.commitStatus
          if commitStatus != 200 {
            return (Data(#"{"error":"forbidden"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: commitStatus, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
          }
          let retryAttJSON = """
          {"id":"att-retry","name":"retry.png","contentType":"image/png","size":\(pngData.count),"sha256":"\(sha)","width":10,"height":10}
          """
          let existingPngJSON = """
          {"id":"att-meta","name":"meta.png","contentType":"image/png","size":\(pngData.count),"sha256":"\(sha)","width":10,"height":10}
          """
          let body = """
          {"attachment":\(retryAttJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":20,"deletedAt":null,"value":{"title":"Meta","attachments":[\(existingPngJSON),\(retryAttJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        if path.hasSuffix("/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-meta.bin","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Yunle-Todo-Subject": "user-a"])!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        await coordinator.handleObjectGet()
        return (pngData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let storeVault = MutableVault(YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    ))
    let store = YunleTodoStore(
      defaults: defaults,
      vault: storeVault,
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )

    await coordinator.setSyncMode("v1-png")
    await store.sync()
    let itemV1 = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloudV1 = try XCTUnwrap(itemV1.cloudAttachment)

    // 1. Metadata change (contentType changed while keeping ID + SHA-256) cancels v1 worker and prevents v2 from joining it.
    await coordinator.setPauseGet(true)
    let downloadV1 = Task { try await store.loadAttachmentBytes(for: itemV1, forPreview: true) }
    await coordinator.waitGetStarted()

    await coordinator.setSyncMode("v2-jpeg")
    await store.sync()
    let itemV2 = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloudV2 = try XCTUnwrap(itemV2.cloudAttachment)
    XCTAssertNotEqual(itemV1.id, itemV2.id)
    XCTAssertNotEqual(cloudV1.verificationIdentity, cloudV2.verificationIdentity)

    await coordinator.resumeGet()
    do {
      _ = try await downloadV1.value
      XCTFail("Expected stale v1 download to cancel after sync changed attachment metadata")
    } catch is CancellationError {
      // Expected cancellation for evicted metadata variant
    }

    do {
      _ = try await store.loadAttachmentBytes(for: itemV2, forPreview: true)
      XCTFail("Expected v2 JPEG download returning PNG bytes to fail verification independently")
    } catch YunleMigrationFile.BackupError.damagedAttachment {
      // Expected independent verification failure
    }
    let totalGets = await coordinator.getCount
    XCTAssertEqual(totalGets, 2)

    // 2. Shared intake reservation limits overlapping paste count & clipboard byte budget.
    let sessionRev = store.sessionRevision
    XCTAssertEqual(store.remainingAttachmentCapacity(for: taskID), TodoCloudAttachment.maxAttachmentsPerTask - 1)
    let reservedCount = TodoCloudAttachment.maxAttachmentsPerTask - 2
    let reservedBytes = TodoImagePreparer.maxClipboardBatchBytes - pngData.count
    XCTAssertTrue(store.reserveAttachmentIntake(
      count: reservedCount,
      bytes: reservedBytes,
      for: taskID,
      expectedSessionRevision: sessionRev
    ))
    XCTAssertEqual(store.remainingAttachmentCapacity(for: taskID), 1)
    XCTAssertEqual(store.remainingClipboardByteBudget(), pngData.count)

    let overlapPB = NSPasteboard.withUniqueName()
    defer { overlapPB.releaseGlobally() }
    final class CountingProvider: NSObject, NSPasteboardItemDataProvider {
      let data: Data
      var reads = 0
      init(data: Data) { self.data = data }
      func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        reads += 1
        item.setData(data, forType: type)
      }
    }
    let overlapProvider = CountingProvider(data: pngData)
    let pbItems: [NSPasteboardItem] = (0..<3).map { _ in
      let pbItem = NSPasteboardItem()
      pbItem.setDataProvider(overlapProvider, forTypes: [.png])
      return pbItem
    }
    overlapPB.clearContents()
    XCTAssertTrue(overlapPB.writeObjects(pbItems))

    let overlapBatch = TodoImagePreparer.extractClipboardBatch(
      from: overlapPB,
      requireImageOnly: false,
      maxCount: store.remainingAttachmentCapacity(for: taskID),
      maxTotalBytes: store.remainingClipboardByteBudget()
    )
    XCTAssertEqual(overlapBatch.inputs.count, 1)
    XCTAssertTrue(overlapBatch.exceededLimit)
    XCTAssertEqual(overlapProvider.reads, 1)

    store.releaseAttachmentIntake(
      count: reservedCount,
      bytes: reservedBytes,
      for: taskID,
      expectedSessionRevision: sessionRev
    )
    XCTAssertEqual(store.remainingAttachmentCapacity(for: taskID), TodoCloudAttachment.maxAttachmentsPerTask - 1)
    XCTAssertEqual(store.remainingClipboardByteBudget(), TodoImagePreparer.maxClipboardBatchBytes)

    // 3. Partially malformed sync replacing JPEG -> PNG evicts the superseded JPEG identity
    //    AND unrevokes the restored PNG identity so thumbnail + loadAttachmentBytes recover.
    await coordinator.setSyncMode("malformedReplace")
    let malformedReplaceOK = await store.sync()
    XCTAssertTrue(malformedReplaceOK)
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertTrue(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemV2.id))
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemV1.id))
    let restoredItem = try XCTUnwrap(store.attachments(for: taskID).first)
    XCTAssertEqual(restoredItem.id, itemV1.id)
    let restoredBytes = try await store.loadAttachmentBytes(for: restoredItem, forPreview: true)
    XCTAssertEqual(restoredBytes, pngData)
    let restoredThumb = await TodoAttachmentPreviewer.shared.thumbnail(
      for: restoredItem,
      accountUID: "user-a",
      backupToken: ""
    ) {
      try await store.loadAttachmentBytes(for: restoredItem, forPreview: true)
    }
    XCTAssertNotNil(restoredThumb)

    // Clean v4 sync clears malformed quarantine before testing v5->v6 DELETE-overlap unrevocation.
    await coordinator.setSyncMode("v4-clean")
    let v4CleanOK = await store.sync()
    XCTAssertTrue(v4CleanOK)
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))

    // 4. Restoring PNG during a rejected 403 DELETE on JPEG unrevokes PNG AND advances its reload generation when the final DELETE ends.
    await coordinator.setSyncMode("v5-jpeg")
    let v5JpegOK = await store.sync()
    XCTAssertTrue(v5JpegOK)
    let cloudJpegV5 = try XCTUnwrap(store.attachments(for: taskID).first?.cloudAttachment)
    let pngGenBefore = TodoAttachmentPreviewer.shared.deleteEndGenerations[itemV1.id] ?? 0
    await coordinator.setDelete(status: 403, version: 8, pause: true)
    let overlappingDelTask = Task { await store.deleteCloudAttachment(cloudJpegV5, from: taskID) }
    await coordinator.waitDeleteStarted()
    // Restore PNG via sync while DELETE for JPEG (same attachment ID) is in flight.
    await coordinator.setSyncMode("v6-png")
    _ = await store.sync()
    await coordinator.resumeDelete()
    let rejectedOverlapDel = await overlappingDelTask.value
    XCTAssertFalse(rejectedOverlapDel)
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemV1.id))
    let pngGenAfter = TodoAttachmentPreviewer.shared.deleteEndGenerations[itemV1.id] ?? 0
    XCTAssertGreaterThan(pngGenAfter, pngGenBefore)
    XCTAssertTrue(TodoImageLightboxView.shouldReloadAfterDeleteGenerationChanged(
      currentID: itemV1.id,
      loadedAttachmentID: nil,
      oldGenerations: [itemV1.id: pngGenBefore],
      newGenerations: TodoAttachmentPreviewer.shared.deleteEndGenerations,
      revokedIDs: TodoAttachmentPreviewer.shared.revokedAttachmentIDs
    ))
    let recoveredAfterOverlapDel = try await store.loadAttachmentBytes(for: itemV1, forPreview: true)
    XCTAssertEqual(recoveredAfterOverlapDel, pngData)

    // 4b. An in-flight v7 DELETE started BEFORE v8 live-null arrived is STILL rejected by the v8 quarantine floor,
    //     preserving both the server record floor and local attachment.
    await coordinator.setDelete(status: 200, version: 7, pause: true)
    let deleteCountBeforeInFlight = await coordinator.deleteCallCount
    let inFlightBeforeNullDelete = Task { await store.deleteCloudAttachment(cloudV1, from: taskID) }
    let inFlightDelStarted = await coordinator.waitDeleteStarted()
    XCTAssertTrue(inFlightDelStarted)
    await coordinator.setSyncMode("v8-in-flight-null")
    _ = await store.sync()
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    await coordinator.resumeDelete()
    let inFlightBeforeNullOK = await inFlightBeforeNullDelete.value
    XCTAssertFalse(inFlightBeforeNullOK)
    let deleteCountAfterInFlight = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCountAfterInFlight, deleteCountBeforeInFlight + 1)
    await coordinator.setSyncMode("v8-in-flight-repaired")
    _ = await store.sync()
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))

    // 5. Frozen v6 edit colliding with v9 live-null quarantine (in-flight 409) stays queued (unfrozen)
    //    until v10 repairs the record, then re-freezes at v10 and drains cleanly without 409 drop.
    await coordinator.setServerVersion(9)
    await coordinator.setPauseMutation(true)
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Queued During Null"))]))
    let pausedMutationDrain = Task { await store.waitForQueueDrain() }
    let mut5Started = await coordinator.waitMutationStarted()
    XCTAssertTrue(mut5Started)
    // Background sync observes v9-null while v6/v8 frozen request is in flight!
    await coordinator.setSyncMode("v9-null")
    _ = await store.sync()
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    await coordinator.resumeMutation()
    let conflictDuringNull = await pausedMutationDrain.value
    XCTAssertFalse(conflictDuringNull)
    XCTAssertEqual(store.pendingCount, 1)

    // Delayed v8 DELETE while v9-null quarantine is active must NOT even hit DELETE (unconfirmed identity).
    let deleteCountWhileQuarantined = await coordinator.deleteCallCount
    await coordinator.setDelete(status: 200, version: 8, pause: false)
    let delayedDeleteOK = await store.deleteCloudAttachment(cloudV1, from: taskID)
    XCTAssertFalse(delayedDeleteOK)
    let deleteCountAfterQuarantined = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCountAfterQuarantined, deleteCountWhileQuarantined)
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertFalse(TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(itemV1.id))
    XCTAssertEqual(store.attachments(for: taskID).count, 1)

    // Subsequent drain while still quarantined must NOT send v6 or drop the edit.
    let stillPausedDuringNull = await store.waitForQueueDrain()
    XCTAssertFalse(stillPausedDuringNull)
    XCTAssertEqual(store.pendingCount, 1)

    // Server repairs record at v10: retry re-freezes at v10 (instead of replaying stale v6) and succeeds.
    await coordinator.setServerVersion(10)
    await coordinator.setSyncMode("v10-repaired")
    let repairedSyncOK = await store.sync()
    XCTAssertTrue(repairedSyncOK)
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))
    await store.retry()
    XCTAssertEqual(store.pendingCount, 0)
    XCTAssertEqual(store.records[taskID]?.title, "Queued During Null")

    // 5b. Delayed 409 after in-flight edit was unfrozen by v12-null AND already repaired by v13-repaired
    //     — even when unfreezePendingMutations's queue write failed during v12-null (pendingDir read-only):
    //     pendingInvalidatedFrozenMutationIDs preserves the invalidation, 409 handler re-attempts unfreeze after
    //     write permissions recover, and re-freezes at v13 without dropping the edit!
    let pendingDirURL = dir.appending(path: "pending", directoryHint: .isDirectory)
    let cacheDirURL = dir.appending(path: "cache", directoryHint: .isDirectory)
    let uidHash = TodoImagePreparer.sha256Hex(Data("user-a".utf8))
    let pendingFileURL = pendingDirURL.appending(path: uidHash).appendingPathExtension("json")
    try FileManager.default.createDirectory(at: pendingDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pendingDirURL.path) }

    await coordinator.setServerVersion(12)
    await coordinator.setPauseMutation(true)
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Repaired Before 409"))]))
    let repairedBefore409Drain = Task { await store.waitForQueueDrain() }
    let mut5bStarted = await coordinator.waitMutationStarted()
    XCTAssertTrue(mut5bStarted)

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: pendingDirURL.path)
    await coordinator.setSyncMode("v12-null-repaired")
    _ = await store.sync()
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    // Assert immediately after failed rewrite that pendingFileURL on disk still holds frozenRequest (v11).
    let frozenAfterFailedWriteData = try Data(contentsOf: pendingFileURL)
    let frozenAfterFailedWrite = try JSONDecoder().decode([TodoQueuedMutation].self, from: frozenAfterFailedWriteData)
    XCTAssertEqual(frozenAfterFailedWrite.count, 1)
    XCTAssertEqual(frozenAfterFailedWrite.first?.frozenRequest?.version, 11)

    await coordinator.setServerVersion(13)
    await coordinator.setSyncMode("v13-repaired")
    _ = await store.sync()
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pendingDirURL.path)

    await coordinator.resumeMutation()
    let repairedBefore409OK = await repairedBefore409Drain.value
    XCTAssertTrue(repairedBefore409OK)
    XCTAssertEqual(store.pendingCount, 0)
    XCTAssertEqual(store.records[taskID]?.title, "Repaired Before 409")
    let sentMutationVersions = await coordinator.mutationVersionsSent
    XCTAssertEqual(sentMutationVersions, [8, 10, 11, 13])

    // 5c. Process restart after unfreeze write fails AND a repaired v16 cache snapshot is saved while
    //     pendingFileURL on disk still holds stale frozen v14: durable pendingInvalidatedFrozenMutationIDs
    //     forces loadPending() to unfreeze v14 so retry() sends v16 cleanly instead of dropping on 409.
    await coordinator.setServerVersion(15)
    await coordinator.setPauseMutation(true)
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Restart After Unfreeze Write Fail"))]))
    let restartFailDrain = Task { await store.waitForQueueDrain() }
    await coordinator.waitMutationStarted()

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: pendingDirURL.path)
    await coordinator.setSyncMode("v14-null")
    _ = await store.sync()
    XCTAssertTrue(store.quarantinedAttachmentTaskIDs.contains(taskID))
    let stillFrozenForRestart = try JSONDecoder().decode([TodoQueuedMutation].self, from: Data(contentsOf: pendingFileURL))
    XCTAssertEqual(stillFrozenForRestart.first?.frozenRequest?.version, 14)

    await coordinator.setServerVersion(16)
    await coordinator.setSyncMode("v14-repaired")
    let v16CacheSaved = await store.sync()
    XCTAssertTrue(v16CacheSaved)
    XCTAssertFalse(store.quarantinedAttachmentTaskIDs.contains(taskID))

    await coordinator.resumeMutation()
    let pausedOnReadOnly409 = await restartFailDrain.value
    XCTAssertFalse(pausedOnReadOnly409)

    // Calling disconnect() while unfreeze write failed must KEEP yunleTodoInvalidatedFrozenMutations.user-a
    // because pendingFileURL is still on disk with frozenRequest v14.
    store.disconnect()
    XCTAssertNil(storeVault.account)
    XCTAssertNotNil(defaults.stringArray(forKey: "yunleTodoInvalidatedFrozenMutations.user-a"))

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pendingDirURL.path)

    let restartedAfterFailStore = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(YunleAccount(
        uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
        expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
      )),
      client: client,
      pendingDirectory: pendingDirURL,
      cacheDirectory: cacheDirURL,
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setSyncMode("offline")
    restartedAfterFailStore.restore()
    XCTAssertFalse(restartedAfterFailStore.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertEqual(restartedAfterFailStore.pendingCount, 1)
    let unfrozenByDurableMarker = try JSONDecoder().decode([TodoQueuedMutation].self, from: Data(contentsOf: pendingFileURL))
    XCTAssertNil(unfrozenByDurableMarker.first?.frozenRequest)

    await coordinator.setServerVersion(16)
    await coordinator.setSyncMode("v14-repaired")
    await restartedAfterFailStore.retry()
    XCTAssertEqual(restartedAfterFailStore.pendingCount, 0)
    XCTAssertEqual(restartedAfterFailStore.records[taskID]?.title, "Restart After Unfreeze Write Fail")
    let postRestartVersions = await coordinator.mutationVersionsSent
    XCTAssertEqual(postRestartVersions.last, 16)

    // 6. Restarting after live-null v17 with a persisted frozen v6 mutation preserves both quarantine version floor
    //    (blocking stale v14 DELETE while offline) and the queued edit (Retry pauses offline, then sends v18 after repair).
    await coordinator.setSyncMode("v15-null")
    let v15NullOK = await restartedAfterFailStore.sync()
    XCTAssertTrue(v15NullOK)

    try FileManager.default.createDirectory(at: pendingDirURL, withIntermediateDirectories: true)
    let frozenRestartMutID = UUID()
    let persistedFrozenMutation = TodoQueuedMutation(
      mutationId: frozenRestartMutID,
      recordID: taskID,
      kind: .task,
      operation: .patch(["title": .set(.string("Frozen Before Restart"))]),
      dependsOn: nil,
      frozenRequest: YunleTodoMutation(
        mutationId: frozenRestartMutID,
        id: taskID,
        kind: .task,
        version: 6,
        value: ["title": .string("Frozen Before Restart")]
      )
    )
    try JSONEncoder().encode([persistedFrozenMutation]).write(to: pendingFileURL, options: [.atomic])

    let restoredVault = MutableVault(YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    ))
    let restoredStore = YunleTodoStore(
      defaults: defaults,
      vault: restoredVault,
      client: client,
      pendingDirectory: pendingDirURL,
      cacheDirectory: cacheDirURL,
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await coordinator.setSyncMode("offline")
    restoredStore.restore()
    XCTAssertTrue(restoredStore.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertEqual(restoredStore.pendingCount, 1)
    XCTAssertEqual(restoredStore.records[taskID]?.title, "Frozen Before Restart")
    // Verify loadPending() itself unfroze and persisted frozenRequest == nil BEFORE any retry().
    let pendingDataAfterRestore = try Data(contentsOf: pendingFileURL)
    let decodedPendingAfterRestore = try JSONDecoder().decode([TodoQueuedMutation].self, from: pendingDataAfterRestore)
    XCTAssertEqual(decodedPendingAfterRestore.count, 1)
    XCTAssertNil(decodedPendingAfterRestore.first?.frozenRequest)

    let mutsBeforeOfflineRetry = await coordinator.mutationVersionsSent.count
    await restoredStore.retry()
    let mutsAfterOfflineRetry = await coordinator.mutationVersionsSent.count
    XCTAssertEqual(mutsAfterOfflineRetry, mutsBeforeOfflineRetry)
    XCTAssertEqual(restoredStore.pendingCount, 1)

    // Verify with a queue-free restored store (sharing the cached v15-null snapshot) that:
    // (a) deleting while quarantined does NOT send DELETE (current server identity is unconfirmed), and
    // (b) a stale v14 non-null sync cannot clear the restored v17 quarantine version floor.
    let restoredStoreNoQueue = YunleTodoStore(
      defaults: defaults,
      vault: MemoryYunleAccount(YunleAccount(
        uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
        expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
      )),
      client: client,
      pendingDirectory: dir.appending(path: "pending-empty"),
      cacheDirectory: cacheDirURL,
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    restoredStoreNoQueue.restore()
    XCTAssertEqual(restoredStoreNoQueue.pendingCount, 0)
    XCTAssertTrue(restoredStoreNoQueue.quarantinedAttachmentTaskIDs.contains(taskID))

    let deleteCallsBefore = await coordinator.deleteCallCount
    await coordinator.setDelete(status: 200, version: 14, pause: false)
    let quarantinedDeleteResult = await restoredStoreNoQueue.deleteCloudAttachment(cloudV1, from: taskID)
    let deleteCallsAfter = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCallsAfter, deleteCallsBefore)
    XCTAssertFalse(quarantinedDeleteResult)
    XCTAssertTrue(restoredStoreNoQueue.quarantinedAttachmentTaskIDs.contains(taskID))
    XCTAssertEqual(restoredStoreNoQueue.attachments(for: taskID).count, 1)

    await coordinator.setSyncMode("v14-stale-nonnull")
    _ = await restoredStoreNoQueue.sync()
    XCTAssertTrue(restoredStoreNoQueue.quarantinedAttachmentTaskIDs.contains(taskID))

    await coordinator.setServerVersion(18)
    await coordinator.setSyncMode("v16-repaired")
    let v16SyncOK = await restoredStore.sync()
    XCTAssertTrue(v16SyncOK)
    XCTAssertFalse(restoredStore.quarantinedAttachmentTaskIDs.contains(taskID))
    await restoredStore.retry()
    XCTAssertEqual(restoredStore.pendingCount, 0)
    XCTAssertEqual(restoredStore.records[taskID]?.title, "Frozen Before Restart")
    let finalMutationVersions = await coordinator.mutationVersionsSent
    XCTAssertEqual(finalMutationVersions.last, 18)

    // 7. Post-PUT 403 /commit retry (uploadCompleted == true, not yet committed on task) cannot steal
    //    a slot reserved by an active paste intake batch.
    await coordinator.setCommitStatus(403)
    let retryPrepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "retry.png")
    await restoredStore.uploadPreparedImages([retryPrepared], to: taskID)
    let failedRetryRowID = try XCTUnwrap(restoredStore.attachmentUploads[taskID]?.first?.id)
    let retrySessRev = restoredStore.sessionRevision
    let retryReservedSlots = TodoCloudAttachment.maxAttachmentsPerTask - 1
    XCTAssertTrue(restoredStore.reserveAttachmentIntake(
      count: retryReservedSlots,
      bytes: pngData.count,
      for: taskID,
      expectedSessionRevision: retrySessRev
    ))
    await coordinator.setCommitStatus(200)
    await restoredStore.retryAttachmentUpload(failedRetryRowID, taskID: taskID)
    XCTAssertEqual(
      restoredStore.attachmentUploads[taskID]?.first(where: { $0.id == failedRetryRowID })?.state,
      .failed(YunleTodoError(status: 409, code: "attachment_limit_exceeded").localizedDescription)
    )
    restoredStore.releaseAttachmentIntake(
      count: retryReservedSlots,
      bytes: pngData.count,
      for: taskID,
      expectedSessionRevision: retrySessRev
    )
    await restoredStore.retryAttachmentUpload(failedRetryRowID, taskID: taskID)
    XCTAssertTrue((restoredStore.attachmentUploads[taskID] ?? []).isEmpty)
    XCTAssertTrue(restoredStore.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id == "att-retry" }))

    // 8. Revalidating confirmed attachment identity prevents deleting a replacement sharing the same ID
    //    (both before calling deleteCloudAttachment and while waiting on acquireTaskSerialization).
    await coordinator.setDelete(status: 200, version: 24, pause: false)
    let deleteCountBeforeReplace = await coordinator.deleteCallCount
    await coordinator.setSyncMode("v21-meta-replaced")
    let replacedToJpegOK = await restoredStore.sync()
    XCTAssertTrue(replacedToJpegOK)
    let staleDeleteBeforeCall = await restoredStore.deleteCloudAttachment(cloudV1, from: taskID)
    XCTAssertFalse(staleDeleteBeforeCall)
    let deleteCountAfterStaleCall = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCountAfterStaleCall, deleteCountBeforeReplace)

    await coordinator.setSyncMode("v22-meta-png")
    let restoredPngForSerializeTest = await restoredStore.sync()
    XCTAssertTrue(restoredPngForSerializeTest)
    let currentPngItem = try XCTUnwrap(
      restoredStore.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == "att-meta" })
    )
    let currentPngMeta = try XCTUnwrap(currentPngItem.cloudAttachment)
    XCTAssertEqual(currentPngMeta.contentType, "image/png")

    await coordinator.setServerVersion(22)
    await coordinator.setMutationReturnsJPEG(true)
    await coordinator.setPauseMutation(true)
    XCTAssertTrue(restoredStore.patchTask(taskID, patch: ["title": .set(.string("Replaces Att While Queued"))]))
    let waitQueuedPatch = Task { await restoredStore.waitForQueueDrain() }
    let mut8Started = await coordinator.waitMutationStarted()
    XCTAssertTrue(mut8Started)

    var serializationContinuation: CheckedContinuation<Bool, Never>?
    let serializationTimeout = Task {
      try? await Task.sleep(for: .seconds(5))
      serializationContinuation?.resume(returning: false)
      serializationContinuation = nil
    }
    restoredStore.onEnterTaskSerializationWaitForTesting = { enteredTaskID in
      guard enteredTaskID == taskID, let pending = serializationContinuation else { return }
      serializationContinuation = nil
      pending.resume(returning: true)
    }
    defer {
      serializationTimeout.cancel()
      restoredStore.onEnterTaskSerializationWaitForTesting = nil
      serializationContinuation = nil
    }

    let serializedDeleteTask = Task { await restoredStore.deleteCloudAttachment(currentPngMeta, from: taskID) }
    let enteredSerialization = await withCheckedContinuation { continuation in
      if restoredStore.activeDeleteCount(for: currentPngItem) > 0 {
        continuation.resume(returning: true)
      } else {
        serializationContinuation = continuation
      }
    }
    serializationTimeout.cancel()
    restoredStore.onEnterTaskSerializationWaitForTesting = nil
    XCTAssertTrue(enteredSerialization)
    XCTAssertEqual(restoredStore.activeDeleteCount(for: currentPngItem), 1)
    await coordinator.resumeMutation()
    let patchDrainOK = await waitQueuedPatch.value
    XCTAssertTrue(patchDrainOK)
    let serializedDeleteResult = await serializedDeleteTask.value
    XCTAssertFalse(serializedDeleteResult)
    let deleteCountAfterSerializedReplace = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCountAfterSerializedReplace, deleteCountBeforeReplace)
    let remainingMetaAtt = try XCTUnwrap(
      restoredStore.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == "att-meta" })?.cloudAttachment
    )
    XCTAssertEqual(remainingMetaAtt.contentType, "image/jpeg")

    // Also verify revalidation inside `authorized` when 401 triggers a token refresh during which sync replaces att-meta.
    await coordinator.setSyncMode("v24-meta-png")
    let restoredAt24OK = await restoredStore.sync()
    XCTAssertTrue(restoredAt24OK)
    let pngMetaAt24 = try XCTUnwrap(
      restoredStore.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == "att-meta" })?.cloudAttachment
    )
    XCTAssertEqual(pngMetaAt24.contentType, "image/png")

    let deleteCountBefore401Refresh = await coordinator.deleteCallCount
    await coordinator.setDelete(status: 401, version: 25, pause: false)
    await coordinator.setPauseTokenRefresh(true)
    let delete401Task = Task { await restoredStore.deleteCloudAttachment(pngMetaAt24, from: taskID) }
    let refreshHooked = await coordinator.waitTokenRefreshStarted()
    XCTAssertTrue(refreshHooked)
    if !refreshHooked {
      await coordinator.resumeTokenRefresh()
      _ = await delete401Task.value
      return
    }
    await coordinator.setSyncMode("v25-meta-replaced")
    let replacedDuringRefreshOK = await restoredStore.sync()
    XCTAssertTrue(replacedDuringRefreshOK)
    await coordinator.resumeTokenRefresh()
    let delete401Result = await delete401Task.value
    XCTAssertFalse(delete401Result)
    XCTAssertEqual(restoredVault.account?.refresh, "ref-a-rotated")
    let deleteCountAfter401Refresh = await coordinator.deleteCallCount
    XCTAssertEqual(deleteCountAfter401Refresh, deleteCountBefore401Refresh + 1)
    let survivingMetaAfter401 = try XCTUnwrap(
      restoredStore.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == "att-meta" })?.cloudAttachment
    )
    XCTAssertEqual(survivingMetaAfter401.contentType, "image/jpeg")
  }

  @MainActor
  func testStoreCacheWriteFallbackAndAccountCleanupRetry() async throws {
    final class FlakyKeyStorage: TodoAttachmentKeyStorage, @unchecked Sendable {
      private let lock = NSLock()
      private var keys: [String: SymmetricKey] = [:]
      private var _failLoadOrCreate = false
      private var _failRemove = false
      private var _failedRemoveCounts: [String: Int] = [:]

      var failLoadOrCreate: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failLoadOrCreate }
        set { lock.lock(); defer { lock.unlock() }; _failLoadOrCreate = newValue }
      }

      var failRemove: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failRemove }
        set { lock.lock(); defer { lock.unlock() }; _failRemove = newValue }
      }

      func failedRemoveCount(for accountUID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _failedRemoveCounts[accountUID] ?? 0
      }

      func loadKey(for accountUID: String) -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return keys[accountUID]
      }

      func loadOrCreateKey(for accountUID: String) -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if _failLoadOrCreate { return nil }
        if let existing = keys[accountUID] { return existing }
        let created = SymmetricKey(size: .bits256)
        keys[accountUID] = created
        return created
      }

      @discardableResult
      func removeKey(for accountUID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _failRemove {
          _failedRemoveCounts[accountUID, default: 0] += 1
          return false
        }
        keys.removeValue(forKey: accountUID)
        return true
      }
    }

    actor Counter {
      var downloadCount = 0
      var presignCount = 0
      var syncIncludesFallbackAttachment = false
      var committedAttachmentJSONs: [String] = []
      var putBodies: [Data] = []
      var diskWriteHookCount = 0
      func incrementDownload() { downloadCount += 1 }
      func incrementDiskWriteHook() { diskWriteHookCount += 1 }
      func recordPutBody(_ data: Data) { putBodies.append(data) }
      func nextAttachmentID() -> String {
        presignCount += 1
        return "att-fb-\(presignCount)"
      }
      func setSyncIncludesFallbackAttachment(_ value: Bool) {
        syncIncludesFallbackAttachment = value
      }
      func appendCommittedAttachment(json: String) -> [String] {
        committedAttachmentJSONs.append(json)
        return committedAttachmentJSONs
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "fallback.png")
    let png2Data = makeSolidPNG(width: 10, height: 10)
    let prepared2 = try TodoImagePreparer.prepare(data: png2Data, suggestedFilename: "fallback2.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let counter = Counter()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let subject = request.value(forHTTPHeaderField: "Authorization")?.contains("tok-b") == true ? "user-b" : "user-a"
        let headers = ["Yunle-Todo-Subject": subject]
        if path.hasSuffix("/v1/todos/sync") {
          let includeAtt = await counter.syncIncludesFallbackAttachment
          let attJSON = """
          {"id":"att-fb-1","name":"fallback.png","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
          """
          let attachmentsField = includeAtt ? ",\"attachments\":[\(attJSON)]" : ""
          let version = includeAtt ? 2 : 1
          let body = """
          {"cursor":"\(version)","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":\(version),"deletedAt":null,"value":{"title":"Fallback Task"\(attachmentsField)}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/attachments/presign") {
          let attID = await counter.nextAttachmentID()
          let body = """
          {"attachmentId":"\(attID)","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/\(attID).png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let attID = path.split(separator: "/").dropLast().last.map(String.init) ?? "att-fb-1"
          let matchedPrepared = (attID == "att-fb-2") ? prepared2 : prepared
          let attJSON = """
          {"id":"\(attID)","name":"\(matchedPrepared.filename)","contentType":"image/png","size":\(matchedPrepared.size),"sha256":"\(matchedPrepared.sha256)","width":\(matchedPrepared.width),"height":\(matchedPrepared.height)}
          """
          let allAtts = await counter.appendCommittedAttachment(json: attJSON).joined(separator: ",")
          let body = """
          {"attachment":\(attJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":10,"deletedAt":null,"value":{"title":"Fallback Task","attachments":[\(allAtts)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/download-url") {
          await counter.incrementDownload()
          throw URLError(.notConnectedToInternet)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        let method = request.httpMethod ?? "GET"
        if method == "GET" {
          await counter.incrementDownload()
        } else if method == "PUT" {
          await counter.recordPutBody(request.httpBody ?? Data())
        }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = dir.appending(path: "attachments")
    let keyStorage = FlakyKeyStorage()
    let diskCache = TodoAttachmentDiskCache(
      rootDirectory: attachmentsDir,
      keyStorage: keyStorage,
      onBeforeWrite: { await counter.incrementDiskWriteHook() }
    )
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let accountA = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let accountB = YunleAccount(
      uid: "user-b", label: "user-b", access: "tok-b", refresh: "ref-b",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let vault = MemVault(accountA)
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    // 1. Keychain / disk write failure retains verified bytes in memory fallback for offline preview
    //    and opportunistically heals disk cache once key storage recovers.
    keyStorage.failLoadOrCreate = true
    await store.uploadPreparedImages([prepared], to: taskID)
    let item = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloud = try XCTUnwrap(item.cloudAttachment)

    let diskBeforeHeal = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertNil(diskBeforeHeal)
    let fallbackBytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(fallbackBytes, prepared.data)
    let downloadsAfterFallback = await counter.downloadCount
    XCTAssertEqual(downloadsAfterFallback, 0)

    keyStorage.failLoadOrCreate = false
    let healedBytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(healedBytes, prepared.data)
    let downloadsAfterHeal = await counter.downloadCount
    XCTAssertEqual(downloadsAfterHeal, 0)
    let diskAfterHeal = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertEqual(diskAfterHeal, prepared.data)

    // 1b. Self-eviction when maxBytesPerAccount is smaller than the sealed file must return false.
    let tinyDiskCache = TodoAttachmentDiskCache(
      rootDirectory: dir.appending(path: "tiny-attachments"),
      maxBytesPerAccount: 16,
      keyStorage: MemoryTodoAttachmentKeyStorage()
    )
    let tinyWriteResult = await tinyDiskCache.writeVerified(
      prepared.data,
      accountUID: "user-a",
      attachment: cloud,
      expectedEpoch: tinyDiskCache.currentEpoch(for: "user-a")
    )
    XCTAssertFalse(tinyWriteResult)
    let tinyReadResult = await tinyDiskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertNil(tinyReadResult)

    // 2. Failed account cleanup on disconnect preserves a readable encrypted file on disk; reconnecting user-a
    //    while cleanup still fails keeps the marker, bypasses reading that readable file, and defers writes
    //    into memory fallback until cleanup succeeds; switching to user-b once recovered finishes user-a cleanup.
    let accountADirHash = TodoImagePreparer.sha256Hex(Data("user-a".utf8))
    let accountADirURL = attachmentsDir.appending(path: accountADirHash, directoryHint: .isDirectory)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: accountADirURL.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: accountADirURL.path) }

    let failedRemoveABefore = keyStorage.failedRemoveCount(for: "user-a")
    keyStorage.failRemove = true
    store.disconnect()
    for _ in 0..<200 {
      if keyStorage.failedRemoveCount(for: "user-a") > failedRemoveABefore,
         defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups") == ["user-a"] {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertGreaterThan(keyStorage.failedRemoveCount(for: "user-a"), failedRemoveABefore)
    XCTAssertEqual(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"), ["user-a"])
    XCTAssertNotNil(keyStorage.loadKey(for: "user-a"))
    // Prove the encrypted entry on disk actually remained intact and readable despite the failed purge!
    let stillReadableOnDisk = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertEqual(stillReadableOnDisk, prepared.data)

    // Reconnect user-a while dir is STILL 0o500 and failRemove is STILL true:
    // marker must stay, readable stale disk cache must NOT be read, and new writes must stay deferred in memory.
    await counter.setSyncIncludesFallbackAttachment(true)
    store.setAccount(accountA, clearNotifications: false)
    let syncedReconnectedA = await store.sync()
    XCTAssertTrue(syncedReconnectedA)
    let reconnectedItem = try XCTUnwrap(store.attachments(for: taskID).first)
    do {
      _ = try await store.loadAttachmentBytes(for: reconnectedItem, forPreview: true)
      XCTFail("Expected loadAttachmentBytes to skip unpurged readable cache and fail download offline")
    } catch {
      // Expected URLError(.notConnectedToInternet) from /download-url
    }
    let downloadsAfterBlockedCacheRead = await counter.downloadCount
    XCTAssertEqual(downloadsAfterBlockedCacheRead, 1)
    XCTAssertEqual(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"), ["user-a"])

    // Upload a second attachment while cleanup is still blocked: writeVerified is NEVER attempted, memory serves preview.
    let writeHooksBeforeDeferred = await counter.diskWriteHookCount
    await store.uploadPreparedImages([prepared2], to: taskID)
    let secondItem = try XCTUnwrap(store.attachments(for: taskID).first(where: { $0.cloudAttachment?.id == "att-fb-2" }))
    let secondCloud = try XCTUnwrap(secondItem.cloudAttachment)
    let deferredDisk2 = await diskCache.readVerified(accountUID: "user-a", attachment: secondCloud)
    XCTAssertNil(deferredDisk2)
    let memoryServed2 = try await store.loadAttachmentBytes(for: secondItem, forPreview: true)
    XCTAssertEqual(memoryServed2, prepared2.data)
    let writeHooksAfterDeferred = await counter.diskWriteHookCount
    XCTAssertEqual(writeHooksAfterDeferred, writeHooksBeforeDeferred)
    let downloadsAfterDeferred2 = await counter.downloadCount
    XCTAssertEqual(downloadsAfterDeferred2, 1)

    // Recover dir permissions and key removal, switch to user-b, and verify user-a cleanup finishes automatically.
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: accountADirURL.path)
    keyStorage.failRemove = false
    store.setAccount(accountB, clearNotifications: true)
    for _ in 0..<50 {
      if defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups") == nil,
         keyStorage.loadKey(for: "user-a") == nil {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"))
    XCTAssertNil(keyStorage.loadKey(for: "user-a"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: accountADirURL.path))

    // Seed user-b cache, fail cleanup on disconnect, recover key removal, and verify restore() retries it.
    let seededB = await diskCache.writeVerified(
      prepared.data,
      accountUID: "user-b",
      attachment: cloud,
      expectedEpoch: diskCache.currentEpoch(for: "user-b")
    )
    XCTAssertTrue(seededB)
    let failedRemoveBBefore = keyStorage.failedRemoveCount(for: "user-b")
    keyStorage.failRemove = true
    store.disconnect()
    for _ in 0..<200 {
      if keyStorage.failedRemoveCount(for: "user-b") > failedRemoveBBefore,
         defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups") == ["user-b"] {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertGreaterThan(keyStorage.failedRemoveCount(for: "user-b"), failedRemoveBBefore)
    XCTAssertEqual(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"), ["user-b"])

    keyStorage.failRemove = false
    let restoredCleanupStore = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(nil),
      client: client,
      pendingDirectory: dir.appending(path: "pending-restore"),
      cacheDirectory: dir.appending(path: "cache-restore"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    restoredCleanupStore.restore()
    for _ in 0..<50 {
      if defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups") == nil,
         keyStorage.loadKey(for: "user-b") == nil {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"))
    XCTAssertNil(keyStorage.loadKey(for: "user-b"))

    // 3. Full NSItemProvider drop pipeline (selectDropProvidersForLoading -> startItemProviderLoad ->
    //    processDroppedAttachmentLoads): corrupt and truncated raw PNGs with 1 slot remaining must not block
    //    a later valid raw PNG in the same drop.
    await counter.setSyncIncludesFallbackAttachment(false)
    let dropStore = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(accountA),
      client: client,
      pendingDirectory: dir.appending(path: "pending-drop"),
      cacheDirectory: dir.appending(path: "cache-drop"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    dropStore.restore()
    _ = await dropStore.sync()
    let dropSessRev = dropStore.sessionRevision
    let holdSlots = TodoCloudAttachment.maxAttachmentsPerTask - 1
    XCTAssertTrue(dropStore.reserveAttachmentIntake(
      count: holdSlots,
      bytes: 0,
      for: taskID,
      expectedSessionRevision: dropSessRev
    ))
    XCTAssertEqual(dropStore.remainingAttachmentCapacity(for: taskID), 1)

    let corruptRawPNGProvider = NSItemProvider()
    corruptRawPNGProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(Data("not-a-valid-png".utf8), nil)
      return nil
    }
    let truncatedRawPNGProvider = NSItemProvider()
    let truncatedPNGBytes = Data(pngData.prefix(max(1, pngData.count - 20)))
    truncatedRawPNGProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(truncatedPNGBytes, nil)
      return nil
    }
    let validRawPNGProvider = NSItemProvider()
    validRawPNGProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(pngData, nil)
      return nil
    }

    let putsBeforeDrop = await counter.putBodies.count
    let rawDropSelection = TodoImagePreparer.selectDropProvidersForLoading(
      [corruptRawPNGProvider, truncatedRawPNGProvider, validRawPNGProvider],
      remainingCapacity: dropStore.remainingAttachmentCapacity(for: taskID)
    )
    XCTAssertEqual(rawDropSelection.providersToLoad.count, 3)
    XCTAssertFalse(rawDropSelection.preExceededLimit)
    let startedRawDropLoads = rawDropSelection.providersToLoad.map { TodoImagePreparer.startItemProviderLoad($0) }
    let rawDropError = await YunleTodoView.processDroppedAttachmentLoads(
      startedRawDropLoads,
      preExceededLimit: rawDropSelection.preExceededLimit,
      store: dropStore,
      taskID: taskID,
      expectedSessionRevision: dropSessRev
    )
    XCTAssertNotNil(rawDropError)
    let putsAfterDrop = await counter.putBodies
    XCTAssertEqual(putsAfterDrop.count, putsBeforeDrop + 1)
    XCTAssertEqual(putsAfterDrop.last, prepared.data)
    XCTAssertTrue(dropStore.attachments(for: taskID).contains(where: { $0.cloudAttachment?.id.hasPrefix("att-fb-") == true }))
    dropStore.releaseAttachmentIntake(
      count: holdSlots,
      bytes: 0,
      for: taskID,
      expectedSessionRevision: dropSessRev
    )

    // 4. Disconnecting while writeVerified is paused inside onBeforeWrite must invalidate the in-flight write
    //    so resuming it cannot recreate the signed-out account's cache directory or key, and calling
    //    writeVerified later with a pre-purge epoch must fail without touching the actor cache.
    actor WritePauseCoordinator {
      var paused = false
      var hookCallCount = 0
      private var released = false
      var started: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      var release: CheckedContinuation<Void, Never>?
      func handleHook() async {
        hookCallCount += 1
        paused = true
        let pending = started
        started = nil
        pending?.continuation.resume(returning: true)
        guard hookCallCount == 1, !released else { return }
        await withCheckedContinuation { continuation in
          if released {
            continuation.resume()
          } else {
            release = continuation
          }
        }
      }
      @discardableResult
      func waitStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if paused { return true }
        let token = UUID()
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWait(token: token)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if paused {
            continuation.resume(returning: true)
          } else {
            started = (token, continuation)
          }
        }
      }
      private func timeoutWait(token: UUID) {
        guard started?.token == token else { return }
        let pending = started
        started = nil
        pending?.continuation.resume(returning: false)
      }
      func resume() {
        released = true
        let pending = release
        release = nil
        pending?.resume()
      }
    }

    let pauseCoord = WritePauseCoordinator()
    let pauseKeyStorage = FlakyKeyStorage()
    let pauseAttachmentsDir = dir.appending(path: "pause-attachments")
    let pauseDiskCache = TodoAttachmentDiskCache(
      rootDirectory: pauseAttachmentsDir,
      keyStorage: pauseKeyStorage,
      onBeforeWrite: { await pauseCoord.handleHook() }
    )
    let pauseStore = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(accountA),
      client: client,
      pendingDirectory: dir.appending(path: "pending-pause"),
      cacheDirectory: dir.appending(path: "cache-pause"),
      attachmentsDirectory: pauseAttachmentsDir,
      attachmentKeyStorage: pauseKeyStorage,
      attachmentDiskCache: pauseDiskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    pauseStore.restore()
    _ = await pauseStore.sync()

    let pauseUploadTask = Task { await pauseStore.uploadPreparedImages([prepared], to: taskID) }
    let writeHookReached = await pauseCoord.waitStarted()
    XCTAssertTrue(writeHookReached)
    guard writeHookReached else {
      await pauseCoord.resume()
      await pauseUploadTask.value
      return
    }

    pauseStore.disconnect()
    for _ in 0..<50 {
      if defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups") == nil,
         pauseKeyStorage.loadKey(for: "user-a") == nil {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(defaults.stringArray(forKey: "yunleTodoPendingAttachmentCleanups"))
    XCTAssertNil(pauseKeyStorage.loadKey(for: "user-a"))

    await pauseCoord.resume()
    await pauseUploadTask.value

    XCTAssertNil(pauseKeyStorage.loadKey(for: "user-a"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: pauseAttachmentsDir.appending(path: accountADirHash).path))

    // Also verify a late write reaching the cache actor AFTER removeAccount with a pre-disconnect epoch is rejected.
    let prePurgeEpoch = pauseDiskCache.currentEpoch(for: "user-a")
    let removedForEpochCheck = await pauseDiskCache.removeAccount("user-a")
    XCTAssertTrue(removedForEpochCheck)
    let staleEpochWriteOK = await pauseDiskCache.writeVerified(
      prepared.data,
      accountUID: "user-a",
      attachment: cloud,
      expectedEpoch: prePurgeEpoch
    )
    XCTAssertFalse(staleEpochWriteOK)
    XCTAssertNil(pauseKeyStorage.loadKey(for: "user-a"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: pauseAttachmentsDir.appending(path: accountADirHash).path))
    let writeHookCalls = await pauseCoord.hookCallCount
    XCTAssertEqual(writeHookCalls, 1)
  }

  @MainActor
  func testConcurrentPreviewDuringMemoryToDiskHealAvoidsCOSDownload() async throws {
    actor ReadMissPauseCoordinator {
      var paused = false
      var missCount = 0
      private var released = false
      private var started: (token: UUID, continuation: CheckedContinuation<Bool, Never>)?
      private var release: CheckedContinuation<Void, Never>?

      func handleMiss() async {
        missCount += 1
        paused = true
        let pending = started
        started = nil
        pending?.continuation.resume(returning: true)
        guard missCount == 1, !released else { return }
        await withCheckedContinuation { continuation in
          if released {
            continuation.resume()
          } else {
            release = continuation
          }
        }
      }

      func waitStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if paused { return true }
        let token = UUID()
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWait(token: token)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if paused {
            continuation.resume(returning: true)
          } else {
            started = (token, continuation)
          }
        }
      }

      private func timeoutWait(token: UUID) {
        guard started?.token == token else { return }
        let pending = started
        started = nil
        pending?.continuation.resume(returning: false)
      }

      func resume() {
        released = true
        let pending = release
        release = nil
        pending?.resume()
      }
    }

    final class ToggleKeyStorage: TodoAttachmentKeyStorage, @unchecked Sendable {
      private let lock = NSLock()
      private var keys: [String: SymmetricKey] = [:]
      private var _failLoadOrCreate = false

      var failLoadOrCreate: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failLoadOrCreate }
        set { lock.lock(); defer { lock.unlock() }; _failLoadOrCreate = newValue }
      }

      func loadKey(for accountUID: String) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        return keys[accountUID]
      }

      func loadOrCreateKey(for accountUID: String) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        if _failLoadOrCreate { return nil }
        if let existing = keys[accountUID] { return existing }
        let created = SymmetricKey(size: .bits256)
        keys[accountUID] = created
        return created
      }

      @discardableResult
      func removeKey(for accountUID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        keys.removeValue(forKey: accountUID)
        return true
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    actor Counter {
      var downloadCount = 0
      var writeCount = 0
      func incrementDownload() { downloadCount += 1 }
      func incrementWrite() { writeCount += 1 }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "concurrent.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let counter = Counter()
    let missCoord = ReadMissPauseCoordinator()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Heal Race Task"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-heal-1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-heal-1.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let attJSON = """
          {"id":"att-heal-1","name":"\(prepared.filename)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
          """
          let body = """
          {"attachment":\(attJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Heal Race Task","attachments":[\(attJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/download-url") {
          await counter.incrementDownload()
          throw URLError(.notConnectedToInternet)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = dir.appending(path: "attachments")
    let keyStorage = ToggleKeyStorage()
    let diskCache = TodoAttachmentDiskCache(
      rootDirectory: attachmentsDir,
      keyStorage: keyStorage,
      onBeforeWrite: { await counter.incrementWrite() },
      onAfterReadMiss: { await missCoord.handleMiss() }
    )
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    keyStorage.failLoadOrCreate = true
    await store.uploadPreparedImages([prepared], to: taskID)
    let item = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloud = try XCTUnwrap(item.cloudAttachment)

    keyStorage.failLoadOrCreate = false
    let reader1Task = Task { try await store.loadAttachmentBytes(for: item, forPreview: true) }
    let missReached = await missCoord.waitStarted()
    XCTAssertTrue(missReached)
    guard missReached else {
      await missCoord.resume()
      _ = try? await reader1Task.value
      return
    }

    let reader2Bytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(reader2Bytes, prepared.data)
    let healedOnDisk = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertEqual(healedOnDisk, prepared.data)
    let downloadsAfterReader2 = await counter.downloadCount
    XCTAssertEqual(downloadsAfterReader2, 0)

    await missCoord.resume()
    let reader1Bytes = try await reader1Task.value
    XCTAssertEqual(reader1Bytes, prepared.data)
    let downloadsAfterReader1 = await counter.downloadCount
    XCTAssertEqual(downloadsAfterReader1, 0)
    let totalCacheWrites = await counter.writeCount
    XCTAssertEqual(totalCacheWrites, 1)
  }

  @MainActor
  func testTruncatedCloudPNGWithMatchingMetadataIsRejectedAndNotCached() async throws {
    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let truncatedPNG = Data(pngData.prefix(max(1, pngData.count - 20)))
    let truncatedSource = CGImageSourceCreateWithData(truncatedPNG as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    let truncatedProps = truncatedSource.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
    XCTAssertEqual(truncatedProps?[kCGImagePropertyPixelWidth] as? Int, 8)
    XCTAssertEqual(truncatedProps?[kCGImagePropertyPixelHeight] as? Int, 8)

    let truncatedSHA = TodoImagePreparer.sha256Hex(truncatedPNG)
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let attJSON = """
          {"id":"att-trunc-1","name":"trunc.png","contentType":"image/png","size":\(truncatedPNG.count),"sha256":"\(truncatedSHA)","width":8,"height":8}
          """
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Truncated Task","attachments":[\(attJSON)]}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/download-url") {
          let body = """
          {"url":"https://todo-attachments.yunle.fun/todo/u/att-trunc-1.png","expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        return (truncatedPNG, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = dir.appending(path: "attachments")
    let keyStorage = MemoryTodoAttachmentKeyStorage()
    let diskCache = TodoAttachmentDiskCache(rootDirectory: attachmentsDir, keyStorage: keyStorage)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    let item = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloud = try XCTUnwrap(item.cloudAttachment)
    XCTAssertTrue(cloud.verify(bytes: truncatedPNG))

    do {
      _ = try await store.loadAttachmentBytes(for: item, forPreview: true)
      XCTFail("Expected truncated PNG download with matching metadata to be rejected")
    } catch let error as YunleMigrationFile.BackupError {
      XCTAssertEqual(error, .damagedAttachment)
    }

    let cachedAfterReject = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertNil(cachedAfterReject)
  }

  @MainActor
  func testStalledDropProviderCleansUpStagedFilesOnSignOutAndLateCallback() async throws {
    final class CallbackBox: @unchecked Sendable {
      private let lock = NSLock()
      private var callbacks: [(Data?, (any Error)?) -> Void] = []

      func append(_ cb: @escaping (Data?, (any Error)?) -> Void) {
        lock.lock()
        callbacks.append(cb)
        lock.unlock()
      }

      func invokeAll(with data: Data) {
        lock.lock()
        let pending = callbacks
        callbacks.removeAll()
        lock.unlock()
        for cb in pending {
          cb(data, nil)
        }
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    actor UploadCounter {
      var putCount = 0
      func incrementPut() { putCount += 1 }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "drop.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let uploadCounter = UploadCounter()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Drop Task"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-drop-1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-drop-1.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let attJSON = """
          {"id":"att-drop-1","name":"\(prepared.filename)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
          """
          let body = """
          {"attachment":\(attJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Drop Task","attachments":[\(attJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        if (request.httpMethod ?? "GET") == "PUT" {
          await uploadCounter.incrementPut()
        }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let stagingDir = TodoImagePreparer.dropStagingDirectoryForTesting
    let stagedNames = { () -> Set<String> in
      let urls = (try? FileManager.default.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)) ?? []
      return Set(urls.map(\.lastPathComponent))
    }
    let baselineEntries = stagedNames()

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    // Part A: Sign out while first provider is stalled -> later staged files deleted immediately & late callbacks stay clean.
    let stalledBoxesA = CallbackBox()
    let stalledProviderA = NSItemProvider()
    stalledProviderA.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      stalledBoxesA.append(completion)
      return nil
    }
    let fastProviderA = NSItemProvider()
    fastProviderA.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(pngData, nil)
      return nil
    }
    let lateProviderA = NSItemProvider()
    lateProviderA.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      stalledBoxesA.append(completion)
      return nil
    }

    let startedA = [stalledProviderA, fastProviderA, lateProviderA].map {
      TodoImagePreparer.startItemProviderLoad($0, timeout: .seconds(30))
    }
    for _ in 0..<100 {
      if !stagedNames().subtracting(baselineEntries).isEmpty { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(stagedNames().subtracting(baselineEntries).count, 1)

    let sessionA = store.sessionRevision
    let processTaskA = Task {
      await YunleTodoView.processDroppedAttachmentLoads(
        startedA,
        preExceededLimit: false,
        store: store,
        taskID: taskID,
        expectedSessionRevision: sessionA
      )
    }
    try? await Task.sleep(for: .milliseconds(25))
    store.disconnect()

    let resultA = await processTaskA.value
    XCTAssertNil(resultA)
    XCTAssertTrue(stagedNames().subtracting(baselineEntries).isEmpty)

    stalledBoxesA.invokeAll(with: pngData)
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(stagedNames().subtracting(baselineEntries).isEmpty)
    let putsAfterSignOut = await uploadCounter.putCount
    XCTAssertEqual(putsAfterSignOut, 0)

    // Part B: Two stalled providers ahead of a valid one share concurrent start-time timeout window (~300ms, not >=600ms).
    let storeB = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending-b"),
      cacheDirectory: dir.appending(path: "cache-b"),
      attachmentsDirectory: dir.appending(path: "attachments-b"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await storeB.sync()

    let stalledBoxB = CallbackBox()
    let stalledProviderB1 = NSItemProvider()
    stalledProviderB1.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      stalledBoxB.append(completion)
      return nil
    }
    let stalledProviderB2 = NSItemProvider()
    stalledProviderB2.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      stalledBoxB.append(completion)
      return nil
    }
    let validProviderB = NSItemProvider()
    validProviderB.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(pngData, nil)
      return nil
    }

    let clock = ContinuousClock()
    let startB = clock.now
    let startedB = [stalledProviderB1, stalledProviderB2, validProviderB].map {
      TodoImagePreparer.startItemProviderLoad($0, timeout: .milliseconds(300))
    }
    let sessionB = storeB.sessionRevision
    let errB = await YunleTodoView.processDroppedAttachmentLoads(
      startedB,
      preExceededLimit: false,
      store: storeB,
      taskID: taskID,
      expectedSessionRevision: sessionB
    )
    let elapsedB = startB.duration(to: clock.now)
    XCTAssertLessThan(elapsedB, .milliseconds(550))
    XCTAssertEqual(errB as? TodoImagePreparationError, .invalidImage)
    XCTAssertEqual(storeB.attachments(for: taskID).count, 1)
    let putsAfterPartB = await uploadCounter.putCount
    XCTAssertEqual(putsAfterPartB, 1)

    stalledBoxB.invokeAll(with: pngData)
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(stagedNames().subtracting(baselineEntries).isEmpty)

    // Part C: Sign-out mid-copy in stageBoundedTempCopy immediately unlinks the active temp file before copy gate release.
    let storeC = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending-c"),
      cacheDirectory: dir.appending(path: "cache-c"),
      attachmentsDirectory: dir.appending(path: "attachments-c"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await storeC.sync()

    let largePayload = pngData + Data(repeating: 0, count: 300 * 1024)
    final class MidCopyGateState: @unchecked Sendable {
      private let lock = NSLock()
      private let releaseCondition = NSCondition()
      private var _hookCount = 0
      private var _entered = false
      private var _released = false
      private var waiters: [CheckedContinuation<Bool, Never>] = []

      func recordChunkAndPause() {
        let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
          _hookCount += 1
          _entered = true
          let copy = waiters
          waiters.removeAll()
          return copy
        }
        for waiter in pending {
          waiter.resume(returning: true)
        }
        releaseCondition.lock()
        let deadline = Date().addingTimeInterval(5)
        while !_released && Date() < deadline {
          releaseCondition.wait(until: deadline)
        }
        releaseCondition.unlock()
      }

      func waitEntered(timeoutSeconds: Double = 5.0) async -> Bool {
        if lock.withLock({ _entered }) { return true }
        let timeoutTask = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWaiters()
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { continuation in
          let immediate: Bool = lock.withLock {
            if _entered { return true }
            waiters.append(continuation)
            return false
          }
          if immediate {
            continuation.resume(returning: true)
          }
        }
      }

      private func timeoutWaiters() {
        let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
          let copy = waiters
          waiters.removeAll()
          return copy
        }
        for waiter in pending {
          waiter.resume(returning: false)
        }
      }

      func release() {
        releaseCondition.lock()
        _released = true
        releaseCondition.broadcast()
        releaseCondition.unlock()
      }

      func currentHookCount() -> Int {
        lock.withLock { _hookCount }
      }
    }
    let midCopyState = MidCopyGateState()
    defer { midCopyState.release() }

    let midCopyProvider = NSItemProvider()
    midCopyProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(largePayload, nil)
      return nil
    }
    let midCopyLoad = TodoImagePreparer.startItemProviderLoad(
      midCopyProvider,
      timeout: .seconds(30),
      onStageCopyChunkForTesting: {
        midCopyState.recordChunkAndPause()
      }
    )

    let enteredMidCopy = await midCopyState.waitEntered()
    XCTAssertTrue(enteredMidCopy)
    XCTAssertEqual(stagedNames().subtracting(baselineEntries).count, 1)

    let sessionC = storeC.sessionRevision
    let processTaskC = Task {
      await YunleTodoView.processDroppedAttachmentLoads(
        [midCopyLoad],
        preExceededLimit: false,
        store: storeC,
        taskID: taskID,
        expectedSessionRevision: sessionC
      )
    }
    await Task.yield()
    storeC.disconnect()

    // Active copy temp file must already be unlinked BEFORE releasing the copy gate.
    XCTAssertTrue(stagedNames().subtracting(baselineEntries).isEmpty)
    let resultC = await processTaskC.value
    XCTAssertNil(resultC)

    midCopyState.release()
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(midCopyState.currentHookCount(), 1)
    XCTAssertTrue(stagedNames().subtracting(baselineEntries).isEmpty)
  }

  @MainActor
  func testSignOutCancelsActiveCOSUpload() async throws {
    actor UploadGate {
      var putStarted = false
      var observedCancellation = false
      var commitCount = 0
      private var startWaiters: [CheckedContinuation<Bool, Never>] = []
      private var activePutWaiter: (id: UUID, continuation: CheckedContinuation<(Data, URLResponse), Error>)?

      func incrementCommit() { commitCount += 1 }

      func awaitPut(request: URLRequest) async throws -> (Data, URLResponse) {
        let waiterID = UUID()
        putStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
          waiter.resume(returning: true)
        }
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
              observedCancellation = true
              continuation.resume(throwing: CancellationError())
            } else {
              activePutWaiter = (waiterID, continuation)
            }
          }
        } onCancel: {
          Task { await self.cancelActivePut(id: waiterID) }
        }
      }

      private func cancelActivePut(id: UUID) {
        observedCancellation = true
        guard activePutWaiter?.id == id else { return }
        let pending = activePutWaiter
        activePutWaiter = nil
        pending?.continuation.resume(throwing: CancellationError())
      }

      func finishWithoutCancel(url: URL) {
        guard let pending = activePutWaiter else { return }
        activePutWaiter = nil
        pending.continuation.resume(returning: (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!))
      }

      func waitPutStarted(timeoutSeconds: Double = 5.0) async -> Bool {
        if putStarted { return true }
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWaiters()
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if putStarted {
            continuation.resume(returning: true)
          } else {
            startWaiters.append(continuation)
          }
        }
      }

      private func timeoutWaiters() {
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
          waiter.resume(returning: false)
        }
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "cancel-put.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let gate = UploadGate()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Upload Cancel"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-cancel-1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-cancel-1.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          await gate.incrementCommit()
          throw URLError(.cancelled)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        return try await gate.awaitPut(request: request)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    let uploadTask = Task { await store.uploadPreparedImages([prepared], to: taskID) }
    let putEntered = await gate.waitPutStarted()
    XCTAssertTrue(putEntered)
    guard putEntered else {
      await gate.finishWithoutCancel(url: URL(string: "https://todo-attachments.yunle.fun")!)
      await uploadTask.value
      return
    }

    store.disconnect()
    await uploadTask.value

    let cancelled = await gate.observedCancellation
    let commits = await gate.commitCount
    XCTAssertTrue(cancelled)
    XCTAssertEqual(commits, 0)
    XCTAssertTrue(store.attachmentUploads.isEmpty)
  }

  @MainActor
  func testTemporaryKeychainFailurePreservesDiskCacheEntryForOfflineRecovery() async throws {
    final class TransientKeyStorage: TodoAttachmentKeyStorage, @unchecked Sendable {
      private let lock = NSLock()
      private var keys: [String: SymmetricKey] = [:]
      private var _failLoad = false

      var failLoad: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failLoad }
        set { lock.lock(); defer { lock.unlock() }; _failLoad = newValue }
      }

      func loadKey(for accountUID: String) -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if _failLoad { return nil }
        return keys[accountUID]
      }

      func loadOrCreateKey(for accountUID: String) -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let existing = keys[accountUID] { return existing }
        let created = SymmetricKey(size: .bits256)
        keys[accountUID] = created
        return created
      }

      @discardableResult
      func removeKey(for accountUID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        keys.removeValue(forKey: accountUID)
        return true
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    actor Counter {
      var downloadCount = 0
      func incrementDownload() { downloadCount += 1 }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "transient-key.png")
    let futureExpiry = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
    let counter = Counter()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Keychain Outage"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/attachments/presign") {
          let body = """
          {"attachmentId":"att-kc-1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att-kc-1.png","method":"PUT","headers":{"Content-Type":"image/png"},"expiresAt":"\(futureExpiry)"}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.contains("/attachments/"), path.hasSuffix("/commit") {
          let attJSON = """
          {"id":"att-kc-1","name":"\(prepared.filename)","contentType":"image/png","size":\(prepared.size),"sha256":"\(prepared.sha256)","width":\(prepared.width),"height":\(prepared.height)}
          """
          let body = """
          {"attachment":\(attJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Keychain Outage","attachments":[\(attJSON)]}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/download-url") {
          await counter.incrementDownload()
          throw URLError(.notConnectedToInternet)
        }
        throw URLError(.badURL)
      },
      objectTransport: { request in
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = dir.appending(path: "attachments")
    let keyStorage = TransientKeyStorage()
    let diskCache = TodoAttachmentDiskCache(rootDirectory: attachmentsDir, keyStorage: keyStorage)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: keyStorage,
      attachmentDiskCache: diskCache,
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    await store.uploadPreparedImages([prepared], to: taskID)
    let item = try XCTUnwrap(store.attachments(for: taskID).first)
    let cloud = try XCTUnwrap(item.cloudAttachment)

    let accountDirHash = TodoImagePreparer.sha256Hex(Data("user-a".utf8))
    let encFiles = { () -> [URL] in
      let accountDir = attachmentsDir.appending(path: accountDirHash, directoryHint: .isDirectory)
      return (try? FileManager.default.contentsOfDirectory(at: accountDir, includingPropertiesForKeys: nil)) ?? []
    }
    XCTAssertEqual(encFiles().count, 1)

    // Temporary Keychain read failure must preserve the encrypted file instead of evicting it.
    keyStorage.failLoad = true
    do {
      _ = try await store.loadAttachmentBytes(for: item, forPreview: true)
      XCTFail("Expected loadAttachmentBytes to fail while key lookup returns nil offline")
    } catch {
      // Expected URLError(.notConnectedToInternet)
    }
    XCTAssertEqual(encFiles().count, 1)

    // Once Keychain access returns, the original cached file is still readable offline with 0 extra downloads.
    keyStorage.failLoad = false
    let downloadsBeforeRecovery = await counter.downloadCount
    let recovered = try await store.loadAttachmentBytes(for: item, forPreview: true)
    XCTAssertEqual(recovered, prepared.data)
    let downloadsAfterRecovery = await counter.downloadCount
    XCTAssertEqual(downloadsAfterRecovery, downloadsBeforeRecovery)
    let directRead = await diskCache.readVerified(accountUID: "user-a", attachment: cloud)
    XCTAssertEqual(directRead, prepared.data)
  }

  @MainActor
  func testRetryFollowsUpOnlyWhenJoiningExistingDrainWorker() async throws {
    actor MutationGateCoordinator {
      var postCount = 0
      private var gateFirstPost = true
      private var firstPostPaused = false
      private var firstPostStatus = 500
      private var defaultStatus = 200
      private var serverVersion = 1
      private var pausedWaiters: [CheckedContinuation<Bool, Never>] = []
      private var firstPostRelease: CheckedContinuation<Int, Never>?

      func configure(gateFirstPost: Bool, defaultStatus: Int) {
        self.gateFirstPost = gateFirstPost
        self.defaultStatus = defaultStatus
      }

      func handleMutationPost() async -> (statusCode: Int, version: Int) {
        postCount += 1
        if gateFirstPost && postCount == 1 {
          firstPostPaused = true
          let waiters = pausedWaiters
          pausedWaiters.removeAll()
          for waiter in waiters {
            waiter.resume(returning: true)
          }
          let status = await withCheckedContinuation { continuation in
            firstPostRelease = continuation
          }
          if status == 200 {
            serverVersion += 1
          }
          return (status, serverVersion)
        }
        if defaultStatus == 200 {
          serverVersion += 1
        }
        return (defaultStatus, serverVersion)
      }

      func waitFirstPostPaused(timeoutSeconds: Double = 5.0) async -> Bool {
        if firstPostPaused { return true }
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWaiters()
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if firstPostPaused {
            continuation.resume(returning: true)
          } else {
            pausedWaiters.append(continuation)
          }
        }
      }

      private func timeoutWaiters() {
        let waiters = pausedWaiters
        pausedWaiters.removeAll()
        for waiter in waiters {
          waiter.resume(returning: false)
        }
      }

      func releaseFirstPost(statusCode: Int) {
        firstPostStatus = statusCode
        firstPostRelease?.resume(returning: firstPostStatus)
        firstPostRelease = nil
      }
    }

    final class MemVault: YunleAccountStorage {
      var account: YunleAccount?
      init(_ account: YunleAccount?) { self.account = account }
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws { self.account = account }
      func remove() throws { account = nil }
    }

    let taskID = UUID()
    let gate = MutationGateCoordinator()

    let client = YunleTodoClient(
      transport: { request in
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-a"]
        if path.hasSuffix("/v1/todos/sync") {
          let body = """
          {"cursor":"1","hasMore":false,"records":[
            {"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Initial"}}]}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if path.hasSuffix("/v1/todos/mutations") {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: XCTUnwrap(request.httpBody))
          let outcome = await gate.handleMutationPost()
          if outcome.statusCode != 200 {
            return (Data(#"{"error":"server_error"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: outcome.statusCode, httpVersion: nil, headerFields: headers)!)
          }
          let title = mutation.value?["title"]?.text ?? "Initial"
          let body = """
          {"record":{"id":"\(mutation.id.uuidString.lowercased())","kind":"task","version":\(outcome.version),"deletedAt":null,"value":{"title":"\(title)","status":"notStarted"}}}
          """
          return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      }
    )

    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: dir); defaults.removePersistentDomain(forName: suite) }

    let account = YunleAccount(
      uid: "user-a", label: "user-a", access: "tok-a", refresh: "ref-a",
      expires: .now.addingTimeInterval(3600), issuer: YunleTodoOAuth.issuer, clientID: YunleTodoOAuth.clientID
    )
    let store = YunleTodoStore(
      defaults: defaults,
      vault: MemVault(account),
      client: client,
      pendingDirectory: dir.appending(path: "pending"),
      cacheDirectory: dir.appending(path: "cache"),
      attachmentsDirectory: dir.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    await store.sync()

    // Part A: Joining an already-running worker that returns HTTP 500 must trigger one follow-up pass.
    XCTAssertTrue(store.patchTask(taskID, patch: ["title": .set(.string("Updated A"))]))
    let pausedOnPost1 = await gate.waitFirstPostPaused()
    XCTAssertTrue(pausedOnPost1)
    guard pausedOnPost1 else {
      await gate.releaseFirstPost(statusCode: 500)
      return
    }

    actor JoinedDrainGate {
      private var joined = false
      private var waiters: [CheckedContinuation<Bool, Never>] = []

      func markJoined() {
        joined = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
          waiter.resume(returning: true)
        }
      }

      func waitJoined(timeoutSeconds: Double = 5.0) async -> Bool {
        if joined { return true }
        let timeout = Task {
          try? await Task.sleep(for: .seconds(timeoutSeconds))
          self.timeoutWaiters()
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
          if joined {
            continuation.resume(returning: true)
          } else {
            waiters.append(continuation)
          }
        }
      }

      private func timeoutWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
          waiter.resume(returning: false)
        }
      }
    }

    let joinedGate = JoinedDrainGate()
    store.onJoinExistingDrainForTesting = {
      Task { await joinedGate.markJoined() }
    }

    let retryJoinTask = Task { await store.retry() }
    let joinedExisting = await joinedGate.waitJoined()
    XCTAssertTrue(joinedExisting)
    await gate.releaseFirstPost(statusCode: 500)
    await retryJoinTask.value

    let postsAfterJoinedRetry = await gate.postCount
    XCTAssertEqual(postsAfterJoinedRetry, 2)
    XCTAssertTrue(store.pendingQueue.isEmpty)
    XCTAssertNil(store.error)

    // Part B: A fresh worker spawned by retry()'s own flushDrafts() returning HTTP 500 must NOT replay in the same click.
    await gate.configure(gateFirstPost: false, defaultStatus: 500)
    let postsBeforeFreshRetry = await gate.postCount
    let flusherID = UUID()
    var flushedDraft = false
    store.registerFlushDraftsHandler(id: flusherID) {
      guard !flushedDraft else { return true }
      flushedDraft = true
      return store.patchTask(taskID, patch: ["title": .set(.string("Draft B"))])
    }
    defer { store.unregisterFlushDraftsHandler(id: flusherID) }

    await store.retry()
    let postsAfterFreshRetry = await gate.postCount
    XCTAssertEqual(postsAfterFreshRetry, postsBeforeFreshRetry + 1)
    XCTAssertEqual(store.pendingQueue.count, 1)
    XCTAssertNotNil(store.error)
  }

  func testMicrosoftTodoClientEndpointsAndAuthorizeURLValidation() async throws {
    actor RequestLog {
      var methodsAndPaths: [String] = []
      var nextAuthorizeURL = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=ok"
      func append(_ entry: String) { methodsAndPaths.append(entry) }
      func setAuthorizeURL(_ value: String) { nextAuthorizeURL = value }
      func currentAuthorizeURL() -> String { nextAuthorizeURL }
    }
    let log = RequestLog()

    let client = YunleTodoClient(transport: { request in
      let method = request.httpMethod ?? "GET"
      let path = request.url?.path ?? ""
      await log.append("\(method) \(path)")
      let headers = ["Yunle-Todo-Subject": "user-ms"]

      if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
        let json = """
        {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-07T08:00:00.000Z","lastSyncedAt":"2026-12-07T08:05:00.000Z","lastSyncSummary":{"syncedAt":"2026-12-07T08:05:00.000Z","newLists":1,"newTasks":3,"skippedDuplicates":2,"filteredCompleted":0,"oversizedTasks":0}}
        """
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      }
      if method == "POST", path == "/v1/integrations/microsoft-todo/connect" {
        let authorizeURL = await log.currentAuthorizeURL()
        let payload = try JSONEncoder().encode(["authorizeUrl": authorizeURL])
        return (payload, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      }
      if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
        let json = """
        {"syncedAt":"2026-12-07T08:10:00.000Z","newLists":0,"newTasks":2,"skippedDuplicates":1,"filteredCompleted":0,"oversizedTasks":0}
        """
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      }
      if method == "DELETE", path == "/v1/integrations/microsoft-todo" {
        return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      }
      XCTFail("Unexpected request: \(method) \(path)")
      throw URLError(.badURL)
    })

    let status = try await client.microsoftTodoStatus(access: "access-token-123456", uid: "user-ms")
    XCTAssertTrue(status.enabled)
    XCTAssertTrue(status.connected)
    XCTAssertEqual(status.lastSyncSummary?.newTasks, 3)

    let validURL = try await client.connectMicrosoftTodo(access: "access-token-123456", uid: "user-ms")
    XCTAssertEqual(validURL.host, "login.microsoftonline.com")

    await log.setAuthorizeURL("https://evil.example/oauth")
    do {
      _ = try await client.connectMicrosoftTodo(access: "access-token-123456", uid: "user-ms")
      XCTFail("Expected invalid_microsoft_authorize_url")
    } catch let error as YunleTodoError {
      XCTAssertEqual(error.code, "invalid_microsoft_authorize_url")
    }

    await log.setAuthorizeURL("https://user:secret@login.microsoftonline.com/common/oauth2")
    do {
      _ = try await client.connectMicrosoftTodo(access: "access-token-123456", uid: "user-ms")
      XCTFail("Expected credential-bearing URL rejection")
    } catch let error as YunleTodoError {
      XCTAssertEqual(error.code, "invalid_microsoft_authorize_url")
    }

    let summary = try await client.syncMicrosoftTodo(includeCompleted: false, access: "access-token-123456", uid: "user-ms")
    XCTAssertEqual(summary.newTasks, 2)
    XCTAssertEqual(summary.skippedDuplicates, 1)

    try await client.disconnectMicrosoftTodo(access: "access-token-123456", uid: "user-ms")
    let recorded = await log.methodsAndPaths
    XCTAssertEqual(recorded, [
      "GET /v1/integrations/microsoft-todo/status",
      "POST /v1/integrations/microsoft-todo/connect",
      "POST /v1/integrations/microsoft-todo/connect",
      "POST /v1/integrations/microsoft-todo/connect",
      "POST /v1/integrations/microsoft-todo/sync",
      "DELETE /v1/integrations/microsoft-todo",
    ])
  }

  @MainActor
  func testStoreSyncMicrosoftTodoConnectsPullsAndResetsOnDisconnect() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      var connected = false
      var forceReauthOnNextSync = false
      var nextCursor = 0
      var tasks: [(id: UUID, title: String)] = []
      var lastConnectSwitchAccount: Bool?
      var disconnectCalled = false

      func setConnected(_ value: Bool) { connected = value }
      func setForceReauth(_ value: Bool) { forceReauthOnNextSync = value }
      func addSyncedTask(title: String) {
        let id = UUID()
        tasks.append((id: id, title: title))
        nextCursor += 1
      }

      func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          let summaryJSON: String
          if connected && !tasks.isEmpty {
            summaryJSON = #"{"syncedAt":"2026-12-07T08:00:00.000Z","newLists":0,"newTasks":1,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}"#
          } else {
            summaryJSON = "null"
          }
          let json = """
          {"enabled":true,"connected":\(connected ? "true" : "false"),"includeCompleted":false,"connectedAt":null,"lastSyncedAt":null,"lastSyncSummary":\(summaryJSON)}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/connect" {
          if let body = request.httpBody,
             let decoded = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            lastConnectSwitchAccount = decoded["switchAccount"] as? Bool
          }
          let json = #"{"authorizeUrl":"https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=store-test"}"#
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
          if forceReauthOnNextSync {
            forceReauthOnNextSync = false
            connected = false
            let err = #"{"statusCode":409,"error":"microsoft_reauth_required","message":"微软 To Do 授权已过期，请重新连接"}"#
            return (Data(err.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: headers)!)
          }
          addSyncedTask(title: "Microsoft Incremental Task")
          let json = #"{"syncedAt":"2026-12-07T08:12:00.000Z","newLists":1,"newTasks":1,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}"#
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "DELETE", path == "/v1/integrations/microsoft-todo" {
          disconnectCalled = true
          connected = false
          return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let requestedCursor = Int(cursorParam) ?? 0
          let itemsJSON: String
          if requestedCursor < nextCursor, let latest = tasks.last {
            itemsJSON = """
            [{"id":"\(latest.id.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"\(latest.title)","status":"notStarted","importance":"normal"}}]
            """
          } else {
            itemsJSON = "[]"
          }
          let json = """
          {"records":\(itemsJSON),"cursor":"\(nextCursor)","hasMore":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockServer()
    var openedURLs: [URL] = []
    let client = YunleTodoClient(transport: { request in
      try await server.handle(request)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false),
      openExternalURL: { url in openedURLs.append(url) }
    )

    // 1. Disconnected: clicking sync starts browser OAuth connect flow
    await store.syncMicrosoftTodo()
    XCTAssertEqual(openedURLs.count, 1)
    XCTAssertEqual(openedURLs.first?.host, "login.microsoftonline.com")
    XCTAssertTrue(store.pendingMicrosoftBrowserConnect)
    XCTAssertFalse(store.microsoftBannerIsError)

    // 2. User completes browser auth and returns: refreshMicrosoftStatus pulls new tasks automatically
    await server.setConnected(true)
    await server.addSyncedTask(title: "Imported on Connect")
    await store.refreshMicrosoftStatus()
    XCTAssertFalse(store.pendingMicrosoftBrowserConnect)
    XCTAssertEqual(store.microsoftStatus?.connected, true)
    XCTAssertTrue(store.records.values.contains(where: { $0.title == "Imported on Connect" }))
    XCTAssertFalse(store.microsoftBannerIsError)

    // 3. Connected one-click incremental sync pulls new Microsoft task
    await store.syncMicrosoftTodo()
    XCTAssertEqual(store.microsoftStatus?.lastSyncSummary?.newTasks, 1)
    XCTAssertTrue(store.records.values.contains(where: { $0.title == "Microsoft Incremental Task" }))
    XCTAssertFalse(store.microsoftBannerIsError)

    // 4. 409 microsoft_reauth_required automatically opens reconnect flow with switchAccount=true
    await server.setForceReauth(true)
    await store.syncMicrosoftTodo()
    XCTAssertEqual(openedURLs.count, 2)
    let switchAccountFlag = await server.lastConnectSwitchAccount
    XCTAssertEqual(switchAccountFlag, true)
    XCTAssertEqual(store.microsoftStatus?.connected, false)

    // 5. Disconnecting Microsoft clears link state; disconnecting Yunle clears all session state
    await server.setConnected(true)
    await store.disconnectMicrosoftTodo()
    let disconnected = await server.disconnectCalled
    XCTAssertTrue(disconnected)
    XCTAssertEqual(store.microsoftStatus?.connected, false)

    store.disconnect()
    XCTAssertNil(store.microsoftStatus)
    XCTAssertNil(store.microsoftBannerMessage)
    XCTAssertFalse(store.pendingMicrosoftBrowserConnect)
  }

  func testMicrosoftTodoSyncUsesDedicatedLongTimeoutRequest() async throws {
    actor CallLog {
      var defaultRequests: [(method: String, path: String, timeout: TimeInterval)] = []
      var microsoftSyncRequests: [(method: String, path: String, timeout: TimeInterval)] = []
      func recordDefault(_ request: URLRequest) {
        defaultRequests.append((request.httpMethod ?? "GET", request.url?.path ?? "", request.timeoutInterval))
      }
      func recordSync(_ request: URLRequest) {
        microsoftSyncRequests.append((request.httpMethod ?? "GET", request.url?.path ?? "", request.timeoutInterval))
      }
    }
    let log = CallLog()

    let client = YunleTodoClient(
      transport: { request in
        await log.recordDefault(request)
        let headers = ["Yunle-Todo-Subject": "user-ms"]
        let json = """
        {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":null,"lastSyncedAt":null,"lastSyncSummary":null}
        """
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      },
      microsoftSyncTransport: { request in
        await log.recordSync(request)
        let headers = ["Yunle-Todo-Subject": "user-ms"]
        let json = """
        {"syncedAt":"2026-12-08T08:00:00.000Z","newLists":0,"newTasks":1,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}
        """
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
      }
    )

    _ = try await client.microsoftTodoStatus(access: "access-token-123456", uid: "user-ms")
    let summary = try await client.syncMicrosoftTodo(includeCompleted: false, access: "access-token-123456", uid: "user-ms")
    XCTAssertEqual(summary.newTasks, 1)

    let defaultCalls = await log.defaultRequests
    let syncCalls = await log.microsoftSyncRequests
    XCTAssertEqual(defaultCalls.count, 1)
    XCTAssertEqual(defaultCalls.first?.path, "/v1/integrations/microsoft-todo/status")
    XCTAssertEqual(syncCalls.count, 1)
    XCTAssertEqual(syncCalls.first?.method, "POST")
    XCTAssertEqual(syncCalls.first?.path, "/v1/integrations/microsoft-todo/sync")
    XCTAssertEqual(syncCalls.first?.timeout, YunleTodoClient.microsoftSyncRequestTimeout)

    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")
    NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      XCTAssertEqual(YunleTodoError(status: 408, code: nil).localizedDescription, "云乐坊服务响应超时，请稍后重试。")
      XCTAssertEqual(YunleTodoError(status: 504, code: nil).localizedDescription, "云乐坊服务响应超时，请稍后重试。")
      XCTAssertEqual(YunleTodoError(status: 524, code: nil).localizedDescription, "云乐坊服务响应超时，请稍后重试。")
    }
  }

  @MainActor
  func testStoreSyncMicrosoftTodoRecoversWhenServerFinishesAfterTimeout() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      enum SyncTimeoutKind: Sendable { case urlTimedOut, gateway504 }
      let timeoutKind: SyncTimeoutKind
      var statusProbeCount = 0
      var nextCursor = 0
      var tasks: [(id: UUID, title: String)] = []

      init(timeoutKind: SyncTimeoutKind) {
        self.timeoutKind = timeoutKind
      }

      func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          statusProbeCount += 1
          let json: String
          if statusProbeCount == 1 {
            // Initial status fetch: already connected, old lastSyncedAt
            json = """
            {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":"2026-12-08T07:00:00.000Z","lastSyncSummary":null}
            """
          } else if statusProbeCount == 2 {
            // First recovery probe: still importing, old lastSyncedAt
            json = """
            {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":"2026-12-08T07:00:00.000Z","lastSyncSummary":null}
            """
          } else {
            // Second recovery probe: backend finished import
            if tasks.isEmpty {
              tasks.append((id: UUID(), title: "Recovered After Timeout"))
              nextCursor = 1
            }
            json = """
            {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":"2026-12-08T08:05:00.000Z","lastSyncSummary":{"syncedAt":"2026-12-08T08:05:00.000Z","newLists":1,"newTasks":2,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}}
            """
          }
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
          switch timeoutKind {
          case .urlTimedOut:
            throw URLError(.timedOut)
          case .gateway504:
            return (Data(#"{"error":"gateway_timeout"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 504, httpVersion: nil, headerFields: headers)!)
          }
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let requestedCursor = Int(cursorParam) ?? 0
          let itemsJSON: String
          if requestedCursor < nextCursor, let latest = tasks.last {
            itemsJSON = """
            [{"id":"\(latest.id.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"\(latest.title)","status":"notStarted","importance":"normal"}}]
            """
          } else {
            itemsJSON = "[]"
          }
          let json = """
          {"records":\(itemsJSON),"cursor":"\(nextCursor)","hasMore":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    for kind in [MockServer.SyncTimeoutKind.urlTimedOut, .gateway504] {
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      let suite = UUID().uuidString
      let defaults = UserDefaults(suiteName: suite)!
      defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

      let vault = Vault()
      vault.stored = YunleAccount(
        uid: "user-ms",
        label: "ms-user",
        access: "access-token-ms-123456",
        refresh: "refresh-token-ms-123456",
        expires: .now.addingTimeInterval(3600),
        issuer: YunleTodoOAuth.issuer,
        clientID: YunleTodoOAuth.clientID
      )

      let server = MockServer(timeoutKind: kind)
      let client = YunleTodoClient(transport: { request in
        try await server.handle(request)
      })
      let store = YunleTodoStore(
        defaults: defaults,
        vault: vault,
        client: client,
        pendingDirectory: directory,
        reminders: TodoReminderScheduler(enabled: false)
      )
      store.microsoftSyncRecoveryDelays = [.zero, .zero]

      await store.syncMicrosoftTodo()
      XCTAssertFalse(store.microsoftBannerIsError)
      XCTAssertEqual(store.microsoftStatus?.lastSyncSummary?.newTasks, 2)
      XCTAssertTrue(store.records.values.contains(where: { $0.title == "Recovered After Timeout" }))
    }
  }

  @MainActor
  func testStoreSyncMicrosoftTodoTimeoutFallbackPullsPartialTasksAndShowsClearError() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      let partialTaskID = UUID()
      func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          let json = """
          {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":"2026-12-08T07:00:00.000Z","lastSyncSummary":null}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
          throw URLError(.timedOut)
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let requestedCursor = Int(cursorParam) ?? 0
          let itemsJSON: String
          if requestedCursor == 0 {
            itemsJSON = """
            [{"id":"\(partialTaskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Partial Imported Task","status":"notStarted","importance":"normal"}}]
            """
          } else {
            itemsJSON = "[]"
          }
          let json = """
          {"records":\(itemsJSON),"cursor":"1","hasMore":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockServer()
    let client = YunleTodoClient(transport: { request in
      try await server.handle(request)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.microsoftSyncRecoveryDelays = [.zero]

    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")
    await NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      await store.syncMicrosoftTodo()
      XCTAssertTrue(store.microsoftBannerIsError)
      XCTAssertEqual(store.microsoftBannerTone, .error)
      XCTAssertEqual(store.microsoftBannerAction, .refreshAndRetry)
      XCTAssertEqual(store.microsoftBannerMessage?.contains("同步微软 To Do 超时"), true)
      XCTAssertTrue(store.records.values.contains(where: { $0.title == "Partial Imported Task" }))
    }
  }

  @MainActor
  func testStoreConnectMicrosoftTodoTimeoutShowsConnectionTimeoutError() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let client = YunleTodoClient(transport: { _ in
      throw URLError(.timedOut)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )

    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")
    await NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      await store.syncMicrosoftTodo()
      XCTAssertTrue(store.microsoftBannerIsError)
      XCTAssertEqual(store.microsoftBannerTone, .error)
      XCTAssertEqual(store.microsoftBannerAction, .retryOnly)
      XCTAssertEqual(store.microsoftBannerMessage, String(appLocalized: "连接云乐坊服务超时，请检查网络或代理设置后重试。"))
    }
  }

  @MainActor
  func testStoreMicrosoftBannerTonesActionsAndAutoDismiss() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      var connected = false
      var tasks: [(id: UUID, title: String)] = []

      func setConnected(_ value: Bool) { connected = value }
      func addSyncedTask(title: String) {
        tasks.append((id: UUID(), title: title))
      }

      func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          let summaryJSON = connected
            ? #"{"syncedAt":"2026-12-08T08:30:00.000Z","newLists":0,"newTasks":1,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}"#
            : "null"
          let json = """
          {"enabled":true,"connected":\(connected ? "true" : "false"),"includeCompleted":false,"connectedAt":null,"lastSyncedAt":\(connected ? #""2026-12-08T08:30:00.000Z""# : "null"),"lastSyncSummary":\(summaryJSON)}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/connect" {
          let json = #"{"authorizeUrl":"https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=ux-test"}"#
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let requestedCursor = Int(cursorParam) ?? 0
          let itemsJSON: String
          if requestedCursor == 0, let latest = tasks.last {
            itemsJSON = """
            [{"id":"\(latest.id.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"\(latest.title)","status":"notStarted","importance":"normal"}}]
            """
          } else {
            itemsJSON = "[]"
          }
          let json = """
          {"records":\(itemsJSON),"cursor":"\(tasks.count)","hasMore":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockServer()
    let client = YunleTodoClient(transport: { request in
      try await server.handle(request)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false),
      openExternalURL: { _ in }
    )
    store.microsoftBannerAutoDismissDelay = .milliseconds(40)

    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")

    try await NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      await store.syncMicrosoftTodo()
      XCTAssertEqual(store.microsoftBannerTone, .info)
      XCTAssertEqual(store.microsoftBannerAction, .checkAuthorization)
      XCTAssertFalse(store.microsoftBannerIsError)

      await store.checkMicrosoftAuthorizationStatus()
      XCTAssertEqual(store.microsoftBannerTone, .info)
      XCTAssertEqual(store.microsoftBannerAction, .checkAuthorization)
      XCTAssertEqual(store.microsoftBannerMessage, "尚未检测到微软授权完成，请在浏览器完成登录后再试。")

      await server.setConnected(true)
      await server.addSyncedTask(title: "Authorized Sync Task")
      await store.checkMicrosoftAuthorizationStatus()
      XCTAssertEqual(store.microsoftBannerTone, .success)
      XCTAssertEqual(store.microsoftBannerAction, .viewImported)
      XCTAssertNotNil(store.microsoftBannerMessage)
      let importedTask = try XCTUnwrap(store.records.values.first(where: { $0.title == "Authorized Sync Task" }))
      XCTAssertEqual(store.lastMicrosoftImportedTaskID, importedTask.id)

      let deadline = ContinuousClock.now.advanced(by: .seconds(1))
      while store.microsoftBannerMessage != nil, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(15))
      }
      XCTAssertNil(store.microsoftBannerMessage)
      XCTAssertNil(store.lastMicrosoftImportedTaskID)
    }
  }

  @MainActor
  func testStoreCancelMicrosoftSyncCancelsInFlightRequestAndAllowsRefresh() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      var syncRequestStarted = false
      var backgroundTaskAdded = false
      let taskID = UUID()

      func markSyncStarted() { syncRequestStarted = true }
      func enableBackgroundTask() { backgroundTaskAdded = true }

      func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          let json = """
          {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":"2026-12-08T08:40:00.000Z","lastSyncSummary":null}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
          markSyncStarted()
          try await Task.sleep(for: .seconds(30))
          let json = #"{"syncedAt":"2026-12-08T08:45:00.000Z","newLists":0,"newTasks":0,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}"#
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          let requestedCursor = Int(cursorParam) ?? 0
          let itemsJSON: String
          if backgroundTaskAdded, requestedCursor == 0 {
            itemsJSON = """
            [{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Background Imported After Cancel","status":"notStarted","importance":"normal"}}]
            """
          } else {
            itemsJSON = "[]"
          }
          let json = """
          {"records":\(itemsJSON),"cursor":"\(backgroundTaskAdded ? 1 : 0)","hasMore":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockServer()
    let client = YunleTodoClient(transport: { request in
      try await server.handle(request)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.microsoftBannerAutoDismissDelay = nil

    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")

    await NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      let syncTask = Task { await store.syncMicrosoftTodo() }

      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      while await !server.syncRequestStarted, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
      }
      let started = await server.syncRequestStarted
      XCTAssertTrue(started)
      XCTAssertTrue(store.syncingMicrosoft)
      XCTAssertEqual(store.microsoftBannerTone, .progress)
      XCTAssertEqual(store.microsoftBannerAction, .cancelSync)

      store.cancelMicrosoftSync()
      XCTAssertFalse(store.syncingMicrosoft)
      XCTAssertEqual(store.microsoftBannerTone, .info)
      XCTAssertEqual(store.microsoftBannerAction, .refreshAndRetry)
      XCTAssertEqual(store.microsoftBannerMessage, "已取消等待微软 To Do 同步。若服务端已在后台导入，可稍后点击「刷新列表」。")

      await syncTask.value
      XCTAssertEqual(store.microsoftBannerTone, .info)
      XCTAssertEqual(store.microsoftBannerMessage, "已取消等待微软 To Do 同步。若服务端已在后台导入，可稍后点击「刷新列表」。")

      await server.enableBackgroundTask()
      await store.refreshAfterMicrosoftSync()
      XCTAssertEqual(store.microsoftBannerTone, .success)
      XCTAssertEqual(store.microsoftBannerMessage, "已刷新云端待办列表。")
      XCTAssertTrue(store.records.values.contains(where: { $0.title == "Background Imported After Cancel" }))
    }
  }

  @MainActor
  func testStoreMicrosoftSyncSortsNewlyImportedUndatedTasksToTopAndMigratesV1Cache() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor MockServer {
      let listID = UUID(uuidString: "9D6DBF31-D140-806F-A5FB-906CB429F5B5")!
      let oldA = UUID()
      let oldB = UUID()
      let newPaint = UUID()
      let newHand = UUID()
      var microsoftSynced = false
      var syncCursorsSeen: [String] = []

      func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let headers = ["Yunle-Todo-Subject": "user-ms"]

        if method == "GET", path == "/v1/integrations/microsoft-todo/status" {
          let json = """
          {"enabled":true,"connected":true,"includeCompleted":false,"connectedAt":"2026-12-08T07:00:00.000Z","lastSyncedAt":null,"lastSyncSummary":null}
          """
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "POST", path == "/v1/integrations/microsoft-todo/sync" {
          microsoftSynced = true
          let json = #"{"syncedAt":"2026-12-08T08:25:00.000Z","newLists":0,"newTasks":2,"skippedDuplicates":0,"filteredCompleted":0,"oversizedTasks":0}"#
          return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if method == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cursor" })?
            .value ?? "0"
          syncCursorsSeen.append(cursorParam)

          let listRef = listID.uuidString.lowercased()
          if cursorParam == "0" {
            var recordsJSON = """
            {"id":"\(listRef)","kind":"list","version":1,"deletedAt":null,"value":{"title":"项目点子"}},
            {"id":"\(oldA.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"ADVJS Task","status":"notStarted","listId":"\(listRef)"}},
            {"id":"\(oldB.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"AI Task","status":"notStarted","listId":"\(listRef)"}}
            """
            if microsoftSynced {
              recordsJSON += """
              ,{"id":"\(newPaint.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"云绘工具箱","status":"notStarted","listId":"\(listRef)"}},
              {"id":"\(newHand.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"手书 手绘视频","status":"notStarted","listId":"\(listRef)"}}
              """
            }
            let nextCur = microsoftSynced ? "10" : "5"
            let json = #"{"records":[\#(recordsJSON)],"cursor":"\#(nextCur)","hasMore":false}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
          }

          if cursorParam == "5", microsoftSynced {
            let json = """
            {"records":[
              {"id":"\(newPaint.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"云绘工具箱","status":"notStarted","listId":"\(listRef)"}},
              {"id":"\(newHand.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"手书 手绘视频","status":"notStarted","listId":"\(listRef)"}}
            ],"cursor":"10","hasMore":false}
            """
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
          }

          return (Data(#"{"records":[],"cursor":"\#(cursorParam)","hasMore":false}"#.utf8),
                  HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let cacheDir = directory.appending(path: "cache")
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-ms",
      label: "ms-user",
      access: "access-token-ms-123456",
      refresh: "refresh-token-ms-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockServer()
    let client = YunleTodoClient(transport: { request in
      try await server.handle(request)
    })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: cacheDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.microsoftBannerAutoDismissDelay = nil

    // 1. Initial sync populates old undated English-prefixed tasks.
    let initialOK = await store.sync()
    XCTAssertTrue(initialOK)

    // 2. Microsoft sync imports undated Chinese-prefixed tasks incrementally (cursor=5 -> 10).
    let resources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Localization")
    await NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      await store.syncMicrosoftTodo()
      XCTAssertEqual(store.microsoftBannerTone, .success)
      XCTAssertEqual(store.microsoftBannerAction, .viewImported)
      XCTAssertEqual(store.lastMicrosoftImportedTaskID, server.newHand)

      let openTitles = store.filteredAndSortedTasks(
        scope: .list(server.listID),
        search: "",
        includeCompleted: false
      ).open.map(\.0.title)
      XCTAssertEqual(openTitles, ["手书 手绘视频", "云绘工具箱", "AI Task", "ADVJS Task"])

      store.focusLastMicrosoftImportedTask()
      XCTAssertEqual(store.pendingFocusTaskID, server.newHand)
      XCTAssertNil(store.microsoftBannerMessage)
      XCTAssertNil(store.lastMicrosoftImportedTaskID)
    }

    // 3. Reloading from v2 cache preserves syncOrder + inferredCreatedAt ordering without hitting server.
    let reloaded = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: cacheDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    reloaded.restore()
    XCTAssertTrue(reloaded.hasLoadedCache)
    let reloadedOpenTitles = reloaded.filteredAndSortedTasks(
      scope: .list(server.listID),
      search: "",
      includeCompleted: false
    ).open.map(\.0.title)
    XCTAssertEqual(reloadedOpenTitles, ["手书 手绘视频", "云绘工具箱", "AI Task", "ADVJS Task"])

    // 4. Legacy v1 cache loads immediately and forces one-time cursor=0 resync to backfill v2 syncOrder.
    let legacyCacheDir = directory.appending(path: "legacy-cache")
    try FileManager.default.createDirectory(at: legacyCacheDir, withIntermediateDirectories: true)
    let hashName = SHA256.hash(data: Data("user-ms".utf8)).map { String(format: "%02x", $0) }.joined()
    let legacyCacheFile = legacyCacheDir.appending(path: "\(hashName).json")
    let legacyPayload = """
    {
      "schemaVersion": 1,
      "accountUID": "user-ms",
      "cursor": "5",
      "savedAt": 786870000,
      "records": [
        {"id":"\(server.listID.uuidString.lowercased())","kind":"list","version":1,"value":{"title":"项目点子"}},
        {"id":"\(server.oldA.uuidString.lowercased())","kind":"task","version":1,"value":{"title":"ADVJS Task","status":"notStarted","listId":"\(server.listID.uuidString.lowercased())"}}
      ]
    }
    """
    try Data(legacyPayload.utf8).write(to: legacyCacheFile)

    let migratedStore = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending-legacy"),
      cacheDirectory: legacyCacheDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    migratedStore.restore()
    XCTAssertTrue(migratedStore.hasLoadedCache)
    XCTAssertEqual(migratedStore.tasks.map(\.title), ["ADVJS Task"])

    let migratedOK = await migratedStore.sync()
    XCTAssertTrue(migratedOK)
    let cursors = await server.syncCursorsSeen
    XCTAssertEqual(cursors.last, "0")
    let migratedOpenTitles = migratedStore.filteredAndSortedTasks(
      scope: .list(server.listID),
      search: "",
      includeCompleted: false
    ).open.map(\.0.title)
    XCTAssertEqual(migratedOpenTitles, ["手书 手绘视频", "云绘工具箱", "AI Task", "ADVJS Task"])

    let upgradedData = try Data(contentsOf: legacyCacheFile)
    let upgradedObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: upgradedData) as? [String: Any])
    XCTAssertEqual(upgradedObject["schemaVersion"] as? Int, 2)
    XCTAssertNotNil(upgradedObject["syncOrderByID"] as? [String: Any])
  }

  @MainActor
  func testAttachmentQuotaFetchRefreshDeleteAndUnavailable() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    XCTAssertTrue(
      YunleTodoClient.defaultAllowedObjectHosts.contains("yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com")
    )

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 8, height: 8)
    let pngSHA = TodoImagePreparer.sha256Hex(pngData)
    let attachmentID = "att_quota_test_1"

    actor MockQuotaServer {
      let taskID: UUID
      let attachmentID: String
      let pngData: Data
      let pngSHA: String
      var usedBytes: Int64 = 1024
      var quotaBytes: Int64 = 100 * 1024 * 1024
      var unavailable = false

      init(taskID: UUID, attachmentID: String, pngData: Data, pngSHA: String) {
        self.taskID = taskID
        self.attachmentID = attachmentID
        self.pngData = pngData
        self.pngSHA = pngSHA
      }

      func setUnavailable(_ flag: Bool) { unavailable = flag }

      func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let headers = ["Content-Type": "application/json", "Yunle-Todo-Subject": "user-quota"]
        let url = request.url!
        if url.host == "yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com",
           request.httpMethod == "PUT" {
          return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let path = url.path
        if request.httpMethod == "GET", path == "/v1/todos/attachments/quota" {
          if unavailable {
            let err = #"{"error":"attachments_unavailable","message":"disabled"}"#
            return (Data(err.utf8), HTTPURLResponse(url: url, statusCode: 501, httpVersion: nil, headerFields: headers)!)
          }
          let avail = max(Int64(0), quotaBytes - usedBytes)
          let over = usedBytes > quotaBytes
          let json = """
          {"quotaBytes":\(quotaBytes),"usedBytes":\(usedBytes),"reservedBytes":0,"availableBytes":\(avail),"isOverQuota":\(over),"membershipActive":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "cursor" })?.value ?? "0"
          let recordsJSON = cursorParam == "0"
            ? #"[{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Quota Task","status":"notStarted","importance":"normal"}}]"#
            : "[]"
          let json = #"{"records":\#(recordsJSON),"cursor":"1","hasMore":false}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "POST", path == "/v1/todos/tasks/\(taskID.uuidString.lowercased())/attachments/presign" {
          let expiresAt = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
          let json = """
          {"attachmentId":"\(attachmentID)","uploadUrl":"https://yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com/todo/u/\(attachmentID).png","method":"PUT","headers":{"Content-Type":"image/png","Content-Length":"\(pngData.count)"},"expiresAt":"\(expiresAt)"}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "POST", path == "/v1/todos/tasks/\(taskID.uuidString.lowercased())/attachments/\(attachmentID)/commit" {
          usedBytes += Int64(pngData.count)
          let attJSON = """
          {"id":"\(attachmentID)","name":"shot.png","contentType":"image/png","size":\(pngData.count),"sha256":"\(pngSHA)","width":8,"height":8}
          """
          let json = """
          {"attachment":\(attJSON),"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Quota Task","status":"notStarted","importance":"normal","attachments":[\(attJSON)]}}}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "DELETE", path == "/v1/todos/tasks/\(taskID.uuidString.lowercased())/attachments/\(attachmentID)" {
          usedBytes = max(0, usedBytes - Int64(pngData.count))
          let json = """
          {"record":{"id":"\(taskID.uuidString.lowercased())","kind":"task","version":3,"deletedAt":null,"value":{"title":"Quota Task","status":"notStarted","importance":"normal","attachments":[]}}}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let attachmentsDir = directory.appending(path: "attachments")
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-quota",
      label: "quota-user",
      access: "access-token-quota-12345",
      refresh: "refresh-token-quota-12345",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )

    let server = MockQuotaServer(taskID: taskID, attachmentID: attachmentID, pngData: pngData, pngSHA: pngSHA)
    let client = YunleTodoClient(transport: { try await server.handle($0) })
    let directQuota = try await client.fetchAttachmentQuota(access: "access-token-quota-12345", uid: "user-quota")
    XCTAssertEqual(directQuota, TodoAttachmentQuota(
      quotaBytes: 100 * 1024 * 1024,
      usedBytes: 1024,
      reservedBytes: 0,
      availableBytes: 100 * 1024 * 1024 - 1024,
      isOverQuota: false,
      membershipActive: false
    ))

    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: directory.appending(path: "cache"),
      attachmentsDirectory: attachmentsDir,
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )

    let synced = await store.sync()
    XCTAssertTrue(synced)
    await store.refreshAttachmentQuota()
    XCTAssertEqual(store.attachmentQuota?.usedBytes, 1024)

    @MainActor
    func waitUntilQuotaUsedBytes(_ expected: Int64, timeout: TimeInterval = 2.0) async -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while Date() < deadline {
        if store.attachmentQuota?.usedBytes == expected {
          return true
        }
        await Task.yield()
      }
      return store.attachmentQuota?.usedBytes == expected
    }

    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "shot.png", utTypeHint: .png)
    await store.uploadPreparedImages([prepared], to: taskID)
    let uploadedQuotaUpdated = await waitUntilQuotaUsedBytes(1024 + Int64(pngData.count))
    XCTAssertTrue(uploadedQuotaUpdated)
    XCTAssertEqual(store.attachmentQuota?.usedBytes, 1024 + Int64(pngData.count))

    guard let uploadedAttachment = store.records[taskID]?.cloudAttachments.first else {
      return XCTFail("Expected committed cloud attachment")
    }
    let deleted = await store.deleteCloudAttachment(uploadedAttachment, from: taskID)
    XCTAssertTrue(deleted)
    let deletedQuotaUpdated = await waitUntilQuotaUsedBytes(1024)
    XCTAssertTrue(deletedQuotaUpdated)
    XCTAssertEqual(store.attachmentQuota?.usedBytes, 1024)

    // 501 attachments_unavailable clears attachmentQuota silently without setting store.error
    await server.setUnavailable(true)
    await store.refreshAttachmentQuota()
    XCTAssertNil(store.attachmentQuota)
    XCTAssertNil(store.error)

    await server.setUnavailable(false)
    await store.refreshAttachmentQuota()
    XCTAssertNotNil(store.attachmentQuota)

    store.disconnect()
    XCTAssertNil(store.attachmentQuota)
  }

  @MainActor
  func testMigrateLocalAttachmentsToCloudDedupsAndStopsOnQuotaExceeded() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    func migratedUUID(listID: String, taskID: String) throws -> UUID {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      var bytes = Array(SHA256.hash(data: try encoder.encode(["yunlefun/microsoft-todo-backup", "task", listID, taskID])).prefix(16))
      bytes[6] = (bytes[6] & 0x0f) | 0x80
      bytes[8] = (bytes[8] & 0x0f) | 0xa0
      return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                         bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    let task1ID = try migratedUUID(listID: "ms-list-1", taskID: "ms-task-1")
    let task2ID = try migratedUUID(listID: "ms-list-1", taskID: "ms-task-2")
    let imgDup = makeSolidPNG(width: 4, height: 4)
    let imgFirst = makeSolidPNG(width: 6, height: 6)
    let imgSecond = makeSolidPNG(width: 9, height: 9)
    let imgThird = makeSolidPNG(width: 11, height: 11)
    let dupPrepared = try TodoImagePreparer.prepare(data: imgDup, suggestedFilename: "dup.png", utTypeHint: .png)
    let preparedFirst = try TodoImagePreparer.prepare(data: imgFirst, suggestedFilename: "first.png", utTypeHint: .png)

    let backupJSON = """
    {
      "version": 1,
      "format": "yunlefun/microsoft-todo-backup",
      "lists": [{
        "id": "ms-list-1",
        "tasks": [
          {
            "id": "ms-task-1",
            "attachments": [
              {"id":"att-dup","name":"dup.png","contentBytes":"\(dupPrepared.data.base64EncodedString())","sha256":"\(dupPrepared.sha256)","size":\(dupPrepared.data.count)},
              {"id":"att-1","name":"first.png","contentBytes":"\(imgFirst.base64EncodedString())","sha256":"\(TodoImagePreparer.sha256Hex(imgFirst))","size":\(imgFirst.count)},
              {"id":"att-pdf","name":"doc.pdf","contentBytes":"\(Data("%PDF-1.4".utf8).base64EncodedString())","sha256":"\(TodoImagePreparer.sha256Hex(Data("%PDF-1.4".utf8)))","size":8}
            ]
          },
          {
            "id": "ms-task-2",
            "attachments": [
              {"id":"att-2","name":"second.png","contentBytes":"\(imgSecond.base64EncodedString())","sha256":"\(TodoImagePreparer.sha256Hex(imgSecond))","size":\(imgSecond.count)},
              {"id":"att-3","name":"third.png","contentBytes":"\(imgThird.base64EncodedString())","sha256":"\(TodoImagePreparer.sha256Hex(imgThird))","size":\(imgThird.count)}
            ]
          }
        ]
      }]
    }
    """

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let backupURL = directory.appending(path: "backup.json")
    try Data(backupJSON.utf8).write(to: backupURL)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    actor MockMigrateServer {
      let task1ID: UUID
      let task2ID: UUID
      let dupPrepared: TodoPreparedImage
      let preparedFirst: TodoPreparedImage
      var presignCount = 0
      var committedVersion = 1
      var lastUploadedSize: Int64 = 0

      init(task1ID: UUID, task2ID: UUID, dupPrepared: TodoPreparedImage, preparedFirst: TodoPreparedImage) {
        self.task1ID = task1ID
        self.task2ID = task2ID
        self.dupPrepared = dupPrepared
        self.preparedFirst = preparedFirst
      }

      func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let headers = ["Content-Type": "application/json", "Yunle-Todo-Subject": "user-mig"]
        let url = request.url!
        if url.host == "todo-attachments.yunle.fun", request.httpMethod == "PUT" {
          lastUploadedSize = Int64(request.httpBody?.count ?? 0)
          return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let path = url.path
        if request.httpMethod == "GET", path == "/v1/todos/sync" {
          let cursorParam = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "cursor" })?.value ?? "0"
          let recordsJSON: String
          if cursorParam == "0" {
            let dupJSON = """
            {"id":"att_existing_dup","name":"dup.png","contentType":"image/png","size":\(dupPrepared.size),"sha256":"\(dupPrepared.sha256)","width":\(dupPrepared.width),"height":\(dupPrepared.height)}
            """
            recordsJSON = """
            [
              {"id":"\(task1ID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Task 1","status":"notStarted","importance":"normal","attachments":[\(dupJSON)]}},
              {"id":"\(task2ID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Task 2","status":"notStarted","importance":"normal"}}
            ]
            """
          } else {
            recordsJSON = "[]"
          }
          return (Data(#"{"records":\#(recordsJSON),"cursor":"1","hasMore":false}"#.utf8),
                  HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "GET", path == "/v1/todos/attachments/quota" {
          let isOver = presignCount >= 2
          let quota: Int64 = 100
          let used: Int64 = isOver ? 120 : lastUploadedSize
          let json = """
          {"quotaBytes":\(quota),"usedBytes":\(used),"reservedBytes":0,"availableBytes":\(max(0, quota - used)),"isOverQuota":\(isOver),"membershipActive":false}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "POST", path.hasSuffix("/attachments/presign") {
          presignCount += 1
          if presignCount == 2 {
            let err = #"{"error":"quota_exceeded","message":"full"}"#
            return (Data(err.utf8), HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: headers)!)
          }
          let expiresAt = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
          let json = """
          {"attachmentId":"att_mig_1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att_mig_1.png","method":"PUT","headers":{"Content-Type":"image/png","Content-Length":"\(preparedFirst.size)"},"expiresAt":"\(expiresAt)"}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        if request.httpMethod == "POST", path.hasSuffix("/commit") {
          committedVersion += 1
          let att1 = """
          {"id":"att_existing_dup","name":"dup.png","contentType":"image/png","size":\(dupPrepared.size),"sha256":"\(dupPrepared.sha256)","width":\(dupPrepared.width),"height":\(dupPrepared.height)}
          """
          let att2 = """
          {"id":"att_mig_1","name":"first.png","contentType":"image/png","size":\(preparedFirst.size),"sha256":"\(preparedFirst.sha256)","width":\(preparedFirst.width),"height":\(preparedFirst.height)}
          """
          let json = """
          {"attachment":\(att2),"record":{"id":"\(task1ID.uuidString.lowercased())","kind":"task","version":\(committedVersion),"deletedAt":null,"value":{"title":"Task 1","status":"notStarted","importance":"normal","attachments":[\(att1),\(att2)]}}}
          """
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        throw URLError(.badURL)
      }
    }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-mig",
      label: "mig-user",
      access: "access-token-mig-123456",
      refresh: "refresh-token-mig-123456",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let server = MockMigrateServer(task1ID: task1ID, task2ID: task2ID, dupPrepared: dupPrepared, preparedFirst: preparedFirst)
    let client = YunleTodoClient(transport: { try await server.handle($0) })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: directory.appending(path: "cache"),
      attachmentsDirectory: directory.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )

    let synced = await store.sync()
    XCTAssertTrue(synced)
    await store.linkMigrationBackup(backupURL)
    XCTAssertEqual(store.pendingMigrationImageCount, 3)

    let summary = await store.migrateLocalAttachmentsToCloud()
    XCTAssertEqual(summary, TodoMigrationUploadSummary(uploaded: 1, skippedDuplicates: 1, failed: 1, stoppedDueToQuota: true))
    let totalPresigns = await server.presignCount
    XCTAssertEqual(totalPresigns, 2)
    XCTAssertEqual(store.attachmentQuota?.isOverQuota, true)
    XCTAssertTrue(store.migrationUploadBannerIsError)
    XCTAssertNotNil(store.migrationUploadBannerMessage)
  }

  @MainActor
  func testAttachmentQuotaInvalidatesInFlightStaleGetAfterMutation() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor HeldQuotaServer {
      let taskID: UUID
      let pngData: Data
      let pngSHA: String
      var quotaGetCount = 0
      var usedBytes: Int64 = 1024
      private var firstQuotaStartedContinuation: CheckedContinuation<Void, Never>?
      private var releaseFirstQuotaContinuation: CheckedContinuation<Void, Never>?
      private var secondQuotaStartedContinuation: CheckedContinuation<Void, Never>?
      private var releaseSecondQuotaContinuation: CheckedContinuation<Void, Never>?

      init(taskID: UUID, pngData: Data, pngSHA: String) {
        self.taskID = taskID
        self.pngData = pngData
        self.pngSHA = pngSHA
      }

      func waitForFirstQuotaStart() async {
        if quotaGetCount >= 1 { return }
        await withCheckedContinuation { continuation in
          firstQuotaStartedContinuation = continuation
        }
      }

      func releaseFirstQuota() {
        releaseFirstQuotaContinuation?.resume()
        releaseFirstQuotaContinuation = nil
      }

      func waitForSecondQuotaStart() async {
        if quotaGetCount >= 2 { return }
        await withCheckedContinuation { continuation in
          secondQuotaStartedContinuation = continuation
        }
      }

      func releaseSecondQuota() {
        releaseSecondQuotaContinuation?.resume()
        releaseSecondQuotaContinuation = nil
      }

      func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let headers = ["Content-Type": "application/json", "Yunle-Todo-Subject": "user-held-quota"]
        let url = request.url!
        if url.host == "yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com",
           request.httpMethod == "PUT" {
          return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let path = url.path
        if request.httpMethod == "GET", path == "/v1/todos/sync" {
          let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "cursor" })?.value ?? "0"
          let recordsJSON = cursor == "0"
            ? #"[{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Held Quota","status":"notStarted","importance":"normal"}}]"#
            : "[]"
          return (Data(#"{"records":\#(recordsJSON),"cursor":"1","hasMore":false}"#.utf8),
                  HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "GET", path == "/v1/todos/attachments/quota" {
          quotaGetCount += 1
          let currentIndex = quotaGetCount
          if currentIndex == 1 {
            firstQuotaStartedContinuation?.resume()
            firstQuotaStartedContinuation = nil
            await withCheckedContinuation { continuation in
              releaseFirstQuotaContinuation = continuation
            }
            let staleJSON = #"{"quotaBytes":104857600,"usedBytes":1024,"reservedBytes":0,"availableBytes":104856576,"isOverQuota":false,"membershipActive":false}"#
            return (Data(staleJSON.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
          }
          if currentIndex == 2 {
            secondQuotaStartedContinuation?.resume()
            secondQuotaStartedContinuation = nil
            await withCheckedContinuation { continuation in
              releaseSecondQuotaContinuation = continuation
            }
          }
          let avail = max(Int64(0), 104_857_600 - usedBytes)
          let freshJSON = #"{"quotaBytes":104857600,"usedBytes":\#(usedBytes),"reservedBytes":0,"availableBytes":\#(avail),"isOverQuota":false,"membershipActive":false}"#
          return (Data(freshJSON.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/attachments/presign") {
          let expiresAt = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
          let json = #"{"attachmentId":"att_held_1","uploadUrl":"https://yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com/todo/u/att_held_1.png","method":"PUT","headers":{"Content-Type":"image/png","Content-Length":"\#(pngData.count)"},"expiresAt":"\#(expiresAt)"}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/commit") {
          usedBytes += Int64(pngData.count)
          let att = #"{"id":"att_held_1","name":"held.png","contentType":"image/png","size":\#(pngData.count),"sha256":"\#(pngSHA)","width":6,"height":6}"#
          let json = #"{"attachment":\#(att),"record":{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Held Quota","status":"notStarted","importance":"normal","attachments":[\#(att)]}}}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 6, height: 6)
    let pngSHA = TodoImagePreparer.sha256Hex(pngData)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-held-quota",
      label: "held-quota",
      access: "access-token-held-quota-123",
      refresh: "refresh-token-held-quota-123",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let server = HeldQuotaServer(taskID: taskID, pngData: pngData, pngSHA: pngSHA)
    let client = YunleTodoClient(transport: { try await server.handle($0) })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: directory.appending(path: "cache"),
      attachmentsDirectory: directory.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    let synced = await store.sync()
    XCTAssertTrue(synced)

    let staleRefresh = Task { @MainActor in
      await store.refreshAttachmentQuota()
    }
    await server.waitForFirstQuotaStart()

    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "held.png", utTypeHint: .png)
    await store.uploadPreparedImages([prepared], to: taskID)

    await server.releaseFirstQuota()
    await server.waitForSecondQuotaStart()
    // Stale pre-mutation GET #1 must NEVER be published even transiently before GET #2 resolves.
    XCTAssertNil(store.attachmentQuota)

    await server.releaseSecondQuota()
    await staleRefresh.value

    let expectedUsed = 1024 + Int64(pngData.count)
    let deadline = Date().addingTimeInterval(2.0)
    while Date() < deadline && store.attachmentQuota?.usedBytes != expectedUsed {
      await Task.yield()
    }
    let gets = await server.quotaGetCount
    XCTAssertGreaterThanOrEqual(gets, 2)
    XCTAssertEqual(store.attachmentQuota?.usedBytes, expectedUsed)
  }

  @MainActor
  func testExpiredReservationRegeneratesMutationIDOnRetry() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    actor ExpiredServer {
      let taskID: UUID
      let pngData: Data
      let pngSHA: String
      var presignMutationIDs: [String] = []
      var commitAttempts = 0

      init(taskID: UUID, pngData: Data, pngSHA: String) {
        self.taskID = taskID
        self.pngData = pngData
        self.pngSHA = pngSHA
      }

      func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let headers = ["Content-Type": "application/json", "Yunle-Todo-Subject": "user-exp"]
        let url = request.url!
        if url.host == "yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com",
           request.httpMethod == "PUT" {
          return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let path = url.path
        if request.httpMethod == "GET", path == "/v1/todos/sync" {
          let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "cursor" })?.value ?? "0"
          let recordsJSON = cursor == "0"
            ? #"[{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Exp Task","status":"notStarted","importance":"normal"}}]"#
            : "[]"
          return (Data(#"{"records":\#(recordsJSON),"cursor":"1","hasMore":false}"#.utf8),
                  HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "GET", path == "/v1/todos/attachments/quota" {
          let json = #"{"quotaBytes":104857600,"usedBytes":0,"reservedBytes":0,"availableBytes":104857600,"isOverQuota":false,"membershipActive":false}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/attachments/presign") {
          let bodyObj = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
          if let mid = bodyObj["mutationId"] as? String {
            presignMutationIDs.append(mid)
          }
          if presignMutationIDs.count == 2 {
            let err = #"{"error":"reservation_expired","message":"expired presign"}"#
            return (Data(err.utf8), HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: headers)!)
          }
          let attId = "att_exp_\(presignMutationIDs.count)"
          let expiresAt = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
          let json = #"{"attachmentId":"\#(attId)","uploadUrl":"https://yunlefun-todo-prod-1325586649.cos.ap-guangzhou.myqcloud.com/staging/u/\#(attId).png","method":"PUT","headers":{"Content-Type":"image/png","Content-Length":"\#(pngData.count)","x-cos-acl":"private"},"expiresAt":"\#(expiresAt)"}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/commit") {
          commitAttempts += 1
          if commitAttempts == 1 {
            let err = #"{"error":"reservation_expired","message":"expired commit"}"#
            return (Data(err.utf8), HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: headers)!)
          }
          let attId = "att_exp_\(presignMutationIDs.count)"
          let att = #"{"id":"\#(attId)","name":"exp.png","contentType":"image/png","size":\#(pngData.count),"sha256":"\#(pngSHA)","width":4,"height":4}"#
          let json = #"{"attachment":\#(att),"record":{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Exp Task","status":"notStarted","importance":"normal","attachments":[\#(att)]}}}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      }
    }

    let taskID = UUID()
    let pngData = makeSolidPNG(width: 4, height: 4)
    let pngSHA = TodoImagePreparer.sha256Hex(pngData)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-exp",
      label: "exp-user",
      access: "access-token-exp-12345",
      refresh: "refresh-token-exp-12345",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let server = ExpiredServer(taskID: taskID, pngData: pngData, pngSHA: pngSHA)
    let client = YunleTodoClient(transport: { try await server.handle($0) })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: directory.appending(path: "cache"),
      attachmentsDirectory: directory.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    let synced = await store.sync()
    XCTAssertTrue(synced)

    let prepared = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "exp.png", utTypeHint: .png)
    await store.uploadPreparedImages([prepared], to: taskID)
    guard let firstFailedID = store.attachmentUploads[taskID]?.first?.id else {
      return XCTFail("Expected failed upload card after 409 reservation_expired on commit")
    }
    await store.retryAttachmentUpload(firstFailedID, taskID: taskID)
    guard let secondFailedID = store.attachmentUploads[taskID]?.first?.id else {
      return XCTFail("Expected failed upload card after 409 reservation_expired on presign")
    }
    await store.retryAttachmentUpload(secondFailedID, taskID: taskID)

    let presignedIDs = await server.presignMutationIDs
    XCTAssertEqual(presignedIDs.count, 3)
    XCTAssertEqual(Set(presignedIDs).count, 3)
    XCTAssertEqual(store.records[taskID]?.cloudAttachments.count, 1)
  }

  @MainActor
  func testMigrationBannerDoesNotLeakAcrossAccountSwitch() async throws {
    final class Vault: YunleAccountStorage {
      var stored: YunleAccount?
      func load() throws -> YunleAccount? { stored }
      func save(_ account: YunleAccount) throws { stored = account }
      func remove() throws { stored = nil }
    }

    func migratedUUID(listID: String, taskID: String) throws -> UUID {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      var bytes = Array(SHA256.hash(data: try encoder.encode(["yunlefun/microsoft-todo-backup", "task", listID, taskID])).prefix(16))
      bytes[6] = (bytes[6] & 0x0f) | 0x80
      bytes[8] = (bytes[8] & 0x0f) | 0xa0
      return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                         bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    let taskID = try migratedUUID(listID: "ms-switch-list", taskID: "ms-switch-task")
    let img = makeSolidPNG(width: 5, height: 5)
    let prepared = try TodoImagePreparer.prepare(data: img, suggestedFilename: "switch.png", utTypeHint: .png)

    let backupJSON = """
    {"version":1,"format":"yunlefun/microsoft-todo-backup","lists":[{"id":"ms-switch-list","tasks":[{"id":"ms-switch-task","attachments":[{"id":"att-s1","name":"switch.png","contentBytes":"\(img.base64EncodedString())","sha256":"\(TodoImagePreparer.sha256Hex(img))","size":\(img.count)}]}]}]}
    """
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let backupURL = directory.appending(path: "backup-switch.json")
    try Data(backupJSON.utf8).write(to: backupURL)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }

    actor GatedSwitchServer {
      let taskID: UUID
      let prepared: TodoPreparedImage
      private var quotaCalls = 0
      private var quotaHoldStarted = false
      private var startedContinuation: CheckedContinuation<Void, Never>?
      private var releaseContinuation: CheckedContinuation<Void, Never>?

      init(taskID: UUID, prepared: TodoPreparedImage) {
        self.taskID = taskID
        self.prepared = prepared
      }

      func waitForQuotaHold() async {
        if quotaHoldStarted { return }
        await withCheckedContinuation { continuation in
          startedContinuation = continuation
        }
      }

      func releaseQuotaHold() {
        releaseContinuation?.resume()
        releaseContinuation = nil
      }

      func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let headers = ["Content-Type": "application/json", "Yunle-Todo-Subject": "user-mig-1"]
        let url = request.url!
        if url.host == "todo-attachments.yunle.fun", request.httpMethod == "PUT" {
          return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let path = url.path
        if request.httpMethod == "GET", path == "/v1/todos/sync" {
          let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "cursor" })?.value ?? "0"
          let recordsJSON = cursor == "0"
            ? #"[{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"value":{"title":"Switch Task","status":"notStarted","importance":"normal"}}]"#
            : "[]"
          return (Data(#"{"records":\#(recordsJSON),"cursor":"1","hasMore":false}"#.utf8),
                  HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/attachments/presign") {
          let expiresAt = TodoDateCoding.isoString(from: Date().addingTimeInterval(300))
          let json = #"{"attachmentId":"att_switch_1","uploadUrl":"https://todo-attachments.yunle.fun/todo/u/att_switch_1.png","method":"PUT","headers":{"Content-Type":"image/png","Content-Length":"\#(prepared.size)"},"expiresAt":"\#(expiresAt)"}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "POST", path.hasSuffix("/commit") {
          let att = #"{"id":"att_switch_1","name":"switch.png","contentType":"image/png","size":\#(prepared.size),"sha256":"\#(prepared.sha256)","width":\#(prepared.width),"height":\#(prepared.height)}"#
          let json = #"{"attachment":\#(att),"record":{"id":"\#(taskID.uuidString.lowercased())","kind":"task","version":2,"deletedAt":null,"value":{"title":"Switch Task","status":"notStarted","importance":"normal","attachments":[\#(att)]}}}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        if request.httpMethod == "GET", path == "/v1/todos/attachments/quota" {
          quotaCalls += 1
          if quotaCalls == 1 {
            quotaHoldStarted = true
            startedContinuation?.resume()
            startedContinuation = nil
            await withCheckedContinuation { continuation in
              releaseContinuation = continuation
            }
          }
          let json = #"{"quotaBytes":104857600,"usedBytes":\#(prepared.size),"reservedBytes":0,"availableBytes":\#(104_857_600 - prepared.size),"isOverQuota":false,"membershipActive":false}"#
          return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
        throw URLError(.badURL)
      }
    }

    let vault = Vault()
    vault.stored = YunleAccount(
      uid: "user-mig-1",
      label: "mig-1",
      access: "access-token-mig1-12345",
      refresh: "refresh-token-mig1-12345",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    let server = GatedSwitchServer(taskID: taskID, prepared: prepared)
    let client = YunleTodoClient(transport: { try await server.handle($0) })
    let store = YunleTodoStore(
      defaults: defaults,
      vault: vault,
      client: client,
      pendingDirectory: directory.appending(path: "pending"),
      cacheDirectory: directory.appending(path: "cache"),
      attachmentsDirectory: directory.appending(path: "attachments"),
      attachmentKeyStorage: MemoryTodoAttachmentKeyStorage(),
      reminders: TodoReminderScheduler(enabled: false)
    )
    let synced = await store.sync()
    XCTAssertTrue(synced)
    await store.linkMigrationBackup(backupURL)

    let migrationTask = Task { @MainActor in
      await store.migrateLocalAttachmentsToCloud()
    }
    await server.waitForQuotaHold()

    let nextAccount = YunleAccount(
      uid: "user-mig-2",
      label: "mig-2",
      access: "access-token-mig2-12345",
      refresh: "refresh-token-mig2-12345",
      expires: .now.addingTimeInterval(3600),
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    store.setAccount(nextAccount, clearNotifications: true)
    await server.releaseQuotaHold()
    _ = await migrationTask.value

    XCTAssertEqual(store.currentAccountUID, "user-mig-2")
    XCTAssertNil(store.migrationUploadBanner)
    XCTAssertNil(store.migrationUploadBannerMessage)
  }

  func testAttachmentQuotaAndSizesUseBinaryFormatting() throws {
    let normalizeSpaces: (String) -> String = { value in
      value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    let quota = TodoAttachmentQuota(
      quotaBytes: 100 * 1024 * 1024,
      usedBytes: -128,
      reservedBytes: 0,
      availableBytes: 100 * 1024 * 1024,
      isOverQuota: false,
      membershipActive: false
    )
    XCTAssertEqual(
      quota.formattedQuotaBytes,
      ByteCountFormatter.string(fromByteCount: 100 * 1024 * 1024, countStyle: .binary)
    )
    XCTAssertEqual(normalizeSpaces(quota.formattedQuotaBytes), "100 MB")
    XCTAssertNotEqual(
      quota.formattedQuotaBytes,
      ByteCountFormatter.string(fromByteCount: 100 * 1024 * 1024, countStyle: .file)
    )
    XCTAssertEqual(
      quota.formattedUsedBytes,
      ByteCountFormatter.string(fromByteCount: 0, countStyle: .binary)
    )

    let tenMiB = 10 * 1024 * 1024
    let sha = String(repeating: "a", count: 64)
    let attachmentJSON = """
    {"id":"att_1","name":"photo.png","contentType":"image/png","size":\(tenMiB),"sha256":"\(sha)"}
    """
    let attachment = try JSONDecoder().decode(TodoCloudAttachment.self, from: Data(attachmentJSON.utf8))
    XCTAssertEqual(
      attachment.formattedSize,
      ByteCountFormatter.string(fromByteCount: Int64(tenMiB), countStyle: .binary)
    )
    XCTAssertEqual(normalizeSpaces(attachment.formattedSize), "10 MB")

    let upload = TodoAttachmentUpload(
      id: UUID(),
      taskID: UUID(),
      filename: "photo.png",
      contentType: "image/png",
      size: tenMiB,
      sha256: sha,
      width: 100,
      height: 100,
      state: .uploading
    )
    XCTAssertEqual(
      upload.formattedSize,
      ByteCountFormatter.string(fromByteCount: Int64(tenMiB), countStyle: .binary)
    )

    let migrationFile = YunleMigrationFile(
      id: "mig-1",
      name: "backup.png",
      contentBytes: "",
      sha256: sha,
      size: 5 * 1024 * 1024
    )
    XCTAssertEqual(
      migrationFile.formattedSize,
      ByteCountFormatter.string(fromByteCount: 5 * 1024 * 1024, countStyle: .binary)
    )
    XCTAssertEqual(normalizeSpaces(migrationFile.formattedSize), "5 MB")

    let hundredMiB: Int64 = 100 * 1024 * 1024
    let emptyQuota = TodoAttachmentQuota(
      quotaBytes: hundredMiB,
      usedBytes: 0,
      reservedBytes: 0,
      availableBytes: hundredMiB,
      isOverQuota: false,
      membershipActive: false
    )
    XCTAssertEqual(emptyQuota.usageFraction, 0, accuracy: 0.0001)
    XCTAssertEqual(emptyQuota.usageLevel, .normal)

    let highQuota = TodoAttachmentQuota(
      quotaBytes: hundredMiB,
      usedBytes: 80 * 1024 * 1024,
      reservedBytes: 0,
      availableBytes: 20 * 1024 * 1024,
      isOverQuota: false,
      membershipActive: false
    )
    XCTAssertEqual(highQuota.usageFraction, 0.8, accuracy: 0.0001)
    XCTAssertEqual(highQuota.usageLevel, .high)

    let fullQuota = TodoAttachmentQuota(
      quotaBytes: hundredMiB,
      usedBytes: hundredMiB,
      reservedBytes: 0,
      availableBytes: 0,
      isOverQuota: false,
      membershipActive: false
    )
    XCTAssertEqual(fullQuota.usageFraction, 1.0, accuracy: 0.0001)
    XCTAssertEqual(fullQuota.usageLevel, .exceeded)

    let overQuota = TodoAttachmentQuota(
      quotaBytes: hundredMiB,
      usedBytes: 50 * 1024 * 1024,
      reservedBytes: 0,
      availableBytes: 0,
      isOverQuota: true,
      membershipActive: false
    )
    XCTAssertEqual(overQuota.usageFraction, 0.5, accuracy: 0.0001)
    XCTAssertEqual(overQuota.usageLevel, .exceeded)

    let zeroCapIdle = TodoAttachmentQuota(
      quotaBytes: 0,
      usedBytes: 0,
      reservedBytes: 0,
      availableBytes: 0,
      isOverQuota: false,
      membershipActive: false
    )
    XCTAssertEqual(zeroCapIdle.usageFraction, 0, accuracy: 0.0001)
    XCTAssertEqual(zeroCapIdle.usageLevel, .normal)

    let zeroCapUsed = TodoAttachmentQuota(
      quotaBytes: 0,
      usedBytes: 1024,
      reservedBytes: 0,
      availableBytes: 0,
      isOverQuota: true,
      membershipActive: false
    )
    XCTAssertEqual(zeroCapUsed.usageFraction, 1.0, accuracy: 0.0001)
    XCTAssertEqual(zeroCapUsed.usageLevel, .exceeded)
  }

  private func makeSolidPNG(width: Int, height: Int) -> Data {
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
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemGreen.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
  }
}
