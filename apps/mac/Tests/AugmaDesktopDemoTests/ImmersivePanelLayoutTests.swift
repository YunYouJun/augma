import XCTest
@testable import AugmaDesktopDemo

final class ImmersivePanelLayoutTests: XCTestCase {
  private let viewports = [
    CGSize(width: 640, height: 480),
    CGSize(width: 1280, height: 720),
    CGSize(width: 1728, height: 1080),
    CGSize(width: 2560, height: 1080),
  ]

  func testDefaultPlacementsFitAvailableBoundsAcrossDisplaySizes() {
    for size in viewports {
      let available = ImmersiveLayout.content(in: size)
      let browserPlacement = ImmersivePanelGeometry.defaultPlacement(for: .browser)
      XCTAssertEqual(browserPlacement, .snapped(.full))
      XCTAssertEqual(ImmersivePanelGeometry.frame(for: browserPlacement, module: .browser, in: available), available)

      for module in [DemoModule.notes, .todo, .audio, .weather, .settings, .plugin] {
        let placement = ImmersivePanelGeometry.defaultPlacement(for: module)
        XCTAssertEqual(placement, .snapped(.leftDock))
        let frame = ImmersivePanelGeometry.frame(for: placement, module: module, in: available)
        XCTAssertTrue(available.contains(frame), "\(module) exceeded available bounds on \(size)")
        XCTAssertEqual(frame.minX, available.minX, accuracy: 0.001)
        XCTAssertEqual(frame.height, available.height, accuracy: 0.001)
      }
    }
  }

  func testAllSnapZonesFitAvailableAndSplitHalvesDoNotOverlap() {
    for size in viewports {
      let available = ImmersiveLayout.content(in: size)
      for zone in ImmersivePanelSnapZone.allCases {
        let frame = ImmersivePanelGeometry.frame(for: zone, module: .notes, in: available)
        XCTAssertTrue(available.contains(frame), "\(zone) exceeded available bounds on \(size)")
      }
      let leftHalf = ImmersivePanelGeometry.frame(for: .leftHalf, module: .notes, in: available)
      let rightHalf = ImmersivePanelGeometry.frame(for: .rightHalf, module: .notes, in: available)
      if available.width >= 2 * ImmersivePanelGeometry.minWidth + ImmersivePanelGeometry.splitGap {
        XCTAssertFalse(leftHalf.intersects(rightHalf))
        XCTAssertGreaterThanOrEqual(rightHalf.minX - leftHalf.maxX, ImmersivePanelGeometry.splitGap - 0.001)
      }
    }

    let wideAvailable = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    let customLeft = ImmersivePanelGeometry.frame(for: .leftDock, module: .notes, customWidth: 540, in: wideAvailable)
    XCTAssertEqual(customLeft.width, 540, accuracy: 0.001)
    let clampedWide = ImmersivePanelGeometry.frame(for: .rightDock, module: .notes, customWidth: 2000, in: wideAvailable)
    XCTAssertEqual(clampedWide.width, wideAvailable.width * 0.78, accuracy: 0.001)
    XCTAssertEqual(clampedWide.maxX, wideAvailable.maxX, accuracy: 0.001)
  }

