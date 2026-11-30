import CryptoKit
import Foundation

// MARK: - Navigation, Filtering & Sorting

enum TodoScope: Hashable, Sendable {
  case myDay
  case important
  case planned
  case all
  case inbox
  case list(UUID)

  var storageKey: String {
    switch self {
    case .myDay: "myDay"
    case .important: "important"
    case .planned: "planned"
    case .all: "all"
    case .inbox: "inbox"
    case .list(let id): "list.\(id.uuidString.lowercased())"
    }
  }

  var isCrossList: Bool {
    switch self {
    case .myDay, .important, .planned, .all: true
    case .inbox, .list: false
    }
  }

  var targetListID: UUID? {
    if case .list(let id) = self { return id }
    return nil
  }
}

enum TodoSortField: String, Codable, CaseIterable, Sendable {
  case manualDefault
  case importance
  case dueDate
  case myDayAddedAt
  case title
  case createdDate

  var defaultOrder: TodoSortOrder {
    switch self {
    case .manualDefault, .dueDate, .title: .ascending
    case .importance, .myDayAddedAt, .createdDate: .descending
    }
  }

  var title: String {
    switch self {
    case .manualDefault: String(appLocalized: "默认顺序")
    case .importance: String(appLocalized: "重要性")
    case .dueDate: String(appLocalized: "截止日期")
    case .myDayAddedAt: String(appLocalized: "添加到我的一天")
    case .title: String(appLocalized: "标题")
    case .createdDate: String(appLocalized: "创建日期")
    }
  }
}

enum TodoSortOrder: String, Codable, Sendable {
  case ascending
  case descending

  var toggled: TodoSortOrder { self == .ascending ? .descending : .ascending }
}

struct TodoSortPreference: Codable, Equatable, Sendable {
  var field: TodoSortField
  var order: TodoSortOrder

  static let `default` = TodoSortPreference(field: .manualDefault, order: .ascending)
}

enum TodoPlannedBucket: Int, CaseIterable, Identifiable, Sendable {
  case overdue = 0
  case today
  case tomorrow
  case thisWeek
  case later

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .overdue: String(appLocalized: "已逾期")
    case .today: String(appLocalized: "今天")
    case .tomorrow: String(appLocalized: "明天")
    case .thisWeek: String(appLocalized: "本周")
    case .later: String(appLocalized: "稍后")
    }
  }
}

enum TodoPlannedFilter: String, CaseIterable, Sendable {
  case all
  case overdue
  case today
  case thisWeek

  var title: String {
    switch self {
    case .all: String(appLocalized: "全部计划内")
    case .overdue: String(appLocalized: "已逾期")
    case .today: String(appLocalized: "今天")
    case .thisWeek: String(appLocalized: "本周")
    }
  }
}

// MARK: - List Groups & Checklist

struct TodoListGroup: Codable, Equatable, Identifiable, Sendable {
  let id: String
  var name: String
  var order: Int
  var isExpanded: Bool
}

struct TodoChecklistItem: Identifiable, Equatable, Sendable {
  var id: String
  var raw: [String: TodoJSON]

  init(raw: [String: TodoJSON]) {
    let resolvedID = raw["id"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
    let id = (resolvedID?.isEmpty == false) ? resolvedID! : UUID().uuidString.lowercased()
    var normalized = raw
    normalized["id"] = .string(id)
    self.id = id
    self.raw = normalized
  }

  init(title: String, checked: Bool = false, now: Date = .now) {
    let id = UUID().uuidString.lowercased()
    self.id = id
    self.raw = [
      "id": .string(id),
      "displayName": .string(title),
      "isChecked": .bool(checked),
      "createdDateTime": .string(TodoDateCoding.isoString(from: now)),
    ]
  }

  var title: String {
    get { raw["displayName"]?.text ?? "" }
    set { raw["displayName"] = .string(newValue) }
  }

  var checked: Bool {
    get { raw["isChecked"] == .bool(true) }
    set { raw["isChecked"] = .bool(newValue) }
  }

  var createdDate: Date? {
    guard let text = raw["createdDateTime"]?.text else { return nil }
    return TodoDateCoding.parseISOInstant(text)
  }

  var jsonValue: TodoJSON { .object(raw) }
}

// MARK: - Recurrence Model

enum TodoRecurrencePatternType: String, Codable, Equatable, Sendable {
  case daily
  case weekly
  case absoluteMonthly
  case relativeMonthly
  case absoluteYearly
  case relativeYearly
}

enum TodoRecurrenceRangeType: String, Codable, Equatable, Sendable {
  case noEnd
  case endDate
  case numbered
}

enum TodoWeekday: String, Codable, CaseIterable, Equatable, Sendable {
  case sunday, monday, tuesday, wednesday, thursday, friday, saturday

