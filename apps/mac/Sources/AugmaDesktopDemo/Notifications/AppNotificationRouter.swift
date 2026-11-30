import AppKit
import Foundation
import UserNotifications

enum TodoNotificationAction: Equatable, Sendable {
  case open
  case complete
  case snooze15Minutes
  case snoozeTomorrowMorning
}

@MainActor
final class AppNotificationRouter: NSObject, UNUserNotificationCenterDelegate {
  static let todoCategoryIdentifier = "augma.todo.reminder"
  static let todoCompleteAction = "augma.todo.action.complete"
  static let todoSnooze15mAction = "augma.todo.action.snooze15m"
  static let todoSnoozeTomorrowAction = "augma.todo.action.snoozeTomorrow"

  var onFocusOpen: (() -> Void)?
  var onTodoAction: ((_ taskID: UUID, _ accountUID: String, _ reminderISO: String, _ action: TodoNotificationAction) -> Void)?

  private var started = false
  private var languageObserver: NSObjectProtocol?

  func activate() {
    guard !started else { return }
    started = true
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    registerCategories()
    languageObserver = NotificationCenter.default.addObserver(
      forName: .augmaAppLanguageChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.registerCategories()
      }
    }
  }

  func registerCategories() {
    let complete = UNNotificationAction(
      identifier: Self.todoCompleteAction,
      title: String(appLocalized: "标记完成"),
      options: []
    )
    let snooze15m = UNNotificationAction(
      identifier: Self.todoSnooze15mAction,
      title: String(appLocalized: "推迟 15 分钟"),
      options: []
    )
    let snoozeTomorrow = UNNotificationAction(
      identifier: Self.todoSnoozeTomorrowAction,
      title: String(appLocalized: "明天 09:00"),
      options: []
    )
    let todoCategory = UNNotificationCategory(
      identifier: Self.todoCategoryIdentifier,
      actions: [complete, snooze15m, snoozeTomorrow],
      intentIdentifiers: [],
      options: [.customDismissAction]
    )
    UNUserNotificationCenter.current().setNotificationCategories([todoCategory])
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                          willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
    [.banner, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                          didReceive response: UNNotificationResponse) async {
    let identifier = response.notification.request.identifier
    let actionIdentifier = response.actionIdentifier
    let userInfo = response.notification.request.content.userInfo
    let rawTaskID = userInfo["taskID"] as? String
    let accountUID = userInfo["accountUID"] as? String ?? ""
    let reminderISO = userInfo["reminderISO"] as? String ?? ""

    await MainActor.run {
      if identifier.hasPrefix("augma.focus.") {
        if actionIdentifier == UNNotificationDefaultActionIdentifier {
          self.onFocusOpen?()
        }
        return
      }
      if identifier.hasPrefix("augma.todo.reminder.") {
        if actionIdentifier == UNNotificationDismissActionIdentifier {
          return
        }
        let fallbackUUIDString = String(identifier.dropFirst("augma.todo.reminder.".count))
        guard let taskID = UUID(uuidString: rawTaskID ?? fallbackUUIDString) else { return }
        let mappedAction: TodoNotificationAction
        switch actionIdentifier {
        case Self.todoCompleteAction: mappedAction = .complete
        case Self.todoSnooze15mAction: mappedAction = .snooze15Minutes
        case Self.todoSnoozeTomorrowAction: mappedAction = .snoozeTomorrowMorning
        case UNNotificationDefaultActionIdentifier: mappedAction = .open
        default: return
        }
        self.onTodoAction?(taskID, accountUID, reminderISO, mappedAction)
      }
    }
  }
}
