import AppKit
import SwiftUI

struct ImmersiveCanvasView: View {
  @ObservedObject var session: NativeDemoModel
  @ObservedObject var preferences: NativePreferencesStore
  @ObservedObject var menuBarShelf: MenuBarShelfStore
  let workspace: WorkspaceStore
  let todos: YunleTodoStore
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  let playsLinkStart: Bool
  let openStandaloneTodos: () -> Void
  let onInteractiveRegionsChanged: ([CGRect]) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var panelVisible: Bool { session.selection != nil && preferences.value.showHud }

  var body: some View {
    GeometryReader { geometry in
      let available = ImmersiveLayout.content(in: geometry.size, menuBarShelfVisible: menuBarShelf.isPresentedInImmersive,
                                              clockVisible: preferences.showsClock,
                                              dockBottomInset: preferences.dockBottomInset)
      let wide = geometry.size.width >= 900
      let spaceCanvas = !preferences.value.showHud ? available
        : wide ? CGRect(x: 440, y: available.minY, width: max(200, geometry.size.width - 460), height: min(660, available.height))
        : CGRect(x: 20, y: available.minY, width: available.width, height: min(300, available.height * 0.45))
      let todoWidth = min(available.width, max(440, available.width * 0.44))
      let todoHeight = min(available.height, max(660, available.height * 0.85))
      let panel = session.selection == .browser ? available : session.selection == .space && !wide
        ? CGRect(x: 20, y: spaceCanvas.maxY + 16, width: available.width, height: max(0, available.maxY - spaceCanvas.maxY - 16))
        : CGRect(x: 20, y: available.minY,
                 width: session.selection == .todo ? todoWidth : min(session.selection == .audio ? 520 : 400, available.width),
                 height: session.selection == .todo ? todoHeight : min(session.selection == .audio ? 760 : 660, available.height))
      ZStack(alignment: .topLeading) {
        ZStack(alignment: .topLeading) {
          if session.selection == .space {
            NativeSpaceCanvas(store: session.space, preferences: preferences)
              .frame(width: spaceCanvas.width, height: spaceCanvas.height)
              .background(.regularMaterial)
              .clipShape(RoundedRectangle(cornerRadius: 16))
              .offset(x: spaceCanvas.minX, y: spaceCanvas.minY)
              .shadow(radius: 12)
              .transition(reduceMotion ? .identity : .opacity)
          }
        }
        .animation(reduceMotion || session.selection != .space ? nil : .easeOut(duration: AugmaMotion.duration),
                   value: session.selection == .space)

        ZStack(alignment: .topLeading) {
          if panelVisible {
            VStack(spacing: 0) {
              HStack {
                Label(session.pageTitle, systemImage: session.selection?.symbol ?? "square.grid.2x2")
                  .font(.headline)
                  .id(session.routeID)
                  .transition(reduceMotion ? .identity : .opacity)
                Spacer()
                Button("关闭面板", systemImage: "xmark") { session.selection = nil }
                  .labelStyle(.iconOnly).buttonStyle(.borderless)
              }
              .animation(reduceMotion ? nil : .easeOut(duration: AugmaMotion.duration), value: session.routeID)
              .padding(14)
              Divider()
              ImmersiveNativePanel(session: session, preferences: preferences, workspace: workspace, todos: todos, commands: commands,
                                   monitor: monitor, weather: weather, audio: audio, maps: maps, camera: camera,
                                   openStandaloneTodos: openStandaloneTodos)
                .scrollContentBackground(.hidden)
            }
            .background { ActiveBackdropView().opacity(preferences.value.opacity / 100) }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .frame(width: panel.width, height: panel.height)
            .offset(x: panel.minX, y: panel.minY)
            .shadow(radius: 12)
            .transition(reduceMotion ? .identity : .opacity)
          }
        }
        .animation(reduceMotion || !panelVisible ? nil : .easeOut(duration: AugmaMotion.duration),
                   value: panelVisible)

        if playsLinkStart {
          LinkStartOverlay().frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .onAppear { reportRegions(panel, spaceCanvas) }
      .onChange(of: session.selection) { _, _ in reportRegions(panel, spaceCanvas) }
      .onChange(of: preferences.value.showHud) { _, _ in reportRegions(panel, spaceCanvas) }
      .onChange(of: preferences.showsClock) { _, _ in reportRegions(panel, spaceCanvas) }
      .onChange(of: preferences.dockBottomInset) { _, _ in reportRegions(panel, spaceCanvas) }
      .onChange(of: geometry.size) { _, _ in reportRegions(panel, spaceCanvas) }
      .onChange(of: menuBarShelf.isPresentedInImmersive) { _, _ in reportRegions(panel, spaceCanvas) }
    }
    .background(Color.clear)
    .focusedSceneValue(\.nativeDemo, session)
  }

  private func reportRegions(_ panel: CGRect, _ spaceCanvas: CGRect) {
    onInteractiveRegionsChanged((session.selection == .space ? [spaceCanvas] : []) + (panelVisible ? [panel] : []))
  }
}

private struct ImmersiveNativePanel: View {
  @ObservedObject var session: NativeDemoModel
  let preferences: NativePreferencesStore
  let workspace: WorkspaceStore
  let todos: YunleTodoStore
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  let openStandaloneTodos: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if session.selection == .plugin {
      AugmaPluginPanel(plugins: session.plugins, id: session.activePluginID, showLink: session.showPlugins)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(session.routeID)
    } else if session.selection == .camera {
      NativeCameraView(store: camera)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ZStack {
        panelContent
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .id(session.routeID)
          .transition(reduceMotion ? .identity : .opacity)
      }
      .animation(reduceMotion ? nil : .easeOut(duration: AugmaMotion.duration), value: session.routeID)
    }
  }

  @ViewBuilder
  private var panelContent: some View {
    switch session.selection {
    case .notes: QuickNotesView(store: workspace, commands: commands)
    case .todo: TodoCompactPanelView(store: todos, onOpenStandalone: openStandaloneTodos)
    case .focus: FocusTimerView(store: workspace, commands: commands)
    case .actions: WorkspaceCommandView(commands: commands, store: workspace, compact: true)
    case .monitor: SystemMonitorView(store: monitor, craftHub: session.space.projects.craftHub)
    case .market: ApplicationMarketView(store: session.market, dock: session.dock, plugins: session.plugins, select: {
      session.selection = $0; preferences.value.showHud = true
    }, openPlugin: session.openPlugin)
    case .library: ApplicationLibraryPage(store: session.market.library, dock: session.dock)
    case .weather: NativeLiveWeatherView(store: weather)
    case .audio: NativeAudioView(store: audio)
    case .navigation: NativeMapView(store: maps)
    case .space: NativeSpaceControlsView(store: session.space, preferences: preferences)
    case .settings: NativeScenePreferencesView(store: preferences)
    case .notifications: NativeNotificationsView(store: session.notifications)
    case .commands: NativeCommandView(store: session.assistant, commands: commands)
    case .device: NativeDeviceView(store: session.device, space: session.space, camera: camera, preferences: preferences)
    case .browser: NativeBrowserView(store: session.browser, presentation: .immersive)
    case .plugin, .camera, nil: EmptyView()
    }
  }
}

/// A 700 ms entrance for the first presentation in this app run; skipped for reduced motion.
private struct LinkStartOverlay: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var line: CGFloat = 0
  @State private var ripple: CGFloat = 0
  @State private var visible = true

