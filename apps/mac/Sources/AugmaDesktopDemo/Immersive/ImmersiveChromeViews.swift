import SwiftUI

struct ImmersiveVoiceCorner: View {
  let select: (DemoModule) -> Void

  var body: some View {
    NativeOrbButton(title: String(appLocalized: "语音助手"), symbol: "mic.fill", tint: .green,
                    identifier: "immersive-voice") { select(.commands) }
      .padding(7)
      .augmaGlass(cornerRadius: 30, interactive: true)
      .padding(1)
  }
}

struct ImmersiveClockView: View {
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      VStack(spacing: 3) {
        Text("AUGMA").font(.system(size: 9, weight: .semibold, design: .monospaced)).tracking(3)
          .foregroundStyle(.secondary)
        Text(context.date, format: .dateTime.hour().minute().second())
          .font(.system(size: 20, weight: .semibold, design: .monospaced)).monospacedDigit()
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 7)
      .augmaGlassCapsule()
    }
    .padding(3)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Augma 时钟")
  }
}

enum ImmersiveSystemMenu {
  struct ModuleGroup: Equatable {
    let titleKey: String
    let modules: [DemoModule]
  }

  /// High-frequency modules not pinned on the default Dock.
  static let quickModules: [DemoModule] = [.notes, .focus, .actions, .monitor]

  /// User-facing module groups for the "All Modules" submenu, excluding internal `.plugin`.
  static let moduleGroups: [ModuleGroup] = [
    .init(titleKey: "日常", modules: DemoModule.productivity),
    .init(titleKey: "应用", modules: DemoModule.dock),
    .init(titleKey: "系统", modules: DemoModule.system),
  ]

  static func hideTitle(for shortcut: ImmersiveShortcut) -> String {
    shortcut == .disabled
      ? String(appLocalized: "隐藏沉浸界面")
      : String(format: String(appLocalized: "隐藏沉浸界面（%@）"), shortcut.title)
  }
}

struct ImmersiveSystemCorner: View {
  @ObservedObject var session: NativeDemoModel
  @ObservedObject var preferences: NativePreferencesStore
  @ObservedObject var model: HudModel
  @ObservedObject var notices: NativeNotificationStore
  @ObservedObject var immersiveShortcut: ImmersiveShortcutStore
  let select: (DemoModule) -> Void
  let toggleInteraction: () -> Void
  let exit: () -> Void
  var hide: (() -> Void)? = nil
  var immersive = true
  var switchLayout: (() -> Void)? = nil

  private var hideTitle: String {
    ImmersiveSystemMenu.hideTitle(for: immersiveShortcut.shortcut)
  }

  var body: some View {
    HStack(spacing: 8) {
      NativeOrbButton(title: String(appLocalized: "通知"), symbol: "bell", tint: .augmaHighlight,
                      selected: session.selection == .notifications, badge: notices.unreadCount,
                      identifier: "immersive-notifications") { select(.notifications) }
      if immersive, let hide {
        NativeOrbButton(title: hideTitle, symbol: "eye.slash", tint: .augmaCyan,
                        identifier: "immersive-hide", action: hide)
      } else {
        NativeOrbButton(title: String(appLocalized: "设置"), symbol: "gearshape", tint: .augmaCyan,
                        selected: session.selection == .settings, identifier: "immersive-settings") { select(.settings) }
      }
      Menu {
        if immersive {
          if let hide {
            Button(hideTitle, systemImage: "eye.slash", action: hide)
          }
          Button(model.immersiveClickThrough ? String(appLocalized: "操作界面") : String(appLocalized: "操作桌面"),
                 systemImage: model.immersiveClickThrough ? "cursorarrow.click" : "desktopcomputer", action: toggleInteraction)
          Button(preferences.value.showHud ? String(appLocalized: "隐藏面板") : String(appLocalized: "显示面板"),
                 systemImage: preferences.value.showHud ? "rectangle.slash" : "rectangle") {
            preferences.value.showHud.toggle()
          }
          Divider()
        }
        ForEach(ImmersiveSystemMenu.quickModules) { module in
          Button(module.title, systemImage: module.symbol) { select(module) }
        }
        Menu(String(appLocalized: "全部模块"), systemImage: "square.grid.2x2") {
          ForEach(ImmersiveSystemMenu.moduleGroups, id: \.titleKey) { group in
            Section(NativeLocalization.string(group.titleKey)) {
              ForEach(group.modules) { module in
                Button(module.title, systemImage: module.symbol) { select(module) }
              }
            }
          }
        }
        Divider()
        if session.selection == .space {
          Button(preferences.value.dark ? String(appLocalized: "切换浅色场景") : String(appLocalized: "切换深色场景"),
                 systemImage: preferences.value.dark ? "sun.max" : "moon") { preferences.value.dark.toggle() }
        }
        if immersive {
          Button(String(appLocalized: "设置"), systemImage: "gearshape") { select(.settings) }
          Button(String(appLocalized: "退出沉浸模式（返回主窗口）"),
                 systemImage: "arrow.down.right.and.arrow.up.left", action: exit)
        } else {
          if let switchLayout {
            Button("切换为侧栏布局", systemImage: "sidebar.left", action: switchLayout)
          }
          Button(String(appLocalized: "沉浸模式"),
                 systemImage: "arrow.up.left.and.arrow.down.right", action: exit)
        }
      } label: {
        Image(systemName: model.immersiveClickThrough ? "cursorarrow.click" : "line.3.horizontal")
          .font(.system(size: 19, weight: .medium))
          .foregroundStyle(model.immersiveClickThrough ? Color.white : Color.augmaCyan)
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden)
      .augmaOrbChrome(tint: .augmaCyan, selected: model.immersiveClickThrough)
      .help("系统菜单").accessibilityLabel("系统菜单")
      .accessibilityIdentifier("immersive-system-menu")
      NativeOrbButton(title: immersive ? String(appLocalized: "返回主窗口") : String(appLocalized: "沉浸模式"),
                      symbol: immersive ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      tint: .secondary,
                      identifier: immersive ? "immersive-exit" : "main-enter-immersive", action: exit)
    }
    .padding(7)
    .augmaGlass(cornerRadius: 30)
    .padding(1)
    .focusedSceneValue(\.nativeDemo, session)
  }
}
