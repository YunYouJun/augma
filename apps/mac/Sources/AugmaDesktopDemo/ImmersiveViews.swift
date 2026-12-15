import AppKit
import SwiftUI

private struct PanelDragState: Equatable {
  let routeID: NativeDemoModel.RouteID
  let startPlacement: ImmersivePanelPlacement
  let pointerOffset: CGSize
  var liveFrame: CGRect
  var activeSnapZone: ImmersivePanelSnapZone?
  var alignedCenterX: Bool
  var alignedCenterY: Bool
}

private struct PanelResizeState: Equatable {
  let routeID: NativeDemoModel.RouteID
  let startFrame: CGRect
  let startPlacement: ImmersivePanelPlacement
  let anchorTrailingEdge: Bool
  var liveFrame: CGRect
}

struct ImmersiveCanvasView: View {
  @ObservedObject var session: NativeDemoModel
  @ObservedObject var preferences: NativePreferencesStore
  @ObservedObject var menuBarShelf: MenuBarShelfStore
  @ObservedObject var panelLayouts: ImmersivePanelLayoutStore
  let workspace: WorkspaceStore
  let todoBridge: YunleTodoBridge
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  let playsLinkStart: Bool
  let openStandaloneTodos: () -> Void
  let quickAddTodo: (String) -> Bool
  let onInteractiveRegionsChanged: ([CGRect]) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dragState: PanelDragState?
  @State private var resizeState: PanelResizeState?

  private var panelVisible: Bool { session.selection != nil && preferences.value.showHud }

