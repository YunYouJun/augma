import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct TodoQuickLookPresentationState: Equatable {
  struct RevocationEffects: Equatable {
    var cancelPending = false
    var clearDisplayed = false
  }

  var displayedAttachmentID: String?
  var displayedTaskID: UUID?
  var pendingAttachmentID: String?
  var pendingRequestToken: UUID?
  var quickLookURL: URL?
  var quickLookURLs: [URL] = []

  mutating func beginRequest(attachmentID: String, token: UUID) {
    pendingAttachmentID = attachmentID
    pendingRequestToken = token
  }

  @discardableResult
  mutating func completeRequest(token: UUID, attachmentID: String, taskID: UUID, url: URL) -> Bool {
    guard pendingRequestToken == token else { return false }
    pendingAttachmentID = nil
    pendingRequestToken = nil
    displayedAttachmentID = attachmentID
    displayedTaskID = taskID
    quickLookURLs = [url]
    quickLookURL = url
    return true
  }

  mutating func clearPendingIfMatching(_ token: UUID) {
    guard pendingRequestToken == token else { return }
    pendingAttachmentID = nil
    pendingRequestToken = nil
  }

  mutating func clearDisplayed() {
    displayedAttachmentID = nil
    displayedTaskID = nil
    quickLookURL = nil
    quickLookURLs = []
  }

  mutating func clearAll() {
    pendingAttachmentID = nil
    pendingRequestToken = nil
    clearDisplayed()
  }

  mutating func applyRevocations(_ revoked: Set<String>) -> RevocationEffects {
    var effects = RevocationEffects()
    if let pending = pendingAttachmentID, revoked.contains(pending) {
      pendingAttachmentID = nil
      pendingRequestToken = nil
      effects.cancelPending = true
    }
    if let displayed = displayedAttachmentID, revoked.contains(displayed) {
      clearDisplayed()
      effects.clearDisplayed = true
    }
    return effects
  }
}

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
  @State private var quickLookState = TodoQuickLookPresentationState()
  @State private var quickLookOwnerID = UUID()
  @State private var quickLookRequestTask: Task<Void, Never>?
  @State private var attachmentError: String?
  @State private var pickingImages = false
  @State private var pickingImagesTarget: (taskID: UUID, sessionRevision: UUID)?
  @State private var deletingAttachment: (taskID: UUID, attachment: TodoCloudAttachment)?

  @FocusState private var quickAddFocused: Bool
  @FocusState private var embeddedSearchFocused: Bool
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
    applyDialogsAndAlerts(
      to: applySheetsAndImporters(
        to: applyLifecycleModifiers(
          to: Group {
            if store.connected {
              workspace
            } else {
              signInView
            }
          }
          .modifier(TodoPresentationFrameModifier(presentation: presentation))
        )
      )
    )
  }

  private var deletingRecordBinding: Binding<Bool> {
    Binding(
      get: { deletingRecord != nil },
      set: { if !$0 { deletingRecord = nil } }
    )
  }

  private var mergingListToInboxBinding: Binding<Bool> {
    Binding(
      get: { mergingListToInbox != nil },
      set: { if !$0 { mergingListToInbox = nil } }
    )
  }

  private var deletingAttachmentBinding: Binding<Bool> {
    Binding(
      get: { deletingAttachment != nil },
      set: { if !$0 { deletingAttachment = nil } }
    )
  }

  private var attachmentErrorBinding: Binding<Bool> {
    Binding(
      get: { attachmentError != nil },
      set: { if !$0 { attachmentError = nil } }
    )
  }

  private var configExportErrorBinding: Binding<Bool> {
    Binding(
      get: { configExportError != nil },
      set: { if !$0 { configExportError = nil } }
    )
  }

  @ViewBuilder
  private func applyLifecycleModifiers<Content: View>(to content: Content) -> some View {
    content
      .task {
        store.restore()
        store.handleEnvironmentTimeChange()
        consumePendingFocus()
        consumePendingAbout()
        if store.connected {
          await store.syncIfStale()
          await store.refreshProfileIfNeeded()
          await store.refreshMicrosoftStatus()
          await store.refreshAttachmentQuota()
        }
        consumePendingFocus()
        consumePendingAbout()
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active {
          store.handleEnvironmentTimeChange()
          if store.connected {
            Task {
              await store.syncIfStale()
              await store.refreshProfileIfNeeded()
              await store.refreshMicrosoftStatus()
              await store.refreshAttachmentQuota()
            }
          }
        } else if phase == .background || phase == .inactive {
          _ = store.flushDrafts()
        }
      }
      .onChange(of: store.connected) { _, connected in
        if !connected {
          resetSessionPresentationState()
        }
      }
      .onChange(of: store.sessionRevision) { _, _ in
        resetSessionPresentationState()
        if store.connected {
          Task { await store.refreshAttachmentQuota() }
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
      .onChange(of: quickLookState.quickLookURL) { _, url in
        if url == nil {
          quickLookState.clearDisplayed()
          TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID)
        }
      }
      .onChange(of: store.records) { _, records in
        if let taskID = quickLookState.displayedTaskID {
          let task = records[taskID]
          if task == nil || task?.deletedAt != nil {
            quickLookState.clearDisplayed()
            TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID)
          }
        }
      }
      .onReceive(TodoAttachmentPreviewer.shared.$revokedAttachmentIDs) { revoked in
        let effects = quickLookState.applyRevocations(revoked)
        if effects.cancelPending {
          quickLookRequestTask?.cancel()
          quickLookRequestTask = nil
          TodoAttachmentPreviewer.shared.cancelPendingQuickLookRequest(for: quickLookOwnerID)
        }
        if effects.clearDisplayed {
          TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID)
        }
      }
      .onDisappear {
        quickLookRequestTask?.cancel()
        quickLookRequestTask = nil
        quickLookState.clearAll()
        TodoAttachmentPreviewer.shared.cancelQuickLookRequests(for: quickLookOwnerID)
      }
  }

  @ViewBuilder
  private func applySheetsAndImporters<Content: View>(to content: Content) -> some View {
    content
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
          loadBytes: { item in
            try await store.loadAttachmentBytes(for: item, forPreview: true)
          },
          canExport: { item in
            store.canExportAttachment(item)
          },
          onSave: { saveAttachment($0) },
          onQuickLook: { item in
            lightbox = nil
            openQuickLook(item)
          }
        )
      }
      .fileImporter(isPresented: $pickingImages, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
        let captured = pickingImagesTarget
        pickingImagesTarget = nil
        guard case .success(let urls) = result,
              let target = captured else {
          return
        }
        importImageURLs(urls, for: target.taskID, expectedSessionRevision: target.sessionRevision)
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
  }

  @ViewBuilder
  private func applyDialogsAndAlerts<Content: View>(to content: Content) -> some View {
    content
      .confirmationDialog(
        "确认删除？",
        isPresented: deletingRecordBinding,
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
        isPresented: mergingListToInboxBinding,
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
      .confirmationDialog(
        "确认删除附件？",
        isPresented: deletingAttachmentBinding,
        titleVisibility: .visible
      ) {
        if let target = deletingAttachment {
          Button("删除附件", role: .destructive) {
            deletingAttachment = nil
            Task {
              _ = await store.deleteCloudAttachment(target.attachment, from: target.taskID)
            }
          }
        }
        Button("取消", role: .cancel) { deletingAttachment = nil }
      } message: {
        Text(deletingAttachment?.attachment.filename ?? "")
      }
      .alert("附件操作失败", isPresented: attachmentErrorBinding) {
        Button("好", role: .cancel) { attachmentError = nil }
      } message: {
        Text(attachmentError ?? "")
      }
      .alert("无法导出分组配置", isPresented: configExportErrorBinding) {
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

  private var canHandleImagePasteShortcut: Bool {
    guard let selectedTaskID, store.isLiveTask(selectedTaskID) else { return false }
    return store.connected
      && !embeddedSearchFocused
      && lightbox == nil
      && listSheet == nil
      && !importingGroupConfig
      && !showingAbout
      && !choosingBackup
      && !pickingImages
      && deletingRecord == nil
      && deletingAttachment == nil
      && mergingListToInbox == nil
      && attachmentError == nil
      && configExportError == nil
      && quickLookState.quickLookURL == nil
  }

  @ViewBuilder
  private var workspace: some View {
    let now = referenceDate
    Group {
      if presentation == .standaloneWindow {
        standaloneWorkspace(now: now)
      } else {
        embeddedWorkspace(now: now)
      }
    }
    .background {
      TodoImagePasteMonitor(
        isEnabled: canHandleImagePasteShortcut,
        maxInputCount: {
          guard let taskID = selectedTaskID, store.isLiveTask(taskID) else { return nil }
          return store.remainingAttachmentCapacity(for: taskID)
        },
        maxInputBytes: {
          store.remainingClipboardByteBudget()
        }
      ) { inputs, exceededLimit, tooLargeError in
        guard let taskID = selectedTaskID, store.isLiveTask(taskID) else { return }
        uploadClipboardInputs(
          inputs,
          to: taskID,
          expectedSessionRevision: store.sessionRevision,
          preExceededLimit: exceededLimit,
          preTooLargeError: tooLargeError
        )
      }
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
        .quickLookPreview($quickLookState.quickLookURL, in: quickLookState.quickLookURLs)
    }
    .inspector(isPresented: $inspectorPresented) {
      todoInspector(now: now)
        .inspectorColumnWidth(min: 280, ideal: 320, max: 360)
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if scope == .myDay { suggestionsToolbarButton }
        sortAndViewMenu
        microsoftSyncToolbarButton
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
      .quickLookPreview($quickLookState.quickLookURL, in: quickLookState.quickLookURLs)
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
        .focused($embeddedSearchFocused)
        .accessibilityIdentifier("todo-embedded-search")

      if scope == .myDay { suggestionsToolbarButton }
      sortAndViewMenu
      microsoftSyncToolbarButton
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
      onPasteImage: {
        guard let taskID = selectedTaskID else { return }
        pasteImagesFromClipboard(for: taskID, expectedSessionRevision: store.sessionRevision, showEmptyAlert: true)
      },
      onPickImages: {
        guard let taskID = selectedTaskID else { return }
        pickingImagesTarget = (taskID, store.sessionRevision)
        pickingImages = true
      },
      onDropStartedLoads: { targetTaskID, targetSessionRevision, startedLoads, exceeded in
        uploadStartedDropLoads(
          startedLoads,
          preExceededLimit: exceeded,
          to: targetTaskID,
          expectedSessionRevision: targetSessionRevision
        )
      },
      onDeleteAttachment: { attachment in
        guard let taskID = selectedTaskID else { return }
        deletingAttachment = (taskID, attachment)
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
      Task {
        if await store.sync() {
          await store.refreshAttachmentQuota()
        }
      }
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
  private var microsoftSyncToolbarButton: some View {
    if store.microsoftStatus?.enabled != false {
      let isConnected = store.microsoftStatus?.connected == true
      let title = isConnected ? String(appLocalized: "同步微软") : String(appLocalized: "连接微软")
      Button {
        Task { await store.syncMicrosoftTodo() }
      } label: {
        if presentation == .standaloneWindow {
          if store.syncingMicrosoft {
            ProgressView()
              .controlSize(.small)
              .frame(width: 16, height: 16)
          } else {
            Label(title, systemImage: "square.and.arrow.down")
          }
        } else {
          HStack(spacing: 4) {
            ZStack {
              Image(systemName: "square.and.arrow.down")
                .opacity(store.syncingMicrosoft ? 0 : 1)
              if store.syncingMicrosoft {
                ProgressView()
                  .controlSize(.mini)
              }
            }
            Text(title)
          }
        }
      }
      .disabled(store.syncingMicrosoft || store.working)
      .help(store.syncingMicrosoft
        ? String(appLocalized: "正在从微软 To Do 同步新增待办…")
        : (isConnected
          ? String(appLocalized: "一键增量同步微软 To Do 新增待办")
          : String(appLocalized: "绑定微软 To Do 并同步新增待办")))
      .accessibilityLabel(store.syncingMicrosoft ? String(appLocalized: "正在从微软 To Do 同步新增待办…") : title)
      .accessibilityIdentifier("todo-microsoft-sync-button")
    }
  }

  @ViewBuilder
  private var accountToolbarMenu: some View {
    if let label = store.accountLabel {
      Menu {
        Text(label)
        if let uid = store.currentAccountUID, uid != label {
          Text(uid)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if let quota = store.attachmentQuota {
          let usedText = ByteCountFormatter.string(fromByteCount: max(0, quota.usedBytes), countStyle: .file)
          let totalText = ByteCountFormatter.string(fromByteCount: max(0, quota.quotaBytes), countStyle: .file)
          let baseText = String(format: String(appLocalized: "附件空间：已用 %1$@ / %2$@"), usedText, totalText)
          Text(quota.isOverQuota ? baseText + String(appLocalized: "（已超额）") : baseText)
            .font(.caption)
            .foregroundStyle(quota.isOverQuota ? .orange : .secondary)
        }
        Divider()
        Button("关联迁移附件…") { choosingBackup = true }
          .disabled(store.working || store.migratingAttachments)
        if store.migratingAttachments || store.pendingMigrationImageCount > 0 {
          if let progress = store.migrationUploadProgress {
            Button(
              String(
                format: String(appLocalized: "正在上传迁移图片（%1$lld/%2$lld）…"),
                Int64(progress.completed),
                Int64(progress.total)
              )
            ) {}
              .disabled(true)
          } else {
            Button(
              String(
                format: String(appLocalized: "将迁移图片上传至云端（%lld）"),
                Int64(store.pendingMigrationImageCount)
              )
            ) {
              Task { _ = await store.migrateLocalAttachmentsToCloud() }
            }
            .disabled(store.working || store.migratingAttachments)
          }
        }
        Button("导出分组配置…") { exportGroupConfiguration() }
          .disabled(store.working)
        Button("导入分组配置…") { importingGroupConfig = true }
          .disabled(store.working)
        Button("开启待办到点通知") {
          Task { await store.reminders.requestPermission() }
        }
        if store.microsoftStatus?.enabled != false {
          Divider()
          if store.microsoftStatus?.connected == true {
            Button("同步微软 To Do 新增待办", systemImage: "square.and.arrow.down") {
              Task { await store.syncMicrosoftTodo() }
            }
            .disabled(store.syncingMicrosoft || store.working)
            Button("切换微软账号…", systemImage: "person.crop.circle.badge.checkmark") {
              Task { await store.connectMicrosoftTodo(switchAccount: true) }
            }
            .disabled(store.syncingMicrosoft || store.working)
            Button("解绑微软 To Do", systemImage: "link.badge.minus") {
              Task { await store.disconnectMicrosoftTodo() }
            }
            .disabled(store.syncingMicrosoft || store.working)
          } else {
            Button("连接微软 To Do…", systemImage: "link.badge.plus") {
              Task { await store.connectMicrosoftTodo() }
            }
            .disabled(store.syncingMicrosoft || store.working)
          }
        }
        Divider()
        Button("打开网页版（todo.yunle.fun）", systemImage: "globe") {
          NSWorkspace.shared.open(YunleTodoClient.web)
        }
        Button("关于云乐坊待办…", systemImage: "info.circle") {
          showingAbout = true
        }
        Divider()
        Button("切换云乐坊账号") {
          Task { await store.signIn(switchAccount: true) }
        }
        .disabled(store.working)
        Button("断开连接", role: .destructive) { store.disconnect() }
          .disabled(store.working)
      } label: {
        if let avatarURL = store.accountAvatarURL {
          HStack(spacing: 6) {
            TodoAccountAvatarView(url: avatarURL, size: 16)
            Text(label)
          }
        } else {
          Label(label, systemImage: "person.crop.circle")
        }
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

  private func resetSessionPresentationState() {
    selectedTaskID = nil
    scope = .myDay
    lightbox = nil
    quickLookRequestTask?.cancel()
    quickLookRequestTask = nil
    quickLookState.clearAll()
    TodoAttachmentPreviewer.shared.cancelQuickLookRequests(for: quickLookOwnerID)
    pickingImages = false
    pickingImagesTarget = nil
    deletingAttachment = nil
    deletingRecord = nil
  }

  static func shouldSurfaceQuickLookError(
    sessionMatches: Bool,
    isTaskLive: Bool,
    isActiveRequest: Bool,
    isRevoked: Bool,
    canExport: Bool
  ) -> Bool {
    sessionMatches && isTaskLive && isActiveRequest && !isRevoked && canExport
  }

  static func shouldSurfaceSaveAttachmentError(
    sessionMatches: Bool,
    isTaskLive: Bool,
    isRevoked: Bool,
    canExport: Bool
  ) -> Bool {
    sessionMatches && isTaskLive && !isRevoked && canExport
  }

  private func openQuickLook(_ item: TodoAttachmentItem) {
    let expectedSessionRevision = store.sessionRevision
    quickLookRequestTask?.cancel()
    let requestToken = TodoAttachmentPreviewer.shared.beginQuickLookRequest(for: quickLookOwnerID)
    quickLookState.beginRequest(attachmentID: item.id, token: requestToken)
    quickLookRequestTask = Task {
      defer {
        quickLookState.clearPendingIfMatching(requestToken)
        if quickLookState.pendingRequestToken == nil {
          quickLookRequestTask = nil
        }
      }
      do {
        let bytes = try await store.loadAttachmentBytes(for: item, forPreview: true)
        try Task.checkCancellation()
        guard Self.shouldSurfaceQuickLookError(
          sessionMatches: store.sessionRevision == expectedSessionRevision,
          isTaskLive: store.isLiveTask(item.taskID),
          isActiveRequest: quickLookState.pendingRequestToken == requestToken,
          isRevoked: TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id),
          canExport: store.canExportAttachment(item)
        ) else {
          return
        }
        let url = try TodoAttachmentPreviewer.shared.prepareQuickLookURL(
          for: item,
          bytes: bytes,
          ownerID: quickLookOwnerID,
          requestToken: requestToken
        )
        TodoAttachmentPreviewer.shared.removeQuickLookFiles(ownedBy: quickLookOwnerID, except: url)
        _ = quickLookState.completeRequest(token: requestToken, attachmentID: item.id, taskID: item.taskID, url: url)
      } catch is CancellationError {
        return
      } catch {
        if Self.shouldSurfaceQuickLookError(
          sessionMatches: store.sessionRevision == expectedSessionRevision,
          isTaskLive: store.isLiveTask(item.taskID),
          isActiveRequest: quickLookState.pendingRequestToken == requestToken,
          isRevoked: TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id),
          canExport: store.canExportAttachment(item)
        ) {
          attachmentError = error.localizedDescription
        }
      }
    }
  }

  private func saveAttachment(_ item: TodoAttachmentItem) {
    let expectedSessionRevision = store.sessionRevision
    Task {
      do {
        let data = try await store.loadAttachmentBytes(for: item, forPreview: false)
        guard Self.shouldSurfaceSaveAttachmentError(
          sessionMatches: store.sessionRevision == expectedSessionRevision,
          isTaskLive: store.isLiveTask(item.taskID),
          isRevoked: TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id),
          canExport: store.canExportAttachment(item)
        ) else {
          return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Self.shouldSurfaceSaveAttachmentError(
          sessionMatches: store.sessionRevision == expectedSessionRevision,
          isTaskLive: store.isLiveTask(item.taskID),
          isRevoked: TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id),
          canExport: store.canExportAttachment(item)
        ) else {
          return
        }
        try data.write(to: url, options: .atomic)
      } catch is CancellationError {
        return
      } catch {
        if Self.shouldSurfaceSaveAttachmentError(
          sessionMatches: store.sessionRevision == expectedSessionRevision,
          isTaskLive: store.isLiveTask(item.taskID),
          isRevoked: TodoAttachmentPreviewer.shared.revokedAttachmentIDs.contains(item.id),
          canExport: store.canExportAttachment(item)
        ) {
          attachmentError = error.localizedDescription
        }
      }
    }
  }

  private func pasteImagesFromClipboard(for taskID: UUID, expectedSessionRevision: UUID, showEmptyAlert: Bool) {
    guard store.isLiveTask(taskID) else { return }
    let remaining = store.remainingAttachmentCapacity(for: taskID)
    let remainingBytes = store.remainingClipboardByteBudget()
    let batch = TodoImagePreparer.extractClipboardBatch(
      from: .general,
      requireImageOnly: false,
      maxCount: remaining,
      maxTotalBytes: remainingBytes
    )
    guard !batch.inputs.isEmpty || batch.exceededLimit || batch.tooLargeError != nil else {
      if showEmptyAlert {
        attachmentError = TodoImagePreparationError.emptyClipboard.localizedDescription
      }
      return
    }
    uploadClipboardInputs(
      batch.inputs,
      to: taskID,
      expectedSessionRevision: expectedSessionRevision,
      preExceededLimit: batch.exceededLimit,
      preTooLargeError: batch.tooLargeError
    )
  }

  private func importImageURLs(_ urls: [URL], for taskID: UUID, expectedSessionRevision: UUID) {
    let inputs = urls.map { TodoClipboardRawInput.fileURL($0) }
    uploadClipboardInputs(inputs, to: taskID, expectedSessionRevision: expectedSessionRevision)
  }

  static func admitClipboardInputs(
    _ inputs: [TodoClipboardRawInput],
    remainingCapacity: Int
  ) -> (admitted: [TodoClipboardRawInput], exceededLimit: Bool) {
    let clamped = max(0, remainingCapacity)
    guard clamped > 0 else {
      return ([], !inputs.isEmpty)
    }
    if inputs.count <= clamped {
      return (inputs, false)
    }
    return (Array(inputs.prefix(clamped)), true)
  }

  private func uploadClipboardInputs(
    _ inputs: [TodoClipboardRawInput],
    to taskID: UUID,
    expectedSessionRevision: UUID,
    preExceededLimit: Bool = false,
    preTooLargeError: TodoImagePreparationError? = nil
  ) {
    let initialCapacity = store.remainingAttachmentCapacity(for: taskID)
    let admission = Self.admitClipboardInputs(inputs, remainingCapacity: initialCapacity)
    let exceeded = preExceededLimit || admission.exceededLimit
    runBoundedAttachmentUploads(
      admission.admitted,
      preExceededLimit: exceeded,
      preTooLargeError: preTooLargeError,
      to: taskID,
      expectedSessionRevision: expectedSessionRevision,
      itemByteSize: { input in
        if case .data(let data, _) = input { return data.count }
        return 0
      }
    ) { input, usedFilenames in
      await Task.detached(priority: .userInitiated) {
        var nextUsed = usedFilenames
        do {
          let prepared = try TodoImagePreparer.prepareOne(input, usedFilenames: &nextUsed, now: .now)
          return .success((prepared, nextUsed))
        } catch {
          return .failure(error)
        }
      }.value
    }
  }

  @MainActor
  static func processDroppedAttachmentLoads(
    _ startedLoads: [TodoStartedDropLoad],
    preExceededLimit: Bool,
    store: YunleTodoStore,
    taskID: UUID,
    expectedSessionRevision: UUID
  ) async -> Error? {
    let cancelLoads: ([TodoStartedDropLoad]) -> Void = { loads in
      for load in loads {
        load.cancel()
      }
    }

    guard !startedLoads.isEmpty else {
      guard store.sessionRevision == expectedSessionRevision, store.isLiveTask(taskID) else {
        return nil
      }
      return preExceededLimit
        ? YunleTodoError(status: 409, code: "attachment_limit_exceeded")
        : nil
    }

    let invalidationToken = store.registerSessionInvalidationHandler(
      expectedSessionRevision: expectedSessionRevision
    ) {
      cancelLoads(startedLoads)
    }
    defer {
      if let invalidationToken {
        store.unregisterSessionInvalidationHandler(invalidationToken)
      }
      cancelLoads(startedLoads)
    }
    guard invalidationToken != nil else {
      return nil
    }

    let intakeBatch = TodoPendingIntakeBatch(startedLoads)
    var usedFilenames: Set<String> = Set(store.attachmentNames(for: taskID))
      .union((store.attachmentUploads[taskID] ?? []).map(\.filename))
    var firstError: Error? = preExceededLimit
      ? YunleTodoError(status: 409, code: "attachment_limit_exceeded")
      : nil

    for offset in 0..<startedLoads.count {
      guard store.sessionRevision == expectedSessionRevision,
            let currentTask = store.records[taskID],
            currentTask.deletedAt == nil else {
        cancelLoads(intakeBatch.takeRemaining(from: offset))
        return nil
      }
      guard let loadHandle = intakeBatch.take(at: offset),
            let loaded = await loadHandle.awaitValue() else {
        // Non-image files (e.g., PDF advertising public.file-url) must not consume or reserve slots.
        continue
      }
      guard store.sessionRevision == expectedSessionRevision,
            store.records[taskID]?.deletedAt == nil else {
        if case .success(let staged) = loaded {
          TodoImagePreparer.cleanupStagedDropInput(staged)
        }
        cancelLoads(intakeBatch.takeRemaining(from: offset + 1))
        return nil
      }

      switch loaded {
      case .failure(let error):
        if firstError == nil {
          firstError = error
        }
        continue
      case .success(let staged):
        guard store.remainingAttachmentCapacity(for: taskID) > 0 else {
          TodoImagePreparer.cleanupStagedDropInput(staged)
          if firstError == nil {
            firstError = YunleTodoError(status: 409, code: "attachment_limit_exceeded")
          }
          cancelLoads(intakeBatch.takeRemaining(from: offset + 1))
          return (store.sessionRevision == expectedSessionRevision && store.isLiveTask(taskID))
            ? firstError
            : nil
        }

        let currentUsedFilenames = usedFilenames
        let outcome: Result<(TodoPreparedImage, Set<String>), Error> = await Task.detached(priority: .userInitiated) {
          var nextUsed = currentUsedFilenames
          do {
            let prepared = try TodoImagePreparer.prepareStagedDropInput(staged, usedFilenames: &nextUsed, now: .now)
            return .success((prepared, nextUsed))
          } catch {
            return .failure(error)
          }
        }.value

        guard store.sessionRevision == expectedSessionRevision,
              store.records[taskID]?.deletedAt == nil else {
          cancelLoads(intakeBatch.takeRemaining(from: offset + 1))
          return nil
        }

        switch outcome {
        case .failure(let error):
          if firstError == nil {
            firstError = error
          }
        case .success(let (prepared, nextUsed)):
          guard store.remainingAttachmentCapacity(for: taskID) > 0 else {
            if firstError == nil {
              firstError = YunleTodoError(status: 409, code: "attachment_limit_exceeded")
            }
            cancelLoads(intakeBatch.takeRemaining(from: offset + 1))
            return (store.sessionRevision == expectedSessionRevision && store.isLiveTask(taskID))
              ? firstError
              : nil
          }
          usedFilenames = nextUsed
          await store.uploadPreparedImages([prepared], to: taskID)
        }
      }
    }

    guard store.sessionRevision == expectedSessionRevision,
          store.isLiveTask(taskID) else {
      return nil
    }
    return firstError
  }

  private func uploadStartedDropLoads(
    _ startedLoads: [TodoStartedDropLoad],
    preExceededLimit: Bool,
    to taskID: UUID,
    expectedSessionRevision: UUID
  ) {
    let earlyToken = store.registerSessionInvalidationHandler(
      expectedSessionRevision: expectedSessionRevision
    ) {
      for load in startedLoads {
        load.cancel()
      }
    }
    guard earlyToken != nil else { return }
    Task {
      defer {
        if let earlyToken {
          store.unregisterSessionInvalidationHandler(earlyToken)
        }
      }
      if let err = await Self.processDroppedAttachmentLoads(
        startedLoads,
        preExceededLimit: preExceededLimit,
        store: store,
        taskID: taskID,
        expectedSessionRevision: expectedSessionRevision
      ),
      store.sessionRevision == expectedSessionRevision,
      store.isLiveTask(taskID) {
        attachmentError = err.localizedDescription
      }
    }
  }

  private func runBoundedAttachmentUploads<Item>(
    _ admitted: [Item],
    preExceededLimit: Bool,
    preTooLargeError: TodoImagePreparationError? = nil,
    to taskID: UUID,
    expectedSessionRevision: UUID,
    itemByteSize: (Item) -> Int = { _ in 0 },
    onAbortRemaining: (([Item]) -> Void)? = nil,
    prepareItem: @escaping @MainActor (Item, Set<String>) async -> Result<(TodoPreparedImage, Set<String>), Error>?
  ) {
    guard !admitted.isEmpty else {
      guard store.sessionRevision == expectedSessionRevision, store.isLiveTask(taskID) else {
        return
      }
      if let preTooLargeError {
        attachmentError = preTooLargeError.localizedDescription
      } else if preExceededLimit {
        attachmentError = YunleTodoError(status: 409, code: "attachment_limit_exceeded").localizedDescription
      }
      return
    }

    let admittedCount = admitted.count
    let admittedSizes = admitted.map(itemByteSize)
    let totalReservedCount = admittedCount
    let totalReservedBytes = admittedSizes.reduce(0, +)
    let intakeBatch = TodoPendingIntakeBatch(admitted)
    guard store.reserveAttachmentIntake(
      count: totalReservedCount,
      bytes: totalReservedBytes,
      for: taskID,
      expectedSessionRevision: expectedSessionRevision
    ) else {
      onAbortRemaining?(intakeBatch.takeRemaining(from: 0))
      return
    }

    Task {
      var remainingCount = totalReservedCount
      var remainingBytes = totalReservedBytes
      defer {
        if remainingCount > 0 || remainingBytes > 0 {
          store.releaseAttachmentIntake(
            count: remainingCount,
            bytes: remainingBytes,
            for: taskID,
            expectedSessionRevision: expectedSessionRevision
          )
        }
      }
      var usedFilenames: Set<String> = Set(store.attachmentNames(for: taskID))
        .union((store.attachmentUploads[taskID] ?? []).map(\.filename))
      var firstError: Error? = (preTooLargeError as Error?)
        ?? (preExceededLimit ? YunleTodoError(status: 409, code: "attachment_limit_exceeded") : nil)

      for offset in 0..<admittedCount {
        let itemBytes = admittedSizes[offset]
        guard store.sessionRevision == expectedSessionRevision,
              let currentTask = store.records[taskID],
              currentTask.deletedAt == nil else {
          onAbortRemaining?(intakeBatch.takeRemaining(from: offset))
          return
        }
        guard store.remainingAttachmentCapacity(for: taskID, releasingReservedCount: 1) > 0 else {
          if firstError == nil {
            firstError = YunleTodoError(status: 409, code: "attachment_limit_exceeded")
          }
          onAbortRemaining?(intakeBatch.takeRemaining(from: offset))
          break
        }

        var outcome: Result<(TodoPreparedImage, Set<String>), Error>?
        do {
          if let item = intakeBatch.take(at: offset) {
            outcome = await prepareItem(item, usedFilenames)
          }
        }
        remainingCount = max(0, remainingCount - 1)
        remainingBytes = max(0, remainingBytes - itemBytes)
        store.releaseAttachmentIntake(
          count: 1,
          bytes: itemBytes,
          for: taskID,
          expectedSessionRevision: expectedSessionRevision
        )
        guard let outcome else {
          continue
        }

        guard store.sessionRevision == expectedSessionRevision,
              store.records[taskID]?.deletedAt == nil else {
          onAbortRemaining?(intakeBatch.takeRemaining(from: offset + 1))
          return
        }

        switch outcome {
        case .success(let (prepared, nextUsed)):
          usedFilenames = nextUsed
          await store.uploadPreparedImages([prepared], to: taskID)
        case .failure(let error):
          if firstError == nil {
            firstError = error
          }
        }
      }

      if store.sessionRevision == expectedSessionRevision,
         store.isLiveTask(taskID),
         let firstError {
        attachmentError = firstError.localizedDescription
      }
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

@MainActor
final class TodoPendingIntakeBatch<Item> {
  private var items: [Item?]
  var count: Int { items.count }

  init(_ items: [Item]) {
    self.items = items.map { Optional($0) }
  }

  func take(at index: Int) -> Item? {
    guard items.indices.contains(index) else { return nil }
    let value = items[index]
    items[index] = nil
    return value
  }

  func takeRemaining(from startIndex: Int) -> [Item] {
    guard startIndex < items.count else { return [] }
    var remaining: [Item] = []
    for index in max(0, startIndex)..<items.count {
      if let item = items[index] {
        remaining.append(item)
        items[index] = nil
      }
    }
    return remaining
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
