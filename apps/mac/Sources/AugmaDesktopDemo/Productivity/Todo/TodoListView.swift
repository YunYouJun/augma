import SwiftUI

struct TodoListView: View {
  @ObservedObject var store: YunleTodoStore
  @ObservedObject var calendar: TodoCalendarService
  @Binding var scope: TodoScope
  @Binding var selectedTaskID: UUID?
  @Binding var search: String
  @Binding var plannedFilter: TodoPlannedFilter
  let now: Date
  var isEmbedded: Bool = false
  var quickAddFocused: FocusState<Bool>.Binding
  let onActivateTask: (UUID) -> Void
  let onReselectBackup: () -> Void
  let onDeleteTask: (YunleTodoRecord) -> Void

  @State private var completedExpanded = false
  @State private var agendaExpanded = true
  @State private var dropTargetedTaskID: UUID?
  @FocusState private var listFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let sortPref = store.sortPreference(for: scope)
    let showCompleted = store.showCompleted(for: scope)
    let result = store.filteredAndSortedTasks(
      scope: scope,
      search: search,
      includeCompleted: showCompleted,
      now: now
    )
    let cleanSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
    let canManuallyReorder = scope != .planned && sortPref.field == .manualDefault && cleanSearch.isEmpty
    let todayEvents: [TodoCalendarEvent] = scope == .myDay
      ? filteredEvents(calendar.events(on: now), query: cleanSearch)
      : []
    let plannedSections = scope == .planned
      ? store.plannedSections(search: search, filter: plannedFilter, includeCompleted: showCompleted, now: now)
      : []
    let plannedCombined = scope == .planned
      ? buildPlannedCombined(taskSections: plannedSections, query: cleanSearch)
      : []
    let showCalendarAgendaNotice = calendar.isAgendaEnabled
      && (calendar.accessState == .denied || calendar.accessState == .writeOnly || calendar.statusMessage != nil)
    let hasMyDayAgendaNotice = scope == .myDay && showCalendarAgendaNotice
    let hasPlannedAgendaNotice = scope == .planned && plannedFilter != .overdue && showCalendarAgendaNotice
    let visibleTaskIDs: [UUID] = switch scope {
    case .planned:
      plannedCombined.flatMap { $0.tasks.map(\.id) }
    default:
      result.open.map(\.0.id) + (completedExpanded ? result.completed.map(\.0.id) : [])
    }
    let isEmptyResult: Bool = switch scope {
    case .planned:
      plannedCombined.isEmpty && !hasPlannedAgendaNotice
    case .myDay:
      result.open.isEmpty && result.completed.isEmpty && todayEvents.isEmpty && !hasMyDayAgendaNotice
    default:
      result.open.isEmpty && result.completed.isEmpty
    }

    VStack(spacing: 0) {
      banners(sortPref: sortPref)

      ScrollViewReader { proxy in
        taskList(
          result: result,
          todayEvents: todayEvents,
          hasMyDayAgendaNotice: hasMyDayAgendaNotice,
          hasPlannedAgendaNotice: hasPlannedAgendaNotice,
          plannedCombined: plannedCombined,
          canManuallyReorder: canManuallyReorder
        )
          .id(scope)
          .transition(.opacity)
          .focusable()
          .focused($listFocused)
          .focusEffectDisabled()
          .onMoveCommand { direction in
            moveSelection(direction, visibleTaskIDs: visibleTaskIDs, proxy: proxy)
          }
          .overlay {
            if isEmptyResult {
              emptyState
            }
          }
          .safeAreaBar(edge: .bottom, spacing: 8) {
            VStack(spacing: 8) {
              if let banner = store.undoRecurringBanner {
                undoBannerView(banner)
              }
              TodoQuickAddBar(
                scope: scope,
                lists: store.lists,
                now: now,
                isFocused: quickAddFocused
              ) { title, listID, important, dueDate, reminderDate, inMyDay in
                if let createdID = store.createTask(
                  title: title,
                  listID: listID,
                  important: important,
                  dueDate: dueDate,
                  reminderDate: reminderDate,
                  inMyDay: inMyDay,
                  now: .now
                ) {
                  selectedTaskID = createdID
                  return true
                }
                return false
              }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
          }
          .scrollEdgeEffectStyle(.soft, for: .bottom)
          .onChange(of: selectedTaskID) { _, id in
            if let id {
              proxy.scrollTo(id)
            }
          }
      }
      .animation(reduceMotion ? nil : .augma(duration: 0.14), value: scope)
    }
  }

