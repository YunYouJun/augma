import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TodoInspectorView: View {
  let taskID: UUID?
  @ObservedObject var store: YunleTodoStore
  @ObservedObject var reminders: TodoReminderScheduler
  @ObservedObject var calendar: TodoCalendarService
  let now: Date
  var showsHeader: Bool = false
  var onClose: (() -> Void)? = nil
  let onOpenLightbox: ([TodoAttachmentItem], Int) -> Void
  let onQuickLook: (TodoAttachmentItem) -> Void
  let onSaveAttachment: (TodoAttachmentItem) -> Void
  var onPasteImage: () -> Void = {}
  var onPickImages: () -> Void = {}
  var onDropStartedLoads: @MainActor (UUID, UUID, [TodoStartedDropLoad], Bool) -> Void = { _, _, _, _ in }
  var onDeleteAttachment: (TodoCloudAttachment) -> Void = { _ in }
  let onConfirmDelete: (YunleTodoRecord) -> Void

  @State private var draftSessionKey: String = ""
  @State private var titleDraft = ""
  @State private var noteDraft = ""
  @State private var titleDirty = false
  @State private var noteDirty = false
  @State private var unsavedDrafts: [UUID: TodoDraftSnapshot] = [:]
  @State private var editingHTMLAsPlain = false
  @State private var newStepTitle = ""
  @State private var editingStepID: String?
  @State private var editingStepTitle = ""
  @State private var debounceTask: Task<Void, Never>?
  @State private var inspectorRegistrationID = UUID()

  @State private var pickingCustomDue = false
  @State private var customDueDate: Date = .now
  @State private var pickingCustomReminder = false
  @State private var customReminderDate: Date = .now
  @State private var pickingCustomRecurrence = false
  @State private var addingToCalendar = false
  @State private var detectedURLs: [URL] = []
  @State private var linkDetectionTaskID: UUID?
  @State private var isAttachmentDropTargeted = false

  @FocusState private var titleFocused: Bool
  @FocusState private var noteFocused: Bool
  @FocusState private var stepInputFocused: Bool

  private var task: YunleTodoRecord? {
    guard let taskID, let record = store.records[taskID], record.kind == .task, record.deletedAt == nil else {
      return nil
    }
    return record
  }

  private var attachments: [TodoAttachmentItem] {
    guard let task else { return [] }
    return store.attachments(for: task.id)
  }

  private struct TodoLinkScanInput: Equatable {
    let taskID: UUID?
    let title: String
    let plainNote: String
    let htmlNote: String?
  }

  private var linkScanInput: TodoLinkScanInput {
    guard let task else {
      return TodoLinkScanInput(taskID: nil, title: "", plainNote: "", htmlNote: nil)
    }
    if task.bodyIsHTML && !editingHTMLAsPlain {
      return TodoLinkScanInput(taskID: task.id, title: titleDraft, plainNote: "", htmlNote: task.body)
    }
    return TodoLinkScanInput(taskID: task.id, title: titleDraft, plainNote: noteDraft, htmlNote: nil)
  }

  var body: some View {
    VStack(spacing: 0) {
      if showsHeader {
        inspectorTopHeader
        Divider()
      }
      Group {
        if let task {
          inspectorContent(for: task)
        } else {
          ContentUnavailableView("选择一条待办", systemImage: "checklist", description: Text("在列表中点选待办即可查看子步骤、提醒、附件与备注。"))
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.primary.opacity(0.02))
    .task(id: linkScanInput) {
      let input = linkScanInput
      guard let currentTaskID = input.taskID else {
        detectedURLs = []
        linkDetectionTaskID = nil
        return
      }
      let isSameTask = (linkDetectionTaskID == currentTaskID)
      linkDetectionTaskID = currentTaskID
      if isSameTask {
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
      }
      let textInput = input.plainNote.isEmpty ? input.title : (input.title + "\n" + input.plainNote)
      let htmlInput = input.htmlNote
      let scanTask = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return TodoLinkDetector.extractURLs(from: textInput, html: htmlInput)
      }
      let urls: [URL]
      do {
        urls = try await withTaskCancellationHandler {
          try await scanTask.value
        } onCancel: {
          scanTask.cancel()
        }
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      detectedURLs = urls
    }
    .onAppear {
      let retained = store.takeRetainedUnsavedDrafts()
      if !retained.isEmpty {
        for (id, draft) in retained where unsavedDrafts[id] == nil {
          unsavedDrafts[id] = draft
        }
      }
      registerFlushHook()
      syncDraftsFromTask(task)
    }
    .onChange(of: taskID) { oldID, newID in
      if let oldID, !flushDraftsSync(for: oldID), let snapshot = currentDraftSnapshot(for: oldID) {
        unsavedDrafts[oldID] = snapshot
      }
      if oldID != newID {
        detectedURLs = []
      }
      syncDraftsFromTask(newID.flatMap { store.records[$0] })
    }
    .onChange(of: task?.version) { _, _ in
      refreshCleanDraftsFromTask(task)
    }
    .onChange(of: store.currentAccountUID) { _, _ in
      unsavedDrafts.removeAll()
      syncDraftsFromTask(task)
    }
    .onDisappear {
      if !flushDraftsSync(for: taskID) {
        var remaining = unsavedDrafts
        if let taskID, let snapshot = currentDraftSnapshot(for: taskID) {
          remaining[taskID] = snapshot
        }
        store.retainUnsavedDrafts(remaining)
      }
      store.unregisterFlushDraftsHandler(id: inspectorRegistrationID)
    }
  }

  private var inspectorTopHeader: some View {
    HStack(spacing: 8) {
      Text("待办详情")
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)

      if let task {
        if task.completed {
          Text("已完成")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.augmaHealthy)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.augmaHealthy.opacity(0.12), in: Capsule())
        } else if task.isOverdue(now: now) {
          Text("已逾期")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.augmaCritical)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.augmaCritical.opacity(0.12), in: Capsule())
        }
      }

      Spacer(minLength: 4)

      if let onClose {
        Button {
          onClose()
        } label: {
          Image(systemName: "xmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("关闭详情")
        .accessibilityLabel("关闭详情")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .frame(minHeight: 51)
  }

  private func inspectorContent(for task: YunleTodoRecord) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        headerCard(for: task)
        stepsCard(for: task)
        planningCard(for: task)
        attachmentsCard(for: task)
        notesCard(for: task)
      }
      .padding(12)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      footerBar(for: task)
    }
    .accessibilityIdentifier("todo-inspector")
  }

  private func inspectorCardBackground() -> some View {
    RoundedRectangle(cornerRadius: 10, style: .continuous)
      .fill(Color(nsColor: .controlBackgroundColor))
      .overlay {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(Color.primary.opacity(0.07), lineWidth: 1)
      }
  }

  // MARK: - Cards

  private func headerCard(for task: YunleTodoRecord) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 10) {
        Button {
          _ = flushDraftsSync(for: task.id)
          store.toggleCompletion(task.id, now: .now)
        } label: {
          Image(systemName: task.completed ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 18))
            .foregroundStyle(task.completed ? Color.augmaCyan : .secondary)
            .padding(.top, 1)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(task.completed ? "标为未完成" : "完成待办")

        TextField("待办标题", text: Binding(
          get: { titleDraft },
          set: { next in
            guard next != titleDraft else { return }
            titleDraft = next
            titleDirty = true
            scheduleDraftDebounce(for: task.id)
          }
        ), axis: .vertical)
          .font(.system(size: 15, weight: .semibold))
          .lineSpacing(2)
          .textFieldStyle(.plain)
          .focused($titleFocused)
          .lineLimit(1...5)
          .onChange(of: titleFocused) { _, focused in
            if !focused { _ = flushDraftsSync(for: task.id) }
          }
          .accessibilityIdentifier("todo-inspector-title")

        Button {
          store.toggleImportance(task.id)
        } label: {
          Image(systemName: task.important ? "star.fill" : "star")
            .font(.system(size: 15))
            .foregroundStyle(task.important ? Color.augmaAccent : .secondary)
            .padding(.top, 2)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(task.important ? String(appLocalized: "取消重要标记") : String(appLocalized: "标记为重要"))
      }

      if !detectedURLs.isEmpty {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          ForEach(detectedURLs, id: \.absoluteString) { url in
            HStack(spacing: 6) {
              Button {
                NSWorkspace.shared.open(url)
              } label: {
                HStack(spacing: 5) {
                  Image(systemName: "link")
                    .font(.caption)
                  Text(linkDisplayLabel(for: url))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer(minLength: 4)
                  Image(systemName: "arrow.up.right")
                    .font(.caption2)
                }
                .foregroundStyle(Color.augmaCyan)
                .contentShape(Rectangle())
              }
              .buttonStyle(.borderless)
              .help(url.absoluteString)
              .accessibilityLabel("打开链接")
              .accessibilityValue(url.absoluteString)

              Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
              } label: {
                Image(systemName: "doc.on.doc")
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .help("拷贝链接")
              .accessibilityLabel("拷贝链接")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.augmaCyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
          }
        }
      }
    }
    .padding(12)
    .background(inspectorCardBackground())
  }

  private func linkDisplayLabel(for url: URL) -> String {
    let raw = url.absoluteString
    if let range = raw.range(of: "://") {
      return String(raw[range.upperBound...])
    }
    return raw
  }

  private func stepsCard(for task: YunleTodoRecord) -> some View {
    let items = task.checklistItems
    return VStack(alignment: .leading, spacing: 8) {
      if !items.isEmpty {
        HStack {
          Text("子步骤").font(.subheadline.weight(.medium))
          Spacer()
          if let progress = task.checklistProgress {
            Text("\(progress.done)/\(progress.total)")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(progress.done == progress.total ? Color.augmaHealthy : .secondary)
          }
        }

        if let progress = task.checklistProgress {
          ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
            .progressViewStyle(.linear)
            .tint(progress.done == progress.total ? Color.augmaHealthy : Color.augmaCyan)
            .controlSize(.mini)
        }
      }

      ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
        HStack(spacing: 8) {
          Button {
            store.toggleChecklistItem(task.id, itemID: item.id)
          } label: {
            Image(systemName: item.checked ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(item.checked ? Color.augmaCyan : .secondary)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(item.checked ? "标为未完成" : "完成子步骤")

          if editingStepID == item.id {
            TextField("子步骤名称", text: $editingStepTitle)
              .textFieldStyle(.plain)
              .onSubmit { commitStepRename(taskID: task.id, itemID: item.id) }
          } else {
            Text(item.title)
              .strikethrough(item.checked)
              .foregroundStyle(item.checked ? .secondary : .primary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
              .onTapGesture {
                editingStepID = item.id
                editingStepTitle = item.title
              }
          }

          if editingStepID == item.id {
            Button("完成") { commitStepRename(taskID: task.id, itemID: item.id) }
              .buttonStyle(.borderless)
              .font(.caption)
          }

          Menu {
            Button("上移") { store.moveChecklistItem(task.id, itemID: item.id, offset: -1) }
              .disabled(index == 0)
            Button("下移") { store.moveChecklistItem(task.id, itemID: item.id, offset: 1) }
              .disabled(index == items.count - 1)
            Button("升级为独立待办") { store.promoteChecklistItemToTask(task.id, itemID: item.id, now: .now) }
            Divider()
            Button("移除子步骤", role: .destructive) { store.removeChecklistItem(task.id, itemID: item.id) }
          } label: {
            Image(systemName: "ellipsis.circle")
              .foregroundStyle(.secondary)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
        }
        .padding(.vertical, 2)
      }

      HStack(spacing: 8) {
        Image(systemName: "plus")
          .foregroundStyle(Color.augmaCyan)
          .font(.caption)
        TextField("添加子步骤", text: $newStepTitle)
          .textFieldStyle(.plain)
          .focused($stepInputFocused)
          .onSubmit { submitNewStep(taskID: task.id) }
        if !newStepTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Button("添加") { submitNewStep(taskID: task.id) }
            .buttonStyle(.borderless)
            .font(.caption)
        }
      }
      .padding(.top, items.isEmpty ? 0 : 2)
    }
    .padding(12)
    .background(inspectorCardBackground())
  }

  private func propertyRow<Trailing: View>(
    icon: String,
    iconColor: Color,
    label: LocalizedStringKey,
    @ViewBuilder trailing: () -> Trailing
  ) -> some View {
    HStack(spacing: 8) {
      Image(systemName: icon)
        .font(.system(size: 13))
        .foregroundStyle(iconColor)
        .frame(width: 18, alignment: .center)
      Text(label)
        .font(.callout)
        .foregroundStyle(.primary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
      Spacer(minLength: 8)
      trailing()
    }
    .padding(.vertical, 8)
  }

  private func planningCard(for task: YunleTodoRecord) -> some View {
    let inMyDay = task.isInMyDay(on: now)
    let due = task.dueDate()
    let overdue = task.isOverdue(now: now)
    let reminder = task.reminderDate
    let recurrence = task.recurrenceRule

    return VStack(spacing: 0) {
      // My Day
      propertyRow(
        icon: "sun.max",
        iconColor: inMyDay ? Color.augmaCyan : .secondary,
        label: "我的一天"
      ) {
        HStack(spacing: 6) {
          Button {
            store.toggleMyDay(task.id, now: .now)
          } label: {
            Text(inMyDay ? "已加入" : "添加")
              .font(.callout.weight(inMyDay ? .medium : .regular))
              .foregroundStyle(inMyDay ? Color.augmaCyan : .secondary)
          }
          .buttonStyle(.borderless)

          if inMyDay {
            Button { store.toggleMyDay(task.id, now: .now) } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("从「我的一天」移出")
          }
        }
      }

      Divider()

      // Reminder
      VStack(alignment: .leading, spacing: 6) {
        propertyRow(
          icon: task.isReminderOn ? "bell.fill" : "bell",
          iconColor: task.isReminderOn ? Color.augmaUpload : .secondary,
          label: "提醒"
        ) {
          HStack(spacing: 6) {
            Menu {
              Button("稍后今天（18:00）") {
                let clock = Date.now
                let cal = Calendar.current
                let target = cal.date(bySettingHour: 18, minute: 0, second: 0, of: clock, matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? clock.addingTimeInterval(3600)
                setReminderWithPermissionCheck(taskID: task.id, date: target > clock ? target : clock.addingTimeInterval(3600))
              }
              Button("明天 09:00") {
                let clock = Date.now
                let cal = Calendar.current
                let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: clock)) ?? clock.addingTimeInterval(86400)
                let target = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow, matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? tomorrow
                setReminderWithPermissionCheck(taskID: task.id, date: target)
              }
              Button("下周一 09:00") {
                let nextMonday = nextMondayMorning(from: .now)
                setReminderWithPermissionCheck(taskID: task.id, date: nextMonday)
              }
              Divider()
              Button("自选日期和时间…") {
                customReminderDate = reminder ?? Date.now.addingTimeInterval(3600)
                pickingCustomReminder = true
              }
              if task.isReminderOn {
                Divider()
                Button("清除提醒") { store.setReminder(task.id, date: nil) }
              }
            } label: {
              Text(reminder.map { TodoDateCoding.formatDateTime($0, now: now) } ?? String(appLocalized: "未设置"))
                .font(.callout.weight(task.isReminderOn ? .medium : .regular))
                .foregroundStyle(task.isReminderOn ? Color.augmaUpload : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(-1)

            if task.isReminderOn {
              Button { store.setReminder(task.id, date: nil) } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .accessibilityLabel("清除提醒")
            }
          }
        }

        if task.isReminderOn && !reminders.allowed {
          HStack(spacing: 6) {
            Text("系统通知尚未授权，到点不会弹窗。")
              .font(.caption)
              .foregroundStyle(.secondary)
            Button("开启通知") {
              Task { await reminders.requestPermission() }
            }
            .buttonStyle(.link)
            .font(.caption)
          }
          .padding(.leading, 26)
          .padding(.bottom, 4)
        }
        if let msg = reminders.permissionMessage {
          Text(msg)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 26)
            .padding(.bottom, 4)
        }
      }
      .popover(isPresented: $pickingCustomReminder) {
        VStack(alignment: .leading, spacing: 12) {
          Text("设置提醒时间").font(.headline)
          DatePicker("提醒时间", selection: $customReminderDate, displayedComponents: [.date, .hourAndMinute])
            .datePickerStyle(.graphical)
            .labelsHidden()
          HStack {
            Button("取消") { pickingCustomReminder = false }
            Spacer()
            Button("确定") {
              setReminderWithPermissionCheck(taskID: task.id, date: customReminderDate)
              pickingCustomReminder = false
            }
            .buttonStyle(.borderedProminent)
          }
        }
        .padding(14)
        .frame(width: 290)
      }

      Divider()

      // Due Date
      VStack(alignment: .leading, spacing: 4) {
        propertyRow(
          icon: "calendar",
          iconColor: due != nil ? (overdue ? Color.augmaCritical : Color.augmaUpload) : .secondary,
          label: "截止日期"
        ) {
          HStack(spacing: 6) {
            Menu {
              Button("今天") { store.setDueDate(task.id, date: .now) }
              Button("明天") { store.setDueDate(task.id, date: Calendar.current.date(byAdding: .day, value: 1, to: .now)) }
              Button("下周一") { store.setDueDate(task.id, date: nextMondayMorning(from: .now)) }
              Divider()
              Button("自选日期…") {
                customDueDate = due ?? .now
                pickingCustomDue = true
              }
              if due != nil {
                Divider()
                Button("移除截止时间") { store.setDueDate(task.id, date: nil) }
              }
            } label: {
              Text(due.map { TodoDateCoding.formatDueDate($0, now: now) } ?? String(appLocalized: "未设置"))
                .font(.callout.weight(due != nil ? .medium : .regular))
                .foregroundStyle(due != nil ? (overdue ? Color.augmaCritical : Color.augmaUpload) : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(-1)

            if due != nil {
              Button { store.setDueDate(task.id, date: nil) } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .accessibilityLabel("移除截止时间")
            }
          }
        }

        if overdue {
          HStack(spacing: 6) {
            Text("已逾期")
              .font(.caption)
              .foregroundStyle(Color.augmaCritical)
            Spacer()
            Button("改到今天") {
              store.setDueDate(task.id, date: .now)
            }
            .buttonStyle(.link)
            .font(.caption)
          }
          .padding(.leading, 26)
          .padding(.bottom, 6)
        }
      }
      .popover(isPresented: $pickingCustomDue) {
        VStack(alignment: .leading, spacing: 12) {
          Text("选择截止日期").font(.headline)
          DatePicker("截止日期", selection: $customDueDate, displayedComponents: [.date])
            .datePickerStyle(.graphical)
            .labelsHidden()
          HStack {
            Button("取消") { pickingCustomDue = false }
            Spacer()
            Button("确定") {
              store.setDueDate(task.id, date: customDueDate)
              pickingCustomDue = false
            }
            .buttonStyle(.borderedProminent)
          }
        }
        .padding(14)
        .frame(width: 280)
      }

      Divider()

      // Add to Apple Calendar (on-demand)
      propertyRow(
        icon: "calendar.badge.plus",
        iconColor: .secondary,
        label: "系统日历"
      ) {
        Button {
          addingToCalendar = true
        } label: {
          Text("添加到日历…")
            .font(.callout)
            .foregroundStyle(Color.augmaCyan)
        }
        .buttonStyle(.borderless)
      }
      .popover(isPresented: $addingToCalendar) {
        TodoAddToCalendarPopover(
          initialTitle: titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? task.title : titleDraft,
          initialNotes: (task.bodyIsHTML && !editingHTMLAsPlain) ? task.plainBody : (noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : noteDraft),
          initialDate: due ?? .now,
          calendar: calendar,
          onDismiss: { addingToCalendar = false }
        )
      }

      Divider()

      // Recurrence
      VStack(alignment: .leading, spacing: 4) {
        propertyRow(
          icon: "repeat",
          iconColor: task.hasRawRecurrence ? Color.augmaUpload : .secondary,
          label: "重复"
        ) {
          HStack(spacing: 6) {
            Menu {
              Button("每天") {
                let base = due ?? .now
                let start = TodoDateCoding.localDayString(for: base)
                store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                  pattern: TodoRecurrencePattern(type: .daily, interval: 1),
                  range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
                ), defaultDueDate: .now)
              }
              Button("工作日") {
                let base = due ?? .now
                let start = TodoDateCoding.localDayString(for: base)
                store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                  pattern: TodoRecurrencePattern(type: .weekly, interval: 1, daysOfWeek: [.monday, .tuesday, .wednesday, .thursday, .friday], firstDayOfWeek: .monday),
                  range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
                ), defaultDueDate: .now)
              }
              Button("每周") {
                let base = due ?? .now
                let weekday = TodoWeekday(calendarWeekday: Calendar.current.component(.weekday, from: base)) ?? .monday
                let start = TodoDateCoding.localDayString(for: base)
                store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                  pattern: TodoRecurrencePattern(type: .weekly, interval: 1, daysOfWeek: [weekday], firstDayOfWeek: .monday),
                  range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
                ), defaultDueDate: .now)
              }
              Button("每月") {
                let base = due ?? .now
                let day = Calendar.current.component(.day, from: base)
                let start = TodoDateCoding.localDayString(for: base)
                store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                  pattern: TodoRecurrencePattern(type: .absoluteMonthly, interval: 1, dayOfMonth: day),
                  range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
                ), defaultDueDate: .now)
              }
              Button("每年") {
                let base = due ?? .now
                let comps = Calendar.current.dateComponents([.month, .day], from: base)
                let start = TodoDateCoding.localDayString(for: base)
                store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                  pattern: TodoRecurrencePattern(type: .absoluteYearly, interval: 1, dayOfMonth: comps.day, month: comps.month),
                  range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
                ), defaultDueDate: .now)
              }
              Divider()
              Button("自定义重复…") { pickingCustomRecurrence = true }
              if task.hasRawRecurrence {
                Divider()
                Button("清除重复") { store.setRecurrence(task.id, rule: nil) }
              }
            } label: {
              Group {
                if let recurrence {
                  Text(recurrence.summaryText)
                    .foregroundStyle(recurrence.isSupported ? Color.augmaUpload : Color.augmaAccent)
                } else if task.hasRawRecurrence {
                  Text("自定义重复（保留原配置）")
                    .foregroundStyle(Color.augmaAccent)
                } else {
                  Text("未设置")
                    .foregroundStyle(.secondary)
                }
              }
              .font(.callout.weight(task.hasRawRecurrence ? .medium : .regular))
              .lineLimit(1)
              .truncationMode(.tail)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(-1)

            if task.hasRawRecurrence {
              Button { store.setRecurrence(task.id, rule: nil) } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
              .accessibilityLabel("清除重复")
            }
          }
        }

        if task.hasRawRecurrence && (recurrence == nil || recurrence?.isSupported == false) {
          Text("保留原有高级重复规则，完成时暂不自动生成下一次。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 26)
            .padding(.bottom, 6)
        }
      }
      .popover(isPresented: $pickingCustomRecurrence) {
        TodoCustomRecurrenceEditor(
          initialRule: recurrence,
          anchorDate: due ?? now,
          onCancel: { pickingCustomRecurrence = false },
          onSave: { newRule in
            store.setRecurrence(task.id, rule: newRule, defaultDueDate: .now)
            pickingCustomRecurrence = false
          }
        )
      }

      Divider()

      // List assignment
      let assignedList = task.listID.flatMap { id -> YunleTodoRecord? in
        guard let record = store.records[id], record.kind == .list, record.deletedAt == nil else { return nil }
        return record
      }
      propertyRow(
        icon: assignedList?.listIconPreset.symbolName ?? (task.listID == nil ? "tray" : "folder"),
        iconColor: assignedList?.listColorPreset.color ?? (task.listID == nil ? .augmaUpload : .secondary),
        label: "清单"
      ) {
        Menu {
          Button {
            store.moveTask(task.id, toList: nil)
          } label: {
            if task.listID == nil {
              Label("收集箱", systemImage: "checkmark")
            } else {
              Text("收集箱")
            }
          }
          if !store.lists.isEmpty { Divider() }
          ForEach(store.lists) { list in
            Button {
              store.moveTask(task.id, toList: list.id)
            } label: {
              if task.listID == list.id {
                Label(list.title, systemImage: "checkmark")
              } else {
                Text(list.title)
              }
            }
          }
        } label: {
          Text(store.listTitle(for: task.listID))
            .font(.callout)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(-1)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
    .background(inspectorCardBackground())
  }

  private func attachmentsCard(for task: YunleTodoRecord) -> some View {
    let imageItems = attachments.filter(\.isImage)
    let otherItems = attachments.filter { !$0.isImage }
    let uploads = store.attachmentUploads[task.id] ?? []
    let totalCount = attachments.count + uploads.count

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Text("附件").font(.subheadline.weight(.medium))
        if totalCount > 0 {
          Text("\(totalCount)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          onPasteImage()
        } label: {
          Label("粘贴图片", systemImage: "doc.on.clipboard")
            .labelStyle(.iconOnly)
            .font(.caption)
        }
        .buttonStyle(.borderless)
        .help("从剪贴板粘贴图片（⌘V）")
        .accessibilityLabel("粘贴图片")
        .accessibilityIdentifier("todo-inspector-paste-image")

        Button {
          onPickImages()
        } label: {
          Label("添加图片", systemImage: "photo.badge.plus")
            .labelStyle(.iconOnly)
            .font(.caption)
        }
        .buttonStyle(.borderless)
        .help("选择本地图片上传…")
        .accessibilityLabel("添加图片")
        .accessibilityIdentifier("todo-inspector-add-image")
      }

      if let quota = store.attachmentQuota, quota.isOverQuota || quota.availableBytes == 0 {
        Label(
          quota.isOverQuota ? "附件空间已超额，请删除旧附件后继续上传" : "附件空间已满，请删除旧附件后继续上传",
          systemImage: "exclamationmark.triangle.fill"
        )
          .font(.caption)
          .foregroundStyle(.orange)
      }

      if imageItems.isEmpty && otherItems.isEmpty && uploads.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "photo.on.rectangle.angled")
            .font(.caption)
            .foregroundStyle(isAttachmentDropTargeted ? Color.augmaAccent : Color.secondary)
          Text("按 ⌘V 粘贴截图，或拖入图片")
            .font(.caption)
            .foregroundStyle(isAttachmentDropTargeted ? Color.augmaAccent : Color.secondary)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(isAttachmentDropTargeted ? Color.augmaAccent.opacity(0.08) : Color.primary.opacity(0.02))
        )
        .overlay {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(
              isAttachmentDropTargeted ? Color.augmaAccent : Color.primary.opacity(0.14),
              style: StrokeStyle(lineWidth: 1, dash: [4, 3])
            )
        }
      }

      if !imageItems.isEmpty || !uploads.isEmpty {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
          ForEach(Array(imageItems.enumerated()), id: \.element.id) { index, item in
            TodoImageThumbnailCard(
              item: item,
              accountUID: store.currentAccountUID ?? "",
              backupToken: store.migrationBackupToken,
              bytesLoader: thumbnailBytesLoader(for: item),
              onOpen: { onOpenLightbox(imageItems, index) },
              onQuickLook: { onQuickLook(item) },
              onSave: { onSaveAttachment(item) },
              onDelete: item.cloudAttachment.map { cloud in { onDeleteAttachment(cloud) } }
            )
          }

          ForEach(uploads) { upload in
            TodoUploadingAttachmentCard(
              upload: upload,
              previewData: store.uploadPreviewData(for: upload.id),
              canRetry: store.canRetryAttachmentUpload(upload.id),
              onRetry: {
                Task { await store.retryAttachmentUpload(upload.id, taskID: task.id) }
              },
              onDismiss: {
                store.dismissFailedAttachmentUpload(upload.id, taskID: task.id)
              }
            )
          }
        }
      }

      ForEach(otherItems) { item in
        HStack(spacing: 8) {
          Image(nsImage: NSWorkspace.shared.icon(for: item.utType))
            .resizable()
            .frame(width: 24, height: 24)
          VStack(alignment: .leading, spacing: 1) {
            Text(item.filename).lineLimit(1).font(.callout)
            Text(item.formattedSize).font(.caption).foregroundStyle(.secondary).monospacedDigit()
          }
          Spacer()
          Button { onQuickLook(item) } label: { Image(systemName: "eye") }
            .buttonStyle(.borderless)
            .help("Quick Look 预览")
            .accessibilityLabel("预览附件")
          Button { onSaveAttachment(item) } label: { Image(systemName: "square.and.arrow.down") }
            .buttonStyle(.borderless)
            .help("另存为…")
            .accessibilityLabel("另存附件")
          if let cloud = item.cloudAttachment {
            Button(role: .destructive) { onDeleteAttachment(cloud) } label: {
              Image(systemName: "trash")
                .foregroundStyle(Color.augmaCritical)
            }
            .buttonStyle(.borderless)
            .help("删除附件")
            .accessibilityLabel("删除附件")
          }
        }
        .padding(6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .focusable()
        .onKeyPress(.space) {
          onQuickLook(item)
          return .handled
        }
      }
    }
    .padding(12)
    .background(inspectorCardBackground())
    .overlay {
      if isAttachmentDropTargeted {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(Color.augmaAccent, lineWidth: 1.5)
      }
    }
    .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $isAttachmentDropTargeted) { providers in
      handleDroppedProviders(providers, targetTaskID: task.id, targetSessionRevision: store.sessionRevision)
    }
  }

  private func thumbnailBytesLoader(for item: TodoAttachmentItem) -> (@MainActor () async throws -> Data)? {
    guard item.isCloud else { return nil }
    return { try await store.loadAttachmentBytes(for: item, forPreview: true) }
  }

  private func handleDroppedProviders(
    _ providers: [NSItemProvider],
    targetTaskID: UUID,
    targetSessionRevision: UUID
  ) -> Bool {
    let remaining = max(0, store.remainingAttachmentCapacity(for: targetTaskID))
    let selection = TodoImagePreparer.selectDropProvidersForLoading(providers, remainingCapacity: remaining)
    if selection.providersToLoad.isEmpty {
      guard selection.preExceededLimit else {
        return false
      }
      onDropStartedLoads(targetTaskID, targetSessionRevision, [], true)
      return true
    }
    // Start NSItemProvider loads synchronously inside SwiftUI's onDrop callback before providers expire.
    let startedLoads = selection.providersToLoad.map { TodoImagePreparer.startItemProviderLoad($0) }
    onDropStartedLoads(targetTaskID, targetSessionRevision, startedLoads, selection.preExceededLimit)
    return true
  }

  private func notesCard(for task: YunleTodoRecord) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("备注").font(.subheadline.weight(.medium))

      if task.bodyIsHTML && !editingHTMLAsPlain {
        Text(task.plainBody ?? "")
          .font(.callout)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        Button("转为纯文本编辑") {
          noteDraft = task.plainBody ?? ""
          editingHTMLAsPlain = true
          noteFocused = true
        }
        .buttonStyle(.link)
        .font(.caption)
      } else {
        TextField("添加备注…", text: Binding(
          get: { noteDraft },
          set: { next in
            guard next != noteDraft else { return }
            noteDraft = next
            noteDirty = true
            scheduleDraftDebounce(for: task.id)
          }
        ), axis: .vertical)
          .textFieldStyle(.plain)
          .lineLimit(2...10)
          .focused($noteFocused)
          .onChange(of: noteFocused) { _, focused in
            if !focused { _ = flushDraftsSync(for: task.id) }
          }
          .accessibilityIdentifier("todo-inspector-notes")
      }
    }
    .padding(12)
    .background(inspectorCardBackground())
  }

  private func footerBar(for task: YunleTodoRecord) -> some View {
    VStack(spacing: 0) {
      Divider()
      HStack(spacing: 10) {
        if let created = task.createdDate {
          Text(String(format: String(appLocalized: "创建于 %@"), TodoDateCoding.formatCreatedDate(created)))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else {
          HStack(spacing: 4) {
            Image(systemName: "folder")
              .font(.caption2)
            Text(store.listTitle(for: task.listID))
              .lineLimit(1)
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(titleDraft.isEmpty ? task.title : titleDraft, forType: .string)
        } label: {
          Image(systemName: "doc.on.doc")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("拷贝标题")
        .accessibilityLabel("拷贝标题")

        Button(role: .destructive) {
          onConfirmDelete(task)
        } label: {
          Image(systemName: "trash")
            .foregroundStyle(Color.augmaCritical)
        }
        .buttonStyle(.borderless)
        .help("删除待办")
        .accessibilityLabel("删除待办")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
    .background(.bar)
  }

  // MARK: - Draft Synchronization & Helpers

  private func registerFlushHook() {
    store.registerFlushDraftsHandler(id: inspectorRegistrationID) { [weak store] in
      guard let store else { return true }
      return flushDraftsAgainstStore(store, targetTaskID: taskID)
    }
  }

  private func syncDraftsFromTask(_ task: YunleTodoRecord?) {
    debounceTask?.cancel()
    debounceTask = nil
    editingStepID = nil
    editingStepTitle = ""
    let uid = store.currentAccountUID ?? ""
    draftSessionKey = "\(uid):\(task?.id.uuidString ?? "")"
    if let task, let pending = unsavedDrafts[task.id] {
      titleDraft = pending.title ?? task.title
      titleDirty = pending.title != nil
      noteDraft = pending.note ?? ((task.bodyIsHTML == true) ? "" : (task.body ?? ""))
      noteDirty = pending.note != nil
      editingHTMLAsPlain = pending.editingHTML
    } else {
      titleDraft = task?.title ?? ""
      titleDirty = false
      noteDraft = (task?.bodyIsHTML == true) ? "" : (task?.body ?? "")
      noteDirty = false
      editingHTMLAsPlain = false
    }
    registerFlushHook()
  }

  private func refreshCleanDraftsFromTask(_ task: YunleTodoRecord?) {
    guard let task,
          let uid = store.currentAccountUID,
          draftSessionKey == "\(uid):\(task.id.uuidString)" else { return }
    if !titleDirty {
      titleDraft = task.title
    }
    if !noteDirty && (!task.bodyIsHTML || editingHTMLAsPlain) {
      noteDraft = task.body ?? ""
    }
  }

  private func scheduleDraftDebounce(for id: UUID) {
    let expectedKey = draftSessionKey
    debounceTask?.cancel()
    debounceTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(600))
      guard !Task.isCancelled, expectedKey == draftSessionKey else { return }
      _ = flushDraftsSync(for: id)
    }
  }

  @discardableResult
  private func flushDraftsSync(for targetID: UUID?) -> Bool {
    debounceTask?.cancel()
    debounceTask = nil
    return flushDraftsAgainstStore(store, targetTaskID: targetID)
  }

  private func currentDraftSnapshot(for targetTaskID: UUID) -> TodoDraftSnapshot? {
    guard let currentUID = store.currentAccountUID,
          draftSessionKey == "\(currentUID):\(targetTaskID.uuidString)" else {
      return nil
    }
    let cleanStep = editingStepTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let snapshot = TodoDraftSnapshot(
      title: titleDirty ? titleDraft : nil,
      note: noteDirty ? noteDraft : nil,
      editingHTML: editingHTMLAsPlain,
      stepRenameID: (!cleanStep.isEmpty ? editingStepID : nil),
      stepRenameTitle: (!cleanStep.isEmpty ? cleanStep : nil)
    )
    return snapshot.isEmpty ? nil : snapshot
  }

  private func flushDraftsAgainstStore(_ targetStore: YunleTodoStore, targetTaskID: UUID?) -> Bool {
    // First retry any previously failed drafts for other tasks so app termination never drops them silently.
    var allSaved = true
    for (pendingID, draft) in unsavedDrafts where pendingID != targetTaskID {
      if targetStore.applyDraftSnapshot(draft, to: pendingID) {
        unsavedDrafts.removeValue(forKey: pendingID)
      } else {
        allSaved = false
      }
    }

    guard let targetTaskID,
          let currentUID = targetStore.currentAccountUID,
          draftSessionKey == "\(currentUID):\(targetTaskID.uuidString)",
          let current = targetStore.records[targetTaskID],
          current.kind == .task,
          current.deletedAt == nil else {
      return allSaved
    }

    guard let snapshot = currentDraftSnapshot(for: targetTaskID) else {
      titleDirty = false
      noteDirty = false
      unsavedDrafts.removeValue(forKey: targetTaskID)
      return allSaved
    }
    let persisted = targetStore.applyDraftSnapshot(snapshot, to: targetTaskID)
    if persisted {
      titleDirty = false
      noteDirty = false
      editingStepID = nil
      unsavedDrafts.removeValue(forKey: targetTaskID)
    }
    return allSaved && persisted
  }

  private func submitNewStep(taskID: UUID) {
    let clean = newStepTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    if store.addChecklistItem(taskID, title: clean, now: .now) {
      newStepTitle = ""
      stepInputFocused = true
    }
  }

  private func commitStepRename(taskID: UUID, itemID: String) {
    if store.renameChecklistItem(taskID, itemID: itemID, title: editingStepTitle) {
      editingStepID = nil
    }
  }

  private func setReminderWithPermissionCheck(taskID: UUID, date: Date) {
    store.setReminder(taskID, date: date)
    Task {
      await store.reminders.refreshPermission()
      if store.reminders.authorizationStatus == .notDetermined {
        await store.reminders.requestPermission()
      }
    }
  }

  private func nextMondayMorning(from date: Date) -> Date {
    let cal = Calendar.current
    var next = cal.nextDate(after: date, matching: DateComponents(weekday: 2), matchingPolicy: .nextTime) ?? date.addingTimeInterval(86400 * 7)
    next = cal.date(bySettingHour: 9, minute: 0, second: 0, of: next, matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? next
    return next
  }
}

struct TodoThumbnailLoadState {
  private(set) var activeRequest: (id: UUID, key: String)?
  private(set) var loadedKey: String?
  private(set) var image: NSImage?

  mutating func beginRequest(for key: String) -> UUID {
    if loadedKey != key {
      loadedKey = nil
      image = nil
    }
    let token = UUID()
    activeRequest = (id: token, key: key)
    return token
  }

  @discardableResult
  mutating func completeRequest(token: UUID, key: String, image loaded: NSImage?, isCancelled: Bool) -> Bool {
    guard !isCancelled,
          let activeRequest,
          activeRequest.id == token,
          activeRequest.key == key else {
      return false
    }
    if let loaded {
      loadedKey = key
      image = loaded
      return true
    }
    if loadedKey != key {
      image = nil
    }
    return false
  }
}

private struct TodoImageThumbnailCard: View {
  let item: TodoAttachmentItem
  let accountUID: String
  let backupToken: String
  var bytesLoader: (@MainActor () async throws -> Data)? = nil
  let onOpen: () -> Void
  let onQuickLook: () -> Void
  let onSave: () -> Void
  var onDelete: (() -> Void)? = nil

  @ObservedObject private var previewer = TodoAttachmentPreviewer.shared
  @State private var loadState = TodoThumbnailLoadState()
  @State private var hovered = false
  @State private var reloadNonce = 0

  private var effectiveBackupToken: String {
    if case .migration = item.source {
      return backupToken
    }
    return ""
  }

  private var thumbnailIdentityKey: String {
    "\(accountUID):\(effectiveBackupToken):\(item.id)"
  }

  private var displayedThumbnail: NSImage? {
    guard loadState.loadedKey == thumbnailIdentityKey else { return nil }
    return loadState.image
  }

  var body: some View {
    Button(action: onOpen) {
      ZStack(alignment: .bottomLeading) {
        if let thumbnail = displayedThumbnail {
          Image(nsImage: thumbnail)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(height: 92)
            .frame(maxWidth: .infinity)
            .clipped()
        } else {
          RoundedRectangle(cornerRadius: 8)
            .fill(.quaternary.opacity(0.45))
            .frame(height: 92)
            .overlay {
              Image(systemName: "photo")
                .foregroundStyle(.secondary)
            }
        }

        LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
          .frame(height: 32)
        Text(item.filename)
          .font(.caption2)
          .foregroundStyle(.white)
          .lineLimit(1)
          .padding(.horizontal, 6)
          .padding(.bottom, 5)
      }
      .clipShape(RoundedRectangle(cornerRadius: 8))
      .overlay {
        RoundedRectangle(cornerRadius: 8)
          .stroke(hovered ? Color.augmaAccent : Color.primary.opacity(0.12), lineWidth: hovered ? 1.5 : 0.5)
      }
    }
    .buttonStyle(.plain)
    .overlay(alignment: .topTrailing) {
      if let onDelete, hovered {
        Button(action: onDelete) {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 16))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.black.opacity(0.65))
        }
        .buttonStyle(.plain)
        .padding(5)
        .help("删除附件")
        .accessibilityLabel("删除附件")
      }
    }
    .onHover { hovered = $0 }
    .onKeyPress(.space) {
      onQuickLook()
      return .handled
    }
    .contextMenu {
      Button("预览图片", systemImage: "photo") { onOpen() }
      Button("Quick Look", systemImage: "eye") { onQuickLook() }
      Divider()
      Button("另存为…", systemImage: "square.and.arrow.down") { onSave() }
      if let onDelete {
        Divider()
        Button("删除附件", systemImage: "trash", role: .destructive, action: onDelete)
      }
    }
    .onChange(of: previewer.deleteEndGenerations) { oldGens, newGens in
      let loadedID = (loadState.loadedKey == thumbnailIdentityKey && loadState.image != nil) ? item.id : nil
      if case .cloud = item.source,
         TodoImageLightboxView.shouldReloadAfterDeleteGenerationChanged(
           currentID: item.id,
           loadedAttachmentID: loadedID,
           oldGenerations: oldGens,
           newGenerations: newGens,
           revokedIDs: previewer.revokedAttachmentIDs
         ) {
        reloadNonce += 1
      }
    }
    .task(id: "\(thumbnailIdentityKey):\(reloadNonce)") {
      let key = thumbnailIdentityKey
      let token = loadState.beginRequest(for: key)
      let loaded = await TodoAttachmentPreviewer.shared.thumbnail(
        for: item,
        accountUID: accountUID,
        backupToken: effectiveBackupToken,
        bytesLoader: bytesLoader
      )
      loadState.completeRequest(token: token, key: key, image: loaded, isCancelled: Task.isCancelled)
    }
  }
}

