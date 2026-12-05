import SwiftUI

struct ImmersiveSnapPreviewOverlay: View {
  let zone: ImmersivePanelSnapZone?
  let targetRect: CGRect

  var body: some View {
    if let zone, !targetRect.isEmpty {
      RoundedRectangle(cornerRadius: 16)
        .fill(Color.augmaCyan.opacity(0.14))
        .overlay {
          RoundedRectangle(cornerRadius: 16)
            .strokeBorder(Color.augmaCyan.opacity(0.85), lineWidth: 2)
        }
        .overlay {
          Label(zone.title, systemImage: zone.symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .augmaGlassCapsule()
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
        .shadow(color: Color.augmaCyan.opacity(0.28), radius: 14)
        .frame(width: targetRect.width, height: targetRect.height)
        .offset(x: targetRect.minX, y: targetRect.minY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }
}

struct ImmersiveSnapBarOverlay: View {
  let layout: ImmersivePanelGeometry.SnapBarLayout
  let activeZone: ImmersivePanelSnapZone?
  let visible: Bool

  var body: some View {
    if visible {
      ZStack(alignment: .topLeading) {
        RoundedRectangle(cornerRadius: 14)
          .fill(Color.clear)
          .augmaGlass(cornerRadius: 14)
          .frame(width: layout.container.width, height: layout.container.height)
          .offset(x: layout.container.minX, y: layout.container.minY)
          .shadow(color: .black.opacity(0.22), radius: 12, y: 4)

        ForEach(layout.items, id: \.zone) { item in
          let active = activeZone == item.zone
          let showTitle = item.rect.width >= 58
          HStack(spacing: 4) {
            Image(systemName: item.zone.symbol)
              .font(.system(size: 12, weight: .semibold))
            if showTitle {
              Text(item.zone.title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            }
          }
          .foregroundStyle(active ? Color.augmaCyan : .primary)
          .frame(width: item.rect.width, height: item.rect.height)
          .background(
            RoundedRectangle(cornerRadius: 9)
              .fill(active ? Color.augmaCyan.opacity(0.24) : Color.primary.opacity(0.06))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 9)
              .strokeBorder(active ? Color.augmaCyan : Color.clear, lineWidth: 1.5)
          )
          .offset(x: item.rect.minX, y: item.rect.minY)
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

struct ImmersiveAlignmentGuidesOverlay: View {
  let available: CGRect
  let alignedCenterX: Bool
  let alignedCenterY: Bool

  var body: some View {
    if (alignedCenterX || alignedCenterY) && !available.isEmpty {
      Canvas { context, _ in
        let style = StrokeStyle(lineWidth: 1, dash: [4, 4])
        let color = Color.augmaCyan.opacity(0.55)
        if alignedCenterX {
          var path = Path()
          path.move(to: CGPoint(x: available.midX, y: available.minY))
          path.addLine(to: CGPoint(x: available.midX, y: available.maxY))
          context.stroke(path, with: .color(color), style: style)
        }
        if alignedCenterY {
          var path = Path()
          path.move(to: CGPoint(x: available.minX, y: available.midY))
          path.addLine(to: CGPoint(x: available.maxX, y: available.midY))
          context.stroke(path, with: .color(color), style: style)
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

struct ImmersivePanelLayoutMenu: View {
  let placement: ImmersivePanelPlacement
  let hasCustomPlacement: Bool
  let hasAnyCustomPlacement: Bool
  let onSnap: (ImmersivePanelSnapZone) -> Void
  let onResetCurrent: () -> Void
  let onResetAll: () -> Void

  var body: some View {
    Menu {
      ForEach(ImmersivePanelSnapZone.allCases) { zone in
        Button {
          onSnap(zone)
        } label: {
          if placement.mode == .snapped && placement.zone == zone {
            Label(zone.title, systemImage: "checkmark")
          } else {
            Label(zone.title, systemImage: zone.symbol)
          }
        }
      }
      if placement.mode == .floating {
        Divider()
        Label("自由悬浮", systemImage: "checkmark")
      }
      Divider()
      Button("恢复默认位置", systemImage: "arrow.counterclockwise", action: onResetCurrent)
        .disabled(!hasCustomPlacement)
      Button("重置所有面板布局", systemImage: "arrow.uturn.backward", action: onResetAll)
        .disabled(!hasAnyCustomPlacement)
    } label: {
      Image(systemName: activeSymbol)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("面板布局")
    .accessibilityLabel("面板布局")
    .accessibilityIdentifier("immersive-panel-layout")
  }

  private var activeSymbol: String {
    if placement.mode == .snapped, let zone = placement.zone {
      return zone.symbol
    }
    return "macwindow.on.rectangle"
  }
}

struct ImmersivePanelResizeGrip: View {
  let leadingCorner: Bool
  @State private var hovering = false

  var body: some View {
    Canvas { context, size in
      let color = Color.primary.opacity(hovering ? 0.55 : 0.25)
      let style = StrokeStyle(lineWidth: 1.4, lineCap: .round)
      var path = Path()
      if leadingCorner {
        path.move(to: CGPoint(x: 4, y: size.height - 10))
        path.addLine(to: CGPoint(x: 10, y: size.height - 4))
        path.move(to: CGPoint(x: 4, y: size.height - 6))
        path.addLine(to: CGPoint(x: 6, y: size.height - 4))
      } else {
        path.move(to: CGPoint(x: size.width - 10, y: size.height - 4))
        path.addLine(to: CGPoint(x: size.width - 4, y: size.height - 10))
        path.move(to: CGPoint(x: size.width - 6, y: size.height - 4))
        path.addLine(to: CGPoint(x: size.width - 4, y: size.height - 6))
      }
      context.stroke(path, with: .color(color), style: style)
    }
    .frame(width: 18, height: 18)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .pointerStyle(.frameResize(position: leadingCorner ? .bottomLeading : .bottomTrailing, directions: .all))
    .accessibilityLabel("调整面板大小")
  }
}
