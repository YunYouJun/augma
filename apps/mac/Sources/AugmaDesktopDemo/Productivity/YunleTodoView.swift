import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct YunleTodoView: View {
  enum Presentation {
    case standaloneWindow
    case embeddedMain
  }

  @ObservedObject var store: YunleTodoStore
  let presentation: Presentation
  var onOpenStandalone: (() -> Void)? = nil

  @State private var columnVisibility: NavigationSplitViewVisibility = .all
  @State private var embeddedSidebarVisible = true
  @State private var embeddedContainerWidth: CGFloat = 1000
  @State private var scope: TodoScope = .myDay
  @State private var selectedTaskID: UUID?
  @State private var inspectorPresented: Bool
  @State private var search = ""
  @State private var plannedFilter: TodoPlannedFilter = .all

  @State private var showingSuggestions = false
  @State private var showingAbout = false
  @State private var choosingBackup = false
  @State private var importingGroupConfig = false
  @State private var configExportError: String?
  @State private var listSheet: TodoListSheetTarget?
  @State private var mergingListToInbox: YunleTodoRecord?
  @State private var deletingRecord: YunleTodoRecord?
  @State private var lightbox: TodoLightboxPresentation?
  @State private var quickLookURL: URL?
  @State private var quickLookURLs: [URL] = []
  @State private var quickLookOwnerID = UUID()
  @State private var attachmentError: String?

  @FocusState private var quickAddFocused: Bool
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(store: YunleTodoStore,
       presentation: Presentation = .standaloneWindow,
       onOpenStandalone: (() -> Void)? = nil) {
    self.store = store
    self.presentation = presentation
    self.onOpenStandalone = onOpenStandalone
    _inspectorPresented = State(initialValue: presentation == .standaloneWindow)
  }

  var body: some View {
    Group {
      if store.connected {
        workspace
      } else {
        signInView
      }
    }
    .modifier(TodoPresentationFrameModifier(presentation: presentation))
    .task {
      store.restore()
      store.handleEnvironmentTimeChange()
      consumePendingFocus()
      consumePendingAbout()
      if store.connected { await store.syncIfStale() }
      consumePendingFocus()
      consumePendingAbout()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        store.handleEnvironmentTimeChange()
        if store.connected { Task { await store.syncIfStale() } }
      } else if phase == .background || phase == .inactive {
        _ = store.flushDrafts()
      }
    }
    .onChange(of: store.connected) { _, connected in
      if !connected {
        selectedTaskID = nil
        scope = .myDay
        lightbox = nil
        quickLookURL = nil
        quickLookURLs = []
      }
    }
    .onChange(of: store.pendingFocusTaskID) { _, _ in
      consumePendingFocus()
    }
    .onChange(of: store.pendingFocusScope) { _, _ in
      consumePendingFocus()
    }
    .onChange(of: store.hasLoadedCache) { _, _ in
      consumePendingFocus()
    }
    .onChange(of: store.hasSynced) { _, _ in
      consumePendingFocus()
    }
    .onChange(of: store.pendingShowAbout) { _, _ in
      consumePendingAbout()
    }
    .onChange(of: selectedTaskID) { _, newID in
      if newID != nil {
        inspectorPresented = true
        if presentation == .embeddedMain && embeddedContainerWidth < 720 {
          embeddedSidebarVisible = false
        }
      }
    }
    .onChange(of: quickLookURL) { _, url in
      if url == nil {
        quickLookURLs = []
        TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID)
      }
    }
    .onDisappear {
      quickLookURL = nil
      quickLookURLs = []
      TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID)
    }
    .sheet(item: $listSheet) { target in
      TodoNamePromptSheet(target: target, store: store)
    }
    .sheet(isPresented: $importingGroupConfig) {
      TodoGroupConfigImportSheet(store: store)
    }
    .sheet(isPresented: $showingAbout) {
      TodoAboutView(store: store, showsCloseButton: true) {
        showingAbout = false
      }
    }
    .sheet(item: $lightbox) { presentation in
      TodoImageLightboxView(
        presentation: presentation,
        onSave: { saveAttachment($0) },
        onQuickLook: { item in
          lightbox = nil
          openQuickLook(item)
        }
      )
    }
    .fileImporter(isPresented: $choosingBackup, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result {
        Task {
          let accessing = url.startAccessingSecurityScopedResource()
          defer { if accessing { url.stopAccessingSecurityScopedResource() } }
          await store.linkMigrationBackup(url)
        }
      }
    }
    .confirmationDialog(
      "确认删除？",
      isPresented: Binding(get: { deletingRecord != nil }, set: { if !$0 { deletingRecord = nil } }),
      titleVisibility: .visible
    ) {
      if let record = deletingRecord {
        if record.kind == .list, store.totalTaskCount(forList: record.id) > 0 {
          Button("移入收集箱并删除清单", role: .destructive) {
            if store.mergeListToInbox(record.id, deleteListAfter: true), case .list(record.id) = scope {
              scope = .inbox
            }
            deletingRecord = nil
          }
        } else {
          Button(record.kind == .list ? "删除清单" : "删除待办", role: .destructive) {
            if record.kind == .list {
              store.deleteList(record.id)
              if case .list(record.id) = scope { scope = .myDay }
            } else {
              store.deleteTask(record.id)
              if selectedTaskID == record.id { selectedTaskID = nil }
            }
            deletingRecord = nil
          }
        }
      }
      Button("取消", role: .cancel) { deletingRecord = nil }
    } message: {
      if let record = deletingRecord, record.kind == .list {
        let count = store.totalTaskCount(forList: record.id)
        if count > 0 {
          Text(String(format: String(appLocalized: "「%@」中还有 %lld 条待办。可以直接将它们移入收集箱并删除清单。"), record.title, count))
        } else {
          Text(record.title)
        }
      } else {
        Text(deletingRecord?.title ?? "")
      }
    }
    .confirmationDialog(
      "合并到收集箱？",
      isPresented: Binding(get: { mergingListToInbox != nil }, set: { if !$0 { mergingListToInbox = nil } }),
      titleVisibility: .visible
    ) {
      if let list = mergingListToInbox {
        let count = store.totalTaskCount(forList: list.id)
        Button("移入收集箱并删除清单", role: .destructive) {
          if store.mergeListToInbox(list.id, deleteListAfter: true), case .list(list.id) = scope {
            scope = .inbox
          }
          mergingListToInbox = nil
        }
        if count > 0 {
          Button("仅移入收集箱") {
            store.mergeListToInbox(list.id, deleteListAfter: false)
            mergingListToInbox = nil
          }
        }
      }
      Button("取消", role: .cancel) { mergingListToInbox = nil }
    } message: {
      if let list = mergingListToInbox {
        let count = store.totalTaskCount(forList: list.id)
        if count > 0 {
          Text(String(format: String(appLocalized: "「%@」包含 %lld 条待办，将全部移入收集箱。"), list.title, count))
        } else {
          Text(String(format: String(appLocalized: "「%@」目前没有待办，删除后不会影响其他数据。"), list.title))
        }
      }
    }
    .alert("无法预览附件", isPresented: Binding(get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })) {
      Button("好", role: .cancel) { attachmentError = nil }
    } message: {
      Text(attachmentError ?? "")
    }
    .alert("无法导出分组配置", isPresented: Binding(get: { configExportError != nil }, set: { if !$0 { configExportError = nil } })) {
      Button("好", role: .cancel) { configExportError = nil }
    } message: {
      Text(configExportError ?? "")
    }
  }

  private var signInView: some View {
    ScrollView {
      VStack(spacing: 20) {
        VStack(spacing: 10) {
          AugmaRing(size: 48, spinning: false)
          Text("云乐坊待办")
            .font(.title2.weight(.semibold))
          Text("连接云乐坊账号以同步清单、我的一天与待办提醒。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(.top, 28)

        Form {
          Section("登录云乐坊") {
            YunleConnectionControls(store: store)
          }
          if let error = store.error, !error.isEmpty {
            Section {
              Button("重试读取账号", systemImage: "arrow.clockwise") {
                store.restore()
                if store.connected {
                  Task { await store.sync() }
                }
              }
            }
          }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 460)

        HStack(spacing: 16) {
          Button("打开网页版（todo.yunle.fun）", systemImage: "globe") {
            NSWorkspace.shared.open(YunleTodoClient.web)
          }
          Button("关于云乐坊待办", systemImage: "info.circle") {
            showingAbout = true
          }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity)
      .padding(24)
    }
  }

  private var referenceDate: Date {
    store.currentDayStart
  }

  @ViewBuilder
  private var workspace: some View {
    let now = referenceDate
    if presentation == .standaloneWindow {
      standaloneWorkspace(now: now)
    } else {
      embeddedWorkspace(now: now)
    }
  }

  private func standaloneWorkspace(now: Date) -> some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      todoSidebar(now: now)
        .navigationSplitViewColumnWidth(min: 196, ideal: 224, max: 268)
    } detail: {
      todoList(now: now)
        .navigationTitle(scopeTitle)
        .navigationSubtitle(scopeSubtitle(now: now))
        .searchable(text: $search, placement: .toolbar, prompt: Text("搜索标题、备注、子步骤或附件"))
        .quickLookPreview($quickLookURL, in: quickLookURLs)
    }
    .inspector(isPresented: $inspectorPresented) {
      todoInspector(now: now)
        .inspectorColumnWidth(min: 280, ideal: 320, max: 360)
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if scope == .myDay { suggestionsToolbarButton }
        sortAndViewMenu
        syncToolbarButton
        accountToolbarMenu
        inspectorToggleButton
      }
    }
    .background {
      windowKeyboardShortcuts
    }
  }

  private func embeddedWorkspace(now: Date) -> some View {
    GeometryReader { geometry in
      let totalWidth = geometry.size.width
      let compactOverlay = totalWidth < 560 && inspectorPresented && selectedTaskID != nil
      let showSidebarSideBySide = embeddedSidebarVisible && (!inspectorPresented || totalWidth >= 720)
      let sidebarWidth: CGFloat = totalWidth >= 820 ? 196 : 168
      let inspectorWidth: CGFloat = totalWidth >= 900 ? 292 : min(252, max(204, totalWidth * 0.38))

      HStack(spacing: 0) {
        if compactOverlay {
          VStack(spacing: 0) {
            HStack {
              Button("返回列表", systemImage: "chevron.left") {
                inspectorPresented = false
              }
              .buttonStyle(.borderless)
              Spacer()
              if onOpenStandalone != nil {
                Button("在独立窗口打开", systemImage: "macwindow", action: openStandaloneWithCurrentContext)
                  .labelStyle(.iconOnly)
                  .buttonStyle(.borderless)
                  .accessibilityIdentifier("todo-open-standalone")
              }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            todoInspector(now: now, showsEmbeddedHeader: false)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          if showSidebarSideBySide {
            todoSidebar(now: now)
              .frame(width: sidebarWidth)
            Divider()
          }

          VStack(spacing: 0) {
            embeddedHeader(now: now, totalWidth: totalWidth)
            Divider()
            todoList(now: now)
          }
          .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)

          if inspectorPresented {
            Divider()
            todoInspector(now: now, showsEmbeddedHeader: true)
              .frame(width: inspectorWidth)
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .textBackgroundColor))
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .stroke(Color.primary.opacity(0.08), lineWidth: 1)
      }
      .quickLookPreview($quickLookURL, in: quickLookURLs)
      .onAppear { embeddedContainerWidth = totalWidth }
      .onChange(of: totalWidth) { _, newWidth in embeddedContainerWidth = newWidth }
    }
  }

  private func embeddedHeader(now: Date, totalWidth: CGFloat) -> some View {
    HStack(spacing: 10) {
      Button {
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          if totalWidth < 720 && inspectorPresented {
            inspectorPresented = false
            embeddedSidebarVisible = true
          } else {
            embeddedSidebarVisible.toggle()
          }
        }
      } label: {
        Label("清单栏", systemImage: "sidebar.leading")
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .help("显示或隐藏清单栏")
      .accessibilityIdentifier("todo-embedded-sidebar-toggle")

      VStack(alignment: .leading, spacing: 1) {
        Text(scopeTitle)
          .font(.headline)
          .lineLimit(1)
        Text(scopeSubtitle(now: now))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 8)

      TextField("搜索标题、备注、子步骤或附件", text: $search)
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: 220)
        .accessibilityIdentifier("todo-embedded-search")

      if scope == .myDay { suggestionsToolbarButton }
      sortAndViewMenu
      syncToolbarButton
      accountToolbarMenu
      inspectorToggleButton

      if onOpenStandalone != nil {
        Button("在独立窗口打开", systemImage: "macwindow", action: openStandaloneWithCurrentContext)
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("在独立窗口打开云乐坊待办（⌥⌘T）")
          .accessibilityIdentifier("todo-open-standalone")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private func todoSidebar(now: Date) -> some View {
    TodoSidebarView(
      store: store,
      scope: $scope,
      now: now,
      isEmbedded: presentation == .embeddedMain,
      onNewList: { groupID in listSheet = .newList(groupID: groupID) },
      onRenameList: { list in listSheet = .renameList(list) },
      onMergeListToInbox: { list in mergingListToInbox = list },
      onDeleteList: { list in deletingRecord = list },
      onNewGroup: { listSheet = .newGroup },
      onRenameGroup: { group in listSheet = .renameGroup(group) }
    )
  }

  private func todoList(now: Date) -> some View {
    TodoListView(
      store: store,
      calendar: store.calendar,
      scope: $scope,
      selectedTaskID: $selectedTaskID,
      search: $search,
      plannedFilter: $plannedFilter,
      now: now,
      isEmbedded: presentation == .embeddedMain,
      quickAddFocused: $quickAddFocused,
      onActivateTask: { id in
        selectedTaskID = id
        if !inspectorPresented {
          withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
            inspectorPresented = true
          }
        }
      },
      onReselectBackup: { choosingBackup = true },
      onDeleteTask: { deletingRecord = $0 }
    )
  }

  private func todoInspector(now: Date, showsEmbeddedHeader: Bool = false) -> some View {
    TodoInspectorView(
      taskID: selectedTaskID,
      store: store,
      reminders: store.reminders,
      calendar: store.calendar,
      now: now,
      showsHeader: showsEmbeddedHeader,
      onClose: showsEmbeddedHeader ? {
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          inspectorPresented = false
        }
      } : nil,
      onOpenLightbox: { items, index in
        lightbox = TodoLightboxPresentation(items: items, index: index)
      },
      onQuickLook: { item in
        openQuickLook(item)
      },
      onSaveAttachment: { item in
        saveAttachment(item)
      },
      onConfirmDelete: { record in
        deletingRecord = record
      }
    )
  }

  private var suggestionsToolbarButton: some View {
    Button("建议", systemImage: "lightbulb") {
      showingSuggestions.toggle()
    }
    .help("查看今天可加入的任务建议")
    .popover(isPresented: $showingSuggestions, arrowEdge: .bottom) {
      TodoSuggestionsPopover(store: store, now: .now)
    }
  }

  private var sortAndViewMenu: some View {
    TodoSortAndViewMenu(
      store: store,
      calendar: store.calendar,
      scope: scope,
      referenceDate: referenceDate,
      onEditList: { listSheet = .renameList($0) },
      onMergeListToInbox: { mergingListToInbox = $0 },
      onDeleteList: { deletingRecord = $0 }
    )
  }

  @ViewBuilder
  private var syncToolbarButton: some View {
    let base = Button {
      Task { await store.sync() }
    } label: {
      if presentation == .standaloneWindow {
        if store.syncing {
          ProgressView()
            .controlSize(.small)
            .frame(width: 16, height: 16)
        } else {
          Label("同步", systemImage: "arrow.clockwise")
        }
      } else {
        HStack(spacing: 4) {
          ZStack {
            Image(systemName: "arrow.clockwise")
              .opacity(store.syncing ? 0 : 1)
            if store.syncing {
              ProgressView()
                .controlSize(.mini)
            }
          }
          Text("同步")
        }
      }
    }
    .disabled(store.syncing)
    .help(store.syncing
      ? String(appLocalized: "正在同步待办…")
      : (presentation == .standaloneWindow ? String(appLocalized: "同步云乐坊待办（⌘R）") : String(appLocalized: "同步云乐坊待办")))
    .accessibilityLabel(store.syncing ? String(appLocalized: "正在同步待办…") : String(appLocalized: "同步"))
    .accessibilityIdentifier("todo-sync-button")

    if presentation == .standaloneWindow {
      base.keyboardShortcut("r", modifiers: .command)
    } else {
      base
    }
  }

  @ViewBuilder
  private var accountToolbarMenu: some View {
    if let label = store.accountLabel {
      Menu {
        Text(label)
        Divider()
        Button("关联迁移附件…") { choosingBackup = true }
          .disabled(store.working)
        Button("导出分组配置…") { exportGroupConfiguration() }
          .disabled(store.working)
        Button("导入分组配置…") { importingGroupConfig = true }
          .disabled(store.working)
        Button("开启待办到点通知") {
          Task { await store.reminders.requestPermission() }
        }
        Divider()
        Button("打开网页版（todo.yunle.fun）", systemImage: "globe") {
          NSWorkspace.shared.open(YunleTodoClient.web)
        }
        Button("关于云乐坊待办…", systemImage: "info.circle") {
          showingAbout = true
        }
        Divider()
        Button("断开连接", role: .destructive) { store.disconnect() }
          .disabled(store.working)
      } label: {
        Label(label, systemImage: "person.crop.circle")
      }
      .help("云乐坊账号与备份")
      .accessibilityIdentifier("todo-account-menu")
    }
  }

  @ViewBuilder
  private var inspectorToggleButton: some View {
    let base = Button {
      withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
        inspectorPresented.toggle()
      }
    } label: {
      Label("检查器", systemImage: "sidebar.trailing")
    }
    .help(presentation == .standaloneWindow ? "显示或隐藏详情栏（⌥⌘I）" : "显示或隐藏详情栏")
    .accessibilityIdentifier("todo-toggle-inspector")

    if presentation == .standaloneWindow {
      base.keyboardShortcut("i", modifiers: [.command, .option])
    } else {
      base
    }
  }

  /// Hidden window-scoped shortcut triggers so Todo keys do not collide with main window / browser.
  @ViewBuilder
  private var windowKeyboardShortcuts: some View {
    Group {
      Button("快速新建待办") { quickAddFocused = true }
        .keyboardShortcut("n", modifiers: .command)
      Button("我的一天") { scope = .myDay }
        .keyboardShortcut("1", modifiers: .command)
      Button("重要") { scope = .important }
        .keyboardShortcut("2", modifiers: .command)
      Button("计划内") { scope = .planned }
        .keyboardShortcut("3", modifiers: .command)
      Button("全部") { scope = .all }
        .keyboardShortcut("4", modifiers: .command)
      Button("收集箱") { scope = .inbox }
        .keyboardShortcut("5", modifiers: .command)
    }
    .opacity(0)
    .frame(width: 0, height: 0)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private var scopeTitle: String {
    switch scope {
    case .myDay: String(appLocalized: "我的一天")
    case .important: String(appLocalized: "重要")
    case .planned: String(appLocalized: "计划内")
    case .all: String(appLocalized: "全部")
    case .inbox: String(appLocalized: "收集箱")
    case .list(let id): store.listTitle(for: id)
    }
  }

  private func scopeSubtitle(now: Date) -> String {
    if scope == .myDay {
      let formatter = Date.FormatStyle(date: .complete, time: .omitted, locale: NativeLocalization.locale).year(.omitted)
      return now.formatted(formatter)
    }
    let open = store.openCount(for: scope, now: now)
    return String(format: String(appLocalized: "%lld 项未完成"), open)
  }

  static func consumesPendingFocus(for presentation: Presentation) -> Bool {
    presentation == .standaloneWindow
  }

  static func focusScope(for task: YunleTodoRecord, records: [UUID: YunleTodoRecord]) -> TodoScope {
    if let listID = task.listID,
       let list = records[listID],
       list.kind == .list,
       list.deletedAt == nil {
      return .list(listID)
    }
    if task.listID == nil {
      return .inbox
    }
    return .all
  }

  static func resolvedPendingScope(
    _ target: TodoScope,
    records: [UUID: YunleTodoRecord],
    hasSynced: Bool
  ) -> TodoScope? {
    switch target {
    case .myDay, .important, .planned, .all, .inbox:
      return target
    case .list(let listID):
      if let list = records[listID], list.kind == .list, list.deletedAt == nil {
        return .list(listID)
      }
      return hasSynced ? .all : nil
    }
  }

  private func openStandaloneWithCurrentContext() {
    if let selectedTaskID {
      store.pendingFocusScope = nil
      store.pendingFocusTaskID = selectedTaskID
    } else {
      store.pendingFocusTaskID = nil
      store.pendingFocusScope = scope
    }
    onOpenStandalone?()
  }

  private func consumePendingAbout() {
    guard Self.consumesPendingFocus(for: presentation), store.pendingShowAbout else { return }
    showingAbout = true
    store.pendingShowAbout = false
  }

  private func consumePendingFocus() {
    guard Self.consumesPendingFocus(for: presentation) else { return }
    if let targetID = store.pendingFocusTaskID {
      guard let task = store.records[targetID],
            task.kind == .task,
            task.deletedAt == nil else {
        return
      }
      search = ""
      scope = Self.focusScope(for: task, records: store.records)
      selectedTaskID = targetID
      inspectorPresented = true
      store.pendingFocusTaskID = nil
      store.pendingFocusScope = nil
      return
    }
    if let targetScope = store.pendingFocusScope,
       let resolved = Self.resolvedPendingScope(targetScope, records: store.records, hasSynced: store.hasSynced) {
      search = ""
      scope = resolved
      store.pendingFocusScope = nil
    }
  }

  private func openQuickLook(_ item: TodoAttachmentItem) {
    do {
      let url = try TodoAttachmentPreviewer.shared.prepareQuickLookURL(for: item, ownerID: quickLookOwnerID)
      TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID, except: url)
      quickLookURLs = [url]
      quickLookURL = url
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private func saveAttachment(_ item: TodoAttachmentItem) {
    do {
      let data = try item.file.verifiedBytes()
      let panel = NSSavePanel()
      panel.nameFieldStringValue = item.filename
      guard panel.runModal() == .OK, let url = panel.url else { return }
      try data.write(to: url, options: .atomic)
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private func exportGroupConfiguration() {
    do {
      let json = try store.exportGroupConfiguration().encodedPrettyJSON()
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "augma-todo-groups.json"
      panel.allowedContentTypes = [.json]
      guard panel.runModal() == .OK, let url = panel.url else { return }
      try Data(json.utf8).write(to: url, options: .atomic)
    } catch {
      configExportError = error.localizedDescription
    }
  }
}

private enum TodoListSheetTarget: Identifiable {
  case newList(groupID: String?)
  case renameList(YunleTodoRecord)
  case newGroup
  case renameGroup(TodoListGroup)

  var id: String {
    switch self {
    case .newList(let groupID): "new-list-\(groupID ?? "root")"
    case .renameList(let list): "rename-list-\(list.id.uuidString)"
    case .newGroup: "new-group"
    case .renameGroup(let group): "rename-group-\(group.id)"
    }
  }
}

private struct TodoSortAndViewMenu: View {
  @ObservedObject var store: YunleTodoStore
  @ObservedObject var calendar: TodoCalendarService
  let scope: TodoScope
  let referenceDate: Date
  let onEditList: (YunleTodoRecord) -> Void
  let onMergeListToInbox: (YunleTodoRecord) -> Void
  let onDeleteList: (YunleTodoRecord) -> Void

  var body: some View {
    Menu {
      Section("排序方式") {
        ForEach(TodoSortField.allCases, id: \.self) { field in
          let current = store.sortPreference(for: scope)
          Button {
            if field == .manualDefault {
              store.setSortPreference(.default, for: scope)
            } else if current.field == field {
              store.setSortPreference(TodoSortPreference(field: field, order: current.order.toggled), for: scope)
            } else {
              store.setSortPreference(TodoSortPreference(field: field, order: field.defaultOrder), for: scope)
            }
          } label: {
            HStack {
              Text(field.title)
              if current.field == field {
                Image(systemName: field == .manualDefault ? "checkmark" : (current.order == .ascending ? "chevron.up" : "chevron.down"))
              }
            }
          }
        }
      }

      Divider()

      let showCompleted = store.showCompleted(for: scope)
      Button(showCompleted ? "隐藏已完成待办" : "显示已完成待办", systemImage: showCompleted ? "eye.slash" : "eye") {
        store.setShowCompleted(!showCompleted, for: scope)
      }

      Divider()

      Section("日历日程") {
        Button(
          calendar.isAgendaEnabled ? "隐藏日历日程" : "显示日历日程",
          systemImage: calendar.isAgendaEnabled ? "calendar.badge.minus" : "calendar.badge.plus"
        ) {
          if calendar.isAgendaEnabled {
            calendar.disableAgenda()
          } else {
            Task { await calendar.enableAgenda(referenceDate: referenceDate) }
          }
        }

        if calendar.isAgendaEnabled && calendar.accessState == .fullAccess && !calendar.calendars.isEmpty {
          Menu("筛选日历") {
            ForEach(calendar.calendars) { cal in
              Button {
                calendar.toggleCalendarIncluded(cal.id, referenceDate: referenceDate)
              } label: {
                if calendar.isCalendarIncluded(cal.id) {
                  Label(cal.title, systemImage: "checkmark")
                } else {
                  Text(cal.title)
                }
              }
            }
          }
        }
      }

      if case .list(let id) = scope, let list = store.records[id] {
        Divider()
        Button("编辑清单…") { onEditList(list) }
        Button("合并到收集箱…") { onMergeListToInbox(list) }
        Button("删除清单", role: .destructive) { onDeleteList(list) }
      }
    } label: {
      Label("排序与视图", systemImage: "arrow.up.arrow.down")
    }
    .help("排序与视图选项")
    .accessibilityIdentifier("todo-view-options")
  }
}

private struct TodoNamePromptSheet: View {
  let target: TodoListSheetTarget
  @ObservedObject var store: YunleTodoStore
  @Environment(\.dismiss) private var dismiss
  private let initialTitle: String
  @State private var name: String
  @State private var selectedColor: TodoListColorPreset
  @State private var selectedIcon: TodoListIconPreset
  @State private var colorEdited = false
  @State private var iconEdited = false

  init(target: TodoListSheetTarget, store: YunleTodoStore) {
    self.target = target
    self.store = store
    switch target {
    case .newList, .newGroup:
      self.initialTitle = ""
      _name = State(initialValue: "")
      _selectedColor = State(initialValue: .orange)
      _selectedIcon = State(initialValue: .list)
    case .renameList(let list):
      self.initialTitle = list.title.trimmingCharacters(in: .whitespacesAndNewlines)
      _name = State(initialValue: list.title)
      _selectedColor = State(initialValue: list.listColorPreset)
      _selectedIcon = State(initialValue: list.listIconPreset)
    case .renameGroup(let group):
      self.initialTitle = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
      _name = State(initialValue: group.name)
      _selectedColor = State(initialValue: .orange)
      _selectedIcon = State(initialValue: .list)
    }
  }

  private var isListSheet: Bool {
    switch target {
    case .newList, .renameList: true
    case .newGroup, .renameGroup: false
    }
  }

  private var sheetTitle: LocalizedStringKey {
    switch target {
    case .newList: "新建清单"
    case .renameList: "编辑清单"
    case .newGroup: "新建分组"
    case .renameGroup: "重命名分组"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(sheetTitle).font(.headline)
      TextField("名称", text: $name)
        .textFieldStyle(.roundedBorder)
        .onSubmit { submit() }

      if isListSheet {
        VStack(alignment: .leading, spacing: 8) {
          Text("颜色")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          HStack(spacing: 8) {
            ForEach(TodoListColorPreset.allCases) { preset in
              Button {
                selectedColor = preset
                colorEdited = true
              } label: {
                ZStack {
                  Circle()
                    .fill(preset.color)
                    .frame(width: 22, height: 22)
                  if selectedColor == preset {
                    Circle()
                      .strokeBorder(.white, lineWidth: 2)
                      .frame(width: 18, height: 18)
                  }
                }
              }
              .buttonStyle(.plain)
              .accessibilityLabel(preset.displayName)
              .help(preset.displayName)
            }
          }
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("图标")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
            ForEach(TodoListIconPreset.allCases) { preset in
              let isSelected = selectedIcon == preset
              Button {
                selectedIcon = preset
                iconEdited = true
              } label: {
                Image(systemName: preset.symbolName)
                  .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                  .foregroundStyle(isSelected ? selectedColor.color : .secondary)
                  .frame(maxWidth: .infinity)
                  .frame(height: 30)
                  .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                      .fill(isSelected ? selectedColor.color.opacity(0.14) : Color.primary.opacity(0.04))
                  )
                  .overlay {
                    if isSelected {
                      RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(selectedColor.color.opacity(0.6), lineWidth: 1)
                    }
                  }
              }
              .buttonStyle(.plain)
              .accessibilityLabel(preset.displayName)
              .help(preset.displayName)
            }
          }
        }
      }

      HStack {
        Button("取消") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("确定") { submit() }
          .keyboardShortcut(.defaultAction)
          .buttonStyle(.borderedProminent)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
    .frame(width: isListSheet ? 340 : 320)
  }

  private func submit() {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    switch target {
    case .newList(let groupID):
      _ = store.createList(title: clean, groupID: groupID, colorKey: selectedColor.rawValue, iconKey: selectedIcon.rawValue)
    case .renameList(let list):
      let titlePatch: String? = clean == initialTitle ? nil : clean
      store.updateList(
        list.id,
        title: titlePatch,
        colorKey: colorEdited ? .some(selectedColor.rawValue) : nil,
        iconKey: iconEdited ? .some(selectedIcon.rawValue) : nil
      )
    case .newGroup:
      _ = store.createGroup(name: clean)
    case .renameGroup(let group):
      store.renameGroup(group.id, name: clean)
    }
    dismiss()
  }
}

private struct TodoGroupConfigImportSheet: View {
  @ObservedObject var store: YunleTodoStore
  @Environment(\.dismiss) private var dismiss

  @State private var jsonText = ""
  @State private var createMissingLists = false
  @State private var fileError: String?
  @State private var copiedCurrentNotice = false

  private var parsedResult: Result<(TodoGroupConfiguration, TodoGroupConfigPlan), Error>? {
    let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    do {
      let config = try TodoGroupConfiguration.decode(from: Data(trimmed.utf8))
      let plan = store.previewGroupConfiguration(config)
      return .success((config, plan))
    } catch {
      return .failure(error)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("导入分组配置")
        .font(.headline)

      HStack(spacing: 8) {
        Button("选择 JSON 文件…") { openJSONFile() }
        Button("从剪贴板粘贴") {
          if let text = NSPasteboard.general.string(forType: .string) {
            fileError = nil
            jsonText = text
          }
        }
        Spacer()
        Button(copiedCurrentNotice ? "已复制" : "复制当前配置") {
          copyCurrentConfig()
        }
      }

      TextEditor(text: $jsonText)
        .font(.system(.caption, design: .monospaced))
        .scrollContentBackground(.hidden)
        .padding(8)
        .frame(minHeight: 170, maxHeight: 220)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )

      if let fileError {
        Text(fileError)
          .font(.caption)
          .foregroundStyle(Color.augmaCritical)
      }

      previewSection

      HStack {
        Spacer()
        Button("取消", role: .cancel) { dismiss() }
        applyButton
      }
    }
    .padding(20)
    .frame(width: 520)
  }

  @ViewBuilder
  private var previewSection: some View {
    switch parsedResult {
    case nil:
      Text("支持粘贴或导入分组配置 JSON（可先点击「复制当前配置」发给助手整理，或使用简化格式 {\"groups\":[{\"name\":\"微信\",\"lists\":[\"微信\",\"红包封面\"]}]}）。")
        .font(.caption)
        .foregroundStyle(.secondary)
    case .failure(let error):
      Text(error.localizedDescription)
        .font(.caption)
        .foregroundStyle(Color.augmaCritical)
    case .success((_, let plan)):
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 12) {
          Text(String(format: String(appLocalized: "将新建 %lld 个分组"), plan.newGroupCount))
          Text(String(format: String(appLocalized: "已匹配 %lld 个清单"), plan.matchedListCount))
          Text(String(format: String(appLocalized: "将移动 %lld 个清单"), plan.movedListCount))
          Text(String(format: String(appLocalized: "将更新 %lld 个清单"), plan.updatedListCount))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)

        if !plan.groupSummaries.isEmpty || !plan.ungroupedMatchedTitles.isEmpty {
          ScrollView {
            VStack(alignment: .leading, spacing: 4) {
              ForEach(plan.groupSummaries) { summary in
                HStack(spacing: 6) {
                  Text(summary.name)
                    .font(.caption.weight(.semibold))
                  if summary.isNew {
                    Text("新建")
                      .font(.caption2)
                      .padding(.horizontal, 5)
                      .padding(.vertical, 1)
                      .background(Color.augmaAccent.opacity(0.16), in: Capsule())
                      .foregroundStyle(Color.augmaAccent)
                  }
                  Spacer()
                  Text(String(format: String(appLocalized: "%lld 个清单"), summary.matchedListTitles.count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
              if !plan.ungroupedMatchedTitles.isEmpty {
                Text(String(format: String(appLocalized: "未分组：%@"), plan.ungroupedMatchedTitles.joined(separator: "、")))
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
            }
          }
          .frame(maxHeight: 110)
        }

        if !plan.missingListTitles.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            Text(String(
              format: String(appLocalized: "以下 %lld 个清单在当前账号中未找到：%@"),
              plan.missingListTitles.count,
              plan.missingListTitles.joined(separator: "、")
            ))
            .font(.caption)
            .foregroundStyle(Color.augmaAccent)

            Toggle("自动创建未匹配的清单", isOn: $createMissingLists)
              .font(.caption)
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
  }

  @ViewBuilder
  private var applyButton: some View {
    let resolved: (TodoGroupConfiguration, TodoGroupConfigPlan)? = {
      if case .success(let value) = parsedResult { return value }
      return nil
    }()
    let canApply = resolved.map { _, plan in
      plan.hasChanges || (createMissingLists && !plan.missingListTitles.isEmpty)
    } ?? false

    Button("应用并同步") {
      guard let (config, _) = resolved else { return }
      _ = store.applyGroupConfiguration(config, createMissingLists: createMissingLists)
      dismiss()
    }
    .buttonStyle(.borderedProminent)
    .disabled(!canApply)
  }

  private func openJSONFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json, .plainText]
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let values = try? url.resourceValues(forKeys: [.fileSizeKey])
      if let size = values?.fileSize, size > 2 * 1024 * 1024 {
        fileError = String(appLocalized: "配置 JSON 文件大小超过 2 MB 上限。")
        return
      }
      let data = try Data(contentsOf: url)
      guard data.count <= 2 * 1024 * 1024 else {
        fileError = String(appLocalized: "配置 JSON 文件大小超过 2 MB 上限。")
        return
      }
      fileError = nil
      jsonText = String(decoding: data, as: UTF8.self)
    } catch {
      fileError = error.localizedDescription
    }
  }

  private func copyCurrentConfig() {
    do {
      let json = try store.exportGroupConfiguration().encodedPrettyJSON()
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(json, forType: .string)
      fileError = nil
      copiedCurrentNotice = true
    } catch {
      fileError = error.localizedDescription
    }
  }
}

private struct TodoPresentationFrameModifier: ViewModifier {
  let presentation: YunleTodoView.Presentation

  @ViewBuilder
  func body(content: Content) -> some View {
    if presentation == .standaloneWindow {
      content
        .frame(minWidth: 960, minHeight: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yunle-todos-window")
    } else {
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yunle-todos-embedded")
    }
  }
}
