import Combine
import CryptoKit
import Foundation
import Security

@MainActor
protocol YunleAccountStorage {
  func load() throws -> YunleAccount?
  func save(_ account: YunleAccount) throws
  func remove() throws
}

struct YunleAccountKeychain: YunleAccountStorage {
  private let item = "better-auth-todo-session"
  private var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "cn.yunyoujun.augma.desktop-demo") + ".yunle-todo",
     kSecAttrAccount as String: item]
  }

  func load() throws -> YunleAccount? {
    var request = query
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw keychainError }
    return try JSONDecoder().decode(YunleAccount.self, from: data)
  }

  func save(_ account: YunleAccount) throws {
    let data = try JSONEncoder().encode(account)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw keychainError }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw keychainError }
  }

  func remove() throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError }
  }

  private var keychainError: CaptureError { .message(String(appLocalized: "无法访问云乐坊登录的钥匙串。")) }
}

struct TodoRecurringUndoBanner: Equatable, Identifiable {
  let id = UUID()
  let originalTaskID: UUID
  let originalTaskVersion: Int
  let originalValue: [String: TodoJSON]
  let createdTaskID: UUID
  let nextDueDate: Date
  let completeMutationID: UUID
  let createMutationID: UUID
}

struct TodoSuggestionsBundle: Equatable {
  let yesterdayMyDay: [YunleTodoRecord]
  let dueOrOverdue: [YunleTodoRecord]
  let recentOrImportant: [YunleTodoRecord]

  var isEmpty: Bool {
    yesterdayMyDay.isEmpty && dueOrOverdue.isEmpty && recentOrImportant.isEmpty
  }
}

struct TodoPlannedSection: Identifiable {
  let bucket: TodoPlannedBucket
  let tasks: [YunleTodoRecord]
  var id: Int { bucket.id }
}

struct TodoDraftSnapshot: Equatable {
  var title: String?
  var note: String?
  var editingHTML: Bool = false
  var stepRenameID: String?
  var stepRenameTitle: String?

  var isEmpty: Bool {
    title == nil && note == nil && stepRenameID == nil
  }
}

@MainActor
final class YunleTodoStore: ObservableObject {
  @Published private(set) var accountLabel: String?
  @Published private(set) var syncing = false
  @Published private(set) var working = false
  @Published private(set) var draining = false
  @Published private(set) var error: String?
  @Published private(set) var records: [UUID: YunleTodoRecord] = [:]
  @Published private(set) var pendingQueue: [TodoQueuedMutation] = []
  @Published private(set) var queueErrorPaused = false
  @Published private(set) var migrationFiles: [UUID: [YunleMigrationFile]] = [:]
  @Published private(set) var migrationBackupToken = ""
  @Published private(set) var migrationBackupNeedsReselect = false
  @Published private(set) var listGroups: [TodoListGroup] = []
  @Published private(set) var currentDayKey: String = TodoDateCoding.localDayString(for: .now)
  @Published var pendingFocusTaskID: UUID?
  @Published var undoRecurringBanner: TodoRecurringUndoBanner?

  /// Persistent default list ID for Quick Capture (`YunleCaptureControls`).
  @Published var selectedListID = "" {
    didSet { if let uid = account?.uid { defaults.set(selectedListID, forKey: "yunleTodoList.\(uid)") } }
  }

  let reminders: TodoReminderScheduler
  private var flushDraftHandlers: [UUID: () -> Bool] = [:]
  private var retainedUnsavedDrafts: [String: [UUID: TodoDraftSnapshot]] = [:]

  var connected: Bool { accountLabel != nil }
  var currentAccountUID: String? { account?.uid }
  var lists: [YunleTodoRecord] {
    records.values
      .filter { $0.kind == .list && $0.deletedAt == nil }
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
  }
  var tasks: [YunleTodoRecord] {
    records.values
      .filter { $0.kind == .task && $0.deletedAt == nil }
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
  }

  var canRetry: Bool { (queueErrorPaused && !pendingQueue.isEmpty) || pendingFileUnavailable }
  var pendingCount: Int { pendingQueue.count }

  private(set) var hasSynced = false
  private var serverRecords: [UUID: YunleTodoRecord] = [:]
  private var account: YunleAccount?
  private var cursor = "0"
  private var revision = UUID()
  private var restored = false
  private var refreshTask: Task<YunleAccount, Error>?
  private var activeSyncTask: Task<Bool, Never>?
  private var drainTask: Task<Bool, Never>?
  private var drainTaskID: UUID?
  private var needsResync = false
  private var pendingFileUnavailable = false
  private var occurrenceSuccessors: [String: UUID] = [:]
  private var pendingNotificationActions: [(taskID: UUID, accountUID: String, reminderISO: String, action: TodoNotificationAction, receivedAt: Date)] = []
  private let vault: any YunleAccountStorage
  private let client: YunleTodoClient
  private let defaults: UserDefaults
  private let pendingDirectory: URL

  init(defaults: UserDefaults = .standard,
       vault: any YunleAccountStorage = YunleAccountKeychain(),
       client: YunleTodoClient? = nil,
       pendingDirectory: URL = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-pending"),
       reminders: TodoReminderScheduler? = nil) {
    self.defaults = defaults
    self.vault = vault
    self.pendingDirectory = pendingDirectory
    self.reminders = reminders ?? TodoReminderScheduler()
    self.client = client ?? YunleTodoClient()
  }

  // MARK: - Account Lifecycle & Auth

  func restore() {
    guard !restored else { return }
    error = nil
    do {
      if let saved = try vault.load(), saved.matchesIssuer {
        setAccount(saved, clearNotifications: false)
      }
      restored = true
    } catch {
      self.error = error.localizedDescription
    }
  }

  func disconnect() {
    do {
      try vault.remove()
      setAccount(nil, clearNotifications: true)
      error = nil
    } catch { self.error = error.localizedDescription }
  }

  func signIn() async {
    guard !working else { return }
    restore()
    let expectedRevision = revision
    working = true
    defer { working = false }
    do {
      let next = try await YunleTodoOAuth(transport: client.transport).login()
      guard expectedRevision == revision else { return }
      _ = try await client.page("0", access: next.access, uid: next.uid)
      guard revision == expectedRevision else { return }
      try vault.save(next)
      setAccount(next, clearNotifications: account?.uid != next.uid)
      error = nil
      await sync()
    } catch { if revision == expectedRevision { self.error = error.localizedDescription } }
  }

  private func setAccount(_ new: YunleAccount?, clearNotifications: Bool) {
    refreshTask?.cancel()
    refreshTask = nil
    activeSyncTask?.cancel()
    activeSyncTask = nil
    drainTask?.cancel()
    drainTask = nil
    drainTaskID = nil
    revision = UUID()
    account = new
    accountLabel = new?.label
    serverRecords = [:]
    records = [:]
    pendingQueue = []
    queueErrorPaused = false
    pendingFileUnavailable = false
    draining = false
    needsResync = false
    migrationFiles = [:]
    migrationBackupToken = ""
    migrationBackupNeedsReselect = false
    listGroups = []
    occurrenceSuccessors = [:]
    pendingNotificationActions = []
    undoRecurringBanner = nil
    retainedUnsavedDrafts.removeAll()
    cursor = "0"
    hasSynced = false
    syncing = false
    TodoAttachmentPreviewer.shared.invalidateSession()
    if clearNotifications {
      reminders.clearAllTodoNotifications()
    }
    selectedListID = new.flatMap { defaults.string(forKey: "yunleTodoList.\($0.uid)") } ?? ""
    if let uid = new?.uid {
      loadGroups(uid)
      loadOccurrenceSuccessors(uid)
      loadPending(uid)
      restoreMigrationFiles(uid)
    }
  }

