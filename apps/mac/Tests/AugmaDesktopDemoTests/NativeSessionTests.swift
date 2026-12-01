import AppKit
import Combine
import SwiftUI
import WebKit
import XCTest
@testable import AugmaDesktopDemo

@MainActor
final class NativeSessionTests: XCTestCase {
  func testAllInternalPanelsAndEmptyBrowserKeepWebKitUnallocated() {
    withModel { model in
      for module in DemoModule.allCases {
        model.selection = module
        model.setImmersive(true)
        model.setImmersive(false)
        XCTAssertNil(model.browser.webView, module.rawValue)
      }
    }
  }

  func testNotificationsDeviceAndAssistantDraftSurvivePresentationChanges() {
    withModel { model in
      model.notifications.post(title: "Event", detail: "Detail")
      model.assistant.draft = "打开地图"
      model.device.sleep()
      let ids = model.notifications.notices.map(\.id)
      for immersive in [true, false, true, false] {
        model.setImmersive(immersive)
        XCTAssertEqual(model.notifications.notices.map(\.id), ids)
        XCTAssertEqual(model.device.connection, .sleeping)
        XCTAssertEqual(model.assistant.draft, "打开地图")
      }
      model.notifications.clear()
      model.setImmersive(true)
      XCTAssertTrue(model.notifications.notices.isEmpty)
    }
  }

  func testAssistantNavigationStaysInImmersionAndKeepsReplyWithoutStartingCameraOrBrowser() {
    withModel { model in
      model.setImmersive(true)
      model.selection = .commands
      model.assistant.submit("打开网页")
      XCTAssertEqual(model.selection, .browser)
      XCTAssertTrue(model.isImmersive)
      XCTAssertFalse(model.assistant.reply.isEmpty)
      XCTAssertNil(model.browser.webView)
      model.selection = .commands
      model.assistant.submit("打开摄像头")
      XCTAssertEqual(model.selection, .camera)
      XCTAssertTrue(model.isImmersive)
      XCTAssertFalse(model.assistant.reply.isEmpty)
      model.selection = .commands
      model.assistant.submit("不要打开网页")
      XCTAssertEqual(model.selection, .commands)
      XCTAssertNil(model.browser.webView)
    }
  }

  func testNativeSpaceEventsAreDeliveredOnceWithoutWholeWindowInvalidation() {
    var time = 0.0
    let space = NativeSpaceStore(uptime: { time }, autoTick: false, observeLifecycle: false)
    withModel(space: space) { model in
      model.performSpaceAction(.scan)
      var invalidations = 0
      let observer = model.objectWillChange.sink { invalidations += 1 }
      time = 1
      space.refreshScan()
      XCTAssertTrue(model.notifications.notices.isEmpty)
      time = 2
      space.refreshScan()
      space.refreshScan()
      XCTAssertEqual(model.notifications.notices.count, 1)
      space.togglePin()
      XCTAssertEqual(model.notifications.notices.count, 2)
      XCTAssertEqual(invalidations, 0, "Progress and notifications are subscribed by leaf views")
      withExtendedLifetime(observer) {}
    }
  }

  func testDeviceStandbyCancelsWindowSpatialWorkAndCloseCannotRestartIt() {
    withModel { model in
      model.space.scan()
      model.space.startRoute()
      model.device.disconnect()
      XCTAssertFalse(model.space.scanning)
      XCTAssertNil(model.space.routeStep)
      model.closeScene()
      model.performSpaceAction(.scan)
      model.device.connect()
      model.assistant.submit("打开网页")
      XCTAssertFalse(model.space.scanning)
      XCTAssertEqual(model.device.connection, .disconnected)
      XCTAssertNotEqual(model.selection, .browser)
      XCTAssertNil(model.browser.webView)
    }
  }

  func testWindowSessionStateIsIndependent() {
    withModel { first in
      withModel { second in
        first.notifications.post(title: "First", detail: "")
        first.device.sleep()
        first.assistant.draft = "Only first"
        first.browser.addressInput = "example.com"
        XCTAssertTrue(second.notifications.notices.isEmpty)
        XCTAssertTrue(second.device.online)
        XCTAssertTrue(second.assistant.draft.isEmpty)
        XCTAssertTrue(second.browser.addressInput.isEmpty)
      }
    }
  }

