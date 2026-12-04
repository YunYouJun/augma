import AppKit
import CryptoKit
import SwiftUI
import UserNotifications
import XCTest
@testable import AugmaDesktopDemo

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
    let capturedMutation = try allRequests.compactMap { req -> YunleTodoMutation? in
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
}
