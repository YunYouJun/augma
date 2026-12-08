import AppKit
import Darwin
import OSLog
import SwiftUI

private final class HudPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

@MainActor
final class HudAppDelegate: NSObject, NSApplicationDelegate {
  let preferences = NativePreferencesStore(synchronizesAppLanguage: true)
  private let menuLocalization = NativeMenuLocalization()
  let model = HudModel()
  let sessions = DemoSessionRegistry()
  let workspace = WorkspaceStore()
  let craftHubCompanion = CraftHubCompanionStore()
  lazy var captures: QuickCaptureStore = {
    let store = QuickCaptureStore(workspace: workspace)
    store.showTodos = { [weak self] in
      NSApp.activate(ignoringOtherApps: true)
      if let openScene = self?.openScene {
        openScene("yunle-todos")
      } else {
        self?.pendingSceneToOpen = "yunle-todos"
      }
    }
    return store
  }()
  let monitor = SystemMonitorStore()
  let menuBarShelf = MenuBarShelfStore()
  let market = ApplicationMarketStore()
  let weather = WeatherStore()
  let navigation = NativeNavigationStore()
  let dock = NativeDockStore()
  lazy var plugins = AugmaPluginStore(dock: dock)
  let audio = NativeAudioStore()
  let maps = NativeMapStore()
  let camera = NativeCameraStore()
  let applicationDistrict = ApplicationDistrictStore(persistence: ApplicationDistrictFile(url: ApplicationDistrictFile.defaultURL),
                                                   observeLifecycle: true)
  let immersiveShortcut = ImmersiveShortcutStore()
  let projectWorkspaces = ProjectWorkspaceStore(persistence: ProjectWorkspaceFile(url: ProjectWorkspaceFile.defaultURL),
    craftHub: CraftHubConnectionStore(persistence: CraftHubConnectionFile(url: CraftHubConnectionFile.defaultURL)))
  lazy var commands = WorkspaceCommands(store: workspace, captures: captures)
  private lazy var commandPalette = CommandPaletteController(commands: commands, store: workspace, preferences: preferences)
  private let weChatVoiceInput = WeChatVoiceInput()
  private let weChatVoiceShortcutMonitor = WeChatVoiceShortcutMonitor()
  private var weChatVoiceHoldTask: Task<Void, Never>?
  private var heldVoiceProvider: VoiceInputProvider?
  private let notificationRouter = AppNotificationRouter()
  private var todoObservers: [NSObjectProtocol] = []
  private var pendingSceneToOpen: String?
  var openScene: ((String) -> Void)? {
    didSet {
      if let pending = pendingSceneToOpen, let openScene {
        pendingSceneToOpen = nil
        openScene(pending)
      }
    }
  }
  private var panel: HudPanel?
  private var capturePanel: HudPanel?
  private var terminationSignal: DispatchSourceSignal?
  private var pendingImmersiveReveal = false
  let immersivePanelLayouts = ImmersivePanelLayoutStore()
  private lazy var immersiveOverlay = ImmersiveOverlayController(
    model: model, workspace: workspace, todos: captures.todos, commands: commands,
    monitor: monitor, weather: weather, preferences: preferences, audio: audio,
    maps: maps, camera: camera, dock: dock, menuBarShelf: menuBarShelf,
    immersiveShortcut: immersiveShortcut,
    panelLayouts: immersivePanelLayouts,
    openStandaloneTodos: { [weak self] in
      self?.openStandaloneTodosFromImmersive()
    }
  )

  private func openStandaloneTodosFromImmersive() {
    if model.immersiveVisible {
      immersiveOverlay.hide(restoreFocus: false)
    }
    captures.openDestination(.yunleTodo)
  }
  private let logger = Logger(subsystem: "cn.yunyoujun.augma.desktop-demo", category: "lifecycle")