  func testRouteIDTracksSelectionAndActivePlugin() async throws {
    let fixture = try AugmaPluginFixture(); defer { fixture.remove() }
    let suite = "augma-route-id-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let dock = NativeDockStore(defaults: defaults)
    let plugins = AugmaPluginStore(repository: AugmaPluginRepository(root: fixture.installed), dock: dock)
    let model = NativeDemoModel(
      preferences: NativePreferencesStore(defaults: defaults, preferredLocalizations: ["zh-Hans"]),
      space: NativeSpaceStore(autoTick: false, observeLifecycle: false),
      dock: dock,
      plugins: plugins
    )
    defer { model.closeScene() }

    XCTAssertEqual(model.routeID, NativeDemoModel.RouteID(selection: .notes, pluginID: nil))
    model.selection = .weather
    XCTAssertEqual(model.routeID, NativeDemoModel.RouteID(selection: .weather, pluginID: nil))

    await plugins.load()
    await plugins.install(from: fixture.source)
    await plugins.setEnabled(fixture.id, enabled: true)
    let secondSource = fixture.root.appending(path: "Second.augmaplugin")
    try FileManager.default.copyItem(at: fixture.source, to: secondSource)
    let secondID = "org.example.second"
    try JSONSerialization.data(withJSONObject: fixture.manifest.merging(["id": secondID, "name": "Second"]) { _, new in new })
      .write(to: secondSource.appending(path: "augma-plugin.json"))
    await plugins.install(from: secondSource)
    await plugins.setEnabled(secondID, enabled: true)

    model.openPlugin(fixture.id)
    let firstPluginRoute = model.routeID
    XCTAssertEqual(firstPluginRoute, NativeDemoModel.RouteID(selection: .plugin, pluginID: fixture.id))

    model.openPlugin(secondID)
    XCTAssertEqual(model.routeID, NativeDemoModel.RouteID(selection: .plugin, pluginID: secondID))
    XCTAssertNotEqual(firstPluginRoute, model.routeID)

    model.selection = .audio
    XCTAssertEqual(model.routeID, NativeDemoModel.RouteID(selection: .audio, pluginID: nil))
  }

