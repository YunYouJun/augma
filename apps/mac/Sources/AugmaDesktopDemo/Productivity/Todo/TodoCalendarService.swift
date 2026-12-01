import AppKit
import Combine
import EventKit
import Foundation
import SwiftUI

enum TodoCalendarAccessState: Equatable, Sendable {
  case notDetermined
  case writeOnly
  case fullAccess
  case denied
}

struct TodoCalendarColorComponents: Equatable, Sendable {
  let red: Double
  let green: Double
  let blue: Double
  let alpha: Double

  var swiftUIColor: Color {
    Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
  }
}

struct TodoCalendarSource: Identifiable, Equatable, Sendable {
  let id: String
  let title: String
  let sourceTitle: String
  let allowsContentModifications: Bool
  let color: TodoCalendarColorComponents?
}

struct TodoCalendarEvent: Identifiable, Equatable, Sendable {
  let id: String
  let calendarID: String
  let calendarTitle: String
  let calendarColor: TodoCalendarColorComponents?
  let title: String
  let startDate: Date
  let endDate: Date
  let isAllDay: Bool
  let location: String?
  let url: URL?
}

struct TodoCalendarCreateRequest: Equatable, Sendable {
  let title: String
  let notes: String?
  let startDate: Date
  let endDate: Date
  let isAllDay: Bool
  let calendarID: String?
}

enum TodoCalendarError: LocalizedError, Equatable, Sendable {
  case accessDenied
  case noDefaultCalendar
  case selectedCalendarUnavailable
  case saveFailed(String)

  var errorDescription: String? {
    switch self {
    case .accessDenied:
      String(appLocalized: "未获得系统日历权限，请在系统设置中允许 Augma 访问日历。")
    case .noDefaultCalendar:
      String(appLocalized: "未找到可用的默认日历，请先在系统「日历」App 中配置账户。")
    case .selectedCalendarUnavailable:
      String(appLocalized: "所选日历不可用或不支持写入，请重新选择日历。")
    case .saveFailed(let message):
      message
    }
  }
}

protocol TodoCalendarBackend: Sendable {
  func authorizationStatus() -> TodoCalendarAccessState
  func requestFullAccess() async throws -> Bool
  func requestWriteOnlyAccess() async throws -> Bool
  func fetchCalendars() async -> [TodoCalendarSource]
  func fetchEvents(from start: Date, to end: Date, calendarIDs: Set<String>?) async -> [TodoCalendarEvent]
  func createEvent(_ request: TodoCalendarCreateRequest) async throws
  func startObservingStoreChanges(_ handler: @escaping @Sendable () -> Void) async
  func stopObservingStoreChanges() async
}

