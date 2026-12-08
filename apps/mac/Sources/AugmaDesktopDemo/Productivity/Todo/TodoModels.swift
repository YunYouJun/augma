import CryptoKit
import Foundation
import SwiftUI
import Synchronization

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

  var groupJSON: TodoJSON {
    .object([
      "id": .string(id),
      "name": .string(name),
    ])
  }
}

struct TodoGroupConfiguration: Codable, Equatable, Sendable {
  static let currentVersion = 1
  static let currentFormat = "augma/todo-group-config"

  struct ListEntry: Codable, Equatable, Sendable {
    var id: String?
    var title: String
    var colorKey: String?
    var iconKey: String?

    init(id: String? = nil, title: String, colorKey: String? = nil, iconKey: String? = nil) {
      self.id = id
      self.title = title
      self.colorKey = colorKey
      self.iconKey = iconKey
    }

    private enum CodingKeys: String, CodingKey {
      case id, title, colorKey, iconKey
    }

    init(from decoder: Decoder) throws {
      if let single = try? decoder.singleValueContainer(),
         let rawTitle = try? single.decode(String.self) {
        let clean = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
          throw DecodingError.dataCorruptedError(in: single, debugDescription: "List title must not be empty")
        }
        self.id = nil
        self.title = clean
        self.colorKey = nil
        self.iconKey = nil
        return
      }
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.id = try container.decodeIfPresent(String.self, forKey: .id)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let rawTitle = try container.decode(String.self, forKey: .title)
      let clean = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else {
        throw DecodingError.dataCorruptedError(forKey: .title, in: container, debugDescription: "List title must not be empty")
      }
      self.title = clean
      self.colorKey = try container.decodeIfPresent(String.self, forKey: .colorKey)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      self.iconKey = try container.decodeIfPresent(String.self, forKey: .iconKey)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      if let id, !id.isEmpty { try container.encode(id, forKey: .id) }
      try container.encode(title, forKey: .title)
      if let colorKey, !colorKey.isEmpty { try container.encode(colorKey, forKey: .colorKey) }
      if let iconKey, !iconKey.isEmpty { try container.encode(iconKey, forKey: .iconKey) }
    }
  }

  struct GroupEntry: Codable, Equatable, Sendable {
    var id: String?
    var name: String
    var lists: [ListEntry]

    init(id: String? = nil, name: String, lists: [ListEntry] = []) {
      self.id = id
      self.name = name
      self.lists = lists
    }

    private enum CodingKeys: String, CodingKey {
      case id, name, lists
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.id = try container.decodeIfPresent(String.self, forKey: .id)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let rawName = try container.decode(String.self, forKey: .name)
      let clean = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else {
        throw DecodingError.dataCorruptedError(forKey: .name, in: container, debugDescription: "Group name must not be empty")
      }
      self.name = clean
      self.lists = try container.decodeIfPresent([ListEntry].self, forKey: .lists) ?? []
    }
  }

  enum ConfigError: LocalizedError {
    case invalidJSON
    case unsupportedVersion
    case unsupportedFormat

    var errorDescription: String? {
      switch self {
      case .invalidJSON: String(appLocalized: "无法解析分组配置 JSON。")
      case .unsupportedVersion: String(appLocalized: "不支持的分组配置版本。")
      case .unsupportedFormat: String(appLocalized: "不支持的分组配置格式。")
      }
    }
  }

  var version: Int
  var format: String
  var exportedAt: String?
  var groups: [GroupEntry]
  var ungrouped: [ListEntry]

  init(version: Int = currentVersion,
       format: String = currentFormat,
       exportedAt: String? = nil,
       groups: [GroupEntry] = [],
       ungrouped: [ListEntry] = []) {
    self.version = version
    self.format = format
    self.exportedAt = exportedAt
    self.groups = groups
    self.ungrouped = ungrouped
  }

  private enum CodingKeys: String, CodingKey {
    case version, format, exportedAt, groups, ungrouped
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
    self.format = try container.decodeIfPresent(String.self, forKey: .format) ?? Self.currentFormat
    self.exportedAt = try container.decodeIfPresent(String.self, forKey: .exportedAt)
    self.groups = try container.decodeIfPresent([GroupEntry].self, forKey: .groups) ?? []
    self.ungrouped = try container.decodeIfPresent([ListEntry].self, forKey: .ungrouped) ?? []
  }

  static func decode(from data: Data) throws -> TodoGroupConfiguration {
    guard !data.isEmpty else { throw ConfigError.invalidJSON }
    let config: TodoGroupConfiguration
    do {
      config = try JSONDecoder().decode(TodoGroupConfiguration.self, from: data)
    } catch {
      throw ConfigError.invalidJSON
    }
    guard config.version == currentVersion else { throw ConfigError.unsupportedVersion }
    guard config.format == currentFormat else { throw ConfigError.unsupportedFormat }
    return config
  }

  func encodedPrettyJSON() throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(self), as: UTF8.self)
  }
}