  func testHostedRapidPluginSwitchDismantlesOutgoingWebViewImmediately() async throws {
    let fixture = try AugmaPluginFixture(); defer { fixture.remove() }
    let suite = "augma-hosted-plugin-switch-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let dock = NativeDockStore(defaults: defaults)
    let plugins = AugmaPluginStore(repository: AugmaPluginRepository(root: fixture.installed), dock: dock)
    let preferences = NativePreferencesStore(defaults: defaults, preferredLocalizations: ["zh-Hans"])
    let model = NativeDemoModel(
      preferences: preferences,
      space: NativeSpaceStore(autoTick: false, observeLifecycle: false),
      dock: dock,
      plugins: plugins
    )
    defer { model.closeScene() }

    await plugins.load()
    await plugins.install(from: fixture.source)
    await plugins.setEnabled(fixture.id, enabled: true)
    let secondSource = fixture.root.appending(path: "Second.augmaplugin")
    try FileManager.default.copyItem(at: fixture.source, to: secondSource)
    let secondID = "org.example.second"
    try JSONSerialization.data(withJSONObject: fixture.manifest.merging(["id": secondID, "name": "Second"]) { _, new in new })
      .write(to: secondSource.appending(path: "augma-plugin.json"))
    await plugins.install(from: secondSource)
    await plugins.setEnabled(secondID, enabled: true)

    let workspace = WorkspaceStore(url: fixture.root.appending(path: "workspace.json"), observeLifecycle: false)
    let commands = WorkspaceCommands(store: workspace)
    let todos = YunleTodoStore(defaults: defaults, reminders: TodoReminderScheduler(enabled: false))
    let monitor = SystemMonitorStore(defaults: defaults, observeLifecycle: false)
    let weather = WeatherStore(defaults: defaults)
    let audio = NativeAudioStore(observeLifecycle: false)
    let maps = NativeMapStore()
    let camera = NativeCameraStore(observeLifecycle: false)
    defer { camera.shutdown() }

    let detail = WorkspaceDetailView(
      model: model, store: workspace, todos: todos, commands: commands, monitor: monitor,
      weather: weather, preferences: preferences, audio: audio, maps: maps, camera: camera
    )
    let host = NSHostingView(rootView: detail.frame(width: 720, height: 520))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil); window.contentView = nil }

    model.openPlugin(fixture.id)
    pumpHost(host)
    let firstWebViews = webViews(in: host)
    XCTAssertEqual(firstWebViews.count, 1)
    let firstWebView = try XCTUnwrap(firstWebViews.first)
    XCTAssertNotNil(firstWebView.superview)

    model.openPlugin(secondID)
    pumpHost(host)
    XCTAssertNil(firstWebView.superview)
    XCTAssertNil(firstWebView.navigationDelegate)
    let secondWebViews = webViews(in: host)
    XCTAssertEqual(secondWebViews.count, 1)
    let secondWebView = try XCTUnwrap(secondWebViews.first)
    XCTAssertFalse(secondWebView === firstWebView)

    model.selection = .notes
    pumpHost(host)
    XCTAssertNil(secondWebView.superview)
    XCTAssertNil(secondWebView.navigationDelegate)
    XCTAssertTrue(webViews(in: host).isEmpty)
  }

  func testHostedDockKeepsShortcutsUnselectedOnEmptySelectionAndHandlesConstrainedDragCancellation() throws {
    let suite = "augma-hosted-dock-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let dock = NativeDockStore(defaults: defaults)
    let preferences = NativePreferencesStore(defaults: defaults, preferredLocalizations: ["zh-Hans"])
    preferences.value.showHud = true
    let model = NativeDemoModel(
      preferences: preferences,
      space: NativeSpaceStore(autoTick: false, observeLifecycle: false),
      dock: dock
    )
    defer { model.closeScene() }
    let camera = NativeCameraStore(observeLifecycle: false)
    defer { camera.shutdown() }
    let todos = YunleTodoStore(defaults: defaults, reminders: TodoReminderScheduler(enabled: false))

    model.selection = nil
    let dockView = ImmersiveDockView(
      session: model, preferences: preferences, camera: camera, dock: dock, todos: todos, select: { model.selection = $0 }
    )
    let host = NSHostingView(rootView: dockView.frame(width: 360, height: 88))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 88),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil); window.contentView = nil }

    pumpHost(host)
    XCTAssertFalse(dockView.isSelected(.github))
    XCTAssertFalse(dockView.isSelected(.docs))
    XCTAssertFalse(dockView.isSelected(.weather))

    model.selection = .weather
    pumpHost(host)
    XCTAssertTrue(dockView.isSelected(.weather))
    XCTAssertFalse(dockView.isSelected(.github))
    XCTAssertFalse(dockView.isSelected(.docs))

    preferences.value.showHud = false
    pumpHost(host)
    XCTAssertFalse(dockView.isSelected(.weather))

    let last = try XCTUnwrap(dock.items.last)
    let first = try XCTUnwrap(dock.items.first)
    dock.beginDrag(last)
    dock.previewMove(over: first)
    pumpHost(host)
    XCTAssertEqual(dock.displayedItems.first, last)
    dock.cancelDrag()
    pumpHost(host)
    XCTAssertNil(dock.draggedItem)
    XCTAssertEqual(dock.displayedItems, dock.items)
  }

  private func pumpHost(_ host: NSView) {
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    host.layoutSubtreeIfNeeded()
  }

  private func webViews(in root: NSView) -> [WKWebView] {
    var result: [WKWebView] = []
    if let webView = root as? WKWebView { result.append(webView) }
    for subview in root.subviews { result.append(contentsOf: webViews(in: subview)) }
    return result
  }

  private func withModel(space: NativeSpaceStore? = nil, _ run: (NativeDemoModel) -> Void) {
    let suite = "augma-native-session-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    let preferences = NativePreferencesStore(defaults: defaults, preferredLocalizations: ["zh-Hans"])
    preferences.value.speechFeedback = false
    let model = NativeDemoModel(preferences: preferences,
                               space: space ?? NativeSpaceStore(autoTick: false, observeLifecycle: false))
    defer { model.closeScene(); defaults.removePersistentDomain(forName: suite) }
    run(model)
  }
}
