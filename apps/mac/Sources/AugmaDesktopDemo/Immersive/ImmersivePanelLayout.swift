import Combine
import CoreGraphics
import Foundation

enum ImmersivePanelSnapZone: String, CaseIterable, Codable, Identifiable, Sendable {
  case leftDock
  case leftHalf
  case center
  case full
  case rightHalf
  case rightDock

  var id: String { rawValue }

  var localizationKey: String {
    switch self {
    case .leftDock: "左停靠"
    case .leftHalf: "左半屏"
    case .center: "居中"
    case .full: "铺满区域"
    case .rightHalf: "右半屏"
    case .rightDock: "右停靠"
    }
  }

  var title: String { NativeLocalization.string(localizationKey) }

  var symbol: String {
    switch self {
    case .leftDock: "sidebar.leading"
    case .leftHalf: "rectangle.lefthalf.filled"
    case .center: "rectangle.center.inset.filled"
    case .full: "rectangle.inset.filled"
    case .rightHalf: "rectangle.righthalf.filled"
    case .rightDock: "sidebar.trailing"
    }
  }
}

struct ImmersivePanelPlacement: Codable, Equatable, Sendable {
  enum Mode: String, Codable, Sendable {
    case snapped
    case floating
  }

  var mode: Mode
  var zone: ImmersivePanelSnapZone?
  var normalizedX: Double
  var normalizedY: Double
  var customWidth: Double?
  var customHeight: Double?
  var restoreMode: Mode?
  var restoreZone: ImmersivePanelSnapZone?

  static func snapped(_ zone: ImmersivePanelSnapZone, customWidth: Double? = nil,
                      restoring previous: ImmersivePanelPlacement? = nil) -> Self {
    if zone == .full {
      if let previous {
        if previous.mode == .snapped && previous.zone == .full {
          return ImmersivePanelPlacement(
            mode: .snapped,
            zone: .full,
            normalizedX: previous.normalizedX,
            normalizedY: previous.normalizedY,
            customWidth: previous.customWidth,
            customHeight: previous.customHeight,
            restoreMode: previous.restoreMode,
            restoreZone: previous.restoreZone
          ).normalized()
        }
        return ImmersivePanelPlacement(
          mode: .snapped,
          zone: .full,
          normalizedX: previous.normalizedX,
          normalizedY: previous.normalizedY,
          customWidth: previous.customWidth,
          customHeight: previous.customHeight,
          restoreMode: previous.mode,
          restoreZone: previous.zone
        ).normalized()
      }
      return ImmersivePanelPlacement(
        mode: .snapped,
        zone: .full,
        normalizedX: 0,
        normalizedY: 0,
        customWidth: nil,
        customHeight: nil,
        restoreMode: nil,
        restoreZone: nil
      )
    }

    let dockWidth: Double? = (zone == .leftDock || zone == .rightDock) ? customWidth : nil
    return ImmersivePanelPlacement(
      mode: .snapped,
      zone: zone,
      normalizedX: 0,
      normalizedY: 0,
      customWidth: dockWidth,
      customHeight: nil,
      restoreMode: nil,
      restoreZone: nil
    ).normalized()
  }

  static func floating(origin: CGPoint, size: CGSize, in available: CGRect,
                       customSize: CGSize? = nil) -> Self {
    let maxX = max(0, available.width - size.width)
    let maxY = max(0, available.height - size.height)
    let nx = maxX > 0 ? min(1, max(0, Double((origin.x - available.minX) / maxX))) : 0
    let ny = maxY > 0 ? min(1, max(0, Double((origin.y - available.minY) / maxY))) : 0
    let width = customSize.flatMap { $0.width.isFinite && $0.width > 0 ? Double($0.width) : nil }
    let height = customSize.flatMap { $0.height.isFinite && $0.height > 0 ? Double($0.height) : nil }
    return ImmersivePanelPlacement(
      mode: .floating,
      zone: nil,
      normalizedX: nx,
      normalizedY: ny,
      customWidth: width,
      customHeight: height,
      restoreMode: nil,
      restoreZone: nil
    ).normalized()
  }

  func normalized() -> Self {
    var result = self
    result.normalizedX = normalizedX.isFinite ? min(1, max(0, normalizedX)) : 0
    result.normalizedY = normalizedY.isFinite ? min(1, max(0, normalizedY)) : 0
    if let w = customWidth, !w.isFinite || w <= 0 { result.customWidth = nil }
    if let h = customHeight, !h.isFinite || h <= 0 { result.customHeight = nil }
    if result.mode == .snapped && result.zone == nil {
      result.zone = .leftDock
    }
    return result
  }
}

