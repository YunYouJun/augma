import SwiftUI

struct WorkspaceDetailView: View {
  @ObservedObject var model: NativeDemoModel
  let store: WorkspaceStore
  let todos: YunleTodoStore
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let preferences: NativePreferencesStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  var openStandaloneTodos: () -> Void = {}

  var body: some View {
    ZStack {
      if !model.isImmersive {
        switch model.selection {
        case .notes: QuickNotesView(store: store, commands: commands)
        case .todo: YunleTodoView(store: todos, presentation: .embeddedMain, onOpenStandalone: openStandaloneTodos)
        case .focus: FocusTimerView(store: store, commands: commands)
        case .actions: WorkspaceCommandView(commands: commands, store: store)
        case .monitor: SystemMonitorView(store: monitor, craftHub: model.space.projects.craftHub)
        case .market: ApplicationMarketView(store: model.market, dock: model.dock, plugins: model.plugins, select: {
          model.selection = $0; preferences.value.showHud = true
        }, openPlugin: model.openPlugin)
        case .plugin: AugmaPluginPanel(plugins: model.plugins, id: model.activePluginID, showLink: model.showPlugins)
        case .library: ApplicationLibraryPage(store: model.market.library, dock: model.dock)
        case .weather: NativeLiveWeatherView(store: weather)
        case .audio: NativeAudioView(store: audio)
        case .navigation: NativeMapView(store: maps)
        case .camera: NativeCameraView(store: camera)
        case .space: NativeSpaceView(store: model.space, preferences: preferences)
        case .settings: NativeScenePreferencesView(store: preferences)
        case .notifications: NativeNotificationsView(store: model.notifications)
        case .commands: NativeCommandView(store: model.assistant, commands: commands)
        case .device: NativeDeviceView(store: model.device, space: model.space, camera: camera, preferences: preferences)
        case .browser: NativeBrowserView(store: model.browser)
        case nil: ContentUnavailableView("选择应用", systemImage: "square.grid.2x2")
        }
      }
    }
  }
}
