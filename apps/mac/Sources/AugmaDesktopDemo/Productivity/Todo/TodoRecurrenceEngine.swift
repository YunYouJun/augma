import Foundation

enum TodoRecurrenceEngine {
  struct NextOccurrence: Equatable, Sendable {
    let dueDate: Date
    let dueDateValue: TodoJSON
    let reminderDate: Date?
    let reminderDateValue: TodoJSON?
    let updatedRecurrence: TodoRecurrenceRule
    let taskValue: [String: TodoJSON]
  }

  /// Computes the next task occurrence when `record` is completed.
  /// Returns `nil` if `record` has no supported recurrence or its range has ended.
  static func nextOccurrence(for record: YunleTodoRecord,
                             completedAt: Date = .now,
                             userCalendar: Calendar = .current) -> NextOccurrence? {
    guard let rule = record.recurrenceRule, rule.isSupported,
          let recurrenceTZ = rule.resolvedTimeZone else { return nil }

    var recCalendar = Calendar(identifier: .gregorian)
    recCalendar.locale = Locale(identifier: "en_US_POSIX")
    recCalendar.timeZone = recurrenceTZ

    let currentDueComps = TodoDateCoding.parseCivilDateComponents(record.value?["dueDateTime"], calendar: recCalendar)
    let startComps = rule.range.startDate.flatMap(TodoDateCoding.parseCivilDayString)
    let fallbackComps = recCalendar.dateComponents([.year, .month, .day], from: completedAt)
    let baseComps = currentDueComps ?? startComps ?? fallbackComps
    guard let baseDay = recCalendar.date(from: baseComps) else { return nil }

    let anchorDayOfMonth = rule.pattern.dayOfMonth ?? startComps?.day ?? baseComps.day ?? 1
    let anchorMonth = rule.pattern.month ?? startComps?.month ?? baseComps.month ?? 1

    // If numbered range only had 1 remaining occurrence (or <= 1), completing this occurrence ends the series.
    if rule.range.type == .numbered {
      let remaining = rule.range.numberOfOccurrences ?? 0
      if remaining <= 1 { return nil }
    }

    guard let nextDay = computeNextDay(baseDay: baseDay,
                                       pattern: rule.pattern,
                                       anchorDayOfMonth: anchorDayOfMonth,
                                       anchorMonth: anchorMonth,
                                       calendar: recCalendar) else { return nil }

    if rule.range.type == .endDate,
       let endRaw = rule.range.endDate,
       let endComps = TodoDateCoding.parseCivilDayString(endRaw),
       let endDay = recCalendar.date(from: endComps),
       recCalendar.startOfDay(for: nextDay) > recCalendar.startOfDay(for: endDay) {
      return nil
    }

    var updatedRule = rule
    if rule.pattern.type == .absoluteMonthly || rule.pattern.type == .absoluteYearly {
      updatedRule.pattern.dayOfMonth = anchorDayOfMonth
    }
    if rule.pattern.type == .absoluteYearly {
      updatedRule.pattern.month = anchorMonth
    }
    if rule.range.type == .numbered, let remaining = rule.range.numberOfOccurrences {
      updatedRule.range.numberOfOccurrences = max(1, remaining - 1)
    }
    let nextComps = recCalendar.dateComponents([.year, .month, .day], from: nextDay)
    let nextDayString = TodoDateCoding.civilDayString(
      year: nextComps.year ?? 1970,
      month: nextComps.month ?? 1,
      day: nextComps.day ?? 1
    )

    let dueDateValue = TodoJSON.object([
      "dateTime": .string("\(nextDayString)T00:00:00"),
      "timeZone": .string(recurrenceTZ.identifier),
    ])

    let (nextReminderDate, nextReminderValue) = computeNextReminder(
      record: record,
      baseDay: baseDay,
      nextDay: nextDay,
      recurrenceCalendar: recCalendar
    )

    var nextValue = record.value ?? [:]
    nextValue["status"] = .string("notStarted")
    nextValue["createdDateTime"] = .string(TodoDateCoding.isoString(from: completedAt))
    nextValue["dueDateTime"] = dueDateValue
    nextValue["recurrence"] = updatedRule.jsonValue
    nextValue.removeValue(forKey: "completedDateTime")
    nextValue.removeValue(forKey: "myDayDate")
    nextValue.removeValue(forKey: "myDayAddedAt")
    nextValue.removeValue(forKey: "attachments")

    if let nextReminderValue {
      nextValue["isReminderOn"] = .bool(true)
      nextValue["reminderDateTime"] = nextReminderValue
    } else {
      nextValue.removeValue(forKey: "isReminderOn")
      nextValue.removeValue(forKey: "reminderDateTime")
    }

    let resetChecklist = record.checklistItems.map { item -> TodoJSON in
      var copy = item
      copy.checked = false
      return copy.jsonValue
    }
    if !resetChecklist.isEmpty {
      nextValue["checklistItems"] = .array(resetChecklist)
    }

    let localDueDate = userCalendar.date(from: DateComponents(
      year: nextComps.year, month: nextComps.month, day: nextComps.day
    )) ?? nextDay

    return NextOccurrence(
      dueDate: localDueDate,
      dueDateValue: dueDateValue,
      reminderDate: nextReminderDate,
      reminderDateValue: nextReminderValue,
      updatedRecurrence: updatedRule,
      taskValue: nextValue
    )
  }