  func applicationDidFinishLaunching(_ notification: Notification) {
    menuLocalization.start()
    menuBarShelf.start()
    ExternalAXMCPServer.shared.activeModelProvider = { [weak self] in self?.sessions.current }
    ExternalAXMCPServer.shared.openTodosHandler = { [weak self] in self?.captures.openDestination(.yunleTodo) }
    ExternalAXMCPServer.shared.toggleLayoutHandler = {
      let current = NativeWindowLayout(rawValue: UserDefaults.standard.string(forKey: NativeWindowLayout.storageKey) ?? "")
        ?? .augma
      UserDefaults.standard.set(current.toggled.rawValue, forKey: NativeWindowLayout.storageKey)
    }
    let nativeCleanupEngine = NativeFileCleanupEngine()
    ExternalAXMCPServer.shared.cleanupEngine = nativeCleanupEngine
    ExternalAXMCPServer.shared.cleanupCapabilitiesProvider = {
      let homebrewEngine = HomebrewCleanupEngine()
      let dockerEngine = DockerBuildCacheClient()
      let pnpmEngine = DirectoryCacheToolClient.pnpm()
      let uvEngine = DirectoryCacheToolClient.uv()
      async let nativeCaps = nativeCleanupEngine.capabilities()
      async let brewCaps = homebrewEngine.capabilities()
      async let dockerCaps = dockerEngine.capabilities()
      async let pnpmCaps = pnpmEngine.capabilities()
      async let uvCaps = uvEngine.capabilities()
      let moleInstallation = try? await MoleToolClient().inspect()
      let czkawkaInstallation = try? await CzkawkaToolClient().inspect()
      let purgeInstallation = PurgeToolClient().inspect()
      return await [nativeCaps, brewCaps, dockerCaps, pnpmCaps, uvCaps] + [
        CleanupEngineCapabilities(
          id: "market.mole",
          name: "Mole CLI",
          installed: moleInstallation?.version != nil,
          version: moleInstallation?.version,
          supportedActions: [.reviewOnly],
          supportsReadOnlyScan: moleInstallation?.supported ?? false,
          supportsStructuredPreview: moleInstallation?.supported ?? false,
          supportsObjectExecution: false,
          supportsSourceExecution: false,
          restriction: moleInstallation?.supported == true ? nil : String(appLocalized: "只读磁盘占用分析，按需通过 Homebrew 安装")
        ),
        CleanupEngineCapabilities(
          id: "market.czkawka",
          name: "Czkawka CLI",
          installed: czkawkaInstallation?.version != nil,
          version: czkawkaInstallation?.version,
          supportedActions: [.reviewOnly],
          supportsReadOnlyScan: czkawkaInstallation?.supported ?? false,
          supportsStructuredPreview: czkawkaInstallation?.supported ?? false,
          supportsObjectExecution: false,
          supportsSourceExecution: false,
          restriction: czkawkaInstallation?.supported == true ? nil : String(appLocalized: "只读重复文件扫描，按需通过 Homebrew 安装")
        ),
        CleanupEngineCapabilities(
          id: "market.purge",
          name: "Purge App",
          installed: purgeInstallation.installed,
          version: purgeInstallation.version,
          supportedActions: [.reviewOnly],
          supportsReadOnlyScan: false,
          supportsStructuredPreview: false,
          supportsObjectExecution: false,
          supportsSourceExecution: false,
          restriction: String(appLocalized: "MIT 独立 GUI 应用，无 CLI/MCP 接口；仅探测与打开")
        ),
      ]
    }
    Task { await plugins.load() }
    AssistantMagpieConfiguration.shared.start()
    NSApp.setActivationPolicy(.regular)
    weChatVoiceShortcutMonitor.start(onPress: { [weak self] in self?.beginVoiceHold() },
                                    onRelease: { [weak self] in self?.endVoiceHold() })
    applicationDistrict.onOpen = { [weak self] id in
      guard let self, self.model.immersiveVisible, id != Bundle.main.bundleIdentifier else { return }
      self.immersiveOverlay.hide(restoreFocus: false)
    }
    dock.onOpen = { [weak self] id in
      guard let self, self.model.immersiveVisible, id != Bundle.main.bundleIdentifier else { return }
      self.immersiveOverlay.hide(restoreFocus: false)
    }
    projectWorkspaces.onOpenCompleted = { [weak self] id in
      self?.immersiveOverlay.hideAfterOpeningProject(id)
    }
    immersiveShortcut.start { [weak self] in self?.toggleImmersiveAssistant() }
    commands.navigate = { [weak self] module in
      guard let self else { return }
      if self.model.immersiveActive { self.immersiveOverlay.select(module) }
      else { self.openModule(module) }
    }
    commands.requestCleanup = { [weak self] text in self?.market.requestCleanup(text) ?? false }
    commands.operateSpace = { [weak self] action in
      guard let self else { return }
      if self.immersiveOverlay.performSpace(action) { return }
      self.sessions.perform(.space(action)) { self.openScene?("demo") }
    }
    TodoAttachmentPreviewer.shared.cleanupStaleDirectoriesOnLaunch()
    captures.todos.restore()
    if captures.todos.connected {
      Task {
        await captures.todos.sync()
        await captures.todos.refreshProfileIfNeeded()
      }
    }
    workspace.notifications.onOpen = { [weak self] in self?.openModule(.focus) }
    workspace.notifications.activate(installDelegate: false)
    notificationRouter.onFocusOpen = { [weak self] in self?.workspace.notifications.handleOpen() }
    notificationRouter.onTodoAction = { [weak self] taskID, accountUID, reminderISO, action in
      guard let self else { return }
      self.captures.todos.handleNotificationAction(
        taskID: taskID,
        accountUID: accountUID,
        reminderISO: reminderISO,
        action: action
      )
      if action == .open {
        NSApp.activate(ignoringOtherApps: true)
        self.captures.openDestination(.yunleTodo)
      }
    }
    notificationRouter.activate()
    todoObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.captures.todos.handleEnvironmentTimeChange()
        if self.captures.todos.connected {
          await self.captures.todos.syncIfStale()
        }
      }
    })
    todoObservers.append(NotificationCenter.default.addObserver(
      forName: .NSCalendarDayChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in self?.captures.todos.handleEnvironmentTimeChange() }
    })
    todoObservers.append(NotificationCenter.default.addObserver(
      forName: .NSSystemTimeZoneDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in self?.captures.todos.handleEnvironmentTimeChange() }
    })
    // The development launcher sends SIGTERM before rebuilding. Flush drafts on that path too.
    signal(SIGTERM, SIG_IGN)
    let terminationSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    terminationSignal.setEventHandler {
      // terminateLater enters a modal run loop. Start it outside the main dispatch
      // callback so the async save can resume on the main actor and reply.
      RunLoop.main.perform {
        MainActor.assumeIsolated { NSApp.terminate(nil) }
      }
    }
    terminationSignal.resume()
    self.terminationSignal = terminationSignal

    let panel = HudPanel(
      contentRect: NSRect(x: 0, y: 0, width: 470, height: 360),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.title = "Augma HUD"
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .normal
    panel.isFloatingPanel = false
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.managed]
    panel.contentView = NSHostingView(rootView: HudView(
      model: model,
      monitor: monitor,
      openMonitor: { [weak self] in self?.openModule(.monitor) },
      hideWindow: { [weak self] in self?.hideWindow() }
    ).modifier(NativeAccentTintModifier(preferences: preferences)).appLocalized())
    panel.center()
    self.panel = panel
    monitor.onHUDPinnedChanged = { [weak self] pinned in
      if pinned { self?.showWindow() }
      else { self?.hideWindow() }
    }
    if monitor.hudPinned { showWindow() }
    logger.notice("Demo launched; HUD available from menu bar")
  }

  func showWindow() {
    guard let panel else { return }
    model.windowVisible = true
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    refreshShadowAfterEntrance(of: panel)
    logger.notice("HUD shown")
  }

  func showQuickCapture() {
    if capturePanel == nil {
      let panel = HudPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 560),
                           styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
      panel.title = String(appLocalized: "快速记录")
      panel.titlebarAppearsTransparent = true
      panel.isReleasedWhenClosed = false
      panel.hidesOnDeactivate = false
      panel.level = .floating
      panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
      panel.contentView = NSHostingView(
        rootView: QuickCaptureUtilityView(store: workspace, commands: commands, companion: craftHubCompanion) { [weak panel] in panel?.close() }
          .modifier(NativeAccentTintModifier(preferences: preferences))
          .appLocalized(windowTitle: "快速记录")
      )
      panel.center()
      capturePanel = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    capturePanel?.makeKeyAndOrderFront(nil)
  }

  func hideWindow() {
    model.windowVisible = false
    panel?.orderOut(nil)
    logger.notice("HUD hidden; 3D scene disabled")
  }

  func toggleWindow() {
    model.windowVisible ? hideWindow() : showWindow()
  }

  func toggleClickThrough() {
    model.clickThrough.toggle()
    panel?.ignoresMouseEvents = model.clickThrough
  }

  func enterImmersive(_ scene: NativeDemoModel) {
    commands.cancelVoice()
    hideWindow()
    if model.immersiveActive { immersiveOverlay.show() }
    else { immersiveOverlay.start(session: scene) }
  }

  func toggleImmersiveAssistant() {
    if model.immersiveActive {
      immersiveOverlay.toggleVisibility()
    } else if let scene = sessions.current, scene.window != nil {
      enterImmersive(scene)
    } else if pendingImmersiveReveal {
      pendingImmersiveReveal = false
    } else {
      pendingImmersiveReveal = true
      openScene?("demo")
    }
  }

  func mainWindowReady(_ scene: NativeDemoModel) {
    guard pendingImmersiveReveal else { return }
    // Wait until SwiftUI has registered and attached the newly opened window.
    Task { @MainActor [weak self, weak scene] in
      await Task.yield()
      guard let self, let scene, scene.window?.isVisible == true, self.pendingImmersiveReveal else { return }
      self.pendingImmersiveReveal = false
      self.enterImmersive(scene)
    }
  }

  func exitImmersive() {
    pendingImmersiveReveal = false
    immersiveOverlay.stop()
  }

  func toggleImmersiveInteraction() {
    immersiveOverlay.toggleInteraction()
  }

  func selectImmersiveModule(_ module: DemoModule) {
    immersiveOverlay.select(module)
  }

  func openModule(_ module: DemoModule? = nil) {
    if model.immersiveActive { exitImmersive() }
    sessions.perform(.open(module)) { openScene?("demo") }
  }

  func showCommands(voice: Bool = false) {
    commandPalette.show(voice: voice, windowLevel: model.immersiveVisible ? .statusBar : .floating)
  }

  func startVoiceInput() {
    endVoiceHold()
    commands.cancelVoice()
    if VoiceInputProvider.current == .apple {
      commandPalette.show(voice: true, speechMode: .dictation,
                          windowLevel: model.immersiveVisible ? .statusBar : .floating)
    } else {
      startWeChatVoiceInput()
    }
  }

  private func beginVoiceHold() {
    guard heldVoiceProvider == nil else { return }
    let provider = VoiceInputProvider.current
    heldVoiceProvider = provider
    if provider == .apple {
      commands.cancelVoice()
      commandPalette.show(voice: true, speechMode: .dictation,
                          windowLevel: model.immersiveVisible ? .statusBar : .floating)
    } else {
      beginWeChatVoiceHold()
    }
  }

  private func endVoiceHold() {
    let provider = heldVoiceProvider
    heldVoiceProvider = nil
    if provider == .apple { commands.finishDictation() }
    endWeChatVoiceHold()
  }

  func startWeChatVoiceInput() {
    commands.cancelVoice()
    Task { @MainActor in
      do {
        try await weChatVoiceInput.start { self.showCommands() }
      } catch let failure as WeChatVoiceInput.Failure {
        let alert = NSAlert()
        alert.messageText = WeChatVoiceInput.title
        alert.informativeText = failure.message
        if failure == .accessibilityRequired {
          alert.addButton(withTitle: String(appLocalized: "打开辅助功能设置"))
          alert.addButton(withTitle: String(appLocalized: "取消"))
          if alert.runModal() == .alertFirstButtonReturn,
             let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
          }
        } else {
          alert.addButton(withTitle: String(appLocalized: "好"))
          alert.runModal()
        }
      } catch is CancellationError {
      } catch {
        logger.error("WeChat voice shortcut failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func beginWeChatVoiceHold() {
    commands.cancelVoice()
    weChatVoiceHoldTask?.cancel()
    weChatVoiceHoldTask = Task { @MainActor in
      do {
        try await weChatVoiceInput.beginHold { self.showCommands() }
      } catch is CancellationError {
      } catch let failure as WeChatVoiceInput.Failure {
        let alert = NSAlert()
        alert.messageText = WeChatVoiceInput.title
        alert.informativeText = failure.message
        alert.addButton(withTitle: String(appLocalized: "好"))
        alert.runModal()
      } catch {
        logger.error("WeChat hold shortcut failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func endWeChatVoiceHold() {
    weChatVoiceHoldTask?.cancel()
    weChatVoiceHoldTask = nil
    weChatVoiceInput.endHold()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard model.immersiveActive else { return true }
    immersiveOverlay.show()
    return false
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if monitor.cleanup.isCleaning || market.isMutating {
      let alert = NSAlert()
      alert.messageText = String(appLocalized: "安装或清理正在进行")
      alert.informativeText = String(appLocalized: "请等待本次操作结束后退出，以便核对操作结果。")
      alert.addButton(withTitle: String(appLocalized: "继续等待"))
      alert.runModal()
      return .terminateCancel
    }
    endVoiceHold()
    monitor.cleanup.cancel()
    market.cancel()
    commands.cancelVoice()
    Task {
      let notesSaved = await workspace.flush()
      let projectsSaved = projectWorkspaces.flush()
      let todosFlushed = captures.todos.flushDrafts()
      if applicationDistrict.saveError != nil { applicationDistrict.retrySave() }
      let saved = notesSaved && projectsSaved && todosFlushed && applicationDistrict.saveError == nil
      if saved {
        await menuBarShelf.shutdown()
        ExternalAXMCPServer.shared.stop()
        audio.shutdown()
        camera.shutdown()
        maps.cancelRequests()
        await NativeAssistantRuntime.shared.shutdownAndWait()
        sender.reply(toApplicationShouldTerminate: true)
      }
      else {
        if !projectsSaved {
          if model.immersiveActive { exitImmersive() }
          sessions.perform(.space(.scene(.projects))) { openScene?("demo") }
        } else if applicationDistrict.saveError != nil {
          if model.immersiveActive { exitImmersive() }
          sessions.perform(.space(.scene(.workspace))) { openScene?("demo") }
        } else { openModule(.notes) }
        let alert = NSAlert()
        alert.messageText = String(appLocalized: "更改尚未保存")
        alert.informativeText = !projectsSaved
          ? String(appLocalized: "项目配置尚未保存。请返回修正或重试；仍然退出会放弃尚未保存的编辑。")
          : applicationDistrict.saveError != nil
          ? String(appLocalized: "应用街区布局尚未保存。请返回重试；仍然退出会放弃本次布局修改。")
          : String(appLocalized: "请返回重试保存或导出记录。仍然退出会丢失尚未保存的更改。")
        alert.addButton(withTitle: String(appLocalized: "返回保存"))
        alert.addButton(withTitle: String(appLocalized: "仍然退出"))
        let shouldQuit = alert.runModal() == .alertSecondButtonReturn
        if shouldQuit {
          await menuBarShelf.shutdown()
          ExternalAXMCPServer.shared.stop()
        }
        sender.reply(toApplicationShouldTerminate: shouldQuit)
      }
    }
    return .terminateLater
  }

  func applicationDidHide(_ notification: Notification) {
    model.windowVisible = false
    immersiveOverlay.hide(restoreFocus: false)
  }

  func applicationWillTerminate(_ notification: Notification) {
    ExternalAXMCPServer.shared.stop()
    for observer in todoObservers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    todoObservers.removeAll()
    TodoAttachmentPreviewer.shared.cleanupCurrentSession()
    weChatVoiceShortcutMonitor.stop()
    endVoiceHold()
    market.cancel()
    immersiveShortcut.stop()
    applicationDistrict.shutdown()
    projectWorkspaces.shutdown()
  }

  func applicationDidUnhide(_ notification: Notification) {
    model.windowVisible = panel?.isVisible ?? false
  }

}