  /// Calendar weekday index (1 = Sunday ... 7 = Saturday).
  var calendarWeekday: Int {
    switch self {
    case .sunday: 1
    case .monday: 2
    case .tuesday: 3
    case .wednesday: 4
    case .thursday: 5
    case .friday: 6
    case .saturday: 7
    }
  }

  init?(calendarWeekday: Int) {
    switch calendarWeekday {
    case 1: self = .sunday
    case 2: self = .monday
    case 3: self = .tuesday
    case 4: self = .wednesday
    case 5: self = .thursday
    case 6: self = .friday
    case 7: self = .saturday
    default: return nil
    }
  }

  var shortLabel: String {
    switch self {
    case .sunday: String(appLocalized: "周日")
    case .monday: String(appLocalized: "周一")
    case .tuesday: String(appLocalized: "周二")
    case .wednesday: String(appLocalized: "周三")
    case .thursday: String(appLocalized: "周四")
    case .friday: String(appLocalized: "周五")
    case .saturday: String(appLocalized: "周六")
    }
  }
}

struct TodoRecurrencePattern: Equatable, Sendable {
  var type: TodoRecurrencePatternType
  var interval: Int
  var daysOfWeek: [TodoWeekday]
  var firstDayOfWeek: TodoWeekday
  var dayOfMonth: Int?
  var month: Int?
  var extra: [String: TodoJSON]

  init(type: TodoRecurrencePatternType,
       interval: Int = 1,
       daysOfWeek: [TodoWeekday] = [],
       firstDayOfWeek: TodoWeekday = .monday,
       dayOfMonth: Int? = nil,
       month: Int? = nil,
       extra: [String: TodoJSON] = [:]) {
    self.type = type
    self.interval = interval
    self.daysOfWeek = daysOfWeek
    self.firstDayOfWeek = firstDayOfWeek
    self.dayOfMonth = dayOfMonth
    self.month = month
    self.extra = extra
  }

  init?(json: TodoJSON?) {
    guard let fields = json?.fields,
          let rawType = fields["type"]?.text,
          let type = TodoRecurrencePatternType(rawValue: rawType) else { return nil }
    self.type = type
    self.interval = fields["interval"]?.intValue ?? 1
    let days = (fields["daysOfWeek"]?.items ?? []).compactMap { $0.text.flatMap { TodoWeekday(rawValue: $0.lowercased()) } }
    self.daysOfWeek = days
    self.firstDayOfWeek = fields["firstDayOfWeek"]?.text.flatMap { TodoWeekday(rawValue: $0.lowercased()) } ?? .sunday
    self.dayOfMonth = fields["dayOfMonth"]?.intValue
    self.month = fields["month"]?.intValue
    var rest = fields
    for key in ["type", "interval", "daysOfWeek", "firstDayOfWeek", "dayOfMonth", "month"] {
      rest.removeValue(forKey: key)
    }
    self.extra = rest
  }