  private static func computeNextDay(baseDay: Date,
                                     pattern: TodoRecurrencePattern,
                                     anchorDayOfMonth: Int,
                                     anchorMonth: Int,
                                     calendar: Calendar) -> Date? {
    let interval = max(1, pattern.interval)
    let baseStart = calendar.startOfDay(for: baseDay)
    switch pattern.type {
    case .daily:
      return calendar.date(byAdding: .day, value: interval, to: baseStart)

    case .weekly:
      let selectedWeekdays = Set(pattern.daysOfWeek.map(\.calendarWeekday))
      let activeWeekdays: Set<Int>
      if selectedWeekdays.isEmpty {
        activeWeekdays = [calendar.component(.weekday, from: baseStart)]
      } else {
        activeWeekdays = selectedWeekdays
      }
      var weekCal = calendar
      weekCal.firstWeekday = pattern.firstDayOfWeek.calendarWeekday
      let baseWeekStart = startOfWeek(containing: baseStart, calendar: weekCal)

      // Search remaining days in the current week strictly after baseStart.
      for offset in 1...6 {
        guard let candidate = weekCal.date(byAdding: .day, value: offset, to: baseStart) else { continue }
        if startOfWeek(containing: candidate, calendar: weekCal) != baseWeekStart { break }
        if activeWeekdays.contains(weekCal.component(.weekday, from: candidate)) {
          return candidate
        }
      }

      // Otherwise advance by `interval` weeks and pick the earliest active weekday in that week.
      guard let targetWeekStart = weekCal.date(byAdding: .weekOfYear, value: interval, to: baseWeekStart) else { return nil }
      for offset in 0...6 {
        guard let candidate = weekCal.date(byAdding: .day, value: offset, to: targetWeekStart) else { continue }
        if activeWeekdays.contains(weekCal.component(.weekday, from: candidate)) {
          return candidate
        }
      }
      return nil

    case .absoluteMonthly:
      let baseComps = calendar.dateComponents([.year, .month], from: baseStart)
      let totalMonths = (baseComps.year ?? 1970) * 12 + ((baseComps.month ?? 1) - 1) + interval
      let targetYear = totalMonths / 12
      let targetMonth = (totalMonths % 12) + 1
      return clampedDate(year: targetYear, month: targetMonth, targetDay: anchorDayOfMonth, calendar: calendar)

    case .absoluteYearly:
      let baseYear = calendar.component(.year, from: baseStart)
      return clampedDate(year: baseYear + interval, month: anchorMonth, targetDay: anchorDayOfMonth, calendar: calendar)

    case .relativeMonthly, .relativeYearly:
      return nil
    }
  }

  private static func startOfWeek(containing date: Date, calendar: Calendar) -> Date {
    let dayStart = calendar.startOfDay(for: date)
    let weekday = calendar.component(.weekday, from: dayStart)
    let diff = (weekday - calendar.firstWeekday + 7) % 7
    return calendar.date(byAdding: .day, value: -diff, to: dayStart) ?? dayStart
  }

  private static func clampedDate(year: Int, month: Int, targetDay: Int, calendar: Calendar) -> Date? {
    var firstComps = DateComponents()
    firstComps.year = year
    firstComps.month = month
    firstComps.day = 1
    guard let firstOfMonth = calendar.date(from: firstComps),
          let range = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return nil }
    let clampedDay = min(max(1, targetDay), range.count)
    firstComps.day = clampedDay
    return calendar.date(from: firstComps)
  }

  private static func computeNextReminder(record: YunleTodoRecord,
                                          baseDay: Date,
                                          nextDay: Date,
                                          recurrenceCalendar: Calendar) -> (Date?, TodoJSON?) {
    guard record.isReminderOn, let oldReminder = record.reminderDate else { return (nil, nil) }
    let rawReminderTZ = record.value?["reminderDateTime"]?.fields?["timeZone"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitReminderTZ = rawReminderTZ.flatMap { raw -> TimeZone? in
      guard raw.caseInsensitiveCompare("UTC") != .orderedSame,
            raw.caseInsensitiveCompare("GMT") != .orderedSame,
            raw.caseInsensitiveCompare("Coordinated Universal Time") != .orderedSame else { return nil }
      return TodoDateCoding.timeZone(from: raw)
    }

    var wallCalendar = recurrenceCalendar
    if let explicitReminderTZ {
      wallCalendar.timeZone = explicitReminderTZ
    }

    let baseDayComps = recurrenceCalendar.dateComponents([.year, .month, .day], from: baseDay)
    let nextDayComps = recurrenceCalendar.dateComponents([.year, .month, .day], from: nextDay)
    guard let oldBaseWallDay = wallCalendar.date(from: baseDayComps),
          let nextBaseWallDay = wallCalendar.date(from: nextDayComps) else {
      return (nil, nil)
    }

    let oldReminderWallDay = wallCalendar.startOfDay(for: oldReminder)
    let dayOffset = wallCalendar.dateComponents([.day], from: oldBaseWallDay, to: oldReminderWallDay).day ?? 0
    guard let targetReminderDay = wallCalendar.date(byAdding: .day, value: dayOffset, to: nextBaseWallDay) else {
      return (nil, nil)
    }

    let timeComps = wallCalendar.dateComponents([.hour, .minute, .second], from: oldReminder)
    let resolved = wallCalendar.date(
      bySettingHour: timeComps.hour ?? 9,
      minute: timeComps.minute ?? 0,
      second: timeComps.second ?? 0,
      of: targetReminderDay,
      matchingPolicy: .nextTime,
      repeatedTimePolicy: .first
    )
    guard let resolved else { return (nil, nil) }
    var valueDict: [String: TodoJSON] = [
      "dateTime": .string(TodoDateCoding.isoString(from: resolved)),
      "timeZone": .string(wallCalendar.timeZone.identifier),
    ]
    if let rawReminderTZ, explicitReminderTZ == nil && wallCalendar.timeZone.identifier == "GMT" {
      valueDict["timeZone"] = .string(rawReminderTZ)
    }
    return (resolved, .object(valueDict))
  }
}