  var body: some View {
    if visible && !reduceMotion {
      GeometryReader { geometry in
        let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
        ZStack {
          LinearGradient(colors: [.clear, .white.opacity(0.9), Color.augmaHighlight, .white.opacity(0.9), .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: geometry.size.width * line, height: 2)
            .shadow(color: Color.augmaHighlight.opacity(0.8), radius: 8)
            .position(center)
          ForEach(0..<3) { index in
            let spread = max(0, ripple - CGFloat(index) * 0.18)
            Circle()
              .stroke(index == 0 ? Color.augmaHighlight : Color.white, lineWidth: index == 0 ? 2 : 1)
              .frame(width: 80 + spread * 560, height: 80 + spread * 560)
              .opacity(Double(max(0, 1 - spread)) * (ripple > 0 ? 0.9 : 0))
              .position(center)
          }
          AugmaRing(size: 120)
            .opacity(ripple > 0 && ripple < 1 ? 1 : 0)
            .scaleEffect(0.85 + ripple * 0.3)
            .position(center)
        }
        .shadow(color: .black.opacity(0.35), radius: 3)
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .task {
        withAnimation(.easeOut(duration: 0.18)) { line = 1 }
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        withAnimation(.easeOut(duration: 0.52)) { ripple = 1.4 }
        withAnimation(.easeIn(duration: 0.22).delay(0.18)) { line = 0 }
        do { try await Task.sleep(for: .milliseconds(520)) } catch { return }
        visible = false
      }
    }
  }
}

private struct ActiveBackdropView: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .hudWindow
    view.blendingMode = .behindWindow
    view.state = .active
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {
    view.state = .active
  }
}
