import AppKit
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

enum TodoMigrationUploadBanner: Equatable {
  case nothingToUpload
  case stoppedDueToQuota(uploaded: Int)
  case partialFailure(uploaded: Int, skippedDuplicates: Int, failed: Int)
  case uploadedWithDuplicates(uploaded: Int, skippedDuplicates: Int)
  case uploadedAll(uploaded: Int)
  case allDuplicates(skippedDuplicates: Int)

  var isError: Bool {
    switch self {
    case .stoppedDueToQuota, .partialFailure:
      return true
    case .nothingToUpload, .uploadedWithDuplicates, .uploadedAll, .allDuplicates:
      return false
    }
  }

  var message: String {
    switch self {
    case .nothingToUpload:
      return String(appLocalized: "没有需要上传到云端的迁移图片。")
    case let .stoppedDueToQuota(uploaded):
      return String(
        format: String(appLocalized: "已上传 %lld 张迁移图片，因云盘空间已满而停止。请删除旧附件或升级会员后继续。"),
        Int64(uploaded)
      )
    case let .partialFailure(uploaded, skippedDuplicates, failed):
      return String(
        format: String(appLocalized: "已上传 %1$lld 张迁移图片，%2$lld 张跳过，%3$lld 张上传失败。"),
        Int64(uploaded),
        Int64(skippedDuplicates),
        Int64(failed)
      )
    case let .uploadedWithDuplicates(uploaded, skippedDuplicates):
      return String(
        format: String(appLocalized: "已将 %1$lld 张迁移图片上传至云端，跳过 %2$lld 张重复图片。"),
        Int64(uploaded),
        Int64(skippedDuplicates)
      )
    case let .uploadedAll(uploaded):
      return String(
        format: String(appLocalized: "已将 %lld 张迁移图片上传至云端。"),
        Int64(uploaded)
      )
    case let .allDuplicates(skippedDuplicates):
      return String(
        format: String(appLocalized: "所有 %lld 张迁移图片均已在云端，无需重复上传。"),
        Int64(skippedDuplicates)
      )
    }
  }
}

private struct TodoCacheSnapshot: Codable, Sendable {
  static let currentSchemaVersion = 2
  let schemaVersion: Int
  let accountUID: String
  let cursor: String
  let savedAt: Date
  let records: [YunleTodoRecord]
  let quarantinedTaskIDs: [UUID]?
  let quarantinedNullValueTaskIDs: [UUID]?
  let quarantinedVersionByTask: [String: Int]?
  let quarantinedDisplayAttachmentsByTask: [String: [TodoCloudAttachment]]?
  let syncOrderByID: [String: Int64]?
  let inferredCreatedAtByID: [String: Date]?
}

private actor TodoCacheWriter {
  private var latestRevisionByPath: [String: Int] = [:]

  func save(_ snapshot: TodoCacheSnapshot, to url: URL, revision: Int) -> Bool {
    let key = url.path
    guard revision > (latestRevisionByPath[key] ?? -1) else { return false }
    do {
      let directory = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let data = try JSONEncoder().encode(snapshot)
      try data.write(to: url, options: [.atomic])
      latestRevisionByPath[key] = revision
      return true
    } catch {
      // Cache persistence is best-effort and must never surface errors or block sync.
      return false
    }
  }

  func remove(at url: URL, revision: Int) {
    let key = url.path
    guard revision > (latestRevisionByPath[key] ?? -1) else { return }
    latestRevisionByPath[key] = revision
    try? FileManager.default.removeItem(at: url)
  }
}

struct TodoMigrationUploadSummary: Equatable, Sendable {
  let uploaded: Int
  let skippedDuplicates: Int
  let failed: Int
  let stoppedDueToQuota: Bool
}

@MainActor
final class YunleTodoStore: ObservableObject {
  static let defaultPendingDirectory = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-pending")
  static let defaultCacheDirectory = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-cache")
  static let defaultAttachmentsDirectory = WorkspaceFile.defaultURL.deletingLastPathComponent().appending(path: "todo-attachments")
  static let profileTTL: TimeInterval = 15 * 60

  @Published private(set) var accountLabel: String?
  @Published private(set) var accountAvatarURL: URL?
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
  @Published private(set) var attachmentUploads: [UUID: [TodoAttachmentUpload]] = [:]
  @Published private(set) var attachmentQuota: TodoAttachmentQuota?
  @Published private(set) var migratingAttachments = false
  @Published private(set) var migrationUploadProgress: (completed: Int, total: Int)?
  @Published private(set) var migrationUploadBanner: TodoMigrationUploadBanner?
  var migrationUploadBannerMessage: String? { migrationUploadBanner?.message }
  var migrationUploadBannerIsError: Bool { migrationUploadBanner?.isError ?? false }
  @Published private(set) var sessionRevision = UUID()
  @Published private(set) var listGroups: [TodoListGroup] = []
  @Published private(set) var currentDayKey: String = TodoDateCoding.localDayString(for: .now)
  @Published private(set) var currentDayStart: Date = Calendar.current.startOfDay(for: .now)
  @Published private(set) var lastSyncedAt: Date?
  @Published var pendingFocusTaskID: UUID?
  @Published var pendingFocusScope: TodoScope?
  @Published var pendingShowAbout = false
  @Published var undoRecurringBanner: TodoRecurringUndoBanner?
  enum MicrosoftBannerTone: Equatable, Sendable {
    case progress
    case info
    case success
    case error
  }

  enum MicrosoftBannerActionKind: Equatable, Sendable {
    case none
    case cancelSync
    case checkAuthorization
    case retryOnly
    case refreshAndRetry
    case viewImported
  }

  @Published private(set) var microsoftStatus: YunleMicrosoftStatus?
  @Published private(set) var syncingMicrosoft = false
  @Published private(set) var microsoftBannerMessage: String?
  @Published private(set) var microsoftBannerIsError = false
  @Published private(set) var microsoftBannerTone: MicrosoftBannerTone = .info
  @Published private(set) var microsoftBannerAction: MicrosoftBannerActionKind = .none
  @Published private(set) var pendingMicrosoftBrowserConnect = false
  @Published private(set) var lastMicrosoftImportedTaskID: UUID?

  /// Persistent default list ID for Quick Capture (`YunleCaptureControls`).
  @Published var selectedListID = "" {
    didSet { if let uid = account?.uid { defaults.set(selectedListID, forKey: "yunleTodoList.\(uid)") } }
  }

  let reminders: TodoReminderScheduler
  let calendar: TodoCalendarService
  private var flushDraftHandlers: [UUID: () -> Bool] = [:]
  private var sessionInvalidationHandlers: [UUID: @MainActor () -> Void] = [:]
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
  private var syncOrderByID: [UUID: Int64] = [:]
  private var nextSyncOrder: Int64 = 0
  private var inferredCreatedAtByID: [UUID: Date] = [:]
  private var account: YunleAccount?
  private var cursor = "0"
  private var revision = UUID()
  private var restored = false
  private var refreshTask: Task<YunleAccount, Error>?
  private var profileRefreshTask: Task<Void, Never>?
  private var lastProfileAttemptAt: Date?
  private var microsoftStatusTask: Task<Void, Never>?
  private var activeMicrosoftSyncTask: Task<Void, Never>?
  private var activeMicrosoftSyncID: UUID?
  private var microsoftBannerAutoDismissTask: Task<Void, Never>?
  private var microsoftLastStatusFetchAt: Date?
  private var microsoftLastStatusRevision: UUID?
  private static let microsoftStatusTTL: TimeInterval = 5 * 60
  private var quotaRefreshTask: (generation: Int, task: Task<Void, Never>)?
  private var quotaGeneration = 0
  private enum AttachmentUploadOutcome {
    case committed
    case failed(Error)
    case abandoned
  }
  private var activeSyncTask: Task<Bool, Never>?
  private var drainTask: Task<Bool, Never>?
  private var drainTaskID: UUID?
  private var needsResync = false
  private var cacheRevision = 0
  private var pendingFileUnavailable = false
  private var occurrenceSuccessors: [String: UUID] = [:]
  private var pendingNotificationActions: [(taskID: UUID, accountUID: String, reminderISO: String, action: TodoNotificationAction, receivedAt: Date)] = []
  private struct TodoPendingUploadPayload {
    let prepared: TodoPreparedImage
    var mutationID: UUID
    var presignedAttachmentID: String?
    var uploadCompleted: Bool = false
  }

  private static let maxRetainedFailedPayloads = 20
  private static let maxRetainedFailedBytes = 50 * 1024 * 1024

  private let vault: any YunleAccountStorage
  private let client: YunleTodoClient
  private let defaults: UserDefaults
  private let pendingDirectory: URL
  private let cacheDirectory: URL
  private let attachmentDiskCache: TodoAttachmentDiskCache
  private let cacheWriter = TodoCacheWriter()
  private let openExternalURL: @MainActor (URL) -> Void
  private var uploadPayloads: [UUID: TodoPendingUploadPayload] = [:]
  private var uploadPayloadOrder: [UUID] = []
  private var activeAttachmentDownloads: [String: (id: UUID, task: Task<Data, Error>)] = [:]
  private var activeAttachmentUploads: [UUID: (token: UUID, task: Task<AttachmentUploadOutcome, Never>)] = [:]
  private var activeMigrationUploadIDs: Set<UUID> = []
  private var uploadedMigrationSourceDigestsByTask: [UUID: [String: String]] = [:]
  private var migrationBackupGeneration = 0
  private var inFlightDeleteCounts: [String: Int] = [:]
  private var attachmentCommitActive: Set<UUID> = []
  private var attachmentCommitWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  private var tasksNeedingResyncBeforeDrain: Set<UUID> = []
  private var tasksInFlightAttachmentMutation: Set<UUID> = []
  private var attachmentMutationEpochByTask: [UUID: Int] = [:]
  private var prePublishAttachmentIDsByTask: [UUID: Set<String>] = [:]
  private var reservedIntakeCountByTask: [UUID: Int] = [:]
  private var reservedIntakeBytes: Int = 0
  private(set) var quarantinedAttachmentTaskIDs: Set<UUID> = []
  private var quarantinedNullValueTaskIDs: Set<UUID> = []
  private var quarantinedDisplayAttachmentsByTask: [UUID: [TodoCloudAttachment]] = [:]
  private var quarantinedVersionByTask: [UUID: Int] = [:]
  private var pendingInvalidatedFrozenMutationIDs: Set<UUID> = []
  private var verifiedAttachmentMemoryFallback: [String: Data] = [:]
  private var verifiedAttachmentMemoryFallbackOrder: [String] = []
  private var verifiedAttachmentMemoryFallbackBytes = 0
  private var inFlightAttachmentCleanupTasks: [String: Task<Bool, Never>] = [:]
  var onEnterTaskSerializationWaitForTesting: (@MainActor (UUID) -> Void)?
  var onJoinExistingDrainForTesting: (@MainActor () -> Void)?
  var microsoftSyncRecoveryDelays: [Duration] = [.seconds(3), .seconds(5), .seconds(8)]
  var microsoftBannerAutoDismissDelay: Duration? = .seconds(6)
  private static let maxMemoryFallbackBytes = 64 * 1024 * 1024

  init(defaults: UserDefaults = .standard,
       vault: any YunleAccountStorage = YunleAccountKeychain(),
       client: YunleTodoClient? = nil,
       pendingDirectory: URL = YunleTodoStore.defaultPendingDirectory,
       cacheDirectory: URL? = nil,
       attachmentsDirectory: URL? = nil,
       attachmentKeyStorage: (any TodoAttachmentKeyStorage)? = nil,
       attachmentDiskCache: TodoAttachmentDiskCache? = nil,
       reminders: TodoReminderScheduler? = nil,
       calendar: TodoCalendarService? = nil,
       openExternalURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
    self.defaults = defaults
    self.vault = vault
    self.pendingDirectory = pendingDirectory
    self.cacheDirectory = cacheDirectory
      ?? (pendingDirectory == Self.defaultPendingDirectory
        ? Self.defaultCacheDirectory
        : pendingDirectory.appending(path: "cache"))
    let resolvedAttachmentsDirectory = attachmentsDirectory
      ?? (pendingDirectory == Self.defaultPendingDirectory
        ? Self.defaultAttachmentsDirectory
        : pendingDirectory.appending(path: "attachments"))
    let resolvedKeyStorage: any TodoAttachmentKeyStorage = attachmentKeyStorage
      ?? (pendingDirectory == Self.defaultPendingDirectory
        ? KeychainTodoAttachmentKeyStorage()
        : MemoryTodoAttachmentKeyStorage())
    self.attachmentDiskCache = attachmentDiskCache ?? TodoAttachmentDiskCache(
      rootDirectory: resolvedAttachmentsDirectory,
      keyStorage: resolvedKeyStorage
    )
    self.reminders = reminders ?? TodoReminderScheduler()
    self.calendar = calendar ?? TodoCalendarService(defaults: defaults)
    self.client = client ?? YunleTodoClient()
    self.openExternalURL = openExternalURL
  }

  // MARK: - Account Lifecycle & Auth

  private static func resyncBeforeDrainKey(_ uid: String) -> String {
    "yunleTodoResyncBeforeDrain.\(uid)"
  }

  private static func invalidatedFrozenMutationsKey(_ uid: String) -> String {
    "yunleTodoInvalidatedFrozenMutations.\(uid)"
  }

  private static let pendingAttachmentCleanupsKey = "yunleTodoPendingAttachmentCleanups"

  private func loadTasksNeedingResync(_ uid: String) {
    let raw = defaults.stringArray(forKey: Self.resyncBeforeDrainKey(uid)) ?? []
    tasksNeedingResyncBeforeDrain = Set(raw.compactMap(UUID.init(uuidString:)))
  }