enum ImmersivePanelGeometry {
  static let minWidth: CGFloat = 340
  static let minHeight: CGFloat = 320
  static let splitGap: CGFloat = 16
  static let edgeSnapThreshold: CGFloat = 40
  static let topEdgeSnapThreshold: CGFloat = 34
  static let cornerRatio: CGFloat = 0.28
  static let magneticAlignThreshold: CGFloat = 12
  static let snapBarHeight: CGFloat = 44
  static let snapBarTopOffset: CGFloat = 10
  static let snapBarItemWidth: CGFloat = 76
  static let snapBarItemSpacing: CGFloat = 6
  static let snapBarHorizontalPadding: CGFloat = 8

  struct FloatingDragResult: Equatable, Sendable {
    let frame: CGRect
    let alignedCenterX: Bool
    let alignedCenterY: Bool
  }

  struct SnapBarItem: Equatable, Sendable {
    let zone: ImmersivePanelSnapZone
    let rect: CGRect
  }

  struct SnapBarLayout: Equatable, Sendable {
    let container: CGRect
    let items: [SnapBarItem]
  }

  static func defaultPlacement(for module: DemoModule) -> ImmersivePanelPlacement {
    module == .browser ? .snapped(.full) : .snapped(.leftDock)
  }

  static func preferredCompactSize(for module: DemoModule, in available: CGRect) -> CGSize {
    let width: CGFloat
    let height: CGFloat
    switch module {
    case .todo:
      width = min(available.width, max(440, available.width * 0.44))
      height = min(available.height, max(660, available.height * 0.85))
    case .audio:
      width = min(520, available.width)
      height = min(760, available.height)
    case .browser:
      width = min(available.width, max(560, available.width * 0.48))
      height = min(available.height, max(660, available.height * 0.86))
    default:
      width = min(400, available.width)
      height = min(660, available.height)
    }
    let minW = min(minWidth, max(0, available.width))
    let minH = min(minHeight, max(0, available.height))
    return CGSize(
      width: min(max(0, available.width), max(minW, width)),
      height: min(max(0, available.height), max(minH, height))
    )
  }

  static func frame(for zone: ImmersivePanelSnapZone, module: DemoModule,
                    customWidth: CGFloat? = nil, in available: CGRect) -> CGRect {
    guard available.width > 0 && available.height > 0 else { return available }
    let minW = min(minWidth, available.width)
    let compact = preferredCompactSize(for: module, in: available)
    switch zone {
    case .leftDock:
      let width = min(available.width, max(minW, customWidth.map { min(available.width * 0.78, max(minW, $0)) } ?? compact.width))
      return CGRect(x: available.minX, y: available.minY, width: width, height: available.height)
    case .rightDock:
      let width = min(available.width, max(minW, customWidth.map { min(available.width * 0.78, max(minW, $0)) } ?? compact.width))
      return CGRect(x: available.maxX - width, y: available.minY, width: width, height: available.height)
    case .leftHalf:
      let width = min(available.width, max(minW, (available.width - splitGap) / 2))
      return CGRect(x: available.minX, y: available.minY, width: width, height: available.height)
    case .rightHalf:
      let width = min(available.width, max(minW, (available.width - splitGap) / 2))
      return CGRect(x: available.maxX - width, y: available.minY, width: width, height: available.height)
    case .center:
      let width = min(available.width, max(compact.width, min(720, available.width * 0.58)))
      let height = min(available.height, max(compact.height, available.height * 0.84))
      return CGRect(x: available.midX - width / 2, y: available.midY - height / 2, width: width, height: height)
    case .full:
      return available
    }
  }

  static func frame(for placement: ImmersivePanelPlacement, module: DemoModule, in available: CGRect) -> CGRect {
    let normalized = placement.normalized()
    if normalized.mode == .snapped {
      return frame(for: normalized.zone ?? .leftDock, module: module,
                   customWidth: normalized.customWidth.map { CGFloat($0) }, in: available)
    }
    guard available.width > 0 && available.height > 0 else { return available }
    let compact = preferredCompactSize(for: module, in: available)
    let minW = min(minWidth, available.width)
    let minH = min(minHeight, available.height)
    let width = min(available.width, max(minW, normalized.customWidth.map { CGFloat($0) } ?? compact.width))
    let height = min(available.height, max(minH, normalized.customHeight.map { CGFloat($0) } ?? compact.height))
    let x = available.minX + max(0, available.width - width) * CGFloat(normalized.normalizedX)
    let y = available.minY + max(0, available.height - height) * CGFloat(normalized.normalizedY)
    return CGRect(x: x, y: y, width: width, height: height)
  }

