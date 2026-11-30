import SwiftUI

struct TodoListView: View {
  @ObservedObject var store: YunleTodoStore
  @Binding var scope: TodoScope
  @Binding var selectedTaskID: UUID?
  @Binding var search: String
  @Binding var plannedFilter: TodoPlannedFilter
  let now: Date
  var quickAddFocused: FocusState<Bool>.Binding
  let onReselectBackup: () -> Void
  let onDeleteTask: (YunleTodoRecord) -> Void

  @State private var completedExpanded = false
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
    let plannedSections = scope == .planned
      ? store.plannedSections(search: search, filter: plannedFilter, includeCompleted: showCompleted, now: now)
      : []
    let isEmptyResult = scope == .planned
      ? plannedSections.isEmpty
      : (result.open.isEmpty && result.completed.isEmpty)

    VStack(spacing: 0) {
      banners(sortPref: sortPref)

      ScrollViewReader { proxy in
        List(selection: $selectedTaskID) {
          if scope == .planned {
            ForEach(plannedSections) { section in
              Section {
                ForEach(section.tasks) { record in
                  row(record, searchHint: nil)
                    .tag(record.id)
                    .id(record.id)
                }
              } header: {
                plannedHeader(section.bucket, tasks: section.tasks)
              }
            }
          } else {
            ForEach(result.open, id: \.0.id) { record, hint in
              row(record, searchHint: hint)
                .tag(record.id)
                .id(record.id)
            }

            if !result.completed.isEmpty {
              DisclosureGroup(
                isExpanded: Binding(
                  get: { completedExpanded },
                  set: { next in
                    withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
                      completedExpanded = next
                    }
                  }
                )
              ) {
                ForEach(result.completed, id: \.0.id) { record, hint in
                  row(record, searchHint: hint)
                    .tag(record.id)
                    .id(record.id)
                }
              } label: {
                Text(String(format: String(appLocalized: "已完成 (%lld)"), result.completed.count))
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
        .listStyle(.inset)
        .accessibilityIdentifier("todo-task-list")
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
  private func plannedHeader(_ bucket: TodoPlannedBucket, tasks: [YunleTodoRecord]) -> some View {
    let openOverdueIDs = bucket == .overdue ? tasks.filter { !$0.completed }.map(\.id) : []
    HStack {
      Text(String(format: String(appLocalized: "%@ (%lld)"), bucket.title, tasks.count))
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

  private func row(_ record: YunleTodoRecord, searchHint: String?) -> some View {
    TodoRowView(
      record: record,
      showListName: scope.isCrossList,
      listTitle: store.listTitle(for: record.listID),
      attachmentCount: store.migrationFiles[record.id]?.count ?? 0,
      searchHint: searchHint,
      isSelected: selectedTaskID == record.id,
      lists: store.lists,
      now: now,
      onToggleComplete: { store.toggleCompletion(record.id, now: now) },
      onToggleImportance: { store.toggleImportance(record.id) },
      onToggleMyDay: { store.toggleMyDay(record.id, now: now) },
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
    if store.syncing && !store.hasSynced {
      ProgressView("正在同步待办…")
    } else if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      ContentUnavailableView.search(text: search)
    } else if store.hasSynced {
      switch scope {
      case .myDay:
        ContentUnavailableView("专注今天", systemImage: "sun.max", description: Text("从左侧清单或右上角「建议」中挑选今天的待办。"))
      case .important:
        ContentUnavailableView("暂无重要待办", systemImage: "star", description: Text("点击任务右侧的星标，将它固定在这里。"))
      case .planned:
        ContentUnavailableView("暂无计划任务", systemImage: "calendar", description: Text("为待办设置截止日期后，它们会按时间顺序出现在这里。"))
      default:
        ContentUnavailableView("没有待办", systemImage: "checklist", description: Text("在下方输入框添加第一条待办。"))
      }
    }
  }
}