  private func saveTasksNeedingResync(_ uid: String) {
    let key = Self.resyncBeforeDrainKey(uid)
    if tasksNeedingResyncBeforeDrain.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      let encoded = tasksNeedingResyncBeforeDrain.map { $0.uuidString.lowercased() }.sorted()
      defaults.set(encoded, forKey: key)
    }
  }

  private func loadInvalidatedFrozenMutations(_ uid: String) {
    let raw = defaults.stringArray(forKey: Self.invalidatedFrozenMutationsKey(uid)) ?? []
    pendingInvalidatedFrozenMutationIDs = Set(raw.compactMap(UUID.init(uuidString:)))
  }

  private func saveInvalidatedFrozenMutations(_ uid: String) {
    let key = Self.invalidatedFrozenMutationsKey(uid)
    if pendingInvalidatedFrozenMutationIDs.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      let encoded = pendingInvalidatedFrozenMutationIDs.map { $0.uuidString.lowercased() }.sorted()
      defaults.set(encoded, forKey: key)
    }
  }

  private func recordPendingAttachmentCleanup(_ uid: String) {
    var pending = Set(defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? [])
    pending.insert(uid)
    defaults.set(Array(pending).sorted(), forKey: Self.pendingAttachmentCleanupsKey)
  }

  private func clearPendingAttachmentCleanup(_ uid: String) {
    var pending = Set(defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? [])
    pending.remove(uid)
    if pending.isEmpty {
      defaults.removeObject(forKey: Self.pendingAttachmentCleanupsKey)
    } else {
      defaults.set(Array(pending).sorted(), forKey: Self.pendingAttachmentCleanupsKey)
    }
  }

  private func hasPendingAttachmentCleanup(for uid: String) -> Bool {
    (defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? []).contains(uid)
  }

  @discardableResult
  private func runAccountAttachmentCleanup(_ uid: String) async -> Bool {
    if let existing = inFlightAttachmentCleanupTasks[uid] {
      return await existing.value
    }
    guard hasPendingAttachmentCleanup(for: uid) else { return true }
    let task = Task<Bool, Never> { @MainActor [weak self] in
      guard let self else { return false }
      defer { self.inFlightAttachmentCleanupTasks.removeValue(forKey: uid) }
      guard self.hasPendingAttachmentCleanup(for: uid) else { return true }
      let removed = await self.attachmentDiskCache.removeAccount(uid)
      if removed {
        self.clearPendingAttachmentCleanup(uid)
      }
      return removed
    }
    inFlightAttachmentCleanupTasks[uid] = task
    return await task.value
  }

  private func scheduleAccountAttachmentCleanup(_ uid: String) {
    recordPendingAttachmentCleanup(uid)
    guard inFlightAttachmentCleanupTasks[uid] == nil else { return }
    Task { @MainActor [weak self] in
      _ = await self?.runAccountAttachmentCleanup(uid)
    }
  }

  private func ensurePendingCleanupCompleted(for uid: String) async -> Bool {
    if let inFlight = inFlightAttachmentCleanupTasks[uid] {
      _ = await inFlight.value
    }
    if hasPendingAttachmentCleanup(for: uid) {
      return await runAccountAttachmentCleanup(uid)
    }
    return true
  }

  @discardableResult
  func retryPendingAttachmentCleanups() async -> Bool {
    let pending = defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? []
    var allSucceeded = true
    for uid in pending {
      if !(await runAccountAttachmentCleanup(uid)) {
        allSucceeded = false
      }
    }
    return allSucceeded
  }

  func restore() {
    guard !restored else { return }
    error = nil
    do {
      if let saved = try vault.load(), saved.matchesIssuer {
        setAccount(saved, clearNotifications: false)
      }
      restored = true
      if !(defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? []).isEmpty {
        Task { @MainActor [weak self] in
          guard let self else { return }
          _ = await self.retryPendingAttachmentCleanups()
        }
      }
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
        defaults.removeObject(forKey: Self.resyncBeforeDrainKey(previousUID))
        let url = cacheFile(previousUID)
        try? FileManager.default.removeItem(at: url)
        cacheRevision += 1
        let rev = cacheRevision
        Task {
          await cacheWriter.remove(at: url, revision: rev)
        }
      }
      error = nil
    } catch { self.error = error.localizedDescription }
  }

  func signIn(switchAccount: Bool = false) async {
    guard !working else { return }
    restore()
    let expectedRevision = revision
    working = true
    defer { working = false }
    do {
      var next = try await YunleTodoOAuth(transport: client.transport).login(switchAccount: switchAccount)
      guard expectedRevision == revision else { return }
      _ = try await client.page("0", access: next.access, uid: next.uid)
      guard revision == expectedRevision else { return }
      if let profile = try? await YunleTodoOAuth(transport: client.transport)
        .fetchUserInfo(accessToken: next.access, expectedSubject: next.uid) {
        if profile.hasProfileClaims {
          next.displayName = profile.displayName
          next.avatarURL = profile.avatarURL
        }
        next.profileUpdatedAt = .now
      }
      guard revision == expectedRevision else { return }
      try vault.save(next)
      setAccount(next, clearNotifications: account?.uid != next.uid)
      error = nil
      await sync()
    } catch { if revision == expectedRevision { self.error = error.localizedDescription } }
  }

  @discardableResult
  func registerSessionInvalidationHandler(
    expectedSessionRevision: UUID,
    handler: @escaping @MainActor () -> Void
  ) -> UUID? {
    guard sessionRevision == expectedSessionRevision else {
      handler()
      return nil
    }
    let token = UUID()
    sessionInvalidationHandlers[token] = handler
    return token
  }

  func unregisterSessionInvalidationHandler(_ token: UUID) {
    sessionInvalidationHandlers.removeValue(forKey: token)
  }

  func setAccount(_ new: YunleAccount?, clearNotifications: Bool) {
    let previousUID = account?.uid
    refreshTask?.cancel()
    refreshTask = nil
    profileRefreshTask?.cancel()
    profileRefreshTask = nil
    lastProfileAttemptAt = nil
    microsoftStatusTask?.cancel()
    microsoftStatusTask = nil
    activeMicrosoftSyncTask?.cancel()
    activeMicrosoftSyncTask = nil
    activeMicrosoftSyncID = nil
    microsoftBannerAutoDismissTask?.cancel()
    microsoftBannerAutoDismissTask = nil
    microsoftLastStatusFetchAt = nil
    microsoftLastStatusRevision = nil
    microsoftStatus = nil
    syncingMicrosoft = false
    setMicrosoftBanner(nil)
    pendingMicrosoftBrowserConnect = false
    lastMicrosoftImportedTaskID = nil
    syncOrderByID = [:]
    nextSyncOrder = 0
    inferredCreatedAtByID = [:]
    quotaRefreshTask?.task.cancel()
    quotaRefreshTask = nil
    quotaGeneration &+= 1
    attachmentQuota = nil
    migratingAttachments = false
    migrationBackupGeneration &+= 1
    migrationUploadProgress = nil
    migrationUploadBanner = nil
    activeSyncTask?.cancel()
    activeSyncTask = nil
    drainTask?.cancel()
    drainTask = nil
    drainTaskID = nil
    revision = UUID()
    sessionRevision = revision
    let invalidationHandlers = Array(sessionInvalidationHandlers.values)
    sessionInvalidationHandlers.removeAll()
    for handler in invalidationHandlers {
      handler()
    }
    account = new
    accountLabel = new?.effectiveLabel
    accountAvatarURL = new?.avatarURL.flatMap(URL.init(string:))
    serverRecords = [:]
    records = [:]
    clearDerivedCaches()
    pendingQueue = []
    pendingInvalidatedFrozenMutationIDs.removeAll()
    queueErrorPaused = false
    pendingFileUnavailable = false
    draining = false
    needsResync = false
    migrationFiles = [:]
    migrationBackupToken = ""
    migrationBackupNeedsReselect = false
    for entry in activeAttachmentDownloads.values {
      entry.task.cancel()
    }
    activeAttachmentDownloads.removeAll()
    for entry in activeAttachmentUploads.values {
      entry.task.cancel()
    }
    activeAttachmentUploads.removeAll()
    activeMigrationUploadIDs.removeAll()
    inFlightDeleteCounts.removeAll()
    attachmentCommitActive.removeAll()
    tasksNeedingResyncBeforeDrain.removeAll()
    tasksInFlightAttachmentMutation.removeAll()
    attachmentMutationEpochByTask.removeAll()
    prePublishAttachmentIDsByTask.removeAll()
    reservedIntakeCountByTask.removeAll()
    reservedIntakeBytes = 0
    quarantinedAttachmentTaskIDs.removeAll()
    quarantinedNullValueTaskIDs.removeAll()
    quarantinedDisplayAttachmentsByTask.removeAll()
    quarantinedVersionByTask.removeAll()
    for waiters in attachmentCommitWaiters.values {
      for waiter in waiters {
        waiter.resume()
      }
    }
    attachmentCommitWaiters.removeAll()
    attachmentUploads.removeAll()
    uploadedMigrationSourceDigestsByTask.removeAll()
    uploadPayloads.removeAll()
    uploadPayloadOrder.removeAll()
    verifiedAttachmentMemoryFallback.removeAll()
    verifiedAttachmentMemoryFallbackOrder.removeAll()
    verifiedAttachmentMemoryFallbackBytes = 0
    if let previousUID, previousUID != new?.uid {
      attachmentDiskCache.invalidateAccount(previousUID)
      scheduleAccountAttachmentCleanup(previousUID)
    }
    if !(defaults.stringArray(forKey: Self.pendingAttachmentCleanupsKey) ?? []).isEmpty {
      Task { @MainActor [weak self] in
        guard let self else { return }
        _ = await self.retryPendingAttachmentCleanups()
      }
    }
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
      loadInvalidatedFrozenMutations(uid)
      loadPending(uid)
      loadTasksNeedingResync(uid)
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
          (snapshot.schemaVersion == 1 || snapshot.schemaVersion == TodoCacheSnapshot.currentSchemaVersion),
          snapshot.accountUID == uid,
          Int64(snapshot.cursor) != nil else {
      return
    }
    for record in snapshot.records {
      mergeServerRecord(record)
    }
    if let quarantinedIDs = snapshot.quarantinedTaskIDs {
      quarantinedAttachmentTaskIDs.formUnion(quarantinedIDs)
    }
    if let nullIDs = snapshot.quarantinedNullValueTaskIDs {
      quarantinedNullValueTaskIDs.formUnion(nullIDs)
    }
    if let versions = snapshot.quarantinedVersionByTask {
      for (rawID, version) in versions {
        if let taskID = UUID(uuidString: rawID) {
          quarantinedVersionByTask[taskID] = max(quarantinedVersionByTask[taskID] ?? 0, version)
        }
      }
    }
    if let displayMap = snapshot.quarantinedDisplayAttachmentsByTask {
      for (rawID, attachments) in displayMap {
        if let taskID = UUID(uuidString: rawID),
           quarantinedAttachmentTaskIDs.contains(taskID) {
          quarantinedDisplayAttachmentsByTask[taskID] = attachments
        }
      }
    }
    if let savedSyncOrder = snapshot.syncOrderByID {
      for (rawID, order) in savedSyncOrder {
        if let id = UUID(uuidString: rawID),
           serverRecords[id]?.deletedAt == nil {
          syncOrderByID[id] = order
        }
      }
      nextSyncOrder = syncOrderByID.values.max() ?? 0
    }
    if let savedInferredDates = snapshot.inferredCreatedAtByID {
      for (rawID, date) in savedInferredDates {
        if let id = UUID(uuidString: rawID),
           let record = serverRecords[id],
           record.kind == .task,
           record.deletedAt == nil,
           record.createdDate == nil {
          inferredCreatedAtByID[id] = date
        }
      }
    }
    // Upgrade legacy v1 caches on next sync so we capture monotonic sync order and server timestamps once.
    cursor = snapshot.schemaVersion < TodoCacheSnapshot.currentSchemaVersion ? "0" : snapshot.cursor
    hasLoadedCache = true
    rebuildEffectiveRecords()
  }

  @discardableResult
  private func persistCacheSnapshot(for uid: String, expectedRevision: UUID) async -> Bool {
    guard expectedRevision == revision, account?.uid == uid, hasSynced || hasLoadedCache else { return false }
    cacheRevision += 1
    let rev = cacheRevision
    let encodedVersions = quarantinedVersionByTask.isEmpty
      ? nil
      : Dictionary(uniqueKeysWithValues: quarantinedVersionByTask.map { ($0.key.uuidString.lowercased(), $0.value) })
    let encodedDisplay = quarantinedDisplayAttachmentsByTask.isEmpty
      ? nil
      : Dictionary(uniqueKeysWithValues: quarantinedDisplayAttachmentsByTask.map { ($0.key.uuidString.lowercased(), $0.value) })
    let encodedSyncOrder = syncOrderByID.isEmpty
      ? nil
      : Dictionary(uniqueKeysWithValues: syncOrderByID.compactMap { id, order -> (String, Int64)? in
        guard serverRecords[id]?.deletedAt == nil else { return nil }
        return (id.uuidString.lowercased(), order)
      })
    let encodedInferredCreated = inferredCreatedAtByID.isEmpty
      ? nil
      : Dictionary(uniqueKeysWithValues: inferredCreatedAtByID.compactMap { id, date -> (String, Date)? in
        guard let record = serverRecords[id],
              record.kind == .task,
              record.deletedAt == nil,
              record.createdDate == nil else { return nil }
        return (id.uuidString.lowercased(), date)
      })
    let snapshot = TodoCacheSnapshot(
      schemaVersion: TodoCacheSnapshot.currentSchemaVersion,
      accountUID: uid,
      cursor: cursor,
      savedAt: .now,
      records: Array(serverRecords.values),
      quarantinedTaskIDs: quarantinedAttachmentTaskIDs.isEmpty ? nil : Array(quarantinedAttachmentTaskIDs),
      quarantinedNullValueTaskIDs: quarantinedNullValueTaskIDs.isEmpty ? nil : Array(quarantinedNullValueTaskIDs),
      quarantinedVersionByTask: encodedVersions,
      quarantinedDisplayAttachmentsByTask: encodedDisplay,
      syncOrderByID: encodedSyncOrder,
      inferredCreatedAtByID: encodedInferredCreated
    )
    return await cacheWriter.save(snapshot, to: cacheFile(uid), revision: rev)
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
      let remainingFrozenIDs = Set(pendingQueue.compactMap { $0.frozenRequest != nil ? $0.mutationId : nil })
      pendingInvalidatedFrozenMutationIDs.formIntersection(remainingFrozenIDs)
      saveInvalidatedFrozenMutations(uid)
      var tasksToUnfreeze = quarantinedNullValueTaskIDs
      for item in pendingQueue where !item.operation.isCreate && pendingInvalidatedFrozenMutationIDs.contains(item.mutationId) {
        tasksToUnfreeze.insert(item.recordID)
      }
      for taskID in tasksToUnfreeze {
        unfreezePendingMutations(for: taskID)
      }
      rebuildEffectiveRecords()
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      pendingQueue = []
      pendingInvalidatedFrozenMutationIDs.removeAll()
      saveInvalidatedFrozenMutations(uid)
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
    let remainingFrozenIDs = Set(queue.compactMap { $0.frozenRequest != nil ? $0.mutationId : nil })
    pendingInvalidatedFrozenMutationIDs.formIntersection(remainingFrozenIDs)
    saveInvalidatedFrozenMutations(uid)
  }

  @discardableResult
  private func unfreezePendingMutations(for taskID: UUID) -> Bool {
    var changed = false
    var affectedIDs: Set<UUID> = []
    var updated = pendingQueue
    for index in updated.indices where updated[index].recordID == taskID && !updated[index].operation.isCreate {
      let mutationID = updated[index].mutationId
      if updated[index].frozenRequest != nil || pendingInvalidatedFrozenMutationIDs.contains(mutationID) {
        updated[index].frozenRequest = nil
        affectedIDs.insert(mutationID)
        changed = true
      }
    }
    guard changed else { return true }
    pendingInvalidatedFrozenMutationIDs.formUnion(affectedIDs)
    if let uid = account?.uid {
      saveInvalidatedFrozenMutations(uid)
      do {
        try savePendingQueue(updated, uid: uid)
        return true
      } catch {
        self.error = error.localizedDescription
        return false
      }
    } else {
      pendingQueue = updated
      pendingInvalidatedFrozenMutationIDs.subtract(affectedIDs)
      return true
    }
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
      if attachmentCommitActive.contains(head.recordID) {
        await waitForAttachmentCommit(taskID: head.recordID, expectedRevision: expectedRevision)
        continue
      }
      let frozen: YunleTodoMutation
      if let existing = head.frozenRequest {
        if !head.operation.isCreate
            && (quarantinedNullValueTaskIDs.contains(head.recordID)
                || pendingInvalidatedFrozenMutationIDs.contains(head.mutationId)) {
          guard unfreezePendingMutations(for: head.recordID) else {
            queueErrorPaused = true
            return false
          }
          if quarantinedNullValueTaskIDs.contains(head.recordID) {
            let syncOK = await sync(forceResync: true)
            guard expectedRevision == revision else { return false }
            guard pendingQueue.first?.mutationId == head.mutationId else {
              continue
            }
            if attachmentCommitActive.contains(head.recordID) {
              continue
            }
            guard syncOK else {
              queueErrorPaused = true
              return false
            }
            if quarantinedNullValueTaskIDs.contains(head.recordID) {
              queueErrorPaused = true
              return false
            }
          }
          continue
        }
        frozen = existing
      } else {
        if !head.operation.isCreate {
          let needsFreshResync = tasksNeedingResyncBeforeDrain.contains(head.recordID)
            || quarantinedNullValueTaskIDs.contains(head.recordID)
          if (serverRecords[head.recordID] == nil && !hasSynced) || needsFreshResync {
            let syncOK = await sync(forceResync: needsFreshResync)
            guard expectedRevision == revision else { return false }
            guard pendingQueue.first?.mutationId == head.mutationId else {
              continue
            }
            if attachmentCommitActive.contains(head.recordID) {
              continue
            }
            guard syncOK else {
              queueErrorPaused = true
              return false
            }
          }
          if quarantinedNullValueTaskIDs.contains(head.recordID) {
            queueErrorPaused = true
            return false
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
        guard serverRecord.id == frozen.id,
              serverRecord.kind == frozen.kind,
              serverRecord.kind != .task || serverRecord.deletedAt != nil || serverRecord.value != nil else {
          throw YunleTodoError(status: 502, code: nil)
        }
        guard expectedRevision == revision, pendingQueue.first?.mutationId == head.mutationId else {
          return false
        }
        mergeServerRecord(serverRecord)
        if serverRecord.kind == .task && serverRecord.deletedAt != nil {
          invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
        }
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
        if err.status == 409 && !head.operation.isCreate {
          let invalidated = pendingQueue.first?.frozenRequest == nil
            || pendingInvalidatedFrozenMutationIDs.contains(head.mutationId)
          if invalidated {
            if !unfreezePendingMutations(for: head.recordID)
                || quarantinedNullValueTaskIDs.contains(head.recordID) {
              queueErrorPaused = true
              self.error = err.localizedDescription
              rebuildEffectiveRecords()
              return false
            }
            continue
          }
          if quarantinedNullValueTaskIDs.contains(head.recordID) {
            _ = unfreezePendingMutations(for: head.recordID)
            queueErrorPaused = true
            self.error = err.localizedDescription
            rebuildEffectiveRecords()
            return false
          }
          let refreshOK = await sync(forceResync: true)
          guard expectedRevision == revision else { return false }
          if quarantinedNullValueTaskIDs.contains(head.recordID) {
            _ = unfreezePendingMutations(for: head.recordID)
            queueErrorPaused = true
            self.error = err.localizedDescription
            rebuildEffectiveRecords()
            return false
          }
          guard pendingQueue.first?.mutationId == head.mutationId else {
            if !refreshOK {
              queueErrorPaused = true
              return false
            }
            continue
          }
          if pendingQueue.first?.frozenRequest == nil
              || pendingInvalidatedFrozenMutationIDs.contains(head.mutationId) {
            if !refreshOK || !unfreezePendingMutations(for: head.recordID) {
              queueErrorPaused = true
              return false
            }
            continue
          }
          dropMutationAndDependents(head.mutationId, uid: uid)
          workerSucceeded = false
          if !refreshOK {
            queueErrorPaused = true
            return false
          }
          if expectedRevision == revision {
            self.error = err.localizedDescription
          }
        } else {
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
    guard let uid = account?.uid, !working, !migratingAttachments else { return }
    let expected = revision
    migrationBackupGeneration &+= 1
    let expectedBackupGeneration = migrationBackupGeneration
    working = true
    defer { working = false }
    do {
      let indexed = try await Task.detached { try YunleMigrationFile.readBackup(url) }.value
      guard expected == revision, expectedBackupGeneration == migrationBackupGeneration else { return }
      if let bookmark = YunleMigrationFile.createBookmark(for: url),
         let encoded = try? JSONEncoder().encode(bookmark) {
        defaults.set(encoded, forKey: "yunleTodoMigrationBookmark.\(uid)")
      }
      defaults.set(url.path(percentEncoded: false), forKey: "yunleTodoMigrationBackup.\(uid)")
      migrationBackupToken = UUID().uuidString.lowercased()
      migrationBackupNeedsReselect = false
      migrationFiles = indexed
      uploadedMigrationSourceDigestsByTask.removeAll()
      TodoAttachmentPreviewer.shared.invalidateMigrationSession()
      error = nil
    } catch {
      if expected == revision, expectedBackupGeneration == migrationBackupGeneration {
        self.error = error.localizedDescription
      }
    }
  }

  private func restoreMigrationFiles(_ uid: String) {
    let bookmarkData = defaults.data(forKey: "yunleTodoMigrationBookmark.\(uid)")
    let legacyPath = defaults.string(forKey: "yunleTodoMigrationBackup.\(uid)")
    guard bookmarkData != nil || legacyPath != nil else { return }
    let expected = revision
    let expectedBackupGeneration = migrationBackupGeneration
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
        if expected == revision, expectedBackupGeneration == migrationBackupGeneration {
          migrationBackupNeedsReselect = true
        }
        return
      }
      defer { releaseAccess?() }
      do {
        let indexed = try await Task.detached { try YunleMigrationFile.readBackup(url) }.value
        if expected == revision, expectedBackupGeneration == migrationBackupGeneration {
          migrationFiles = indexed
          uploadedMigrationSourceDigestsByTask.removeAll()
          migrationBackupToken = UUID().uuidString.lowercased()
          migrationBackupNeedsReselect = false
        }
      } catch {
        if expected == revision, expectedBackupGeneration == migrationBackupGeneration {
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

  func refreshProfileIfNeeded(force: Bool = false, now: Date = .now) async {
    restore()
    guard let current = account, current.matchesIssuer else { return }
    if !force {
      if let updatedAt = current.profileUpdatedAt, now.timeIntervalSince(updatedAt) < Self.profileTTL {
        return
      }
      if let attemptedAt = lastProfileAttemptAt, now.timeIntervalSince(attemptedAt) < Self.profileTTL {
        return
      }
    }
    if let profileRefreshTask {
      await profileRefreshTask.value
      return
    }
    lastProfileAttemptAt = now
    let expectedRevision = revision
    let expectedUID = current.uid
    let task = Task<Void, Never> { @MainActor [weak self] in
      guard let self else { return }
      do {
        let profile = try await self.authorized { session in
          try await YunleTodoOAuth(transport: self.client.transport)
            .fetchUserInfo(accessToken: session.access, expectedSubject: session.uid)
        }
        guard self.revision == expectedRevision,
              var active = self.account,
              active.uid == expectedUID else { return }
        if profile.hasProfileClaims {
          active.displayName = profile.displayName
          active.avatarURL = profile.avatarURL
        }
        active.profileUpdatedAt = now
        try? self.vault.save(active)
        self.account = active
        self.accountLabel = active.effectiveLabel
        self.accountAvatarURL = active.avatarURL.flatMap(URL.init(string:))
      } catch {
        // Silent fallback: legacy sessions without `profile` scope or transient failures must never fail sync or disconnect.
      }
    }
    profileRefreshTask = task
    await task.value
    if revision == expectedRevision {
      profileRefreshTask = nil
    }
  }

  // MARK: - Microsoft To Do Server Integration

  private func setMicrosoftBanner(_ message: String?,
                                  tone: MicrosoftBannerTone = .info,
                                  action: MicrosoftBannerActionKind = .none) {
    microsoftBannerAutoDismissTask?.cancel()
    microsoftBannerAutoDismissTask = nil
    microsoftBannerMessage = message
    if let message {
      microsoftBannerTone = tone
      microsoftBannerIsError = (tone == .error)
      microsoftBannerAction = action
      if tone == .success, let delay = microsoftBannerAutoDismissDelay {
        let expectedRevision = revision
        let expectedMessage = message
        microsoftBannerAutoDismissTask = Task { @MainActor [weak self] in
          if delay > .zero {
            try? await Task.sleep(for: delay)
          }
          guard let self,
                !Task.isCancelled,
                self.revision == expectedRevision,
                self.microsoftBannerMessage == expectedMessage,
                self.microsoftBannerTone == .success else { return }
          self.dismissMicrosoftBanner()
        }
      }
    } else {
      microsoftBannerTone = .info
      microsoftBannerIsError = false
      microsoftBannerAction = .none
      lastMicrosoftImportedTaskID = nil
    }
  }

  func dismissMicrosoftBanner() {
    setMicrosoftBanner(nil)
  }

  func cancelMicrosoftSync() {
    guard syncingMicrosoft || activeMicrosoftSyncTask != nil else { return }
    activeMicrosoftSyncTask?.cancel()
    activeMicrosoftSyncTask = nil
    activeMicrosoftSyncID = nil
    syncingMicrosoft = false
    setMicrosoftBanner(
      String(appLocalized: "已取消等待微软 To Do 同步。若服务端已在后台导入，可稍后点击「刷新列表」。"),
      tone: .info,
      action: .refreshAndRetry
    )
  }

  func checkMicrosoftAuthorizationStatus() async {
    restore()
    guard connected, !syncingMicrosoft else { return }
    let expectedRevision = revision
    await refreshMicrosoftStatus(force: true)
    guard revision == expectedRevision else { return }
    if microsoftStatus?.connected != true {
      setMicrosoftBanner(
        String(appLocalized: "尚未检测到微软授权完成，请在浏览器完成登录后再试。"),
        tone: .info,
        action: .checkAuthorization
      )
    }
  }

  func refreshAfterMicrosoftSync() async {
    restore()
    guard connected, !syncingMicrosoft else { return }
    let expectedRevision = revision
    setMicrosoftBanner(
      String(appLocalized: "正在刷新云端待办与微软同步状态…"),
      tone: .progress,
      action: .none
    )
    await refreshMicrosoftStatus(force: true)
    guard revision == expectedRevision else { return }
    let pulled = await sync()
    guard revision == expectedRevision else { return }
    if pulled {
      setMicrosoftBanner(
        String(appLocalized: "已刷新云端待办列表。"),
        tone: .success,
        action: .none
      )
    } else {
      setMicrosoftBanner(
        String(appLocalized: "拉取云端列表失败，请稍后重试。"),
        tone: .error,
        action: .refreshAndRetry
      )
    }
  }

  private func pickNewestImportedTaskID(excluding beforeTaskIDs: Set<UUID>) -> UUID? {
    records.values
      .filter { $0.kind == .task && $0.deletedAt == nil && !beforeTaskIDs.contains($0.id) }
      .max { lhs, rhs in
        let lDate = lhs.createdDate ?? inferredCreatedAtByID[lhs.id] ?? .distantPast
        let rDate = rhs.createdDate ?? inferredCreatedAtByID[rhs.id] ?? .distantPast
        if lDate != rDate { return lDate < rDate }
        let lOrder = syncOrderByID[lhs.id] ?? -1
        let rOrder = syncOrderByID[rhs.id] ?? -1
        if lOrder != rOrder { return lOrder < rOrder }
        return lhs.id.uuidString < rhs.id.uuidString
      }?
      .id
  }

  func focusLastMicrosoftImportedTask() {
    guard let taskID = lastMicrosoftImportedTaskID,
          let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil else {
      dismissMicrosoftBanner()
      return
    }
    pendingFocusScope = nil
    pendingFocusTaskID = taskID
    dismissMicrosoftBanner()
  }

  func refreshMicrosoftStatus(force: Bool = false) async {
    restore()
    guard connected else {
      microsoftStatus = nil
      pendingMicrosoftBrowserConnect = false
      microsoftLastStatusFetchAt = nil
      microsoftLastStatusRevision = nil
      return
    }
    let effectiveForce = force || pendingMicrosoftBrowserConnect
    if let existing = microsoftStatusTask {
      await existing.value
      if !effectiveForce {
        return
      }
    }
    if !effectiveForce,
       microsoftLastStatusRevision == revision,
       let last = microsoftLastStatusFetchAt,
       Date().timeIntervalSince(last) < Self.microsoftStatusTTL,
       microsoftStatus != nil {
      return
    }

    let expectedRevision = revision
    let hadPendingConnect = pendingMicrosoftBrowserConnect
    let previouslyConnected = microsoftStatus?.connected == true
    let task = Task<Void, Never> { @MainActor [weak self] in
      guard let self else { return }
      do {
        let status = try await self.authorized { session in
          try await self.client.microsoftTodoStatus(access: session.access, uid: session.uid)
        }
        guard self.revision == expectedRevision else { return }
        self.microsoftStatus = status
        self.microsoftLastStatusFetchAt = .now
        self.microsoftLastStatusRevision = expectedRevision

        if status.connected, hadPendingConnect || !previouslyConnected {
          self.pendingMicrosoftBrowserConnect = false
          if hadPendingConnect {
            let beforeTaskIDs = Set(self.records.values.filter { $0.kind == .task && $0.deletedAt == nil }.map(\.id))
            let pulled = await self.sync()
            guard self.revision == expectedRevision else { return }
            let importedID = (pulled && (status.lastSyncSummary?.newTasks ?? 0) > 0)
              ? self.pickNewestImportedTaskID(excluding: beforeTaskIDs)
              : nil
            self.lastMicrosoftImportedTaskID = importedID
            let action: MicrosoftBannerActionKind = importedID != nil ? .viewImported : .none
            if !pulled {
              self.setMicrosoftBanner(
                String(appLocalized: "已完成微软账号绑定，但拉取最新待办失败，请点击同步重试。"),
                tone: .error,
                action: .refreshAndRetry
              )
            } else if let summary = status.lastSyncSummary, summary.newTasks > 0 {
              if summary.newLists > 0 {
                self.setMicrosoftBanner(
                  String(
                    format: String(appLocalized: "已绑定微软 To Do，并同步 %1$d 条新增待办（含 %2$d 个新清单）。"),
                    summary.newTasks,
                    summary.newLists
                  ),
                  tone: .success,
                  action: action
                )
              } else {
                self.setMicrosoftBanner(
                  String(
                    format: String(appLocalized: "已绑定微软 To Do，并同步 %d 条新增待办。"),
                    summary.newTasks
                  ),
                  tone: .success,
                  action: action
                )
              }
            } else {
              self.setMicrosoftBanner(
                String(appLocalized: "已绑定微软 To Do 账号。"),
                tone: .success,
                action: action
              )
            }
          }
        }
      } catch {
        // Silent fallback on background status refresh: keep toolbar sync button functional.
      }
    }
    microsoftStatusTask = task
    await task.value
    if revision == expectedRevision {
      microsoftStatusTask = nil
    }
  }

  private static func isTimeoutError(_ error: any Error) -> Bool {
    if (error as? URLError)?.code == .timedOut {
      return true
    }
    if let todoError = error as? YunleTodoError {
      return todoError.status == 408 || todoError.status == 504 || todoError.status == 524
    }
    return false
  }

  private func isCurrentMicrosoftSync(expectedRevision: UUID, syncID: UUID) -> Bool {
    revision == expectedRevision && activeMicrosoftSyncID == syncID && !Task.isCancelled
  }

  private func finalizeMicrosoftSync(summary: YunleMicrosoftSyncSummary,
                                     includeCompleted: Bool,
                                     connectedAt: String?,
                                     expectedRevision: UUID,
                                     syncID: UUID? = nil) async {
    if let syncID {
      guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
    } else {
      guard revision == expectedRevision else { return }
    }
    pendingMicrosoftBrowserConnect = false
    microsoftStatus = YunleMicrosoftStatus(
      enabled: true,
      connected: true,
      includeCompleted: includeCompleted,
      connectedAt: connectedAt ?? summary.syncedAt,
      lastSyncedAt: summary.syncedAt,
      lastSyncSummary: summary
    )
    microsoftLastStatusFetchAt = .now
    microsoftLastStatusRevision = expectedRevision

    let beforeTaskIDs = Set(records.values.filter { $0.kind == .task && $0.deletedAt == nil }.map(\.id))
    let pulled = await sync()
    if let syncID {
      guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
    } else {
      guard revision == expectedRevision else { return }
    }
    let importedID = (pulled && summary.newTasks > 0)
      ? pickNewestImportedTaskID(excluding: beforeTaskIDs)
      : nil
    lastMicrosoftImportedTaskID = importedID
    let successAction: MicrosoftBannerActionKind = importedID != nil ? .viewImported : .none
    if !pulled {
      if summary.newTasks > 0 {
        setMicrosoftBanner(
          String(
            format: String(appLocalized: "已从微软导入 %d 条新增待办，但拉取本地列表失败，请点击同步刷新。"),
            summary.newTasks
          ),
          tone: .error,
          action: .refreshAndRetry
        )
      } else {
        setMicrosoftBanner(
          String(appLocalized: "微软同步检查完成，但拉取云端列表失败，请点击同步重试。"),
          tone: .error,
          action: .refreshAndRetry
        )
      }
    } else if summary.newTasks == 0 && summary.newLists == 0 {
      setMicrosoftBanner(
        String(appLocalized: "已检查微软 To Do，暂无新增待办。"),
        tone: .success,
        action: successAction
      )
    } else if summary.newLists > 0 {
      setMicrosoftBanner(
        String(
          format: String(appLocalized: "已同步 %1$d 条微软新增待办（含 %2$d 个新清单）。"),
          summary.newTasks,
          summary.newLists
        ),
        tone: .success,
        action: successAction
      )
    } else {
      setMicrosoftBanner(
        String(
          format: String(appLocalized: "已同步 %d 条微软新增待办。"),
          summary.newTasks
        ),
        tone: .success,
        action: successAction
      )
    }
  }

  private func recoverMicrosoftSyncAfterTimeout(previousLastSyncedAt: String?,
                                                fallbackIncludeCompleted: Bool,
                                                fallbackConnectedAt: String?,
                                                expectedRevision: UUID,
                                                syncID: UUID) async {
    guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
    setMicrosoftBanner(
      String(appLocalized: "微软 To Do 同步耗时较长，正在确认服务端导入结果…"),
      tone: .progress,
      action: .cancelSync
    )

    let probeDelays: [Duration?] = [nil] + microsoftSyncRecoveryDelays.map(Optional.some)
    for delay in probeDelays {
      if let delay, delay > .zero {
        try? await Task.sleep(for: delay)
      }
      guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }

      do {
        let freshStatus = try await authorized { session in
          try await client.microsoftTodoStatus(access: session.access, uid: session.uid)
        }
        guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
        microsoftStatus = freshStatus
        microsoftLastStatusFetchAt = .now
        microsoftLastStatusRevision = expectedRevision

        if let newSyncedAt = freshStatus.lastSyncedAt, newSyncedAt != previousLastSyncedAt {
          if let summary = freshStatus.lastSyncSummary {
            await finalizeMicrosoftSync(
              summary: summary,
              includeCompleted: freshStatus.includeCompleted,
              connectedAt: freshStatus.connectedAt ?? fallbackConnectedAt,
              expectedRevision: expectedRevision,
              syncID: syncID
            )
            return
          } else {
            pendingMicrosoftBrowserConnect = false
            let beforeTaskIDs = Set(records.values.filter { $0.kind == .task && $0.deletedAt == nil }.map(\.id))
            let pulled = await sync()
            guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
            let importedID = pulled ? pickNewestImportedTaskID(excluding: beforeTaskIDs) : nil
            lastMicrosoftImportedTaskID = importedID
            if pulled {
              setMicrosoftBanner(
                String(appLocalized: "已完成微软 To Do 同步。"),
                tone: .success,
                action: importedID != nil ? .viewImported : .none
              )
            } else {
              setMicrosoftBanner(
                String(appLocalized: "微软同步检查完成，但拉取云端列表失败，请点击同步重试。"),
                tone: .error,
                action: .refreshAndRetry
              )
            }
            return
          }
        }
      } catch let todoError as YunleTodoError {
        guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
        let isAuthFailure = todoError.status == 401
          || todoError.code == "invalid_grant"
          || todoError.code == "invalid_token"
          || todoError.code == "unauthenticated"
          || todoError.code == "access_token_expired"
        if isAuthFailure {
          setMicrosoftBanner(todoError.localizedDescription, tone: .error, action: .retryOnly)
          return
        }
      } catch {
        // Transient probe failure: keep probing remaining delays unless canceled.
      }
    }

    guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
    _ = await sync()
    guard isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
    setMicrosoftBanner(
      String(appLocalized: "同步微软 To Do 超时（数据较多或微软接口响应较慢）。服务端可能仍在后台导入，请稍后点击同步刷新或重试。"),
      tone: .error,
      action: .refreshAndRetry
    )
  }

  func syncMicrosoftTodo(includeCompleted: Bool? = nil) async {
    restore()
    guard connected, !syncingMicrosoft else { return }
    let expectedRevision = revision
    let syncID = UUID()
    syncingMicrosoft = true
    activeMicrosoftSyncID = syncID
    if microsoftStatus?.connected == true {
      setMicrosoftBanner(
        String(appLocalized: "正在从微软 To Do 导入新增待办，数据较多时可能需要数十秒…"),
        tone: .progress,
        action: .cancelSync
      )
    } else {
      setMicrosoftBanner(
        String(appLocalized: "正在检查微软 To Do 连接状态…"),
        tone: .progress,
        action: .cancelSync
      )
    }

    let task = Task<Void, Never> { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.revision == expectedRevision && self.activeMicrosoftSyncID == syncID {
          self.syncingMicrosoft = false
          self.activeMicrosoftSyncID = nil
          self.activeMicrosoftSyncTask = nil
        }
      }

      do {
        let currentStatus: YunleMicrosoftStatus
        if let cached = self.microsoftStatus, cached.connected || !cached.enabled {
          currentStatus = cached
        } else {
          let fetched = try await self.authorized { session in
            try await self.client.microsoftTodoStatus(access: session.access, uid: session.uid)
          }
          guard self.isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
          self.microsoftStatus = fetched
          self.microsoftLastStatusFetchAt = .now
          self.microsoftLastStatusRevision = expectedRevision
          currentStatus = fetched
        }

        guard currentStatus.enabled else {
          throw YunleTodoError(status: 501, code: "microsoft_integration_unavailable")
        }
        guard currentStatus.connected else {
          await self.openMicrosoftConnectFlow(
            includeCompleted: includeCompleted,
            switchAccount: false,
            expectedRevision: expectedRevision
          )
          return
        }

        self.setMicrosoftBanner(
          String(appLocalized: "正在从微软 To Do 导入新增待办，数据较多时可能需要数十秒…"),
          tone: .progress,
          action: .cancelSync
        )

        let previousLastSyncedAt = currentStatus.lastSyncedAt
        let effectiveIncludeCompleted = includeCompleted ?? currentStatus.includeCompleted
        let summary: YunleMicrosoftSyncSummary
        do {
          summary = try await self.authorized { session in
            try await self.client.syncMicrosoftTodo(
              includeCompleted: includeCompleted,
              access: session.access,
              uid: session.uid
            )
          }
        } catch where Self.isTimeoutError(error) {
          await self.recoverMicrosoftSyncAfterTimeout(
            previousLastSyncedAt: previousLastSyncedAt,
            fallbackIncludeCompleted: effectiveIncludeCompleted,
            fallbackConnectedAt: currentStatus.connectedAt,
            expectedRevision: expectedRevision,
            syncID: syncID
          )
          return
        }
        guard self.isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
        await self.finalizeMicrosoftSync(
          summary: summary,
          includeCompleted: effectiveIncludeCompleted,
          connectedAt: currentStatus.connectedAt,
          expectedRevision: expectedRevision,
          syncID: syncID
        )
      } catch let todoError as YunleTodoError {
        guard self.isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
        if todoError.code == "microsoft_not_connected" || todoError.code == "microsoft_reauth_required" {
          if let current = self.microsoftStatus {
            self.microsoftStatus = YunleMicrosoftStatus(
              enabled: current.enabled,
              connected: false,
              includeCompleted: current.includeCompleted,
              connectedAt: nil,
              lastSyncedAt: current.lastSyncedAt,
              lastSyncSummary: current.lastSyncSummary
            )
          }
          await self.openMicrosoftConnectFlow(
            includeCompleted: includeCompleted,
            switchAccount: todoError.code == "microsoft_reauth_required",
            expectedRevision: expectedRevision
          )
          return
        }
        let message = Self.isTimeoutError(todoError)
          ? String(appLocalized: "连接云乐坊服务超时，请检查网络或代理设置后重试。")
          : todoError.localizedDescription
        self.setMicrosoftBanner(message, tone: .error, action: .retryOnly)
      } catch {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
          return
        }
        guard self.isCurrentMicrosoftSync(expectedRevision: expectedRevision, syncID: syncID) else { return }
        let message = Self.isTimeoutError(error)
          ? String(appLocalized: "连接云乐坊服务超时，请检查网络或代理设置后重试。")
          : error.localizedDescription
        self.setMicrosoftBanner(message, tone: .error, action: .retryOnly)
      }
    }
    activeMicrosoftSyncTask = task
    await task.value
  }

  func connectMicrosoftTodo(switchAccount: Bool = false, includeCompleted: Bool? = nil) async {
    restore()
    guard connected, !syncingMicrosoft else { return }
    let expectedRevision = revision
    syncingMicrosoft = true
    setMicrosoftBanner(nil)
    defer {
      if revision == expectedRevision {
        syncingMicrosoft = false
      }
    }
    await openMicrosoftConnectFlow(
      includeCompleted: includeCompleted,
      switchAccount: switchAccount,
      expectedRevision: expectedRevision
    )
  }

  func disconnectMicrosoftTodo() async {
    restore()
    guard connected, !syncingMicrosoft else { return }
    let expectedRevision = revision
    syncingMicrosoft = true
    setMicrosoftBanner(nil)
    defer {
      if revision == expectedRevision {
        syncingMicrosoft = false
      }
    }
    do {
      try await authorized { session in
        try await client.disconnectMicrosoftTodo(access: session.access, uid: session.uid)
      }
      guard revision == expectedRevision else { return }
      pendingMicrosoftBrowserConnect = false
      if let current = microsoftStatus {
        microsoftStatus = YunleMicrosoftStatus(
          enabled: current.enabled,
          connected: false,
          includeCompleted: current.includeCompleted,
          connectedAt: nil,
          lastSyncedAt: current.lastSyncedAt,
          lastSyncSummary: current.lastSyncSummary
        )
      }
      microsoftLastStatusFetchAt = .now
      microsoftLastStatusRevision = expectedRevision
      setMicrosoftBanner(
        String(appLocalized: "已解绑微软 To Do 账号（已同步的云待办会保留）。"),
        tone: .success,
        action: .none
      )
    } catch {
      guard revision == expectedRevision else { return }
      let message = Self.isTimeoutError(error)
        ? String(appLocalized: "连接云乐坊服务超时，请检查网络或代理设置后重试。")
        : error.localizedDescription
      setMicrosoftBanner(message, tone: .error, action: .retryOnly)
    }
  }

  private func openMicrosoftConnectFlow(includeCompleted: Bool?,
                                        switchAccount: Bool,
                                        expectedRevision: UUID) async {
    do {
      let authorizeURL = try await authorized { session in
        try await client.connectMicrosoftTodo(
          includeCompleted: includeCompleted,
          autoSync: true,
          switchAccount: switchAccount,
          access: session.access,
          uid: session.uid
        )
      }
      guard revision == expectedRevision else { return }
      pendingMicrosoftBrowserConnect = true
      openExternalURL(authorizeURL)
      setMicrosoftBanner(
        String(appLocalized: "已在浏览器打开微软授权页，完成授权后返回 Augma 即可自动刷新待办。"),
        tone: .info,
        action: .checkAuthorization
      )
    } catch {
      guard revision == expectedRevision else { return }
      let message = Self.isTimeoutError(error)
        ? String(appLocalized: "连接云乐坊服务超时，请检查网络或代理设置后重试。")
        : error.localizedDescription
      setMicrosoftBanner(message, tone: .error, action: .retryOnly)
    }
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
      let resyncSnapshot = tasksNeedingResyncBeforeDrain.subtracting(tasksInFlightAttachmentMutation)
      let epochSnapshot = attachmentMutationEpochByTask
      do {
        var next = cursor
        let startingFromZero = (next == "0")
        var fullSyncOrder: [UUID: Int64] = [:]
        var fullSyncCounter: Int64 = 0
        let arrivalBatchTime = Date.now
        var page: YunleTodoPage
        repeat {
          page = try await authorized { try await client.page(next, access: $0.access, uid: $0.uid) }
          guard expected == revision else { return false }
          guard let previous = Int64(next), let incoming = Int64(page.cursor), incoming >= previous,
                !page.hasMore || incoming > previous else { throw YunleTodoError(status: 502, code: nil) }
          for record in page.records {
            let wasLiveTask = (serverRecords[record.id]?.kind == .task && serverRecords[record.id]?.deletedAt == nil)
            mergeServerRecord(record)
            if startingFromZero {
              if record.deletedAt == nil {
                fullSyncCounter += 1
                fullSyncOrder[record.id] = fullSyncCounter
              } else {
                fullSyncOrder.removeValue(forKey: record.id)
              }
            } else {
              if record.deletedAt != nil {
                syncOrderByID.removeValue(forKey: record.id)
                inferredCreatedAtByID.removeValue(forKey: record.id)
              } else {
                if syncOrderByID[record.id] == nil {
                  nextSyncOrder += 1
                  syncOrderByID[record.id] = nextSyncOrder
                }
                if record.kind == .task && !wasLiveTask && record.createdDate == nil && inferredCreatedAtByID[record.id] == nil {
                  inferredCreatedAtByID[record.id] = arrivalBatchTime
                } else if record.createdDate != nil {
                  inferredCreatedAtByID.removeValue(forKey: record.id)
                }
              }
            }
          }
          next = page.cursor
          cursor = next
        } while page.hasMore
        if startingFromZero {
          syncOrderByID = fullSyncOrder
          nextSyncOrder = fullSyncCounter
          inferredCreatedAtByID = inferredCreatedAtByID.filter { id, _ in
            guard let record = serverRecords[id] else { return false }
            return record.kind == .task && record.deletedAt == nil && record.createdDate == nil
          }
        }
        hasSynced = true
        lastSyncedAt = .now
        succeeded = true
        rebuildEffectiveRecords()
        reconcileReminders()
        processPendingNotificationActions()
        let cachePersisted: Bool
        if let uid = account?.uid {
          cachePersisted = await persistCacheSnapshot(for: uid, expectedRevision: expected)
        } else {
          cachePersisted = false
        }
        guard expected == revision else { return false }
        if cachePersisted {
          let clearable = resyncSnapshot.filter { taskID in
            !tasksInFlightAttachmentMutation.contains(taskID)
              && !quarantinedNullValueTaskIDs.contains(taskID)
              && attachmentMutationEpochByTask[taskID] == epochSnapshot[taskID]
          }
          if !clearable.isEmpty {
            tasksNeedingResyncBeforeDrain.subtract(clearable)
            if let uid = account?.uid {
              saveTasksNeedingResync(uid)
            }
          }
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
    let floorVersion = max(serverRecords[record.id]?.version ?? 0, quarantinedVersionByTask[record.id] ?? 0)
    if record.version < floorVersion { return }
    let previousAttachments = serverRecords[record.id].flatMap { prev -> [TodoCloudAttachment]? in
      guard prev.kind == .task else { return nil }
      return resolvedCloudAttachments(for: record.id, from: prev)
    } ?? []
    if record.kind == .task,
       record.deletedAt == nil,
       !Self.rawAttachmentsArray(in: record).valid {
      quarantinedAttachmentTaskIDs.insert(record.id)
      quarantinedVersionByTask[record.id] = max(quarantinedVersionByTask[record.id] ?? 0, record.version)
      guard let incomingValue = record.value else {
        // Malformed null value on a live task: keep existing server record, cache, and previews intact.
        quarantinedNullValueTaskIDs.insert(record.id)
        unfreezePendingMutations(for: record.id)
        return
      }
      quarantinedNullValueTaskIDs.remove(record.id)
      let displayAttachments: [TodoCloudAttachment]
      if case .array = incomingValue["attachments"] {
        let validIncoming = record.cloudAttachments
        let validIDs = Set(validIncoming.map(\.id))
        let preservedPrevious = previousAttachments.filter { !validIDs.contains($0.id) }
        displayAttachments = validIncoming + preservedPrevious
      } else {
        displayAttachments = previousAttachments
      }
      let nextKeys = Set(displayAttachments.map(\.verificationIdentity))
      let replaced = previousAttachments.filter { !nextKeys.contains($0.verificationIdentity) }
      evictRemovedCloudAttachments(replaced, taskID: record.id, accountUID: account?.uid)
      unrevokeActiveAttachments(displayAttachments, taskID: record.id)
      quarantinedDisplayAttachmentsByTask[record.id] = displayAttachments
      // Store unmodified incoming record so normal title/note mutations never resend synthesized fallback attachments.
      serverRecords[record.id] = record
      return
    }

    quarantinedAttachmentTaskIDs.remove(record.id)
    quarantinedNullValueTaskIDs.remove(record.id)
    quarantinedVersionByTask.removeValue(forKey: record.id)
    quarantinedDisplayAttachmentsByTask.removeValue(forKey: record.id)
    if serverRecords[record.id]?.kind == .task {
      let removed: [TodoCloudAttachment]
      if record.deletedAt != nil {
        removed = previousAttachments
        if let removedUploads = attachmentUploads.removeValue(forKey: record.id) {
          let removedIDs = Set(removedUploads.map(\.id))
          for uploadID in removedIDs {
            uploadPayloads.removeValue(forKey: uploadID)
          }
          uploadPayloadOrder.removeAll { removedIDs.contains($0) }
        }
      } else {
        let incomingKeys = Set(record.cloudAttachments.map(\.verificationIdentity))
        removed = previousAttachments.filter {
          !incomingKeys.contains($0.verificationIdentity)
        }
      }
      evictRemovedCloudAttachments(removed, taskID: record.id, accountUID: account?.uid)
    }
    if record.kind == .task, record.deletedAt == nil {
      unrevokeActiveAttachments(record.cloudAttachments, taskID: record.id)
    }
    serverRecords[record.id] = record
  }

  private func unrevokeActiveAttachments(_ attachments: [TodoCloudAttachment], taskID: UUID) {
    let activeUID = account?.uid
    for att in attachments {
      let deleting = activeUID.map { isDeleteInFlight("\($0):\(att.id)") } ?? false
      if !deleting {
        TodoAttachmentPreviewer.shared.unrevokeAttachment(TodoAttachmentItem(taskID: taskID, cloud: att).id)
      }
    }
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
    let expectedRevision = revision
    error = nil
    if pendingFileUnavailable { loadPending(uid) }
    guard !pendingFileUnavailable else { return }
    let hadExistingDrain = drainTask != nil
    queueErrorPaused = false
    _ = flushDrafts()
    if hadExistingDrain {
      onJoinExistingDrainForTesting?()
    }
    let drained = await waitForQueueDrain()
    if hadExistingDrain,
       !drained,
       expectedRevision == revision,
       account?.uid == uid,
       !pendingFileUnavailable,
       !pendingQueue.isEmpty {
      error = nil
      queueErrorPaused = false
      _ = await waitForQueueDrain()
    }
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
    guard enqueue([TodoQueuedMutation(recordID: id, kind: .task, operation: .delete)]) else { return }
    if undoRecurringBanner?.createdTaskID == id || undoRecurringBanner?.originalTaskID == id {
      undoRecurringBanner = nil
    }
    if let removedUploads = attachmentUploads.removeValue(forKey: id) {
      let removedIDs = Set(removedUploads.map(\.id))
      for uploadID in removedIDs {
        uploadPayloads.removeValue(forKey: uploadID)
      }
      uploadPayloadOrder.removeAll { removedIDs.contains($0) }
    }
    for attachment in task.cloudAttachments {
      let itemID = TodoAttachmentItem(taskID: id, cloud: attachment).id
      TodoAttachmentPreviewer.shared.evictAttachment(itemID)
    }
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

  // MARK: - Cloud Attachments (COS Direct Upload & Cache)

  private func resolvedCloudAttachments(for taskID: UUID, from record: YunleTodoRecord) -> [TodoCloudAttachment] {
    if let display = quarantinedDisplayAttachmentsByTask[taskID] {
      return display
    }
    return record.cloudAttachments
  }

  private func publishedCloudAttachments(for taskID: UUID) -> [TodoCloudAttachment] {
    guard let record = records[taskID] else { return [] }
    let all = resolvedCloudAttachments(for: taskID, from: record)
    guard let hidden = prePublishAttachmentIDsByTask[taskID], !hidden.isEmpty else {
      return all
    }
    return all.filter { !hidden.contains($0.id) }
  }

  func attachments(for taskID: UUID) -> [TodoAttachmentItem] {
    let cloud = publishedCloudAttachments(for: taskID).map { TodoAttachmentItem(taskID: taskID, cloud: $0) }
    let migrated = (migrationFiles[taskID] ?? []).map { TodoAttachmentItem(taskID: taskID, file: $0) }
    return cloud + migrated
  }

  func attachmentCount(for taskID: UUID) -> Int {
    let cloudCount = publishedCloudAttachments(for: taskID).count
    let uploadCount = attachmentUploads[taskID]?.count ?? 0
    let migratedCount = migrationFiles[taskID]?.count ?? 0
    return cloudCount + uploadCount + migratedCount
  }

  func attachmentNames(for taskID: UUID) -> [String] {
    let cloudNames = publishedCloudAttachments(for: taskID).map(\.filename)
    let migratedNames = (migrationFiles[taskID] ?? []).map(\.filename)
    return cloudNames + migratedNames
  }

  func isLiveTask(_ taskID: UUID) -> Bool {
    guard let task = records[taskID] else { return false }
    return task.kind == .task && task.deletedAt == nil
  }

  private func invalidateAndRefreshAttachmentQuota(expectedRevision: UUID) {
    guard expectedRevision == revision else { return }
    quotaGeneration &+= 1
    Task { @MainActor [weak self] in
      guard let self, self.revision == expectedRevision else { return }
      await self.refreshAttachmentQuota()
    }
  }

  func refreshAttachmentQuota() async {
    restore()
    guard connected, let expectedUID = account?.uid else { return }
    while true {
      if let existing = quotaRefreshTask {
        await existing.task.value
        guard connected, account?.uid == expectedUID else { return }
        if existing.generation == quotaGeneration {
          return
        }
        continue
      }
      let expectedRevision = revision
      let capturedGeneration = quotaGeneration
      let task = Task<Void, Never> { @MainActor [weak self] in
        guard let self else { return }
        defer {
          if self.revision == expectedRevision,
             self.quotaRefreshTask?.generation == capturedGeneration {
            self.quotaRefreshTask = nil
          }
        }
        do {
          let quota = try await self.authorized { session in
            try await self.client.fetchAttachmentQuota(access: session.access, uid: session.uid)
          }
          guard self.revision == expectedRevision, self.account?.uid == expectedUID else { return }
          if self.quotaGeneration == capturedGeneration {
            self.attachmentQuota = quota
          }
        } catch let err as YunleTodoError where err.status == 501
          || err.code == "attachments_unavailable"
          || err.code == "not_implemented" {
          guard self.revision == expectedRevision, self.account?.uid == expectedUID else { return }
          if self.quotaGeneration == capturedGeneration {
            self.attachmentQuota = nil
          }
        } catch {
          // Silent fallback on transient quota fetch errors.
        }
      }
      quotaRefreshTask = (generation: capturedGeneration, task: task)
      await task.value
      guard revision == expectedRevision, account?.uid == expectedUID else { return }
      if quotaGeneration == capturedGeneration {
        return
      }
    }
  }

  func dismissMigrationUploadBanner() {
    migrationUploadBanner = nil
  }

  var pendingMigrationImageCount: Int {
    guard connected else { return 0 }
    var count = 0
    for (taskID, files) in migrationFiles {
      guard let task = records[taskID], task.kind == .task, task.deletedAt == nil else { continue }
      let cloudHashes = Set(publishedCloudAttachments(for: taskID).compactMap(\.normalizedSHA256))
      let migratedMap = uploadedMigrationSourceDigestsByTask[taskID] ?? [:]
      for file in files where file.isImage {
        if let digest = TodoCloudAttachment.normalizedSHA256(file.sha256) {
          if cloudHashes.contains(digest) {
            continue
          }
          if let mappedPrepared = migratedMap[digest], cloudHashes.contains(mappedPrepared) {
            continue
          }
        }
        count += 1
      }
    }
    return count
  }

  func migrateLocalAttachmentsToCloud() async -> TodoMigrationUploadSummary {
    restore()
    guard connected, !migratingAttachments, let expectedUID = account?.uid else {
      return TodoMigrationUploadSummary(uploaded: 0, skippedDuplicates: 0, failed: 0, stoppedDueToQuota: false)
    }

    let expectedRevision = revision
    var candidates: [(taskID: UUID, file: YunleMigrationFile)] = []
    for taskID in migrationFiles.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let task = records[taskID], task.kind == .task, task.deletedAt == nil,
            let files = migrationFiles[taskID] else { continue }
      for file in files where file.isImage {
        candidates.append((taskID: taskID, file: file))
      }
    }

    if candidates.isEmpty {
      migrationUploadBanner = .nothingToUpload
      return TodoMigrationUploadSummary(uploaded: 0, skippedDuplicates: 0, failed: 0, stoppedDueToQuota: false)
    }

    migratingAttachments = true
    migrationUploadProgress = (completed: 0, total: candidates.count)
    migrationUploadBanner = nil
    defer {
      if revision == expectedRevision {
        migratingAttachments = false
        migrationUploadProgress = nil
      }
    }

    var uploaded = 0
    var skippedDuplicates = 0
    var failed = 0
    var stoppedDueToQuota = false
    var completed = 0

    for item in candidates {
      guard expectedRevision == revision, account?.uid == expectedUID else { break }
      guard let liveTask = records[item.taskID], liveTask.kind == .task, liveTask.deletedAt == nil else {
        completed += 1
        migrationUploadProgress = (completed: completed, total: candidates.count)
        continue
      }

      let sourceDigest = TodoCloudAttachment.normalizedSHA256(item.file.sha256)
      let existingHashes = Set(publishedCloudAttachments(for: item.taskID).compactMap(\.normalizedSHA256))
      if let sourceDigest, existingHashes.contains(sourceDigest) {
        uploadedMigrationSourceDigestsByTask[item.taskID, default: [:]][sourceDigest] = sourceDigest
        skippedDuplicates += 1
        completed += 1
        migrationUploadProgress = (completed: completed, total: candidates.count)
        continue
      }

      let prepared: TodoPreparedImage
      do {
        let file = item.file
        prepared = try await Task.detached(priority: .userInitiated) {
          let bytes = try file.verifiedPreviewBytes()
          return try TodoImagePreparer.prepare(
            data: bytes,
            suggestedFilename: file.filename,
            utTypeHint: file.utType
          )
        }.value
      } catch {
        failed += 1
        completed += 1
        if expectedRevision == revision, account?.uid == expectedUID {
          migrationUploadProgress = (completed: completed, total: candidates.count)
        }
        continue
      }

      guard expectedRevision == revision, account?.uid == expectedUID else { break }
      let refreshedHashes = Set(publishedCloudAttachments(for: item.taskID).compactMap(\.normalizedSHA256))
      if refreshedHashes.contains(prepared.sha256) {
        if let sourceDigest {
          uploadedMigrationSourceDigestsByTask[item.taskID, default: [:]][sourceDigest] = prepared.sha256
        }
        skippedDuplicates += 1
        completed += 1
        migrationUploadProgress = (completed: completed, total: candidates.count)
        continue
      }

      let outcome: AttachmentUploadOutcome
      let matchingEntries = (attachmentUploads[item.taskID] ?? []).filter {
        TodoCloudAttachment.normalizedSHA256($0.sha256) == prepared.sha256
      }
      if let inFlight = matchingEntries.first(where: {
        if case .uploading = $0.state {
          return activeAttachmentUploads[$0.id] != nil
        }
        return false
      }) {
        activeMigrationUploadIDs.insert(inFlight.id)
        defer { activeMigrationUploadIDs.remove(inFlight.id) }
        outcome = await joinTrackedAttachmentUpload(uploadID: inFlight.id)
      } else if let queuedPending = matchingEntries.first(where: {
        if case .uploading = $0.state {
          return uploadPayloads[$0.id] != nil
        }
        return false
      }) {
        activeMigrationUploadIDs.insert(queuedPending.id)
        defer { activeMigrationUploadIDs.remove(queuedPending.id) }
        while expectedRevision == revision,
              account?.uid == expectedUID,
              activeAttachmentUploads[queuedPending.id] == nil,
              let currentEntry = attachmentUploads[item.taskID]?.first(where: { $0.id == queuedPending.id }),
              case .uploading = currentEntry.state {
          await Task.yield()
        }
        guard expectedRevision == revision, account?.uid == expectedUID else { break }
        if activeAttachmentUploads[queuedPending.id] != nil {
          outcome = await joinTrackedAttachmentUpload(uploadID: queuedPending.id)
        } else if let latest = attachmentUploads[item.taskID]?.first(where: { $0.id == queuedPending.id }),
                  case .failed = latest.state,
                  uploadPayloads[latest.id] != nil {
          outcome = await retryAttachmentUploadAndReturnOutcome(latest.id, taskID: item.taskID)
        } else if Set(publishedCloudAttachments(for: item.taskID).compactMap(\.normalizedSHA256)).contains(prepared.sha256) {
          outcome = .committed
        } else {
          outcome = await uploadSinglePreparedImageAndReturnOutcome(prepared, to: item.taskID, isMigration: true)
        }
      } else if let retryable = matchingEntries.first(where: {
        if case .failed = $0.state {
          return uploadPayloads[$0.id] != nil
        }
        return false
      }) {
        activeMigrationUploadIDs.insert(retryable.id)
        defer { activeMigrationUploadIDs.remove(retryable.id) }
        outcome = await retryAttachmentUploadAndReturnOutcome(retryable.id, taskID: item.taskID)
      } else {
        for orphaned in matchingEntries where uploadPayloads[orphaned.id] == nil {
          removeUploadEntry(orphaned.id, taskID: item.taskID, removePayload: true)
        }
        outcome = await uploadSinglePreparedImageAndReturnOutcome(prepared, to: item.taskID, isMigration: true)
      }
      guard expectedRevision == revision, account?.uid == expectedUID else { break }

      completed += 1
      migrationUploadProgress = (completed: completed, total: candidates.count)

      switch outcome {
      case .committed:
        uploaded += 1
        if let sourceDigest {
          uploadedMigrationSourceDigestsByTask[item.taskID, default: [:]][sourceDigest] = prepared.sha256
        }
      case .abandoned:
        break
      case let .failed(uploadError):
        failed += 1
        if let todoErr = uploadError as? YunleTodoError,
           todoErr.status == 402 || todoErr.code == "quota_exceeded" {
          stoppedDueToQuota = true
          break
        }
      }
      if stoppedDueToQuota {
        break
      }
    }

    if expectedRevision == revision, account?.uid == expectedUID {
      quotaGeneration &+= 1
      await refreshAttachmentQuota()
    }
    guard expectedRevision == revision, account?.uid == expectedUID else {
      return TodoMigrationUploadSummary(
        uploaded: uploaded,
        skippedDuplicates: skippedDuplicates,
        failed: failed,
        stoppedDueToQuota: stoppedDueToQuota
      )
    }

    if stoppedDueToQuota {
      migrationUploadBanner = .stoppedDueToQuota(uploaded: uploaded)
    } else if failed > 0 {
      migrationUploadBanner = .partialFailure(uploaded: uploaded, skippedDuplicates: skippedDuplicates, failed: failed)
    } else if uploaded > 0 && skippedDuplicates > 0 {
      migrationUploadBanner = .uploadedWithDuplicates(uploaded: uploaded, skippedDuplicates: skippedDuplicates)
    } else if uploaded > 0 {
      migrationUploadBanner = .uploadedAll(uploaded: uploaded)
    } else if skippedDuplicates > 0 {
      migrationUploadBanner = .allDuplicates(skippedDuplicates: skippedDuplicates)
    }

    return TodoMigrationUploadSummary(
      uploaded: uploaded,
      skippedDuplicates: skippedDuplicates,
      failed: failed,
      stoppedDueToQuota: stoppedDueToQuota
    )
  }

  private func uploadSinglePreparedImageAndReturnOutcome(
    _ image: TodoPreparedImage,
    to taskID: UUID,
    isMigration: Bool = false
  ) async -> AttachmentUploadOutcome {
    guard account?.uid != nil,
          let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil else {
      return .failed(YunleTodoError(status: 404, code: "not_found"))
    }
    let existingCloud = publishedCloudAttachments(for: taskID).count
    let activeUploads = (attachmentUploads[taskID] ?? []).filter {
      if case .uploading = $0.state { return true }
      return false
    }.count
    let reservedIntake = reservedIntakeCountByTask[taskID] ?? 0
    if (existingCloud + activeUploads + reservedIntake) >= TodoCloudAttachment.maxAttachmentsPerTask {
      return .failed(YunleTodoError(status: 409, code: "attachment_limit_exceeded"))
    }

    let uploadID = UUID()
    let entry = TodoAttachmentUpload(
      id: uploadID,
      taskID: taskID,
      filename: image.filename,
      contentType: image.contentType,
      size: image.size,
      sha256: image.sha256,
      width: image.width,
      height: image.height,
      state: .uploading
    )
    attachmentUploads[taskID, default: []].append(entry)
    storeUploadPayload(TodoPendingUploadPayload(prepared: image, mutationID: UUID()), for: uploadID)
    if isMigration {
      activeMigrationUploadIDs.insert(uploadID)
    }
    defer {
      if isMigration {
        activeMigrationUploadIDs.remove(uploadID)
      }
    }
    return await runTrackedAttachmentUpload(uploadID: uploadID, taskID: taskID)
  }

  func remainingAttachmentCapacity(for taskID: UUID, releasingReservedCount: Int = 0) -> Int {
    guard let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil else {
      return 0
    }
    let cloudCount = publishedCloudAttachments(for: taskID).count
    let activeUploads = (attachmentUploads[taskID] ?? []).filter {
      if case .uploading = $0.state { return true }
      return false
    }.count
    let activeReserved = max(0, (reservedIntakeCountByTask[taskID] ?? 0) - max(0, releasingReservedCount))
    return max(0, TodoCloudAttachment.maxAttachmentsPerTask - cloudCount - activeUploads - activeReserved)
  }

  func remainingClipboardByteBudget() -> Int {
    max(0, TodoImagePreparer.maxClipboardBatchBytes - reservedIntakeBytes)
  }

  @discardableResult
  func reserveAttachmentIntake(count: Int, bytes: Int, for taskID: UUID, expectedSessionRevision: UUID) -> Bool {
    guard expectedSessionRevision == revision,
          expectedSessionRevision == sessionRevision,
          isLiveTask(taskID) else {
      return false
    }
    let safeCount = max(0, count)
    let safeBytes = max(0, bytes)
    if safeCount > 0 {
      reservedIntakeCountByTask[taskID, default: 0] += safeCount
    }
    if safeBytes > 0 {
      reservedIntakeBytes += safeBytes
    }
    return true
  }

  func releaseAttachmentIntake(count: Int, bytes: Int, for taskID: UUID, expectedSessionRevision: UUID) {
    guard expectedSessionRevision == revision,
          expectedSessionRevision == sessionRevision else {
      return
    }
    let safeCount = max(0, count)
    if safeCount > 0, let current = reservedIntakeCountByTask[taskID] {
      let next = current - safeCount
      reservedIntakeCountByTask[taskID] = next > 0 ? next : nil
    }
    let safeBytes = max(0, bytes)
    if safeBytes > 0 {
      reservedIntakeBytes = max(0, reservedIntakeBytes - safeBytes)
    }
  }

  func uploadPreviewData(for uploadID: UUID) -> Data? {
    uploadPayloads[uploadID]?.prepared.data
  }

  func canRetryAttachmentUpload(_ uploadID: UUID) -> Bool {
    uploadPayloads[uploadID] != nil
  }

  func uploadPreparedImages(_ images: [TodoPreparedImage], to taskID: UUID) async {
    guard !images.isEmpty,
          let expectedUID = account?.uid,
          let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil else {
      return
    }
    let expectedRevision = revision

    var queued: [(id: UUID, exceededLimit: Bool)] = []
    queued.reserveCapacity(images.count)

    for image in images {
      let overlapWithActiveMigration = (attachmentUploads[taskID] ?? []).contains {
        guard activeMigrationUploadIDs.contains($0.id),
              case .uploading = $0.state else {
          return false
        }
        return TodoCloudAttachment.normalizedSHA256($0.sha256) == image.sha256
      }
      if overlapWithActiveMigration {
        continue
      }
      let existingCloud = publishedCloudAttachments(for: taskID).count
      let activeUploads = (attachmentUploads[taskID] ?? []).filter {
        if case .uploading = $0.state { return true }
        return false
      }.count
      let reservedIntake = reservedIntakeCountByTask[taskID] ?? 0
      let exceededLimit = (existingCloud + activeUploads + reservedIntake) >= TodoCloudAttachment.maxAttachmentsPerTask
      let uploadID = UUID()
      let entry = TodoAttachmentUpload(
        id: uploadID,
        taskID: taskID,
        filename: image.filename,
        contentType: image.contentType,
        size: image.size,
        sha256: image.sha256,
        width: image.width,
        height: image.height,
        state: exceededLimit
          ? .failed(YunleTodoError(status: 409, code: "attachment_limit_exceeded").localizedDescription)
          : .uploading
      )
      attachmentUploads[taskID, default: []].append(entry)
      if !exceededLimit {
        storeUploadPayload(TodoPendingUploadPayload(prepared: image, mutationID: UUID()), for: uploadID)
      }
      queued.append((uploadID, exceededLimit))
    }

    for item in queued where !item.exceededLimit {
      guard expectedRevision == revision, account?.uid == expectedUID else { return }
      _ = await runTrackedAttachmentUpload(uploadID: item.id, taskID: taskID)
    }
  }

  func retryAttachmentUpload(_ uploadID: UUID, taskID: UUID) async {
    _ = await retryAttachmentUploadAndReturnOutcome(uploadID, taskID: taskID)
  }

  private func retryAttachmentUploadAndReturnOutcome(_ uploadID: UUID, taskID: UUID) async -> AttachmentUploadOutcome {
    guard let existingEntry = attachmentUploads[taskID]?.first(where: { $0.id == uploadID }) else {
      return .abandoned
    }
    if case .uploading = existingEntry.state {
      return await joinTrackedAttachmentUpload(uploadID: uploadID)
    }
    if migratingAttachments,
       let payload = uploadPayloads[uploadID],
       let activeSibling = (attachmentUploads[taskID] ?? []).first(where: {
         $0.id != uploadID
           && activeMigrationUploadIDs.contains($0.id)
           && activeAttachmentUploads[$0.id] != nil
           && TodoCloudAttachment.normalizedSHA256($0.sha256) == payload.prepared.sha256
       }) {
      let outcome = await joinTrackedAttachmentUpload(uploadID: activeSibling.id)
      if case .committed = outcome {
        removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
      }
      return outcome
    }
    guard let payload = uploadPayloads[uploadID],
          let task = records[taskID],
          task.kind == .task,
          task.deletedAt == nil,
          serverRecords[taskID]?.deletedAt == nil else {
      return .abandoned
    }
    if let presignedID = payload.presignedAttachmentID,
       let alreadyCommitted = resolvedCloudAttachments(for: taskID, from: task).first(where: {
         $0.id == presignedID
           && $0.size == payload.prepared.size
           && $0.normalizedSHA256 == payload.prepared.sha256
           && $0.contentType == payload.prepared.contentType
       }),
       isCloudAttachmentPresent(alreadyCommitted, on: taskID),
       let uid = account?.uid {
      let expectedRevision = revision
      let wrote = await persistVerifiedCloudAttachmentToDiskCache(
        payload.prepared.data,
        attachment: alreadyCommitted,
        taskID: taskID,
        expectedRevision: expectedRevision,
        expectedUID: uid
      )
      guard expectedRevision == revision, account?.uid == uid else { return .abandoned }
      if wrote && isCloudAttachmentPresent(alreadyCommitted, on: taskID) {
        removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
        return .committed
      }
      return .failed(YunleTodoError(status: 409, code: "upload_incomplete"))
    }
    let cloudCount = publishedCloudAttachments(for: taskID).count
    let activeOtherUploads = (attachmentUploads[taskID] ?? []).filter {
      guard $0.id != uploadID else { return false }
      if case .uploading = $0.state { return true }
      return false
    }.count
    let reservedIntake = reservedIntakeCountByTask[taskID] ?? 0
    if (cloudCount + activeOtherUploads + reservedIntake) >= TodoCloudAttachment.maxAttachmentsPerTask {
      let err = YunleTodoError(status: 409, code: "attachment_limit_exceeded")
      updateUploadState(
        uploadID,
        taskID: taskID,
        state: .failed(err.localizedDescription)
      )
      return .failed(err)
    }
    updateUploadState(uploadID, taskID: taskID, state: .uploading)
    return await runTrackedAttachmentUpload(uploadID: uploadID, taskID: taskID)
  }

  private func joinTrackedAttachmentUpload(uploadID: UUID) async -> AttachmentUploadOutcome {
    guard let entry = activeAttachmentUploads[uploadID] else { return .abandoned }
    return await withTaskCancellationHandler {
      await entry.task.value
    } onCancel: {
      entry.task.cancel()
    }
  }

  private func runTrackedAttachmentUpload(uploadID: UUID, taskID: UUID) async -> AttachmentUploadOutcome {
    let expectedRevision = revision
    let token = UUID()
    let task = Task<AttachmentUploadOutcome, Never> { @MainActor [weak self] in
      guard let self else { return .abandoned }
      defer {
        if self.revision == expectedRevision,
           self.activeAttachmentUploads[uploadID]?.token == token {
          self.activeAttachmentUploads.removeValue(forKey: uploadID)
        }
      }
      return await self.performAttachmentUpload(uploadID: uploadID, taskID: taskID)
    }
    activeAttachmentUploads[uploadID] = (token: token, task: task)
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  func dismissFailedAttachmentUpload(_ uploadID: UUID, taskID: UUID) {
    if let existing = attachmentUploads[taskID]?.first(where: { $0.id == uploadID }),
       case .uploading = existing.state {
      return
    }
    removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
  }

  func loadAttachmentBytes(for item: TodoAttachmentItem, forPreview: Bool = true) async throws -> Data {
    switch item.source {
    case .migration(let file):
      return forPreview ? try file.verifiedPreviewBytes() : try file.verifiedBytes()
    case .cloud(let cloud):
      let expectedRevision = revision
      guard let uid = account?.uid else {
        throw YunleTodoError(status: 401, code: nil)
      }
      guard cloud.size > 0,
            cloud.size <= TodoCloudAttachment.maxUploadBytes,
            cloud.normalizedSHA256 != nil else {
        throw YunleMigrationFile.BackupError.damagedAttachment
      }
      let deleteKey = "\(uid):\(cloud.id)"
      guard !isDeleteInFlight(deleteKey),
            isCloudAttachmentPresent(cloud, on: item.taskID) else {
        throw CancellationError()
      }

      let diskCacheReady = await ensurePendingCleanupCompleted(for: uid)
      let cacheEpoch = diskCacheReady ? attachmentDiskCache.currentEpoch(for: uid) : nil
      guard revision == expectedRevision,
            account?.uid == uid,
            !isDeleteInFlight(deleteKey),
            isCloudAttachmentPresent(cloud, on: item.taskID) else {
        throw CancellationError()
      }

      let fallbackKey = memoryFallbackKey(accountUID: uid, attachment: cloud)
      let initialMemoryFallback = verifiedAttachmentMemoryFallback[fallbackKey]

      if diskCacheReady,
         let cached = await attachmentDiskCache.readVerified(accountUID: uid, attachment: cloud) {
        guard revision == expectedRevision,
              account?.uid == uid,
              !isDeleteInFlight(deleteKey),
              isCloudAttachmentPresent(cloud, on: item.taskID) else {
          throw CancellationError()
        }
        return cached
      }

      guard revision == expectedRevision,
            account?.uid == uid,
            !isDeleteInFlight(deleteKey),
            isCloudAttachmentPresent(cloud, on: item.taskID) else {
        throw CancellationError()
      }

      let currentMemoryFallback = verifiedAttachmentMemoryFallback[fallbackKey]
      if let fallback = currentMemoryFallback ?? initialMemoryFallback {
        let valid = await Task.detached(priority: .utility) {
          cloud.verify(bytes: fallback)
            && TodoImagePreparer.isSupportedDownloadedImage(fallback, expectedContentType: cloud.contentType)
        }.value
        try Task.checkCancellation()
        guard revision == expectedRevision,
              account?.uid == uid,
              !isDeleteInFlight(deleteKey),
              isCloudAttachmentPresent(cloud, on: item.taskID) else {
          throw CancellationError()
        }
        if valid {
          let healed: Bool
          if verifiedAttachmentMemoryFallback[fallbackKey] != nil, diskCacheReady, let cacheEpoch {
            healed = await attachmentDiskCache.writeVerified(fallback, accountUID: uid, attachment: cloud, expectedEpoch: cacheEpoch)
          } else {
            healed = false
          }
          guard revision == expectedRevision,
                account?.uid == uid,
                !isDeleteInFlight(deleteKey),
                isCloudAttachmentPresent(cloud, on: item.taskID) else {
            if revision == expectedRevision,
               account?.uid == uid,
               !isCloudAttachmentServerPresent(cloud, on: item.taskID) {
              await attachmentDiskCache.remove(accountUID: uid, attachment: cloud)
              removeVerifiedAttachmentMemoryFallback(accountUID: uid, attachment: cloud)
            }
            throw CancellationError()
          }
          if healed {
            removeVerifiedAttachmentMemoryFallback(accountUID: uid, attachment: cloud)
          }
          return fallback
        } else {
          removeVerifiedAttachmentMemoryFallback(accountUID: uid, attachment: cloud)
        }
      }

      guard revision == expectedRevision,
            account?.uid == uid,
            !isDeleteInFlight(deleteKey),
            isCloudAttachmentPresent(cloud, on: item.taskID) else {
        throw CancellationError()
      }

      let downloadKey = "\(uid):\(cloud.verificationIdentity)"
      let downloadTask: Task<Data, Error>
      if let existing = activeAttachmentDownloads[downloadKey] {
        downloadTask = existing.task
      } else {
        let token = UUID()
        let task = Task<Data, Error> { @MainActor [weak self] in
          guard let self else { throw CancellationError() }
          let isCurrentWorker: @MainActor () -> Bool = {
            !Task.isCancelled
              && self.revision == expectedRevision
              && self.account?.uid == uid
              && self.activeAttachmentDownloads[downloadKey]?.id == token
              && !self.isDeleteInFlight(deleteKey)
              && self.isCloudAttachmentPresent(cloud, on: item.taskID)
          }
          defer {
            if self.revision == expectedRevision,
               self.activeAttachmentDownloads[downloadKey]?.id == token {
              self.activeAttachmentDownloads.removeValue(forKey: downloadKey)
            }
          }
          let info = try await self.authorized { session in
            try await self.client.presignAttachmentDownload(
              attachmentID: cloud.id,
              access: session.access,
              uid: session.uid
            )
          }
          guard isCurrentWorker() else {
            throw CancellationError()
          }
          let downloadURL = try YunleTodoClient.validatedPresignedURL(
            info.url,
            expiresAt: info.expiresAt,
            allowedHosts: self.client.allowedObjectHosts
          )
          let bytes = try await self.client.downloadObject(
            from: downloadURL,
            maxBytes: cloud.size,
            expiresAt: info.expiresAt
          )
          guard isCurrentWorker() else {
            throw CancellationError()
          }
          let valid = await Task.detached(priority: .utility) {
            cloud.verify(bytes: bytes) && TodoImagePreparer.isSupportedDownloadedImage(bytes, expectedContentType: cloud.contentType)
          }.value
          guard valid else {
            throw YunleMigrationFile.BackupError.damagedAttachment
          }
          guard isCurrentWorker() else {
            throw CancellationError()
          }
          let writeAllowed = await self.ensurePendingCleanupCompleted(for: uid)
          let cacheEpoch = writeAllowed ? self.attachmentDiskCache.currentEpoch(for: uid) : nil
          guard isCurrentWorker() else {
            throw CancellationError()
          }
          if writeAllowed, let cacheEpoch {
            await self.attachmentDiskCache.writeVerified(bytes, accountUID: uid, attachment: cloud, expectedEpoch: cacheEpoch)
          }
          if !isCurrentWorker() {
            if self.revision == expectedRevision,
               self.account?.uid == uid,
               !self.isCloudAttachmentServerPresent(cloud, on: item.taskID) {
              await self.attachmentDiskCache.remove(accountUID: uid, attachment: cloud)
            }
            throw CancellationError()
          }
          return bytes
        }
        activeAttachmentDownloads[downloadKey] = (id: token, task: task)
        downloadTask = task
      }

      let bytes = try await downloadTask.value
      try Task.checkCancellation()
      guard revision == expectedRevision,
            account?.uid == uid,
            !isDeleteInFlight(deleteKey),
            isCloudAttachmentPresent(cloud, on: item.taskID) else {
        throw CancellationError()
      }
      return bytes
    }
  }

  func canExportAttachment(_ item: TodoAttachmentItem) -> Bool {
    switch item.source {
    case .migration:
      return true
    case .cloud(let cloud):
      guard let uid = account?.uid else { return false }
      let deleteKey = "\(uid):\(cloud.id)"
      return !isDeleteInFlight(deleteKey) && isCloudAttachmentPresent(cloud, on: item.taskID)
    }
  }

  func activeDeleteCount(for item: TodoAttachmentItem) -> Int {
    switch item.source {
    case .migration:
      return 0
    case .cloud(let cloud):
      guard let uid = account?.uid else { return 0 }
      return inFlightDeleteCounts["\(uid):\(cloud.id)"] ?? 0
    }
  }

  private func isDeleteInFlight(_ deleteKey: String) -> Bool {
    (inFlightDeleteCounts[deleteKey] ?? 0) > 0
  }

  private static func isCancellationError(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
  }

  @discardableResult
  func deleteCloudAttachment(_ attachment: TodoCloudAttachment, from taskID: UUID) async -> Bool {
    guard let expectedUID = account?.uid,
          records[taskID]?.deletedAt == nil,
          isCloudAttachmentConfirmedPresent(attachment, on: taskID) else { return false }
    let expectedRevision = revision
    let deleteKey = "\(expectedUID):\(attachment.id)"
    let deletingItemID = TodoAttachmentItem(taskID: taskID, cloud: attachment).id
    TodoAttachmentPreviewer.shared.beginPendingDelete(deletingItemID)
    inFlightDeleteCounts[deleteKey, default: 0] += 1
    defer {
      if revision == expectedRevision {
        TodoAttachmentPreviewer.shared.endPendingDelete(deletingItemID)
        let next = (inFlightDeleteCounts[deleteKey] ?? 0) - 1
        if next > 0 {
          inFlightDeleteCounts[deleteKey] = next
        } else {
          inFlightDeleteCounts.removeValue(forKey: deleteKey)
          if let serverTask = serverRecords[taskID],
             serverTask.kind == .task,
             serverTask.deletedAt == nil {
            let matchingCurrent = resolvedCloudAttachments(for: taskID, from: serverTask)
              .filter { $0.id == attachment.id }
            unrevokeActiveAttachments(matchingCurrent, taskID: taskID)
            let activeUID = account?.uid
            for currentAtt in matchingCurrent {
              let deleting = activeUID.map { isDeleteInFlight("\($0):\(currentAtt.id)") } ?? false
              guard !deleting else { continue }
              let currentItemID = TodoAttachmentItem(taskID: taskID, cloud: currentAtt).id
              if currentItemID != deletingItemID {
                TodoAttachmentPreviewer.shared.notifyDeleteEndedForRestoredIdentity(currentItemID)
              }
            }
          }
        }
      }
    }

    let downloadPrefix = "\(expectedUID):\(attachment.id):"
    for key in Array(activeAttachmentDownloads.keys) where key.hasPrefix(downloadPrefix) {
      activeAttachmentDownloads[key]?.task.cancel()
      activeAttachmentDownloads.removeValue(forKey: key)
    }

    let acquired = await acquireTaskSerialization(for: taskID, expectedRevision: expectedRevision, expectedUID: expectedUID)
    guard acquired else { return false }
    defer { finishAttachmentCommit(for: taskID, expectedRevision: expectedRevision) }

    guard let current = records[taskID],
          current.kind == .task,
          current.deletedAt == nil,
          isCloudAttachmentConfirmedPresent(attachment, on: taskID) else {
      return false
    }

    let wasAlreadyNeedingResync = tasksNeedingResyncBeforeDrain.contains(taskID)
    tasksNeedingResyncBeforeDrain.insert(taskID)
    saveTasksNeedingResync(expectedUID)
    attachmentMutationEpochByTask[taskID, default: 0] += 1
    var attemptedDeleteRequest = false

    do {
      tasksInFlightAttachmentMutation.insert(taskID)
      let reply: TodoAttachmentDeleteResponse = try await {
        defer {
          if revision == expectedRevision {
            tasksInFlightAttachmentMutation.remove(taskID)
          }
        }
        return try await authorized { session in
          guard expectedRevision == revision,
                account?.uid == expectedUID,
                isCloudAttachmentConfirmedPresent(attachment, on: taskID) else {
            throw CancellationError()
          }
          attemptedDeleteRequest = true
          return try await client.deleteAttachment(
            taskID: taskID,
            attachmentID: attachment.id,
            access: session.access,
            uid: session.uid
          )
        }
      }()
      guard expectedRevision == revision, account?.uid == expectedUID else { return false }
      let existingVersion = max(serverRecords[taskID]?.version ?? 0, quarantinedVersionByTask[taskID] ?? 0)
      guard reply.record.id == taskID,
            reply.record.kind == .task,
            reply.record.version >= existingVersion,
            Self.attachmentConfirmedAbsent(id: attachment.id, in: reply.record) else {
        throw YunleTodoError(status: 502, code: nil)
      }
      mergeServerRecord(reply.record)
      if let mergedTask = serverRecords[taskID],
         !Self.attachmentConfirmedAbsent(id: attachment.id, in: mergedTask) {
        throw YunleTodoError(status: 502, code: nil)
      }
      let evictedItemID = TodoAttachmentItem(taskID: taskID, cloud: attachment).id
      TodoAttachmentPreviewer.shared.revokeAttachment(evictedItemID)
      removeVerifiedAttachmentMemoryFallback(accountUID: expectedUID, attachment: attachment)
      await attachmentDiskCache.remove(accountUID: expectedUID, attachment: attachment)
      guard expectedRevision == revision, account?.uid == expectedUID else { return false }
      rebuildEffectiveRecords()
      reconcileReminders()
      let cachePersisted = await persistCacheSnapshot(for: expectedUID, expectedRevision: expectedRevision)
      guard expectedRevision == revision, account?.uid == expectedUID else { return false }
      if cachePersisted && !wasAlreadyNeedingResync {
        tasksNeedingResyncBeforeDrain.remove(taskID)
        saveTasksNeedingResync(expectedUID)
      }
      invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
      return true
    } catch where Self.isCancellationError(error) {
      if !attemptedDeleteRequest,
         !wasAlreadyNeedingResync,
         expectedRevision == revision,
         account?.uid == expectedUID {
        tasksNeedingResyncBeforeDrain.remove(taskID)
        saveTasksNeedingResync(expectedUID)
      }
      return false
    } catch let err as YunleTodoError where [400, 401, 402, 403, 409, 413, 415].contains(err.status)
      && err.code != "subject_mismatch" {
      if expectedRevision == revision, account?.uid == expectedUID {
        if !wasAlreadyNeedingResync {
          tasksNeedingResyncBeforeDrain.remove(taskID)
          saveTasksNeedingResync(expectedUID)
        }
        self.error = err.localizedDescription
      }
      return false
    } catch {
      let synced = await reconcileAmbiguousAttachmentMutation(
        taskID: taskID,
        expectedRevision: expectedRevision,
        expectedUID: expectedUID
      )
      guard expectedRevision == revision, account?.uid == expectedUID else { return false }
      if synced,
         !quarantinedAttachmentTaskIDs.contains(taskID),
         let serverTask = serverRecords[taskID],
         Self.attachmentConfirmedAbsent(id: attachment.id, in: serverTask) {
        let evictedItemID = TodoAttachmentItem(taskID: taskID, cloud: attachment).id
        TodoAttachmentPreviewer.shared.revokeAttachment(evictedItemID)
        removeVerifiedAttachmentMemoryFallback(accountUID: expectedUID, attachment: attachment)
        await attachmentDiskCache.remove(accountUID: expectedUID, attachment: attachment)
        invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
        return true
      }
      if expectedRevision == revision, account?.uid == expectedUID {
        self.error = error.localizedDescription
      }
      return false
    }
  }

  private func performAttachmentUpload(uploadID: UUID, taskID: UUID) async -> AttachmentUploadOutcome {
    guard let expectedUID = account?.uid,
          let initialPayload = uploadPayloads[uploadID] else {
      return .abandoned
    }
    let expectedRevision = revision

    guard await waitForTaskPendingQueueToDrain(taskID: taskID, expectedRevision: expectedRevision, expectedUID: expectedUID) else {
      if expectedRevision == revision, account?.uid == expectedUID {
        let err = YunleTodoError(status: 409, code: "upload_incomplete")
        let message = self.error ?? err.localizedDescription
        updateUploadState(uploadID, taskID: taskID, state: .failed(message))
        return .failed(err)
      }
      return .abandoned
    }

    guard let currentTask = records[taskID],
          currentTask.kind == .task,
          currentTask.deletedAt == nil,
          attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
      removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
      return .abandoned
    }

    let prepared = initialPayload.prepared
    let mutationID = initialPayload.mutationID

    do {
      var attachmentID = initialPayload.presignedAttachmentID
      if !initialPayload.uploadCompleted || attachmentID == nil {
        let presignPayload = TodoAttachmentPresignRequest(
          mutationId: mutationID,
          filename: prepared.filename,
          contentType: prepared.contentType,
          size: prepared.size,
          sha256: prepared.sha256,
          width: prepared.width,
          height: prepared.height
        )
        let presigned = try await authorized { session in
          try await client.presignAttachmentUpload(
            taskID: taskID,
            request: presignPayload,
            access: session.access,
            uid: session.uid
          )
        }
        guard expectedRevision == revision,
              account?.uid == expectedUID,
              attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
          return .abandoned
        }
        let cleanPresignedID = try YunleTodoClient.validatedAttachmentID(presigned.attachmentId)
        attachmentID = cleanPresignedID
        uploadPayloads[uploadID]?.presignedAttachmentID = cleanPresignedID

        let uploadURL = try YunleTodoClient.validatedPresignedURL(
          presigned.uploadUrl,
          expiresAt: presigned.expiresAt,
          allowedHosts: client.allowedObjectHosts
        )
        try Task.checkCancellation()
        try await client.uploadObject(
          to: uploadURL,
          method: presigned.method ?? "PUT",
          headers: presigned.headers,
          contentType: prepared.contentType,
          expiresAt: presigned.expiresAt,
          data: prepared.data
        )
        guard expectedRevision == revision,
              account?.uid == expectedUID,
              attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
          return .abandoned
        }
        uploadPayloads[uploadID]?.uploadCompleted = true
      }

      guard let resolvedAttachmentID = attachmentID else {
        throw YunleTodoError(status: 502, code: "invalid_attachment_id")
      }

      let acquired = await acquireTaskSerialization(for: taskID, expectedRevision: expectedRevision, expectedUID: expectedUID)
      guard acquired else {
        if expectedRevision == revision,
           account?.uid == expectedUID,
           attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true {
          let err = YunleTodoError(status: 409, code: "upload_incomplete")
          let message = self.error ?? err.localizedDescription
          updateUploadState(uploadID, taskID: taskID, state: .failed(message))
          return .failed(err)
        }
        return .abandoned
      }
      defer { finishAttachmentCommit(for: taskID, expectedRevision: expectedRevision) }

      guard records[taskID]?.deletedAt == nil,
            attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
        removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
        return .abandoned
      }

      // Hide the committed attachment ID before awaiting cache persistence or commit so a concurrent
      // background sync or search query cannot expose it before its verified bytes are on disk.
      prePublishAttachmentIDsByTask[taskID, default: []].insert(resolvedAttachmentID)
      defer {
        if expectedRevision == revision,
           var remainingHidden = prePublishAttachmentIDsByTask[taskID] {
          remainingHidden.remove(resolvedAttachmentID)
          prePublishAttachmentIDsByTask[taskID] = remainingHidden.isEmpty ? nil : remainingHidden
        }
      }

      if let serverRecord = serverRecords[taskID],
         let existingMatch = resolvedCloudAttachments(for: taskID, from: serverRecord).first(where: {
           $0.id == resolvedAttachmentID
             && $0.size == prepared.size
             && $0.normalizedSHA256 == prepared.sha256
             && $0.contentType == prepared.contentType
         }) {
        _ = await persistVerifiedCloudAttachmentToDiskCache(
          prepared.data,
          attachment: existingMatch,
          taskID: taskID,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID,
          allowPendingEffectiveRebuild: true
        )
        guard expectedRevision == revision, account?.uid == expectedUID else { return .abandoned }
        if var remainingHidden = prePublishAttachmentIDsByTask[taskID] {
          remainingHidden.remove(resolvedAttachmentID)
          prePublishAttachmentIDsByTask[taskID] = remainingHidden.isEmpty ? nil : remainingHidden
        }
        removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
        rebuildEffectiveRecords()
        reconcileReminders()
        await persistCacheSnapshot(for: expectedUID, expectedRevision: expectedRevision)
        invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
        return .committed
      }

      let wasAlreadyNeedingResync = tasksNeedingResyncBeforeDrain.contains(taskID)
      tasksNeedingResyncBeforeDrain.insert(taskID)
      saveTasksNeedingResync(expectedUID)
      attachmentMutationEpochByTask[taskID, default: 0] += 1

      let committed: TodoAttachmentCommitResponse
      do {
        tasksInFlightAttachmentMutation.insert(taskID)
        defer {
          if revision == expectedRevision {
            tasksInFlightAttachmentMutation.remove(taskID)
          }
        }
        committed = try await authorized { session in
          guard self.revision == expectedRevision,
                self.account?.uid == expectedUID,
                self.isLiveTask(taskID) else {
            throw CancellationError()
          }
          return try await client.commitAttachmentUpload(
            taskID: taskID,
            attachmentID: resolvedAttachmentID,
            mutationID: mutationID,
            access: session.access,
            uid: session.uid
          )
        }
      } catch let err as YunleTodoError where ([400, 401, 402, 403, 404, 413, 415].contains(err.status) && err.code != "subject_mismatch")
        || (err.status == 409 && (err.code == "upload_incomplete" || err.code == "attachment_limit_exceeded" || err.code == "reservation_expired")) {
        if expectedRevision == revision, account?.uid == expectedUID {
          if !wasAlreadyNeedingResync {
            tasksNeedingResyncBeforeDrain.remove(taskID)
            saveTasksNeedingResync(expectedUID)
          }
          if err.status == 404 || (err.status == 409 && (err.code == "upload_incomplete" || err.code == "reservation_expired")) {
            uploadPayloads[uploadID]?.uploadCompleted = false
            uploadPayloads[uploadID]?.presignedAttachmentID = nil
            if err.status == 409 && err.code == "reservation_expired" {
              uploadPayloads[uploadID]?.mutationID = UUID()
            }
          }
        }
        throw err
      } catch where Self.isCancellationError(error) {
        throw CancellationError()
      } catch {
        // Ambiguous commit (network drop / 5xx / generic 409 conflict): reconcile via sync while still holding per-task serialization
        // even if the task was deleted locally while commit was in flight, so queued mutations never freeze stale versions.
        _ = await reconcileAmbiguousAttachmentMutation(
          taskID: taskID,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID
        )
        guard expectedRevision == revision, account?.uid == expectedUID else {
          return .abandoned
        }
        guard records[taskID]?.deletedAt == nil,
              attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
          removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
          return .abandoned
        }
        if await completeReconciledAttachmentUpload(
          uploadID: uploadID,
          taskID: taskID,
          resolvedAttachmentID: resolvedAttachmentID,
          prepared: prepared,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID,
          wasAlreadyNeedingResync: wasAlreadyNeedingResync
        ) {
          return .committed
        }
        throw error
      }

      guard expectedRevision == revision, account?.uid == expectedUID else {
        return .abandoned
      }
      // Validate the entire commit reply (live record, monotonic version, valid raw attachments array,
      // exact single matching entry, and matching attachment metadata) BEFORE merging into serverRecords.
      let existingVersion = max(serverRecords[taskID]?.version ?? 0, quarantinedVersionByTask[taskID] ?? 0)
      let rawAttachments = Self.rawAttachmentsArray(in: committed.record)
      let matchingRecordAttachments = committed.record.cloudAttachments.filter { $0.id == resolvedAttachmentID }
      guard committed.record.id == taskID,
            committed.record.kind == .task,
            committed.record.deletedAt == nil,
            committed.record.version >= existingVersion,
            rawAttachments.present,
            rawAttachments.valid,
            matchingRecordAttachments.count == 1,
            let recordAttachment = matchingRecordAttachments.first,
            committed.attachment.id == resolvedAttachmentID,
            committed.attachment.size == prepared.size,
            committed.attachment.normalizedSHA256 == prepared.sha256,
            committed.attachment.contentType == prepared.contentType,
            recordAttachment.size == prepared.size,
            recordAttachment.normalizedSHA256 == prepared.sha256,
            recordAttachment.contentType == prepared.contentType else {
        if await completeReconciledAttachmentUpload(
          uploadID: uploadID,
          taskID: taskID,
          resolvedAttachmentID: resolvedAttachmentID,
          prepared: prepared,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID,
          wasAlreadyNeedingResync: wasAlreadyNeedingResync
        ) {
          return .committed
        }
        _ = await reconcileAmbiguousAttachmentMutation(
          taskID: taskID,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID
        )
        guard expectedRevision == revision, account?.uid == expectedUID else { return .abandoned }
        if await completeReconciledAttachmentUpload(
          uploadID: uploadID,
          taskID: taskID,
          resolvedAttachmentID: resolvedAttachmentID,
          prepared: prepared,
          expectedRevision: expectedRevision,
          expectedUID: expectedUID,
          wasAlreadyNeedingResync: wasAlreadyNeedingResync
        ) {
          return .committed
        }
        throw YunleTodoError(status: 502, code: nil)
      }

      // Merge verified committed.record and cache verified upload bytes before publishing the attachment ID.
      mergeServerRecord(committed.record)
      let cachePersisted = await persistCacheSnapshot(for: expectedUID, expectedRevision: expectedRevision)
      guard expectedRevision == revision, account?.uid == expectedUID else { return .abandoned }
      if cachePersisted && !wasAlreadyNeedingResync {
        tasksNeedingResyncBeforeDrain.remove(taskID)
        saveTasksNeedingResync(expectedUID)
      }
      guard expectedRevision == revision, account?.uid == expectedUID else { return .abandoned }

      _ = await persistVerifiedCloudAttachmentToDiskCache(
        prepared.data,
        attachment: recordAttachment,
        taskID: taskID,
        expectedRevision: expectedRevision,
        expectedUID: expectedUID,
        allowPendingEffectiveRebuild: true
      )
      guard expectedRevision == revision, account?.uid == expectedUID else { return .abandoned }

      if var remainingHidden = prePublishAttachmentIDsByTask[taskID] {
        remainingHidden.remove(resolvedAttachmentID)
        prePublishAttachmentIDsByTask[taskID] = remainingHidden.isEmpty ? nil : remainingHidden
      }
      removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
      rebuildEffectiveRecords()
      reconcileReminders()
      invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
      return .committed
    } catch where Self.isCancellationError(error) {
      guard expectedRevision == revision,
            account?.uid == expectedUID,
            attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
        return .abandoned
      }
      updateUploadState(uploadID, taskID: taskID, state: .failed(String(appLocalized: "上传已取消，可点击重试。")))
      return .failed(CancellationError())
    } catch {
      guard expectedRevision == revision,
            account?.uid == expectedUID,
            attachmentUploads[taskID]?.contains(where: { $0.id == uploadID }) == true else {
        return .abandoned
      }
      updateUploadState(uploadID, taskID: taskID, state: .failed(error.localizedDescription))
      if let todoErr = error as? YunleTodoError {
        if todoErr.status == 402 || todoErr.code == "quota_exceeded" {
          invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
        }
        if todoErr.status == 404 || (todoErr.status == 409 && (todoErr.code == "upload_incomplete" || todoErr.code == "reservation_expired")) {
          uploadPayloads[uploadID]?.uploadCompleted = false
          uploadPayloads[uploadID]?.presignedAttachmentID = nil
          if todoErr.status == 409 && todoErr.code == "reservation_expired" {
            uploadPayloads[uploadID]?.mutationID = UUID()
          }
        }
      }
      return .failed(error)
    }
  }

  private func evictRemovedCloudAttachments(_ removed: [TodoCloudAttachment], taskID: UUID, accountUID: String?) {
    guard !removed.isEmpty else { return }
    for attachment in removed {
      let itemID = TodoAttachmentItem(taskID: taskID, cloud: attachment).id
      TodoAttachmentPreviewer.shared.revokeAttachment(itemID)
      if let accountUID {
        removeVerifiedAttachmentMemoryFallback(accountUID: accountUID, attachment: attachment)
        let exactDownloadKey = "\(accountUID):\(attachment.verificationIdentity)"
        if let worker = activeAttachmentDownloads.removeValue(forKey: exactDownloadKey) {
          worker.task.cancel()
        }
        Task {
          await attachmentDiskCache.remove(accountUID: accountUID, attachment: attachment)
        }
      }
    }
  }

  private func memoryFallbackKey(accountUID: String, attachment: TodoCloudAttachment) -> String {
    "\(accountUID):\(attachment.verificationIdentity)"
  }

  private func storeVerifiedAttachmentMemoryFallback(_ data: Data, accountUID: String, attachment: TodoCloudAttachment) {
    guard data.count <= Self.maxMemoryFallbackBytes else { return }
    let key = memoryFallbackKey(accountUID: accountUID, attachment: attachment)
    if let existing = verifiedAttachmentMemoryFallback[key] {
      verifiedAttachmentMemoryFallbackBytes -= existing.count
      verifiedAttachmentMemoryFallbackOrder.removeAll { $0 == key }
    }
    while verifiedAttachmentMemoryFallbackBytes + data.count > Self.maxMemoryFallbackBytes,
          !verifiedAttachmentMemoryFallbackOrder.isEmpty {
      let oldest = verifiedAttachmentMemoryFallbackOrder.removeFirst()
      if let evicted = verifiedAttachmentMemoryFallback.removeValue(forKey: oldest) {
        verifiedAttachmentMemoryFallbackBytes = max(0, verifiedAttachmentMemoryFallbackBytes - evicted.count)
      }
    }
    verifiedAttachmentMemoryFallback[key] = data
    verifiedAttachmentMemoryFallbackOrder.append(key)
    verifiedAttachmentMemoryFallbackBytes += data.count
  }

  private func removeVerifiedAttachmentMemoryFallback(accountUID: String, attachment: TodoCloudAttachment) {
    let key = memoryFallbackKey(accountUID: accountUID, attachment: attachment)
    if let removed = verifiedAttachmentMemoryFallback.removeValue(forKey: key) {
      verifiedAttachmentMemoryFallbackBytes = max(0, verifiedAttachmentMemoryFallbackBytes - removed.count)
      verifiedAttachmentMemoryFallbackOrder.removeAll { $0 == key }
    }
  }

  private func hasPendingDeleteMutation(for taskID: UUID) -> Bool {
    pendingQueue.contains { item in
      if item.recordID == taskID, case .delete = item.operation { return true }
      return false
    }
  }

  private func persistVerifiedCloudAttachmentToDiskCache(
    _ data: Data,
    attachment: TodoCloudAttachment,
    taskID: UUID,
    expectedRevision: UUID,
    expectedUID: String,
    allowPendingEffectiveRebuild: Bool = false
  ) async -> Bool {
    let deleteKey = "\(expectedUID):\(attachment.id)"
    let isPresentBeforeWrite = allowPendingEffectiveRebuild
      ? (!hasPendingDeleteMutation(for: taskID) && isCloudAttachmentServerPresent(attachment, on: taskID))
      : isCloudAttachmentPresent(attachment, on: taskID)
    guard revision == expectedRevision,
          account?.uid == expectedUID,
          !isDeleteInFlight(deleteKey),
          isPresentBeforeWrite else {
      return false
    }
    let diskCacheReady = await ensurePendingCleanupCompleted(for: expectedUID)
    let cacheEpoch = diskCacheReady ? attachmentDiskCache.currentEpoch(for: expectedUID) : nil
    guard revision == expectedRevision,
          account?.uid == expectedUID,
          !isDeleteInFlight(deleteKey) else {
      return false
    }
    let stillPresentBeforeWrite = allowPendingEffectiveRebuild
      ? (!hasPendingDeleteMutation(for: taskID) && isCloudAttachmentServerPresent(attachment, on: taskID))
      : isCloudAttachmentPresent(attachment, on: taskID)
    guard stillPresentBeforeWrite else { return false }
    let wroteToDisk: Bool
    if diskCacheReady, let cacheEpoch {
      wroteToDisk = await attachmentDiskCache.writeVerified(data, accountUID: expectedUID, attachment: attachment, expectedEpoch: cacheEpoch)
    } else {
      wroteToDisk = false
    }
    if revision == expectedRevision,
       account?.uid == expectedUID,
       !isCloudAttachmentServerPresent(attachment, on: taskID) {
      await attachmentDiskCache.remove(accountUID: expectedUID, attachment: attachment)
      removeVerifiedAttachmentMemoryFallback(accountUID: expectedUID, attachment: attachment)
      return false
    }
    let isPresentAfterWrite = allowPendingEffectiveRebuild
      ? (!hasPendingDeleteMutation(for: taskID) && isCloudAttachmentServerPresent(attachment, on: taskID))
      : isCloudAttachmentPresent(attachment, on: taskID)
    guard revision == expectedRevision,
          account?.uid == expectedUID,
          isPresentAfterWrite,
          !isDeleteInFlight(deleteKey) else {
      return false
    }
    if wroteToDisk {
      removeVerifiedAttachmentMemoryFallback(accountUID: expectedUID, attachment: attachment)
    } else {
      storeVerifiedAttachmentMemoryFallback(data, accountUID: expectedUID, attachment: attachment)
    }
    return true
  }

  private static func rawAttachmentsArray(in record: YunleTodoRecord) -> (present: Bool, valid: Bool) {
    guard let value = record.value else {
      return (false, record.deletedAt != nil)
    }
    guard let raw = value["attachments"] else {
      return (false, true)
    }
    switch raw {
    case .null:
      return (false, true)
    case .array(let items):
      return (true, items.count == record.cloudAttachments.count)
    default:
      return (true, false)
    }
  }

  private static func attachmentConfirmedAbsent(id attachmentID: String, in record: YunleTodoRecord) -> Bool {
    if record.deletedAt != nil { return true }
    let raw = rawAttachmentsArray(in: record)
    guard raw.valid else { return false }
    return !record.cloudAttachments.contains(where: { $0.id == attachmentID })
  }

  private func reconcileAmbiguousAttachmentMutation(
    taskID: UUID,
    expectedRevision: UUID,
    expectedUID: String
  ) async -> Bool {
    guard expectedRevision == revision, account?.uid == expectedUID else { return false }
    tasksNeedingResyncBeforeDrain.insert(taskID)
    saveTasksNeedingResync(expectedUID)
    let synced = await sync(forceResync: true)
    guard expectedRevision == revision, account?.uid == expectedUID else { return false }
    return synced
  }

  private func completeReconciledAttachmentUpload(
    uploadID: UUID,
    taskID: UUID,
    resolvedAttachmentID: String,
    prepared: TodoPreparedImage,
    expectedRevision: UUID,
    expectedUID: String,
    wasAlreadyNeedingResync: Bool
  ) async -> Bool {
    guard let serverRecord = serverRecords[taskID],
          let reconciled = resolvedCloudAttachments(for: taskID, from: serverRecord).first(where: {
            $0.id == resolvedAttachmentID
              && $0.size == prepared.size
              && $0.normalizedSHA256 == prepared.sha256
              && $0.contentType == prepared.contentType
          }) else {
      return false
    }
    _ = await persistVerifiedCloudAttachmentToDiskCache(
      prepared.data,
      attachment: reconciled,
      taskID: taskID,
      expectedRevision: expectedRevision,
      expectedUID: expectedUID,
      allowPendingEffectiveRebuild: true
    )
    guard expectedRevision == revision, account?.uid == expectedUID else { return true }
    if var remainingHidden = prePublishAttachmentIDsByTask[taskID] {
      remainingHidden.remove(resolvedAttachmentID)
      prePublishAttachmentIDsByTask[taskID] = remainingHidden.isEmpty ? nil : remainingHidden
    }
    removeUploadEntry(uploadID, taskID: taskID, removePayload: true)
    rebuildEffectiveRecords()
    reconcileReminders()
    let snapshotPersisted = await persistCacheSnapshot(for: expectedUID, expectedRevision: expectedRevision)
    guard expectedRevision == revision, account?.uid == expectedUID else { return true }
    if snapshotPersisted && !wasAlreadyNeedingResync {
      tasksNeedingResyncBeforeDrain.remove(taskID)
      saveTasksNeedingResync(expectedUID)
    }
    invalidateAndRefreshAttachmentQuota(expectedRevision: expectedRevision)
    return true
  }

  private func isCloudAttachmentServerPresent(_ attachment: TodoCloudAttachment, on taskID: UUID) -> Bool {
    guard let serverTask = serverRecords[taskID],
          serverTask.kind == .task,
          serverTask.deletedAt == nil else {
      return false
    }
    return resolvedCloudAttachments(for: taskID, from: serverTask).contains {
      $0.matchesVerifiedMetadata(attachment)
    }
  }

  private func isCloudAttachmentPresent(_ attachment: TodoCloudAttachment, on taskID: UUID) -> Bool {
    guard let effectiveTask = records[taskID],
          effectiveTask.kind == .task,
          effectiveTask.deletedAt == nil,
          isCloudAttachmentServerPresent(attachment, on: taskID) else {
      return false
    }
    return resolvedCloudAttachments(for: taskID, from: effectiveTask).contains {
      $0.matchesVerifiedMetadata(attachment)
    }
  }

  private func isCloudAttachmentConfirmedPresent(_ attachment: TodoCloudAttachment, on taskID: UUID) -> Bool {
    guard !quarantinedAttachmentTaskIDs.contains(taskID),
          !quarantinedNullValueTaskIDs.contains(taskID),
          let effectiveTask = records[taskID],
          effectiveTask.kind == .task,
          effectiveTask.deletedAt == nil,
          let serverTask = serverRecords[taskID],
          serverTask.kind == .task,
          serverTask.deletedAt == nil,
          Self.rawAttachmentsArray(in: serverTask).valid else {
      return false
    }
    return serverTask.cloudAttachments.contains { $0.matchesVerifiedMetadata(attachment) }
      && effectiveTask.cloudAttachments.contains { $0.matchesVerifiedMetadata(attachment) }
  }

  private func waitForTaskPendingQueueToDrain(taskID: UUID, expectedRevision: UUID, expectedUID: String) async -> Bool {
    while pendingQueue.contains(where: { $0.recordID == taskID }) {
      onEnterTaskSerializationWaitForTesting?(taskID)
      let drained = await waitForQueueDrain()
      guard expectedRevision == revision, account?.uid == expectedUID else {
        return false
      }
      if !drained && pendingQueue.contains(where: { $0.recordID == taskID }) {
        return false
      }
    }
    return expectedRevision == revision && account?.uid == expectedUID
  }

  private func acquireTaskSerialization(for taskID: UUID, expectedRevision: UUID, expectedUID: String) async -> Bool {
    while true {
      guard expectedRevision == revision, account?.uid == expectedUID else {
        return false
      }
      if attachmentCommitActive.contains(taskID) {
        await waitForAttachmentCommit(taskID: taskID, expectedRevision: expectedRevision)
        continue
      }
      if pendingQueue.contains(where: { $0.recordID == taskID }) {
        guard await waitForTaskPendingQueueToDrain(taskID: taskID, expectedRevision: expectedRevision, expectedUID: expectedUID) else {
          return false
        }
        continue
      }
      attachmentCommitActive.insert(taskID)
      return true
    }
  }

  private func waitForAttachmentCommit(taskID: UUID, expectedRevision: UUID) async {
    guard expectedRevision == revision, attachmentCommitActive.contains(taskID) else { return }
    onEnterTaskSerializationWaitForTesting?(taskID)
    await withCheckedContinuation { continuation in
      attachmentCommitWaiters[taskID, default: []].append(continuation)
    }
  }

  private func finishAttachmentCommit(for taskID: UUID, expectedRevision: UUID) {
    guard expectedRevision == revision else { return }
    attachmentCommitActive.remove(taskID)
    let waiters = attachmentCommitWaiters.removeValue(forKey: taskID) ?? []
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func storeUploadPayload(_ payload: TodoPendingUploadPayload, for uploadID: UUID) {
    uploadPayloads[uploadID] = payload
    uploadPayloadOrder.removeAll { $0 == uploadID }
    uploadPayloadOrder.append(uploadID)
  }

  private func enforceRetainedFailedPayloadBudget() {
    let failedIDs = uploadPayloadOrder.filter { id in
      guard let entry = attachmentUploads.values.joined().first(where: { $0.id == id }) else {
        return true
      }
      if case .failed = entry.state { return true }
      return false
    }
    var count = failedIDs.count
    var totalBytes = failedIDs.reduce(0) { $0 + (uploadPayloads[$1]?.prepared.size ?? 0) }
    for id in failedIDs {
      guard count > Self.maxRetainedFailedPayloads || totalBytes > Self.maxRetainedFailedBytes else {
        break
      }
      let size = uploadPayloads[id]?.prepared.size ?? 0
      uploadPayloads.removeValue(forKey: id)
      uploadPayloadOrder.removeAll { $0 == id }
      count -= 1
      totalBytes -= size
    }
  }

  private func updateUploadState(_ uploadID: UUID, taskID: UUID, state: TodoAttachmentUpload.State) {
    guard var list = attachmentUploads[taskID],
          let idx = list.firstIndex(where: { $0.id == uploadID }) else { return }
    list[idx].state = state
    attachmentUploads[taskID] = list
    if case .failed = state {
      enforceRetainedFailedPayloadBudget()
    }
  }

  private func removeUploadEntry(_ uploadID: UUID, taskID: UUID, removePayload: Bool) {
    if removePayload {
      uploadPayloads.removeValue(forKey: uploadID)
      uploadPayloadOrder.removeAll { $0 == uploadID }
    }
    guard var list = attachmentUploads[taskID] else { return }
    list.removeAll { $0.id == uploadID }
    if list.isEmpty {
      attachmentUploads.removeValue(forKey: taskID)
    } else {
      attachmentUploads[taskID] = list
    }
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
    let sorted = TodoSortEngine.sort(
      scoped,
      by: pref,
      manualOrder: manualOrder,
      fallbackCreatedDates: inferredCreatedAtByID,
      syncOrder: syncOrderByID
    )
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