  func testSnapBarFitsNarrowDisplayAndHitTestsEveryZone() {
    for size in viewports {
      let available = ImmersiveLayout.content(in: size)
      let bar = ImmersivePanelGeometry.snapBarLayout(in: available)
      XCTAssertTrue(available.contains(bar.container), "SnapBar exceeded available bounds on \(size)")
      XCTAssertEqual(bar.items.count, ImmersivePanelSnapZone.allCases.count)
      for item in bar.items {
        XCTAssertTrue(bar.container.contains(item.rect))
        let hit = ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: item.rect.midX, y: item.rect.midY), in: available)
        XCTAssertEqual(hit, item.zone)
      }
    }
  }

  func testDirectEdgeAndCornerDetection() {
    let available = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    XCTAssertEqual(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.minX + 12, y: available.midY), in: available),
      .leftDock
    )
    XCTAssertEqual(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.maxX - 12, y: available.midY), in: available),
      .rightDock
    )
    XCTAssertEqual(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.minX + 40, y: available.minY + 10), in: available),
      .leftHalf
    )
    XCTAssertEqual(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.maxX - 40, y: available.minY + 10), in: available),
      .rightHalf
    )
    XCTAssertEqual(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.midX, y: available.minY + 4), in: available),
      .full
    )
    XCTAssertNil(
      ImmersivePanelGeometry.detectSnapZone(pointer: CGPoint(x: available.midX, y: available.midY), in: available)
    )
  }

  func testFloatingClampingAndMagneticCenterAlignment() {
    let available = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    let outOfBounds = CGRect(x: -200, y: -100, width: 400, height: 500)
    let clamped = ImmersivePanelGeometry.clampedAndAlignedFloatingFrame(outOfBounds, in: available)
    XCTAssertTrue(available.contains(clamped.frame))
    XCTAssertEqual(clamped.frame.minX, available.minX, accuracy: 0.001)
    XCTAssertEqual(clamped.frame.minY, available.minY, accuracy: 0.001)

    let nearCenter = CGRect(x: available.midX - 200 + 6, y: available.midY - 250 - 5, width: 400, height: 500)
    let aligned = ImmersivePanelGeometry.clampedAndAlignedFloatingFrame(nearCenter, in: available)
    XCTAssertTrue(aligned.alignedCenterX)
    XCTAssertTrue(aligned.alignedCenterY)
    XCTAssertEqual(aligned.frame.midX, available.midX, accuracy: 0.001)
    XCTAssertEqual(aligned.frame.midY, available.midY, accuracy: 0.001)
  }

  func testDragStartTearOffFromFullPreservesPointerRatioAndBounds() {
    let available = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    let pointer = CGPoint(x: available.minX + available.width * 0.75, y: available.minY + 18)
    let tornOff = ImmersivePanelGeometry.dragStartFrame(
      currentFrame: available,
      placement: .snapped(.full),
      pointer: pointer,
      module: .browser,
      in: available
    )
    XCTAssertTrue(available.contains(tornOff))
    XCTAssertLessThan(tornOff.width, available.width)
    XCTAssertEqual(tornOff.minY, available.minY, accuracy: 0.001)
    XCTAssertEqual((pointer.x - tornOff.minX) / tornOff.width, 0.75, accuracy: 0.02)
  }

  func testSpaceFramesAdaptToDockedCenteredAndFloatingPlacements() {
    let wide = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    let leftSpace = ImmersivePanelGeometry.spaceFrames(placement: .snapped(.leftDock), showHud: true, in: wide)
    XCTAssertFalse(leftSpace.panel.intersects(leftSpace.canvas))
    XCTAssertEqual(leftSpace.panel.minX, wide.minX, accuracy: 0.001)
    XCTAssertGreaterThan(leftSpace.canvas.minX, leftSpace.panel.maxX)

    let rightSpace = ImmersivePanelGeometry.spaceFrames(placement: .snapped(.rightDock), showHud: true, in: wide)
    XCTAssertFalse(rightSpace.panel.intersects(rightSpace.canvas))
    XCTAssertEqual(rightSpace.panel.maxX, wide.maxX, accuracy: 0.001)
    XCTAssertLessThan(rightSpace.canvas.maxX, rightSpace.panel.minX)

    let centerSpace = ImmersivePanelGeometry.spaceFrames(placement: .snapped(.center), showHud: true, in: wide)
    XCTAssertEqual(centerSpace.canvas, wide)

    let floating = ImmersivePanelPlacement.floating(origin: CGPoint(x: 120, y: 140),
                                                    size: CGSize(width: 400, height: 500),
                                                    in: wide)
    let floatingSpace = ImmersivePanelGeometry.spaceFrames(placement: floating, showHud: true, in: wide)
    XCTAssertEqual(floatingSpace.canvas, wide)

    let hiddenHud = ImmersivePanelGeometry.spaceFrames(placement: .snapped(.leftDock), showHud: false, in: wide)
    XCTAssertEqual(hiddenHud.panel, .zero)
    XCTAssertEqual(hiddenHud.canvas, wide)

    let narrow = ImmersiveLayout.content(in: CGSize(width: 720, height: 640))
    let stacked = ImmersivePanelGeometry.spaceFrames(placement: .snapped(.rightDock), showHud: true, in: narrow)
    XCTAssertFalse(stacked.panel.intersects(stacked.canvas))
    XCTAssertLessThan(stacked.canvas.maxY, stacked.panel.minY)
  }

  @MainActor
  func testLayoutStorePersistsPerModulePluginAndHandlesResizeAndReset() throws {
    let suite = "augma-immersive-panel-layout-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let wide = ImmersiveLayout.content(in: CGSize(width: 1440, height: 900))
    let store = ImmersivePanelLayoutStore(defaults: defaults)
    store.snap(.rightDock, for: .notes)
    store.setFloating(frame: CGRect(x: 420, y: 210, width: 420, height: 520),
                      customSize: CGSize(width: 420, height: 520),
                      in: wide, for: .weather)
    store.snap(.center, for: .plugin, pluginID: "breathing-orbit")

    let reloaded = ImmersivePanelLayoutStore(defaults: defaults)
    XCTAssertEqual(reloaded.placement(for: .notes).zone, .rightDock)
    XCTAssertEqual(reloaded.placement(for: .weather).mode, .floating)
    XCTAssertEqual(reloaded.placement(for: .plugin, pluginID: "breathing-orbit").zone, .center)
    XCTAssertEqual(reloaded.placement(for: .plugin, pluginID: "other-plugin"),
                   ImmersivePanelGeometry.defaultPlacement(for: .plugin))

    // Resizing the screen keeps floating panels safely within the new bounds.
    let small = ImmersiveLayout.content(in: CGSize(width: 640, height: 480))
    let resizedWeather = ImmersivePanelGeometry.frame(for: reloaded.placement(for: .weather), module: .weather, in: small)
    XCTAssertTrue(small.contains(resizedWeather))

    // Toggling fill preserves and restores the prior placement.
    reloaded.toggleFull(for: .weather)
    XCTAssertEqual(reloaded.placement(for: .weather).zone, .full)
    reloaded.toggleFull(for: .weather)
    XCTAssertEqual(reloaded.placement(for: .weather).mode, .floating)
    XCTAssertEqual(reloaded.placement(for: .weather).customWidth, 420)

    // Browser defaults to full and toggles to center.
    reloaded.toggleFull(for: .browser)
    XCTAssertEqual(reloaded.placement(for: .browser).zone, .center)
    reloaded.toggleFull(for: .browser)
    XCTAssertEqual(reloaded.placement(for: .browser).zone, .full)

    // Resizing a docked panel keeps the dock zone and saves customWidth.
    reloaded.resize(to: CGRect(x: wide.maxX - 500, y: wide.minY, width: 500, height: wide.height), in: wide, for: .notes)
    XCTAssertEqual(reloaded.placement(for: .notes).zone, .rightDock)
    XCTAssertEqual(reloaded.placement(for: .notes).customWidth, 500)

    // Resizing a floating panel stores custom dimensions.
    reloaded.resize(to: CGRect(x: 200, y: 150, width: 480, height: 560), in: wide, for: .weather)
    XCTAssertEqual(reloaded.placement(for: .weather).mode, .floating)
    XCTAssertEqual(reloaded.placement(for: .weather).customWidth, 480)
    XCTAssertEqual(reloaded.placement(for: .weather).customHeight, 560)

    reloaded.reset(for: .notes)
    XCTAssertFalse(reloaded.hasCustomPlacement(for: .notes))
    XCTAssertEqual(reloaded.placement(for: .notes), ImmersivePanelGeometry.defaultPlacement(for: .notes))

    reloaded.resetAll()
    XCTAssertTrue(reloaded.placements.isEmpty)
    XCTAssertNil(defaults.data(forKey: ImmersivePanelLayoutStore.storageKey))
  }

  @MainActor
  func testCorruptPersistenceFallsBackToDefaults() throws {
    let suite = "augma-immersive-panel-corrupt-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    defaults.set(Data("{invalid json".utf8), forKey: ImmersivePanelLayoutStore.storageKey)
    let store = ImmersivePanelLayoutStore(defaults: defaults)
    XCTAssertTrue(store.placements.isEmpty)
    XCTAssertEqual(store.placement(for: .notes), ImmersivePanelGeometry.defaultPlacement(for: .notes))
  }
}