struct TodoGroupConfigPlan: Equatable, Sendable {
  struct GroupSummary: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let isNew: Bool
    let matchedListTitles: [String]
    let missingListTitles: [String]
  }

  let newGroupCount: Int
  let matchedListCount: Int
  let movedListCount: Int
  let updatedListCount: Int
  let hasOrderChange: Bool
  let missingListTitles: [String]
  let groupSummaries: [GroupSummary]
  let ungroupedMatchedTitles: [String]

  var hasChanges: Bool { newGroupCount > 0 || updatedListCount > 0 || hasOrderChange }
}

struct TodoGroupConfigApplyResult: Equatable, Sendable {
  let createdGroups: Int
  let createdLists: Int
  let updatedLists: Int
  let skippedMissingLists: Int
}

enum TodoDragPayload: Equatable, Sendable {
  case task(UUID)
  case list(UUID)
  case group(String)

  private static let taskPrefix = "augma-todo-task:"
  private static let listPrefix = "augma-todo-list:"
  private static let groupPrefix = "augma-todo-group:"

  var encoded: String {
    switch self {
    case .task(let id): Self.taskPrefix + id.uuidString.lowercased()
    case .list(let id): Self.listPrefix + id.uuidString.lowercased()
    case .group(let id): Self.groupPrefix + id
    }
  }

  init?(encoded: String) {
    if encoded.hasPrefix(Self.taskPrefix) {
      let rawID = String(encoded.dropFirst(Self.taskPrefix.count))
      guard let id = UUID(uuidString: rawID) else { return nil }
      self = .task(id)
    } else if encoded.hasPrefix(Self.listPrefix) {
      let rawID = String(encoded.dropFirst(Self.listPrefix.count))
      guard let id = UUID(uuidString: rawID) else { return nil }
      self = .list(id)
    } else if encoded.hasPrefix(Self.groupPrefix) {
      let groupID = String(encoded.dropFirst(Self.groupPrefix.count))
      guard !groupID.isEmpty else { return nil }
      self = .group(groupID)
    } else {
      return nil
    }
  }

  static func decode(_ raw: String, records: [UUID: YunleTodoRecord]) -> TodoDragPayload? {
    if let parsed = TodoDragPayload(encoded: raw) {
      return parsed
    }
    guard let id = UUID(uuidString: raw), let kind = records[id]?.kind else { return nil }
    switch kind {
    case .task: return .task(id)
    case .list: return .list(id)
    }
  }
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

  private static let naiveDateFormatter = Mutex<DateFormatter>(makeNaiveDateFormatter())

  private static func makeNaiveDateFormatter() -> DateFormatter {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.calendar = Calendar(identifier: .gregorian)
    df.isLenient = false
    df.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return df
  }

  static func isoString(from date: Date) -> String {
    let totalMillis = Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    let sec = totalMillis >= 0 ? totalMillis / 1000 : (totalMillis - 999) / 1000
    let ms = Int(totalMillis - sec * 1000)
    let days = sec >= 0 ? Int(sec / 86400) : Int((sec - 86399) / 86400)
    let secOfDay = Int(sec - Int64(days) * 86400)
    let (year, month, day) = civilFromDays(days)
    let hour = secOfDay / 3600
    let minute = (secOfDay % 3600) / 60
    let second = secOfDay % 60
    return String(
      format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
      year, month, day, hour, minute, second, ms
    )
  }

  static func civilDayString(year: Int, month: Int, day: Int) -> String {
    String(format: "%04d-%02d-%02d", year, month, day)
  }

  static func localDayString(for date: Date, calendar: Calendar = .current) -> String {
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    return civilDayString(year: comps.year ?? 1970, month: comps.month ?? 1, day: comps.day ?? 1)
  }

