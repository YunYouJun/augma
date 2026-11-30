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
    }
    NativeLocalization.$context.withValue(.init(language: "ja-JP", resources: localizationResources)) {
      XCTAssertEqual(TodoSortField.importance.title, "重要度")
      XCTAssertEqual(TodoPlannedBucket.overdue.title, "期限切れ")
      XCTAssertEqual(String(appLocalized: "昨天未完成"), "昨日の未完了")
      XCTAssertEqual(String(appLocalized: "隐藏已完成待办"), "完了済みタスクを非表示")
      XCTAssertEqual(String(appLocalized: "完成子步骤"), "ステップを完了")
    }
    NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: localizationResources)) {
      XCTAssertEqual(TodoSortField.importance.title, "重要性")
      XCTAssertEqual(String(appLocalized: "昨天未完成"), "昨天未完成")
    }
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