  static func spaceFrames(placement: ImmersivePanelPlacement, showHud: Bool, in available: CGRect) -> (panel: CGRect, canvas: CGRect) {
    guard showHud else { return (.zero, available) }
    let normalized = placement.normalized()
    let resolvedPanel = frame(for: normalized, module: .space, in: available)
    guard normalized.mode == .snapped else {
      return (resolvedPanel, available)
    }
    let zone = normalized.zone ?? .leftDock
    if available.width >= 820 {
      let minW = min(minWidth, available.width)
      switch zone {
      case .leftDock, .leftHalf:
        let panelWidth = min(resolvedPanel.width, max(minW, available.width - splitGap - 200))
        let panel = CGRect(x: available.minX, y: available.minY, width: panelWidth, height: available.height)
        let canvas = CGRect(x: panel.maxX + splitGap, y: available.minY,
                            width: max(200, available.maxX - panel.maxX - splitGap), height: available.height)
        return (panel, canvas)
      case .rightDock, .rightHalf:
        let panelWidth = min(resolvedPanel.width, max(minW, available.width - splitGap - 200))
        let panel = CGRect(x: available.maxX - panelWidth, y: available.minY, width: panelWidth, height: available.height)
        let canvas = CGRect(x: available.minX, y: available.minY,
                            width: max(200, panel.minX - available.minX - splitGap), height: available.height)
        return (panel, canvas)
      case .center, .full:
        return (resolvedPanel, available)
      }
    } else {
      switch zone {
      case .leftDock, .rightDock, .leftHalf, .rightHalf:
        let canvasH = min(300, available.height * 0.45)
        let canvas = CGRect(x: available.minX, y: available.minY, width: available.width, height: canvasH)
        let panel = CGRect(x: available.minX, y: canvas.maxY + splitGap,
                           width: available.width, height: max(0, available.maxY - canvas.maxY - splitGap))
        return (panel, canvas)
      case .center, .full:
        return (resolvedPanel, available)
      }
    }
  }

  static func snapBarLayout(in available: CGRect) -> SnapBarLayout {
    let zones = ImmersivePanelSnapZone.allCases
    let count = CGFloat(zones.count)
    let maxContainerWidth = max(180, available.width - 24)
    let desiredWidth = count * snapBarItemWidth + (count - 1) * snapBarItemSpacing + 2 * snapBarHorizontalPadding
    let containerWidth = min(maxContainerWidth, desiredWidth)

    let spacing: CGFloat
    let hPad: CGFloat
    let itemWidth: CGFloat
    if desiredWidth > maxContainerWidth {
      spacing = max(2, min(snapBarItemSpacing, (containerWidth - 16) * 0.015))
      hPad = max(4, min(snapBarHorizontalPadding, (containerWidth - (count - 1) * spacing) * 0.03))
      itemWidth = max(20, (containerWidth - 2 * hPad - (count - 1) * spacing) / count)
    } else {
      spacing = snapBarItemSpacing
      hPad = snapBarHorizontalPadding
      itemWidth = snapBarItemWidth
    }

    let barHeight = min(snapBarHeight, max(32, available.height - snapBarTopOffset))
    let container = CGRect(
      x: available.midX - containerWidth / 2,
      y: available.minY + snapBarTopOffset,
      width: containerWidth,
      height: barHeight
    )
    let itemHeight = max(24, barHeight - 8)
    let itemY = container.minY + (barHeight - itemHeight) / 2
    let items = zones.enumerated().map { index, zone in
      let x = container.minX + hPad + CGFloat(index) * (itemWidth + spacing)
      return SnapBarItem(zone: zone, rect: CGRect(x: x, y: itemY, width: itemWidth, height: itemHeight))
    }
    return SnapBarLayout(container: container, items: items)
  }

  static func detectSnapZone(pointer: CGPoint, in available: CGRect) -> ImmersivePanelSnapZone? {
    guard available.width > 0 && available.height > 0 else { return nil }
    let bar = snapBarLayout(in: available)
    for item in bar.items where item.rect.insetBy(dx: -2, dy: -8).contains(pointer) {
      return item.zone
    }
    if pointer.y <= available.minY + topEdgeSnapThreshold {
      if pointer.x <= available.minX + available.width * cornerRatio {
        return .leftHalf
      }
      if pointer.x >= available.maxX - available.width * cornerRatio {
        return .rightHalf
      }
      return .full
    }
    if pointer.x <= available.minX + edgeSnapThreshold {
      return .leftDock
    }
    if pointer.x >= available.maxX - edgeSnapThreshold {
      return .rightDock
    }
    return nil
  }