  var jsonValue: TodoJSON {
    var dict = extra
    dict["type"] = .string(type.rawValue)
    dict["interval"] = .number(Decimal(interval))
    if !daysOfWeek.isEmpty {
      dict["daysOfWeek"] = .array(daysOfWeek.map { .string($0.rawValue) })
    }
    if type == .weekly {
      dict["firstDayOfWeek"] = .string(firstDayOfWeek.rawValue)
    }
    if let dayOfMonth {
      dict["dayOfMonth"] = .number(Decimal(dayOfMonth))
    }
    if let month {
      dict["month"] = .number(Decimal(month))
    }
    return .object(dict)
  }
}

struct TodoRecurrenceRange: Equatable, Sendable {
  var type: TodoRecurrenceRangeType
  var startDate: String?
  var endDate: String?
  var numberOfOccurrences: Int?
  var recurrenceTimeZone: String?
  var extra: [String: TodoJSON]

  init(type: TodoRecurrenceRangeType = .noEnd,
       startDate: String? = nil,
       endDate: String? = nil,
       numberOfOccurrences: Int? = nil,
       recurrenceTimeZone: String? = nil,
       extra: [String: TodoJSON] = [:]) {
    self.type = type
    self.startDate = startDate
    self.endDate = endDate
    self.numberOfOccurrences = numberOfOccurrences
    self.recurrenceTimeZone = recurrenceTimeZone
    self.extra = extra
  }

  init?(json: TodoJSON?) {
    guard let fields = json?.fields,
          let rawType = fields["type"]?.text,
          let type = TodoRecurrenceRangeType(rawValue: rawType) else { return nil }
    self.type = type
    self.startDate = fields["startDate"]?.text
    self.endDate = fields["endDate"]?.text
    self.numberOfOccurrences = fields["numberOfOccurrences"]?.intValue
    self.recurrenceTimeZone = fields["recurrenceTimeZone"]?.text
    var rest = fields
    for key in ["type", "startDate", "endDate", "numberOfOccurrences", "recurrenceTimeZone"] {
      rest.removeValue(forKey: key)
    }
    self.extra = rest
  }

  var jsonValue: TodoJSON {
    var dict = extra
    dict["type"] = .string(type.rawValue)
    if let startDate { dict["startDate"] = .string(startDate) }
    if let endDate { dict["endDate"] = .string(endDate) }
    if let numberOfOccurrences { dict["numberOfOccurrences"] = .number(Decimal(numberOfOccurrences)) }
    if let recurrenceTimeZone { dict["recurrenceTimeZone"] = .string(recurrenceTimeZone) }
    return .object(dict)
  }
}

struct TodoRecurrenceRule: Equatable, Sendable {
  var pattern: TodoRecurrencePattern
  var range: TodoRecurrenceRange

  init(pattern: TodoRecurrencePattern, range: TodoRecurrenceRange = TodoRecurrenceRange()) {
    self.pattern = pattern
    self.range = range
  }

  init?(json: TodoJSON?) {
    guard let fields = json?.fields,
          let pattern = TodoRecurrencePattern(json: fields["pattern"]),
          let range = TodoRecurrenceRange(json: fields["range"]) else { return nil }
    self.pattern = pattern
    self.range = range
  }

  var jsonValue: TodoJSON {
    .object([
      "pattern": pattern.jsonValue,
      "range": range.jsonValue,
    ])
  }

  var resolvedTimeZone: TimeZone? {
    if let raw = range.recurrenceTimeZone, !raw.isEmpty {
      return TodoDateCoding.timeZone(from: raw)
    }
    return .current
  }

  var isSupported: Bool {
    guard pattern.interval >= 1, resolvedTimeZone != nil else { return false }
    switch pattern.type {
    case .daily, .absoluteMonthly, .absoluteYearly:
      if let month = pattern.month, !(1...12).contains(month) { return false }
      if let dom = pattern.dayOfMonth, !(1...31).contains(dom) { return false }
      return true
    case .weekly:
      return true
    case .relativeMonthly, .relativeYearly:
      return false
    }
  }

