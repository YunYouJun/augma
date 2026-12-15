import SwiftUI

struct WorkspaceDetailView: View {
  @ObservedObject var model: NativeDemoModel
  let store: WorkspaceStore
  let todoBridge: YunleTodoBridge
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let preferences: NativePreferencesStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  var openStandaloneTodos: () -> Void = {}
  var quickAddTodo: (String) -> Bool = { _ in false }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if !model.isImmersive {
      if model.selection == .plugin {
        AugmaPluginPanel(plugins: model.plugins, id: model.activePluginID, showLink: model.showPlugins)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .id(model.routeID)
      } else if model.selection == .camera {
        NativeCameraView(store: camera)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ZStack {
          pageContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(model.routeID)
            .transition(reduceMotion ? .identity : .opacity)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: AugmaMotion.duration), value: model.routeID)
      }
    }
  }

  @ViewBuilder
  private var pageContent: some View {
    switch model.selection {
    case .notes: QuickNotesView(store: store, commands: commands)
    case .todo: YunleTodoLauncherView(bridge: todoBridge, onQuickAdd: quickAddTodo)
    case .focus: FocusTimerView(store: store, commands: commands)
    case .actions: WorkspaceCommandView(commands: commands, store: store)
    case .monitor: SystemMonitorView(store: monitor, craftHub: model.space.projects.craftHub)
    case .market: ApplicationMarketView(store: model.market, dock: model.dock, plugins: model.plugins, select: {
      model.selection = $0; preferences.value.showHud = true
    }, openPlugin: model.openPlugin)
    case .library: ApplicationLibraryPage(store: model.market.library, dock: model.dock)
    case .weather: NativeLiveWeatherView(store: weather)
    case .audio: NativeAudioView(store: audio)
    case .navigation: NativeMapView(store: maps)
    case .space: NativeSpaceView(store: model.space, preferences: preferences)
    case .settings: NativeScenePreferencesView(store: preferences)
    case .notifications: NativeNotificationsView(store: model.notifications)
    case .commands: NativeCommandView(store: model.assistant, commands: commands)
    case .device: NativeDeviceView(store: model.device, space: model.space, camera: camera, preferences: preferences)
    case .browser: NativeBrowserView(store: model.browser)
    case .plugin, .camera, nil: ContentUnavailableView("选择应用", systemImage: "square.grid.2x2")
    }
  }
}