  private struct PlannedCombinedSection: Identifiable {
    let bucket: TodoPlannedBucket
    let tasks: [YunleTodoRecord]
    let events: [TodoCalendarEvent]
    var id: Int { bucket.id }
  }

  private func filteredEvents(_ events: [TodoCalendarEvent], query: String) -> [TodoCalendarEvent] {
    guard !query.isEmpty else { return events }
    return events.filter { event in
      event.title.localizedStandardContains(query)
        || (event.location?.localizedStandardContains(query) == true)
        || event.calendarTitle.localizedStandardContains(query)
    }
  }

  private func buildPlannedCombined(taskSections: [TodoPlannedSection], query: String) -> [PlannedCombinedSection] {
    let taskMap = Dictionary(uniqueKeysWithValues: taskSections.map { ($0.bucket, $0.tasks) })
    let allowedEventBuckets: Set<TodoPlannedBucket>
    if calendar.isAgendaEnabled && calendar.accessState == .fullAccess {
      switch plannedFilter {
      case .all: allowedEventBuckets = [.today, .tomorrow, .thisWeek]
      case .overdue: allowedEventBuckets = []
      case .today: allowedEventBuckets = [.today]
      case .thisWeek: allowedEventBuckets = [.today, .tomorrow, .thisWeek]
      }
    } else {
      allowedEventBuckets = []
    }

    return TodoPlannedBucket.allCases.compactMap { bucket in
      let tasks = taskMap[bucket] ?? []
      let events = allowedEventBuckets.contains(bucket)
        ? filteredEvents(calendar.events(for: bucket, now: now), query: query)
        : []
      guard !tasks.isEmpty || !events.isEmpty else { return nil }
      return PlannedCombinedSection(bucket: bucket, tasks: tasks, events: events)
    }
  }