  var summaryText: String {
    switch pattern.type {
    case .daily:
      return pattern.interval == 1
        ? String(appLocalized: "每天")
        : String(format: String(appLocalized: "每 %lld 天"), pattern.interval)
    case .weekly:
      let weekdays: Set<TodoWeekday> = Set(pattern.daysOfWeek)
      let workdays: Set<TodoWeekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
      if pattern.interval == 1 && weekdays == workdays {
        return String(appLocalized: "工作日")
      }
      let dayNames = pattern.daysOfWeek.map(\.shortLabel).joined(separator: "、")
      if pattern.interval == 1 {
        return dayNames.isEmpty
          ? String(appLocalized: "每周")
          : String(format: String(appLocalized: "每周 %@"), dayNames)
      }
      return dayNames.isEmpty
        ? String(format: String(appLocalized: "每 %lld 周"), pattern.interval)
        : String(format: String(appLocalized: "每 %lld 周 %@"), pattern.interval, dayNames)
    case .absoluteMonthly:
      if pattern.interval == 1 {
        return String(appLocalized: "每月")
      }
      return String(format: String(appLocalized: "每 %lld 个月"), pattern.interval)
    case .absoluteYearly:
      return pattern.interval == 1
        ? String(appLocalized: "每年")
        : String(format: String(appLocalized: "每 %lld 年"), pattern.interval)
    case .relativeMonthly, .relativeYearly:
      return String(appLocalized: "自定义重复（暂不支持自动延续）")
    }
  }
}

// MARK: - Field Patch & Persistent Mutation Queue

enum TodoPatchValue: Codable, Equatable, Sendable {
  case set(TodoJSON)
  case remove

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .set(let json): try container.encode(json)
    case .remove: try container.encodeNil()
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .remove
    } else {
      self = .set(try container.decode(TodoJSON.self))
    }
  }
}

enum TodoOperationKind: Codable, Equatable, Sendable {
  case create([String: TodoJSON])
  case patch([String: TodoPatchValue])
  case delete

  func applying(to base: [String: TodoJSON]?) -> [String: TodoJSON]? {
    switch self {
    case .create(let fields):
      return fields
    case .patch(let patch):
      var merged = base ?? [:]
      for (key, change) in patch {
        switch change {
        case .set(let value): merged[key] = value
        case .remove: merged.removeValue(forKey: key)
        }
      }
      return merged
    case .delete:
      return nil
    }
  }
}

struct TodoQueuedMutation: Codable, Equatable, Sendable {
  let mutationId: UUID
  let recordID: UUID
  let kind: YunleTodoRecord.Kind
  let operation: TodoOperationKind
  var dependsOn: UUID?
  var frozenRequest: YunleTodoMutation?

  init(mutationId: UUID = UUID(),
       recordID: UUID,
       kind: YunleTodoRecord.Kind,
       operation: TodoOperationKind,
       dependsOn: UUID? = nil,
       frozenRequest: YunleTodoMutation? = nil) {
    self.mutationId = mutationId
    self.recordID = recordID
    self.kind = kind
    self.operation = operation
    self.dependsOn = dependsOn
    self.frozenRequest = frozenRequest
  }

  init(legacy: YunleTodoMutation) {
    self.mutationId = legacy.mutationId
    self.recordID = legacy.id
    self.kind = legacy.kind
    if let value = legacy.value {
      self.operation = legacy.version == 0 ? .create(value) : .patch(value.mapValues { .set($0) })
    } else {
      self.operation = .delete
    }
    self.dependsOn = nil
    self.frozenRequest = legacy
  }
}

// MARK: - Date Coding & HTML Sanitizer

