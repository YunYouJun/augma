import AppKit
import Foundation
import UserNotifications

@MainActor
final class AppNotificationRouter: NSObject, UNUserNotificationCenterDelegate {
  var onFocusOpen: (() -> Void)?
  private var started = false

  func activate() {
    guard !started else { return }
    started = true
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    // Clear any legacy built-in Todo notification actions now that YunleTodo.app owns reminders.
    center.setNotificationCategories([])
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                          willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
    [.banner, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                          didReceive response: UNNotificationResponse) async {
    let identifier = response.notification.request.identifier
    let actionIdentifier = response.actionIdentifier

    await MainActor.run {
      if identifier.hasPrefix("augma.focus.") {
        if actionIdentifier == UNNotificationDefaultActionIdentifier {
          self.onFocusOpen?()
        }
      }
    }
  }
}