  // MARK: - Pending Queue Persistence & Drain

  private func pendingFile(_ uid: String) -> URL {
    let name = SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
    return pendingDirectory.appending(path: name).appendingPathExtension("json")
  }

  private func loadPending(_ uid: String) {
    let url = pendingFile(uid)
    do {
      let data = try Data(contentsOf: url)
      if let queue = try? JSONDecoder().decode([TodoQueuedMutation].self, from: data) {
        pendingQueue = queue
      } else {
        let legacy = try JSONDecoder().decode(YunleTodoMutation.self, from: data)
        pendingQueue = [TodoQueuedMutation(legacy: legacy)]
      }
      pendingFileUnavailable = false
      queueErrorPaused = !pendingQueue.isEmpty
      rebuildEffectiveRecords()
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      pendingQueue = []
      pendingFileUnavailable = false
      queueErrorPaused = false
    } catch {
      pendingQueue = []
      pendingFileUnavailable = true
      self.error = String(appLocalized: "无法读取待发送的更改。")
    }
  }

  private func savePendingQueue(_ queue: [TodoQueuedMutation], uid: String) throws {
    let url = pendingFile(uid)
    if !queue.isEmpty {
      try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try JSONEncoder().encode(queue).write(to: url, options: [.atomic])
    } else {
      do { try FileManager.default.removeItem(at: url) }
      catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
    pendingQueue = queue
  }

  private func rebuildEffectiveRecords() {
    var effective = serverRecords
    for item in pendingQueue {
      let base = effective[item.recordID]
      switch item.operation {
      case .create(let fields):
        effective[item.recordID] = YunleTodoRecord(id: item.recordID, kind: item.kind, version: 0, value: fields, deletedAt: nil)
      case .patch:
        guard let base, base.deletedAt == nil else { continue }
        let merged = item.operation.applying(to: base.value)
        effective[item.recordID] = YunleTodoRecord(
          id: item.recordID,
          kind: item.kind,
          version: base.version,
          value: merged,
          deletedAt: nil
        )
      case .delete:
        effective.removeValue(forKey: item.recordID)
      }
    }
    records = effective
    reconcileGroupsFromLists()
  }

  private func enqueue(_ mutations: [TodoQueuedMutation], triggerDrain: Bool = true) -> Bool {
    guard let uid = account?.uid, !pendingFileUnavailable, !mutations.isEmpty else { return false }
    let nextQueue = pendingQueue + mutations
    do {
      try savePendingQueue(nextQueue, uid: uid)
      queueErrorPaused = false
      error = nil
      rebuildEffectiveRecords()
      reconcileReminders()
      if triggerDrain {
        startDrainIfNeeded()
      }
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  private func startDrainIfNeeded() {
    guard drainTask == nil, !pendingQueue.isEmpty, !queueErrorPaused, !pendingFileUnavailable, account != nil else { return }
    let workerID = UUID()
    drainTaskID = workerID
    drainTask = Task<Bool, Never> { [weak self] in
      guard let self else { return false }
      return await self.runDrainLoop(workerID: workerID)
    }
  }

  @discardableResult
  func waitForQueueDrain() async -> Bool {
    startDrainIfNeeded()
    guard let task = drainTask else {
      return pendingQueue.isEmpty && !queueErrorPaused && !pendingFileUnavailable
    }
    return await task.value
  }

  private func runDrainLoop(workerID: UUID) async -> Bool {
    defer {
      if drainTaskID == workerID {
        drainTask = nil
        drainTaskID = nil
        draining = false
      }
    }
    guard let uid = account?.uid else { return false }
    let expectedRevision = revision
    draining = true
    var workerSucceeded = true

    while expectedRevision == revision, let head = pendingQueue.first, !queueErrorPaused {
      let frozen: YunleTodoMutation
      if let existing = head.frozenRequest {
        frozen = existing
      } else {
        if !head.operation.isCreate {
          if serverRecords[head.recordID] == nil && !hasSynced {
            let syncOK = await sync()
            guard expectedRevision == revision else { return false }
            guard syncOK else {
              queueErrorPaused = true
              return false
            }
          }
          let baseRecord = serverRecords[head.recordID]
          if baseRecord == nil || baseRecord?.deletedAt != nil {
            if hasSynced {
              dropMutationAndDependents(head.mutationId, uid: uid)
              workerSucceeded = false
              continue
            } else {
              queueErrorPaused = true
              return false
            }
          }
        }
        let baseRecord = serverRecords[head.recordID]
        let targetVersion = head.operation.isCreate ? 0 : (baseRecord?.version ?? 0)
        let resolvedValue = head.operation.applying(to: baseRecord?.value)
        let built = YunleTodoMutation(
          mutationId: head.mutationId,
          id: head.recordID,
          kind: head.kind,
          version: targetVersion,
          value: resolvedValue
        )
        var updatedQueue = pendingQueue
        updatedQueue[0].frozenRequest = built
        do {
          try savePendingQueue(updatedQueue, uid: uid)
        } catch {
          self.error = error.localizedDescription
          queueErrorPaused = true
          return false
        }
        frozen = built
      }

      do {
        let serverRecord = try await authorized { try await client.mutate(frozen, access: $0.access) }
        guard serverRecord.id == frozen.id, serverRecord.kind == frozen.kind else {
          throw YunleTodoError(status: 502, code: nil)
        }
        guard expectedRevision == revision, pendingQueue.first?.mutationId == head.mutationId else {
          return false
        }
        mergeServerRecord(serverRecord)
        var remaining = pendingQueue
        remaining.removeFirst()
        do {
          try savePendingQueue(remaining, uid: uid)
        } catch {
          self.error = error.localizedDescription
          queueErrorPaused = true
          rebuildEffectiveRecords()
          return false
        }
        rebuildEffectiveRecords()
        reconcileReminders()
      } catch is CancellationError {
        return false
      } catch let err as YunleTodoError where [400, 409, 413].contains(err.status) {
        guard expectedRevision == revision, pendingQueue.first?.mutationId == head.mutationId else {
          return false
        }
        dropMutationAndDependents(head.mutationId, uid: uid)
        workerSucceeded = false
        if err.status == 409 {
          let refreshOK = await sync(forceResync: true)
          guard expectedRevision == revision else { return false }
          if !refreshOK {
            queueErrorPaused = true
            return false
          }
        }
        if expectedRevision == revision {
          self.error = err.localizedDescription
        }
      } catch {
        guard expectedRevision == revision else { return false }
        queueErrorPaused = true
        self.error = error.localizedDescription
        return false
      }
    }

    return workerSucceeded && pendingQueue.isEmpty && !queueErrorPaused
  }

  private func dropMutationAndDependents(_ rootID: UUID, uid: String) {
    var removed: Set<UUID> = [rootID]
    var changed = true
    while changed {
      changed = false
      for item in pendingQueue where !removed.contains(item.mutationId) {
        if let dep = item.dependsOn, removed.contains(dep) {
          removed.insert(item.mutationId)
          changed = true
        }
      }
    }
    let filtered = pendingQueue.filter { !removed.contains($0.mutationId) }
    do {
      try savePendingQueue(filtered, uid: uid)
      rebuildEffectiveRecords()
      reconcileReminders()
    } catch {
      self.error = error.localizedDescription
      queueErrorPaused = true
    }
  }

  // MARK: - Migration Backup (Security-Scoped Bookmarks)

  func linkMigrationBackup(_ url: URL) async {
    guard let uid = account?.uid, !working else { return }
    let expected = revision
    working = true
    defer { working = false }
    do {
      let indexed = try await Task.detached { try YunleMigrationFile.readBackup(url) }.value
      guard expected == revision else { return }
      if let bookmark = YunleMigrationFile.createBookmark(for: url),
         let encoded = try? JSONEncoder().encode(bookmark) {
        defaults.set(encoded, forKey: "yunleTodoMigrationBookmark.\(uid)")
      }
      defaults.set(url.path(percentEncoded: false), forKey: "yunleTodoMigrationBackup.\(uid)")
      migrationBackupToken = UUID().uuidString.lowercased()
      migrationBackupNeedsReselect = false
      migrationFiles = indexed
      TodoAttachmentPreviewer.shared.invalidateSession()
      error = nil
    } catch {
      if expected == revision { self.error = error.localizedDescription }
    }
  }

  private func restoreMigrationFiles(_ uid: String) {
    let bookmarkData = defaults.data(forKey: "yunleTodoMigrationBookmark.\(uid)")
    let legacyPath = defaults.string(forKey: "yunleTodoMigrationBackup.\(uid)")
    guard bookmarkData != nil || legacyPath != nil else { return }
    let expected = revision
    Task {
      var resolvedURL: URL?
      var releaseAccess: (() -> Void)?
      if let bookmarkData,
         let bookmark = try? JSONDecoder().decode(YunleMigrationFile.Bookmark.self, from: bookmarkData),
         let resolved = YunleMigrationFile.resolveBookmark(bookmark) {
        resolvedURL = resolved.url
        releaseAccess = resolved.release
      } else if let legacyPath {
        resolvedURL = URL(filePath: legacyPath)
      }
      guard let url = resolvedURL else {
        if expected == revision {
          migrationBackupNeedsReselect = true
        }
        return
      }
      defer { releaseAccess?() }
      do {
        let indexed = try await Task.detached { try YunleMigrationFile.readBackup(url) }.value
        if expected == revision {
          migrationFiles = indexed
          migrationBackupToken = UUID().uuidString.lowercased()
          migrationBackupNeedsReselect = false
        }
      } catch {
        if expected == revision {
          migrationBackupNeedsReselect = true
        }
      }
    }
  }

  // MARK: - Auth & Sync Transport

  private func access(force: Bool = false) async throws -> YunleAccount {
    restore()
    guard let current = account else { throw YunleTodoError(status: 401, code: nil) }
    if !force && current.expires > .now.addingTimeInterval(60) { return current }
    if let refreshTask { return try await refreshTask.value }
    let expected = revision
    let task = Task {
      let updated = try await YunleTodoOAuth(transport: client.transport).refresh(current)
      guard expected == revision, !Task.isCancelled else { throw CancellationError() }
      try vault.save(updated)
      account = updated
      return updated
    }
    refreshTask = task
    defer { if revision == expected { refreshTask = nil } }
    return try await task.value
  }

  func authorized<T>(_ action: (YunleAccount) async throws -> T) async throws -> T {
    restore()
    let expected = revision
    let session = try await access()
    guard expected == revision else { throw CancellationError() }
    let result: T
    do { result = try await action(session) }
    catch let error as YunleTodoError where error.status == 401 {
      guard expected == revision else { throw CancellationError() }
      let updated = try await access(force: account?.access == session.access)
      guard expected == revision else { throw CancellationError() }
      result = try await action(updated)
    }
    guard expected == revision else { throw CancellationError() }
    return result
  }

  @discardableResult
  func sync(forceResync: Bool = false) async -> Bool {
    restore()
    if forceResync { needsResync = true }
    guard connected else { return false }
    if let existing = activeSyncTask {
      if forceResync { needsResync = true }
      return await existing.value
    }
    let task = Task<Bool, Never> { [weak self] in
      guard let self else { return false }
      return await self.runSyncLoop()
    }
    activeSyncTask = task
    return await task.value
  }

  private func runSyncLoop() async -> Bool {
    let expected = revision
    syncing = true
    error = nil
    defer {
      if revision == expected {
        syncing = false
        activeSyncTask = nil
      }
    }

    var succeeded = false
    repeat {
      needsResync = false
      do {
        var next = cursor
        var page: YunleTodoPage
        repeat {
          page = try await authorized { try await client.page(next, access: $0.access, uid: $0.uid) }
          guard expected == revision else { return false }
          guard let previous = Int64(next), let incoming = Int64(page.cursor), incoming >= previous,
                !page.hasMore || incoming > previous else { throw YunleTodoError(status: 502, code: nil) }
          for record in page.records { mergeServerRecord(record) }
          next = page.cursor
          cursor = next
        } while page.hasMore
        hasSynced = true
        succeeded = true
        rebuildEffectiveRecords()
        reconcileReminders()
        processPendingNotificationActions()
      } catch is CancellationError {
        return false
      } catch {
        succeeded = false
        if revision == expected { self.error = error.localizedDescription }
        break
      }
    } while needsResync && expected == revision

    if expected == revision && !pendingQueue.isEmpty && !queueErrorPaused {
      startDrainIfNeeded()
    }
    return succeeded
  }

  private func mergeServerRecord(_ record: YunleTodoRecord) {
    if let previous = serverRecords[record.id], previous.version > record.version { return }
    serverRecords[record.id] = record
  }

  // MARK: - Quick Capture Delivery Contract

  func deliveryTarget() -> CaptureDelivery {
    restore()
    return .init(destination: .yunleTodo, listID: selectedListID.isEmpty ? nil : selectedListID,
                 accountID: account?.uid, mutationID: UUID())
  }

  func prepare(_ delivery: CaptureDelivery) throws -> CaptureDelivery {
    restore()
    guard let account else { throw YunleTodoError(status: 401, code: nil) }
    if let bound = delivery.accountID, bound != account.uid {
      throw CaptureError.message(String(appLocalized: "这条记录属于另一个云乐坊账号，请切回原账号后重试。"))
    }
    var updated = delivery
    updated.accountID = account.uid
    if updated.mutationID == nil { updated.mutationID = UUID() }
    return updated
  }

  func deliver(_ note: QuickNote) async throws -> CaptureReceipt {
    guard let delivery = note.delivery, let mutationId = delivery.mutationID,
          let expectedAccountUID = delivery.accountID, expectedAccountUID == account?.uid else {
      throw YunleTodoError(status: 403, code: nil)
    }
    let expectedRevision = revision
    if let listIDString = delivery.listID,
       let listUUID = UUID(uuidString: listIDString),
       pendingQueue.contains(where: { $0.recordID == listUUID && $0.kind == .list }) {
      _ = await waitForQueueDrain()
      guard expectedRevision == revision, account?.uid == expectedAccountUID else {
        throw CaptureError.uncertain
      }
      if serverRecords[listUUID] == nil || serverRecords[listUUID]?.deletedAt != nil {
        throw CaptureError.uncertain
      }
    }
    guard expectedRevision == revision, account?.uid == expectedAccountUID else {
      throw CaptureError.uncertain
    }
    let value = try taskValue(note.text, list: delivery.listID, createdAt: note.createdAt)
    let operation = YunleTodoMutation(mutationId: mutationId, id: note.id, kind: .task, version: 0, value: value)
    do {
      let record = try await authorized { try await client.mutate(operation, access: $0.access) }
      guard record.id == note.id, record.kind == .task else {
        throw CaptureError.uncertain
      }
      guard expectedRevision == revision else {
        throw CaptureError.uncertain
      }
      mergeServerRecord(record)
      rebuildEffectiveRecords()
      reconcileReminders()
      return .init(destination: .yunleTodo, remoteID: record.id.uuidString.lowercased())
    } catch let error as YunleTodoError where (400..<500).contains(error.status) && error.status != 429 { throw error }
    catch { throw CaptureError.uncertain }
  }

  private func taskValue(_ text: String, list: String?, createdAt: Date) throws -> [String: TodoJSON] {
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = clean.split(whereSeparator: \.isNewline).first, !first.isEmpty else {
      throw YunleTodoError(status: 400, code: nil)
    }
    let title = String(first.prefix(512))
    var value: [String: TodoJSON] = [
      "title": .string(title),
      "status": .string("notStarted"),
      "createdDateTime": .string(TodoDateCoding.isoString(from: createdAt)),
    ]
    if title != clean { value["body"] = .object(["contentType": .string("text"), "content": .string(clean)]) }
    if let list { value["listId"] = .string(list) }
    return value
  }

  // MARK: - Legacy Async Mutation Entrypoints (Preserved for Compatibility)

  func create(kind: YunleTodoRecord.Kind, value: [String: TodoJSON]) async -> Bool {
    guard account != nil, !pendingFileUnavailable else { return false }
    let op = TodoQueuedMutation(recordID: UUID(), kind: kind, operation: .create(value))
    guard enqueue([op], triggerDrain: false) else { return false }
    return await waitForQueueDrain()
  }

  func update(_ record: YunleTodoRecord, value: [String: TodoJSON]?) async -> Bool {
    guard account != nil, !pendingFileUnavailable else { return false }
    let op: TodoQueuedMutation
    if let value {
      op = TodoQueuedMutation(
        recordID: record.id,
        kind: record.kind,
        operation: .patch(value.mapValues { .set($0) }),
        frozenRequest: YunleTodoMutation(
          mutationId: UUID(),
          id: record.id,
          kind: record.kind,
          version: record.version,
          value: value
        )
      )
    } else {
      op = TodoQueuedMutation(
        recordID: record.id,
        kind: record.kind,
        operation: .delete,
        frozenRequest: YunleTodoMutation(
          mutationId: UUID(),
          id: record.id,
          kind: record.kind,
          version: record.version,
          value: nil
        )
      )
    }
    guard enqueue([op], triggerDrain: false) else { return false }
    return await waitForQueueDrain()
  }

  func retry() async {
    guard let uid = account?.uid else { return }
    error = nil
    if pendingFileUnavailable { loadPending(uid) }
    guard !pendingFileUnavailable else { return }
    queueErrorPaused = false
    _ = flushDrafts()
    _ = await waitForQueueDrain()
  }

  // MARK: - Optimistic Task & List Actions

  @discardableResult
  func createTask(title: String,
                  listID: UUID? = nil,
                  important: Bool = false,
                  dueDate: Date? = nil,
                  reminderDate: Date? = nil,
                  inMyDay: Bool = false,
                  recurrence: TodoRecurrenceRule? = nil,
                  note: String? = nil,
                  now: Date = .now) -> UUID? {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, account != nil else { return nil }
    let taskID = UUID()
    var fields: [String: TodoJSON] = [
      "title": .string(String(clean.prefix(512))),
      "status": .string("notStarted"),
      "createdDateTime": .string(TodoDateCoding.isoString(from: now)),
    ]
    if let listID { fields["listId"] = .string(listID.uuidString.lowercased()) }
    if important { fields["importance"] = .string("high") }
    if let dueDate { fields["dueDateTime"] = TodoDateCoding.makeDueDateTimeValue(from: dueDate) }
    if let reminderDate {
      fields["isReminderOn"] = .bool(true)
      fields["reminderDateTime"] = TodoDateCoding.makeReminderDateTimeValue(from: reminderDate)
    }
    if inMyDay {
      fields["myDayDate"] = .string(TodoDateCoding.localDayString(for: now))
      fields["myDayAddedAt"] = .string(TodoDateCoding.isoString(from: now))
    }
    if let recurrence { fields["recurrence"] = recurrence.jsonValue }
    if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      fields["body"] = .object(["contentType": .string("text"), "content": .string(note)])
    }
    let dependsOn = listID.flatMap { id in pendingQueue.last(where: { $0.recordID == id && $0.kind == .list })?.mutationId }
    let op = TodoQueuedMutation(recordID: taskID, kind: .task, operation: .create(fields), dependsOn: dependsOn)
    guard enqueue([op]) else { return nil }
    return taskID
  }

  @discardableResult
  func patchTask(_ id: UUID, patch: [String: TodoPatchValue], dependsOn: UUID? = nil) -> Bool {
    guard let task = records[id], task.kind == .task, task.deletedAt == nil, !patch.isEmpty else { return false }
    let op = TodoQueuedMutation(recordID: id, kind: .task, operation: .patch(patch), dependsOn: dependsOn)
    return enqueue([op])
  }

  func deleteTask(_ id: UUID) {
    guard let task = records[id], task.kind == .task else { return }
    if undoRecurringBanner?.createdTaskID == id || undoRecurringBanner?.originalTaskID == id {
      undoRecurringBanner = nil
    }
    _ = enqueue([TodoQueuedMutation(recordID: id, kind: .task, operation: .delete)])
  }

  func toggleCompletion(_ id: UUID, now: Date = .now) {
    guard let task = records[id], task.kind == .task else { return }
    let completing = !task.completed
    let patch: [String: TodoPatchValue] = [
      "status": .set(.string(completing ? "completed" : "notStarted")),
      "completedDateTime": completing ? .set(TodoDateCoding.makeReminderDateTimeValue(from: now)) : .remove,
    ]
    let dueOccurrenceKey = task.dueDate().map { TodoDateCoding.localDayString(for: $0) } ?? "none"
    let occurrenceKey = recurrenceOccurrenceKey(for: task)
    let deterministicID = YunleTodoRecord.deterministicSuccessorID(taskID: id, occurrenceKey: dueOccurrenceKey)
    let existingSuccessor = (occurrenceSuccessors[occurrenceKey].flatMap { records[$0] }) ?? records[deterministicID]
    if completing,
       existingSuccessor == nil || existingSuccessor?.deletedAt != nil,
       let next = TodoRecurrenceEngine.nextOccurrence(for: task, completedAt: now) {
      let completeMutationID = UUID()
      let createMutationID = UUID()
      let nextTaskID = deterministicID
      var nextFields = next.taskValue
      nextFields["recurrenceOrigin"] = .object([
        "taskId": .string(id.uuidString.lowercased()),
        "occurrence": .string(dueOccurrenceKey),
      ])
      let completeOp = TodoQueuedMutation(
        mutationId: completeMutationID,
        recordID: id,
        kind: .task,
        operation: .patch(patch)
      )
      let createOp = TodoQueuedMutation(
        mutationId: createMutationID,
        recordID: nextTaskID,
        kind: .task,
        operation: .create(nextFields),
        dependsOn: completeMutationID
      )
      if enqueue([completeOp, createOp]) {
        occurrenceSuccessors[occurrenceKey] = nextTaskID
        if let uid = account?.uid { saveOccurrenceSuccessors(uid) }
        undoRecurringBanner = TodoRecurringUndoBanner(
          originalTaskID: id,
          originalTaskVersion: task.version,
          originalValue: task.value ?? [:],
          createdTaskID: nextTaskID,
          nextDueDate: next.dueDate,
          completeMutationID: completeMutationID,
          createMutationID: createMutationID
        )
      }
      return
    }
    _ = patchTask(id, patch: patch)
  }

  func undoRecurringCompletion() {
    guard let banner = undoRecurringBanner, let uid = account?.uid else {
      undoRecurringBanner = nil
      return
    }
    undoRecurringBanner = nil

    // If neither mutation has started dispatching (no frozenRequest), drop them cleanly from pendingQueue.
    if let completeIdx = pendingQueue.firstIndex(where: { $0.mutationId == banner.completeMutationID && $0.frozenRequest == nil }),
       let createIdx = pendingQueue.firstIndex(where: { $0.mutationId == banner.createMutationID && $0.frozenRequest == nil }) {
      var updated = pendingQueue
      for idx in [completeIdx, createIdx].sorted(by: >) {
        updated.remove(at: idx)
      }
      if (try? savePendingQueue(updated, uid: uid)) != nil {
        occurrenceSuccessors = occurrenceSuccessors.filter { $0.value != banner.createdTaskID }
        saveOccurrenceSuccessors(uid)
        rebuildEffectiveRecords()
        reconcileReminders()
      }
      return
    }

    var ops: [TodoQueuedMutation] = []
    if let original = records[banner.originalTaskID], original.completed {
      var restorePatch: [String: TodoPatchValue] = ["status": .set(.string("notStarted"))]
      if let prevCompleted = banner.originalValue["completedDateTime"] {
        restorePatch["completedDateTime"] = .set(prevCompleted)
      } else {
        restorePatch["completedDateTime"] = .remove
      }
      ops.append(TodoQueuedMutation(recordID: banner.originalTaskID, kind: .task, operation: .patch(restorePatch)))
    }
    var willRemoveSuccessor = false
    if let created = records[banner.createdTaskID], created.deletedAt == nil {
      // Only delete the generated successor if it wasn't subsequently modified on another device.
      if created.version <= 1 {
        ops.append(TodoQueuedMutation(recordID: banner.createdTaskID, kind: .task, operation: .delete))
        willRemoveSuccessor = true
      }
    } else {
      willRemoveSuccessor = true
    }
    if !ops.isEmpty {
      if enqueue(ops), willRemoveSuccessor {
        occurrenceSuccessors = occurrenceSuccessors.filter { $0.value != banner.createdTaskID }
        saveOccurrenceSuccessors(uid)
      }
    } else if willRemoveSuccessor {
      occurrenceSuccessors = occurrenceSuccessors.filter { $0.value != banner.createdTaskID }
      saveOccurrenceSuccessors(uid)
    }
  }

  func toggleImportance(_ id: UUID) {
    guard let task = records[id], task.kind == .task else { return }
    _ = patchTask(id, patch: ["importance": .set(.string(task.important ? "normal" : "high"))])
  }

  func toggleMyDay(_ id: UUID, now: Date = .now) {
    guard let task = records[id], task.kind == .task else { return }
    if task.isInMyDay(on: now) {
      _ = patchTask(id, patch: ["myDayDate": .remove, "myDayAddedAt": .remove])
    } else {
      _ = patchTask(id, patch: [
        "myDayDate": .set(.string(TodoDateCoding.localDayString(for: now))),
        "myDayAddedAt": .set(.string(TodoDateCoding.isoString(from: now))),
      ])
    }
  }

  func addToMyDay(_ id: UUID, now: Date = .now) {
    guard let task = records[id], task.kind == .task, !task.isInMyDay(on: now) else { return }
    _ = patchTask(id, patch: [
      "myDayDate": .set(.string(TodoDateCoding.localDayString(for: now))),
      "myDayAddedAt": .set(.string(TodoDateCoding.isoString(from: now))),
    ])
  }

  func setDueDate(_ id: UUID, date: Date?) {
    if let date {
      _ = patchTask(id, patch: ["dueDateTime": .set(TodoDateCoding.makeDueDateTimeValue(from: date))])
    } else {
      _ = patchTask(id, patch: ["dueDateTime": .remove])
    }
  }

  func setReminder(_ id: UUID, date: Date?) {
    if let date {
      _ = patchTask(id, patch: [
        "isReminderOn": .set(.bool(true)),
        "reminderDateTime": .set(TodoDateCoding.makeReminderDateTimeValue(from: date)),
      ])
    } else {
      _ = patchTask(id, patch: [
        "isReminderOn": .set(.bool(false)),
        "reminderDateTime": .remove,
      ])
    }
  }

  func setRecurrence(_ id: UUID, rule: TodoRecurrenceRule?, defaultDueDate: Date = .now) {
    guard let task = records[id], task.kind == .task else { return }
    if let rule {
      var patch: [String: TodoPatchValue] = ["recurrence": .set(rule.jsonValue)]
      if task.dueDate() == nil {
        patch["dueDateTime"] = .set(TodoDateCoding.makeDueDateTimeValue(from: defaultDueDate))
      }
      _ = patchTask(id, patch: patch)
    } else {
      _ = patchTask(id, patch: ["recurrence": .remove])
    }
  }

  func moveTask(_ id: UUID, toList listID: UUID?) {
    let dependsOn = listID.flatMap { target in pendingQueue.last(where: { $0.recordID == target && $0.kind == .list })?.mutationId }
    if let listID {
      _ = patchTask(id, patch: ["listId": .set(.string(listID.uuidString.lowercased()))], dependsOn: dependsOn)
    } else {
      _ = patchTask(id, patch: ["listId": .remove])
    }
  }

  func moveAllOverdueToToday(taskIDs: [UUID]? = nil, now: Date = .now) {
    let overdueTasks: [YunleTodoRecord]
    if let taskIDs {
      let allowed = Set(taskIDs)
      overdueTasks = tasks.filter { allowed.contains($0.id) && $0.isOverdue(now: now) }
    } else {
      overdueTasks = tasks.filter { $0.isOverdue(now: now) }
    }
    guard !overdueTasks.isEmpty else { return }
    let dueValue = TodoDateCoding.makeDueDateTimeValue(from: now)
    let ops = overdueTasks.map {
      TodoQueuedMutation(recordID: $0.id, kind: .task, operation: .patch(["dueDateTime": .set(dueValue)]))
    }
    _ = enqueue(ops)
  }

  private func recurrenceOccurrenceKey(for task: YunleTodoRecord) -> String {
    let dueKey = task.dueDate().map { TodoDateCoding.localDayString(for: $0) } ?? "none"
    return "\(task.id.uuidString.lowercased()):\(dueKey)"
  }

  private func loadOccurrenceSuccessors(_ uid: String) {
    guard let raw = defaults.dictionary(forKey: "yunleTodoSuccessors.\(uid)") as? [String: String] else {
      occurrenceSuccessors = [:]
      return
    }
    var mapped: [String: UUID] = [:]
    for (k, v) in raw {
      if let uuid = UUID(uuidString: v) { mapped[k] = uuid }
    }
    occurrenceSuccessors = mapped
  }

  private func saveOccurrenceSuccessors(_ uid: String) {
    let serialized = occurrenceSuccessors.mapValues { $0.uuidString.lowercased() }
    defaults.set(serialized, forKey: "yunleTodoSuccessors.\(uid)")
  }

  // MARK: - Checklist Operations

  @discardableResult
  func addChecklistItem(_ taskID: UUID, title: String, now: Date = .now) -> Bool {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let task = records[taskID], task.kind == .task else { return false }
    var items = task.checklistItems
    items.append(TodoChecklistItem(title: clean, checked: false, now: now))
    return patchTask(taskID, patch: ["checklistItems": .set(.array(items.map(\.jsonValue)))])
  }

  func toggleChecklistItem(_ taskID: UUID, itemID: String) {
    guard let task = records[taskID], task.kind == .task else { return }
    var items = task.checklistItems
    guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
    items[idx].checked.toggle()
    _ = patchTask(taskID, patch: ["checklistItems": .set(.array(items.map(\.jsonValue)))])
  }

  @discardableResult
  func renameChecklistItem(_ taskID: UUID, itemID: String, title: String) -> Bool {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let task = records[taskID], task.kind == .task else { return false }
    var items = task.checklistItems
    guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return false }
    if items[idx].title == clean { return true }
    items[idx].title = clean
    return patchTask(taskID, patch: ["checklistItems": .set(.array(items.map(\.jsonValue)))])
  }

  func removeChecklistItem(_ taskID: UUID, itemID: String) {
    guard let task = records[taskID], task.kind == .task else { return }
    let items = task.checklistItems.filter { $0.id != itemID }
    _ = patchTask(taskID, patch: ["checklistItems": .set(.array(items.map(\.jsonValue)))])
  }

  func moveChecklistItem(_ taskID: UUID, itemID: String, offset: Int) {
    guard let task = records[taskID], task.kind == .task else { return }
    var items = task.checklistItems
    guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
    let target = idx + offset
    guard items.indices.contains(target) else { return }
    let item = items.remove(at: idx)
    items.insert(item, at: target)
    _ = patchTask(taskID, patch: ["checklistItems": .set(.array(items.map(\.jsonValue)))])
  }

  func promoteChecklistItemToTask(_ taskID: UUID, itemID: String, now: Date = .now) {
    guard let task = records[taskID], task.kind == .task,
          let item = task.checklistItems.first(where: { $0.id == itemID }) else { return }
    let remaining = task.checklistItems.filter { $0.id != itemID }
    let createID = UUID()
    let newTaskID = UUID()
    var fields: [String: TodoJSON] = [
      "title": .string(String(item.title.prefix(512))),
      "status": .string(item.checked ? "completed" : "notStarted"),
      "createdDateTime": .string(TodoDateCoding.isoString(from: now)),
    ]
    if let listID = task.listID {
      fields["listId"] = .string(listID.uuidString.lowercased())
    }
    if item.checked {
      fields["completedDateTime"] = TodoDateCoding.makeReminderDateTimeValue(from: now)
    }
    let createOp = TodoQueuedMutation(mutationId: createID, recordID: newTaskID, kind: .task, operation: .create(fields))
    let removeStepOp = TodoQueuedMutation(
      recordID: taskID,
      kind: .task,
      operation: .patch(["checklistItems": .set(.array(remaining.map(\.jsonValue)))]),
      dependsOn: createID
    )
    _ = enqueue([createOp, removeStepOp])
  }

  // MARK: - List & Group Management

  @discardableResult
  func createList(title: String, groupID: String? = nil) -> UUID? {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, account != nil else { return nil }
    let listID = UUID()
    var fields: [String: TodoJSON] = ["title": .string(String(clean.prefix(256)))]
    if let groupID, let group = listGroups.first(where: { $0.id == groupID }) {
      fields["group"] = .object(["id": .string(group.id), "name": .string(group.name)])
    }
    let op = TodoQueuedMutation(recordID: listID, kind: .list, operation: .create(fields))
    guard enqueue([op]) else { return nil }
    return listID
  }

  func renameList(_ id: UUID, title: String) {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let list = records[id], list.kind == .list else { return }
    _ = enqueue([TodoQueuedMutation(recordID: id, kind: .list, operation: .patch(["title": .set(.string(String(clean.prefix(256))))]))])
  }

  func deleteList(_ id: UUID) {
    guard let list = records[id], list.kind == .list else { return }
    _ = enqueue([TodoQueuedMutation(recordID: id, kind: .list, operation: .delete)])
  }

  func assignList(_ listID: UUID, toGroup groupID: String?) {
    guard let list = records[listID], list.kind == .list else { return }
    if let groupID, let group = listGroups.first(where: { $0.id == groupID }) {
      _ = enqueue([TodoQueuedMutation(
        recordID: listID,
        kind: .list,
        operation: .patch(["group": .set(.object(["id": .string(group.id), "name": .string(group.name)]))])
      )])
    } else {
      _ = enqueue([TodoQueuedMutation(recordID: listID, kind: .list, operation: .patch(["group": .remove]))])
    }
  }

  @discardableResult
  func createGroup(name: String) -> TodoListGroup? {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let uid = account?.uid else { return nil }
    let group = TodoListGroup(id: UUID().uuidString.lowercased(), name: clean, order: listGroups.count, isExpanded: true)
    listGroups.append(group)
    saveGroups(uid)
    return group
  }

  func renameGroup(_ groupID: String, name: String) {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let uid = account?.uid,
          let idx = listGroups.firstIndex(where: { $0.id == groupID }) else { return }
    listGroups[idx].name = clean
    saveGroups(uid)
    let memberLists = lists.filter { $0.listGroupInfo?.id == groupID }
    let ops = memberLists.map {
      TodoQueuedMutation(
        recordID: $0.id,
        kind: .list,
        operation: .patch(["group": .set(.object(["id": .string(groupID), "name": .string(clean)]))])
      )
    }
    if !ops.isEmpty { _ = enqueue(ops) }
  }

  func ungroup(_ groupID: String) {
    guard let uid = account?.uid else { return }
    listGroups.removeAll { $0.id == groupID }
    saveGroups(uid)
    let memberLists = lists.filter { $0.listGroupInfo?.id == groupID }
    let ops = memberLists.map {
      TodoQueuedMutation(recordID: $0.id, kind: .list, operation: .patch(["group": .remove]))
    }
    if !ops.isEmpty { _ = enqueue(ops) }
  }

  func toggleGroupExpanded(_ groupID: String) {
    guard let uid = account?.uid, let idx = listGroups.firstIndex(where: { $0.id == groupID }) else { return }
    listGroups[idx].isExpanded.toggle()
    saveGroups(uid)
  }

  private func loadGroups(_ uid: String) {
    guard let data = defaults.data(forKey: "yunleTodoGroups.\(uid)"),
          let decoded = try? JSONDecoder().decode([TodoListGroup].self, from: data) else {
      listGroups = []
      return
    }
    listGroups = decoded.sorted { $0.order < $1.order }
  }

  private func saveGroups(_ uid: String) {
    if let data = try? JSONEncoder().encode(listGroups) {
      defaults.set(data, forKey: "yunleTodoGroups.\(uid)")
    }
  }

  private func reconcileGroupsFromLists() {
    guard let uid = account?.uid else { return }
    var updated = listGroups
    var changed = false
    for list in lists {
      guard let info = list.listGroupInfo else { continue }
      if let idx = updated.firstIndex(where: { $0.id == info.id }) {
        let hasPendingRename = pendingQueue.contains(where: { $0.recordID == list.id })
        if !hasPendingRename && updated[idx].name != info.name {
          updated[idx].name = info.name
          changed = true
        }
      } else {
        updated.append(TodoListGroup(id: info.id, name: info.name, order: updated.count, isExpanded: true))
        changed = true
      }
    }
    if changed {
      listGroups = updated
      saveGroups(uid)
    }
  }

  // MARK: - Queries, Suggestions, Sorting & Preferences

  func listTitle(for id: UUID?) -> String {
    guard let id else { return String(appLocalized: "收件箱") }
    return records[id]?.title ?? String(appLocalized: "原清单不可用")
  }

  func openCount(for scope: TodoScope, now: Date = .now) -> Int {
    tasksForScope(scope, now: now).filter { !$0.completed }.count
  }

  func openCount(forGroup groupID: String) -> Int {
    let memberIDs = Set(lists.filter { $0.listGroupInfo?.id == groupID }.map(\.id))
    return tasks.filter { task in
      guard !task.completed, let listID = task.listID else { return false }
      return memberIDs.contains(listID)
    }.count
  }

  func tasksForScope(_ scope: TodoScope, now: Date = .now) -> [YunleTodoRecord] {
    switch scope {
    case .myDay:
      return tasks.filter { $0.isInMyDay(on: now) }
    case .important:
      return tasks.filter(\.important)
    case .planned:
      return tasks.filter { $0.dueDate() != nil }
    case .all:
      return tasks
    case .inbox:
      return tasks.filter { $0.listID == nil }
    case .list(let listID):
      return tasks.filter { $0.listID == listID }
    }
  }

  func myDaySuggestions(now: Date = .now, calendar: Calendar = .current) -> TodoSuggestionsBundle {
    let todayStart = calendar.startOfDay(for: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
    let yesterdayKey = TodoDateCoding.localDayString(for: yesterday, calendar: calendar)

    let candidates = tasks.filter { !$0.completed && !$0.isInMyDay(on: now, calendar: calendar) }
    let yesterdayMyDay = candidates.filter { $0.myDayDate == yesterdayKey }
    let yesterdayIDs = Set(yesterdayMyDay.map(\.id))

    let dueOrOverdue = candidates.filter { task in
      guard !yesterdayIDs.contains(task.id), let due = task.dueDate(calendar: calendar) else { return false }
      return calendar.startOfDay(for: due) <= todayStart
    }
    let dueIDs = Set(dueOrOverdue.map(\.id))

    let recentOrImportant = candidates
      .filter { !yesterdayIDs.contains($0.id) && !dueIDs.contains($0.id) }
      .sorted { lhs, rhs in
        if lhs.important != rhs.important { return lhs.important }
        let lDate = lhs.createdDate ?? .distantPast
        let rDate = rhs.createdDate ?? .distantPast
        if lDate != rDate { return lDate > rDate }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
      }
      .prefix(10)

    return TodoSuggestionsBundle(
      yesterdayMyDay: yesterdayMyDay,
      dueOrOverdue: dueOrOverdue,
      recentOrImportant: Array(recentOrImportant)
    )
  }

  func attachmentNames(for taskID: UUID) -> [String] {
    (migrationFiles[taskID] ?? []).map(\.filename)
  }

  /// Incomplete tasks in My Day or already overdue, shown as the Dock badge when signed in.
  func dockBadgeCount(now: Date = .now, calendar: Calendar = .current) -> Int {
    guard connected else { return 0 }
    return tasks.reduce(into: 0) { count, task in
      guard !task.completed, task.isInMyDay(on: now, calendar: calendar) || task.isOverdue(now: now, calendar: calendar) else {
        return
      }
      count += 1
    }
  }

  /// Deterministic top incomplete tasks for the Dock icon's context menu.
  func dockQuickTasks(limit: Int = 5, now: Date = .now, calendar: Calendar = .current) -> [YunleTodoRecord] {
    guard connected, limit > 0 else { return [] }
    let incomplete = tasks.filter { !$0.completed }
    let primary = incomplete.filter {
      $0.isInMyDay(on: now, calendar: calendar) || $0.isOverdue(now: now, calendar: calendar)
    }
    let candidates: [YunleTodoRecord]
    if !primary.isEmpty {
      candidates = primary
    } else {
      candidates = incomplete.filter { task in
        task.important || (task.dueDate(calendar: calendar).map { calendar.isDate($0, inSameDayAs: now) } ?? false)
      }
    }
    let sorted = candidates.sorted { lhs, rhs in
      let lhsOverdue = lhs.isOverdue(now: now, calendar: calendar)
      let rhsOverdue = rhs.isOverdue(now: now, calendar: calendar)
      if lhsOverdue != rhsOverdue { return lhsOverdue && !rhsOverdue }
      if lhs.important != rhs.important { return lhs.important && !rhs.important }
      let lhsDue = lhs.dueDate(calendar: calendar)
      let rhsDue = rhs.dueDate(calendar: calendar)
      switch (lhsDue, rhsDue) {
      case let (l?, r?) where l != r: return l < r
      case (_?, nil): return true
      case (nil, _?): return false
      default: break
      }
      let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
      if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
      return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
    }
    return Array(sorted.prefix(limit))
  }

  func filteredAndSortedTasks(scope: TodoScope,
                              search: String,
                              includeCompleted: Bool,
                              now: Date = .now) -> (open: [(YunleTodoRecord, String?)], completed: [(YunleTodoRecord, String?)]) {
    let scoped = tasksForScope(scope, now: now)
    let pref = sortPreference(for: scope)
    let sorted = TodoSortEngine.sort(scoped, by: pref)

    var open: [(YunleTodoRecord, String?)] = []
    var completed: [(YunleTodoRecord, String?)] = []

    for task in sorted {
      let match = TodoSearchEngine.match(
        record: task,
        query: search,
        listTitle: listTitle(for: task.listID),
        attachmentNames: attachmentNames(for: task.id)
      )
      guard match.matched else { continue }
      if task.completed {
        if includeCompleted { completed.append((task, match.hint)) }
      } else {
        open.append((task, match.hint))
      }
    }
    return (open, completed)
  }

  func plannedSections(search: String,
                       filter: TodoPlannedFilter,
                       includeCompleted: Bool,
                       now: Date = .now,
                       calendar: Calendar = .current) -> [TodoPlannedSection] {
    let openAndCompleted = filteredAndSortedTasks(scope: .planned, search: search, includeCompleted: includeCompleted, now: now)
    let allMatched = openAndCompleted.open.map(\.0) + openAndCompleted.completed.map(\.0)
    var grouped: [TodoPlannedBucket: [YunleTodoRecord]] = [:]
    for task in allMatched {
      guard let due = task.dueDate(calendar: calendar) else { continue }
      let bucket = TodoDateCoding.plannedBucket(for: due, now: now, calendar: calendar)
      switch filter {
      case .all: break
      case .overdue: if bucket != .overdue { continue }
      case .today: if bucket != .today { continue }
      case .thisWeek: if bucket != .today && bucket != .tomorrow && bucket != .thisWeek { continue }
      }
      grouped[bucket, default: []].append(task)
    }
    return TodoPlannedBucket.allCases.compactMap { bucket in
      guard let items = grouped[bucket], !items.isEmpty else { return nil }
      return TodoPlannedSection(bucket: bucket, tasks: items)
    }
  }

  func sortPreference(for scope: TodoScope) -> TodoSortPreference {
    guard let uid = account?.uid,
          let data = defaults.data(forKey: "yunleTodoSort.\(uid).\(scope.storageKey)"),
          let decoded = try? JSONDecoder().decode(TodoSortPreference.self, from: data) else {
      return .default
    }
    return decoded
  }

  func setSortPreference(_ pref: TodoSortPreference, for scope: TodoScope) {
    objectWillChange.send()
    guard let uid = account?.uid, let data = try? JSONEncoder().encode(pref) else { return }
    defaults.set(data, forKey: "yunleTodoSort.\(uid).\(scope.storageKey)")
  }

  func showCompleted(for scope: TodoScope) -> Bool {
    guard let uid = account?.uid else { return true }
    let key = "yunleTodoShowCompleted.\(uid).\(scope.storageKey)"
    if defaults.object(forKey: key) == nil { return true }
    return defaults.bool(forKey: key)
  }

  func setShowCompleted(_ value: Bool, for scope: TodoScope) {
    objectWillChange.send()
    guard let uid = account?.uid else { return }
    defaults.set(value, forKey: "yunleTodoShowCompleted.\(uid).\(scope.storageKey)")
  }

  // MARK: - Environment Time Rollover, Notifications & Draft Flush

  func handleEnvironmentTimeChange(now: Date = .now) {
    let nextKey = TodoDateCoding.localDayString(for: now)
    if nextKey != currentDayKey {
      currentDayKey = nextKey
    }
    reconcileReminders(now: now)
  }

  func reconcileReminders(now: Date = .now) {
    guard let uid = account?.uid else { return }
    reminders.reconcile(accountUID: uid, tasks: tasks, hasAuthoritativeData: hasSynced, now: now)
  }

  func handleNotificationAction(taskID: UUID,
                                accountUID: String,
                                reminderISO: String,
                                action: TodoNotificationAction,
                                now: Date = .now) {
    restore()
    guard !accountUID.isEmpty, let currentUID = account?.uid, currentUID == accountUID else { return }
    if action == .open {
      pendingFocusTaskID = taskID
      return
    }
    guard !reminderISO.isEmpty else { return }
    if !hasSynced {
      pendingNotificationActions.append((taskID, accountUID, reminderISO, action, now))
      Task { await sync() }
      return
    }
    applyNotificationAction(taskID: taskID, accountUID: accountUID, reminderISO: reminderISO, action: action, now: now)
  }

  private func processPendingNotificationActions() {
    guard hasSynced, !pendingNotificationActions.isEmpty else { return }
    let queued = pendingNotificationActions
    pendingNotificationActions.removeAll()
    for item in queued {
      applyNotificationAction(
        taskID: item.taskID,
        accountUID: item.accountUID,
        reminderISO: item.reminderISO,
        action: item.action,
        now: item.receivedAt
      )
    }
  }

  private func applyNotificationAction(taskID: UUID,
                                       accountUID: String,
                                       reminderISO: String,
                                       action: TodoNotificationAction,
                                       now: Date) {
    guard account?.uid == accountUID,
          let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil,
          !task.completed,
          task.isReminderOn,
          let currentOccurrenceISO = task.reminderOccurrenceISO,
          currentOccurrenceISO == reminderISO else {
      return
    }
    switch action {
    case .open:
      pendingFocusTaskID = taskID
    case .complete:
      toggleCompletion(taskID, now: now)
    case .snooze15Minutes:
      setReminder(taskID, date: now.addingTimeInterval(15 * 60))
    case .snoozeTomorrowMorning:
      let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
      let target = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow, matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? tomorrow
      setReminder(taskID, date: target)
    }
  }

  func registerFlushDraftsHandler(id: UUID, handler: @escaping () -> Bool) {
    flushDraftHandlers[id] = handler
  }

  func unregisterFlushDraftsHandler(id: UUID) {
    flushDraftHandlers.removeValue(forKey: id)
  }

  func retainUnsavedDrafts(_ drafts: [UUID: TodoDraftSnapshot]) {
    guard let uid = account?.uid else { return }
    for (taskID, draft) in drafts where !draft.isEmpty {
      retainedUnsavedDrafts[uid, default: [:]][taskID] = draft
    }
  }

  func takeRetainedUnsavedDrafts() -> [UUID: TodoDraftSnapshot] {
    guard let uid = account?.uid else { return [:] }
    return retainedUnsavedDrafts.removeValue(forKey: uid) ?? [:]
  }

  @discardableResult
  func applyDraftSnapshot(_ draft: TodoDraftSnapshot, to taskID: UUID) -> Bool {
    guard let record = records[taskID], record.kind == .task, record.deletedAt == nil else {
      return true
    }
    var patch: [String: TodoPatchValue] = [:]
    if let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title != record.title {
      patch["title"] = .set(.string(String(title.prefix(512))))
    }
    if let note = draft.note, (!record.bodyIsHTML || draft.editingHTML) {
      let existingBody = record.body ?? ""
      if note != existingBody && !(existingBody.isEmpty && note.isEmpty) {
        patch["body"] = note.isEmpty ? .remove : .set(.object(["contentType": .string("text"), "content": .string(note)]))
      }
    }
    var allSaved = true
    if let stepID = draft.stepRenameID,
       let cleanStep = draft.stepRenameTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanStep.isEmpty {
      if !renameChecklistItem(taskID, itemID: stepID, title: cleanStep) {
        allSaved = false
      }
    }
    if !patch.isEmpty {
      if !patchTask(taskID, patch: patch) {
        allSaved = false
      }
    }
    return allSaved
  }

  func flushDrafts() -> Bool {
    var allOK = flushDraftHandlers.values.reduce(true) { ok, handler in
      let flushed = handler()
      return ok && flushed
    }
    if let uid = account?.uid, let stored = retainedUnsavedDrafts[uid], !stored.isEmpty {
      var remaining: [UUID: TodoDraftSnapshot] = [:]
      for (taskID, draft) in stored {
        if !applyDraftSnapshot(draft, to: taskID) {
          remaining[taskID] = draft
          allOK = false
        }
      }
      if remaining.isEmpty {
        retainedUnsavedDrafts.removeValue(forKey: uid)
      } else {
        retainedUnsavedDrafts[uid] = remaining
      }
    }
    return allOK
  }
}

private extension TodoOperationKind {
  var isCreate: Bool {
    if case .create = self { return true }
    return false
  }
}