private actor SystemCalendarActor {
  private var store: EKEventStore?
  private var observerToken: NSObjectProtocol?

  private func ensureStore() -> EKEventStore {
    if let store { return store }
    let created = EKEventStore()
    store = created
    return created
  }

  func requestFullAccess() async throws -> Bool {
    try await ensureStore().requestFullAccessToEvents()
  }

  func requestWriteOnlyAccess() async throws -> Bool {
    try await ensureStore().requestWriteOnlyAccessToEvents()
  }

  func fetchCalendars() -> [TodoCalendarSource] {
    ensureStore().calendars(for: .event)
      .map { cal in
        TodoCalendarSource(
          id: cal.calendarIdentifier,
          title: cal.title,
          sourceTitle: cal.source?.title ?? "",
          allowsContentModifications: cal.allowsContentModifications,
          color: cal.cgColor.flatMap(Self.colorComponents)
        )
      }
      .sorted { lhs, rhs in
        let src = lhs.sourceTitle.localizedStandardCompare(rhs.sourceTitle)
        if src != .orderedSame { return src == .orderedAscending }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
      }
  }

  func fetchEvents(from start: Date, to end: Date, calendarIDs: Set<String>?) -> [TodoCalendarEvent] {
    let eventStore = ensureStore()
    let targetCalendars: [EKCalendar]?
    if let calendarIDs {
      if calendarIDs.isEmpty { return [] }
      let matched = eventStore.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
      if matched.isEmpty { return [] }
      targetCalendars = matched
    } else {
      targetCalendars = nil
    }
    let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: targetCalendars)
    return eventStore.events(matching: predicate)
      .map { event in
        let baseID = event.eventIdentifier ?? UUID().uuidString
        let occurrenceStamp = Int64(event.startDate.timeIntervalSince1970)
        return TodoCalendarEvent(
          id: "\(baseID)|\(occurrenceStamp)",
          calendarID: event.calendar.calendarIdentifier,
          calendarTitle: event.calendar.title,
          calendarColor: event.calendar.cgColor.flatMap(Self.colorComponents),
          title: event.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (event.title ?? "")
            : String(appLocalized: "无标题日程"),
          startDate: event.startDate,
          endDate: event.endDate,
          isAllDay: event.isAllDay,
          location: event.location?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? event.location : nil,
          url: event.url
        )
      }
      .sorted(by: Self.eventSortComparator)
  }

  func createEvent(_ request: TodoCalendarCreateRequest) throws {
    let eventStore = ensureStore()
    let targetCalendar: EKCalendar
    if let calendarID = request.calendarID {
      guard let selected = eventStore.calendar(withIdentifier: calendarID),
            selected.allowsContentModifications else {
        throw TodoCalendarError.selectedCalendarUnavailable
      }
      targetCalendar = selected
    } else {
      guard let fallback = eventStore.defaultCalendarForNewEvents,
            fallback.allowsContentModifications else {
        throw TodoCalendarError.noDefaultCalendar
      }
      targetCalendar = fallback
    }
    let event = EKEvent(eventStore: eventStore)
    event.calendar = targetCalendar
    event.title = request.title
    event.notes = request.notes
    event.isAllDay = request.isAllDay
    if request.isAllDay {
      let dayStart = Calendar.current.startOfDay(for: request.startDate)
      event.startDate = dayStart
      event.endDate = dayStart
    } else {
      event.startDate = request.startDate
      event.endDate = max(request.endDate, request.startDate.addingTimeInterval(60))
    }
    // Keep task reminders on Augma's rolling 48-notification scheduler to avoid duplicate alerts.
    event.alarms = nil
    do {
      try eventStore.save(event, span: .thisEvent, commit: true)
    } catch {
      throw TodoCalendarError.saveFailed(error.localizedDescription)
    }
  }

  func startObservingStoreChanges(_ handler: @escaping @Sendable () -> Void) {
    stopObservingStoreChanges()
    let eventStore = ensureStore()
    observerToken = NotificationCenter.default.addObserver(
      forName: .EKEventStoreChanged,
      object: eventStore,
      queue: nil
    ) { _ in
      handler()
    }
  }

  func stopObservingStoreChanges() {
    if let observerToken {
      NotificationCenter.default.removeObserver(observerToken)
      self.observerToken = nil
    }
  }

  private static func eventSortComparator(_ lhs: TodoCalendarEvent, _ rhs: TodoCalendarEvent) -> Bool {
    if lhs.isAllDay != rhs.isAllDay {
      return lhs.isAllDay && !rhs.isAllDay
    }
    if lhs.startDate != rhs.startDate {
      return lhs.startDate < rhs.startDate
    }
    if lhs.endDate != rhs.endDate {
      return lhs.endDate < rhs.endDate
    }
    let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
    if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
    return lhs.id < rhs.id
  }

  private static func colorComponents(from cgColor: CGColor) -> TodoCalendarColorComponents? {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let converted = cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
          let components = converted.components,
          components.count >= 3 else {
      return nil
    }
    let alpha = components.count >= 4 ? Double(components[3]) : 1.0
    return TodoCalendarColorComponents(
      red: Double(components[0]),
      green: Double(components[1]),
      blue: Double(components[2]),
      alpha: alpha
    )
  }
}

final class SystemTodoCalendarBackend: TodoCalendarBackend, @unchecked Sendable {
  private let actor = SystemCalendarActor()