enum TodoDateCoding {
  private static let windowsTimeZoneMap: [String: String] = [
    "UTC": "GMT",
    "Coordinated Universal Time": "GMT",
    "GMT Standard Time": "Europe/London",
    "Greenwich Standard Time": "Atlantic/Reykjavik",
    "W. Europe Standard Time": "Europe/Berlin",
    "Central Europe Standard Time": "Europe/Budapest",
    "Romance Standard Time": "Europe/Paris",
    "Central European Standard Time": "Europe/Warsaw",
    "E. Europe Standard Time": "Europe/Chisinau",
    "FLE Standard Time": "Europe/Kiev",
    "Russian Standard Time": "Europe/Moscow",
    "China Standard Time": "Asia/Shanghai",
    "Taipei Standard Time": "Asia/Taipei",
    "Tokyo Standard Time": "Asia/Tokyo",
    "Korea Standard Time": "Asia/Seoul",
    "Singapore Standard Time": "Asia/Singapore",
    "India Standard Time": "Asia/Kolkata",
    "AUS Eastern Standard Time": "Australia/Sydney",
    "Pacific Standard Time": "America/Los_Angeles",
    "Mountain Standard Time": "America/Denver",
    "Central Standard Time": "America/Chicago",
    "Eastern Standard Time": "America/New_York",
    "Atlantic Standard Time": "America/Halifax",
    "SA Eastern Standard Time": "America/Cayenne",
    "E. South America Standard Time": "America/Sao_Paulo",
    "New Zealand Standard Time": "Pacific/Auckland",
  ]

  static func timeZone(from identifier: String) -> TimeZone? {
    let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    if let direct = TimeZone(identifier: trimmed) { return direct }
    if let mapped = windowsTimeZoneMap[trimmed], let tz = TimeZone(identifier: mapped) { return tz }
    return nil
  }

  static func isoString(from date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }

  static func civilDayString(year: Int, month: Int, day: Int) -> String {
    String(format: "%04d-%02d-%02d", year, month, day)
  }

  static func localDayString(for date: Date, calendar: Calendar = .current) -> String {
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    return civilDayString(year: comps.year ?? 1970, month: comps.month ?? 1, day: comps.day ?? 1)
  }

  static func parseCivilDayString(_ string: String) -> DateComponents? {
    let prefix = String(string.prefix(10))
    let parts = prefix.split(separator: "-")
    guard parts.count == 3,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
          (1...12).contains(month), (1...31).contains(day) else { return nil }
    return DateComponents(year: year, month: month, day: day)
  }

  static func parseISOInstant(_ string: String, timeZoneHint: String? = nil) -> Date? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = fractional.date(from: trimmed) { return d }

    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    if let d = standard.date(from: trimmed) { return d }

