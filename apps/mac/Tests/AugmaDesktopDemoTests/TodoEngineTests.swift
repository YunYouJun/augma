import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AugmaDesktopDemo

final class TodoEngineTests: XCTestCase {
  private var localizationResources: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appending(path: "Localization")
  }

  func testDateCodingParsesWindowsTimeZonesAndCivilDatesWithoutDrift() {
    var shanghai = Calendar(identifier: .gregorian)
    shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    var losAngeles = Calendar(identifier: .gregorian)
    losAngeles.timeZone = TimeZone(identifier: "America/Los_Angeles")!

    // Midnight civil date literal must remain Nov 30 even in Los Angeles (-8), both without and with Z.
    let midnightLiteral = TodoJSON.object([
      "dateTime": .string("2026-11-30T00:00:00.0000000"),
      "timeZone": .string("UTC"),
    ])
    let midnightUTC = TodoJSON.object([
      "dateTime": .string("2026-11-30T00:00:00Z"),
      "timeZone": .string("UTC"),
    ])
    XCTAssertEqual(TodoDateCoding.parseCivilDateComponents(midnightLiteral, calendar: losAngeles), DateComponents(year: 2026, month: 11, day: 30))
    XCTAssertEqual(TodoDateCoding.parseCivilDateComponents(midnightLiteral, calendar: shanghai), DateComponents(year: 2026, month: 11, day: 30))
    XCTAssertEqual(TodoDateCoding.parseCivilDateComponents(midnightUTC, calendar: losAngeles), DateComponents(year: 2026, month: 11, day: 30))

    // Naive ISO instant with Windows timeZone should resolve accurately.
    let reminderObj = TodoJSON.object([
      "dateTime": .string("2026-11-30T09:30:00.0000000"),
      "timeZone": .string("China Standard Time"),
    ])
    let instant = TodoDateCoding.parseDateTime(reminderObj)
    XCTAssertNotNil(instant)
    let comps = shanghai.dateComponents([.year, .month, .day, .hour, .minute], from: instant!)
    XCTAssertEqual(comps.hour, 9)
    XCTAssertEqual(comps.minute, 30)
  }

  func testPlannedBucketsAreMutuallyExclusiveAcrossWeekBoundary() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    cal.firstWeekday = 1 // Sunday

    // Saturday, Nov 28, 2026: Tomorrow (Sunday Nov 29) starts a new week.
    let saturday = cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 12))!
    let friday = cal.date(from: DateComponents(year: 2026, month: 11, day: 27))!
    let sunday = cal.date(from: DateComponents(year: 2026, month: 11, day: 29))!
    let monday = cal.date(from: DateComponents(year: 2026, month: 11, day: 30))!

    XCTAssertEqual(TodoDateCoding.plannedBucket(for: friday, now: saturday, calendar: cal), .overdue)
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: saturday, now: saturday, calendar: cal), .today)
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: sunday, now: saturday, calendar: cal), .tomorrow)
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: monday, now: saturday, calendar: cal), .later)

    // Wednesday, Nov 25, 2026: Tomorrow is Thu, Fri/Sat are This Week, Sun is Later.
    let wednesday = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 12))!
    let thursday = cal.date(from: DateComponents(year: 2026, month: 11, day: 26))!
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: thursday, now: wednesday, calendar: cal), .tomorrow)
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: friday, now: wednesday, calendar: cal), .thisWeek)
    XCTAssertEqual(TodoDateCoding.plannedBucket(for: sunday, now: wednesday, calendar: cal), .later)
  }

  func testMonthlyRecurrenceAnchorsToOriginalDayAcrossShortMonths() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!

    let jan31Rule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .absoluteMonthly, interval: 1, dayOfMonth: 31),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-01-31", recurrenceTimeZone: "Asia/Shanghai")
    )
    let janTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Pay rent"),
        "status": .string("notStarted"),
        "dueDateTime": .object(["dateTime": .string("2026-01-31T00:00:00"), "timeZone": .string("Asia/Shanghai")]),
        "recurrence": jan31Rule.jsonValue,
      ],
      deletedAt: nil
    )

    let febOcc = TodoRecurrenceEngine.nextOccurrence(for: janTask, completedAt: .now, userCalendar: cal)
    XCTAssertNotNil(febOcc)
    XCTAssertEqual(TodoDateCoding.localDayString(for: febOcc!.dueDate, calendar: cal), "2026-02-28")

    let febTask = YunleTodoRecord(id: UUID(), kind: .task, version: 1, value: febOcc!.taskValue, deletedAt: nil)
    let marOcc = TodoRecurrenceEngine.nextOccurrence(for: febTask, completedAt: .now, userCalendar: cal)
    XCTAssertNotNil(marOcc)
    // Must snap back to 31, not drift to 28!
    XCTAssertEqual(TodoDateCoding.localDayString(for: marOcc!.dueDate, calendar: cal), "2026-03-31")

    // Numbered monthly series anchored ONLY by startDate (no pattern.dayOfMonth) must also return to 31.
    let startAnchoredRule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .absoluteMonthly, interval: 1),
      range: TodoRecurrenceRange(type: .numbered, startDate: "2026-01-31", numberOfOccurrences: 4, recurrenceTimeZone: "Asia/Shanghai")
    )
    let startAnchoredTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Numbered monthly"),
        "dueDateTime": .object(["dateTime": .string("2026-01-31T00:00:00"), "timeZone": .string("Asia/Shanghai")]),
        "recurrence": startAnchoredRule.jsonValue,
      ],
      deletedAt: nil
    )
    let numberedFeb = TodoRecurrenceEngine.nextOccurrence(for: startAnchoredTask, userCalendar: cal)
    let numberedFebTask = YunleTodoRecord(id: UUID(), kind: .task, version: 1, value: numberedFeb!.taskValue, deletedAt: nil)
    let numberedMar = TodoRecurrenceEngine.nextOccurrence(for: numberedFebTask, userCalendar: cal)
    XCTAssertEqual(numberedMar.map { TodoDateCoding.localDayString(for: $0.dueDate, calendar: cal) }, "2026-03-31")
  }

  func testReminderWallTimePreservedAcrossSpringDSTEvenWhenSystemIsUTC() {
    var nyCal = Calendar(identifier: .gregorian)
    nyCal.timeZone = TimeZone(identifier: "America/New_York")!
    var utcCal = Calendar(identifier: .gregorian)
    utcCal.timeZone = TimeZone(secondsFromGMT: 0)!

    // 2026-03-07 09:00 EST -> 2026-03-08 09:00 EDT (DST spring-forward happens at 02:00 on 2026-03-08).
    let march7Reminder = nyCal.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 9, minute: 0))!
    let rule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-03-07", recurrenceTimeZone: "America/New_York")
    )
    let task = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Morning NY"),
        "dueDateTime": .object(["dateTime": .string("2026-03-07T00:00:00"), "timeZone": .string("America/New_York")]),
        "isReminderOn": .bool(true),
        "reminderDateTime": TodoDateCoding.makeReminderDateTimeValue(from: march7Reminder),
        "recurrence": rule.jsonValue,
      ],
      deletedAt: nil
    )
    let next = TodoRecurrenceEngine.nextOccurrence(for: task, userCalendar: utcCal)
    XCTAssertNotNil(next?.reminderDate)
    let nextNYComps = nyCal.dateComponents([.year, .month, .day, .hour, .minute], from: next!.reminderDate!)
    XCTAssertEqual(nextNYComps.day, 8)
    XCTAssertEqual(nextNYComps.hour, 9)
    XCTAssertEqual(nextNYComps.minute, 0)

    let taskWithAttachments = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Recurring with attachment"),
        "dueDateTime": .object(["dateTime": .string("2026-03-07T00:00:00"), "timeZone": .string("America/New_York")]),
        "recurrence": rule.jsonValue,
        "attachments": .array([.object(["id": .string("att-parent"), "name": .string("a.png")])]),
      ],
      deletedAt: nil
    )
    let strippedNext = TodoRecurrenceEngine.nextOccurrence(for: taskWithAttachments, userCalendar: utcCal)
    XCTAssertEqual(strippedNext?.taskValue["title"]?.text, "Recurring with attachment")
    XCTAssertNil(strippedNext?.taskValue["attachments"])

    // Also test UTC recurrence + explicit America/New_York reminder -> must still stay 09:00 EDT!
    let utcRule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .noEnd, startDate: "2026-03-07", recurrenceTimeZone: "UTC")
    )
    let explicitReminderTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Explicit NY reminder"),
        "dueDateTime": .object(["dateTime": .string("2026-03-07T00:00:00"), "timeZone": .string("UTC")]),
        "isReminderOn": .bool(true),
        "reminderDateTime": .object(["dateTime": .string("2026-03-07T09:00:00"), "timeZone": .string("America/New_York")]),
        "recurrence": utcRule.jsonValue,
      ],
      deletedAt: nil
    )
    let nextExplicit = TodoRecurrenceEngine.nextOccurrence(for: explicitReminderTask, userCalendar: utcCal)
    XCTAssertNotNil(nextExplicit?.reminderDate)
    let nextExplicitComps = nyCal.dateComponents([.year, .month, .day, .hour, .minute], from: nextExplicit!.reminderDate!)
    XCTAssertEqual(nextExplicitComps.day, 8)
    XCTAssertEqual(nextExplicitComps.hour, 9)
    XCTAssertEqual(nextExplicitComps.minute, 0)
  }

  func testWeeklyNumberedAndEndDateRecurrenceContracts() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!

    // Weekly Mon/Wed with interval 2 and firstDayOfWeek = Monday.
    let weeklyRule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .weekly, interval: 2, daysOfWeek: [.monday, .wednesday], firstDayOfWeek: .monday),
      range: TodoRecurrenceRange(type: .endDate, startDate: "2026-11-02", endDate: "2026-11-16", recurrenceTimeZone: "Asia/Shanghai")
    )
    let monTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Standup"),
        "dueDateTime": .object(["dateTime": .string("2026-11-02T00:00:00"), "timeZone": .string("Asia/Shanghai")]),
        "recurrence": weeklyRule.jsonValue,
      ],
      deletedAt: nil
    )
    // Same week -> Nov 4 (Wed).
    let wedOcc = TodoRecurrenceEngine.nextOccurrence(for: monTask, userCalendar: cal)
    XCTAssertEqual(wedOcc.map { TodoDateCoding.localDayString(for: $0.dueDate, calendar: cal) }, "2026-11-04")

    // From Nov 4 (Wed), skip 1 week (interval 2) -> Nov 16 (Mon), inclusive endDate!
    let wedTask = YunleTodoRecord(id: UUID(), kind: .task, version: 1, value: wedOcc!.taskValue, deletedAt: nil)
    let nov16Occ = TodoRecurrenceEngine.nextOccurrence(for: wedTask, userCalendar: cal)
    XCTAssertEqual(nov16Occ.map { TodoDateCoding.localDayString(for: $0.dueDate, calendar: cal) }, "2026-11-16")

    // Completing Nov 16 would land on Nov 18 > endDate (Nov 16), so series stops.
    let nov16Task = YunleTodoRecord(id: UUID(), kind: .task, version: 1, value: nov16Occ!.taskValue, deletedAt: nil)
    XCTAssertNil(TodoRecurrenceEngine.nextOccurrence(for: nov16Task, userCalendar: cal))

    // Numbered range: 2 occurrences total -> 1st completion creates #2 (remaining=1), 2nd completion stops.
    let numberedRule = TodoRecurrenceRule(
      pattern: TodoRecurrencePattern(type: .daily, interval: 1),
      range: TodoRecurrenceRange(type: .numbered, startDate: "2026-11-01", numberOfOccurrences: 2, recurrenceTimeZone: "Asia/Shanghai")
    )
    let first = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Twice"),
        "dueDateTime": .object(["dateTime": .string("2026-11-01T00:00:00"), "timeZone": .string("Asia/Shanghai")]),
        "recurrence": numberedRule.jsonValue,
      ],
      deletedAt: nil
    )
    let second = TodoRecurrenceEngine.nextOccurrence(for: first, userCalendar: cal)
    XCTAssertEqual(second?.updatedRecurrence.range.numberOfOccurrences, 1)
    let secondTask = YunleTodoRecord(id: UUID(), kind: .task, version: 1, value: second!.taskValue, deletedAt: nil)
    XCTAssertNil(TodoRecurrenceEngine.nextOccurrence(for: secondTask, userCalendar: cal))
  }

  func testUnsupportedRecurrenceIsPreservedWithoutGeneratingSuccessor() {
    let relative = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: [
        "title": .string("Last Friday"),
        "recurrence": .object([
          "pattern": .object(["type": .string("relativeMonthly"), "interval": .number(1), "index": .string("last")]),
          "range": .object(["type": .string("noEnd"), "startDate": .string("2026-11-01")]),
        ]),
      ],
      deletedAt: nil
    )
    XCTAssertTrue(relative.hasRawRecurrence)
    XCTAssertEqual(relative.recurrenceRule?.isSupported, false)
    XCTAssertNil(TodoRecurrenceEngine.nextOccurrence(for: relative))
  }

  func testSearchCoversChecklistSanitizedHTMLAndAttachmentsAndSortIsDeterministic() {
    let idA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let idB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    let taskA = YunleTodoRecord(
      id: idA,
      kind: .task,
      version: 1,
      value: [
        "title": .string("Same"),
        "importance": .string("normal"),
        "body": .object(["contentType": .string("html"), "content": .string("<p>Check <b>invoice</b></p><script>alert(1)</script>")]),
        "checklistItems": .array([.object(["id": .string("s1"), "displayName": .string("Buy coffee beans"), "isChecked": .bool(false)])]),
      ],
      deletedAt: nil
    )
    let taskB = YunleTodoRecord(
      id: idB,
      kind: .task,
      version: 1,
      value: [
        "title": .string("Same"),
        "importance": .string("high"),
      ],
      deletedAt: nil
    )

    let stepMatch = TodoSearchEngine.match(record: taskA, query: "coffee", listTitle: "Inbox", attachmentNames: [])
    XCTAssertTrue(stepMatch.matched)
    XCTAssertNotNil(stepMatch.hint)

    let htmlMatch = TodoSearchEngine.match(record: taskA, query: "invoice", listTitle: "Inbox", attachmentNames: [])
    XCTAssertTrue(htmlMatch.matched)
    XCTAssertFalse(TodoSearchEngine.match(record: taskA, query: "alert", listTitle: "Inbox", attachmentNames: []).matched)

    let fileMatch = TodoSearchEngine.match(record: taskB, query: "receipt.png", listTitle: "Inbox", attachmentNames: ["receipt.png"])
    XCTAssertTrue(fileMatch.matched)

    let sortedByImportance = TodoSortEngine.sort([taskA, taskB], by: TodoSortPreference(field: .importance, order: .descending))
    XCTAssertEqual(sortedByImportance.map(\.id), [idB, idA])

    // Equal keys still yield deterministic order via tie-breaker, including mixed dated/undated tasks.
    let undatedB = YunleTodoRecord(id: idB, kind: .task, version: 1, value: ["title": .string("Alpha")], deletedAt: nil)
    let datedA = YunleTodoRecord(
      id: idA,
      kind: .task,
      version: 1,
      value: ["title": .string("Zeta"), "createdDateTime": .string("2026-11-30T10:00:00Z")],
      deletedAt: nil
    )
    let sortedMixed = TodoSortEngine.sort([undatedB, datedA], by: .default)
    XCTAssertEqual(sortedMixed.map(\.id), [idA, idB])

    let sortedByTitle = TodoSortEngine.sort([taskB, taskA], by: TodoSortPreference(field: .title, order: .ascending))
    XCTAssertEqual(sortedByTitle.map(\.id), [idA, idB])
  }

  func testSortEngineRanksNewerSyncOrderAndFallbackCreatedDatesAboveUndatedAlphabetical() throws {
    let oldTaskID = UUID()
    let handDrawnID = UUID()
    let cloudPaintID = UUID()
    let datedYesterdayID = UUID()

    let oldUndated = YunleTodoRecord(
      id: oldTaskID,
      kind: .task,
      version: 1,
      value: ["title": .string("AI 河神")],
      deletedAt: nil
    )
    let handDrawn = YunleTodoRecord(
      id: handDrawnID,
      kind: .task,
      version: 1,
      value: ["title": .string("手书 手绘视频")],
      deletedAt: nil
    )
    let cloudPaint = YunleTodoRecord(
      id: cloudPaintID,
      kind: .task,
      version: 1,
      value: ["title": .string("云绘工具箱")],
      deletedAt: nil
    )
    let datedYesterday = YunleTodoRecord(
      id: datedYesterdayID,
      kind: .task,
      version: 1,
      value: ["title": .string("ADVJS"), "createdDateTime": .string("2026-12-07T08:00:00Z")],
      deletedAt: nil
    )

    // Without timestamps, higher syncOrder ranks above lower syncOrder regardless of alphabetical order.
    let bySyncOrder = TodoSortEngine.sort(
      [oldUndated, cloudPaint, handDrawn],
      by: .default,
      syncOrder: [oldTaskID: 1, cloudPaintID: 2, handDrawnID: 3]
    )
    XCTAssertEqual(bySyncOrder.map(\.id), [handDrawnID, cloudPaintID, oldTaskID])

    // Fallback incremental arrival timestamps rank newly synced undated tasks above older dated tasks
    // in both default and createdDate sort modes.
    let now = try XCTUnwrap(TodoDateCoding.parseISOInstant("2026-12-08T08:25:00Z"))
    let fallbackDates = [cloudPaintID: now, handDrawnID: now]
    let syncOrder: [UUID: Int64] = [oldTaskID: 1, datedYesterdayID: 2, cloudPaintID: 3, handDrawnID: 4]

    let defaultSorted = TodoSortEngine.sort(
      [oldUndated, datedYesterday, cloudPaint, handDrawn],
      by: .default,
      fallbackCreatedDates: fallbackDates,
      syncOrder: syncOrder
    )
    XCTAssertEqual(defaultSorted.map(\.id), [handDrawnID, cloudPaintID, datedYesterdayID, oldTaskID])

    let createdDesc = TodoSortEngine.sort(
      [oldUndated, datedYesterday, cloudPaint, handDrawn],
      by: TodoSortPreference(field: .createdDate, order: .descending),
      fallbackCreatedDates: fallbackDates,
      syncOrder: syncOrder
    )
    XCTAssertEqual(createdDesc.map(\.id), [handDrawnID, cloudPaintID, datedYesterdayID, oldTaskID])

    // Top-level createdAt / updatedAt decode into createdDate when value.createdDateTime is absent.
    let topLevelCreatedJSON = """
    {"id":"\(cloudPaintID.uuidString.lowercased())","kind":"task","version":1,"deletedAt":null,"createdAt":"2026-12-08T09:00:00Z","value":{"title":"云绘工具箱"}}
    """
    let decodedTopLevel = try JSONDecoder().decode(YunleTodoRecord.self, from: Data(topLevelCreatedJSON.utf8))
    XCTAssertEqual(decodedTopLevel.createdDate, TodoDateCoding.parseISOInstant("2026-12-08T09:00:00Z"))
  }

  @MainActor
  func testAttachmentPreviewerDecodesValidImagesRejectsCorruptAndCleansTempFiles() async throws {
    let pngData = makeTestPNG(width: 64, height: 48)
    let sha = sha256Hex(pngData)
    let validFile = YunleMigrationFile(id: "img1", name: "../photo.png", contentBytes: pngData.base64EncodedString(), sha256: sha, size: pngData.count)
    let corruptFile = YunleMigrationFile(id: "img2", name: "bad.png", contentBytes: pngData.base64EncodedString(), sha256: "0000", size: pngData.count)
    // Corrupt bytes claiming the SAME digest as the cached valid image must NOT hit the valid cache entry!
    let spoofedSameDigest = YunleMigrationFile(id: "img3", name: "spoof.png", contentBytes: Data("not-an-image".utf8).base64EncodedString(), sha256: sha, size: 12)
    // Identical bytes + digest but mismatched declared size must NOT hit cache.
    let mismatchedSizeSameBytes = YunleMigrationFile(id: "img4", name: "photo.png", contentBytes: pngData.base64EncodedString(), sha256: sha, size: pngData.count + 10)

    let validItem = TodoAttachmentItem(taskID: UUID(), file: validFile)
    let corruptItem = TodoAttachmentItem(taskID: UUID(), file: corruptFile)
    let spoofedItem = TodoAttachmentItem(taskID: UUID(), file: spoofedSameDigest)
    let mismatchedSizeItem = TodoAttachmentItem(taskID: UUID(), file: mismatchedSizeSameBytes)

    let previewer = TodoAttachmentPreviewer.shared
    previewer.invalidateSession()

    let thumb = await previewer.thumbnail(for: validItem, accountUID: "u1", backupToken: "b1")
    XCTAssertNotNil(thumb)

    let corruptThumb = await previewer.thumbnail(for: corruptItem, accountUID: "u1", backupToken: "b1")
    XCTAssertNil(corruptThumb)

    let spoofedThumb = await previewer.thumbnail(for: spoofedItem, accountUID: "u1", backupToken: "b1")
    XCTAssertNil(spoofedThumb)

    let mismatchedThumb = await previewer.thumbnail(for: mismatchedSizeItem, accountUID: "u1", backupToken: "b1")
    XCTAssertNil(mismatchedThumb)

    let qlURL = try previewer.prepareQuickLookURL(for: validItem)
    XCTAssertTrue(FileManager.default.fileExists(atPath: qlURL.path))
    XCTAssertEqual(qlURL.pathExtension, "png")

    previewer.cleanupCurrentSession()
    XCTAssertFalse(FileManager.default.fileExists(atPath: qlURL.path))
  }

  func testTodoStringsLocalizeAcrossAllThreeLanguages() {
    NativeLocalization.$context.withValue(.init(language: "en-US", resources: localizationResources)) {
      XCTAssertEqual(TodoSortField.importance.title, "Importance")
      XCTAssertEqual(TodoPlannedBucket.overdue.title, "Overdue")
      XCTAssertEqual(String(appLocalized: "昨天未完成"), "Incomplete from Yesterday")
      XCTAssertEqual(String(appLocalized: "隐藏已完成待办"), "Hide Completed Tasks")
      XCTAssertEqual(String(appLocalized: "完成子步骤"), "Complete Step")
      XCTAssertEqual(String(appLocalized: "收集箱"), "Inbox")
      XCTAssertEqual(String(appLocalized: "合并到收集箱…"), "Merge into Inbox…")
      XCTAssertEqual(String(appLocalized: "移入收集箱并删除清单"), "Move to Inbox and Delete List")
      XCTAssertEqual(String(appLocalized: "收集箱已清空"), "Inbox Is Empty")
      XCTAssertEqual(String(appLocalized: "切换待办清单"), "Switch Task List")
      XCTAssertEqual(String(appLocalized: "在完整窗口管理清单"), "Manage Lists in Full Window")
      XCTAssertEqual(String(appLocalized: "打开网页版（todo.yunle.fun）"), "Open Web App (todo.yunle.fun)")
      XCTAssertEqual(String(appLocalized: "关于云乐坊待办…"), "About YunLeFun Todo…")
      XCTAssertEqual(String(appLocalized: "服务接口"), "API Endpoint")
      XCTAssertEqual(String(appLocalized: "切换智能视图"), "Switch Smart Views")
      XCTAssertEqual(String(appLocalized: "粘贴图片"), "Paste Image")
      XCTAssertEqual(String(appLocalized: "添加图片"), "Add Image")
      XCTAssertEqual(String(appLocalized: "确认删除附件？"), "Delete Attachment?")
      XCTAssertEqual(String(appLocalized: "附件操作失败"), "Attachment Action Failed")
      XCTAssertEqual(String(appLocalized: "图片文件超过 32 MB 读取上限，无法处理。"), "Image exceeds the 32 MB read limit.")
    }
    NativeLocalization.$context.withValue(.init(language: "ja-JP", resources: localizationResources)) {
      XCTAssertEqual(TodoSortField.importance.title, "重要度")
      XCTAssertEqual(TodoPlannedBucket.overdue.title, "期限切れ")
      XCTAssertEqual(String(appLocalized: "昨天未完成"), "昨日の未完了")
      XCTAssertEqual(String(appLocalized: "隐藏已完成待办"), "完了済みタスクを非表示")
      XCTAssertEqual(String(appLocalized: "完成子步骤"), "ステップを完了")
      XCTAssertEqual(String(appLocalized: "收集箱"), "インボックス")
      XCTAssertEqual(String(appLocalized: "合并到收集箱…"), "インボックスへ統合…")
      XCTAssertEqual(String(appLocalized: "移入收集箱并删除清单"), "インボックスへ移動してリストを削除")
      XCTAssertEqual(String(appLocalized: "收集箱已清空"), "インボックスは空です")
      XCTAssertEqual(String(appLocalized: "切换待办清单"), "タスクリストを切り替え")
      XCTAssertEqual(String(appLocalized: "在完整窗口管理清单"), "フルウィンドウでリストを管理")
      XCTAssertEqual(String(appLocalized: "打开网页版（todo.yunle.fun）"), "Web 版を開く（todo.yunle.fun）")
      XCTAssertEqual(String(appLocalized: "关于云乐坊待办…"), "YunLeFun Todo について…")
      XCTAssertEqual(String(appLocalized: "服务接口"), "API エンドポイント")
      XCTAssertEqual(String(appLocalized: "切换智能视图"), "スマートビューを切り替え")
      XCTAssertEqual(String(appLocalized: "粘贴图片"), "画像を貼り付け")
      XCTAssertEqual(String(appLocalized: "添加图片"), "画像を追加")
      XCTAssertEqual(String(appLocalized: "确认删除附件？"), "添付ファイルを削除しますか？")
      XCTAssertEqual(String(appLocalized: "附件操作失败"), "添付ファイルの操作に失敗しました")
      XCTAssertEqual(String(appLocalized: "图片文件超过 32 MB 读取上限，无法处理。"), "画像ファイルが 32 MB の読み込み上限を超えているため処理できません。")
    }
    NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: localizationResources)) {
      XCTAssertEqual(TodoSortField.importance.title, "重要性")
      XCTAssertEqual(String(appLocalized: "昨天未完成"), "昨天未完成")
      XCTAssertEqual(String(appLocalized: "收集箱"), "收集箱")
      XCTAssertEqual(String(appLocalized: "合并到收集箱…"), "合并到收集箱…")
      XCTAssertEqual(String(appLocalized: "移入收集箱并删除清单"), "移入收集箱并删除清单")
      XCTAssertEqual(String(appLocalized: "收集箱已清空"), "收集箱已清空")
      XCTAssertEqual(String(appLocalized: "切换待办清单"), "切换待办清单")
      XCTAssertEqual(String(appLocalized: "在完整窗口管理清单"), "在完整窗口管理清单")
      XCTAssertEqual(String(appLocalized: "打开网页版（todo.yunle.fun）"), "打开网页版（todo.yunle.fun）")
      XCTAssertEqual(String(appLocalized: "关于云乐坊待办…"), "关于云乐坊待办…")
      XCTAssertEqual(String(appLocalized: "服务接口"), "服务接口")
      XCTAssertEqual(String(appLocalized: "切换智能视图"), "切换智能视图")
      XCTAssertEqual(String(appLocalized: "粘贴图片"), "粘贴图片")
      XCTAssertEqual(String(appLocalized: "添加图片"), "添加图片")
      XCTAssertEqual(String(appLocalized: "确认删除附件？"), "确认删除附件？")
      XCTAssertEqual(String(appLocalized: "附件操作失败"), "附件操作失败")
      XCTAssertEqual(String(appLocalized: "图片文件超过 32 MB 读取上限，无法处理。"), "图片文件超过 32 MB 读取上限，无法处理。")
    }
  }

  func testFastISOInstantParserHandlesOffsetsFractionalSecondsLeapYearsAndRejectsInvalidDates() {
    // Explicit Z with 3-digit and 7-digit fractional seconds
    let z3 = TodoDateCoding.parseISOInstant("2026-11-30T10:00:00.250Z")
    let z7 = TodoDateCoding.parseISOInstant("2026-11-30T10:00:00.2500000Z")
    XCTAssertNotNil(z3)
    XCTAssertNotNil(z7)
    XCTAssertEqual(z3!.timeIntervalSince1970, z7!.timeIntervalSince1970, accuracy: 0.0001)

    // Explicit offsets (+08:00, -0500, and hour-only +08) and 24:00:00 end-of-day
    let plus8 = TodoDateCoding.parseISOInstant("2026-11-30T18:00:00+08:00")
    let minus5 = TodoDateCoding.parseISOInstant("2026-11-30T05:00:00-0500")
    let utc = TodoDateCoding.parseISOInstant("2026-11-30T10:00:00Z")
    XCTAssertEqual(plus8?.timeIntervalSince1970, utc?.timeIntervalSince1970)
    XCTAssertEqual(minus5?.timeIntervalSince1970, utc?.timeIntervalSince1970)

    let hourOnlyOffset = TodoDateCoding.parseISOInstant("2026-12-01T01:02:03+08")
    let expectedHourOnly = TodoDateCoding.parseISOInstant("2026-11-30T17:02:03Z")
    XCTAssertEqual(hourOnlyOffset?.timeIntervalSince1970, expectedHourOnly?.timeIntervalSince1970)

    let endOfDay = TodoDateCoding.parseISOInstant("2026-12-01T24:00:00Z")
    let nextMidnight = TodoDateCoding.parseISOInstant("2026-12-02T00:00:00Z")
    XCTAssertEqual(endOfDay?.timeIntervalSince1970, nextMidnight?.timeIntervalSince1970)

    // Exact millisecond rounding on round-trip
    let fractional2038 = TodoDateCoding.parseISOInstant("2038-01-19T03:20:00.002Z")
    XCTAssertNotNil(fractional2038)
    XCTAssertEqual(TodoDateCoding.isoString(from: fractional2038!), "2038-01-19T03:20:00.002Z")

    // DST fall-back disambiguation & nonexistent spring-forward rejection match DateFormatter
    let fallBack = TodoDateCoding.parseISOInstant("2026-11-01T01:30:00", timeZoneHint: "Eastern Standard Time")
    let expectedFallBack = TodoDateCoding.parseISOInstant("2026-11-01T06:30:00Z")
    XCTAssertEqual(fallBack?.timeIntervalSince1970, expectedFallBack?.timeIntervalSince1970)
    XCTAssertNil(TodoDateCoding.parseISOInstant("2026-03-08T02:30:00", timeZoneHint: "America/New_York"))

    // Unpadded civil day string (e.g. recurrence cutoff "2026-12-1") remains valid
    XCTAssertEqual(TodoDateCoding.parseCivilDayString("2026-12-1"), DateComponents(year: 2026, month: 12, day: 1))
    // Non-Gregorian civil day strings (e.g. Persian month 2 day 30) remain valid
    XCTAssertEqual(TodoDateCoding.parseCivilDayString("1405-02-30"), DateComponents(year: 1405, month: 2, day: 30))

    // Leap-year Feb 29 vs non-leap-year Feb 29
    XCTAssertNotNil(TodoDateCoding.parseISOInstant("2024-02-29T12:00:00Z"))
    XCTAssertNil(TodoDateCoding.parseISOInstant("2025-02-29T12:00:00Z"))
    XCTAssertNil(TodoDateCoding.parseISOInstant("2026-13-01T00:00:00Z"))
    XCTAssertNil(TodoDateCoding.parseISOInstant("2026-11-30T25:00:00Z"))
    XCTAssertNil(TodoDateCoding.parseISOInstant("2026-11-30T10:00:00Z-extra"))

    // Naive date with Windows timeZoneHint
    let shanghaiInstant = TodoDateCoding.parseISOInstant("2026-11-30T18:00:00.0000000", timeZoneHint: "China Standard Time")
    XCTAssertEqual(shanghaiInstant?.timeIntervalSince1970, utc?.timeIntervalSince1970)

    // Round-trip isoString(from:)
    if let utc {
      let encoded = TodoDateCoding.isoString(from: utc)
      XCTAssertEqual(encoded, "2026-11-30T10:00:00.000Z")
      XCTAssertEqual(TodoDateCoding.parseISOInstant(encoded), utc)
    }

    // Legacy unpadded single-digit day/month timestamps still parse via legacy fallback, while invalid dates still reject
    let legacyUnpadded = TodoDateCoding.parseISOInstant("2026-12-1T09:00:00", timeZoneHint: "UTC")
    let expectedUnpadded = TodoDateCoding.parseISOInstant("2026-12-01T09:00:00Z")
    XCTAssertEqual(legacyUnpadded?.timeIntervalSince1970, expectedUnpadded?.timeIntervalSince1970)
    XCTAssertNil(TodoDateCoding.parseISOInstant("2025-02-29", timeZoneHint: "UTC"))
  }

  func testLinkDetectorExtractsDeduplicatesAndFiltersHttpSchemes() {
    let text = """
    保安员证件办理 https://zwfw.gzonline.gov.cn/vuegzzxsb/offerSteps/uploadMaterial，
    重复链接 https://zwfw.gzonline.gov.cn/vuegzzxsb/offerSteps/uploadMaterial。
    文档 http://localhost:3000/docs?page=1#top 和无效协议 ftp://example.com/file 或 mailto:a@b.com
    带叹号链接 <https://example.com/report!>
    """
    let html = """
    <!-- <a href="https://commented.example/skip">Ignored</a> -->
    <p>查看 <a data-href="https://fake.example/draft" title="A > B" href="https://example.com/report?id=1&amp;view=full">Report</a></p>
    <p><a href="https://example.com/live" data-href="https://example.com/draft">Live</a></p>
    <p><a href="https://real.example/a">https://fake.example/b</a></p>
    <p>外链 https://bare.example/path</p>
    """
    let urls = TodoLinkDetector.extractURLs(from: text, html: html)
    XCTAssertEqual(urls.map(\.absoluteString), [
      "https://zwfw.gzonline.gov.cn/vuegzzxsb/offerSteps/uploadMaterial",
      "http://localhost:3000/docs?page=1#top",
      "https://example.com/report!",
      "https://example.com/report?id=1&view=full",
      "https://example.com/live",
      "https://real.example/a",
      "https://bare.example/path",
    ])
  }

  @MainActor
  func testStoreDerivedCachesStayConsistentAcrossMutationsAndDayRollover() {
    let suite = "augma-todo-cache-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let account = YunleAccount(
      uid: "cache-user",
      label: "cache-user",
      access: "access",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let client = YunleTodoClient { _ in throw URLError(.notConnectedToInternet) }
    let store = YunleTodoStore(
      defaults: defaults,
      vault: LocalVault(account: account),
      client: client,
      pendingDirectory: pendingDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()

    let cal = Calendar.current
    let day1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 10))!
    let day2 = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10))!
    store.handleEnvironmentTimeChange(now: day1)

    let group = store.createGroup(name: "Work")!
    let listA = store.createList(title: "Alpha", groupID: group.id)!
    let listB = store.createList(title: "Beta")!

    let t1 = store.createTask(title: "Inbox Task", listID: nil, important: true, dueDate: day1, inMyDay: true, note: "Hello note", now: day1)!
    let t2 = store.createTask(title: "List A Task", listID: listA, important: false, dueDate: nil, inMyDay: false, now: day1)!

    XCTAssertEqual(store.openCount(for: .all, now: day1), 2)
    XCTAssertEqual(store.openCount(for: .inbox, now: day1), 1)
    XCTAssertEqual(store.openCount(for: .important, now: day1), 1)
    XCTAssertEqual(store.openCount(for: .planned, now: day1), 1)
    XCTAssertEqual(store.openCount(for: .myDay, now: day1), 1)
    XCTAssertEqual(store.openCount(for: .list(listA), now: day1), 1)
    XCTAssertEqual(store.openCount(forGroup: group.id), 1)
    XCTAssertTrue(store.displayMeta(for: store.records[t1]!).hasBody)

    // Move task t2 from listA to listB
    store.moveTask(t2, toList: listB)
    XCTAssertEqual(store.openCount(for: .list(listA), now: day1), 0)
    XCTAssertEqual(store.openCount(for: .list(listB), now: day1), 1)
    XCTAssertEqual(store.openCount(forGroup: group.id), 0)

    // Complete t1 and delete t2
    store.toggleCompletion(t1, now: day1)
    XCTAssertEqual(store.openCount(for: .all, now: day1), 1)
    XCTAssertEqual(store.openCount(for: .myDay, now: day1), 0)
    store.deleteTask(t2)
    XCTAssertEqual(store.openCount(for: .all, now: day1), 0)

    // Reopen t1 and check day rollover clears My Day count for day2
    store.toggleCompletion(t1, now: day1)
    XCTAssertEqual(store.openCount(for: .myDay, now: day1), 1)
    store.handleEnvironmentTimeChange(now: day2)
    XCTAssertEqual(store.openCount(for: .myDay, now: day2), 0)

    // Preference caching
    let pref = TodoSortPreference(field: .dueDate, order: .descending)
    store.setSortPreference(pref, for: .list(listB))
    XCTAssertEqual(store.sortPreference(for: .list(listB)), pref)
    store.setShowCompleted(false, for: .list(listB))
    XCTAssertFalse(store.showCompleted(for: .list(listB)))
  }

  @MainActor
  func testDeletedListShowsUnavailableTitleAndLegacyNotificationKeyCompletesTask() async {
    let suite = "augma-todo-compat-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let deletedListID = UUID()
    let taskID = UUID()
    let explicitFracTaskID = UUID()
    let syncPayload = """
    {
      "cursor": "1",
      "hasMore": false,
      "records": [
        {
          "id": "\(deletedListID.uuidString.lowercased())",
          "kind": "list",
          "version": 2,
          "deletedAt": "2026-12-01T00:00:00Z",
          "value": null
        },
        {
          "id": "\(taskID.uuidString.lowercased())",
          "kind": "task",
          "version": 1,
          "deletedAt": null,
          "value": {
            "title": "Legacy Reminder Task",
            "status": "notStarted",
            "listId": "\(deletedListID.uuidString.lowercased())",
            "isReminderOn": true,
            "reminderDateTime": {
              "dateTime": "2026-12-01T09:30:00.1234567",
              "timeZone": "Eastern Standard Time"
            }
          }
        },
        {
          "id": "\(explicitFracTaskID.uuidString.lowercased())",
          "kind": "task",
          "version": 1,
          "deletedAt": null,
          "value": {
            "title": "Explicit Fractional Z Task",
            "status": "notStarted",
            "isReminderOn": true,
            "reminderDateTime": {
              "dateTime": "2026-12-01T14:30:00.123789Z",
              "timeZone": "UTC"
            }
          }
        }
      ]
    }
    """

    let account = YunleAccount(
      uid: "compat-user",
      label: "compat-user",
      access: "access",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let client = YunleTodoClient { request in
      if request.url?.path.contains("mutations") == true {
        throw URLError(.notConnectedToInternet)
      }
      let response = HTTPURLResponse(
        url: request.url!,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["Yunle-Todo-Subject": "compat-user"]
      )!
      return (Data(syncPayload.utf8), response)
    }
    let store = YunleTodoStore(
      defaults: defaults,
      vault: LocalVault(account: account),
      client: client,
      pendingDirectory: pendingDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()
    let synced = await store.sync()
    XCTAssertTrue(synced)

    // Tombstone list must fall back to "原清单不可用", never blank title
    XCTAssertEqual(store.listTitle(for: deletedListID), String(appLocalized: "原清单不可用"))

    // Legacy whole-second .000Z occurrence key must still match the naive fractional-second reminder
    store.handleNotificationAction(
      taskID: taskID,
      accountUID: "compat-user",
      reminderISO: "2026-12-01T14:30:00.000Z",
      action: .complete
    )
    XCTAssertEqual(store.records[taskID]?.completed, true)

    // Stale .000Z must NOT match an explicit .123789Z reminder, while legacy .123Z MUST match
    store.handleNotificationAction(
      taskID: explicitFracTaskID,
      accountUID: "compat-user",
      reminderISO: "2026-12-01T14:30:00.000Z",
      action: .complete
    )
    XCTAssertEqual(store.records[explicitFracTaskID]?.completed, false)

    store.handleNotificationAction(
      taskID: explicitFracTaskID,
      accountUID: "compat-user",
      reminderISO: "2026-12-01T14:30:00.123Z",
      action: .complete
    )
    XCTAssertEqual(store.records[explicitFracTaskID]?.completed, true)
  }

  @MainActor
  func testListColorAndIconPresetsFallbackGracefullyAndPreserveExistingFieldsOnUpdate() {
    let fallbackList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: [
        "title": .string("Legacy"),
        "colorKey": .string("unknown-future-color"),
        "iconKey": .string("unknown-future-icon"),
      ],
      deletedAt: nil
    )
    XCTAssertEqual(fallbackList.listColorPreset, .orange)
    XCTAssertEqual(fallbackList.listIconPreset, .list)

    let suite = "augma-todo-list-presets-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let account = YunleAccount(
      uid: "preset-user",
      label: "preset-user",
      access: "access",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let store = YunleTodoStore(
      defaults: defaults,
      vault: LocalVault(account: account),
      client: YunleTodoClient { _ in throw URLError(.notConnectedToInternet) },
      pendingDirectory: pendingDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()
    let group = store.createGroup(name: "Life")!
    let listID = store.createList(title: "Groceries", groupID: group.id, colorKey: "cyan", iconKey: "cart")!
    XCTAssertEqual(store.records[listID]?.listColorPreset, .cyan)
    XCTAssertEqual(store.records[listID]?.listIconPreset, .cart)
    XCTAssertEqual(store.records[listID]?.listGroupInfo?.id, group.id)

    // Update color & icon while preserving group membership
    store.updateList(listID, title: "Supermarket", colorKey: "green", iconKey: "house")
    XCTAssertEqual(store.records[listID]?.title, "Supermarket")
    XCTAssertEqual(store.records[listID]?.listColorPreset, .green)
    XCTAssertEqual(store.records[listID]?.listIconPreset, .house)
    XCTAssertEqual(store.records[listID]?.listGroupInfo?.id, group.id)

    // Resetting to defaults clears colorKey/iconKey
    store.updateList(listID, title: "Supermarket", colorKey: "orange", iconKey: "list")
    XCTAssertNil(store.records[listID]?.listColorKey)
    XCTAssertNil(store.records[listID]?.listIconKey)

    // Partial rename (nil outer optionals) preserves existing unknown/unmodified metadata
    store.updateList(listID, title: "Supermarket", colorKey: .some("custom-brand"), iconKey: .some("custom-glyph"))
    XCTAssertEqual(store.records[listID]?.listColorKey, "custom-brand")
    XCTAssertEqual(store.records[listID]?.listIconKey, "custom-glyph")
    store.updateList(listID, title: "Supermarket 2", colorKey: nil, iconKey: nil)
    XCTAssertEqual(store.records[listID]?.title, "Supermarket 2")
    XCTAssertEqual(store.records[listID]?.listColorKey, "custom-brand")
    XCTAssertEqual(store.records[listID]?.listIconKey, "custom-glyph")

    // Appearance-only edit (title: nil) preserves title while updating color
    store.updateList(listID, title: nil, colorKey: .some("blue"), iconKey: nil)
    XCTAssertEqual(store.records[listID]?.title, "Supermarket 2")
    XCTAssertEqual(store.records[listID]?.listColorKey, "blue")
    XCTAssertEqual(store.records[listID]?.listIconKey, "custom-glyph")
  }

  @MainActor
  func testCalendarServiceOptInPermissionsAgendaBucketsAndWriteOnlyCreation() async {
    final class MockCalendarBackend: TodoCalendarBackend, @unchecked Sendable {
      private let lock = NSLock()
      private var _status: TodoCalendarAccessState = .notDetermined
      var grantFullOnRequest = true
      var grantWriteOnlyOnRequest = true
      private var _calendars: [TodoCalendarSource] = []
      private var _events: [TodoCalendarEvent] = []
      private var _createdRequests: [TodoCalendarCreateRequest] = []
      private var _fetchCalls = 0
      private var _changeHandler: (@Sendable () -> Void)?

      func setCalendars(_ value: [TodoCalendarSource]) {
        lock.withLock { _calendars = value }
      }
      func setEvents(_ value: [TodoCalendarEvent]) {
        lock.withLock { _events = value }
      }
      var createdRequests: [TodoCalendarCreateRequest] {
        lock.withLock { _createdRequests }
      }
      var fetchCalls: Int {
        lock.withLock { _fetchCalls }
      }
      func triggerChange() {
        let handler = lock.withLock { _changeHandler }
        handler?()
      }

      func authorizationStatus() -> TodoCalendarAccessState {
        lock.withLock { _status }
      }
      func requestFullAccess() async throws -> Bool {
        lock.withLock {
          _status = grantFullOnRequest ? .fullAccess : .denied
          return grantFullOnRequest
        }
      }
      func requestWriteOnlyAccess() async throws -> Bool {
        lock.withLock {
          _status = grantWriteOnlyOnRequest ? .writeOnly : .denied
          return grantWriteOnlyOnRequest
        }
      }
      func fetchCalendars() async -> [TodoCalendarSource] {
        lock.withLock { _calendars }
      }
      func fetchEvents(from start: Date, to end: Date, calendarIDs: Set<String>?) async -> [TodoCalendarEvent] {
        lock.withLock {
          _fetchCalls += 1
          guard let calendarIDs else { return _events }
          return _events.filter { calendarIDs.contains($0.calendarID) }
        }
      }
      func createEvent(_ request: TodoCalendarCreateRequest) async throws {
        try lock.withLock {
          if let calendarID = request.calendarID {
            guard let target = _calendars.first(where: { $0.id == calendarID }),
                  target.allowsContentModifications else {
              throw TodoCalendarError.selectedCalendarUnavailable
            }
          }
          _createdRequests.append(request)
        }
      }
      func startObservingStoreChanges(_ handler: @escaping @Sendable () -> Void) async {
        lock.withLock { _changeHandler = handler }
      }
      func stopObservingStoreChanges() async {
        lock.withLock { _changeHandler = nil }
      }
    }

    let suite = "augma-todo-cal-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    cal.firstWeekday = 1 // Sunday
    // Wednesday 2026-12-02 10:00
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10))!
    let todayStart = cal.startOfDay(for: now)
    let tomorrowStart = cal.date(byAdding: .day, value: 1, to: todayStart)!
    let fridayStart = cal.date(byAdding: .day, value: 2, to: todayStart)!

    let workCal = TodoCalendarSource(id: "cal-work", title: "Work", sourceTitle: "iCloud", allowsContentModifications: true, color: nil)
    let personalCal = TodoCalendarSource(id: "cal-home", title: "Home", sourceTitle: "iCloud", allowsContentModifications: true, color: nil)
    let readOnlyCal = TodoCalendarSource(id: "cal-ro", title: "Holidays", sourceTitle: "Other", allowsContentModifications: false, color: nil)

    let timedToday = TodoCalendarEvent(
      id: "e1", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "Standup", startDate: todayStart.addingTimeInterval(9 * 3600), endDate: todayStart.addingTimeInterval(10 * 3600),
      isAllDay: false, location: "Room A", url: nil
    )
    let allDayToday = TodoCalendarEvent(
      id: "e2", calendarID: "cal-home", calendarTitle: "Home", calendarColor: nil,
      title: "Holiday", startDate: todayStart, endDate: todayStart,
      isAllDay: true, location: nil, url: nil
    )
    let tomorrowEvent = TodoCalendarEvent(
      id: "e3", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "1:1", startDate: tomorrowStart.addingTimeInterval(14 * 3600), endDate: tomorrowStart.addingTimeInterval(15 * 3600),
      isAllDay: false, location: nil, url: nil
    )
    let fridayEvent = TodoCalendarEvent(
      id: "e4", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "Demo", startDate: fridayStart.addingTimeInterval(16 * 3600), endDate: fridayStart.addingTimeInterval(17 * 3600),
      isAllDay: false, location: nil, url: nil
    )
    let overnightEvent = TodoCalendarEvent(
      id: "e5", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "Deploy Window", startDate: fridayStart.addingTimeInterval(22 * 3600), endDate: fridayStart.addingTimeInterval(26 * 3600),
      isAllDay: false, location: nil, url: nil
    )

    let backend = MockCalendarBackend()
    backend.setCalendars([workCal, personalCal, readOnlyCal])
    backend.setEvents([timedToday, allDayToday, tomorrowEvent, fridayEvent])

    let service = TodoCalendarService(defaults: defaults, backend: backend)
    // Opt-in gating: disabled by default and never touches backend
    XCTAssertFalse(service.isAgendaEnabled)
    service.refreshIfEnabled(referenceDate: now)
    await service.waitForPendingReload()
    XCTAssertEqual(backend.fetchCalls, 0)

    // Write-only event creation from Inspector without requesting full access
    let createResult = await service.createEvent(TodoCalendarCreateRequest(
      title: "Focus Block", notes: nil, startDate: now, endDate: now.addingTimeInterval(3600), isAllDay: false, calendarID: nil
    ))
    if case .failure(let error) = createResult {
      XCTFail("Expected write-only createEvent to succeed, got \(error)")
    }
    XCTAssertEqual(service.accessState, .writeOnly)
    XCTAssertEqual(backend.createdRequests.count, 1)

    // Selected calendar missing or read-only fails explicitly without falling back to default
    let missingCalResult = await service.createEvent(TodoCalendarCreateRequest(
      title: "Bad Cal", notes: nil, startDate: now, endDate: now.addingTimeInterval(1800), isAllDay: false, calendarID: "missing-id"
    ))
    guard case .failure(let missingErr) = missingCalResult,
          missingErr as? TodoCalendarError == .selectedCalendarUnavailable else {
      return XCTFail("Expected selectedCalendarUnavailable for missing calendar, got \(missingCalResult)")
    }
    let readOnlyCalResult = await service.createEvent(TodoCalendarCreateRequest(
      title: "RO Cal", notes: nil, startDate: now, endDate: now.addingTimeInterval(1800), isAllDay: false, calendarID: "cal-ro"
    ))
    guard case .failure(let roErr) = readOnlyCalResult,
          roErr as? TodoCalendarError == .selectedCalendarUnavailable else {
      return XCTFail("Expected selectedCalendarUnavailable for read-only calendar, got \(readOnlyCalResult)")
    }
    XCTAssertEqual(backend.createdRequests.count, 1)

    // Enabling agenda upgrades from writeOnly -> fullAccess and loads sorted events (all-day first)
    await service.enableAgenda(referenceDate: now)
    XCTAssertTrue(service.isAgendaEnabled)
    XCTAssertEqual(service.accessState, .fullAccess)
    XCTAssertEqual(service.events(on: now, calendar: cal).map(\.id), ["e2", "e1"])
    XCTAssertEqual(service.events(for: .today, now: now, calendar: cal).map(\.id), ["e2", "e1"])
    XCTAssertEqual(service.events(for: .tomorrow, now: now, calendar: cal).map(\.id), ["e3"])
    XCTAssertEqual(service.events(for: .thisWeek, now: now, calendar: cal).map(\.id), ["e4"])
    XCTAssertEqual(service.events(for: .overdue, now: now, calendar: cal), [])

    // Excluding cal-home filters out e2, and EKEventStoreChanged triggers reload
    service.toggleCalendarIncluded("cal-home", referenceDate: now)
    await service.waitForPendingReload()
    XCTAssertEqual(service.events(on: now, calendar: cal).map(\.id), ["e1"])

    let previousFetches = backend.fetchCalls
    backend.triggerChange()
    try? await Task.sleep(for: .milliseconds(30))
    await service.waitForPendingReload()
    XCTAssertGreaterThan(backend.fetchCalls, previousFetches)

    // Saturday (.tomorrow crosses into next week where weekEnd == tomorrowStart)
    let saturdayNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 10))!
    let saturdayStart = cal.startOfDay(for: saturdayNow)
    let sundayStart = cal.date(byAdding: .day, value: 1, to: saturdayStart)!
    let sundayEvent = TodoCalendarEvent(
      id: "e-sun", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "Sunday Sync", startDate: sundayStart.addingTimeInterval(11 * 3600), endDate: sundayStart.addingTimeInterval(12 * 3600),
      isAllDay: false, location: nil, url: nil
    )
    backend.setEvents([sundayEvent])
    service.refreshIfEnabled(referenceDate: saturdayNow)
    await service.waitForPendingReload()
    XCTAssertEqual(service.events(for: .tomorrow, now: saturdayNow, calendar: cal).map(\.id), ["e-sun"])

    // formatTimeRange includes start date in .thisWeek mode and end date when spanning midnight
    let weekText = TodoCalendarService.formatTimeRange(
      for: fridayEvent, includeDate: true, now: now, calendar: cal, locale: Locale(identifier: "en_US")
    )
    XCTAssertTrue(weekText.contains("Dec 4"), "Expected date in .thisWeek event text: \(weekText)")
    let overnightText = TodoCalendarService.formatTimeRange(
      for: overnightEvent, includeDate: false, now: now, calendar: cal, locale: Locale(identifier: "en_US")
    )
    XCTAssertTrue(overnightText.contains("Dec 5"), "Expected end date for overnight event text: \(overnightText)")

    // Zero-duration timed event at day boundary is included in today / on(day)
    let midnightZero = TodoCalendarEvent(
      id: "e-zero", calendarID: "cal-work", calendarTitle: "Work", calendarColor: nil,
      title: "Midnight Ping", startDate: todayStart, endDate: todayStart,
      isAllDay: false, location: nil, url: nil
    )
    backend.setEvents([midnightZero])
    service.refreshIfEnabled(referenceDate: now)
    await service.waitForPendingReload()
    XCTAssertEqual(service.events(on: now, calendar: cal).map(\.id), ["e-zero"])
    XCTAssertEqual(service.events(for: .today, now: now, calendar: cal).map(\.id), ["e-zero"])

    service.disableAgenda()
    XCTAssertFalse(service.isAgendaEnabled)
    XCTAssertTrue(service.agendaEvents.isEmpty)

    // Writable calendars can still be refreshed for Add to Calendar while agenda is hidden
    await service.refreshAvailableCalendars()
    XCTAssertFalse(service.isAgendaEnabled)
    XCTAssertEqual(service.writableCalendars.map(\.id), ["cal-work", "cal-home"])
  }

  @MainActor
  func testManualDragReorderingForGroupsListsAndTasksPersistsAcrossRelaunch() {
    let suite = "augma-todo-reorder-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let account = YunleAccount(
      uid: "reorder-user",
      label: "reorder-user",
      access: "access",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    func makeStore() -> YunleTodoStore {
      let client = YunleTodoClient { _ in throw URLError(.notConnectedToInternet) }
      let s = YunleTodoStore(
        defaults: defaults,
        vault: LocalVault(account: account),
        client: client,
        pendingDirectory: pendingDir,
        reminders: TodoReminderScheduler(enabled: false)
      )
      s.restore()
      return s
    }

    let store = makeStore()
    let cal = Calendar.current
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 10))!
    store.handleEnvironmentTimeChange(now: now)

    // 1. TodoDragPayload round-trip and raw UUID fallback
    let sampleTaskID = UUID()
    let sampleListID = UUID()
    XCTAssertEqual(TodoDragPayload(encoded: TodoDragPayload.task(sampleTaskID).encoded), .task(sampleTaskID))
    XCTAssertEqual(TodoDragPayload(encoded: TodoDragPayload.list(sampleListID).encoded), .list(sampleListID))
    XCTAssertEqual(TodoDragPayload(encoded: TodoDragPayload.group("g-abc").encoded), .group("g-abc"))
    XCTAssertNil(TodoDragPayload(encoded: "invalid-payload"))

    // 2. Group drag reordering
    let g1 = store.createGroup(name: "Work")!
    let g2 = store.createGroup(name: "Personal")!
    let g3 = store.createGroup(name: "Archive")!
    store.moveGroup(g3.id, toTargetGroup: g1.id)
    XCTAssertEqual(store.listGroups.map(\.id), [g3.id, g1.id, g2.id])
    store.moveGroup(g1.id, toTargetGroup: g2.id)
    XCTAssertEqual(store.listGroups.map(\.id), [g3.id, g2.id, g1.id])
    XCTAssertEqual(store.listGroups.map(\.order), [0, 1, 2])

    // 3. List drag reordering (intra-group, intra-ungrouped, cross-group, ungrouped end, new list)
    let listA = store.createList(title: "Alpha", groupID: g1.id)!
    let listB = store.createList(title: "Beta", groupID: g1.id)!
    let listC = store.createList(title: "Charlie", groupID: g1.id)!
    let listU1 = store.createList(title: "Delta")!
    let listU2 = store.createList(title: "Echo")!

    XCTAssertEqual(TodoDragPayload.decode(listA.uuidString, records: store.records), .list(listA))

    // Intra-group move: C before A
    store.moveList(listC, toTargetList: listA)
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [listC, listA, listB])

    // Intra-ungrouped move: U1 after U2
    store.moveList(listU1, toTargetList: listU2)
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo == nil }.map(\.id), [listU2, listU1])

    // Cross-group move: U1 onto A (joins g1 right before A)
    store.moveList(listU1, toTargetList: listA)
    XCTAssertEqual(store.records[listU1]?.listGroupInfo?.id, g1.id)
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [listC, listU1, listA, listB])
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo == nil }.map(\.id), [listU2])

    // Move C to ungrouped end
    store.moveListToUngroupedEnd(listC)
    XCTAssertNil(store.records[listC]?.listGroupInfo)
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [listU1, listA, listB])
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo == nil }.map(\.id), [listU2, listC])

    // Newly created list appends to bottom when custom order exists
    let newTail = store.createList(title: "Zebra Tail")!
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo == nil }.map(\.id), [listU2, listC, newTail])

    // 4. Task manual drag reordering per scope
    let t1 = store.createTask(title: "Task 1", listID: listA, inMyDay: true, now: now)!
    let t2 = store.createTask(title: "Task 2", listID: listA, inMyDay: true, now: now.addingTimeInterval(1))!
    let t3 = store.createTask(title: "Task 3", listID: listA, inMyDay: true, now: now.addingTimeInterval(2))!
    XCTAssertEqual(TodoDragPayload.decode(t1.uuidString, records: store.records), .task(t1))

    let initialListOrder = store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id)
    XCTAssertEqual(initialListOrder, [t3, t2, t1])

    // Drag t1 up onto t3 -> [t1, t3, t2]
    store.moveTaskOrder(t1, toTargetTask: t3, in: .list(listA), visibleOpenTaskIDs: initialListOrder)
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t1, t3, t2]
    )

    // Drag t1 down onto t2 -> [t3, t2, t1], then t2 up onto t3 -> [t2, t3, t1]
    store.moveTaskOrder(t1, toTargetTask: t2, in: .list(listA), visibleOpenTaskIDs: [t1, t3, t2])
    store.moveTaskOrder(t2, toTargetTask: t3, in: .list(listA), visibleOpenTaskIDs: [t3, t2, t1])
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t2, t3, t1]
    )

    // Newly created task appears at top of manual list
    let t4 = store.createTask(title: "Alpha New", listID: listA, inMyDay: false, now: now.addingTimeInterval(3))!
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t4, t2, t3, t1]
    )

    // Separate My Day manual order does not affect listA order
    let initialMyDayOrder = store.filteredAndSortedTasks(scope: .myDay, search: "", includeCompleted: true, now: now).open.map(\.0.id)
    XCTAssertEqual(initialMyDayOrder, [t3, t2, t1])
    store.moveTaskOrder(t1, toTargetTask: t3, in: .myDay, visibleOpenTaskIDs: initialMyDayOrder)
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .myDay, search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t1, t3, t2]
    )
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t4, t2, t3, t1]
    )

    // Switching sort to title and back to manualDefault preserves manual order
    store.setSortPreference(TodoSortPreference(field: .title, order: .ascending), for: .list(listA))
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t4, t1, t2, t3]
    )
    store.setSortPreference(.default, for: .list(listA))
    XCTAssertEqual(
      store.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t4, t2, t3, t1]
    )

    // 5. Relaunch persistence check
    let relaunched = makeStore()
    relaunched.handleEnvironmentTimeChange(now: now)
    XCTAssertEqual(relaunched.listGroups.map(\.id), [g3.id, g2.id, g1.id])
    XCTAssertEqual(relaunched.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [listU1, listA, listB])
    XCTAssertEqual(relaunched.lists.filter { $0.listGroupInfo == nil }.map(\.id), [listU2, listC, newTail])
    XCTAssertEqual(
      relaunched.filteredAndSortedTasks(scope: .list(listA), search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t4, t2, t3, t1]
    )
    XCTAssertEqual(
      relaunched.filteredAndSortedTasks(scope: .myDay, search: "", includeCompleted: true, now: now).open.map(\.0.id),
      [t1, t3, t2]
    )
  }

  @MainActor
  func testGroupOrderAndListSortOrderSyncToCloudAndReconcileAcrossDevices() async throws {
    actor MockCloudServer {
      private var storage: [UUID: YunleTodoRecord] = [:]
      private(set) var mutationCount = 0
      private(set) var rejectedUnsupportedSchema = false

      func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let uid = request.value(forHTTPHeaderField: "Authorization")?
          .replacingOccurrences(of: "Bearer access-", with: "") ?? "cloud-user"
        let url = request.url!
        if request.httpMethod == "POST" {
          mutationCount += 1
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: request.httpBody ?? Data())
          if mutation.kind == .list, let value = mutation.value {
            if value["sortOrder"] != nil || value["group"]?.fields?["order"] != nil {
              rejectedUnsupportedSchema = true
              let response = HTTPURLResponse(
                url: url, statusCode: 400, httpVersion: nil,
                headerFields: ["Yunle-Todo-Subject": uid]
              )!
              return (Data(#"{"message":"Invalid todo sync data","statusCode":400}"#.utf8), response)
            }
          }
          let nextVersion = (storage[mutation.id]?.version ?? 0) + 1
          let stored = YunleTodoRecord(
            id: mutation.id,
            kind: mutation.kind,
            version: nextVersion,
            value: mutation.value,
            deletedAt: mutation.value == nil ? "2026-12-01T12:00:00Z" : nil
          )
          storage[mutation.id] = stored
          struct Reply: Encodable { let record: YunleTodoRecord }
          let data = try JSONEncoder().encode(Reply(record: stored))
          let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Yunle-Todo-Subject": uid]
          )!
          return (data, response)
        } else {
          struct Page: Encodable {
            let records: [YunleTodoRecord]
            let cursor: String
            let hasMore: Bool
          }
          let all = storage.values.sorted { $0.id.uuidString < $1.id.uuidString }
          let page = Page(records: all, cursor: "1", hasMore: false)
          let data = try JSONEncoder().encode(page)
          let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Yunle-Todo-Subject": uid]
          )!
          return (data, response)
        }
      }
    }

    let suiteA = "augma-todo-cloud-a-\(UUID().uuidString)"
    let suiteB = "augma-todo-cloud-b-\(UUID().uuidString)"
    let defaultsA = UserDefaults(suiteName: suiteA)!
    let defaultsB = UserDefaults(suiteName: suiteB)!
    let pendingDirA = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let pendingDirB = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDirA)
      try? FileManager.default.removeItem(at: pendingDirB)
      defaultsA.removePersistentDomain(forName: suiteA)
      defaultsB.removePersistentDomain(forName: suiteB)
    }

    let account = YunleAccount(
      uid: "cloud-user",
      label: "cloud-user",
      access: "access-cloud-user",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let server = MockCloudServer()
    let client = YunleTodoClient { try await server.handle($0) }

    let deviceA = YunleTodoStore(
      defaults: defaultsA,
      vault: LocalVault(account: account),
      client: client,
      pendingDirectory: pendingDirA,
      reminders: TodoReminderScheduler(enabled: false)
    )
    deviceA.restore()
    _ = await deviceA.sync()

    let g1 = deviceA.createGroup(name: "Work")!
    let g2 = deviceA.createGroup(name: "Life")!
    let l1 = deviceA.createList(title: "Alpha", groupID: g1.id)!
    let l2 = deviceA.createList(title: "Beta", groupID: g1.id)!
    let l3 = deviceA.createList(title: "Gamma", groupID: g2.id)!
    let l4 = deviceA.createList(title: "Delta")!
    _ = await deviceA.waitForQueueDrain()

    // Reorder groups & intra-group lists locally (no unsupported cloud mutations)
    let beforeLocalReorders = await server.mutationCount
    deviceA.moveGroup(g2.id, toTargetGroup: g1.id)
    deviceA.moveList(l2, toTargetList: l1)
    _ = await deviceA.waitForQueueDrain()
    let afterLocalReorders = await server.mutationCount
    XCTAssertEqual(afterLocalReorders, beforeLocalReorders)
    XCTAssertEqual(deviceA.listGroups.map(\.name), ["Life", "Work"])
    XCTAssertEqual(deviceA.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [l2, l1])

    // Cross-group drag (l4 onto l1) sends 1 valid group mutation
    let beforeCrossDrag = await server.mutationCount
    deviceA.moveList(l4, toTargetList: l1)
    _ = await deviceA.waitForQueueDrain()
    let afterCrossDrag = await server.mutationCount
    XCTAssertEqual(afterCrossDrag - beforeCrossDrag, 1)
    XCTAssertEqual(deviceA.records[l4]?.listGroupInfo?.id, g1.id)
    XCTAssertEqual(deviceA.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id), [l2, l4, l1])

    let rejected = await server.rejectedUnsupportedSchema
    XCTAssertFalse(rejected)

    // Fresh Device B syncs from cloud and reconstructs groups and group memberships
    let deviceB = YunleTodoStore(
      defaults: defaultsB,
      vault: LocalVault(account: account),
      client: client,
      pendingDirectory: pendingDirB,
      reminders: TodoReminderScheduler(enabled: false)
    )
    deviceB.restore()
    let syncedB = await deviceB.sync()
    XCTAssertTrue(syncedB)
    XCTAssertEqual(Set(deviceB.listGroups.map(\.id)), Set([g1.id, g2.id]))
    XCTAssertEqual(
      Set(deviceB.lists.filter { $0.listGroupInfo?.id == g1.id }.map(\.id)),
      Set([l1, l2, l4])
    )
    XCTAssertEqual(deviceB.lists.filter { $0.listGroupInfo?.id == g2.id }.map(\.id), [l3])
  }

  @MainActor
  func testGroupConfigurationExportPreviewAndBatchApply() throws {
    let suite = "augma-todo-config-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let account = YunleAccount(
      uid: "config-user",
      label: "config-user",
      access: "access",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let store = YunleTodoStore(
      defaults: defaults,
      vault: LocalVault(account: account),
      client: YunleTodoClient { _ in throw URLError(.notConnectedToInternet) },
      pendingDirectory: pendingDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()

    let listWeChat = store.createList(title: "微信")!
    let listRedPacket = store.createList(title: "红包封面")!
    let listPay = store.createList(title: "微信支付")!
    let listMisc = store.createList(title: "个人杂项")!

    // Export -> pretty JSON -> decode round-trip
    let exported = store.exportGroupConfiguration()
    let exportedJSON = try exported.encodedPrettyJSON()
    let decodedExport = try TodoGroupConfiguration.decode(from: Data(exportedJSON.utf8))
    XCTAssertEqual(decodedExport.ungrouped.map(\.title).sorted(), ["个人杂项", "微信", "微信支付", "红包封面"])

    // Concise Microsoft To Do style JSON
    let conciseJSON = """
    {
      "groups": [
        {
          "name": "微信",
          "lists": ["微信", "红包封面", "未创建清单"]
        }
      ],
      "ungrouped": ["个人杂项"]
    }
    """
    let conciseConfig = try TodoGroupConfiguration.decode(from: Data(conciseJSON.utf8))
    let plan = store.previewGroupConfiguration(conciseConfig)
    XCTAssertEqual(plan.newGroupCount, 1)
    XCTAssertEqual(plan.matchedListCount, 3)
    XCTAssertEqual(plan.movedListCount, 2)
    XCTAssertEqual(plan.missingListTitles, ["未创建清单"])
    XCTAssertTrue(plan.hasChanges)

    // Apply without creating missing lists
    let firstResult = store.applyGroupConfiguration(conciseConfig, createMissingLists: false)
    XCTAssertEqual(firstResult.createdGroups, 1)
    XCTAssertEqual(firstResult.createdLists, 0)
    XCTAssertEqual(firstResult.skippedMissingLists, 1)

    let wechatGroup = try XCTUnwrap(store.listGroups.first(where: { $0.name == "微信" }))
    XCTAssertEqual(store.lists.filter { $0.listGroupInfo?.id == wechatGroup.id }.map(\.id), [listWeChat, listRedPacket])
    XCTAssertNil(store.records[listMisc]?.listGroupInfo)
    XCTAssertNotNil(store.records[listPay])

    // Apply with createMissingLists: true
    let secondResult = store.applyGroupConfiguration(conciseConfig, createMissingLists: true)
    XCTAssertEqual(secondResult.createdGroups, 0)
    XCTAssertEqual(secondResult.createdLists, 1)
    XCTAssertEqual(secondResult.skippedMissingLists, 0)

    let wechatMemberTitles = store.lists
      .filter { $0.listGroupInfo?.id == wechatGroup.id }
      .map(\.title)
    XCTAssertEqual(wechatMemberTitles, ["微信", "红包封面", "未创建清单"])

    for list in store.lists {
      XCTAssertNil(list.listSortOrder)
      XCTAssertNil(list.listGroupOrder)
    }
  }

  @MainActor
  func testMergeListToInboxMovesOpenAndCompletedTasksDeletesListAndResetsQuickCaptureSelection() async throws {
    actor MockMergeServer {
      private var storage: [UUID: YunleTodoRecord] = [:]
      private(set) var mutationLog: [(kind: YunleTodoRecord.Kind, id: UUID, isDelete: Bool, listIdPresent: Bool)] = []

      func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let uid = request.value(forHTTPHeaderField: "Authorization")?
          .replacingOccurrences(of: "Bearer access-", with: "") ?? "merge-user"
        let url = request.url!
        if request.httpMethod == "POST" {
          let mutation = try JSONDecoder().decode(YunleTodoMutation.self, from: request.httpBody ?? Data())
          mutationLog.append((
            kind: mutation.kind,
            id: mutation.id,
            isDelete: mutation.value == nil,
            listIdPresent: mutation.value?["listId"] != nil
          ))
          let nextVersion = (storage[mutation.id]?.version ?? 0) + 1
          let stored = YunleTodoRecord(
            id: mutation.id,
            kind: mutation.kind,
            version: nextVersion,
            value: mutation.value,
            deletedAt: mutation.value == nil ? "2026-12-01T12:00:00Z" : nil
          )
          storage[mutation.id] = stored
          struct Reply: Encodable { let record: YunleTodoRecord }
          let data = try JSONEncoder().encode(Reply(record: stored))
          let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Yunle-Todo-Subject": uid]
          )!
          return (data, response)
        } else {
          struct Page: Encodable {
            let records: [YunleTodoRecord]
            let cursor: String
            let hasMore: Bool
          }
          let all = storage.values.sorted { $0.id.uuidString < $1.id.uuidString }
          let page = Page(records: all, cursor: "1", hasMore: false)
          let data = try JSONEncoder().encode(page)
          let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Yunle-Todo-Subject": uid]
          )!
          return (data, response)
        }
      }
    }

    let suite = "augma-todo-merge-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let pendingDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: pendingDir)
      defaults.removePersistentDomain(forName: suite)
    }

    let account = YunleAccount(
      uid: "merge-user",
      label: "merge-user",
      access: "access-merge-user",
      refresh: "refresh",
      expires: .distantFuture,
      issuer: YunleTodoOAuth.issuer,
      clientID: YunleTodoOAuth.clientID
    )
    struct LocalVault: YunleAccountStorage {
      let account: YunleAccount
      func load() throws -> YunleAccount? { account }
      func save(_ account: YunleAccount) throws {}
      func remove() throws {}
    }

    let server = MockMergeServer()
    let client = YunleTodoClient { try await server.handle($0) }
    let store = YunleTodoStore(
      defaults: defaults,
      vault: LocalVault(account: account),
      client: client,
      pendingDirectory: pendingDir,
      reminders: TodoReminderScheduler(enabled: false)
    )
    store.restore()
    let now = Date(timeIntervalSince1970: 1_796_112_000)
    store.handleEnvironmentTimeChange(now: now)

    // Case 1: mergeListToInbox(..., deleteListAfter: false) keeps the emptied list
    let keepListID = try XCTUnwrap(store.createList(title: "Keep After Merge"))
    let keepOpenID = try XCTUnwrap(store.createTask(title: "Keep Open", listID: keepListID, now: now))
    let keepDoneID = try XCTUnwrap(store.createTask(title: "Keep Done", listID: keepListID, now: now))
    store.toggleCompletion(keepDoneID, now: now)
    XCTAssertEqual(store.totalTaskCount(forList: keepListID), 2)

    XCTAssertTrue(store.mergeListToInbox(keepListID, deleteListAfter: false))
    XCTAssertNotNil(store.records[keepListID])
    XCTAssertEqual(store.totalTaskCount(forList: keepListID), 0)
    XCTAssertNil(store.records[keepOpenID]?.listID)
    XCTAssertNil(store.records[keepDoneID]?.listID)

    let drainedKeep = await store.waitForQueueDrain()
    XCTAssertTrue(drainedKeep)

    // Case 2: mergeListToInbox(..., deleteListAfter: true) moves all tasks before deleting list & resets selectedListID
    let tasksListID = try XCTUnwrap(store.createList(title: "任务"))
    let openTaskID = try XCTUnwrap(store.createTask(title: "Migrated Open", listID: tasksListID, now: now))
    let doneTaskID = try XCTUnwrap(store.createTask(title: "Migrated Done", listID: tasksListID, now: now))
    store.toggleCompletion(doneTaskID, now: now)
    store.selectedListID = tasksListID.uuidString.lowercased()

    // Ensure create/toggle mutations drain first so merge sends fresh task patches followed by list delete
    let drainedPreMerge = await store.waitForQueueDrain()
    XCTAssertTrue(drainedPreMerge)
    let logCountBeforeMerge = await server.mutationLog.count

    XCTAssertTrue(store.mergeListToInbox(tasksListID, deleteListAfter: true))
    XCTAssertEqual(store.selectedListID, "")
    XCTAssertNil(store.records[tasksListID])
    XCTAssertNil(store.records[openTaskID]?.listID)
    XCTAssertNil(store.records[doneTaskID]?.listID)
    XCTAssertTrue(store.tasksForScope(.inbox, now: now).contains(where: { $0.id == openTaskID }))
    XCTAssertTrue(store.tasksForScope(.inbox, now: now).contains(where: { $0.id == doneTaskID }))

    let drainedMerge = await store.waitForQueueDrain()
    XCTAssertTrue(drainedMerge)
    let mergeMutations = Array((await server.mutationLog).dropFirst(logCountBeforeMerge))
    XCTAssertEqual(mergeMutations.count, 3)
    XCTAssertEqual(Set(mergeMutations.prefix(2).map(\.id)), Set([openTaskID, doneTaskID]))
    XCTAssertTrue(mergeMutations.prefix(2).allSatisfy { $0.kind == .task && !$0.isDelete && !$0.listIdPresent })
    XCTAssertEqual(mergeMutations.last?.kind, .list)
    XCTAssertEqual(mergeMutations.last?.id, tasksListID)
    XCTAssertEqual(mergeMutations.last?.isDelete, true)

    // Case 3: deleteList on emptied list resets quick-capture selectedListID
    store.selectedListID = keepListID.uuidString.lowercased()
    store.deleteList(keepListID)
    XCTAssertEqual(store.selectedListID, "")
    XCTAssertNil(store.records[keepListID])
    let drainedDelete = await store.waitForQueueDrain()
    XCTAssertTrue(drainedDelete)
  }

  @MainActor
  func testFocusScopeRoutesInboxTasksToInboxAndOrphanedTasksToAll() {
    let validListID = UUID()
    let deletedListID = UUID()
    let missingListID = UUID()

    let records: [UUID: YunleTodoRecord] = [
      validListID: YunleTodoRecord(id: validListID, kind: .list, version: 1, value: ["title": .string("Work")], deletedAt: nil),
      deletedListID: YunleTodoRecord(id: deletedListID, kind: .list, version: 2, value: ["title": .string("Old")], deletedAt: "2026-12-01T10:00:00Z"),
    ]

    let listedTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: ["title": .string("Listed"), "listId": .string(validListID.uuidString.lowercased())],
      deletedAt: nil
    )
    let inboxTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: ["title": .string("Inbox")],
      deletedAt: nil
    )
    let deletedListTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: ["title": .string("DeletedList"), "listId": .string(deletedListID.uuidString.lowercased())],
      deletedAt: nil
    )
    let missingListTask = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 1,
      value: ["title": .string("MissingList"), "listId": .string(missingListID.uuidString.lowercased())],
      deletedAt: nil
    )

    XCTAssertEqual(YunleTodoView.focusScope(for: listedTask, records: records), .list(validListID))
    XCTAssertEqual(YunleTodoView.focusScope(for: inboxTask, records: records), .inbox)
    XCTAssertEqual(YunleTodoView.focusScope(for: deletedListTask, records: records), .all)
    XCTAssertEqual(YunleTodoView.focusScope(for: missingListTask, records: records), .all)
  }

  func testCompactPanelListMenuSectionsPreserveGroupOrderAndIncludeOrphanedLists() {
    let group1 = TodoListGroup(id: "g1", name: "Work", order: 0, isExpanded: true)
    let emptyGroup = TodoListGroup(id: "g-empty", name: "Empty", order: 1, isExpanded: true)
    let group2 = TodoListGroup(id: "g2", name: "Life", order: 2, isExpanded: false)

    let workList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: ["title": .string("Augma"), "group": group1.groupJSON],
      deletedAt: nil
    )
    let lifeList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: ["title": .string("Errands"), "group": group2.groupJSON],
      deletedAt: nil
    )
    let ungroupedList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: ["title": .string("General")],
      deletedAt: nil
    )
    let orphanedList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: ["title": .string("Orphaned"), "group": .object(["id": .string("missing-group"), "name": .string("Old")])],
      deletedAt: nil
    )

    let sections = TodoCompactPanelView.listMenuSections(
      groups: [group1, emptyGroup, group2],
      lists: [workList, lifeList, ungroupedList, orphanedList]
    )

    XCTAssertEqual(sections.grouped.map(\.id), ["g1", "g2"])
    XCTAssertEqual(sections.grouped.first?.lists.map(\.id), [workList.id])
    XCTAssertEqual(sections.grouped.last?.lists.map(\.id), [lifeList.id])
    XCTAssertEqual(sections.ungrouped.map(\.id), [ungroupedList.id, orphanedList.id])
  }

  func testCompactPanelSanitizedScopePreservesPreloadAndResetsDeletedList() {
    let validList = YunleTodoRecord(
      id: UUID(),
      kind: .list,
      version: 1,
      value: ["title": .string("Projects")],
      deletedAt: nil
    )
    let removedListID = UUID()

    XCTAssertEqual(TodoCompactPanelView.sanitizedScope(.important, lists: [], hasInitialData: true), .important)
    XCTAssertEqual(TodoCompactPanelView.sanitizedScope(.list(validList.id), lists: [validList], hasInitialData: true), .list(validList.id))
    XCTAssertEqual(TodoCompactPanelView.sanitizedScope(.list(removedListID), lists: [], hasInitialData: false), .list(removedListID))
    XCTAssertEqual(TodoCompactPanelView.sanitizedScope(.list(removedListID), lists: [validList], hasInitialData: true), .myDay)
  }

  func testStandalonePendingScopeResolutionHandlesSmartScopesCachedAndSyncedLists() {
    let validListID = UUID()
    let deletedListID = UUID()
    let missingListID = UUID()

    let records: [UUID: YunleTodoRecord] = [
      validListID: YunleTodoRecord(id: validListID, kind: .list, version: 1, value: ["title": .string("Work")], deletedAt: nil),
      deletedListID: YunleTodoRecord(id: deletedListID, kind: .list, version: 2, value: ["title": .string("Old")], deletedAt: "2026-12-01T00:00:00Z"),
    ]

    XCTAssertEqual(YunleTodoView.resolvedPendingScope(.planned, records: [:], hasSynced: false), .planned)
    XCTAssertEqual(YunleTodoView.resolvedPendingScope(.inbox, records: [:], hasSynced: false), .inbox)
    XCTAssertEqual(YunleTodoView.resolvedPendingScope(.list(validListID), records: records, hasSynced: false), .list(validListID))
    XCTAssertNil(YunleTodoView.resolvedPendingScope(.list(missingListID), records: records, hasSynced: false))
    XCTAssertEqual(YunleTodoView.resolvedPendingScope(.list(missingListID), records: records, hasSynced: true), .all)
    XCTAssertEqual(YunleTodoView.resolvedPendingScope(.list(deletedListID), records: records, hasSynced: true), .all)
  }

  func testYunleTodoWebURLPointsToTodoYunleFun() {
    XCTAssertEqual(YunleTodoClient.web.absoluteString, "https://todo.yunle.fun")
  }

  func testCloudAttachmentDecodingSanitizationAndSearch() {
    let validSHA = String(repeating: "a", count: 64)
    let task = YunleTodoRecord(
      id: UUID(),
      kind: .task,
      version: 2,
      value: [
        "title": .string("Review design"),
        "attachments": .array([
          .object([
            "id": .string("att-1"),
            "name": .string("../../screenshots/mock.png"),
            "contentType": .string("image/png"),
            "size": .number(1024),
            "sha256": .string(validSHA.uppercased()),
            "width": .number(800),
            "height": .number(600),
          ]),
          .object([
            "id": .string("att-2"),
            "name": .string(".."),
            "contentType": .string("image/jpeg"),
            "size": .number(512),
            "sha256": .string(validSHA),
          ]),
          .object([
            "id": .string("att-bad-sha"),
            "name": .string("bad.png"),
            "contentType": .string("image/png"),
            "size": .number(512),
            "sha256": .string("not-hex"),
          ]),
          .object([
            "id": .string("att-zero-size"),
            "name": .string("zero.png"),
            "contentType": .string("image/png"),
            "size": .number(0),
            "sha256": .string(validSHA),
          ]),
          .object([
            "id": .string("att%20bad"),
            "name": .string("badid.png"),
            "contentType": .string("image/png"),
            "size": .number(100),
            "sha256": .string(validSHA),
          ]),
          .object(["name": .string("missing-id.png")]),
        ]),
      ],
      deletedAt: nil
    )

    let parsed = task.cloudAttachments
    XCTAssertEqual(parsed.count, 2)
    XCTAssertEqual(parsed[0].id, "att-1")
    XCTAssertEqual(parsed[0].filename, "mock.png")
    XCTAssertEqual(parsed[0].normalizedSHA256, validSHA)
    XCTAssertEqual(parsed[0].width, 800)
    XCTAssertEqual(parsed[0].height, 600)
    XCTAssertTrue(parsed[0].isImage)
    XCTAssertEqual(parsed[0].validatedExtension, "png")

    XCTAssertEqual(parsed[1].filename, String(appLocalized: "图片附件"))
    XCTAssertEqual(parsed[1].utType, .jpeg)
    XCTAssertEqual(parsed[1].validatedExtension, "jpeg")

    let match = TodoSearchEngine.match(
      record: task,
      query: "mock.png",
      listTitle: "Inbox",
      attachmentNames: parsed.map(\.filename)
    )
    XCTAssertTrue(match.matched)
  }

  func testImagePreparerHandlesPNGPassthroughTIFFConversionEXIFAndLimits() throws {
    let pngData = makeTestPNG(width: 120, height: 80)
    let preparedPNG = try TodoImagePreparer.prepare(data: pngData, suggestedFilename: "../clip/shot.png")
    XCTAssertEqual(preparedPNG.data, pngData)
    XCTAssertEqual(preparedPNG.contentType, "image/png")
    XCTAssertEqual(preparedPNG.filename, "shot.png")
    XCTAssertEqual(preparedPNG.width, 120)
    XCTAssertEqual(preparedPNG.height, 80)
    XCTAssertEqual(preparedPNG.sha256, sha256Hex(pngData))
    XCTAssertTrue(TodoImagePreparer.isSupportedDownloadedImage(pngData, expectedContentType: "image/png"))
    XCTAssertFalse(TodoImagePreparer.isSupportedDownloadedImage(pngData, expectedContentType: "image/jpeg"))
    XCTAssertFalse(TodoImagePreparer.isSupportedDownloadedImage(Data("not-an-image".utf8), expectedContentType: "image/png"))
    let truncatedPNG = Data(pngData.prefix(max(1, pngData.count - 20)))
    let truncatedSource = CGImageSourceCreateWithData(truncatedPNG as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    let truncatedProps = truncatedSource.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
    XCTAssertEqual(truncatedProps?[kCGImagePropertyPixelWidth] as? Int, 120)
    XCTAssertEqual(truncatedProps?[kCGImagePropertyPixelHeight] as? Int, 80)
    XCTAssertFalse(TodoImagePreparer.isSupportedDownloadedImage(truncatedPNG, expectedContentType: "image/png"))

    let tiffData = makeTestTIFF(width: 90, height: 50)
    let preparedFromTIFF = try TodoImagePreparer.prepare(data: tiffData)
    XCTAssertEqual(preparedFromTIFF.contentType, "image/png")
    XCTAssertTrue(preparedFromTIFF.filename.hasPrefix("pasted-"))
    XCTAssertTrue(preparedFromTIFF.filename.hasSuffix(".png"))
    XCTAssertEqual(preparedFromTIFF.width, 90)
    XCTAssertEqual(preparedFromTIFF.height, 50)
    XCTAssertLessThanOrEqual(preparedFromTIFF.size, TodoCloudAttachment.maxUploadBytes)

    // EXIF orientation 6 swaps pixel width & height.
    let orientedJPEG = try makeOrientedJPEG(width: 100, height: 60, orientation: 6)
    let preparedOriented = try TodoImagePreparer.prepare(data: orientedJPEG)
    XCTAssertEqual(preparedOriented.contentType, "image/jpeg")
    XCTAssertEqual(preparedOriented.width, 60)
    XCTAssertEqual(preparedOriented.height, 100)

    XCTAssertThrowsError(try TodoImagePreparer.prepare(data: Data("not-an-image".utf8))) { error in
      XCTAssertEqual(error as? TodoImagePreparationError, .invalidImage)
    }

    let oversized = Data(repeating: 0, count: YunleMigrationFile.maxPreviewBytes + 1)
    XCTAssertThrowsError(try TodoImagePreparer.prepare(data: oversized)) { error in
      XCTAssertEqual(error as? TodoImagePreparationError, .inputTooLarge)
    }
  }

  @MainActor
  func testClipboardExtractionAndPasteMonitorInterceptionRules() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let pngData = makeTestPNG(width: 32, height: 32)
    pasteboard.clearContents()
    let imageItem = NSPasteboardItem()
    imageItem.setData(pngData, forType: .png)
    XCTAssertTrue(pasteboard.writeObjects([imageItem]))

    XCTAssertEqual(TodoImagePreparer.extractClipboardRawInputs(from: pasteboard, requireImageOnly: true).count, 1)

    // Mixed image + plain text, whitespace-only text, RTF, or HTML: skip when cursor is inside a text field.
    for (pbType, value) in [
      (NSPasteboard.PasteboardType.string, Data("caption text".utf8)),
      (NSPasteboard.PasteboardType.string, Data("   \n".utf8)),
      (NSPasteboard.PasteboardType.rtf, Data("{\\rtf1 hello}".utf8)),
      (NSPasteboard.PasteboardType.html, Data("<p>hello</p>".utf8)),
    ] {
      pasteboard.clearContents()
      let mixedItem = NSPasteboardItem()
      mixedItem.setData(pngData, forType: .png)
      mixedItem.setData(value, forType: pbType)
      XCTAssertTrue(pasteboard.writeObjects([mixedItem]))

      XCTAssertTrue(TodoImagePreparer.extractClipboardRawInputs(from: pasteboard, requireImageOnly: true).isEmpty)
      XCTAssertEqual(TodoImagePreparer.extractClipboardRawInputs(from: pasteboard, requireImageOnly: false).count, 1)
    }

    // File URL pointing to an image file on disk.
    let tempFile = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
    try pngData.write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }
    pasteboard.clearContents()
    XCTAssertTrue(pasteboard.writeObjects([tempFile as NSURL]))
    XCTAssertEqual(TodoImagePreparer.extractClipboardRawInputs(from: pasteboard, requireImageOnly: true).count, 1)

    // Real AppKit window + Coordinator routing: search field editor, text view, repeat suppression, & pure image paste.
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    let anchorView = TodoImagePasteMonitor.MonitorAnchorView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
    let searchField = NSSearchField(frame: NSRect(x: 10, y: 10, width: 160, height: 24))
    let textView = NSTextView(frame: NSRect(x: 10, y: 44, width: 160, height: 40))
    window.contentView?.addSubview(anchorView)
    anchorView.addSubview(searchField)
    anchorView.addSubview(textView)

    var pasteEvents: [[TodoClipboardRawInput]] = []
    var pasteExceededFlags: [Bool] = []
    var pasteTooLargeErrors: [TodoImagePreparationError?] = []
    var maxPasteCount: Int? = TodoCloudAttachment.maxAttachmentsPerTask
    let coordinator = TodoImagePasteMonitor.Coordinator(
      isEnabled: true,
      maxInputCount: { maxPasteCount }
    ) { inputs, exceeded, tooLargeError in
      pasteEvents.append(inputs)
      pasteExceededFlags.append(exceeded)
      pasteTooLargeErrors.append(tooLargeError)
    }
    coordinator.hostView = anchorView
    coordinator.hostWindow = window

    pasteboard.clearContents()
    let pasteItem = NSPasteboardItem()
    pasteItem.setData(pngData, forType: .png)
    XCTAssertTrue(pasteboard.writeObjects([pasteItem]))

    let cmdVEvent = try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: .command,
      timestamp: 0,
      windowNumber: window.windowNumber,
      context: nil,
      characters: "v",
      charactersIgnoringModifiers: "v",
      isARepeat: false,
      keyCode: 9
    ))
    let repeatCmdVEvent = try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: .command,
      timestamp: 0,
      windowNumber: window.windowNumber,
      context: nil,
      characters: "v",
      charactersIgnoringModifiers: "v",
      isARepeat: true,
      keyCode: 9
    ))

    // 1. Search field editor focused -> never intercepts ⌘V even with pure image on clipboard.
    XCTAssertTrue(window.makeFirstResponder(searchField))
    let searchEditor = try XCTUnwrap(window.firstResponder)
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(searchField).isSearchField, true)
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(searchEditor).isSearchField, true)
    XCTAssertNotNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertTrue(pasteEvents.isEmpty)

    // 1b. Embedded search TextField ("todo-embedded-search") focused -> never intercepts ⌘V even with pure image.
    let embeddedSearchField = NSTextField(frame: NSRect(x: 180, y: 10, width: 120, height: 24))
    embeddedSearchField.setAccessibilityIdentifier("todo-embedded-search")
    anchorView.addSubview(embeddedSearchField)
    XCTAssertTrue(window.makeFirstResponder(embeddedSearchField))
    let embeddedSearchEditor = try XCTUnwrap(window.firstResponder)
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(embeddedSearchField).isSearchField, true)
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(embeddedSearchEditor).isSearchField, true)
    XCTAssertNotNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertTrue(pasteEvents.isEmpty)

    // 2. Text view focused with pure image -> intercepts; with repeat -> ignores; with mixed text -> lets text view paste.
    XCTAssertTrue(window.makeFirstResponder(textView))
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(textView).isSearchField, false)
    XCTAssertEqual(TodoImagePasteMonitor.classifyResponder(textView).isTextInput, true)
    XCTAssertNotNil(coordinator.processKeyDown(repeatCmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 1)

    pasteboard.clearContents()
    let mixedPaste = NSPasteboardItem()
    mixedPaste.setData(pngData, forType: .png)
    mixedPaste.setString("text", forType: .string)
    XCTAssertTrue(pasteboard.writeObjects([mixedPaste]))
    XCTAssertNotNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 1)

    // 3. Non-text responder (window) with image+text -> intercepts; disabled -> ignores.
    XCTAssertTrue(window.makeFirstResponder(window))
    XCTAssertNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 2)
    coordinator.isEnabled = false
    XCTAssertNotNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 2)

    // 4. maxInputCount == 0 with image on clipboard consumes shortcut and reports exceededLimit without reading bytes.
    coordinator.isEnabled = true
    maxPasteCount = 0
    XCTAssertNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 3)
    XCTAssertTrue(pasteEvents[2].isEmpty)
    XCTAssertEqual(pasteExceededFlags, [false, false, true])
    XCTAssertEqual(pasteTooLargeErrors, [nil, nil, nil])

    // 5. maxInputCount == nil (e.g. task remotely tombstoned before SwiftUI refreshes isEnabled) returns event unconsumed.
    maxPasteCount = nil
    XCTAssertNotNil(coordinator.processKeyDown(cmdVEvent, requireKeyWindow: false, pasteboard: pasteboard))
    XCTAssertEqual(pasteEvents.count, 3)

    // Responder & key interception rules.
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: false,
        isVisible: true,
        isRepeat: false,
        modifierFlags: [.command, .capsLock],
        charactersIgnoringModifiers: "V",
        isSearchFieldResponder: false,
        isTextInputResponder: false
      ),
      .pasteImages(requireImageOnly: false)
    )
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: false,
        isVisible: true,
        isRepeat: false,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "v",
        isSearchFieldResponder: false,
        isTextInputResponder: true
      ),
      .pasteImages(requireImageOnly: true)
    )
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: false,
        isVisible: true,
        isRepeat: true,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "v",
        isSearchFieldResponder: false,
        isTextInputResponder: false
      ),
      .ignore
    )
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: false,
        isVisible: true,
        isRepeat: false,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "v",
        isSearchFieldResponder: true,
        isTextInputResponder: true
      ),
      .ignore
    )
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: true,
        isVisible: true,
        isRepeat: false,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "v",
        isSearchFieldResponder: false,
        isTextInputResponder: false
      ),
      .ignore
    )
    XCTAssertEqual(
      TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: true,
        matchesWindow: true,
        isKeyWindow: true,
        hasAttachedSheet: false,
        isVisible: true,
        isRepeat: false,
        modifierFlags: [.command, .shift],
        charactersIgnoringModifiers: "v",
        isSearchFieldResponder: false,
        isTextInputResponder: false
      ),
      .ignore
    )
  }

  @MainActor
  func testQuickLookRequestTokenCancellationAndBoundedBulkAdmission() async throws {
    let pngData = makeTestPNG(width: 24, height: 24)
    let taskID = UUID()
    let sha = sha256Hex(pngData)
    let cloud = try XCTUnwrap(TodoCloudAttachment(json: .object([
      "id": .string("att-ql"),
      "name": .string("ql.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(pngData.count)),
      "sha256": .string(sha),
      "width": .number(24),
      "height": .number(24),
    ])))
    XCTAssertEqual(cloud.width, 24)
    XCTAssertEqual(cloud.height, 24)
    XCTAssertNil(TodoCloudAttachment(json: .object([
      "id": .string("att-frac-size"),
      "name": .string("ql.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(string: "12.5")!),
      "sha256": .string(sha),
    ])))
    XCTAssertNil(TodoCloudAttachment(json: .object([
      "id": .string("att-frac-w"),
      "name": .string("ql.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(pngData.count)),
      "sha256": .string(sha),
      "width": .number(Decimal(string: "10.5")!),
    ])))
    XCTAssertNil(TodoCloudAttachment(json: .object([
      "id": .string("att-frac-h"),
      "name": .string("ql.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(pngData.count)),
      "sha256": .string(sha),
      "height": .number(Decimal(string: "20.25")!),
    ])))
    let item = TodoAttachmentItem(taskID: taskID, cloud: cloud)

    let owner = UUID()
    let previewer = TodoAttachmentPreviewer.shared
    previewer.invalidateSession()
    defer { previewer.invalidateSession() }

    // Cancelled request token throws CancellationError before writing plaintext file.
    let token = previewer.beginQuickLookRequest(for: owner)
    previewer.cancelQuickLookRequests(for: owner)
    XCTAssertThrowsError(try previewer.prepareQuickLookURL(for: item, bytes: pngData, ownerID: owner, requestToken: token)) { err in
      XCTAssertTrue(err is CancellationError)
    }

    // Revoked attachment also throws CancellationError.
    let validToken = previewer.beginQuickLookRequest(for: owner)
    previewer.revokeAttachment(item.id, ownerID: owner)
    XCTAssertThrowsError(try previewer.prepareQuickLookURL(for: item, bytes: pngData, ownerID: owner, requestToken: validToken)) { err in
      XCTAssertTrue(err is CancellationError)
    }

    // Lightbox Copy/Export helper binds loaded image to its item ID, blocks pending deletes (ref-counted), and preserves deletes on migration reload.
    previewer.invalidateSession()
    let cloudB = try XCTUnwrap(TodoCloudAttachment(json: .object([
      "id": .string("att-ql-b"),
      "name": .string("b.png"),
      "contentType": .string("image/png"),
      "size": .number(Decimal(pngData.count)),
      "sha256": .string(sha),
    ])))
    let itemB = TodoAttachmentItem(taskID: taskID, cloud: cloudB)
    XCTAssertTrue(TodoImageLightboxView.canCopy(
      item: item,
      loadedAttachmentID: item.id,
      revokedIDs: previewer.revokedAttachmentIDs,
      deletingIDs: previewer.deletingAttachmentIDs,
      canExport: true
    ))
    XCTAssertFalse(TodoImageLightboxView.canCopy(
      item: itemB,
      loadedAttachmentID: item.id,
      revokedIDs: previewer.revokedAttachmentIDs,
      deletingIDs: previewer.deletingAttachmentIDs,
      canExport: true
    ))
    let genBeforeDelete = previewer.deleteEndGenerations[item.id] ?? 0
    previewer.beginPendingDelete(item.id)
    previewer.beginPendingDelete(item.id)
    XCTAssertTrue(previewer.deletingAttachmentIDs.contains(item.id))
    XCTAssertFalse(TodoImageLightboxView.canCopy(
      item: item,
      loadedAttachmentID: item.id,
      revokedIDs: previewer.revokedAttachmentIDs,
      deletingIDs: previewer.deletingAttachmentIDs,
      canExport: true
    ))
    previewer.invalidateMigrationSession()
    XCTAssertTrue(previewer.deletingAttachmentIDs.contains(item.id))
    previewer.endPendingDelete(item.id)
    XCTAssertTrue(previewer.deletingAttachmentIDs.contains(item.id))
    XCTAssertEqual(previewer.deleteEndGenerations[item.id] ?? 0, genBeforeDelete)
    previewer.endPendingDelete(item.id)
    XCTAssertFalse(previewer.deletingAttachmentIDs.contains(item.id))
    let genAfterDelete = previewer.deleteEndGenerations[item.id] ?? 0
    XCTAssertEqual(genAfterDelete, genBeforeDelete + 1)

    // Same-frame begin+end advance generation monotonically so coalesced deletes still trigger lightbox reload.
    previewer.beginPendingDelete(item.id)
    previewer.endPendingDelete(item.id)
    let genAfterFastDelete = previewer.deleteEndGenerations[item.id] ?? 0
    XCTAssertEqual(genAfterFastDelete, genAfterDelete + 1)
    XCTAssertTrue(TodoImageLightboxView.shouldReloadAfterDeleteGenerationChanged(
      currentID: item.id,
      loadedAttachmentID: nil,
      oldGenerations: [item.id: genAfterDelete],
      newGenerations: [item.id: genAfterFastDelete],
      revokedIDs: []
    ))
    XCTAssertFalse(TodoImageLightboxView.shouldReloadAfterDeleteGenerationChanged(
      currentID: item.id,
      loadedAttachmentID: item.id,
      oldGenerations: [item.id: genAfterDelete],
      newGenerations: [item.id: genAfterFastDelete],
      revokedIDs: []
    ))
    XCTAssertFalse(TodoImageLightboxView.canCopy(
      item: item,
      loadedAttachmentID: item.id,
      revokedIDs: previewer.revokedAttachmentIDs,
      deletingIDs: previewer.deletingAttachmentIDs,
      canExport: false
    ))

    // Migration invalidation must preserve pending cloud deletes, deleteEndGenerations, AND in-flight cloud image decodes.
    previewer.beginPendingDelete(item.id)
    var resumeLoader: CheckedContinuation<Data, Never>?
    var loaderStarted: CheckedContinuation<Void, Never>?
    let cloudDecodeTask = Task { @MainActor in
      try await previewer.loadFullImage(for: item) {
        await withCheckedContinuation { cont in
          resumeLoader = cont
          loaderStarted?.resume()
          loaderStarted = nil
        }
      }
    }
    if resumeLoader == nil {
      await withCheckedContinuation { loaderStarted = $0 }
    }
    previewer.invalidateMigrationSession()
    XCTAssertTrue(previewer.deletingAttachmentIDs.contains(item.id))
    XCTAssertEqual(previewer.deleteEndGenerations[item.id] ?? 0, genAfterFastDelete)
    resumeLoader?.resume(returning: pngData)
    let decodedCloud = try await cloudDecodeTask.value
    XCTAssertEqual(Int(decodedCloud.size.width), 24)
    previewer.endPendingDelete(item.id)

    // Migration invalidation must invalidate pending migration Quick Look requests while keeping cloud Quick Look requests valid.
    let migrationFile = YunleMigrationFile(
      id: "mig-ql",
      name: "ql.png",
      contentBytes: pngData.base64EncodedString(),
      sha256: sha,
      size: pngData.count
    )
    let migrationItem = TodoAttachmentItem(taskID: taskID, file: migrationFile)
    let qlTokenAfterRelink = previewer.beginQuickLookRequest(for: owner)
    previewer.invalidateMigrationSession()
    XCTAssertThrowsError(try previewer.prepareQuickLookURL(for: migrationItem, bytes: pngData, ownerID: owner, requestToken: qlTokenAfterRelink)) { err in
      XCTAssertTrue(err is CancellationError)
    }
    let cloudQLURL = try previewer.prepareQuickLookURL(for: item, bytes: pngData, ownerID: owner, requestToken: qlTokenAfterRelink)
    XCTAssertTrue(FileManager.default.fileExists(atPath: cloudQLURL.path))

    // Displaying A while B is pending: revoking A closes A without dropping B; revoking C preserves A.
    var qlState = TodoQuickLookPresentationState()
    let urlA = URL(fileURLWithPath: "/tmp/ql-a.png")
    let urlB = URL(fileURLWithPath: "/tmp/ql-b.png")
    let tokenA = UUID()
    let tokenB = UUID()
    qlState.beginRequest(attachmentID: "att-a", token: tokenA)
    XCTAssertTrue(qlState.completeRequest(token: tokenA, attachmentID: "att-a", taskID: taskID, url: urlA))
    qlState.beginRequest(attachmentID: "att-b", token: tokenB)

    let effectsRevokeA = qlState.applyRevocations(["att-a"])
    XCTAssertTrue(effectsRevokeA.clearDisplayed)
    XCTAssertFalse(effectsRevokeA.cancelPending)
    XCTAssertNil(qlState.quickLookURL)
    XCTAssertNil(qlState.displayedAttachmentID)
    XCTAssertEqual(qlState.pendingAttachmentID, "att-b")
    XCTAssertEqual(qlState.pendingRequestToken, tokenB)

    XCTAssertTrue(qlState.completeRequest(token: tokenB, attachmentID: "att-b", taskID: taskID, url: urlB))
    let tokenC = UUID()
    qlState.beginRequest(attachmentID: "att-c", token: tokenC)
    let effectsRevokeC = qlState.applyRevocations(["att-c"])
    XCTAssertTrue(effectsRevokeC.cancelPending)

    // Thumbnail load state keeps replacement image intact if an older cancelled request unwinds late with nil,
    // and clears stale image when switching to a different attachment key.
    var thumbState = TodoThumbnailLoadState()
    let nsImg = NSImage(size: NSSize(width: 12, height: 12))
    let thumbToken1 = thumbState.beginRequest(for: "u:k:att-1")
    let thumbToken2 = thumbState.beginRequest(for: "u:k:att-1")
    XCTAssertTrue(thumbState.completeRequest(token: thumbToken2, key: "u:k:att-1", image: nsImg, isCancelled: false))
    XCTAssertFalse(thumbState.completeRequest(token: thumbToken1, key: "u:k:att-1", image: nil, isCancelled: true))
    XCTAssertFalse(thumbState.completeRequest(token: thumbToken1, key: "u:k:att-1", image: nil, isCancelled: false))
    XCTAssertTrue(thumbState.image === nsImg)
    let thumbToken3 = thumbState.beginRequest(for: "u:k:att-2")
    XCTAssertNil(thumbState.image)
    XCTAssertFalse(thumbState.completeRequest(token: thumbToken3, key: "u:k:att-2", image: nsImg, isCancelled: true))
    XCTAssertNil(thumbState.image)
    XCTAssertNil(thumbState.loadedKey)
    XCTAssertFalse(thumbState.completeRequest(token: thumbToken3, key: "u:k:other", image: nsImg, isCancelled: false))
    XCTAssertNil(thumbState.image)
    XCTAssertNil(thumbState.loadedKey)
    XCTAssertFalse(thumbState.completeRequest(token: thumbToken3, key: "u:k:att-2", image: nil, isCancelled: false))
    XCTAssertNil(thumbState.image)
    XCTAssertFalse(effectsRevokeC.clearDisplayed)
    XCTAssertEqual(qlState.displayedAttachmentID, "att-b")
    XCTAssertEqual(qlState.quickLookURL, urlB)

    // Quick Look & Save As error surfacing guards suppress late alerts on deleted tasks,
    // revoked attachments, non-exportable attachments (pending DELETE), and superseded Quick Look requests.
    XCTAssertTrue(YunleTodoView.shouldSurfaceQuickLookError(
      sessionMatches: true,
      isTaskLive: true,
      isActiveRequest: true,
      isRevoked: false,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceQuickLookError(
      sessionMatches: true,
      isTaskLive: false,
      isActiveRequest: true,
      isRevoked: false,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceQuickLookError(
      sessionMatches: true,
      isTaskLive: true,
      isActiveRequest: false,
      isRevoked: false,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceQuickLookError(
      sessionMatches: true,
      isTaskLive: true,
      isActiveRequest: true,
      isRevoked: true,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceQuickLookError(
      sessionMatches: true,
      isTaskLive: true,
      isActiveRequest: true,
      isRevoked: false,
      canExport: false
    ))
    XCTAssertTrue(YunleTodoView.shouldSurfaceSaveAttachmentError(
      sessionMatches: true,
      isTaskLive: true,
      isRevoked: false,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceSaveAttachmentError(
      sessionMatches: true,
      isTaskLive: false,
      isRevoked: false,
      canExport: true
    ))
    XCTAssertFalse(YunleTodoView.shouldSurfaceSaveAttachmentError(
      sessionMatches: true,
      isTaskLive: true,
      isRevoked: false,
      canExport: false
    ))

    // TodoPendingIntakeBatch clears slot references on take/takeRemaining so byte release tracks discard.
    let batchTracker = TodoPendingIntakeBatch([pngData, Data([1, 2]), Data([3, 4])])
    XCTAssertEqual(batchTracker.take(at: 0), pngData)
    XCTAssertNil(batchTracker.take(at: 0))
    XCTAssertEqual(batchTracker.takeRemaining(from: 1).count, 2)
    XCTAssertTrue(batchTracker.takeRemaining(from: 0).isEmpty)

    // Bounded bulk admission slices excess inputs before file loading.
    let bulkInputs: [TodoClipboardRawInput] = (0..<10).map { _ in .data(pngData, .png) }
    let admitted = YunleTodoView.admitClipboardInputs(bulkInputs, remainingCapacity: 3)
    XCTAssertEqual(admitted.admitted.count, 3)
    XCTAssertTrue(admitted.exceededLimit)

    let fullAdmitted = YunleTodoView.admitClipboardInputs(bulkInputs, remainingCapacity: 0)
    XCTAssertTrue(fullAdmitted.admitted.isEmpty)
    XCTAssertTrue(fullAdmitted.exceededLimit)

    // Bounded FileHandle read rejects >32 MiB and non-regular directory URLs.
    let tempDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    XCTAssertThrowsError(try TodoImagePreparer.prepare(fileURL: tempDir)) { err in
      XCTAssertEqual(err as? TodoImagePreparationError, .unsupportedFormat)
    }

    let hugeFile = tempDir.appending(path: "huge.png")
    FileManager.default.createFile(atPath: hugeFile.path, contents: nil)
    let handle = try FileHandle(forWritingTo: hugeFile)
    try handle.truncate(atOffset: UInt64(YunleMigrationFile.maxPreviewBytes + 1))
    try handle.close()
    XCTAssertThrowsError(try TodoImagePreparer.prepare(fileURL: hugeFile)) { err in
      XCTAssertEqual(err as? TodoImagePreparationError, .inputTooLarge)
    }
  }

  @MainActor
  func testClipboardBatchAndItemProviderBoundedPreparation() async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let pngData = makeTestPNG(width: 24, height: 24)
    let items: [NSPasteboardItem] = (0..<4).map { _ in
      let item = NSPasteboardItem()
      item.setData(pngData, forType: .png)
      return item
    }
    pasteboard.clearContents()
    XCTAssertTrue(pasteboard.writeObjects(items))

    let capped = TodoImagePreparer.extractClipboardBatch(from: pasteboard, requireImageOnly: false, maxCount: 2)
    XCTAssertEqual(capped.inputs.count, 2)
    XCTAssertTrue(capped.exceededLimit)

    let zeroCap = TodoImagePreparer.extractClipboardBatch(from: pasteboard, requireImageOnly: false, maxCount: 0)
    XCTAssertTrue(zeroCap.inputs.isEmpty)
    XCTAssertTrue(zeroCap.exceededLimit)

    // prepareFromItemProvider: file URL item provider, in-memory image provider, and oversized file rejection.
    let tempDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let goodFile = tempDir.appending(path: "drop.png")
    try pngData.write(to: goodFile)
    let fileProvider = NSItemProvider(contentsOf: goodFile)!
    let fileResult = await TodoImagePreparer.prepareFromItemProvider(fileProvider, usedFilenames: [])
    let preparedFile = try XCTUnwrap(fileResult).get().0
    XCTAssertEqual(preparedFile.filename, "drop.png")
    XCTAssertEqual(preparedFile.contentType, "image/png")

    let dataProvider = NSItemProvider()
    dataProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
      completion(pngData, nil)
      return nil
    }
    let dataResult = await TodoImagePreparer.prepareFromItemProvider(dataProvider, usedFilenames: [])
    let preparedData = try XCTUnwrap(dataResult).get().0
    XCTAssertEqual(preparedData.contentType, "image/png")

    // If loadFileRepresentation yields nil, startItemProviderLoad fails cleanly with invalidImage without falling back to unbounded in-memory loads.
    let nilFileProvider = NSItemProvider()
    nilFileProvider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { completion in
      completion(nil, false, nil)
      return nil
    }
    let nilFileResult = await TodoImagePreparer.prepareFromItemProvider(nilFileProvider, usedFilenames: [])
    switch nilFileResult {
    case .failure(let err):
      XCTAssertEqual(err as? TodoImagePreparationError, .invalidImage)
    default:
      XCTFail("Expected nil loadFileRepresentation to fail with invalidImage")
    }

    let hugeFile = tempDir.appending(path: "huge-drop.png")
    FileManager.default.createFile(atPath: hugeFile.path, contents: nil)
    let handle = try FileHandle(forWritingTo: hugeFile)
    try handle.truncate(atOffset: UInt64(YunleMigrationFile.maxPreviewBytes + 1))
    try handle.close()
    let hugeProvider = NSItemProvider(contentsOf: hugeFile)!
    let hugeResult = await TodoImagePreparer.prepareFromItemProvider(hugeProvider, usedFilenames: [])
    switch hugeResult {
    case .failure(let err):
      XCTAssertEqual(err as? TodoImagePreparationError, .inputTooLarge)
    default:
      XCTFail("Expected oversized dropped file provider to fail with inputTooLarge")
    }

    // Lazy pasteboard data provider: zero payload reads at maxCount == 0 and on mixed text at requireImageOnly == true;
    // exactly maxCount reads when capped.
    final class LazyCountingDataProvider: NSObject, NSPasteboardItemDataProvider {
      var provideCount = 0
      let payload: Data
      init(payload: Data) {
        self.payload = payload
      }
      func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        provideCount += 1
        item.setData(payload, forType: type)
      }
    }

    let lazyProvider = LazyCountingDataProvider(payload: pngData)
    let lazyPasteboard = NSPasteboard.withUniqueName()
    defer { lazyPasteboard.releaseGlobally() }
    let lazyItems: [NSPasteboardItem] = (0..<4).map { _ in
      let item = NSPasteboardItem()
      item.setDataProvider(lazyProvider, forTypes: [.png])
      return item
    }
    lazyPasteboard.clearContents()
    XCTAssertTrue(lazyPasteboard.writeObjects(lazyItems))

    let zeroLazy = TodoImagePreparer.extractClipboardBatch(from: lazyPasteboard, requireImageOnly: false, maxCount: 0)
    XCTAssertTrue(zeroLazy.inputs.isEmpty)
    XCTAssertTrue(zeroLazy.exceededLimit)
    XCTAssertEqual(lazyProvider.provideCount, 0)

    // Non-image file URL at capacity (maxCount == 0) must NOT trip exceededLimit.
    let nonImageFile = tempDir.appending(path: "notes.txt")
    try Data("plain text".utf8).write(to: nonImageFile)
    let nonImagePB = NSPasteboard.withUniqueName()
    defer { nonImagePB.releaseGlobally() }
    let nonImageItem = NSPasteboardItem()
    nonImageItem.setString(nonImageFile.absoluteString, forType: .fileURL)
    nonImagePB.clearContents()
    XCTAssertTrue(nonImagePB.writeObjects([nonImageItem]))
    let nonImageAtCap = TodoImagePreparer.extractClipboardBatch(from: nonImagePB, requireImageOnly: false, maxCount: 0)
    XCTAssertTrue(nonImageAtCap.inputs.isEmpty)
    XCTAssertFalse(nonImageAtCap.exceededLimit)

    // Directory named like an image (screenshots.png/) must be rejected by isSupportedImageFileURL and NOT trip exceededLimit at capacity.
    let dirLooksLikeImage = tempDir.appending(path: "screenshots.png", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dirLooksLikeImage, withIntermediateDirectories: true)
    XCTAssertFalse(TodoImagePreparer.isSupportedImageFileURL(dirLooksLikeImage))
    let dirPB = NSPasteboard.withUniqueName()
    defer { dirPB.releaseGlobally() }
    let dirItem = NSPasteboardItem()
    dirItem.setString(dirLooksLikeImage.absoluteString, forType: .fileURL)
    dirPB.clearContents()
    XCTAssertTrue(dirPB.writeObjects([dirItem]))
    let dirAtCap = TodoImagePreparer.extractClipboardBatch(from: dirPB, requireImageOnly: false, maxCount: 0)
    XCTAssertTrue(dirAtCap.inputs.isEmpty)
    XCTAssertFalse(dirAtCap.exceededLimit)

    // Missing/stale .png file URL must also be rejected by isSupportedImageFileURL and NOT trip exceededLimit at capacity.
    let missingFileURL = tempDir.appending(path: "missing.png")
    XCTAssertFalse(TodoImagePreparer.isSupportedImageFileURL(missingFileURL))
    let missingPB = NSPasteboard.withUniqueName()
    defer { missingPB.releaseGlobally() }
    let missingItem = NSPasteboardItem()
    missingItem.setString(missingFileURL.absoluteString, forType: .fileURL)
    missingPB.clearContents()
    XCTAssertTrue(missingPB.writeObjects([missingItem]))
    let missingAtCap = TodoImagePreparer.extractClipboardBatch(from: missingPB, requireImageOnly: false, maxCount: 0)
    XCTAssertTrue(missingAtCap.inputs.isEmpty)
    XCTAssertFalse(missingAtCap.exceededLimit)

    // Abandoned drop staging cleanup removes dead-PID session dirs and legacy loose files, while preserving current & live PID dirs.
    let dropRoot = tempDir.appending(path: "drop-staging-root", directoryHint: .isDirectory)
    let currentSessionDir = dropRoot.appending(path: "pid-1000-curr", directoryHint: .isDirectory)
    let samePidStaleDir = dropRoot.appending(path: "pid-1000-prev", directoryHint: .isDirectory)
    let deadPidDir = dropRoot.appending(path: "pid-999999-dead", directoryHint: .isDirectory)
    let livePidDir = dropRoot.appending(path: "pid-2000-live", directoryHint: .isDirectory)
    let legacyLooseFile = dropRoot.appending(path: "loose.png")
    for dir in [currentSessionDir, samePidStaleDir, deadPidDir, livePidDir] {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try Data("staged".utf8).write(to: dir.appending(path: "item.png"))
    }
    try Data("legacy".utf8).write(to: legacyLooseFile)
    TodoImagePreparer.reclaimAbandonedDropStaging(
      in: dropRoot,
      currentProcessID: 1000,
      currentSessionDirName: "pid-1000-curr",
      isProcessAlive: { $0 == 2000 }
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: currentSessionDir.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: livePidDir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: samePidStaleDir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: deadPidDir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: legacyLooseFile.path))

    let textMixedLazyProvider = LazyCountingDataProvider(payload: pngData)
    let textMixedPB = NSPasteboard.withUniqueName()
    defer { textMixedPB.releaseGlobally() }
    let mixedLazyItem = NSPasteboardItem()
    mixedLazyItem.setDataProvider(textMixedLazyProvider, forTypes: [.string, .png])
    textMixedPB.clearContents()
    XCTAssertTrue(textMixedPB.writeObjects([mixedLazyItem]))
    let textBlocked = TodoImagePreparer.extractClipboardBatch(from: textMixedPB, requireImageOnly: true, maxCount: 5)
    XCTAssertTrue(textBlocked.inputs.isEmpty)
    XCTAssertFalse(textBlocked.exceededLimit)
    XCTAssertEqual(textMixedLazyProvider.provideCount, 0)

    let cappedLazy = TodoImagePreparer.extractClipboardBatch(from: lazyPasteboard, requireImageOnly: false, maxCount: 2)
    XCTAssertEqual(cappedLazy.inputs.count, 2)
    XCTAssertTrue(cappedLazy.exceededLimit)
    XCTAssertEqual(lazyProvider.provideCount, 2)

    // Byte budget cap stops reading/retaining lazy clipboard payloads once maxTotalBytes is reached.
    let byteCapProvider = LazyCountingDataProvider(payload: pngData)
    let byteCapPB = NSPasteboard.withUniqueName()
    defer { byteCapPB.releaseGlobally() }
    let byteCapItems: [NSPasteboardItem] = (0..<3).map { _ in
      let item = NSPasteboardItem()
      item.setDataProvider(byteCapProvider, forTypes: [.png])
      return item
    }
    byteCapPB.clearContents()
    XCTAssertTrue(byteCapPB.writeObjects(byteCapItems))
    let byteCapped = TodoImagePreparer.extractClipboardBatch(
      from: byteCapPB,
      requireImageOnly: false,
      maxCount: 10,
      maxInputBytes: pngData.count,
      maxTotalBytes: pngData.count * 2
    )
    XCTAssertEqual(byteCapped.inputs.count, 2)
    XCTAssertFalse(byteCapped.exceededLimit)
    XCTAssertEqual(byteCapped.tooLargeError, .batchTooLarge)
    XCTAssertEqual(byteCapProvider.provideCount, 2)

    // Pure oversized item (> maxInputBytes) reports .inputTooLarge when no later image is truncated.
    let pureOversizedProvider = LazyCountingDataProvider(payload: pngData)
    let pureOversizedPB = NSPasteboard.withUniqueName()
    defer { pureOversizedPB.releaseGlobally() }
    let pureOversizedItem = NSPasteboardItem()
    pureOversizedItem.setDataProvider(pureOversizedProvider, forTypes: [.png])
    pureOversizedPB.clearContents()
    XCTAssertTrue(pureOversizedPB.writeObjects([pureOversizedItem]))
    let pureOversizedResult = TodoImagePreparer.extractClipboardBatch(
      from: pureOversizedPB,
      requireImageOnly: false,
      maxCount: 10,
      maxInputBytes: pngData.count - 1,
      maxTotalBytes: pngData.count * 2
    )
    XCTAssertTrue(pureOversizedResult.inputs.isEmpty)
    XCTAssertFalse(pureOversizedResult.exceededLimit)
    XCTAssertEqual(pureOversizedResult.tooLargeError, .inputTooLarge)
    XCTAssertEqual(pureOversizedProvider.provideCount, 1)

    // Oversized item exhausting batch budget before a valid smaller item surfaces .batchTooLarge
    // without invoking later lazy providers.
    let bigProvider = LazyCountingDataProvider(payload: pngData)
    let smallPNG = makeTestPNG(width: 2, height: 2)
    let smallProvider = LazyCountingDataProvider(payload: smallPNG)
    let mixedBudgetPB = NSPasteboard.withUniqueName()
    defer { mixedBudgetPB.releaseGlobally() }
    let mixedBigItem = NSPasteboardItem()
    mixedBigItem.setDataProvider(bigProvider, forTypes: [.png])
    let mixedSmallItem = NSPasteboardItem()
    mixedSmallItem.setDataProvider(smallProvider, forTypes: [.png])
    mixedBudgetPB.clearContents()
    XCTAssertTrue(mixedBudgetPB.writeObjects([mixedBigItem, mixedSmallItem]))
    let mixedBudgetResult = TodoImagePreparer.extractClipboardBatch(
      from: mixedBudgetPB,
      requireImageOnly: false,
      maxCount: 10,
      maxInputBytes: pngData.count - 1,
      maxTotalBytes: pngData.count
    )
    XCTAssertTrue(mixedBudgetResult.inputs.isEmpty)
    XCTAssertFalse(mixedBudgetResult.exceededLimit)
    XCTAssertEqual(mixedBudgetResult.tooLargeError, .batchTooLarge)
    XCTAssertEqual(bigProvider.provideCount, 1)
    XCTAssertEqual(smallProvider.provideCount, 0)

    // Oversized image exhausting batch budget also stops a subsequent lazy .fileURL provider before reading it.
    final class LazyCountingFileURLProvider: NSObject, NSPasteboardItemDataProvider {
      let urlString: String
      var provideCount = 0
      init(urlString: String) { self.urlString = urlString }
      func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        provideCount += 1
        item.setString(urlString, forType: type)
      }
    }
    let bigDataProvider2 = LazyCountingDataProvider(payload: pngData)
    let lazyFileURLProvider = LazyCountingFileURLProvider(urlString: goodFile.absoluteString)
    let mixedURLBudgetPB = NSPasteboard.withUniqueName()
    defer { mixedURLBudgetPB.releaseGlobally() }
    let mixedDataItem2 = NSPasteboardItem()
    mixedDataItem2.setDataProvider(bigDataProvider2, forTypes: [.png])
    let mixedURLItem2 = NSPasteboardItem()
    mixedURLItem2.setDataProvider(lazyFileURLProvider, forTypes: [.fileURL])
    mixedURLBudgetPB.clearContents()
    XCTAssertTrue(mixedURLBudgetPB.writeObjects([mixedDataItem2, mixedURLItem2]))
    let mixedURLBudgetResult = TodoImagePreparer.extractClipboardBatch(
      from: mixedURLBudgetPB,
      requireImageOnly: false,
      maxCount: 10,
      maxInputBytes: pngData.count - 1,
      maxTotalBytes: pngData.count
    )
    XCTAssertTrue(mixedURLBudgetResult.inputs.isEmpty)
    XCTAssertFalse(mixedURLBudgetResult.exceededLimit)
    XCTAssertEqual(mixedURLBudgetResult.tooLargeError, .batchTooLarge)
    XCTAssertEqual(bigDataProvider2.provideCount, 1)
    XCTAssertEqual(lazyFileURLProvider.provideCount, 0)

    // Multiple oversized items (> maxInputBytes) also count toward read budget and bound lazy reads.
    let oversizedLazyProvider = LazyCountingDataProvider(payload: pngData)
    let oversizedLazyPB = NSPasteboard.withUniqueName()
    defer { oversizedLazyPB.releaseGlobally() }
    let oversizedLazyItems: [NSPasteboardItem] = (0..<4).map { _ in
      let item = NSPasteboardItem()
      item.setDataProvider(oversizedLazyProvider, forTypes: [.png])
      return item
    }
    oversizedLazyPB.clearContents()
    XCTAssertTrue(oversizedLazyPB.writeObjects(oversizedLazyItems))
    let oversizedCapped = TodoImagePreparer.extractClipboardBatch(
      from: oversizedLazyPB,
      requireImageOnly: false,
      maxCount: 10,
      maxInputBytes: pngData.count - 1,
      maxTotalBytes: pngData.count * 2
    )
    XCTAssertTrue(oversizedCapped.inputs.isEmpty)
    XCTAssertFalse(oversizedCapped.exceededLimit)
    XCTAssertEqual(oversizedCapped.tooLargeError, .batchTooLarge)
    XCTAssertEqual(oversizedLazyProvider.provideCount, 2)
  }

  @MainActor
  func testSelectDropProvidersAllowsNonImageFileURLProbesWithoutConsumingSlot() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let pdfURL = dir.appending(path: "doc.pdf")
    try Data("%PDF-1.4\n".utf8).write(to: pdfURL)
    let pngURL = dir.appending(path: "image.png")
    try makeTestPNG(width: 8, height: 8).write(to: pngURL)

    let pdfProvider = try XCTUnwrap(NSItemProvider(contentsOf: pdfURL))
    let pngProvider = try XCTUnwrap(NSItemProvider(contentsOf: pngURL))

    // Dropping a PDF followed by a PNG with 1 slot remaining must probe both file URLs and let PNG pass.
    let mixedSelection = TodoImagePreparer.selectDropProvidersForLoading([pdfProvider, pngProvider], remainingCapacity: 1)
    XCTAssertEqual(mixedSelection.providersToLoad.count, 2)
    XCTAssertFalse(mixedSelection.preExceededLimit)

    let pdfLoad = await TodoImagePreparer.startItemProviderLoad(pdfProvider).value
    XCTAssertNil(pdfLoad)
    let pngLoad = await TodoImagePreparer.startItemProviderLoad(pngProvider).value
    guard case .success(.fileURL(let loadedPNGURL))? = pngLoad else {
      XCTFail("Expected PNG fileURL to load for drop")
      return
    }
    XCTAssertEqual(loadedPNGURL, pngURL)

    // Non-fileURL raw image providers probe independently of remainingCapacity up to maxDropImageProbes,
    // so a corrupt/truncated raw image does not prevent a later valid raw image from reaching preparation.
    let rawPNGData = makeTestPNG(width: 4, height: 4)
    let rawProviders = (0..<(TodoImagePreparer.maxDropImageProbes + 1)).map { _ -> NSItemProvider in
      let provider = NSItemProvider()
      provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
        completion(rawPNGData, nil)
        return nil
      }
      return provider
    }
    let twoRawSelection = TodoImagePreparer.selectDropProvidersForLoading(Array(rawProviders.prefix(2)), remainingCapacity: 1)
    XCTAssertEqual(twoRawSelection.providersToLoad.count, 2)
    XCTAssertFalse(twoRawSelection.preExceededLimit)

    let cappedRawSelection = TodoImagePreparer.selectDropProvidersForLoading(rawProviders, remainingCapacity: 1)
    XCTAssertEqual(cappedRawSelection.providersToLoad.count, TodoImagePreparer.maxDropImageProbes)
    XCTAssertTrue(cappedRawSelection.preExceededLimit)

    // Truncated / header-only PNG payloads must be rejected rather than accepted on header dimensions alone.
    let fullPNG = makeTestPNG(width: 16, height: 16)
    let truncatedPNG = Data(fullPNG.prefix(max(1, fullPNG.count - 20)))
    let headerOnlyPNG = Data(fullPNG.prefix(min(fullPNG.count, 48)))
    XCTAssertThrowsError(try TodoImagePreparer.prepare(data: truncatedPNG, suggestedFilename: "trunc.png")) { error in
      XCTAssertEqual(error as? TodoImagePreparationError, .invalidImage)
    }
    XCTAssertThrowsError(try TodoImagePreparer.prepare(data: headerOnlyPNG, suggestedFilename: "hdr.png")) { error in
      XCTAssertEqual(error as? TodoImagePreparationError, .invalidImage)
    }

    // Zero remaining capacity rejects matching drops upfront.
    let zeroSelection = TodoImagePreparer.selectDropProvidersForLoading([pdfProvider], remainingCapacity: 0)
    XCTAssertTrue(zeroSelection.providersToLoad.isEmpty)
    XCTAssertTrue(zeroSelection.preExceededLimit)
  }

  private func makeTestTIFF(width: Int, height: Int) -> Data {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.tiffRepresentation!
  }

  private func makeOrientedJPEG(width: Int, height: Int, orientation: Int) throws -> Data {
    let png = makeTestPNG(width: width, height: height)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
    let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let output = NSMutableData()
    let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cgImage, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(dest))
    return output as Data
  }

  private func makeTestPNG(width: Int, height: Int) -> Data {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemOrange.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
  }

  private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