  func authorizationStatus() -> TodoCalendarAccessState {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .notDetermined: .notDetermined
    case .writeOnly: .writeOnly
    case .fullAccess: .fullAccess
    case .denied, .restricted: .denied
    @unknown default: .denied
    }
  }

  func requestFullAccess() async throws -> Bool {
    try await actor.requestFullAccess()
  }

  func requestWriteOnlyAccess() async throws -> Bool {
    try await actor.requestWriteOnlyAccess()
  }

  func fetchCalendars() async -> [TodoCalendarSource] {
    await actor.fetchCalendars()
  }

  func fetchEvents(from start: Date, to end: Date, calendarIDs: Set<String>?) async -> [TodoCalendarEvent] {
    await actor.fetchEvents(from: start, to: end, calendarIDs: calendarIDs)
  }

  func createEvent(_ request: TodoCalendarCreateRequest) async throws {
    try await actor.createEvent(request)
  }

  func startObservingStoreChanges(_ handler: @escaping @Sendable () -> Void) async {
    await actor.startObservingStoreChanges(handler)
  }

  func stopObservingStoreChanges() async {
    await actor.stopObservingStoreChanges()
  }
}

@MainActor
final class TodoCalendarService: ObservableObject {
  static let agendaEnabledKey = "augma.todo.calendarAgendaEnabled"
  static let excludedCalendarsKey = "augma.todo.calendarExcludedIDs"

  @Published private(set) var isAgendaEnabled: Bool
  @Published private(set) var accessState: TodoCalendarAccessState = .notDetermined
  @Published private(set) var calendars: [TodoCalendarSource] = []
  @Published private(set) var excludedCalendarIDs: Set<String>
  @Published private(set) var agendaEvents: [TodoCalendarEvent] = []
  @Published private(set) var statusMessage: String?

  private let defaults: UserDefaults
  private let backend: any TodoCalendarBackend
  private var observerTask: Task<Void, Never>?
  private var isObservingStoreChanges = false
  private var reloadTask: Task<Void, Never>?
  private var reloadGeneration: UInt64 = 0
  private var lastReferenceDate: Date = .now

  init(defaults: UserDefaults = .standard, backend: (any TodoCalendarBackend)? = nil) {
    self.defaults = defaults
    self.backend = backend ?? SystemTodoCalendarBackend()
    self.isAgendaEnabled = defaults.bool(forKey: Self.agendaEnabledKey)
    let savedExcluded = defaults.stringArray(forKey: Self.excludedCalendarsKey) ?? []
    self.excludedCalendarIDs = Set(savedExcluded)
  }

  isolated deinit {
    reloadTask?.cancel()
    let previousObserver = observerTask
    let backend = self.backend
    if isObservingStoreChanges {
      Task {
        _ = await previousObserver?.value
        await backend.stopObservingStoreChanges()
      }
    }
  }

  var writableCalendars: [TodoCalendarSource] {
    calendars.filter(\.allowsContentModifications)
  }

  func enableAgenda(referenceDate: Date = .now) async {
    lastReferenceDate = referenceDate
    isAgendaEnabled = true
    defaults.set(true, forKey: Self.agendaEnabledKey)
    statusMessage = nil

    var current = backend.authorizationStatus()
    if current == .notDetermined || current == .writeOnly {
      do {
        _ = try await backend.requestFullAccess()
      } catch {
        statusMessage = error.localizedDescription
      }
      current = backend.authorizationStatus()
    }
    accessState = current

    if current == .fullAccess {
      ensureObserver()
      reloadTask?.cancel()
      reloadTask = nil
      reloadGeneration &+= 1
      await performReload(referenceDate: referenceDate, generation: reloadGeneration)
    } else {
      cancelReloadAndClear()
    }
  }

  func disableAgenda() {
    isAgendaEnabled = false
    defaults.set(false, forKey: Self.agendaEnabledKey)
    cancelReloadAndClear()
    statusMessage = nil
    stopObserverIfNeeded()
  }

  func refreshAvailableCalendars() async {
    let status = backend.authorizationStatus()
    accessState = status
    guard status == .fullAccess else { return }
    let fetched = await backend.fetchCalendars()
    guard backend.authorizationStatus() == .fullAccess else { return }
    calendars = fetched
  }