    // Handle Microsoft Graph naive dateTime + timeZone (e.g. "2026-11-30T09:00:00.0000000" + "China Standard Time")
    let stripped = trimmed.replacingOccurrences(of: #"\.\d+$"#, with: "", options: .regularExpression)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.timeZone = timeZoneHint.flatMap { timeZone(from: $0) } ?? TimeZone(secondsFromGMT: 0)
    for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
      df.dateFormat = format
      if let d = df.date(from: stripped) { return d }
    }
    return nil
  }

  static func parseDateTime(_ object: TodoJSON?) -> Date? {
    guard let fields = object?.fields, let raw = fields["dateTime"]?.text else { return nil }
    return parseISOInstant(raw, timeZoneHint: fields["timeZone"]?.text)
  }

  static func parseCivilDateComponents(_ object: TodoJSON?, calendar: Calendar = .current) -> DateComponents? {
    guard let fields = object?.fields, let raw = fields["dateTime"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else { return nil }
    let tzHint = fields["timeZone"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hasExplicitOffset = raw.hasSuffix("Z") || raw.range(of: #"[+-]\d{2}:?\d{2}$"#, options: .regularExpression) != nil
    let timePart = raw.split(separator: "T").dropFirst().first.map(String.init) ?? ""
    let timeCore = timePart
      .replacingOccurrences(of: #"Z$|[+-]\d{2}:?\d{2}$"#, with: "", options: .regularExpression)
    let isMidnightLiteral = timeCore.isEmpty || timeCore.hasPrefix("00:00:00")
    let isUTCOffset = raw.hasSuffix("Z") || raw.hasSuffix("+00:00") || raw.hasSuffix("+0000") || tzHint.caseInsensitiveCompare("UTC") == .orderedSame
    if isMidnightLiteral && (!hasExplicitOffset || isUTCOffset), let parsed = parseCivilDayString(raw) {
      return parsed
    }
    if let instant = parseISOInstant(raw, timeZoneHint: fields["timeZone"]?.text) {
      return calendar.dateComponents([.year, .month, .day], from: instant)
    }
    return parseCivilDayString(raw)
  }

  static func makeDueDateTimeValue(from date: Date, calendar: Calendar = .current) -> TodoJSON {
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    let y = comps.year ?? 1970
    let m = comps.month ?? 1
    let d = comps.day ?? 1
    return .object([
      "dateTime": .string(String(format: "%04d-%02d-%02dT00:00:00", y, m, d)),
      "timeZone": .string(calendar.timeZone.identifier),
    ])
  }

  static func makeReminderDateTimeValue(from date: Date) -> TodoJSON {
    .object([
      "dateTime": .string(isoString(from: date)),
      "timeZone": .string("UTC"),
    ])
  }

  static func plannedBucket(for dueDay: Date, now: Date = .now, calendar: Calendar = .current) -> TodoPlannedBucket {
    let todayStart = calendar.startOfDay(for: now)
    let dueStart = calendar.startOfDay(for: dueDay)
    if dueStart < todayStart { return .overdue }
    guard let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart),
          let dayAfterTomorrow = calendar.date(byAdding: .day, value: 2, to: todayStart) else {
      return .later
    }
    if dueStart < tomorrowStart { return .today }
    if dueStart < dayAfterTomorrow { return .tomorrow }
    let weekEnd = calendar.dateInterval(of: .weekOfYear, for: todayStart)?.end
      ?? calendar.date(byAdding: .day, value: 7, to: todayStart)
      ?? dayAfterTomorrow
    if dueStart < weekEnd { return .thisWeek }
    return .later
  }

  static func formatDueDate(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = NativeLocalization.locale) -> String {
    let todayStart = calendar.startOfDay(for: now)
    let dueStart = calendar.startOfDay(for: date)
    let diffDays = calendar.dateComponents([.day], from: todayStart, to: dueStart).day ?? 0
    if diffDays == 0 { return String(appLocalized: "今天") }
    if diffDays == 1 { return String(appLocalized: "明天") }
    if diffDays == -1 { return String(appLocalized: "昨天") }
    let sameYear = calendar.component(.year, from: todayStart) == calendar.component(.year, from: dueStart)
    let style: Date.FormatStyle = sameYear
      ? Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale).year(.omitted)
      : Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale)
    return dueStart.formatted(style)
  }

  static func formatDateTime(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = NativeLocalization.locale) -> String {
    let todayStart = calendar.startOfDay(for: now)
    let targetStart = calendar.startOfDay(for: date)
    let diffDays = calendar.dateComponents([.day], from: todayStart, to: targetStart).day ?? 0
    let timeText = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    if diffDays == 0 {
      return String(format: String(appLocalized: "今天 %@"), timeText)
    }
    if diffDays == 1 {
      return String(format: String(appLocalized: "明天 %@"), timeText)
    }
    let dateText = formatDueDate(date, now: now, calendar: calendar, locale: locale)
    return "\(dateText) \(timeText)"
  }

  static func formatCreatedDate(_ date: Date, locale: Locale = NativeLocalization.locale) -> String {
    date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
  }
}