  static func dragStartFrame(currentFrame: CGRect, placement: ImmersivePanelPlacement,
                             pointer: CGPoint, module: DemoModule, in available: CGRect) -> CGRect {
    let compact = preferredCompactSize(for: module, in: available)
    let rawSize: CGSize
    if placement.mode == .floating || placement.zone == .center {
      rawSize = currentFrame.size
    } else if placement.zone == .leftDock || placement.zone == .rightDock {
      rawSize = CGSize(width: currentFrame.width, height: min(currentFrame.height, compact.height))
    } else {
      rawSize = compact
    }
    let width = min(max(0, available.width), max(min(minWidth, available.width), rawSize.width))
    let height = min(max(0, available.height), max(min(minHeight, available.height), rawSize.height))

    let ratioX = currentFrame.width > 0 ? min(1, max(0, (pointer.x - currentFrame.minX) / currentFrame.width)) : 0.5
    let rawX = pointer.x - width * ratioX
    let rawY = currentFrame.minY
    let x = min(max(available.minX, available.maxX - width), max(available.minX, rawX))
    let y = min(max(available.minY, available.maxY - height), max(available.minY, rawY))
    return CGRect(x: x, y: y, width: width, height: height)
  }

  static func clampedAndAlignedFloatingFrame(_ raw: CGRect, in available: CGRect) -> FloatingDragResult {
    guard available.width > 0 && available.height > 0 else {
      return FloatingDragResult(frame: available, alignedCenterX: false, alignedCenterY: false)
    }
    let minW = min(minWidth, available.width)
    let minH = min(minHeight, available.height)
    let width = min(available.width, max(minW, raw.width))
    let height = min(available.height, max(minH, raw.height))
    let maxX = max(available.minX, available.maxX - width)
    let maxY = max(available.minY, available.maxY - height)

    var x = min(maxX, max(available.minX, raw.minX))
    var y = min(maxY, max(available.minY, raw.minY))
    var alignedCenterX = false
    var alignedCenterY = false

    let centerX = available.midX - width / 2
    if abs((x + width / 2) - available.midX) <= magneticAlignThreshold {
      x = min(maxX, max(available.minX, centerX))
      alignedCenterX = true
    } else if abs(x - available.minX) <= magneticAlignThreshold {
      x = available.minX
    } else if abs((x + width) - available.maxX) <= magneticAlignThreshold {
      x = maxX
    }

    let centerY = available.midY - height / 2
    if abs((y + height / 2) - available.midY) <= magneticAlignThreshold {
      y = min(maxY, max(available.minY, centerY))
      alignedCenterY = true
    } else if abs(y - available.minY) <= magneticAlignThreshold {
      y = available.minY
    } else if abs((y + height) - available.maxY) <= magneticAlignThreshold {
      y = maxY
    }

    return FloatingDragResult(
      frame: CGRect(x: x, y: y, width: width, height: height),
      alignedCenterX: alignedCenterX,
      alignedCenterY: alignedCenterY
    )
  }

  static func resizedFrame(startFrame: CGRect, translation: CGSize, anchorTrailingEdge: Bool,
                           placement: ImmersivePanelPlacement, in available: CGRect) -> CGRect {
    guard available.width > 0 && available.height > 0 else { return available }
    let minW = min(minWidth, available.width)
    let minH = min(minHeight, available.height)

    if placement.mode == .snapped && (placement.zone == .leftDock || placement.zone == .rightDock) {
      let maxDockW = max(minW, available.width * 0.78)
      if anchorTrailingEdge {
        let width = min(maxDockW, max(minW, startFrame.width - translation.width))
        return CGRect(x: available.maxX - width, y: available.minY, width: width, height: available.height)
      } else {
        let width = min(maxDockW, max(minW, startFrame.width + translation.width))
        return CGRect(x: available.minX, y: available.minY, width: width, height: available.height)
      }
    }

    let height = min(max(minH, available.maxY - startFrame.minY), max(minH, startFrame.height + translation.height))
    if anchorTrailingEdge {
      let maxW = max(minW, startFrame.maxX - available.minX)
      let width = min(maxW, max(minW, startFrame.width - translation.width))
      return CGRect(x: startFrame.maxX - width, y: startFrame.minY, width: width, height: height)
    } else {
      let maxW = max(minW, available.maxX - startFrame.minX)
      let width = min(maxW, max(minW, startFrame.width + translation.width))
      return CGRect(x: startFrame.minX, y: startFrame.minY, width: width, height: height)
    }
  }
}