  func refreshIfEnabled(referenceDate: Date = .now) {
    lastReferenceDate = referenceDate
    guard isAgendaEnabled else { return }
    let status = backend.authorizationStatus()
    accessState = status
    guard status == .fullAccess else {
      cancelReloadAndClear()
      return
    }
    statusMessage = nil
    ensureObserver()
    scheduleReload(referenceDate: referenceDate)
  }

  func toggleCalendarIncluded(_ calendarID: String, referenceDate: Date = .now) {
    if excludedCalendarIDs.contains(calendarID) {
      excludedCalendarIDs.remove(calendarID)
    } else {
      excludedCalendarIDs.insert(calendarID)
    }
    defaults.set(Array(excludedCalendarIDs).sorted(), forKey: Self.excludedCalendarsKey)
    if isAgendaEnabled && accessState == .fullAccess {
      scheduleReload(referenceDate: referenceDate)
    }
  }

  func waitForPendingReload() async {
    await reloadTask?.value
  }

  func isCalendarIncluded(_ calendarID: String) -> Bool {
    !excludedCalendarIDs.contains(calendarID)
  }

  private func event(_ event: TodoCalendarEvent, overlapsStart start: Date, end: Date, calendar: Calendar) -> Bool {
    if !event.isAllDay && event.startDate == event.endDate {
      return event.startDate >= start && event.startDate < end
    }
    let effectiveEnd = event.isAllDay
      ? max(event.endDate, calendar.startOfDay(for: event.startDate).addingTimeInterval(1))
      : event.endDate
    return event.startDate < end && effectiveEnd > start
  }