enum TodoHTMLSanitizer {
  static func plainText(from raw: String) -> String {
    raw.replacingOccurrences(of: #"(?is)<(script|style)\b[^>]*>.*?</\1\s*>"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: #"(?i)</?(p|div|br|li|tr)[^>]*>"#, with: "\n", options: .regularExpression)
      .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: "&nbsp;", with: " ")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&#39;", with: "'")
      .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// MARK: - TodoJSON & YunleTodoRecord Extensions

extension TodoJSON {
  var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
  var intValue: Int? {
    if case .number(let decimal) = self {
      return NSDecimalNumber(decimal: decimal).intValue
    }
    return nil
  }
}

extension YunleTodoRecord {
  var checklistItems: [TodoChecklistItem] {
    (value?["checklistItems"]?.items ?? []).compactMap { item in
      guard let fields = item.fields else { return nil }
      return TodoChecklistItem(raw: fields)
    }
  }

  var checklistProgress: (done: Int, total: Int)? {
    let items = checklistItems
    guard !items.isEmpty else { return nil }
    return (items.filter(\.checked).count, items.count)
  }

  func dueDate(calendar: Calendar = .current) -> Date? {
    guard let comps = TodoDateCoding.parseCivilDateComponents(value?["dueDateTime"], calendar: calendar) else { return nil }
    return calendar.date(from: comps)
  }

  func isOverdue(now: Date = .now, calendar: Calendar = .current) -> Bool {
    guard !completed, let due = dueDate(calendar: calendar) else { return false }
    return calendar.startOfDay(for: due) < calendar.startOfDay(for: now)
  }

  var isReminderOn: Bool { value?["isReminderOn"]?.boolValue == true }

  var reminderDate: Date? {
    guard isReminderOn else { return nil }
    return TodoDateCoding.parseDateTime(value?["reminderDateTime"])
  }

  var reminderISO: String? {
    value?["reminderDateTime"]?.fields?["dateTime"]?.text
  }

  /// Canonical UTC instant identifier for reminder occurrence matching across timezone edits.
  var reminderOccurrenceISO: String? {
    reminderDate.map { TodoDateCoding.isoString(from: $0) }
  }

  /// Deterministic UUID derived from parent task + civil occurrence key so two devices converging on
  /// the same recurring occurrence do not allocate duplicate successor records.
  static func deterministicSuccessorID(taskID: UUID, occurrenceKey: String) -> UUID {
    let payload = Data("augma.todo.recurrence.v1|\(taskID.uuidString.lowercased())|\(occurrenceKey)".utf8)
    var bytes = Array(SHA256.hash(data: payload).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x80
    bytes[8] = (bytes[8] & 0x0f) | 0xa0
    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    ))
  }

  var hasRawRecurrence: Bool { value?["recurrence"]?.fields != nil }

  var recurrenceRule: TodoRecurrenceRule? { TodoRecurrenceRule(json: value?["recurrence"]) }

  var myDayDate: String? { value?["myDayDate"]?.text }

  var myDayAddedAt: Date? {
    guard let text = value?["myDayAddedAt"]?.text else { return nil }
    return TodoDateCoding.parseISOInstant(text)
  }

  func isInMyDay(on now: Date = .now, calendar: Calendar = .current) -> Bool {
    myDayDate == TodoDateCoding.localDayString(for: now, calendar: calendar)
  }

  var createdDate: Date? {
    guard let text = value?["createdDateTime"]?.text else { return nil }
    return TodoDateCoding.parseISOInstant(text)
  }

  var completedDate: Date? {
    TodoDateCoding.parseDateTime(value?["completedDateTime"])
  }

  var plainBody: String? {
    guard let body, !body.isEmpty else { return nil }
    let text = bodyIsHTML ? TodoHTMLSanitizer.plainText(from: body) : body
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  var listGroupInfo: (id: String, name: String)? {
    guard kind == .list,
          let group = value?["group"]?.fields,
          let id = group["id"]?.text, !id.isEmpty,
          let name = group["name"]?.text, !name.isEmpty else { return nil }
    return (id, name)
  }
}

// MARK: - Search & Deterministic Sorting

struct TodoSearchMatch: Sendable {
  let matched: Bool
  let hint: String?
}

enum TodoSearchEngine {
  static func match(record: YunleTodoRecord,
                    query: String,
                    listTitle: String?,
                    attachmentNames: [String]) -> TodoSearchMatch {
    let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return TodoSearchMatch(matched: true, hint: nil) }
    if record.title.localizedStandardContains(clean) {
      return TodoSearchMatch(matched: true, hint: nil)
    }
    if let step = record.checklistItems.first(where: { $0.title.localizedStandardContains(clean) }) {
      return TodoSearchMatch(
        matched: true,
        hint: String(format: String(appLocalized: "子步骤：%@"), step.title)
      )
    }
    if let plain = record.plainBody, plain.localizedStandardContains(clean) {
      return TodoSearchMatch(matched: true, hint: String(appLocalized: "匹配备注"))
    }
    if let listTitle, listTitle.localizedStandardContains(clean) {
      return TodoSearchMatch(matched: true, hint: String(format: String(appLocalized: "清单：%@"), listTitle))
    }
    if let file = attachmentNames.first(where: { $0.localizedStandardContains(clean) }) {
      return TodoSearchMatch(matched: true, hint: String(format: String(appLocalized: "附件：%@"), file))
    }
    return TodoSearchMatch(matched: false, hint: nil)
  }
}

enum TodoSortEngine {
  static func sort(_ tasks: [YunleTodoRecord],
                   by preference: TodoSortPreference,
                   calendar: Calendar = .current) -> [YunleTodoRecord] {
    tasks.sorted { lhs, rhs in
      let primary = comparePrimary(lhs, rhs, by: preference, calendar: calendar)
      if primary != .orderedSame {
        return primary == .orderedAscending
      }
      return tieBreak(lhs, rhs)
    }
  }

