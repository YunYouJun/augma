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