  @ViewBuilder
  private func taskList(result: (open: [(YunleTodoRecord, String?)], completed: [(YunleTodoRecord, String?)]),
                        todayEvents: [TodoCalendarEvent],
                        hasMyDayAgendaNotice: Bool,
                        hasPlannedAgendaNotice: Bool,
                        plannedCombined: [PlannedCombinedSection],
                        canManuallyReorder: Bool) -> some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 2) {
        if scope == .planned {
          if hasPlannedAgendaNotice {
            calendarPermissionBanner
              .padding(.bottom, 6)
          }

          ForEach(Array(plannedCombined.enumerated()), id: \.element.id) { index, section in
            plannedHeader(section.bucket, tasks: section.tasks, eventCount: section.events.count)
              .font(.caption.weight(.semibold))
              .padding(.horizontal, 10)
              .padding(.top, index == 0 ? 2 : 10)
              .padding(.bottom, 4)

            ForEach(section.events) { event in
              TodoCalendarEventRow(event: event, includeDate: section.bucket == .thisWeek, now: now)
            }

            ForEach(section.tasks) { record in
              row(record, searchHint: nil)
                .id(record.id)
            }
          }
        } else {
          if scope == .myDay {
            if hasMyDayAgendaNotice {
              calendarPermissionBanner
                .padding(.bottom, 6)
            } else if !todayEvents.isEmpty {
              agendaSection(events: todayEvents)
                .padding(.bottom, 6)
            }
          }

          let openTaskIDs = result.open.map(\.0.id)
          ForEach(result.open, id: \.0.id) { record, hint in
            row(record, searchHint: hint, isDropTargeted: canManuallyReorder && dropTargetedTaskID == record.id)
              .id(record.id)
              .modifier(TodoTaskReorderDropModifier(
                enabled: canManuallyReorder,
                targetTaskID: record.id,
                records: store.records,
                onTargetChanged: { targeted in
                  if targeted {
                    dropTargetedTaskID = record.id
                  } else if dropTargetedTaskID == record.id {
                    dropTargetedTaskID = nil
                  }
                },
                onReorder: { draggedID in
                  withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
                    store.moveTaskOrder(draggedID, toTargetTask: record.id, in: scope, visibleOpenTaskIDs: openTaskIDs)
                  }
                }
              ))
          }

          if scope == .myDay && result.open.isEmpty && result.completed.isEmpty && (!todayEvents.isEmpty || hasMyDayAgendaNotice) {
            VStack(spacing: 4) {
              Text("专注今天")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
              Text("从左侧清单或右上角「建议」中挑选今天的待办。")
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
          }

          if !result.completed.isEmpty {
            Button {
              withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
                completedExpanded.toggle()
              }
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                  .font(.caption2.weight(.semibold))
                  .rotationEffect(.degrees(completedExpanded ? 90 : 0))
                Text(String(format: String(appLocalized: "已完成 (%lld)"), result.completed.count))
                  .font(.subheadline.weight(.medium))
                Spacer()
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .padding(.top, result.open.isEmpty ? 0 : 6)

            if completedExpanded {
              ForEach(result.completed, id: \.0.id) { record, hint in
                row(record, searchHint: hint)
                  .id(record.id)
              }
            }
          }
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
    }
    .accessibilityIdentifier("todo-task-list")
  }

  private var calendarPermissionBanner: some View {
    let statusError = (calendar.accessState == .notDetermined) ? calendar.statusMessage : nil
    return HStack(spacing: 8) {
      Image(systemName: "calendar.badge.exclamationmark")
        .foregroundStyle(.secondary)
      if let statusError {
        Text(statusError)
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        let message: LocalizedStringKey = calendar.accessState == .writeOnly
          ? "当前仅有日历写入权限，无法读取日程。请在系统设置中开启完全访问权限。"
          : "未获得系统日历权限，请在系统设置中允许 Augma 访问日历。"
        Text(message)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      if statusError != nil {
        Button("重试") {
          Task { await calendar.enableAgenda(referenceDate: now) }
        }
        .buttonStyle(.link)
        .font(.caption)
      } else {
        Button("打开系统设置") {
          calendar.openSystemCalendarSettings()
        }
        .buttonStyle(.link)
        .font(.caption)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }

  private func agendaSection(events: [TodoCalendarEvent]) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Button {
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          agendaExpanded.toggle()
        }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .rotationEffect(.degrees(agendaExpanded ? 90 : 0))
          Image(systemName: "calendar")
            .font(.caption)
            .foregroundStyle(Color.augmaCyan)
          Text(String(format: String(appLocalized: "今日日程 (%lld)"), events.count))
            .font(.caption.weight(.semibold))
          Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)

      if agendaExpanded {
        ForEach(events) { event in
          TodoCalendarEventRow(event: event, includeDate: false, now: now)
        }
      }
    }
  }

  @ViewBuilder
  private func banners(sortPref: TodoSortPreference) -> some View {
    if let error = store.error {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(Color.augmaCritical)
        Text(error)
          .font(.callout)
          .foregroundStyle(Color.augmaCritical)
          .textSelection(.enabled)
        Spacer()
        if store.canRetry {
          Button("重试") { Task { await store.retry() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(Color.augmaCritical.opacity(0.08))
    } else if store.canRetry {
      HStack(spacing: 8) {
        Image(systemName: "arrow.clockwise.icloud")
          .foregroundStyle(.secondary)
        Text(String(format: String(appLocalized: "有 %lld 项待同步更改"), store.pendingCount))
          .font(.callout)
          .foregroundStyle(.secondary)
        Spacer()
        Button("重试同步") { Task { await store.retry() } }
          .buttonStyle(.bordered)
          .controlSize(.small)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(.quaternary.opacity(0.4))
    }

    if store.migrationBackupNeedsReselect {
      HStack(spacing: 8) {
        Image(systemName: "paperclip.badge.ellipsis")
          .foregroundStyle(Color.augmaAccent)
        Text("原迁移附件备份权限已失效，请重新选择备份文件以恢复预览。")
          .font(.callout)
          .foregroundStyle(.secondary)
        Spacer()
        Button("重新关联…", action: onReselectBackup)
          .buttonStyle(.bordered)
          .controlSize(.small)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(Color.augmaAccent.opacity(0.08))
    }

    if let msMessage = store.microsoftBannerMessage {
      let tone = store.microsoftBannerTone
      HStack(spacing: 8) {
        switch tone {
        case .progress:
          ProgressView()
            .controlSize(.small)
            .frame(width: 14, height: 14)
        case .info:
          Image(systemName: "info.circle.fill")
            .foregroundStyle(Color.augmaAccent)
        case .success:
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(Color.augmaAccent)
        case .error:
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.augmaCritical)
        }
        Text(msMessage)
          .font(.callout)
          .foregroundStyle(tone == .error ? Color.augmaCritical : .primary)
          .textSelection(.enabled)
        Spacer()
        switch store.microsoftBannerAction {
        case .none:
          EmptyView()
        case .cancelSync:
          Button("取消") { store.cancelMicrosoftSync() }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .checkAuthorization:
          Button("我已完成授权") { Task { await store.checkMicrosoftAuthorizationStatus() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .retryOnly:
          Button("重试") { Task { await store.syncMicrosoftTodo() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .refreshAndRetry:
          Button("刷新列表") { Task { await store.refreshAfterMicrosoftSync() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
          Button("重试") { Task { await store.syncMicrosoftTodo() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .viewImported:
          Button("查看新增") { store.focusLastMicrosoftImportedTask() }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        if tone != .progress {
          Button("关闭", systemImage: "xmark") { store.dismissMicrosoftBanner() }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .accessibilityLabel(String(appLocalized: "关闭提示"))
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background((tone == .error ? Color.augmaCritical : Color.augmaAccent).opacity(0.08))
    }

    if let migrationMessage = store.migrationUploadBannerMessage {
      HStack(spacing: 8) {
        Image(systemName: store.migrationUploadBannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
          .foregroundStyle(store.migrationUploadBannerIsError ? Color.augmaCritical : Color.augmaAccent)
        Text(migrationMessage)
          .font(.callout)
          .foregroundStyle(store.migrationUploadBannerIsError ? Color.augmaCritical : .primary)
          .textSelection(.enabled)
        Spacer()
        Button("关闭", systemImage: "xmark") { store.dismissMigrationUploadBanner() }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .accessibilityLabel(String(appLocalized: "关闭提示"))
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background((store.migrationUploadBannerIsError ? Color.augmaCritical : Color.augmaAccent).opacity(0.08))
    }

    if scope == .planned {
      HStack(spacing: 8) {
        Picker("时间范围", selection: $plannedFilter) {
          ForEach(TodoPlannedFilter.allCases, id: \.self) { filter in
            Text(filter.title).tag(filter)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        Spacer()
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
    }

    if sortPref.field != .manualDefault {
      HStack(spacing: 8) {
        Image(systemName: "arrow.up.arrow.down")
          .font(.caption)
          .foregroundStyle(.secondary)
        Text(String(format: String(appLocalized: "按%@排序"), sortPref.field.title))
          .font(.caption)
          .foregroundStyle(.secondary)
        Button {
          store.setSortPreference(TodoSortPreference(field: sortPref.field, order: sortPref.order.toggled), for: scope)
        } label: {
          Image(systemName: sortPref.order == .ascending ? "chevron.up" : "chevron.down")
            .font(.caption)
        }
        .buttonStyle(.borderless)
        .help("切换升序或降序")

        Spacer()

        Button {
          store.setSortPreference(.default, for: scope)
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("清除排序")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
      .background(.quaternary.opacity(0.25))
    }
  }

  @ViewBuilder
  private func plannedHeader(_ bucket: TodoPlannedBucket, tasks: [YunleTodoRecord], eventCount: Int = 0) -> some View {
    let openOverdueIDs = bucket == .overdue ? tasks.filter { !$0.completed }.map(\.id) : []
    HStack {
      Text(String(format: String(appLocalized: "%@ (%lld)"), bucket.title, tasks.count + eventCount))
        .foregroundStyle(bucket == .overdue ? Color.augmaCritical : .secondary)
      if bucket == .overdue && !openOverdueIDs.isEmpty {
        Spacer()
        Button(String(format: String(appLocalized: "将 %lld 项改到今天"), openOverdueIDs.count)) {
          store.moveAllOverdueToToday(taskIDs: openOverdueIDs, now: .now)
        }
        .buttonStyle(.link)
        .font(.caption)
      }
    }
  }

  private func row(_ record: YunleTodoRecord, searchHint: String?, isDropTargeted: Bool = false) -> some View {
    TodoRowView(
      record: record,
      showListName: scope.isCrossList,
      listTitle: store.listTitle(for: record.listID),
      attachmentCount: store.attachmentCount(for: record.id),
      searchHint: searchHint,
      isSelected: selectedTaskID == record.id,
      lists: store.lists,
      now: now,
      meta: store.displayMeta(for: record),
      isDropTargeted: isDropTargeted,
      onSelect: {
        listFocused = true
        onActivateTask(record.id)
      },
      onToggleComplete: { store.toggleCompletion(record.id, now: .now) },
      onToggleImportance: { store.toggleImportance(record.id) },
      onToggleMyDay: { store.toggleMyDay(record.id, now: .now) },
      onSetDueDate: { store.setDueDate(record.id, date: $0) },
      onMoveToList: { store.moveTask(record.id, toList: $0) },
      onDelete: { onDeleteTask(record) }
    )
  }

  @ViewBuilder
  private func undoBannerView(_ banner: TodoRecurringUndoBanner) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "repeat")
        .foregroundStyle(Color.augmaCyan)
      Text(String(format: String(appLocalized: "已生成下一次任务（%@）"), TodoDateCoding.formatDueDate(banner.nextDueDate, now: now)))
        .font(.callout)
      Spacer()
      Button("撤销") {
        store.undoRecurringCompletion()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      Button {
        store.undoRecurringBanner = nil
      } label: {
        Image(systemName: "xmark")
          .font(.caption)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("关闭提示")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
  }

  @ViewBuilder
  private var emptyState: some View {
    if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      ContentUnavailableView.search(text: search)
    } else if store.hasInitialData {
      switch scope {
      case .myDay:
        ContentUnavailableView("专注今天", systemImage: "sun.max", description: Text("从左侧清单或右上角「建议」中挑选今天的待办。"))
      case .important:
        ContentUnavailableView("暂无重要待办", systemImage: "star", description: Text("点击任务右侧的星标，将它固定在这里。"))
      case .planned:
        ContentUnavailableView("暂无计划任务", systemImage: "calendar", description: Text("为待办设置截止日期后，它们会按时间顺序出现在这里。"))
      case .inbox:
        ContentUnavailableView("收集箱已清空", systemImage: "tray", description: Text("未指定清单的待办与快速记录会先保存在这里。"))
      case .all:
        ContentUnavailableView("没有待办", systemImage: "checklist", description: Text("在下方输入框添加第一条待办。"))
      default:
        ContentUnavailableView("没有待办", systemImage: "checklist", description: Text("在下方输入框添加第一条待办。"))
      }
    }
  }

  private func moveSelection(_ direction: MoveCommandDirection, visibleTaskIDs: [UUID], proxy: ScrollViewProxy) {
    guard !visibleTaskIDs.isEmpty else { return }
    let nextID: UUID?
    switch direction {
    case .down:
      if let current = selectedTaskID, let idx = visibleTaskIDs.firstIndex(of: current) {
        nextID = visibleTaskIDs[min(idx + 1, visibleTaskIDs.count - 1)]
      } else {
        nextID = visibleTaskIDs.first
      }
    case .up:
      if let current = selectedTaskID, let idx = visibleTaskIDs.firstIndex(of: current) {
        nextID = visibleTaskIDs[max(idx - 1, 0)]
      } else {
        nextID = visibleTaskIDs.last
      }
    default:
      nextID = nil
    }
    guard let nextID else { return }
    selectedTaskID = nextID
    proxy.scrollTo(nextID)
  }
}

private struct TodoCalendarEventRow: View {
  let event: TodoCalendarEvent
  var includeDate: Bool = false
  var now: Date = .now
  @State private var hovered = false

  var body: some View {
    Button {
      if let url = event.url,
         let scheme = url.scheme?.lowercased(),
         (scheme == "http" || scheme == "https"),
         let host = url.host,
         !host.isEmpty {
        NSWorkspace.shared.open(url)
      } else if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
        NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
      }
    } label: {
      HStack(alignment: .center, spacing: 10) {
        Circle()
          .fill(event.calendarColor?.swiftUIColor ?? Color.augmaCyan)
          .frame(width: 8, height: 8)
          .frame(width: 22, height: 22)

        VStack(alignment: .leading, spacing: 2) {
          Text(event.title)
            .font(.callout)
            .foregroundStyle(.primary)
            .lineLimit(1)

          HStack(spacing: 6) {
            Text(TodoCalendarService.formatTimeRange(for: event, includeDate: includeDate, now: now))
              .monospacedDigit()
            if let location = event.location {
              Text("·")
              Text(location)
                .lineLimit(1)
            }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        Spacer(minLength: 8)

        Text(event.calendarTitle)
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(Color.primary.opacity(hovered ? 0.045 : 0.025))
      )
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(event.calendarTitle)
  }
}

private struct TodoTaskReorderDropModifier: ViewModifier {
  let enabled: Bool
  let targetTaskID: UUID
  let records: [UUID: YunleTodoRecord]
  let onTargetChanged: (Bool) -> Void
  let onReorder: (UUID) -> Void

  @ViewBuilder
  func body(content: Content) -> some View {
    if enabled {
      content.dropDestination(for: String.self) { items, _ in
        var handled = false
        for raw in items {
          guard case .task(let draggedID) = TodoDragPayload.decode(raw, records: records),
                draggedID != targetTaskID else { continue }
          onReorder(draggedID)
          handled = true
        }
        return handled
      } isTargeted: { targeted in
        onTargetChanged(targeted)
      }
    } else {
      content
    }
  }
}