  private static func comparePrimary(_ lhs: YunleTodoRecord,
                                     _ rhs: YunleTodoRecord,
                                     by preference: TodoSortPreference,
                                     calendar: Calendar) -> ComparisonResult {
    let ascending = preference.order == .ascending
    switch preference.field {
    case .manualDefault:
      return .orderedSame
    case .importance:
      if lhs.important != rhs.important {
        let result: ComparisonResult = lhs.important ? .orderedDescending : .orderedAscending
        return ascending ? result : invert(result)
      }
      return .orderedSame
    case .dueDate:
      return compareOptionalDates(lhs.dueDate(calendar: calendar), rhs.dueDate(calendar: calendar), ascending: ascending)
    case .myDayAddedAt:
      return compareOptionalDates(lhs.myDayAddedAt, rhs.myDayAddedAt, ascending: ascending)
    case .title:
      let raw = lhs.title.localizedStandardCompare(rhs.title)
      return ascending ? raw : invert(raw)
    case .createdDate:
      return compareOptionalDates(lhs.createdDate, rhs.createdDate, ascending: ascending)
    }
  }

  private static func compareOptionalDates(_ lhs: Date?, _ rhs: Date?, ascending: Bool) -> ComparisonResult {
    switch (lhs, rhs) {
    case (nil, nil): return .orderedSame
    case (nil, .some): return .orderedDescending // Missing values always sort to bottom.
    case (.some, nil): return .orderedAscending
    case (.some(let l), .some(let r)):
      if l == r { return .orderedSame }
      let raw: ComparisonResult = l < r ? .orderedAscending : .orderedDescending
      return ascending ? raw : invert(raw)
    }
  }

  private static func invert(_ result: ComparisonResult) -> ComparisonResult {
    switch result {
    case .orderedAscending: .orderedDescending
    case .orderedDescending: .orderedAscending
    case .orderedSame: .orderedSame
    }
  }

  private static func tieBreak(_ lhs: YunleTodoRecord, _ rhs: YunleTodoRecord) -> Bool {
    switch (lhs.createdDate, rhs.createdDate) {
    case (.some(let l), .some(let r)) where l != r:
      return l > r
    case (.some, nil):
      return true
    case (nil, .some):
      return false
    default:
      let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
      if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
      return lhs.id.uuidString < rhs.id.uuidString
    }
  }
}