@MainActor
final class ImmersivePanelLayoutStore: ObservableObject {
  static let storageKey = "augma.immersivePanelLayouts.v1"

  @Published private(set) var placements: [String: ImmersivePanelPlacement]
  private let defaults: UserDefaults

  private struct SavedLayouts: Codable {
    let version: Int
    let placements: [String: ImmersivePanelPlacement]
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    if let data = defaults.data(forKey: Self.storageKey),
       let saved = try? JSONDecoder().decode(SavedLayouts.self, from: data),
       saved.version == 1 {
      placements = saved.placements.mapValues { $0.normalized() }
    } else {
      placements = [:]
    }
  }

  static func key(for module: DemoModule, pluginID: String? = nil) -> String {
    if module == .plugin, let pluginID, !pluginID.isEmpty {
      return "plugin:\(pluginID)"
    }
    return module.rawValue
  }

  func placement(for module: DemoModule, pluginID: String? = nil) -> ImmersivePanelPlacement {
    placements[Self.key(for: module, pluginID: pluginID)] ?? ImmersivePanelGeometry.defaultPlacement(for: module)
  }

  func hasCustomPlacement(for module: DemoModule, pluginID: String? = nil) -> Bool {
    placements[Self.key(for: module, pluginID: pluginID)] != nil
  }

  func snap(_ zone: ImmersivePanelSnapZone, for module: DemoModule, pluginID: String? = nil) {
    let key = Self.key(for: module, pluginID: pluginID)
    let current = placement(for: module, pluginID: pluginID)
    let next = ImmersivePanelPlacement.snapped(zone, customWidth: current.customWidth, restoring: current)
    setPlacement(next, forKey: key)
  }

  func toggleFull(for module: DemoModule, pluginID: String? = nil) {
    let key = Self.key(for: module, pluginID: pluginID)
    let current = placement(for: module, pluginID: pluginID)
    guard current.mode == .snapped && current.zone == .full else {
      snap(.full, for: module, pluginID: pluginID)
      return
    }
    let restored: ImmersivePanelPlacement
    if current.restoreMode == .floating {
      restored = ImmersivePanelPlacement(
        mode: .floating,
        zone: nil,
        normalizedX: current.normalizedX,
        normalizedY: current.normalizedY,
        customWidth: current.customWidth,
        customHeight: current.customHeight,
        restoreMode: nil,
        restoreZone: nil
      ).normalized()
    } else if let zone = current.restoreZone, zone != .full {
      restored = .snapped(zone, customWidth: current.customWidth)
    } else {
      let defaultPlacement = ImmersivePanelGeometry.defaultPlacement(for: module)
      if defaultPlacement.mode == .snapped && defaultPlacement.zone == .full {
        restored = .snapped(.center)
      } else {
        restored = defaultPlacement
      }
    }
    setPlacement(restored, forKey: key)
  }

  func setFloating(frame: CGRect, customSize: CGSize? = nil, in available: CGRect,
                   for module: DemoModule, pluginID: String? = nil) {
    let key = Self.key(for: module, pluginID: pluginID)
    let next = ImmersivePanelPlacement.floating(origin: frame.origin, size: frame.size, in: available, customSize: customSize)
    setPlacement(next, forKey: key)
  }

  func resize(to frame: CGRect, in available: CGRect, for module: DemoModule, pluginID: String? = nil) {
    let key = Self.key(for: module, pluginID: pluginID)
    let current = placement(for: module, pluginID: pluginID)
    if current.mode == .snapped && (current.zone == .leftDock || current.zone == .rightDock),
       let zone = current.zone {
      let next = ImmersivePanelPlacement.snapped(zone, customWidth: Double(frame.width))
      setPlacement(next, forKey: key)
    } else {
      setFloating(frame: frame, customSize: frame.size, in: available, for: module, pluginID: pluginID)
    }
  }

  func reset(for module: DemoModule, pluginID: String? = nil) {
    let key = Self.key(for: module, pluginID: pluginID)
    guard placements.removeValue(forKey: key) != nil else { return }
    save()
  }

  func resetAll() {
    guard !placements.isEmpty else { return }
    placements.removeAll()
    save()
  }

  private func setPlacement(_ placement: ImmersivePanelPlacement, forKey key: String) {
    let normalized = placement.normalized()
    guard placements[key] != normalized else { return }
    placements[key] = normalized
    save()
  }

  private func save() {
    if placements.isEmpty {
      defaults.removeObject(forKey: Self.storageKey)
      return
    }
    if let data = try? JSONEncoder().encode(SavedLayouts(version: 1, placements: placements)) {
      defaults.set(data, forKey: Self.storageKey)
    }
  }
}