private struct TodoUploadingAttachmentCard: View {
  let upload: TodoAttachmentUpload
  let previewData: Data?
  let canRetry: Bool
  let onRetry: () -> Void
  let onDismiss: () -> Void

  @State private var thumbnail: NSImage?

  var body: some View {
    ZStack {
      if let thumbnail {
        Image(nsImage: thumbnail)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(height: 92)
          .frame(maxWidth: .infinity)
          .clipped()
      } else {
        RoundedRectangle(cornerRadius: 8)
          .fill(.quaternary.opacity(0.45))
          .frame(height: 92)
      }

      Color.black.opacity(0.45)

      switch upload.state {
      case .uploading:
        VStack(spacing: 4) {
          ProgressView()
            .controlSize(.small)
            .tint(.white)
          Text("上传中…")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white)
        }
      case .failed(let message):
        VStack(spacing: 5) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(Color.augmaCritical)
          Text(message)
            .font(.caption2)
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 6)
          HStack(spacing: 8) {
            if canRetry {
              Button("重试", action: onRetry)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            Button("移除", action: onDismiss)
              .buttonStyle(.bordered)
              .controlSize(.mini)
          }
        }
        .padding(4)
      }
    }
    .frame(height: 92)
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay {
      RoundedRectangle(cornerRadius: 8)
        .stroke(
          {
            if case .failed = upload.state { return Color.augmaCritical.opacity(0.75) }
            return Color.primary.opacity(0.15)
          }(),
          lineWidth: 1
        )
    }
    .task(id: upload.id) {
      guard let previewData else { return }
      thumbnail = await Task.detached(priority: .utility) {
        TodoAttachmentPreviewer.decodeImage(from: previewData, maxPixelSize: 360)
      }.value
    }
  }
}

