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

private struct TodoCacheSnapshot: Codable, Sendable {
  static let currentSchemaVersion = 1
  let schemaVersion: Int
  let accountUID: String
  let cursor: String
  let savedAt: Date
  let records: [YunleTodoRecord]
}

private actor TodoCacheWriter {
  private var latestRevisionByPath: [String: Int] = [:]

  func save(_ snapshot: TodoCacheSnapshot, to url: URL, revision: Int) {
    let key = url.path
    guard revision > (latestRevisionByPath[key] ?? -1) else { return }
    latestRevisionByPath[key] = revision
    do {
      let directory = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let data = try JSONEncoder().encode(snapshot)
      try data.write(to: url, options: [.atomic])
    } catch {
      // Cache persistence is best-effort and must never surface errors or block sync.
    }
  }

  func remove(at url: URL, revision: Int) {
    let key = url.path
    guard revision > (latestRevisionByPath[key] ?? -1) else { return }
    latestRevisionByPath[key] = revision
    try? FileManager.default.removeItem(at: url)
  }
}

@MainActor
final class YunleTodoStore: ObservableObject {
  static let defaultPendingDirectory = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-pending")
  static let defaultCacheDirectory = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-cache")

  @Published private(set) var accountLabel: String?
  @Published private(set) var syncing = false
  @Published private(set) var hasSynced = false
  @Published private(set) var hasLoadedCache = false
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
  @Published private(set) var currentDayStart: Date = Calendar.current.startOfDay(for: .now)
  @Published private(set) var lastSyncedAt: Date?
  @Published var pendingFocusTaskID: UUID?
  @Published var pendingFocusScope: TodoScope?
  @Published var pendingShowAbout = false
  @Published var undoRecurringBanner: TodoRecurringUndoBanner?

  /// Persistent default list ID for Quick Capture (`YunleCaptureControls`).
  @Published var selectedListID = "" {
    didSet { if let uid = account?.uid { defaults.set(selectedListID, forKey: "yunleTodoList.\(uid)") } }
  }

  let reminders: TodoReminderScheduler
  let calendar: TodoCalendarService
  private var flushDraftHandlers: [UUID: () -> Bool] = [:]
  private var retainedUnsavedDrafts: [String: [UUID: TodoDraftSnapshot]] = [:]

  var connected: Bool { accountLabel != nil }
  var currentAccountUID: String? { account?.uid }
  var lists: [YunleTodoRecord] { cachedLists }
  var tasks: [YunleTodoRecord] { cachedTasks }
  var hasInitialData: Bool { hasSynced || hasLoadedCache }

  var canRetry: Bool { (queueErrorPaused && !pendingQueue.isEmpty) || pendingFileUnavailable }
  var pendingCount: Int { pendingQueue.count }

  private var serverRecords: [UUID: YunleTodoRecord] = [:]
  private var cachedLists: [YunleTodoRecord] = []
  private var cachedTasks: [YunleTodoRecord] = []
  private var cachedTasksByList: [UUID: [YunleTodoRecord]] = [:]
  private var cachedInboxTasks: [YunleTodoRecord] = []
  private var cachedImportantTasks: [YunleTodoRecord] = []
  private var cachedPlannedTasks: [YunleTodoRecord] = []
  private var cachedOpenCountAll = 0
  private var cachedOpenCountImportant = 0
  private var cachedOpenCountPlanned = 0
  private var cachedOpenCountInbox = 0
  private var cachedOpenCountByList: [UUID: Int] = [:]
  private var cachedMyDayOpenCount: (dayKey: String, count: Int) = ("", 0)
  private var cachedTaskMeta: [UUID: TodoTaskDisplayMeta] = [:]
  private var cachedTaskSnapshot: [UUID: YunleTodoRecord] = [:]
  private var cachedTimeZoneIdentifier: String = Calendar.current.timeZone.identifier
  private var cachedCalendarIdentifier: Calendar.Identifier = Calendar.current.identifier
  private var sortPreferenceCache: [String: TodoSortPreference] = [:]
  private var showCompletedCache: [String: Bool] = [:]
  private var listOrder: [UUID] = []
  private var taskOrderCache: [String: [UUID]] = [:]
  private var account: YunleAccount?
  private var cursor = "0"
  private var revision = UUID()
  private var restored = false
  private var refreshTask: Task<YunleAccount, Error>?
  private var activeSyncTask: Task<Bool, Never>?
  private var drainTask: Task<Bool, Never>?
  private var drainTaskID: UUID?
  private var needsResync = false
  private var cacheRevision = 0
  private var pendingFileUnavailable = false
  private var occurrenceSuccessors: [String: UUID] = [:]
  private var pendingNotificationActions: [(taskID: UUID, accountUID: String, reminderISO: String, action: TodoNotificationAction, receivedAt: Date)] = []
  private let vault: any YunleAccountStorage
  private let client: YunleTodoClient
  private let defaults: UserDefaults
  private let pendingDirectory: URL
  private let cacheDirectory: URL
  private let cacheWriter = TodoCacheWriter()

