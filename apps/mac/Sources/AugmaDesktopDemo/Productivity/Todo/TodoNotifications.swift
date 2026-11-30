import Foundation
import UserNotifications

struct TodoScheduledNotification: Equatable, Sendable {
  let identifier: String
  let title: String
  let body: String
  let fireDate: Date
  let categoryIdentifier: String
  let accountUID: String
  let taskID: UUID
  let reminderISO: String
}

@MainActor
protocol TodoNotificationBackend: Sendable {
  func authorizationStatus() async -> UNAuthorizationStatus
  func requestAuthorization() async throws -> Bool
  func pendingIdentifiers(prefix: String) async -> [String]
  func deliveredIdentifiers(prefix: String) async -> [String]
  func add(_ notification: TodoScheduledNotification) async throws
  func removePending(identifiers: [String])
  func removeDelivered(identifiers: [String])
}

@MainActor
final class SystemTodoNotificationBackend: TodoNotificationBackend {
  private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

  func authorizationStatus() async -> UNAuthorizationStatus {
    let settings = await center.notificationSettings()
    return settings.authorizationStatus
  }

  func requestAuthorization() async throws -> Bool {
    try await center.requestAuthorization(options: [.alert, .sound])
  }

  func pendingIdentifiers(prefix: String) async -> [String] {
    let requests = await center.pendingNotificationRequests()
    return requests.map(\.identifier).filter { $0.hasPrefix(prefix) }
  }

  func deliveredIdentifiers(prefix: String) async -> [String] {
    let delivered = await center.deliveredNotifications()
    return delivered.map { $0.request.identifier }.filter { $0.hasPrefix(prefix) }
  }

  func add(_ notification: TodoScheduledNotification) async throws {
    let content = UNMutableNotificationContent()
    content.title = notification.title
    if !notification.body.isEmpty { content.body = notification.body }
    content.sound = .default
    content.categoryIdentifier = notification.categoryIdentifier
    content.userInfo = [
      "accountUID": notification.accountUID,
      "taskID": notification.taskID.uuidString.lowercased(),
      "reminderISO": notification.reminderISO,
    ]
    let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: notification.fireDate)
    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
    let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger)
    try await center.add(request)
  }

  func removePending(identifiers: [String]) {
    guard !identifiers.isEmpty else { return }
    center.removePendingNotificationRequests(withIdentifiers: identifiers)
  }

  func removeDelivered(identifiers: [String]) {
    guard !identifiers.isEmpty else { return }
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
  }
}

@MainActor
final class TodoReminderScheduler: ObservableObject {
  static let identifierPrefix = "augma.todo.reminder."
  static let maxScheduledCount = 48

  @Published private(set) var allowed = false
  @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
  @Published private(set) var permissionMessage: String?

  private let enabled: Bool
  private let backend: any TodoNotificationBackend
  private var revision = 0
  private var worker: Task<Void, Never>?
  private var replenishmentTask: Task<Void, Never>?
  private var desiredSnapshot: (accountUID: String, tasks: [YunleTodoRecord], now: Date)?
  private var pendingClear = false

  init(enabled: Bool? = nil, backend: (any TodoNotificationBackend)? = nil) {
    if let enabled {
      self.enabled = enabled
    } else if backend != nil {
      self.enabled = true
    } else {
      let runningTests = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
      self.enabled = !runningTests && Bundle.main.bundleURL.pathExtension == "app"
    }
    self.backend = backend ?? SystemTodoNotificationBackend()
  }

  static func identifier(for taskID: UUID) -> String {
    "\(identifierPrefix)\(taskID.uuidString.lowercased())"
  }

  func refreshPermission() async {
    guard enabled else { return }
    let status = await backend.authorizationStatus()
    authorizationStatus = status
    allowed = [.authorized, .provisional].contains(status)
  }

  func requestPermission() async {
    guard enabled else { return }
    do {
      _ = try await backend.requestAuthorization()
      await refreshPermission()
      if allowed {
        permissionMessage = nil
        if let desiredSnapshot {
          reconcile(accountUID: desiredSnapshot.accountUID, tasks: desiredSnapshot.tasks, hasAuthoritativeData: true, now: desiredSnapshot.now)
        }
      } else {
        permissionMessage = String(appLocalized: "通知未开启。可在系统设置中允许 Augma 通知，提醒会在到点前准备好。")
      }
    } catch {
      permissionMessage = String(appLocalized: "无法开启通知，请在系统设置中检查 Augma 的通知权限。")
    }
  }

  func reconcile(accountUID: String, tasks: [YunleTodoRecord], hasAuthoritativeData: Bool, now: Date = .now) {
    guard enabled, hasAuthoritativeData else { return }
    replenishmentTask?.cancel()
    replenishmentTask = nil
    desiredSnapshot = (accountUID, tasks, now)
    scheduleWorker()
  }