  static func parseCivilDayString(_ string: String) -> DateComponents? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    let bytes = Array(trimmed.utf8)
    if bytes.count >= 10,
       let year = parseDigits(bytes, start: 0, count: 4),
       bytes[4] == 0x2D,
       let month = parseDigits(bytes, start: 5, count: 2),
       bytes[7] == 0x2D,
       let day = parseDigits(bytes, start: 8, count: 2),
       (1...12).contains(month),
       (1...31).contains(day) {
      return DateComponents(year: year, month: month, day: day)
    }

    let prefix = String(trimmed.prefix(10))
    let parts = prefix.split(separator: "-")
    guard parts.count == 3,
          let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
          (1...12).contains(month), (1...31).contains(day) else { return nil }
    return DateComponents(year: year, month: month, day: day)
  }

  /// Reproduces the exact pre-optimization `ISO8601DateFormatter` + `DateFormatter` fallback key
  /// so already-delivered user notifications remain actionable across upgrades.
  static func legacyReminderOccurrenceISO(from object: TodoJSON?) -> String? {
    guard let fields = object?.fields,
          let trimmed = fields["dateTime"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
      return nil
    }
    let timeZoneHint = fields["timeZone"]?.text

    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    fractional.timeZone = TimeZone(secondsFromGMT: 0)
    if let d = fractional.date(from: trimmed) {
      return fractional.string(from: d)
    }

    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    if let d = standard.date(from: trimmed) {
      return fractional.string(from: d)
    }

    let stripped = trimmed.replacingOccurrences(of: #"\.\d+$"#, with: "", options: .regularExpression)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.timeZone = timeZoneHint.flatMap { timeZone(from: $0) } ?? TimeZone(secondsFromGMT: 0)
    for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
      df.dateFormat = format
      if let d = df.date(from: stripped) {
        return fractional.string(from: d)
      }
    }
    return nil
  }

  static func parseISOInstant(_ string: String, timeZoneHint: String? = nil) -> Date? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let fast = parseFastISOInstant(trimmed, timeZoneHint: timeZoneHint) {
      return fast
    }
    return parseLegacyISOInstant(trimmed, timeZoneHint: timeZoneHint)
  }

  private static func parseLegacyISOInstant(_ trimmed: String, timeZoneHint: String? = nil) -> Date? {
    let stripped = trimmed.replacingOccurrences(
      of: #"(?<=\d)\.\d+(?=$|[Zz]|[+-]\d)"#,
      with: "",
      options: .regularExpression
    )
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    var gregorian = Calendar(identifier: .gregorian)
    let tz = timeZoneHint.flatMap { timeZone(from: $0) } ?? TimeZone(secondsFromGMT: 0)!
    gregorian.timeZone = tz
    df.calendar = gregorian
    df.timeZone = tz
    df.isLenient = false
    for format in [
      "yyyy-M-d'T'H:m:ssXXXXX",
      "yyyy-M-d'T'H:mXXXXX",
      "yyyy-M-d'T'H:m:ssZ",
      "yyyy-M-d'T'H:mZ",
      "yyyy-M-d'T'H:m:ss",
      "yyyy-M-d'T'H:m",
      "yyyy-M-d",
    ] {
      df.dateFormat = format
      if let d = df.date(from: stripped) {
        return d
      }
    }
    return nil
  }

  private static func parseFastISOInstant(_ trimmed: String, timeZoneHint: String? = nil) -> Date? {
    let bytes = Array(trimmed.utf8)
    let count = bytes.count
    guard count >= 10,
          let year = parseDigits(bytes, start: 0, count: 4),
          bytes[4] == 0x2D,
          let month = parseDigits(bytes, start: 5, count: 2),
          bytes[7] == 0x2D,
          let day = parseDigits(bytes, start: 8, count: 2),
          (1...12).contains(month),
          (1...daysInMonth(year: year, month: month)).contains(day) else {
      return nil
    }

    var idx = 10
    var hour = 0
    var minute = 0
    var second = 0
    var frac = 0.0
    var explicitOffsetSeconds: Int?

    if idx < count {
      let sep = bytes[idx]
      guard sep == 0x54 || sep == 0x74 || sep == 0x20 else { return nil } // 'T', 't', ' '
      idx += 1
      guard idx + 5 <= count,
            let h = parseDigits(bytes, start: idx, count: 2),
            bytes[idx + 2] == 0x3A, // ':'
            let m = parseDigits(bytes, start: idx + 3, count: 2),
            (0...24).contains(h),
            (0...59).contains(m) else {
        return nil
      }
      hour = h
      minute = m
      idx += 5

      if idx < count && bytes[idx] == 0x3A {
        idx += 1
        guard idx + 2 <= count,
              let s = parseDigits(bytes, start: idx, count: 2),
              (0...59).contains(s) else {
          return nil
        }
        second = s
        idx += 2

        if idx < count && bytes[idx] == 0x2E { // '.'
          idx += 1
          var digitsParsed = 0
          var scale = 0.1
          while idx < count, isASCIIDigit(bytes[idx]) {
            if digitsParsed < 9 {
              frac += Double(bytes[idx] - 0x30) * scale
              scale *= 0.1
            }
            digitsParsed += 1
            idx += 1
          }
          guard digitsParsed > 0 else { return nil }
        }
      }

      if hour == 24 && (minute != 0 || second != 0 || frac != 0) {
        return nil
      }

      if idx < count {
        let tzChar = bytes[idx]
        if tzChar == 0x5A || tzChar == 0x7A { // 'Z' / 'z'
          explicitOffsetSeconds = 0
          idx += 1
        } else if tzChar == 0x2B || tzChar == 0x2D { // '+' / '-'
          let sign = tzChar == 0x2B ? 1 : -1
          idx += 1
          guard idx + 2 <= count,
                let oh = parseDigits(bytes, start: idx, count: 2),
                (0...23).contains(oh) else {
            return nil
          }
          idx += 2
          var om = 0
          if idx < count {
            if bytes[idx] == 0x3A {
              idx += 1
            }
            guard idx + 2 <= count,
                  let parsedMinute = parseDigits(bytes, start: idx, count: 2),
                  (0...59).contains(parsedMinute) else {
              return nil
            }
            om = parsedMinute
            idx += 2
          }
          explicitOffsetSeconds = sign * (oh * 3600 + om * 60)
        }
      }
    }

    guard idx == count else { return nil }

    if let offset = explicitOffsetSeconds {
      let days = daysFromCivil(year: year, month: month, day: day)
      let secOfDay = hour * 3600 + minute * 60 + second
      return Date(timeIntervalSince1970: Double(days) * 86400.0 + Double(secOfDay - offset) + frac)
    }

    let resolvedTZ = timeZoneHint.flatMap { timeZone(from: $0) }
    if let resolvedTZ, !isFixedUTCTimeZone(resolvedTZ) {
      let formatted = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", year, month, day, hour, minute, second)
      let parsed: Date? = naiveDateFormatter.withLock { df in
        df.timeZone = resolvedTZ
        return df.date(from: formatted)
      }
      return parsed?.addingTimeInterval(frac)
    }

    let days = daysFromCivil(year: year, month: month, day: day)
    let secOfDay = hour * 3600 + minute * 60 + second
    return Date(timeIntervalSince1970: Double(days) * 86400.0 + Double(secOfDay) + frac)
  }

  static func parseDateTime(_ object: TodoJSON?) -> Date? {
    guard let fields = object?.fields, let raw = fields["dateTime"]?.text else { return nil }
    return parseISOInstant(raw, timeZoneHint: fields["timeZone"]?.text)
  }

  static func parseCivilDateComponents(_ object: TodoJSON?, calendar: Calendar = .current) -> DateComponents? {
    guard let fields = object?.fields, let raw = fields["dateTime"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else { return nil }
    let tzHint = fields["timeZone"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let offsetBytes = trailingOffsetLength(in: raw)
    let hasExplicitOffset = offsetBytes > 0
    let timeCore = extractTimeCore(from: raw, trailingOffsetBytes: offsetBytes)
    let isMidnightLiteral = timeCore.isEmpty || timeCore.hasPrefix("00:00:00")
    let isUTCOffset = raw.hasSuffix("Z") || raw.hasSuffix("z") || raw.hasSuffix("+00:00") || raw.hasSuffix("+0000") || tzHint.caseInsensitiveCompare("UTC") == .orderedSame
    if isMidnightLiteral && (!hasExplicitOffset || isUTCOffset), let parsed = parseCivilDayString(raw) {
      return parsed
    }
    if let instant = parseISOInstant(raw, timeZoneHint: fields["timeZone"]?.text) {
      return calendar.dateComponents([.year, .month, .day], from: instant)
    }
    return parseCivilDayString(raw)
  }

  private static func isASCIIDigit(_ byte: UInt8) -> Bool {
    byte >= 0x30 && byte <= 0x39
  }

  private static func parseDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
    guard start >= 0, start + count <= bytes.count else { return nil }
    var value = 0
    for i in start..<(start + count) {
      let b = bytes[i]
      guard isASCIIDigit(b) else { return nil }
      value = value * 10 + Int(b - 0x30)
    }
    return value
  }

  private static func isLeapYear(_ year: Int) -> Bool {
    year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
  }

  private static func daysInMonth(year: Int, month: Int) -> Int {
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: 31
    case 4, 6, 9, 11: 30
    case 2: isLeapYear(year) ? 29 : 28
    default: 0
    }
  }

  private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
    let yAdj = year - (month <= 2 ? 1 : 0)
    let era = (yAdj >= 0 ? yAdj : yAdj - 399) / 400
    let yoe = yAdj - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
  }

  private static func civilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
    let z = days + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp + (mp < 10 ? 3 : -9)
    return (y + (m <= 2 ? 1 : 0), m, d)
  }

  private static func isFixedUTCTimeZone(_ tz: TimeZone) -> Bool {
    switch tz.identifier {
    case "GMT", "UTC", "Etc/UTC", "Etc/GMT": true
    default: false
    }
  }

  private static func trailingOffsetLength(in raw: String) -> Int {
    let bytes = Array(raw.utf8)
    let n = bytes.count
    if n >= 1, bytes[n - 1] == 0x5A || bytes[n - 1] == 0x7A {
      return 1
    }
    if n >= 6 {
      let sign = bytes[n - 6]
      if (sign == 0x2B || sign == 0x2D),
         isASCIIDigit(bytes[n - 5]), isASCIIDigit(bytes[n - 4]),
         bytes[n - 3] == 0x3A,
         isASCIIDigit(bytes[n - 2]), isASCIIDigit(bytes[n - 1]) {
        return 6
      }
    }
    if n >= 5 {
      let sign = bytes[n - 5]
      if (sign == 0x2B || sign == 0x2D),
         isASCIIDigit(bytes[n - 4]), isASCIIDigit(bytes[n - 3]),
         isASCIIDigit(bytes[n - 2]), isASCIIDigit(bytes[n - 1]) {
        return 5
      }
    }
    return 0
  }

  private static func extractTimeCore(from raw: String, trailingOffsetBytes: Int) -> Substring {
    guard let tIndex = raw.firstIndex(of: "T") else { return "" }
    let afterT = raw[raw.index(after: tIndex)...]
    guard trailingOffsetBytes > 0 else { return afterT }
    let endUTF8 = raw.utf8.index(raw.utf8.endIndex, offsetBy: -trailingOffsetBytes)
    guard let end = endUTF8.samePosition(in: raw), end >= afterT.startIndex else { return "" }
    return raw[afterT.startIndex..<end]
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
      ? Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone).year(.omitted)
      : Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    return dueStart.formatted(style)
  }

  static func formatDateTime(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = NativeLocalization.locale) -> String {
    let todayStart = calendar.startOfDay(for: now)
    let targetStart = calendar.startOfDay(for: date)
    let diffDays = calendar.dateComponents([.day], from: todayStart, to: targetStart).day ?? 0
    let timeText = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
    if diffDays == 0 {
      return String(format: String(appLocalized: "今天 %@"), timeText)
    }
    if diffDays == 1 {
      return String(format: String(appLocalized: "明天 %@"), timeText)
    }
    let dateText = formatDueDate(date, now: now, calendar: calendar, locale: locale)
    return "\(dateText) \(timeText)"
  }

  static func formatCreatedDate(_ date: Date, calendar: Calendar = .current, locale: Locale = NativeLocalization.locale) -> String {
    date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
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
  var doubleValue: Double? {
    if case .number(let decimal) = self {
      return NSDecimalNumber(decimal: decimal).doubleValue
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
    for candidate in [
      value?["createdDateTime"]?.text,
      value?["createdAt"]?.text,
      createdAt,
      value?["lastModifiedDateTime"]?.text,
      updatedAt,
    ] {
      if let text = candidate, let date = TodoDateCoding.parseISOInstant(text) {
        return date
      }
    }
    return nil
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

  var listGroupOrder: Int? {
    guard kind == .list else { return nil }
    return value?["group"]?.fields?["order"]?.intValue
  }

  var listSortOrder: Double? {
    guard kind == .list else { return nil }
    return value?["sortOrder"]?.doubleValue
  }

  var listColorKey: String? {
    guard kind == .list else { return nil }
    return value?["colorKey"]?.text
  }

  var listIconKey: String? {
    guard kind == .list else { return nil }
    return value?["iconKey"]?.text
  }

  var listColorPreset: TodoListColorPreset {
    listColorKey.flatMap(TodoListColorPreset.init(rawValue:)) ?? .orange
  }

  var listIconPreset: TodoListIconPreset {
    listIconKey.flatMap(TodoListIconPreset.init(rawValue:)) ?? .list
  }
}

enum TodoListColorPreset: String, CaseIterable, Identifiable, Sendable {
  case orange
  case cyan
  case blue
  case green
  case red
  case purple
  case pink
  case gray

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .orange: String(appLocalized: "橙色")
    case .cyan: String(appLocalized: "青色")
    case .blue: String(appLocalized: "蓝色")
    case .green: String(appLocalized: "绿色")
    case .red: String(appLocalized: "红色")
    case .purple: String(appLocalized: "紫色")
    case .pink: String(appLocalized: "粉色")
    case .gray: String(appLocalized: "灰色")
    }
  }

  var color: Color {
    switch self {
    case .orange: .augmaAccent
    case .cyan: .augmaCyan
    case .blue: .augmaUpload
    case .green: .augmaHealthy
    case .red: .augmaCritical
    case .purple: .purple
    case .pink: .pink
    case .gray: .secondary
    }
  }
}

