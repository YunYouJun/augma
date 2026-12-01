import AugmaUI
import SwiftUI

typealias NativeOrbLabel = AugmaOrbLabel

/// Native button semantics with Augma's colored concentric rings.
struct NativeOrbButton: View {
  let title: String
  let symbol: String
  var tint: Color = .augmaCyan
  var selected = false
  var badge = 0
  var badgeAccessibilityLabel: String? = nil
  var dockTooltip = false
  var applicationIcon: NSImage? = nil
  var diameter: CGFloat = 44
  let identifier: String
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovering = false
  @State private var bounceCount = 0

  @ViewBuilder
  var body: some View {
    if dockTooltip {
      button.modifier(DockTooltip(title: title))
    } else {
      button.help(title)
    }
  }

  private var button: some View {
    Button(action: action) {
      NativeOrbLabel(symbol: symbol, tint: tint, selected: selected,
                     hovered: hovering, bounceTrigger: bounceCount, diameter: diameter)
        .overlay {
          if let applicationIcon {
            Image(nsImage: applicationIcon).resizable().scaledToFit()
              .frame(width: diameter * 38 / 44, height: diameter * 38 / 44)
              .background(.background, in: Circle()).accessibilityHidden(true)
          }
        }
        .overlay(alignment: .topTrailing) {
          if badge > 0 {
            Text(badge > 99 ? "99+" : String(badge))
              .font(.system(size: 10, weight: .bold, design: .rounded))
              .foregroundStyle(.white)
              .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
              .background(Color.augmaHighlight, in: Capsule())
              .offset(x: 3, y: -2)
              .accessibilityHidden(true)
          }
        }
    }
    .buttonStyle(NativeOrbButtonStyle(hovering: hovering))
    .onHover { hovering = $0 }
    .onDisappear { hovering = false }
    .onChange(of: selected) { _, isSelected in
      if isSelected && !reduceMotion && applicationIcon == nil { bounceCount += 1 }
    }
    .accessibilityLabel(title)
    .accessibilityValue(badge > 0 ? (badgeAccessibilityLabel ?? String(format: String(appLocalized: "%lld 条未读通知"), badge)) : selected ? String(appLocalized: "已选中") : "")
    .accessibilityIdentifier(identifier)
  }
}

private struct NativeOrbButtonStyle: ButtonStyle {
  var hovering: Bool
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    let scale: CGFloat = if !enabled { 1 }
      else if configuration.isPressed { reduceMotion ? 1 : 0.92 }
      else if hovering { reduceMotion ? 1 : 1.05 }
      else { 1 }
    configuration.label
      .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.35)
      .scaleEffect(scale)
      .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.72), value: configuration.isPressed)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
  }
}
