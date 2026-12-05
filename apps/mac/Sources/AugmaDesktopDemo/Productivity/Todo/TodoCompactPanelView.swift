import AppKit
import SwiftUI

struct TodoCompactPanelView: View {
  @ObservedObject var store: YunleTodoStore
  let onOpenStandalone: () -> Void

  @State private var scope: TodoScope = .myDay
  @State private var search = ""
  @State private var showingSearch = false
  @State private var showingSuggestions = false
  @State private var showingAbout = false
  @State private var expandedTaskID: UUID?
  @State private var deletingRecord: YunleTodoRecord?
  @FocusState private var quickAddFocused: Bool

  private static let compactScopes: [(scope: TodoScope, titleKey: String, symbol: String)] = [
    (.myDay, "我的一天", "sun.max"),
    (.important, "重要", "star"),
    (.planned, "计划内", "calendar"),
    (.all, "全部", "checklist"),
    (.inbox, "收集箱", "tray"),
  ]

  struct ListMenuGroupSection: Identifiable, Equatable {
    let group: TodoListGroup
    let lists: [YunleTodoRecord]
    var id: String { group.id }
  }

  static func listMenuSections(
    groups: [TodoListGroup],
    lists: [YunleTodoRecord]
  ) -> (grouped: [ListMenuGroupSection], ungrouped: [YunleTodoRecord]) {
    let groupIDs = Set(groups.map(\.id))
    let grouped = groups.compactMap { group -> ListMenuGroupSection? in
      let members = lists.filter { $0.listGroupInfo?.id == group.id }
      return members.isEmpty ? nil : ListMenuGroupSection(group: group, lists: members)
    }
    let ungrouped = lists.filter { list in
      guard let groupID = list.listGroupInfo?.id else { return true }
      return !groupIDs.contains(groupID)
    }
    return (grouped, ungrouped)
  }

  static func sanitizedScope(_ scope: TodoScope, lists: [YunleTodoRecord], hasInitialData: Bool) -> TodoScope {
    guard case .list(let id) = scope, hasInitialData, !lists.contains(where: { $0.id == id }) else {
      return scope
    }
    return .myDay
  }