enum TodoListIconPreset: String, CaseIterable, Identifiable, Sendable {
  case list
  case briefcase
  case house
  case cart
  case book
  case heart
  case sparkles
  case wrench
  case airplane
  case flag

  var id: String { rawValue }

  var symbolName: String {
    switch self {
    case .list: "list.bullet"
    case .briefcase: "briefcase"
    case .house: "house"
    case .cart: "cart"
    case .book: "book"
    case .heart: "heart"
    case .sparkles: "sparkles"
    case .wrench: "wrench.and.screwdriver"
    case .airplane: "airplane"
    case .flag: "flag"
    }
  }

  var displayName: String {
    switch self {
    case .list: String(appLocalized: "清单")
    case .briefcase: String(appLocalized: "工作")
    case .house: String(appLocalized: "家庭")
    case .cart: String(appLocalized: "购物")
    case .book: String(appLocalized: "阅读")
    case .heart: String(appLocalized: "健康")
    case .sparkles: String(appLocalized: "灵感")
    case .wrench: String(appLocalized: "工具")
    case .airplane: String(appLocalized: "出行")
    case .flag: String(appLocalized: "目标")
    }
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

struct TodoChecklistProgress: Equatable, Sendable {
  let done: Int
  let total: Int
}

struct TodoTaskDisplayMeta: Equatable, Sendable {
  let dueDate: Date?
  let createdDate: Date?
  let checklistProgress: TodoChecklistProgress?
  let hasBody: Bool
  let myDayDate: String?
  let isReminderOn: Bool
  let hasRawRecurrence: Bool

  init(record: YunleTodoRecord, calendar: Calendar = .current) {
    self.dueDate = record.dueDate(calendar: calendar)
    self.createdDate = record.createdDate
    self.checklistProgress = record.checklistProgress.map { TodoChecklistProgress(done: $0.done, total: $0.total) }
    self.hasBody = record.plainBody != nil
    self.myDayDate = record.myDayDate
    self.isReminderOn = record.isReminderOn
    self.hasRawRecurrence = record.hasRawRecurrence
  }

  func isInMyDay(dayKey: String) -> Bool {
    myDayDate == dayKey
  }

  func isOverdue(completed: Bool, startOfToday: Date, calendar: Calendar = .current) -> Bool {
    guard !completed, let dueDate else { return false }
    return calendar.startOfDay(for: dueDate) < startOfToday
  }
}

enum TodoLinkDetector {
  private static let detector = Mutex<NSDataDetector?>(try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue))
  private static let hiddenMarkupRegex = try? NSRegularExpression(
    pattern: #"(?is)<!--.*?-->|<(script|style)\b(?:[^>"']|"[^"]*"|'[^']*')*>.*?</\1\s*>"#,
    options: []
  )
  private static let anchorTagRegex = try? NSRegularExpression(
    pattern: #"<a\b((?:[^>"']|"[^"]*"|'[^']*')*)>"#,
    options: [.caseInsensitive]
  )
  private static let hrefAttrRegex = try? NSRegularExpression(
    pattern: #"(?:^|\s)href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
    options: [.caseInsensitive]
  )
  private static let anchorElementRegex = try? NSRegularExpression(
    pattern: #"(?is)<a\b(?:[^>"']|"[^"]*"|'[^']*')*>.*?</a>"#,
    options: []
  )
  private static let cjkTrailingTrimSet = CharacterSet(charactersIn: "，。；：！？、）】》」』")

  static func extractURLs(from text: String, html: String? = nil) -> [URL] {
    var seen: Set<String> = []
    var result: [URL] = []

    if !text.isEmpty {
      appendDetectedURLs(in: text, seen: &seen, result: &result)
    }

    if let html, !html.isEmpty {
      let visibleHTML = stripHiddenMarkup(from: html)
      for href in extractAnchorHrefs(from: visibleHTML) {
        if let url = validatedHTTPURL(from: href), seen.insert(url.absoluteString).inserted {
          result.append(url)
        }
      }
      let strippedAnchorHTML = stripAnchorElements(from: visibleHTML)
      let plainOutsideAnchors = TodoHTMLSanitizer.plainText(from: strippedAnchorHTML)
      appendDetectedURLs(in: plainOutsideAnchors, seen: &seen, result: &result)
    }

    return result
  }

  private static func stripHiddenMarkup(from html: String) -> String {
    guard let hiddenMarkupRegex else { return html }
    let range = NSRange(html.startIndex..<html.endIndex, in: html)
    return hiddenMarkupRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: " ")
  }