  init(defaults: UserDefaults = .standard,
       vault: any YunleAccountStorage = YunleAccountKeychain(),
       client: YunleTodoClient? = nil,
       pendingDirectory: URL = YunleTodoStore.defaultPendingDirectory,
       cacheDirectory: URL? = nil,
       reminders: TodoReminderScheduler? = nil,
       calendar: TodoCalendarService? = nil) {
    self.defaults = defaults
    self.vault = vault
    self.pendingDirectory = pendingDirectory
    self.cacheDirectory = cacheDirectory
      ?? (pendingDirectory == Self.defaultPendingDirectory
        ? Self.defaultCacheDirectory
        : pendingDirectory.appending(path: "cache"))
    self.reminders = reminders ?? TodoReminderScheduler()
    self.calendar = calendar ?? TodoCalendarService(defaults: defaults)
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
    let previousUID = account?.uid
    do {
      try vault.remove()
      setAccount(nil, clearNotifications: true)
      if let previousUID {
        let url = cacheFile(previousUID)
        try? FileManager.default.removeItem(at: url)
        cacheRevision += 1
        let rev = cacheRevision
        Task { await cacheWriter.remove(at: url, revision: rev) }
      }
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
    clearDerivedCaches()
    pendingQueue = []
    queueErrorPaused = false
    pendingFileUnavailable = false
    draining = false
    needsResync = false
    migrationFiles = [:]
    migrationBackupToken = ""
    migrationBackupNeedsReselect = false
    listGroups = []
    listOrder = []
    occurrenceSuccessors = [:]
    pendingNotificationActions = []
    undoRecurringBanner = nil
    pendingFocusScope = nil
    retainedUnsavedDrafts.removeAll()
    cursor = "0"
    hasSynced = false
    hasLoadedCache = false
    lastSyncedAt = nil
    cacheRevision += 1
    syncing = false
    TodoAttachmentPreviewer.shared.invalidateSession()
    if clearNotifications {
      reminders.clearAllTodoNotifications()
    }
    selectedListID = new.flatMap { defaults.string(forKey: "yunleTodoList.\($0.uid)") } ?? ""
    if let uid = new?.uid {
      loadGroups(uid)
      loadListOrder(uid)
      loadOccurrenceSuccessors(uid)
      loadCache(uid)
      loadPending(uid)
      restoreMigrationFiles(uid)
    }
  }

  // MARK: - Local Cache Persistence

  private func cacheFile(_ uid: String) -> URL {
    let name = SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
    return cacheDirectory.appending(path: name).appendingPathExtension("json")
  }

  private func loadCache(_ uid: String) {
    let url = cacheFile(uid)
    guard let data = try? Data(contentsOf: url),
          let snapshot = try? JSONDecoder().decode(TodoCacheSnapshot.self, from: data),
          snapshot.schemaVersion == TodoCacheSnapshot.currentSchemaVersion,
          snapshot.accountUID == uid,
          Int64(snapshot.cursor) != nil else {
      return
    }
    for record in snapshot.records {
      mergeServerRecord(record)
    }
    cursor = snapshot.cursor
    hasLoadedCache = true
    rebuildEffectiveRecords()
  }

  private func persistCacheSnapshot(for uid: String, expectedRevision: UUID) async {
    guard expectedRevision == revision, account?.uid == uid, hasSynced || hasLoadedCache else { return }
    cacheRevision += 1
    let rev = cacheRevision
    let snapshot = TodoCacheSnapshot(
      schemaVersion: TodoCacheSnapshot.currentSchemaVersion,
      accountUID: uid,
      cursor: cursor,
      savedAt: .now,
      records: Array(serverRecords.values)
    )
    await cacheWriter.save(snapshot, to: cacheFile(uid), revision: rev)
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
    rebuildDerivedCaches()
    reconcileGroupsFromLists()
  }

  private func clearDerivedCaches() {
    cachedLists = []
    cachedTasks = []
    cachedTasksByList = [:]
    cachedInboxTasks = []
    cachedImportantTasks = []
    cachedPlannedTasks = []
    cachedOpenCountAll = 0
    cachedOpenCountImportant = 0
    cachedOpenCountPlanned = 0
    cachedOpenCountInbox = 0
    cachedOpenCountByList = [:]
    cachedMyDayOpenCount = ("", 0)
    cachedTaskMeta = [:]
    cachedTaskSnapshot = [:]
    sortPreferenceCache = [:]
    showCompletedCache = [:]
    taskOrderCache = [:]
  }

  private func rebuildDerivedCaches() {
    let currentTZ = Calendar.current.timeZone.identifier
    let currentCal = Calendar.current.identifier
    let calendarUnchanged = (currentTZ == cachedTimeZoneIdentifier && currentCal == cachedCalendarIdentifier)

    var rawLists: [YunleTodoRecord] = []
    var rawTasks: [YunleTodoRecord] = []
    rawLists.reserveCapacity(records.count / 8)
    rawTasks.reserveCapacity(records.count)

    for record in records.values where record.deletedAt == nil {
      switch record.kind {
      case .list: rawLists.append(record)
      case .task: rawTasks.append(record)
      }
    }

    let listRank = Dictionary(listOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    let hasCloudSort = rawLists.contains { $0.listSortOrder != nil }
    if !hasCloudSort && listRank.isEmpty {
      rawLists.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    } else {
      rawLists.sort { lhs, rhs in
        switch (lhs.listSortOrder, rhs.listSortOrder) {
        case (let lOrder?, let rOrder?) where lOrder != rOrder:
          return lOrder < rOrder
        case (.some, nil):
          if let lRank = listRank[lhs.id], let rRank = listRank[rhs.id], lRank != rRank {
            return lRank < rRank
          }
          return true
        case (nil, .some):
          if let lRank = listRank[lhs.id], let rRank = listRank[rhs.id], lRank != rRank {
            return lRank < rRank
          }
          return false
        default:
          switch (listRank[lhs.id], listRank[rhs.id]) {
          case (let l?, let r?) where l != r:
            return l < r
          case (.some, nil):
            return true
          case (nil, .some):
            return false
          default:
            break
          }
        }
        let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
      }
    }
    rawTasks.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

    var byList: [UUID: [YunleTodoRecord]] = [:]
    var inbox: [YunleTodoRecord] = []
    var important: [YunleTodoRecord] = []
    var planned: [YunleTodoRecord] = []
    var metaByID: [UUID: TodoTaskDisplayMeta] = Dictionary(minimumCapacity: rawTasks.count)
    var snapshotByID: [UUID: YunleTodoRecord] = Dictionary(minimumCapacity: rawTasks.count)

    var openAll = 0
    var openImportant = 0
    var openPlanned = 0
    var openInbox = 0
    var openByList: [UUID: Int] = [:]
    var openMyDay = 0
    let dayKey = currentDayKey

    for task in rawTasks {
      let meta: TodoTaskDisplayMeta
      if calendarUnchanged,
         cachedTaskSnapshot[task.id] == task,
         let reused = cachedTaskMeta[task.id] {
        meta = reused
      } else {
        meta = TodoTaskDisplayMeta(record: task)
      }
      metaByID[task.id] = meta
      snapshotByID[task.id] = task

      if let listID = task.listID {
        byList[listID, default: []].append(task)
      } else {
        inbox.append(task)
      }
      if task.important {
        important.append(task)
      }
      if meta.dueDate != nil {
        planned.append(task)
      }

      if !task.completed {
        openAll += 1
        if task.important { openImportant += 1 }
        if meta.dueDate != nil { openPlanned += 1 }
        if let listID = task.listID {
          openByList[listID, default: 0] += 1
        } else {
          openInbox += 1
        }
        if meta.myDayDate == dayKey {
          openMyDay += 1
        }
      }
    }

    cachedLists = rawLists
    cachedTasks = rawTasks
    cachedTasksByList = byList
    cachedInboxTasks = inbox
    cachedImportantTasks = important
    cachedPlannedTasks = planned
    cachedOpenCountAll = openAll
    cachedOpenCountImportant = openImportant
    cachedOpenCountPlanned = openPlanned
    cachedOpenCountInbox = openInbox
    cachedOpenCountByList = openByList
    cachedMyDayOpenCount = (dayKey, openMyDay)
    cachedTaskMeta = metaByID
    cachedTaskSnapshot = snapshotByID
    cachedTimeZoneIdentifier = currentTZ
    cachedCalendarIdentifier = currentCal
  }

  private func rebuildMyDayCache(for dayKey: String) {
    var count = 0
    for task in cachedTasks where !task.completed {
      let myDay = cachedTaskMeta[task.id]?.myDayDate ?? task.myDayDate
      if myDay == dayKey {
        count += 1
      }
    }
    cachedMyDayOpenCount = (dayKey, count)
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
        await persistCacheSnapshot(for: uid, expectedRevision: expectedRevision)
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
  func syncIfStale(maxAge: TimeInterval = 30, now: Date = .now) async -> Bool {
    restore()
    guard connected else { return false }
    if activeSyncTask != nil {
      return await sync()
    }
    if hasSynced, error == nil, let lastSyncedAt, now.timeIntervalSince(lastSyncedAt) < maxAge {
      return true
    }
    return await sync()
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
        lastSyncedAt = .now
        succeeded = true
        rebuildEffectiveRecords()
        reconcileReminders()
        processPendingNotificationActions()
        if let uid = account?.uid {
          await persistCacheSnapshot(for: uid, expectedRevision: expected)
        }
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
      await persistCacheSnapshot(for: expectedAccountUID, expectedRevision: expectedRevision)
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
  func createList(title: String, groupID: String? = nil, colorKey: String? = nil, iconKey: String? = nil) -> UUID? {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, account != nil else { return nil }
    let listID = UUID()
    var fields: [String: TodoJSON] = ["title": .string(String(clean.prefix(256)))]
    if let groupID, let group = listGroups.first(where: { $0.id == groupID }) {
      fields["group"] = group.groupJSON
    }
    if let colorKey, !colorKey.isEmpty, colorKey != TodoListColorPreset.orange.rawValue {
      fields["colorKey"] = .string(colorKey)
    }
    if let iconKey, !iconKey.isEmpty, iconKey != TodoListIconPreset.list.rawValue {
      fields["iconKey"] = .string(iconKey)
    }
    let op = TodoQueuedMutation(recordID: listID, kind: .list, operation: .create(fields))
    guard enqueue([op]) else { return nil }
    if !listOrder.isEmpty, let uid = account?.uid {
      listOrder.append(listID)
      saveListOrder(uid)
      objectWillChange.send()
      rebuildDerivedCaches()
    }
    return listID
  }

  func renameList(_ id: UUID, title: String) {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, let list = records[id], list.kind == .list else { return }
    _ = enqueue([TodoQueuedMutation(recordID: id, kind: .list, operation: .patch(["title": .set(.string(String(clean.prefix(256))))]))])
  }

  func updateList(_ id: UUID, title: String? = nil, colorKey: String?? = nil, iconKey: String?? = nil) {
    guard let list = records[id], list.kind == .list else { return }
    var patch: [String: TodoPatchValue] = [:]
    if let title {
      let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { return }
      patch["title"] = .set(.string(String(clean.prefix(256))))
    }
    if let colorKey {
      if let value = colorKey, !value.isEmpty, value != TodoListColorPreset.orange.rawValue {
        patch["colorKey"] = .set(.string(value))
      } else {
        patch["colorKey"] = .remove
      }
    }
    if let iconKey {
      if let value = iconKey, !value.isEmpty, value != TodoListIconPreset.list.rawValue {
        patch["iconKey"] = .set(.string(value))
      } else {
        patch["iconKey"] = .remove
      }
    }
    guard !patch.isEmpty else { return }
    _ = enqueue([TodoQueuedMutation(recordID: id, kind: .list, operation: .patch(patch))])
  }

  func deleteList(_ id: UUID) {
    guard let list = records[id], list.kind == .list else { return }
    guard enqueue([TodoQueuedMutation(recordID: id, kind: .list, operation: .delete)]) else { return }
    if let uid = account?.uid, listOrder.contains(id) {
      listOrder.removeAll { $0 == id }
      saveListOrder(uid)
    }
    if selectedListID.lowercased() == id.uuidString.lowercased() {
      selectedListID = ""
    }
  }

  func totalTaskCount(forList listID: UUID) -> Int {
    cachedTasksByList[listID]?.count ?? 0
  }

  /// Move all non-deleted tasks (open and completed) from `listID` into the Inbox (`listId == nil`)
  /// and optionally delete the emptied list in strict FIFO order.
  @discardableResult
  func mergeListToInbox(_ listID: UUID, deleteListAfter: Bool = true) -> Bool {
    guard account != nil,
          let list = records[listID],
          list.kind == .list,
          list.deletedAt == nil else {
      return false
    }
    _ = flushDrafts()
    let pendingListCreateID = pendingQueue.last(where: {
      $0.recordID == listID && $0.kind == .list && $0.operation.isCreate
    })?.mutationId
    let tasksInList = cachedTasksByList[listID] ?? []

    var ops: [TodoQueuedMutation] = tasksInList.map { task in
      let pendingTaskCreateID = pendingQueue.last(where: {
        $0.recordID == task.id && $0.kind == .task && $0.operation.isCreate
      })?.mutationId
      return TodoQueuedMutation(
        recordID: task.id,
        kind: .task,
        operation: .patch(["listId": .remove]),
        dependsOn: pendingTaskCreateID ?? pendingListCreateID
      )
    }
    if deleteListAfter {
      ops.append(
        TodoQueuedMutation(
          recordID: listID,
          kind: .list,
          operation: .delete,
          dependsOn: pendingListCreateID
        )
      )
    }
    if ops.isEmpty {
      return true
    }
    guard enqueue(ops) else { return false }
    if deleteListAfter {
      if let uid = account?.uid, listOrder.contains(listID) {
        listOrder.removeAll { $0 == listID }
        saveListOrder(uid)
      }
      if selectedListID.lowercased() == listID.uuidString.lowercased() {
        selectedListID = ""
      }
    }
    return true
  }

  func assignList(_ listID: UUID, toGroup groupID: String?, appendToGroupEnd: Bool = true) {
    guard let list = records[listID], list.kind == .list else { return }
    if appendToGroupEnd,
       let uid = account?.uid,
       !listOrder.isEmpty,
       list.listGroupInfo?.id != groupID {
      var ordered = cachedLists.map(\.id)
      ordered.removeAll { $0 == listID }
      if let groupID,
         let lastMemberIdx = ordered.lastIndex(where: { records[$0]?.listGroupInfo?.id == groupID }) {
        ordered.insert(listID, at: ordered.index(after: lastMemberIdx))
      } else {
        ordered.append(listID)
      }
      listOrder = ordered
      saveListOrder(uid)
    }
    if let groupID, let group = listGroups.first(where: { $0.id == groupID }) {
      _ = enqueue([TodoQueuedMutation(
        recordID: listID,
        kind: .list,
        operation: .patch(["group": .set(group.groupJSON)])
      )])
    } else {
      _ = enqueue([TodoQueuedMutation(recordID: listID, kind: .list, operation: .patch(["group": .remove]))])
    }
  }

  func moveGroup(_ draggedGroupID: String, toTargetGroup targetGroupID: String) {
    guard let uid = account?.uid,
          draggedGroupID != targetGroupID,
          let sourceIdx = listGroups.firstIndex(where: { $0.id == draggedGroupID }),
          let targetIdx = listGroups.firstIndex(where: { $0.id == targetGroupID }) else { return }
    var updated = listGroups
    let moved = updated.remove(at: sourceIdx)
    updated.insert(moved, at: targetIdx)
    for idx in updated.indices {
      updated[idx].order = idx
    }
    listGroups = updated
    saveGroups(uid)
  }

  func moveList(_ draggedID: UUID, toTargetList targetID: UUID) {
    guard let uid = account?.uid,
          draggedID != targetID,
          let dragged = records[draggedID], dragged.kind == .list, dragged.deletedAt == nil,
          let target = records[targetID], target.kind == .list, target.deletedAt == nil else { return }
    var ordered = cachedLists.map(\.id)
    guard let sourceIdx = ordered.firstIndex(of: draggedID),
          let targetIdx = ordered.firstIndex(of: targetID) else { return }
    let targetGroupID = target.listGroupInfo?.id
    let sameContainer = dragged.listGroupInfo?.id == targetGroupID
    ordered.remove(at: sourceIdx)
    if sameContainer {
      ordered.insert(draggedID, at: targetIdx)
    } else {
      let insertIdx = ordered.firstIndex(of: targetID) ?? ordered.endIndex
      ordered.insert(draggedID, at: insertIdx)
    }
    listOrder = ordered
    saveListOrder(uid)
    if !sameContainer {
      assignList(draggedID, toGroup: targetGroupID, appendToGroupEnd: false)
    } else {
      objectWillChange.send()
      rebuildDerivedCaches()
    }
  }

  func moveListToUngroupedEnd(_ listID: UUID) {
    guard let uid = account?.uid,
          let list = records[listID], list.kind == .list, list.deletedAt == nil else { return }
    var ordered = cachedLists.map(\.id)
    guard let idx = ordered.firstIndex(of: listID) else { return }
    let wasGrouped = list.listGroupInfo != nil
    guard wasGrouped || idx != ordered.count - 1 else { return }
    ordered.remove(at: idx)
    ordered.append(listID)
    listOrder = ordered
    saveListOrder(uid)
    if wasGrouped {
      assignList(listID, toGroup: nil, appendToGroupEnd: false)
    } else {
      objectWillChange.send()
      rebuildDerivedCaches()
    }
  }

  private func loadListOrder(_ uid: String) {
    let raw = defaults.stringArray(forKey: "yunleTodoListOrder.\(uid)") ?? []
    listOrder = raw.compactMap(UUID.init(uuidString:))
  }

  private func saveListOrder(_ uid: String) {
    defaults.set(listOrder.map { $0.uuidString.lowercased() }, forKey: "yunleTodoListOrder.\(uid)")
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
    let groupJSON = listGroups[idx].groupJSON
    let memberLists = lists.filter { $0.listGroupInfo?.id == groupID }
    let ops = memberLists.map {
      TodoQueuedMutation(
        recordID: $0.id,
        kind: .list,
        operation: .patch(["group": .set(groupJSON)])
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
    var orderChanged = false

    let pendingListIDs = Set(pendingQueue.map(\.recordID))
    var discoveredOrder: [String] = []
    var cloudMeta: [String: (name: String, order: Int?)] = [:]
    var hasPendingMemberByGroup: [String: Bool] = [:]

    for list in lists {
      guard let info = list.listGroupInfo else { continue }
      let isPending = pendingListIDs.contains(list.id)
      if isPending {
        hasPendingMemberByGroup[info.id] = true
      }
      if cloudMeta[info.id] == nil {
        discoveredOrder.append(info.id)
        cloudMeta[info.id] = (info.name, isPending ? nil : list.listGroupOrder)
      } else if !isPending, let existing = cloudMeta[info.id] {
        cloudMeta[info.id] = (info.name, existing.order ?? list.listGroupOrder)
      }
    }

    for groupID in discoveredOrder {
      guard let meta = cloudMeta[groupID] else { continue }
      if let idx = updated.firstIndex(where: { $0.id == groupID }) {
        if hasPendingMemberByGroup[groupID] != true {
          if updated[idx].name != meta.name {
            updated[idx].name = meta.name
            changed = true
          }
          if let cloudOrder = meta.order, updated[idx].order != cloudOrder {
            updated[idx].order = cloudOrder
            changed = true
            orderChanged = true
          }
        }
      } else {
        let initialOrder = meta.order ?? updated.count
        updated.append(TodoListGroup(id: groupID, name: meta.name, order: initialOrder, isExpanded: true))
        changed = true
        if meta.order != nil {
          orderChanged = true
        }
      }
    }

    if orderChanged {
      let indexed = Array(updated.enumerated())
      updated = indexed.sorted { lhs, rhs in
        if lhs.element.order != rhs.element.order {
          return lhs.element.order < rhs.element.order
        }
        return lhs.offset < rhs.offset
      }.map(\.element)
      for idx in updated.indices where updated[idx].order != idx {
        updated[idx].order = idx
      }
    }

    if changed {
      listGroups = updated
      saveGroups(uid)
    }
  }

  // MARK: - Group Configuration Export & Batch Apply

  func exportGroupConfiguration(now: Date = .now) -> TodoGroupConfiguration {
    let groups = listGroups.map { group in
      let memberEntries = lists
        .filter { $0.listGroupInfo?.id == group.id }
        .map {
          TodoGroupConfiguration.ListEntry(
            id: $0.id.uuidString.lowercased(),
            title: $0.title,
            colorKey: $0.listColorKey,
            iconKey: $0.listIconKey
          )
        }
      return TodoGroupConfiguration.GroupEntry(id: group.id, name: group.name, lists: memberEntries)
    }
    let ungrouped = lists
      .filter { $0.listGroupInfo == nil }
      .map {
        TodoGroupConfiguration.ListEntry(
          id: $0.id.uuidString.lowercased(),
          title: $0.title,
          colorKey: $0.listColorKey,
          iconKey: $0.listIconKey
        )
      }
    return TodoGroupConfiguration(
      exportedAt: TodoDateCoding.isoString(from: now),
      groups: groups,
      ungrouped: ungrouped
    )
  }

  private struct ResolvedGroupConfig {
    struct TargetGroup {
      let group: TodoListGroup
      let isNew: Bool
      let entries: [ResolvedListEntry]
      let missingEntries: [TodoGroupConfiguration.ListEntry]
    }

    struct ResolvedListEntry {
      let existing: YunleTodoRecord?
      let entry: TodoGroupConfiguration.ListEntry
      let targetGroup: TodoListGroup?
    }

    let allGroups: [TodoListGroup]
    let targetGroups: [TargetGroup]
    let ungroupedEntries: [ResolvedListEntry]
    let ungroupedMissing: [TodoGroupConfiguration.ListEntry]
    let untouchedExistingLists: [YunleTodoRecord]
  }

  private func resolveGroupConfiguration(_ config: TodoGroupConfiguration) -> ResolvedGroupConfig {
    let liveLists = lists
    var unclaimed = Set(liveLists.map(\.id))
    let byIDString = Dictionary(uniqueKeysWithValues: liveLists.map { ($0.id.uuidString.lowercased(), $0) })

    func claimList(for entry: TodoGroupConfiguration.ListEntry) -> YunleTodoRecord? {
      if let rawID = entry.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         !rawID.isEmpty,
         let matched = byIDString[rawID],
         unclaimed.contains(matched.id) {
        unclaimed.remove(matched.id)
        return matched
      }
      let targetTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if let matched = liveLists.first(where: {
        unclaimed.contains($0.id)
          && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(targetTitle) == .orderedSame
      }) {
        unclaimed.remove(matched.id)
        return matched
      }
      return nil
    }

    var usedGroupIDs: Set<String> = []
    var orderedGroups: [TodoListGroup] = []
    var groupSpecs: [(group: TodoListGroup, isNew: Bool, entries: [TodoGroupConfiguration.ListEntry])] = []

    for groupEntry in config.groups {
      let cleanName = groupEntry.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let matchedGroup: TodoListGroup? = {
        if let rawID = groupEntry.id?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawID.isEmpty,
           let byID = listGroups.first(where: { $0.id == rawID && !usedGroupIDs.contains($0.id) }) {
          return byID
        }
        return listGroups.first {
          !usedGroupIDs.contains($0.id)
            && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(cleanName) == .orderedSame
        }
      }()

      let resolvedGroup: TodoListGroup
      let isNew: Bool
      if let matchedGroup {
        usedGroupIDs.insert(matchedGroup.id)
        resolvedGroup = TodoListGroup(
          id: matchedGroup.id,
          name: cleanName,
          order: orderedGroups.count,
          isExpanded: matchedGroup.isExpanded
        )
        isNew = false
      } else {
        let newID = (groupEntry.id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
          $0.isEmpty || usedGroupIDs.contains($0) ? nil : $0
        } ?? UUID().uuidString.lowercased()
        usedGroupIDs.insert(newID)
        resolvedGroup = TodoListGroup(id: newID, name: cleanName, order: orderedGroups.count, isExpanded: true)
        isNew = true
      }
      orderedGroups.append(resolvedGroup)
      groupSpecs.append((resolvedGroup, isNew, groupEntry.lists))
    }

    for existing in listGroups where !usedGroupIDs.contains(existing.id) {
      orderedGroups.append(TodoListGroup(
        id: existing.id,
        name: existing.name,
        order: orderedGroups.count,
        isExpanded: existing.isExpanded
      ))
    }

    var targetGroups: [ResolvedGroupConfig.TargetGroup] = []
    for spec in groupSpecs {
      var resolvedEntries: [ResolvedGroupConfig.ResolvedListEntry] = []
      var missing: [TodoGroupConfiguration.ListEntry] = []
      for entry in spec.entries {
        if let matched = claimList(for: entry) {
          resolvedEntries.append(.init(existing: matched, entry: entry, targetGroup: spec.group))
        } else {
          missing.append(entry)
        }
      }
      targetGroups.append(.init(group: spec.group, isNew: spec.isNew, entries: resolvedEntries, missingEntries: missing))
    }

    var ungroupedEntries: [ResolvedGroupConfig.ResolvedListEntry] = []
    var ungroupedMissing: [TodoGroupConfiguration.ListEntry] = []
    for entry in config.ungrouped {
      if let matched = claimList(for: entry) {
        ungroupedEntries.append(.init(existing: matched, entry: entry, targetGroup: nil))
      } else {
        ungroupedMissing.append(entry)
      }
    }

    let untouched = liveLists.filter { unclaimed.contains($0.id) }
    return ResolvedGroupConfig(
      allGroups: orderedGroups,
      targetGroups: targetGroups,
      ungroupedEntries: ungroupedEntries,
      ungroupedMissing: ungroupedMissing,
      untouchedExistingLists: untouched
    )
  }

  private func listPatchForGroupConfig(existing: YunleTodoRecord,
                                        targetGroup: TodoListGroup?,
                                        entry: TodoGroupConfiguration.ListEntry?) -> [String: TodoPatchValue] {
    var patch: [String: TodoPatchValue] = [:]
    if let targetGroup {
      let currentInfo = existing.listGroupInfo
      if currentInfo?.id != targetGroup.id || currentInfo?.name != targetGroup.name {
        patch["group"] = .set(targetGroup.groupJSON)
      }
    } else if existing.listGroupInfo != nil {
      patch["group"] = .remove
    }

    if let rawColor = entry?.colorKey, let preset = TodoListColorPreset(rawValue: rawColor) {
      if preset == .orange {
        if existing.listColorKey != nil { patch["colorKey"] = .remove }
      } else if existing.listColorKey != preset.rawValue {
        patch["colorKey"] = .set(.string(preset.rawValue))
      }
    }

    if let rawIcon = entry?.iconKey, let preset = TodoListIconPreset(rawValue: rawIcon) {
      if preset == .list {
        if existing.listIconKey != nil { patch["iconKey"] = .remove }
      } else if existing.listIconKey != preset.rawValue {
        patch["iconKey"] = .set(.string(preset.rawValue))
      }
    }
    return patch
  }

  func previewGroupConfiguration(_ config: TodoGroupConfiguration) -> TodoGroupConfigPlan {
    let resolved = resolveGroupConfiguration(config)
    var newGroupCount = 0
    var matchedListCount = 0
    var movedListCount = 0
    var updatedListCount = 0
    var missingListTitles: [String] = []
    var groupSummaries: [TodoGroupConfigPlan.GroupSummary] = []

    var plannedSequence: [(existing: YunleTodoRecord, targetGroup: TodoListGroup?, entry: TodoGroupConfiguration.ListEntry?)] = []

    for tg in resolved.targetGroups {
      if tg.isNew { newGroupCount += 1 }
      for item in tg.entries {
        guard let existing = item.existing else { continue }
        matchedListCount += 1
        if existing.listGroupInfo?.id != tg.group.id {
          movedListCount += 1
        }
        plannedSequence.append((existing, tg.group, item.entry))
      }
      let missingTitles = tg.missingEntries.map(\.title)
      missingListTitles.append(contentsOf: missingTitles)
      groupSummaries.append(.init(
        id: tg.group.id,
        name: tg.group.name,
        isNew: tg.isNew,
        matchedListTitles: tg.entries.compactMap { $0.existing?.title },
        missingListTitles: missingTitles
      ))
    }

    for item in resolved.ungroupedEntries {
      guard let existing = item.existing else { continue }
      matchedListCount += 1
      if existing.listGroupInfo != nil {
        movedListCount += 1
      }
      plannedSequence.append((existing, nil, item.entry))
    }
    missingListTitles.append(contentsOf: resolved.ungroupedMissing.map(\.title))

    let groupByID = Dictionary(uniqueKeysWithValues: resolved.allGroups.map { ($0.id, $0) })
    for existing in resolved.untouchedExistingLists {
      let keptGroup = existing.listGroupInfo.flatMap { groupByID[$0.id] }
      plannedSequence.append((existing, keptGroup, nil))
    }

    for item in plannedSequence {
      let patch = listPatchForGroupConfig(
        existing: item.existing,
        targetGroup: item.targetGroup,
        entry: item.entry
      )
      if !patch.isEmpty {
        updatedListCount += 1
      }
    }

    let hasOrderChange = resolved.allGroups.map(\.id) != listGroups.map(\.id)
      || plannedSequence.map(\.existing.id) != lists.map(\.id)

    return TodoGroupConfigPlan(
      newGroupCount: newGroupCount,
      matchedListCount: matchedListCount,
      movedListCount: movedListCount,
      updatedListCount: updatedListCount,
      hasOrderChange: hasOrderChange,
      missingListTitles: missingListTitles,
      groupSummaries: groupSummaries,
      ungroupedMatchedTitles: resolved.ungroupedEntries.compactMap { $0.existing?.title }
    )
  }

  @discardableResult
  func applyGroupConfiguration(_ config: TodoGroupConfiguration, createMissingLists: Bool = false) -> TodoGroupConfigApplyResult {
    guard let uid = account?.uid else {
      return TodoGroupConfigApplyResult(createdGroups: 0, createdLists: 0, updatedLists: 0, skippedMissingLists: 0)
    }
    let resolved = resolveGroupConfiguration(config)
    let createdGroups = resolved.targetGroups.filter(\.isNew).count

    listGroups = resolved.allGroups
    saveGroups(uid)

    enum PlannedItem {
      case existing(YunleTodoRecord, TodoListGroup?, TodoGroupConfiguration.ListEntry?)
      case create(TodoGroupConfiguration.ListEntry, TodoListGroup?)
    }

    var sequence: [PlannedItem] = []
    var skippedMissing = 0

    for tg in resolved.targetGroups {
      for item in tg.entries {
        if let existing = item.existing {
          sequence.append(.existing(existing, tg.group, item.entry))
        }
      }
      if createMissingLists {
        for entry in tg.missingEntries {
          sequence.append(.create(entry, tg.group))
        }
      } else {
        skippedMissing += tg.missingEntries.count
      }
    }

    for item in resolved.ungroupedEntries {
      if let existing = item.existing {
        sequence.append(.existing(existing, nil, item.entry))
      }
    }
    if createMissingLists {
      for entry in resolved.ungroupedMissing {
        sequence.append(.create(entry, nil))
      }
    } else {
      skippedMissing += resolved.ungroupedMissing.count
    }

    let groupByID = Dictionary(uniqueKeysWithValues: resolved.allGroups.map { ($0.id, $0) })
    for existing in resolved.untouchedExistingLists {
      let keptGroup = existing.listGroupInfo.flatMap { groupByID[$0.id] }
      sequence.append(.existing(existing, keptGroup, nil))
    }

    var finalOrderedIDs: [UUID] = []
    var ops: [TodoQueuedMutation] = []
    var createdLists = 0
    var updatedLists = 0

    for item in sequence {
      switch item {
      case .existing(let existing, let targetGroup, let entry):
        finalOrderedIDs.append(existing.id)
        let patch = listPatchForGroupConfig(
          existing: existing,
          targetGroup: targetGroup,
          entry: entry
        )
        if !patch.isEmpty {
          ops.append(TodoQueuedMutation(recordID: existing.id, kind: .list, operation: .patch(patch)))
          updatedLists += 1
        }
      case .create(let entry, let targetGroup):
        let newID = UUID()
        finalOrderedIDs.append(newID)
        var fields: [String: TodoJSON] = [
          "title": .string(String(entry.title.prefix(256))),
        ]
        if let targetGroup {
          fields["group"] = targetGroup.groupJSON
        }
        if let rawColor = entry.colorKey,
           let preset = TodoListColorPreset(rawValue: rawColor),
           preset != .orange {
          fields["colorKey"] = .string(preset.rawValue)
        }
        if let rawIcon = entry.iconKey,
           let preset = TodoListIconPreset(rawValue: rawIcon),
           preset != .list {
          fields["iconKey"] = .string(preset.rawValue)
        }
        ops.append(TodoQueuedMutation(recordID: newID, kind: .list, operation: .create(fields)))
        createdLists += 1
      }
    }

    listOrder = finalOrderedIDs
    saveListOrder(uid)
    if !ops.isEmpty {
      _ = enqueue(ops)
    } else {
      objectWillChange.send()
      rebuildDerivedCaches()
    }

    return TodoGroupConfigApplyResult(
      createdGroups: createdGroups,
      createdLists: createdLists,
      updatedLists: updatedLists,
      skippedMissingLists: skippedMissing
    )
  }

  // MARK: - Queries, Suggestions, Sorting & Preferences

  func listTitle(for id: UUID?) -> String {
    guard let id else { return String(appLocalized: "收集箱") }
    if let list = records[id], list.kind == .list, list.deletedAt == nil {
      return list.title
    }
    return String(appLocalized: "原清单不可用")
  }

  func displayMeta(for record: YunleTodoRecord) -> TodoTaskDisplayMeta {
    if Calendar.current.timeZone.identifier == cachedTimeZoneIdentifier,
       Calendar.current.identifier == cachedCalendarIdentifier,
       let cached = cachedTaskMeta[record.id] {
      return cached
    }
    return TodoTaskDisplayMeta(record: record)
  }

  func openCount(for scope: TodoScope, now: Date = .now) -> Int {
    switch scope {
    case .myDay:
      let dayKey = TodoDateCoding.localDayString(for: now)
      if dayKey == cachedMyDayOpenCount.dayKey {
        return cachedMyDayOpenCount.count
      }
      var count = 0
      for task in cachedTasks where !task.completed {
        let myDay = cachedTaskMeta[task.id]?.myDayDate ?? task.myDayDate
        if myDay == dayKey { count += 1 }
      }
      return count
    case .important:
      return cachedOpenCountImportant
    case .planned:
      return cachedOpenCountPlanned
    case .all:
      return cachedOpenCountAll
    case .inbox:
      return cachedOpenCountInbox
    case .list(let listID):
      return cachedOpenCountByList[listID] ?? 0
    }
  }

  func openCount(forGroup groupID: String) -> Int {
    var total = 0
    for list in cachedLists where list.listGroupInfo?.id == groupID {
      total += cachedOpenCountByList[list.id] ?? 0
    }
    return total
  }

  func tasksForScope(_ scope: TodoScope, now: Date = .now) -> [YunleTodoRecord] {
    switch scope {
    case .myDay:
      let dayKey = TodoDateCoding.localDayString(for: now)
      return cachedTasks.filter { (cachedTaskMeta[$0.id]?.myDayDate ?? $0.myDayDate) == dayKey }
    case .important:
      return cachedImportantTasks
    case .planned:
      return cachedPlannedTasks
    case .all:
      return cachedTasks
    case .inbox:
      return cachedInboxTasks
    case .list(let listID):
      return cachedTasksByList[listID] ?? []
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

  func manualTaskOrder(for scope: TodoScope) -> [UUID: Int] {
    guard let uid = account?.uid else { return [:] }
    let key = scope.storageKey
    let ids: [UUID]
    if let cached = taskOrderCache[key] {
      ids = cached
    } else {
      let raw = defaults.stringArray(forKey: "yunleTodoTaskOrder.\(uid).\(key)") ?? []
      ids = raw.compactMap(UUID.init(uuidString:))
      taskOrderCache[key] = ids
    }
    return Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
  }

  func moveTaskOrder(_ draggedTaskID: UUID,
                     toTargetTask targetTaskID: UUID,
                     in scope: TodoScope,
                     visibleOpenTaskIDs: [UUID]) {
    guard let uid = account?.uid,
          draggedTaskID != targetTaskID,
          scope != .planned else { return }
    var ordered = visibleOpenTaskIDs
    guard let sourceIdx = ordered.firstIndex(of: draggedTaskID),
          let targetIdx = ordered.firstIndex(of: targetTaskID) else { return }
    ordered.remove(at: sourceIdx)
    ordered.insert(draggedTaskID, at: targetIdx)
    objectWillChange.send()
    let key = scope.storageKey
    taskOrderCache[key] = ordered
    defaults.set(ordered.map { $0.uuidString.lowercased() }, forKey: "yunleTodoTaskOrder.\(uid).\(key)")
  }

  func filteredAndSortedTasks(scope: TodoScope,
                              search: String,
                              includeCompleted: Bool,
                              now: Date = .now) -> (open: [(YunleTodoRecord, String?)], completed: [(YunleTodoRecord, String?)]) {
    let scoped = tasksForScope(scope, now: now)
    let pref = sortPreference(for: scope)
    let manualOrder = pref.field == .manualDefault ? manualTaskOrder(for: scope) : [:]
    let sorted = TodoSortEngine.sort(scoped, by: pref, manualOrder: manualOrder)
    let cleanSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)

    var open: [(YunleTodoRecord, String?)] = []
    var completed: [(YunleTodoRecord, String?)] = []
    open.reserveCapacity(sorted.count)

    if cleanSearch.isEmpty {
      for task in sorted {
        if task.completed {
          if includeCompleted { completed.append((task, nil)) }
        } else {
          open.append((task, nil))
        }
      }
      return (open, completed)
    }

    for task in sorted {
      let match = TodoSearchEngine.match(
        record: task,
        query: cleanSearch,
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
    let useCachedDue = calendar == .current
    var grouped: [TodoPlannedBucket: [YunleTodoRecord]] = [:]
    for task in allMatched {
      let due = useCachedDue
        ? (cachedTaskMeta[task.id]?.dueDate ?? task.dueDate(calendar: calendar))
        : task.dueDate(calendar: calendar)
      guard let due else { continue }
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
    guard let uid = account?.uid else { return .default }
    let key = scope.storageKey
    if let cached = sortPreferenceCache[key] { return cached }
    let resolved: TodoSortPreference
    if let data = defaults.data(forKey: "yunleTodoSort.\(uid).\(key)"),
       let decoded = try? JSONDecoder().decode(TodoSortPreference.self, from: data) {
      resolved = decoded
    } else {
      resolved = .default
    }
    sortPreferenceCache[key] = resolved
    return resolved
  }

  func setSortPreference(_ pref: TodoSortPreference, for scope: TodoScope) {
    objectWillChange.send()
    let key = scope.storageKey
    sortPreferenceCache[key] = pref
    guard let uid = account?.uid, let data = try? JSONEncoder().encode(pref) else { return }
    defaults.set(data, forKey: "yunleTodoSort.\(uid).\(key)")
  }

  func showCompleted(for scope: TodoScope) -> Bool {
    guard let uid = account?.uid else { return true }
    let key = scope.storageKey
    if let cached = showCompletedCache[key] { return cached }
    let defaultsKey = "yunleTodoShowCompleted.\(uid).\(key)"
    let resolved = defaults.object(forKey: defaultsKey) == nil ? true : defaults.bool(forKey: defaultsKey)
    showCompletedCache[key] = resolved
    return resolved
  }

  func setShowCompleted(_ value: Bool, for scope: TodoScope) {
    objectWillChange.send()
    let key = scope.storageKey
    showCompletedCache[key] = value
    guard let uid = account?.uid else { return }
    defaults.set(value, forKey: "yunleTodoShowCompleted.\(uid).\(key)")
  }

  // MARK: - Environment Time Rollover, Notifications & Draft Flush

  func handleEnvironmentTimeChange(now: Date = .now) {
    let nextKey = TodoDateCoding.localDayString(for: now)
    let nextStart = Calendar.current.startOfDay(for: now)
    let calendarChanged = Calendar.current.timeZone.identifier != cachedTimeZoneIdentifier
      || Calendar.current.identifier != cachedCalendarIdentifier
    let dayChanged = nextKey != currentDayKey

    if dayChanged {
      currentDayKey = nextKey
    }
    if nextStart != currentDayStart {
      currentDayStart = nextStart
    }
    if calendarChanged {
      rebuildDerivedCaches()
    } else if dayChanged {
      rebuildMyDayCache(for: nextKey)
    }
    reconcileReminders(now: now)
    calendar.refreshIfEnabled(referenceDate: now)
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
          let currentOccurrenceISO = task.reminderOccurrenceISO else {
      return
    }
    let matchesCurrent = currentOccurrenceISO == reminderISO
    let matchesLegacy = !matchesCurrent
      && TodoDateCoding.legacyReminderOccurrenceISO(from: task.value?["reminderDateTime"]) == reminderISO
    guard matchesCurrent || matchesLegacy else {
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