  func clearAllTodoNotifications() {
    guard enabled else { return }
    replenishmentTask?.cancel()
    replenishmentTask = nil
    desiredSnapshot = nil
    pendingClear = true
    scheduleWorker()
  }

  func waitUntilIdle() async {
    await worker?.value
  }

  private func scheduleWorker() {
    revision += 1
    guard worker == nil else { return }
    worker = Task { [weak self] in
      guard let self else { return }
      while true {
        let rev = self.revision

        if self.pendingClear {
          let pending = await self.backend.pendingIdentifiers(prefix: Self.identifierPrefix)
          let delivered = await self.backend.deliveredIdentifiers(prefix: Self.identifierPrefix)
          self.backend.removePending(identifiers: pending)
          self.backend.removeDelivered(identifiers: delivered)
          self.pendingClear = false
          if rev != self.revision { continue }
        }

        if let snapshot = self.desiredSnapshot {
          await self.refreshPermission()
          if rev != self.revision { continue }
          let existing = await self.backend.pendingIdentifiers(prefix: Self.identifierPrefix)
          if rev != self.revision { continue }
          if self.allowed {
            let sortedUpcoming = snapshot.tasks
              .compactMap { task -> (YunleTodoRecord, Date, String)? in
                guard !task.completed,
                      task.isReminderOn,
                      let reminderDate = task.reminderDate,
                      reminderDate > snapshot.now else { return nil }
                let iso = task.reminderOccurrenceISO ?? TodoDateCoding.isoString(from: reminderDate)
                return (task, reminderDate, iso)
              }
              .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                return lhs.0.id.uuidString < rhs.0.id.uuidString
              }
            let candidates = Array(sortedUpcoming.prefix(Self.maxScheduledCount))

            let targetIDs = Set(candidates.map { Self.identifier(for: $0.0.id) })
            let stale = existing.filter { !targetIDs.contains($0) }
            if !stale.isEmpty {
              self.backend.removePending(identifiers: stale)
            }

            var addFailure = false
            for (task, fireDate, iso) in candidates {
              if rev != self.revision { break }
              let id = Self.identifier(for: task.id)
              let note = TodoScheduledNotification(
                identifier: id,
                title: task.title.isEmpty ? String(appLocalized: "待办提醒") : task.title,
                body: task.plainBody ?? String(appLocalized: "云乐坊待办提醒"),
                fireDate: fireDate,
                categoryIdentifier: AppNotificationRouter.todoCategoryIdentifier,
                accountUID: snapshot.accountUID,
                taskID: task.id,
                reminderISO: iso
              )
              do { try await self.backend.add(note) }
              catch { addFailure = true }
            }
            if rev == self.revision {
              self.permissionMessage = addFailure ? String(appLocalized: "部分待办提醒未能安排，请检查系统通知权限。") : nil
              self.scheduleReplenishmentIfNeeded(
                expectedRevision: rev,
                accountUID: snapshot.accountUID,
                sortedUpcoming: sortedUpcoming,
                now: snapshot.now
              )
            }
          } else {
            if !existing.isEmpty {
              self.backend.removePending(identifiers: existing)
            }
            self.replenishmentTask?.cancel()
            self.replenishmentTask = nil
          }
        }

        if rev == self.revision { break }
      }
      self.worker = nil
    }
  }

  private func scheduleReplenishmentIfNeeded(expectedRevision: Int,
                                             accountUID: String,
                                             sortedUpcoming: [(YunleTodoRecord, Date, String)],
                                             now: Date) {
    replenishmentTask?.cancel()
    replenishmentTask = nil
    guard sortedUpcoming.count > Self.maxScheduledCount,
          let earliest = sortedUpcoming.first?.1 else { return }
    let nextOverflow = sortedUpcoming[Self.maxScheduledCount].1
    // Wake as soon as the earliest slot opens (and strictly before the 49th reminder is due).
    let slotOpenDelay = max(0.05, earliest.timeIntervalSince(now) + 0.05)
    let beforeOverflowDelay = max(0.05, nextOverflow.timeIntervalSince(now) - 0.1)
    let delay = earliest < nextOverflow ? min(slotOpenDelay, beforeOverflowDelay) : slotOpenDelay
    replenishmentTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled, let self else { return }
      guard self.revision == expectedRevision,
            !self.pendingClear,
            let current = self.desiredSnapshot,
            current.accountUID == accountUID else { return }
      let wakeClock = max(Date.now, earliest.addingTimeInterval(0.01))
      self.reconcile(accountUID: current.accountUID, tasks: current.tasks, hasAuthoritativeData: true, now: wakeClock)
    }
  }
}