  private static func appendDetectedURLs(in text: String, seen: inout Set<String>, result: inout [URL]) {
    guard !text.isEmpty else { return }
    let matches: [NSTextCheckingResult] = detector.withLock { cached in
      guard let cached else { return [] }
      let range = NSRange(text.startIndex..<text.endIndex, in: text)
      return cached.matches(in: text, options: [], range: range)
    }
    for match in matches {
      guard let rawURL = match.url else { continue }
      let matchedSlice = Range(match.range, in: text).map { String(text[$0]) }
      guard let url = sanitizedURL(rawURL, matchedText: matchedSlice) else { continue }
      if seen.insert(url.absoluteString).inserted {
        result.append(url)
      }
    }
  }

  private static func extractAnchorHrefs(from html: String) -> [String] {
    guard let anchorTagRegex, let hrefAttrRegex else { return [] }
    let htmlRange = NSRange(html.startIndex..<html.endIndex, in: html)
    return anchorTagRegex.matches(in: html, options: [], range: htmlRange).compactMap { tagMatch in
      let attrsRange = tagMatch.range(at: 1)
      guard attrsRange.location != NSNotFound, let swiftAttrsRange = Range(attrsRange, in: html) else {
        return nil
      }
      let attrs = String(html[swiftAttrsRange])
      let localRange = NSRange(attrs.startIndex..<attrs.endIndex, in: attrs)
      guard let hrefMatch = hrefAttrRegex.firstMatch(in: attrs, options: [], range: localRange) else {
        return nil
      }
      for group in 1...3 {
        let captureRange = hrefMatch.range(at: group)
        if captureRange.location != NSNotFound, let swiftRange = Range(captureRange, in: attrs) {
          return decodeBasicHTMLEntities(String(attrs[swiftRange]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        }
      }
      return nil
    }
  }

  private static func stripAnchorElements(from html: String) -> String {
    guard let anchorElementRegex else { return html }
    let range = NSRange(html.startIndex..<html.endIndex, in: html)
    return anchorElementRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: " ")
  }

  private static func decodeBasicHTMLEntities(_ text: String) -> String {
    text.replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&#38;", with: "&")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&#39;", with: "'")
  }

  private static func sanitizedURL(_ url: URL, matchedText: String?) -> URL? {
    let isBracketDelimited = matchedText.map { $0.hasPrefix("<") && $0.hasSuffix(">") } ?? false
    if isBracketDelimited {
      return validatedHTTPURL(from: url)
    }
    let raw = url.absoluteString
    let trimmed = trimTrailingCJKPunctuation(raw)
    if trimmed != raw, let reparsed = URL(string: trimmed) {
      return validatedHTTPURL(from: reparsed)
    }
    return validatedHTTPURL(from: url)
  }

  private static func validatedHTTPURL(from string: String) -> URL? {
    guard let url = URL(string: string) else { return nil }
    return validatedHTTPURL(from: url)
  }

  private static func validatedHTTPURL(from url: URL) -> URL? {
    guard let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = url.host,
          !host.isEmpty else {
      return nil
    }
    return url
  }

  private static func trimTrailingCJKPunctuation(_ string: String) -> String {
    var result = string
    while let last = result.unicodeScalars.last, cjkTrailingTrimSet.contains(last) {
      result.removeLast()
    }
    return result
  }
}

enum TodoSortEngine {
  private struct SortEntry {
    let record: YunleTodoRecord
    let primaryDate: Date?
    let createdDate: Date?
    let syncOrder: Int64?
  }