  func events(on day: Date, calendar: Calendar = .current) -> [TodoCalendarEvent] {
    guard isAgendaEnabled && accessState == .fullAccess else { return [] }
    let dayStart = calendar.startOfDay(for: day)
    let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86400)
    return agendaEvents.filter { event($0, overlapsStart: dayStart, end: dayEnd, calendar: calendar) }
  }

  func events(for bucket: TodoPlannedBucket, now: Date, calendar: Calendar = .current) -> [TodoCalendarEvent] {
    guard isAgendaEnabled && accessState == .fullAccess else { return [] }
    guard bucket == .today || bucket == .tomorrow || bucket == .thisWeek else { return [] }

    let todayStart = calendar.startOfDay(for: now)
    let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86400)
    let dayAfterTomorrow = calendar.date(byAdding: .day, value: 2, to: todayStart) ?? tomorrowStart.addingTimeInterval(86400)
    let weekEnd = calendar.dateInterval(of: .weekOfYear, for: todayStart)?.end
      ?? calendar.date(byAdding: .day, value: 7, to: todayStart)
      ?? dayAfterTomorrow
    let horizonEnd = max(weekEnd, dayAfterTomorrow)

    return agendaEvents.filter { item in
      guard event(item, overlapsStart: todayStart, end: horizonEnd, calendar: calendar) else { return false }

      let earliestBucket: TodoPlannedBucket?
      if event(item, overlapsStart: todayStart, end: tomorrowStart, calendar: calendar) {
        earliestBucket = .today
      } else if event(item, overlapsStart: tomorrowStart, end: dayAfterTomorrow, calendar: calendar) {
        earliestBucket = .tomorrow
      } else if dayAfterTomorrow < weekEnd && event(item, overlapsStart: dayAfterTomorrow, end: weekEnd, calendar: calendar) {
        earliestBucket = .thisWeek
      } else {
        earliestBucket = nil
      }
      return earliestBucket == bucket
    }
  }

  func createEvent(_ request: TodoCalendarCreateRequest) async -> Result<Void, Error> {
    var status = backend.authorizationStatus()
    if status == .notDetermined {
      do {
        _ = try await backend.requestWriteOnlyAccess()
      } catch {
        accessState = backend.authorizationStatus()
        return .failure(error)
      }
      status = backend.authorizationStatus()
    }
    accessState = status

    guard status == .writeOnly || status == .fullAccess else {
      return .failure(TodoCalendarError.accessDenied)
    }

    do {
      try await backend.createEvent(request)
      if isAgendaEnabled && status == .fullAccess {
        reloadTask?.cancel()
        reloadTask = nil
        reloadGeneration &+= 1
        await performReload(referenceDate: lastReferenceDate, generation: reloadGeneration)
      }
      return .success(())
    } catch {
      return .failure(error)
    }
  }

  func openSystemCalendarSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
      NSWorkspace.shared.open(url)
    }
  }

  private func ensureObserver() {
    guard !isObservingStoreChanges else { return }
    isObservingStoreChanges = true
    let backend = self.backend
    let previousTask = observerTask
    let handler: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.refreshIfEnabled(referenceDate: self.lastReferenceDate)
      }
    }
    observerTask = Task {
      _ = await previousTask?.value
      await backend.startObservingStoreChanges(handler)
    }
  }

  private func stopObserverIfNeeded() {
    guard isObservingStoreChanges else { return }
    isObservingStoreChanges = false
    let previousTask = observerTask
    let backend = self.backend
    observerTask = Task {
      _ = await previousTask?.value
      await backend.stopObservingStoreChanges()
    }
  }

  private func cancelReloadAndClear() {
    reloadGeneration &+= 1
    reloadTask?.cancel()
    reloadTask = nil
    calendars = []
    agendaEvents = []
  }

  private func scheduleReload(referenceDate: Date) {
    reloadTask?.cancel()
    reloadGeneration &+= 1
    let generation = reloadGeneration
    reloadTask = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      await self.performReload(referenceDate: referenceDate, generation: generation)
    }
  }

  private func performReload(referenceDate: Date, generation: UInt64) async {
    let cal = Calendar.current
    let start = cal.startOfDay(for: referenceDate)
    let end = cal.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86400)
    let allCalendars = await backend.fetchCalendars()
    guard !Task.isCancelled,
          generation == reloadGeneration,
          isAgendaEnabled,
          accessState == .fullAccess else {
      return
    }
    calendars = allCalendars
    let includedIDs = Set(allCalendars.map(\.id)).subtracting(excludedCalendarIDs)
    let fetchedEvents = await backend.fetchEvents(from: start, to: end, calendarIDs: includedIDs)
    guard !Task.isCancelled,
          generation == reloadGeneration,
          isAgendaEnabled,
          accessState == .fullAccess else {
      return
    }
    agendaEvents = fetchedEvents.sorted(by: Self.eventSortComparator)
  }

  static func eventSortComparator(_ lhs: TodoCalendarEvent, _ rhs: TodoCalendarEvent) -> Bool {
    if lhs.isAllDay != rhs.isAllDay {
      return lhs.isAllDay && !rhs.isAllDay
    }
    if lhs.startDate != rhs.startDate {
      return lhs.startDate < rhs.startDate
    }
    if lhs.endDate != rhs.endDate {
      return lhs.endDate < rhs.endDate
    }
    let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
    if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
    return lhs.id < rhs.id
  }

  static func formatTimeRange(
    for event: TodoCalendarEvent,
    includeDate: Bool = false,
    now: Date = .now,
    calendar: Calendar = .current,
    locale: Locale = NativeLocalization.locale
  ) -> String {
    let timeStyle = Date.FormatStyle(
      date: .omitted,
      time: .shortened,
      locale: locale,
      calendar: calendar,
      timeZone: calendar.timeZone
    )
    if event.isAllDay {
      let allDayText = String(appLocalized: "全天")
      if includeDate {
        let startDateText = TodoDateCoding.formatDueDate(event.startDate, now: now, calendar: calendar, locale: locale)
        return "\(startDateText) · \(allDayText)"
      }
      return allDayText
    }
    let startTime = event.startDate.formatted(timeStyle)
    let endTime = event.endDate.formatted(timeStyle)
    let spansMultipleDays = !calendar.isDate(event.startDate, inSameDayAs: event.endDate)
    let rangeText: String
    if spansMultipleDays {
      let endDateText = TodoDateCoding.formatDueDate(event.endDate, now: now, calendar: calendar, locale: locale)
      rangeText = "\(startTime)–\(endDateText) \(endTime)"
    } else {
      rangeText = "\(startTime)–\(endTime)"
    }
    if includeDate {
      let startDateText = TodoDateCoding.formatDueDate(event.startDate, now: now, calendar: calendar, locale: locale)
      return "\(startDateText) \(rangeText)"
    }
    return rangeText
  }
}