  var body: some View {
    GeometryReader { geometry in
      let available = ImmersiveLayout.content(in: geometry.size, menuBarShelfVisible: menuBarShelf.isPresentedInImmersive,
                                              clockVisible: preferences.showsClock,
                                              dockBottomInset: preferences.dockBottomInset)
      let currentModule = session.selection
      let placement = currentModule.map { panelLayouts.placement(for: $0, pluginID: session.activePluginID) }
        ?? .snapped(.leftDock)
      let spaceLayout: (panel: CGRect, canvas: CGRect) = currentModule == .space
        ? ImmersivePanelGeometry.spaceFrames(placement: placement, showHud: preferences.value.showHud, in: available)
        : (.zero, .zero)
      let basePanel: CGRect = if currentModule == .space {
        spaceLayout.panel
      } else if let currentModule {
        ImmersivePanelGeometry.frame(for: placement, module: currentModule, in: available)
      } else {
        .zero
      }
      let spaceCanvas = spaceLayout.canvas
      let activeDrag = dragState?.routeID == session.routeID ? dragState : nil
      let activeResize = resizeState?.routeID == session.routeID ? resizeState : nil
      let displayedPanel = activeDrag?.liveFrame ?? activeResize?.liveFrame ?? basePanel
      let isDragging = activeDrag != nil
      let isResizing = activeResize != nil
      let snapPreviewRect: CGRect = if let currentModule, let zone = activeDrag?.activeSnapZone {
        ImmersivePanelGeometry.frame(for: zone, module: currentModule,
                                     customWidth: placement.customWidth.map { CGFloat($0) }, in: available)
      } else {
        .zero
      }
      let anchorTrailingResize = placement.mode == .snapped && (placement.zone == .rightDock || placement.zone == .rightHalf)
      let resizeHandleVisible = !(placement.mode == .snapped && placement.zone == .full) && !isDragging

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
        .animation(reduceMotion || isDragging || isResizing ? nil : .spring(response: 0.26, dampingFraction: 0.86),
                   value: spaceCanvas)
        .animation(reduceMotion || isDragging || isResizing ? nil : .easeInOut(duration: MenuBarShelfLayout.clockTransitionDuration),
                   value: available)

        ImmersiveAlignmentGuidesOverlay(
          available: available,
          alignedCenterX: activeDrag?.alignedCenterX ?? false,
          alignedCenterY: activeDrag?.alignedCenterY ?? false
        )

        ImmersiveSnapPreviewOverlay(zone: activeDrag?.activeSnapZone, targetRect: snapPreviewRect)

        ZStack(alignment: .topLeading) {
          if panelVisible, let currentModule {
            VStack(spacing: 0) {
              HStack(spacing: 6) {
                HStack(spacing: 8) {
                  Label(session.pageTitle, systemImage: currentModule.symbol)
                    .font(.headline)
                    .id(session.routeID)
                    .transition(reduceMotion ? .identity : .opacity)
                  Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                .help("拖拽标题栏可移动，双击切换铺满")
                .onTapGesture(count: 2) {
                  panelLayouts.toggleFull(for: currentModule, pluginID: session.activePluginID)
                }
                .gesture(panelDragGesture(module: currentModule, placement: placement,
                                          currentPanel: displayedPanel, available: available))
                .pointerStyle(isDragging ? .grabActive : .grabIdle)

                ImmersivePanelLayoutMenu(
                  placement: placement,
                  hasCustomPlacement: panelLayouts.hasCustomPlacement(for: currentModule, pluginID: session.activePluginID),
                  hasAnyCustomPlacement: !panelLayouts.placements.isEmpty,
                  onSnap: { zone in
                    panelLayouts.snap(zone, for: currentModule, pluginID: session.activePluginID)
                  },
                  onResetCurrent: {
                    panelLayouts.reset(for: currentModule, pluginID: session.activePluginID)
                  },
                  onResetAll: {
                    panelLayouts.resetAll()
                  }
                )

                Button("关闭面板", systemImage: "xmark") { session.selection = nil }
                  .labelStyle(.iconOnly).buttonStyle(.borderless)
              }
              .animation(reduceMotion ? nil : .easeOut(duration: AugmaMotion.duration), value: session.routeID)
              .padding(.horizontal, 14)
              .padding(.vertical, 12)
              .overlay(alignment: .top) {
                Capsule()
                  .fill(.secondary.opacity(0.28))
                  .frame(width: 36, height: 4)
                  .padding(.top, 5)
                  .allowsHitTesting(false)
              }

              Divider()

              ImmersiveNativePanel(session: session, preferences: preferences, workspace: workspace, todoBridge: todoBridge, commands: commands,
                                   monitor: monitor, weather: weather, audio: audio, maps: maps, camera: camera,
                                   openStandaloneTodos: openStandaloneTodos, quickAddTodo: quickAddTodo)
                .scrollContentBackground(.hidden)
            }
            .background { ActiveBackdropView().opacity(preferences.value.opacity / 100) }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay {
              RoundedRectangle(cornerRadius: 16)
                .strokeBorder(isDragging ? Color.augmaCyan.opacity(0.65) : Color.primary.opacity(0.08),
                              lineWidth: isDragging ? 1.5 : 0.5)
                .allowsHitTesting(false)
            }
            .overlay(alignment: anchorTrailingResize ? .bottomLeading : .bottomTrailing) {
              if resizeHandleVisible {
                ImmersivePanelResizeGrip(leadingCorner: anchorTrailingResize)
                  .gesture(panelResizeGesture(
                    module: currentModule,
                    placement: placement,
                    currentPanel: displayedPanel,
                    anchorTrailingEdge: anchorTrailingResize,
                    available: available
                  ))
              }
            }
            .frame(width: displayedPanel.width, height: displayedPanel.height)
            .offset(x: displayedPanel.minX, y: displayedPanel.minY)
            .shadow(color: .black.opacity(isDragging ? 0.34 : 0.22), radius: isDragging ? 20 : 12, y: isDragging ? 6 : 2)
            .transition(reduceMotion ? .identity : .opacity)
          }
        }
        .animation(reduceMotion || !panelVisible ? nil : .easeOut(duration: AugmaMotion.duration),
                   value: panelVisible)
        .animation(reduceMotion || isDragging || isResizing ? nil : .spring(response: 0.26, dampingFraction: 0.86),
                   value: placement)
        .animation(reduceMotion || isDragging || isResizing ? nil : .easeInOut(duration: MenuBarShelfLayout.clockTransitionDuration),
                   value: available)

        ImmersiveSnapBarOverlay(
          layout: ImmersivePanelGeometry.snapBarLayout(in: available),
          activeZone: activeDrag?.activeSnapZone,
          visible: isDragging
        )

        if playsLinkStart {
          LinkStartOverlay().frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .coordinateSpace(name: "immersive-canvas")
      .onAppear { reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: session.routeID) { _, _ in
        dragState = nil
        resizeState = nil
      }
      .onChange(of: session.selection) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: preferences.value.showHud) { _, _ in
        dragState = nil
        resizeState = nil
        reportRegions(displayedPanel, spaceCanvas)
      }
      .onChange(of: preferences.showsClock) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: preferences.dockBottomInset) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: geometry.size) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: menuBarShelf.isPresentedInImmersive) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: displayedPanel) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
      .onChange(of: spaceCanvas) { _, _ in reportRegions(displayedPanel, spaceCanvas) }
    }
    .background(Color.clear)
    .focusedSceneValue(\.nativeDemo, session)
  }

  private func panelDragGesture(module: DemoModule, placement: ImmersivePanelPlacement,
                                currentPanel: CGRect, available: CGRect) -> some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .named("immersive-canvas"))
      .onChanged { value in
        if dragState == nil || dragState?.routeID != session.routeID {
          resizeState = nil
          let tearOff = ImmersivePanelGeometry.dragStartFrame(
            currentFrame: currentPanel,
            placement: placement,
            pointer: value.startLocation,
            module: module,
            in: available
          )
          let offset = CGSize(
            width: value.startLocation.x - tearOff.minX,
            height: value.startLocation.y - tearOff.minY
          )
          dragState = PanelDragState(
            routeID: session.routeID,
            startPlacement: placement,
            pointerOffset: offset,
            liveFrame: tearOff,
            activeSnapZone: nil,
            alignedCenterX: false,
            alignedCenterY: false
          )
        }
        guard var state = dragState, state.routeID == session.routeID else { return }
        let rawOrigin = CGPoint(
          x: value.location.x - state.pointerOffset.width,
          y: value.location.y - state.pointerOffset.height
        )
        let rawFrame = CGRect(origin: rawOrigin, size: state.liveFrame.size)
        let snapZone = ImmersivePanelGeometry.detectSnapZone(pointer: value.location, in: available)
        let aligned = ImmersivePanelGeometry.clampedAndAlignedFloatingFrame(rawFrame, in: available)

        if let snapZone, snapZone != state.activeSnapZone {
          NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        } else if snapZone == nil,
                  (aligned.alignedCenterX && !state.alignedCenterX) || (aligned.alignedCenterY && !state.alignedCenterY) {
          NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }

        state.liveFrame = aligned.frame
        state.activeSnapZone = snapZone
        state.alignedCenterX = snapZone == nil && aligned.alignedCenterX
        state.alignedCenterY = snapZone == nil && aligned.alignedCenterY
        dragState = state
      }
      .onEnded { _ in
        guard let state = dragState, state.routeID == session.routeID else {
          dragState = nil
          return
        }
        dragState = nil
        if let zone = state.activeSnapZone {
          panelLayouts.snap(zone, for: module, pluginID: session.activePluginID)
        } else {
          let customSize: CGSize?
          if state.startPlacement.mode == .floating,
             state.startPlacement.customWidth != nil || state.startPlacement.customHeight != nil {
            customSize = state.liveFrame.size
          } else {
            customSize = nil
          }
          panelLayouts.setFloating(frame: state.liveFrame, customSize: customSize, in: available,
                                   for: module, pluginID: session.activePluginID)
        }
      }
  }

  private func panelResizeGesture(module: DemoModule, placement: ImmersivePanelPlacement,
                                  currentPanel: CGRect, anchorTrailingEdge: Bool, available: CGRect) -> some Gesture {
    DragGesture(minimumDistance: 2, coordinateSpace: .named("immersive-canvas"))
      .onChanged { value in
        if resizeState == nil || resizeState?.routeID != session.routeID {
          dragState = nil
          resizeState = PanelResizeState(
            routeID: session.routeID,
            startFrame: currentPanel,
            startPlacement: placement,
            anchorTrailingEdge: anchorTrailingEdge,
            liveFrame: currentPanel
          )
        }
        guard var state = resizeState, state.routeID == session.routeID else { return }
        state.liveFrame = ImmersivePanelGeometry.resizedFrame(
          startFrame: state.startFrame,
          translation: value.translation,
          anchorTrailingEdge: state.anchorTrailingEdge,
          placement: state.startPlacement,
          in: available
        )
        resizeState = state
      }
      .onEnded { value in
        guard let state = resizeState, state.routeID == session.routeID else {
          resizeState = nil
          return
        }
        let finalFrame = ImmersivePanelGeometry.resizedFrame(
          startFrame: state.startFrame,
          translation: value.translation,
          anchorTrailingEdge: state.anchorTrailingEdge,
          placement: state.startPlacement,
          in: available
        )
        resizeState = nil
        panelLayouts.resize(to: finalFrame, in: available, for: module, pluginID: session.activePluginID)
      }
  }

  private func reportRegions(_ panel: CGRect, _ spaceCanvas: CGRect) {
    onInteractiveRegionsChanged((session.selection == .space ? [spaceCanvas] : []) + (panelVisible ? [panel] : []))
  }
}

private struct ImmersiveNativePanel: View {
  @ObservedObject var session: NativeDemoModel
  let preferences: NativePreferencesStore
  let workspace: WorkspaceStore
  let todoBridge: YunleTodoBridge
  let commands: WorkspaceCommands
  let monitor: SystemMonitorStore
  let weather: WeatherStore
  let audio: NativeAudioStore
  let maps: NativeMapStore
  let camera: NativeCameraStore
  let openStandaloneTodos: () -> Void
  let quickAddTodo: (String) -> Bool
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
    case .todo: YunleTodoLauncherView(bridge: todoBridge, onQuickAdd: quickAddTodo)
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