  static func sort(_ tasks: [YunleTodoRecord],
                   by preference: TodoSortPreference,
                   manualOrder: [UUID: Int] = [:],
                   fallbackCreatedDates: [UUID: Date] = [:],
                   syncOrder: [UUID: Int64] = [:],
                   calendar: Calendar = .current) -> [YunleTodoRecord] {
    guard tasks.count > 1 else { return tasks }
    let entries = tasks.map { task -> SortEntry in
      let effectiveCreatedDate = task.createdDate ?? fallbackCreatedDates[task.id]
      let primaryDate: Date?
      switch preference.field {
      case .dueDate:
        primaryDate = task.dueDate(calendar: calendar)
      case .myDayAddedAt:
        primaryDate = task.myDayAddedAt
      case .createdDate:
        primaryDate = effectiveCreatedDate
      case .manualDefault, .importance, .title:
        primaryDate = nil
      }
      return SortEntry(
        record: task,
        primaryDate: primaryDate,
        createdDate: effectiveCreatedDate,
        syncOrder: syncOrder[task.id]
      )
    }

    return entries.sorted { lhs, rhs in
      let primary = comparePrimary(lhs, rhs, by: preference, manualOrder: manualOrder)
      if primary != .orderedSame {
        return primary == .orderedAscending
      }
      return tieBreak(lhs, rhs)
    }.map(\.record)
  }