  var body: some View {
    Group {
      if store.connected {
        connectedBody
      } else {
        disconnectedBody
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("todo-compact-panel")
    .task {
      store.restore()
      store.handleEnvironmentTimeChange()
      if store.connected { await store.syncIfStale() }
    }
    .onDisappear {
      _ = store.flushDrafts()
    }
    .onChange(of: store.connected) { _, connected in
      if !connected {
        expandedTaskID = nil
        search = ""
        showingSearch = false
        scope = .myDay
      }
    }
    .onChange(of: store.lists.map(\.id)) { _, _ in
      scope = Self.sanitizedScope(scope, lists: store.lists, hasInitialData: store.hasInitialData)
    }
    .onChange(of: store.hasInitialData) { _, _ in
      scope = Self.sanitizedScope(scope, lists: store.lists, hasInitialData: store.hasInitialData)
    }
    .confirmationDialog(
      "确认删除？",
      isPresented: Binding(get: { deletingRecord != nil }, set: { if !$0 { deletingRecord = nil } }),
      titleVisibility: .visible
    ) {
      if let record = deletingRecord {
        Button("删除待办", role: .destructive) {
          store.deleteTask(record.id)
          if expandedTaskID == record.id { expandedTaskID = nil }
          deletingRecord = nil
        }
      }
      Button("取消", role: .cancel) { deletingRecord = nil }
    } message: {
      Text(deletingRecord?.title ?? "")
    }
  }

  private var disconnectedBody: some View {
    ScrollView {
      VStack(spacing: 14) {
        Image(systemName: "checklist")
          .font(.system(size: 30))
          .foregroundStyle(.secondary)
          .padding(.top, 16)
        Text("连接云乐坊以在 Dock 中随手查看与新增待办。")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        YunleConnectionControls(store: store)
        if let error = store.error, !error.isEmpty {
          VStack(spacing: 8) {
            Text(error)
              .font(.caption)
              .foregroundStyle(Color.augmaCritical)
              .multilineTextAlignment(.center)
            Button("重试读取账号", systemImage: "arrow.clockwise") {
              store.restore()
              if store.connected {
                Task { await store.sync() }
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
        Button("在独立窗口打开", systemImage: "macwindow", action: onOpenStandalone)
          .buttonStyle(.bordered)
          .accessibilityIdentifier("todo-compact-open-standalone")
        HStack(spacing: 12) {
          Button("打开网页版（todo.yunle.fun）", systemImage: "globe") {
            NSWorkspace.shared.open(YunleTodoClient.web)
          }
          Button("关于云乐坊待办", systemImage: "info.circle") {
            showingAbout = true
          }
          .popover(isPresented: $showingAbout, arrowEdge: .bottom) {
            TodoAboutView(store: store, showsCloseButton: false) {
              showingAbout = false
            }
          }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.secondary)
      }
      .padding(16)
    }
  }

  @ViewBuilder
  private var connectedBody: some View {
    let now = Date.now
    let result = store.filteredAndSortedTasks(scope: scope, search: search, includeCompleted: false, now: now)
    let plannedSections = scope == .planned
      ? store.plannedSections(search: search, filter: .all, includeCompleted: false, now: now)
      : []
    let isEmptyResult = scope == .planned ? plannedSections.isEmpty : result.open.isEmpty

    VStack(spacing: 0) {
      topControls(now: now)
      if showingSearch {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(.secondary)
          TextField("搜索标题、备注、子步骤或附件", text: $search)
            .textFieldStyle(.plain)
            .accessibilityIdentifier("todo-compact-search")
          if !search.isEmpty {
            Button("清除", systemImage: "xmark.circle.fill") { search = "" }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
              .foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
      }
      Divider()

      if let banner = store.undoRecurringBanner {
        undoBanner(banner, now: now)
      }
      if let error = store.error, !error.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.augmaCritical)
          Text(error)
            .font(.caption)
            .lineLimit(2)
          Spacer()
          if store.canRetry {
            Button("重试") { Task { await store.retry() } }
              .buttonStyle(.bordered)
              .controlSize(.mini)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.augmaCritical.opacity(0.12))
      } else if store.canRetry || store.pendingCount > 0 {
        HStack(spacing: 6) {
          Image(systemName: "arrow.clockwise.icloud")
            .foregroundStyle(.secondary)
          Text(store.pendingCount > 0
            ? String(format: String(appLocalized: "有 %lld 项待同步更改"), store.pendingCount)
            : String(appLocalized: "无法读取待发送的更改。"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          if store.canRetry {
            Button("重试同步") { Task { await store.retry() } }
              .buttonStyle(.bordered)
              .controlSize(.mini)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.4))
      }

      ScrollView {
        if isEmptyResult {
          if !search.isEmpty || store.hasInitialData {
            ContentUnavailableView(
              search.isEmpty ? String(appLocalized: "暂无待办") : String(appLocalized: "没有匹配的待办"),
              systemImage: search.isEmpty ? "checkmark.circle" : "magnifyingglass",
              description: Text(search.isEmpty ? String(appLocalized: "在下方输入并按回车，即可快速记下一条待办。") : String(appLocalized: "换个关键词试试。"))
            )
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding(16)
          }
        } else {
          LazyVStack(alignment: .leading, spacing: 6) {
            if scope == .planned {
              ForEach(plannedSections) { section in
                Text(section.bucket.title)
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(section.bucket == .overdue ? Color.augmaCritical : .secondary)
                  .padding(.top, 6)
                  .padding(.horizontal, 4)
                ForEach(section.tasks) { record in
                  compactTaskCard(record, searchHint: nil, now: now)
                }
              }
            } else {
              ForEach(result.open, id: \.0.id) { record, hint in
                compactTaskCard(record, searchHint: hint, now: now)
              }
            }
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
        }
      }
      .safeAreaBar(edge: .bottom, spacing: 8) {
        TodoQuickAddBar(
          scope: scope,
          lists: store.lists,
          now: now,
          isFocused: $quickAddFocused
        ) { title, listID, important, dueDate, reminderDate, inMyDay in
          store.createTask(
            title: title,
            listID: listID,
            important: important,
            dueDate: dueDate,
            reminderDate: reminderDate,
            inMyDay: inMyDay,
            now: now
          ) != nil
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
      }
      .scrollEdgeEffectStyle(.soft, for: .bottom)
    }
  }

  private func topControls(now: Date) -> some View {
    HStack(spacing: 6) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(Self.compactScopes, id: \.scope) { entry in
            let active = scope == entry.scope
            let count = store.openCount(for: entry.scope, now: now)
            Button {
              scope = entry.scope
            } label: {
              HStack(spacing: 4) {
                Image(systemName: entry.symbol)
                  .font(.caption2)
                Text(NativeLocalization.string(entry.titleKey))
                  .font(.caption.weight(active ? .semibold : .regular))
                if count > 0 {
                  Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                }
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 5)
              .background(active ? Color.augmaAccent.opacity(0.18) : Color.secondary.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
          }
          if !store.lists.isEmpty {
            listPickerMenu(now: now)
          }
        }
      }

      if scope == .myDay {
        Button("建议", systemImage: "lightbulb") {
          showingSuggestions.toggle()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("查看今天可加入的任务建议")
        .popover(isPresented: $showingSuggestions, arrowEdge: .bottom) {
          TodoSuggestionsPopover(store: store, now: .now)
        }
      }

      Button("搜索", systemImage: "magnifyingglass") {
        showingSearch.toggle()
        if !showingSearch { search = "" }
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .help("搜索待办")

      Button {
        Task { await store.sync() }
      } label: {
        ZStack {
          Image(systemName: "arrow.clockwise")
            .opacity(store.syncing ? 0 : 1)
          if store.syncing {
            ProgressView()
              .controlSize(.mini)
          }
        }
      }
      .buttonStyle(.borderless)
      .disabled(store.syncing)
      .help(store.syncing ? String(appLocalized: "正在同步待办…") : String(appLocalized: "同步云乐坊待办"))
      .accessibilityLabel(store.syncing ? String(appLocalized: "正在同步待办…") : String(appLocalized: "同步"))

      Button("在独立窗口打开", systemImage: "macwindow", action: openStandalonePreservingScope)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("在独立窗口打开云乐坊待办（⌥⌘T）")
        .accessibilityIdentifier("todo-compact-open-standalone")

      Menu {
        Button("打开网页版（todo.yunle.fun）", systemImage: "globe") {
          NSWorkspace.shared.open(YunleTodoClient.web)
        }
        Divider()
        Button("关于云乐坊待办…", systemImage: "info.circle") {
          showingAbout = true
        }
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("更多待办操作")
      .accessibilityLabel("更多待办操作")
      .accessibilityIdentifier("todo-compact-more-menu")
      .popover(isPresented: $showingAbout, arrowEdge: .bottom) {
        TodoAboutView(store: store, showsCloseButton: false) {
          showingAbout = false
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  private func openStandalonePreservingScope() {
    store.pendingFocusTaskID = nil
    store.pendingFocusScope = scope
    onOpenStandalone()
  }

  @ViewBuilder
  private func listPickerMenu(now: Date) -> some View {
    let activeList: YunleTodoRecord? = {
      guard case .list(let id) = scope else { return nil }
      return store.lists.first(where: { $0.id == id })
    }()
    let sections = Self.listMenuSections(groups: store.listGroups, lists: store.lists)

    Menu {
      ForEach(sections.grouped) { section in
        Section(section.group.name) {
          ForEach(section.lists) { list in
            listMenuItem(list, now: now)
          }
        }
      }
      if !sections.ungrouped.isEmpty {
        if !sections.grouped.isEmpty {
          Divider()
        }
        ForEach(sections.ungrouped) { list in
          listMenuItem(list, now: now)
        }
      }
      Divider()
      Button("在完整窗口管理清单", systemImage: "macwindow") {
        openStandalonePreservingScope()
      }
    } label: {
      HStack(spacing: 4) {
        if let activeList {
          Image(systemName: activeList.listIconPreset.symbolName)
            .font(.caption2)
            .foregroundStyle(activeList.listColorPreset.color)
          Text(verbatim: activeList.title)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: 140, alignment: .leading)
          let count = store.openCount(for: .list(activeList.id), now: now)
          if count > 0 {
            Text("\(count)")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(Color.primary)
          }
        } else {
          Image(systemName: "list.bullet")
            .font(.caption2)
          Text(NativeLocalization.string("清单"))
            .font(.caption.weight(.regular))
        }
        Image(systemName: "chevron.down")
          .font(.system(size: 8, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(
        activeList.map { $0.listColorPreset.color.opacity(0.18) } ?? Color.secondary.opacity(0.1),
        in: Capsule()
      )
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("切换待办清单")
    .accessibilityIdentifier("todo-compact-list-picker")
  }

  private func listMenuItem(_ list: YunleTodoRecord, now: Date) -> some View {
    let count = store.openCount(for: .list(list.id), now: now)
    let isSelected = scope == .list(list.id)
    let title = count > 0 ? "\(list.title) (\(count))" : list.title
    return Button {
      scope = .list(list.id)
    } label: {
      Label(title, systemImage: isSelected ? "checkmark" : list.listIconPreset.symbolName)
    }
  }

  private func compactTaskCard(_ record: YunleTodoRecord, searchHint: String?, now: Date) -> some View {
    let expanded = expandedTaskID == record.id
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 4) {
        TodoRowView(
          record: record,
          showListName: scope.isCrossList,
          listTitle: store.listTitle(for: record.listID),
          attachmentCount: store.migrationFiles[record.id]?.count ?? 0,
          searchHint: searchHint,
          isSelected: expanded,
          lists: store.lists,
          now: now,
          meta: store.displayMeta(for: record),
          showsSelectionHighlight: false,
          onToggleComplete: { store.toggleCompletion(record.id) },
          onToggleImportance: { store.toggleImportance(record.id) },
          onToggleMyDay: { store.toggleMyDay(record.id) },
          onSetDueDate: { store.setDueDate(record.id, date: $0) },
          onMoveToList: { store.moveTask(record.id, toList: $0) },
          onDelete: { deletingRecord = record }
        )
        .contentShape(Rectangle())
        .onTapGesture {
          expandedTaskID = expanded ? nil : record.id
        }

        Button {
          expandedTaskID = expanded ? nil : record.id
        } label: {
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(expanded ? String(appLocalized: "收起详情") : String(appLocalized: "展开详情"))
        .accessibilityValue(expanded ? String(appLocalized: "已展开") : String(appLocalized: "已收起"))
        .help(expanded ? String(appLocalized: "收起详情") : String(appLocalized: "展开详情"))
      }

      if expanded {
        expandedDetails(for: record, now: now)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
    .background(
      expanded ? Color.augmaAccent.opacity(0.08) : Color.secondary.opacity(0.06),
      in: RoundedRectangle(cornerRadius: 10)
    )
  }

  @ViewBuilder
  private func expandedDetails(for record: YunleTodoRecord, now: Date) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let note = record.plainBody, !note.isEmpty {
        Text(note)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(3)
      }

      let steps = record.checklistItems
      if !steps.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(steps) { step in
            Button {
              store.toggleChecklistItem(record.id, itemID: step.id)
            } label: {
              HStack(spacing: 6) {
                Image(systemName: step.checked ? "checkmark.circle.fill" : "circle")
                  .font(.caption)
                  .foregroundStyle(step.checked ? Color.augmaCyan : .secondary)
                Text(step.title)
                  .font(.caption)
                  .strikethrough(step.checked)
                  .foregroundStyle(step.checked ? .secondary : .primary)
              }
            }
            .buttonStyle(.plain)
          }
        }
      }

      HStack(spacing: 8) {
        Button(record.isInMyDay(on: now) ? "移出今天" : "加入今天") {
          store.toggleMyDay(record.id, now: now)
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("今天") {
          store.setDueDate(record.id, date: now)
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("明天") {
          if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now) {
            store.setDueDate(record.id, date: tomorrow)
          }
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)

        Spacer()

        Button("在完整窗口查看") {
          store.pendingFocusScope = nil
          store.pendingFocusTaskID = record.id
          onOpenStandalone()
        }
        .font(.caption)
        .buttonStyle(.borderless)
      }
    }
    .padding(.leading, 32)
    .padding(.bottom, 4)
  }

  private func undoBanner(_ banner: TodoRecurringUndoBanner, now: Date) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "repeat")
        .foregroundStyle(Color.augmaCyan)
      Text("已生成下一期（\(TodoDateCoding.formatDueDate(banner.nextDueDate, now: now))）")
        .font(.caption)
        .lineLimit(1)
      Spacer()
      Button("撤销") { store.undoRecurringCompletion() }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .background(Color.augmaCyan.opacity(0.1))
  }
}