private struct TodoCustomRecurrenceEditor: View {
  let initialRule: TodoRecurrenceRule?
  let anchorDate: Date
  let onCancel: () -> Void
  let onSave: (TodoRecurrenceRule) -> Void

  @State private var patternType: TodoRecurrencePatternType
  @State private var interval: Int
  @State private var weekdays: Set<TodoWeekday>
  @State private var rangeType: TodoRecurrenceRangeType
  @State private var endDate: Date
  @State private var occurrences: Int

  init(initialRule: TodoRecurrenceRule?, anchorDate: Date, onCancel: @escaping () -> Void, onSave: @escaping (TodoRecurrenceRule) -> Void) {
    self.initialRule = initialRule
    self.anchorDate = anchorDate
    self.onCancel = onCancel
    self.onSave = onSave
    let supportedType = (initialRule?.isSupported == true) ? initialRule!.pattern.type : .weekly
    _patternType = State(initialValue: supportedType)
    _interval = State(initialValue: max(1, initialRule?.pattern.interval ?? 1))
    let defaultDay = TodoWeekday(calendarWeekday: Calendar.current.component(.weekday, from: anchorDate)) ?? .monday
    _weekdays = State(initialValue: Set(initialRule?.pattern.daysOfWeek.isEmpty == false ? initialRule!.pattern.daysOfWeek : [defaultDay]))
    _rangeType = State(initialValue: initialRule?.range.type ?? .noEnd)
    let parsedEnd = initialRule?.range.endDate
      .flatMap(TodoDateCoding.parseCivilDayString)
      .flatMap { Calendar.current.date(from: $0) }
    let defaultEnd = parsedEnd
      ?? Calendar.current.date(byAdding: .month, value: 3, to: anchorDate)
      ?? anchorDate
    _endDate = State(initialValue: defaultEnd)
    _occurrences = State(initialValue: max(1, initialRule?.range.numberOfOccurrences ?? 5))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("自定义重复").font(.headline)

      HStack {
        Stepper(value: $interval, in: 1...99) {
          Text(String(format: String(appLocalized: "每 %lld"), interval))
        }
        Picker("周期", selection: $patternType) {
          Text("天").tag(TodoRecurrencePatternType.daily)
          Text("周").tag(TodoRecurrencePatternType.weekly)
          Text("月").tag(TodoRecurrencePatternType.absoluteMonthly)
          Text("年").tag(TodoRecurrencePatternType.absoluteYearly)
        }
        .labelsHidden()
      }

      if patternType == .weekly {
        HStack(spacing: 4) {
          ForEach([TodoWeekday.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday], id: \.self) { day in
            let isOn = Binding<Bool>(
              get: { weekdays.contains(day) },
              set: { selected in
                if selected {
                  weekdays.insert(day)
                } else if weekdays.count > 1 {
                  weekdays.remove(day)
                }
              }
            )
            Toggle(day.shortLabel, isOn: isOn)
              .toggleStyle(.button)
              .tint(isOn.wrappedValue ? Color.augmaAccent : .secondary)
              .controlSize(.small)
          }
        }
      }

      Picker("结束条件", selection: $rangeType) {
        Text("永不结束").tag(TodoRecurrenceRangeType.noEnd)
        Text("截止日期").tag(TodoRecurrenceRangeType.endDate)
        Text("重复次数").tag(TodoRecurrenceRangeType.numbered)
      }

      if rangeType == .endDate {
        DatePicker("结束于", selection: $endDate, displayedComponents: [.date])
      } else if rangeType == .numbered {
        Stepper(value: $occurrences, in: 1...999) {
          Text(String(format: String(appLocalized: "共 %lld 次"), occurrences))
        }
      }

      HStack {
        Button("取消", action: onCancel)
        Spacer()
        Button("应用") {
          let cal = Calendar.current
          let comps = cal.dateComponents([.month, .day], from: anchorDate)
          let preservedFirstDay = initialRule?.pattern.firstDayOfWeek ?? .monday
          let samePatternType = initialRule?.pattern.type == patternType
          let resolvedDayOfMonth: Int?
          if patternType == .absoluteMonthly || patternType == .absoluteYearly {
            resolvedDayOfMonth = samePatternType ? initialRule?.pattern.dayOfMonth : comps.day
          } else {
            resolvedDayOfMonth = nil
          }
          let resolvedMonth: Int? = patternType == .absoluteYearly
            ? (samePatternType ? initialRule?.pattern.month : comps.month)
            : nil
          let pattern = TodoRecurrencePattern(
            type: patternType,
            interval: interval,
            daysOfWeek: patternType == .weekly ? TodoWeekday.allCases.filter { weekdays.contains($0) } : [],
            firstDayOfWeek: preservedFirstDay,
            dayOfMonth: resolvedDayOfMonth,
            month: resolvedMonth,
            extra: initialRule?.pattern.extra ?? [:]
          )
          let range = TodoRecurrenceRange(
            type: rangeType,
            startDate: initialRule?.range.startDate ?? TodoDateCoding.localDayString(for: anchorDate),
            endDate: rangeType == .endDate ? TodoDateCoding.localDayString(for: endDate) : nil,
            numberOfOccurrences: rangeType == .numbered ? occurrences : nil,
            recurrenceTimeZone: initialRule != nil ? initialRule?.range.recurrenceTimeZone : TimeZone.current.identifier,
            extra: initialRule?.range.extra ?? [:]
          )
          onSave(TodoRecurrenceRule(pattern: pattern, range: range))
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(14)
    .frame(width: 340)
  }
}

private struct TodoAddToCalendarPopover: View {
  @ObservedObject var calendar: TodoCalendarService
  let initialNotes: String?
  let onDismiss: () -> Void

  @State private var title: String
  @State private var isAllDay = false
  @State private var startDate: Date
  @State private var durationMinutes = 60
  @State private var selectedCalendarID = ""
  @State private var saving = false
  @State private var errorMessage: String?
  @State private var didSave = false
  @State private var isDismissed = false

  init(initialTitle: String,
       initialNotes: String?,
       initialDate: Date,
       calendar: TodoCalendarService,
       onDismiss: @escaping () -> Void) {
    self.calendar = calendar
    self.initialNotes = initialNotes
    self.onDismiss = onDismiss
    _title = State(initialValue: initialTitle)

    let cal = Calendar.current
    let now = Date.now
    let defaultTime: Date
    if cal.isDate(initialDate, inSameDayAs: now) {
      let nextHour = cal.date(byAdding: .hour, value: 1, to: now) ?? now
      let comps = cal.dateComponents([.year, .month, .day, .hour], from: nextHour)
      defaultTime = cal.date(from: comps) ?? nextHour
    } else {
      defaultTime = cal.date(bySettingHour: 9, minute: 0, second: 0, of: initialDate, matchingPolicy: .nextTime, repeatedTimePolicy: .first) ?? initialDate
    }
    _startDate = State(initialValue: defaultTime)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("添加到系统日历").font(.headline)

      TextField("日程标题", text: $title)
        .textFieldStyle(.roundedBorder)

      Toggle("全天日程", isOn: $isAllDay)

      DatePicker(
        "开始时间",
        selection: $startDate,
        displayedComponents: isAllDay ? [.date] : [.date, .hourAndMinute]
      )

      if !isAllDay {
        Picker("时长", selection: $durationMinutes) {
          Text("30 分钟").tag(30)
          Text("1 小时").tag(60)
          Text("2 小时").tag(120)
        }
      }

      if calendar.accessState == .fullAccess && !calendar.writableCalendars.isEmpty {
        Picker("目标日历", selection: $selectedCalendarID) {
          Text("默认日历").tag("")
          ForEach(calendar.writableCalendars) { cal in
            Text(cal.title).tag(cal.id)
          }
        }
      } else {
        Text("将保存到 macOS 默认日历，不额外添加重复提醒。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(Color.augmaCritical)
      } else if didSave {
        Label("已添加到日历", systemImage: "checkmark.circle.fill")
          .font(.caption)
          .foregroundStyle(Color.augmaHealthy)
      }

      HStack {
        Button("取消", action: onDismiss)
        Spacer()
        Button(saving ? "添加中…" : "添加") {
          submit()
        }
        .buttonStyle(.borderedProminent)
        .disabled(saving || didSave || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(14)
    .frame(width: 310)
    .task {
      await calendar.refreshAvailableCalendars()
    }
    .onDisappear {
      isDismissed = true
    }
  }

  private func submit() {
    let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanTitle.isEmpty, !saving, !didSave else { return }
    saving = true
    errorMessage = nil
    let request = TodoCalendarCreateRequest(
      title: cleanTitle,
      notes: initialNotes,
      startDate: startDate,
      endDate: startDate.addingTimeInterval(TimeInterval(durationMinutes * 60)),
      isAllDay: isAllDay,
      calendarID: selectedCalendarID.isEmpty ? nil : selectedCalendarID
    )
    Task {
      let result = await calendar.createEvent(request)
      switch result {
      case .success:
        didSave = true
        saving = false
        try? await Task.sleep(for: .milliseconds(450))
        guard !isDismissed else { return }
        onDismiss()
      case .failure(let error):
        saving = false
        errorMessage = error.localizedDescription
      }
    }
  }
}