  private static func comparePrimary(_ lhs: SortEntry,
                                     _ rhs: SortEntry,
                                     by preference: TodoSortPreference,
                                     manualOrder: [UUID: Int]) -> ComparisonResult {
    let ascending = preference.order == .ascending
    switch preference.field {
    case .manualDefault:
      guard !manualOrder.isEmpty else { return .orderedSame }
      switch (manualOrder[lhs.record.id], manualOrder[rhs.record.id]) {
      case (let l?, let r?):
        if l == r { return .orderedSame }
        return l < r ? .orderedAscending : .orderedDescending
      case (nil, .some):
        return .orderedAscending
      case (.some, nil):
        return .orderedDescending
      case (nil, nil):
        return .orderedSame
      }
    case .importance:
      if lhs.record.important != rhs.record.important {
        let result: ComparisonResult = lhs.record.important ? .orderedDescending : .orderedAscending
        return ascending ? result : invert(result)
      }
      return .orderedSame
    case .dueDate, .myDayAddedAt, .createdDate:
      return compareOptionalDates(lhs.primaryDate, rhs.primaryDate, ascending: ascending)
    case .title:
      let raw = lhs.record.title.localizedStandardCompare(rhs.record.title)
      return ascending ? raw : invert(raw)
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

  private static func tieBreak(_ lhs: SortEntry, _ rhs: SortEntry) -> Bool {
    switch (lhs.createdDate, rhs.createdDate) {
    case (.some(let l), .some(let r)) where l != r:
      return l > r
    case (.some, nil):
      return true
    case (nil, .some):
      return false
    default:
      switch (lhs.syncOrder, rhs.syncOrder) {
      case (.some(let l), .some(let r)) where l != r:
        return l > r
      case (.some, nil):
        return true
      case (nil, .some):
        return false
      default:
        let titleOrder = lhs.record.title.localizedStandardCompare(rhs.record.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.record.id.uuidString < rhs.record.id.uuidString
      }
    }
  }
}
