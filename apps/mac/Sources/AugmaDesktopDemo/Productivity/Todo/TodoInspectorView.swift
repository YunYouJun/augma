import SwiftUI
import UniformTypeIdentifiers

struct TodoInspectorView: View {
  let taskID: UUID?
  @ObservedObject var store: YunleTodoStore
  @ObservedObject var reminders: TodoReminderScheduler
  let now: Date
  let onOpenLightbox: ([TodoAttachmentItem], Int) -> Void
  let onQuickLook: (TodoAttachmentItem) -> Void
  let onSaveAttachment: (TodoAttachmentItem) -> Void
  let onConfirmDelete: (YunleTodoRecord) -> Void

  @State private var draftSessionKey: String = ""
  @State private var titleDraft = ""
  @State private var noteDraft = ""
  @State private var titleDirty = false
  @State private var noteDirty = false
  @State private var unsavedDrafts: [UUID: (title: String?, note: String?, editingHTML: Bool)] = [:]
  @State private var editingHTMLAsPlain = false
  @State private var newStepTitle = ""
  @State private var editingStepID: String?
  @State private var editingStepTitle = ""
  @State private var debounceTask: Task<Void, Never>?

  @State private var pickingCustomDue = false
  @State private var customDueDate: Date = .now
  @State private var pickingCustomReminder = false
  @State private var customReminderDate: Date = .now
  @State private var pickingCustomRecurrence = false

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
    return (store.migrationFiles[task.id] ?? []).map { TodoAttachmentItem(taskID: task.id, file: $0) }
  }

  var body: some View {
    Group {
      if let task {
        inspectorContent(for: task)
      } else {
        ContentUnavailableView("选择一条待办", systemImage: "checklist", description: Text("在列表中点选待办即可查看子步骤、提醒、附件与备注。"))
      }
    }
    .onAppear {
      registerFlushHook()
      syncDraftsFromTask(task)
    }
    .onChange(of: taskID) { oldID, newID in
      if let oldID, !flushDraftsSync(for: oldID) {
        unsavedDrafts[oldID] = (
          titleDirty ? titleDraft : nil,
          noteDirty ? noteDraft : nil,
          editingHTMLAsPlain
        )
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
      _ = flushDraftsSync(for: taskID)
      store.onFlushDrafts = nil
    }
  }

  private func inspectorContent(for task: YunleTodoRecord) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        headerCard(for: task)
        stepsCard(for: task)
        planningCard(for: task)
        if !attachments.isEmpty || store.migrationBackupNeedsReselect {
          attachmentsCard(for: task)
        }
        notesCard(for: task)
      }
      .padding(14)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      footerBar(for: task)
    }
    .accessibilityIdentifier("todo-inspector")
  }

  // MARK: - Cards

  private func headerCard(for task: YunleTodoRecord) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Button {
        _ = flushDraftsSync(for: task.id)
        store.toggleCompletion(task.id, now: now)
      } label: {
        Image(systemName: task.completed ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 18))
          .foregroundStyle(task.completed ? Color.augmaCyan : .secondary)
          .padding(.top, 2)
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
        .font(.title3.weight(.semibold))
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
          .padding(.top, 3)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel(task.important ? String(appLocalized: "取消重要标记") : String(appLocalized: "标记为重要"))
    }
    .padding(12)
    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
  }

  private func stepsCard(for task: YunleTodoRecord) -> some View {
    let items = task.checklistItems
    return VStack(alignment: .leading, spacing: 8) {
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
            Button("升级为独立待办") { store.promoteChecklistItemToTask(task.id, itemID: item.id, now: now) }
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
      .padding(.top, 2)
    }
    .padding(12)
    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
  }

  private func planningCard(for task: YunleTodoRecord) -> some View {
    let inMyDay = task.isInMyDay(on: now)
    let due = task.dueDate()
    let reminder = task.reminderDate
    let recurrence = task.recurrenceRule

    return VStack(spacing: 0) {
      // My Day
      HStack {
        Button {
          store.toggleMyDay(task.id, now: now)
        } label: {
          HStack(spacing: 10) {
            Image(systemName: "sun.max")
              .foregroundStyle(inMyDay ? Color.augmaCyan : .secondary)
              .frame(width: 18)
            Text(inMyDay ? "已添加到「我的一天」" : "添加到「我的一天」")
              .foregroundStyle(inMyDay ? Color.augmaCyan : .primary)
            Spacer()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        if inMyDay {
          Button { store.toggleMyDay(task.id, now: now) } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("从「我的一天」移出")
        }
      }
      .padding(.vertical, 8)

      Divider()

      // Reminder
      VStack(alignment: .leading, spacing: 6) {
        HStack {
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
            HStack(spacing: 10) {
              Image(systemName: task.isReminderOn ? "bell.fill" : "bell")
                .foregroundStyle(task.isReminderOn ? Color.augmaUpload : .secondary)
                .frame(width: 18)
              if let reminder {
                Text(TodoDateCoding.formatDateTime(reminder, now: now))
                  .foregroundStyle(Color.augmaUpload)
              } else {
                Text("提醒我")
                  .foregroundStyle(.primary)
              }
              Spacer()
            }
          }
          .menuStyle(.borderlessButton)

          if task.isReminderOn {
            Button { store.setReminder(task.id, date: nil) } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("清除提醒")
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
          .padding(.leading, 28)
        }
        if let msg = reminders.permissionMessage {
          Text(msg).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
        }
      }
      .padding(.vertical, 8)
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
      HStack {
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
          HStack(spacing: 10) {
            Image(systemName: "calendar")
              .foregroundStyle(due != nil ? (task.isOverdue(now: now) ? Color.augmaCritical : Color.augmaUpload) : .secondary)
              .frame(width: 18)
            if let due {
              Text(TodoDateCoding.formatDueDate(due, now: now))
                .foregroundStyle(task.isOverdue(now: now) ? Color.augmaCritical : Color.augmaUpload)
            } else {
              Text("添加截止日期")
                .foregroundStyle(.primary)
            }
            Spacer()
          }
        }
        .menuStyle(.borderlessButton)

        if due != nil {
          Button { store.setDueDate(task.id, date: nil) } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("移除截止时间")
        }
      }
      .padding(.vertical, 8)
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

      // Recurrence
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Menu {
            Button("每天") {
              let start = TodoDateCoding.localDayString(for: due ?? now)
              store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                pattern: TodoRecurrencePattern(type: .daily, interval: 1),
                range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
              ), defaultDueDate: now)
            }
            Button("工作日") {
              let start = TodoDateCoding.localDayString(for: due ?? now)
              store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                pattern: TodoRecurrencePattern(type: .weekly, interval: 1, daysOfWeek: [.monday, .tuesday, .wednesday, .thursday, .friday], firstDayOfWeek: .monday),
                range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
              ), defaultDueDate: now)
            }
            Button("每周") {
              let base = due ?? now
              let weekday = TodoWeekday(calendarWeekday: Calendar.current.component(.weekday, from: base)) ?? .monday
              let start = TodoDateCoding.localDayString(for: base)
              store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                pattern: TodoRecurrencePattern(type: .weekly, interval: 1, daysOfWeek: [weekday], firstDayOfWeek: .monday),
                range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
              ), defaultDueDate: now)
            }
            Button("每月") {
              let base = due ?? now
              let day = Calendar.current.component(.day, from: base)
              let start = TodoDateCoding.localDayString(for: base)
              store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                pattern: TodoRecurrencePattern(type: .absoluteMonthly, interval: 1, dayOfMonth: day),
                range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
              ), defaultDueDate: now)
            }
            Button("每年") {
              let base = due ?? now
              let comps = Calendar.current.dateComponents([.month, .day], from: base)
              let start = TodoDateCoding.localDayString(for: base)
              store.setRecurrence(task.id, rule: TodoRecurrenceRule(
                pattern: TodoRecurrencePattern(type: .absoluteYearly, interval: 1, dayOfMonth: comps.day, month: comps.month),
                range: TodoRecurrenceRange(type: .noEnd, startDate: start, recurrenceTimeZone: TimeZone.current.identifier)
              ), defaultDueDate: now)
            }
            Divider()
            Button("自定义重复…") { pickingCustomRecurrence = true }
            if task.hasRawRecurrence {
              Divider()
              Button("清除重复") { store.setRecurrence(task.id, rule: nil) }
            }
          } label: {
            HStack(spacing: 10) {
              Image(systemName: "repeat")
                .foregroundStyle(task.hasRawRecurrence ? Color.augmaUpload : .secondary)
                .frame(width: 18)
              if let recurrence {
                Text(recurrence.summaryText)
                  .foregroundStyle(recurrence.isSupported ? Color.augmaUpload : Color.augmaAccent)
              } else if task.hasRawRecurrence {
                Text("自定义重复（保留原配置）")
                  .foregroundStyle(Color.augmaAccent)
              } else {
                Text("重复")
                  .foregroundStyle(.primary)
              }
              Spacer()
            }
          }
          .menuStyle(.borderlessButton)

          if task.hasRawRecurrence {
            Button { store.setRecurrence(task.id, rule: nil) } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("清除重复")
          }
        }

        if task.hasRawRecurrence && (recurrence == nil || recurrence?.isSupported == false) {
          Text("保留原有高级重复规则，完成时暂不自动生成下一次。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 28)
        }
      }
      .padding(.vertical, 8)
      .popover(isPresented: $pickingCustomRecurrence) {
        TodoCustomRecurrenceEditor(
          initialRule: recurrence,
          anchorDate: due ?? now,
          onCancel: { pickingCustomRecurrence = false },
          onSave: { newRule in
            store.setRecurrence(task.id, rule: newRule, defaultDueDate: now)
            pickingCustomRecurrence = false
          }
        )
      }

      Divider()

      // List assignment
      HStack {
        Image(systemName: "folder")
          .foregroundStyle(.secondary)
          .frame(width: 18)
        Picker("所属清单", selection: Binding(
          get: { task.listID?.uuidString.lowercased() ?? "" },
          set: { raw in
            store.moveTask(task.id, toList: UUID(uuidString: raw))
          }
        )) {
          Text("收件箱").tag("")
          if let currentID = task.listID, !store.lists.contains(where: { $0.id == currentID }) {
            Text("原清单不可用").tag(currentID.uuidString.lowercased())
          }
          ForEach(store.lists) { list in
            Text(list.title).tag(list.id.uuidString.lowercased())
          }
        }
        .labelsHidden()
      }
      .padding(.vertical, 8)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
  }

  private func attachmentsCard(for task: YunleTodoRecord) -> some View {
    let imageItems = attachments.filter(\.isImage)
    let otherItems = attachments.filter { !$0.isImage }

    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("附件").font(.subheadline.weight(.medium))
        Spacer()
        if !attachments.isEmpty {
          Text("\(attachments.count)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
      }

      if !imageItems.isEmpty {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
          ForEach(Array(imageItems.enumerated()), id: \.element.id) { index, item in
            TodoImageThumbnailCard(
              item: item,
              accountUID: store.currentAccountUID ?? "",
              backupToken: store.migrationBackupToken,
              onOpen: { onOpenLightbox(imageItems, index) },
              onQuickLook: { onQuickLook(item) },
              onSave: { onSaveAttachment(item) }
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
    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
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
          .lineLimit(3...12)
          .focused($noteFocused)
          .onChange(of: noteFocused) { _, focused in
            if !focused { _ = flushDraftsSync(for: task.id) }
          }
          .accessibilityIdentifier("todo-inspector-notes")
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
  }

  private func footerBar(for task: YunleTodoRecord) -> some View {
    VStack(spacing: 0) {
      Divider()
      HStack {
        if let created = task.createdDate {
          Text(String(format: String(appLocalized: "创建于 %@"), TodoDateCoding.formatCreatedDate(created)))
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("已同步待办")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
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
  }

  // MARK: - Draft Synchronization & Helpers

  private func registerFlushHook() {
    store.onFlushDrafts = { [weak store] in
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

  private func flushDraftsAgainstStore(_ targetStore: YunleTodoStore, targetTaskID: UUID?) -> Bool {
    // First retry any previously failed drafts for other tasks so app termination never drops them silently.
    var allSaved = true
    for (pendingID, draft) in unsavedDrafts where pendingID != targetTaskID {
      guard let record = targetStore.records[pendingID], record.kind == .task, record.deletedAt == nil else {
        unsavedDrafts.removeValue(forKey: pendingID)
        continue
      }
      var pendingPatch: [String: TodoPatchValue] = [:]
      if let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title != record.title {
        pendingPatch["title"] = .set(.string(String(title.prefix(512))))
      }
      if let note = draft.note, (!record.bodyIsHTML || draft.editingHTML) {
        let existingBody = record.body ?? ""
        if note != existingBody && !(existingBody.isEmpty && note.isEmpty) {
          pendingPatch["body"] = note.isEmpty ? .remove : .set(.object(["contentType": .string("text"), "content": .string(note)]))
        }
      }
      if pendingPatch.isEmpty || targetStore.patchTask(pendingID, patch: pendingPatch) {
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

    var patch: [String: TodoPatchValue] = [:]
    if titleDirty {
      let trimmedTitle = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmedTitle.isEmpty && trimmedTitle != current.title {
        patch["title"] = .set(.string(String(trimmedTitle.prefix(512))))
      }
    }

    if noteDirty && (!current.bodyIsHTML || editingHTMLAsPlain) {
      let existingBody = current.body ?? ""
      if noteDraft != existingBody && !(existingBody.isEmpty && noteDraft.isEmpty) {
        if noteDraft.isEmpty {
          patch["body"] = .remove
        } else {
          patch["body"] = .set(.object(["contentType": .string("text"), "content": .string(noteDraft)]))
        }
      }
    }

    if let stepID = editingStepID {
      let cleanStep = editingStepTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleanStep.isEmpty {
        if targetStore.renameChecklistItem(targetTaskID, itemID: stepID, title: cleanStep) {
          editingStepID = nil
        } else {
          allSaved = false
        }
      } else {
        editingStepID = nil
      }
    }

    guard !patch.isEmpty else {
      titleDirty = false
      noteDirty = false
      unsavedDrafts.removeValue(forKey: targetTaskID)
      return allSaved
    }
    let persisted = targetStore.patchTask(targetTaskID, patch: patch)
    if persisted {
      titleDirty = false
      noteDirty = false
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

private struct TodoImageThumbnailCard: View {
  let item: TodoAttachmentItem
  let accountUID: String
  let backupToken: String
  let onOpen: () -> Void
  let onQuickLook: () -> Void
  let onSave: () -> Void

  @State private var thumbnail: NSImage?
  @State private var hovered = false

  var body: some View {
    Button(action: onOpen) {
      ZStack(alignment: .bottomLeading) {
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
    }
    .task(id: "\(accountUID):\(backupToken):\(item.id)") {
      thumbnail = await TodoAttachmentPreviewer.shared.thumbnail(for: item, accountUID: accountUID, backupToken: backupToken)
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
