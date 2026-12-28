import AppKit
@testable import ClashMax
import ServiceManagement
import XCTest

final class MenuBarRuntimePresentationTests: XCTestCase {
  func testLaunchFailureTakesPriorityOverPreviewAndGenericReadiness() {
    let failure = "Approve the helper in Login Items."
    for preview in [true, false] {
      assertPresentation(
        MenuBarRuntimePresentation(
          previewRuntimeActive: preview,
          dashboardRuntimeState: .stopped,
          runtimeOwner: preview ? .preview : .stopped,
          launchFailure: failure
        ),
        title: String(localized: "Auto-Connect Failed"),
        detail: failure,
        symbolName: "exclamationmark.triangle.fill",
        showsTraffic: false
      )
    }
  }

  func testPresentationTitlesCoverMenuBarRuntimeStates() {
    assertPresentation(
      MenuBarRuntimePresentation(dashboardRuntimeState: .stopped, runtimeOwner: .stopped),
      title: String(localized: "Stopped"),
      detail: String(localized: "Profile and core are ready."),
      symbolName: "shield",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(dashboardRuntimeState: .starting, runtimeOwner: .stopped),
      title: String(localized: "Starting"),
      detail: String(localized: "Core is starting."),
      symbolName: "arrow.triangle.2.circlepath",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(dashboardRuntimeState: .running, runtimeOwner: .user),
      title: String(localized: "Running"),
      detail: String(localized: "User-mode core is running."),
      symbolName: "shield.lefthalf.filled",
      showsTraffic: true
    )

    assertPresentation(
      MenuBarRuntimePresentation(dashboardRuntimeState: .running, runtimeOwner: .tunnel),
      title: String(localized: "Running TUN"),
      detail: String(localized: "TUN helper owns VPN-style routing."),
      symbolName: "point.topleft.down.curvedto.point.bottomright.up",
      showsTraffic: true
    )

    assertPresentation(
      MenuBarRuntimePresentation(dashboardRuntimeState: .running, runtimeOwner: .networkExtension),
      title: String(localized: "Running NE"),
      detail: String(localized: "Network Extension owns transparent proxy routing."),
      symbolName: "network",
      showsTraffic: true
    )

    assertPresentation(
      MenuBarRuntimePresentation(
        previewRuntimeActive: true,
        dashboardRuntimeState: .stopped,
        runtimeOwner: .preview
      ),
      title: String(localized: "Preview"),
      detail: String(localized: "Preview runtime is active."),
      symbolName: "eye",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(
        dashboardRuntimeState: .crashed(message: "mihomo exited with code 2"),
        runtimeOwner: .networkExtension
      ),
      title: String(localized: "Crashed"),
      detail: "mihomo exited with code 2",
      symbolName: "xmark.octagon.fill",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(
        dashboardRuntimeState: .blocked(reason: "No active profile selected."),
        runtimeOwner: .stopped,
        hasActiveProfile: false
      ),
      title: String(localized: "No Profile"),
      detail: String(localized: "Select a profile to start ClashMax."),
      symbolName: "doc.badge.plus",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(
        dashboardRuntimeState: .blocked(reason: AppError.missingBundledCore.description),
        runtimeOwner: .stopped,
        missingBundledCore: true
      ),
      title: String(localized: "No Core"),
      detail: String(localized: "Bundled Mihomo core is unavailable."),
      symbolName: "externaldrive.badge.xmark",
      showsTraffic: false
    )

    assertPresentation(
      MenuBarRuntimePresentation(
        dashboardRuntimeState: .blocked(reason: "TUN helper requires approval."),
        runtimeOwner: .stopped,
        readinessIssue: "TUN helper requires approval."
      ),
      title: String(localized: "Needs Setup"),
      detail: "TUN helper requires approval.",
      symbolName: "exclamationmark.triangle.fill",
      showsTraffic: false
    )
  }

  private func assertPresentation(
    _ presentation: MenuBarRuntimePresentation,
    title: String,
    detail: String,
    symbolName: String,
    showsTraffic: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertEqual(presentation.title, title, file: file, line: line)
    XCTAssertEqual(presentation.detail, detail, file: file, line: line)
    XCTAssertEqual(presentation.symbolName, symbolName, file: file, line: line)
    XCTAssertEqual(presentation.showsTraffic, showsTraffic, file: file, line: line)
  }
}

final class MenuBarTrafficStatusLabelTests: XCTestCase {
  func testShowsCompactUploadThenDownloadLinesWhileRunningWithData() {
    let lines = MenuBarTrafficStatusLabel.lines(
      showsTraffic: true,
      hasTrafficData: true,
      sample: TrafficSample(upload: 348, download: 2048)
    )

    XCTAssertEqual(lines?.upload, "↑348B/s")
    XCTAssertEqual(lines?.download, "↓2KB/s")
  }

  func testLabelStripsInternalUnitSpacingToStayNarrow() {
    let label = MenuBarTrafficStatusLabel.text(
      showsTraffic: true,
      hasTrafficData: true,
      sample: TrafficSample(upload: 48, download: 22 * 1024)
    )

    // Reuses TrafficSample.format units (KB/s, B/s) so the menu bar stays
    // consistent with the rest of the app, but drops the internal number/unit
    // spacing so each status item row stays narrow (Discussion #20).
    XCTAssertEqual(label, "↑48B/s\n↓22KB/s")
    guard let label else { return XCTFail("Expected a traffic label") }
    XCTAssertFalse(label.contains(" KB/s"))
    XCTAssertFalse(label.contains(" B/s"))
    XCTAssertTrue(label.contains("KB/s"))
  }

  func testLabelStaysCompactAndCarriesBothDirections() {
    let label = MenuBarTrafficStatusLabel.text(
      showsTraffic: true,
      hasTrafficData: true,
      sample: TrafficSample(upload: 5 * 1024 * 1024, download: 12 * 1024 * 1024)
    )

    guard let label else {
      return XCTFail("Expected a traffic label while running with live data")
    }
    XCTAssertTrue(label.contains("↓"))
    XCTAssertTrue(label.contains("↑"))
    // It must remain a short status label, never a full sentence or description.
    XCTAssertLessThan(label.count, 32)
    XCTAssertFalse(label.contains("Download"))
    XCTAssertFalse(label.contains("Upload"))
  }

  func testHiddenWhenUserTurnedMenuBarSpeedOff() {
    // Issue #29: the preference hides the status item rows even while the core is
    // running with live samples, which is the only case where they would show.
    let label = MenuBarTrafficStatusLabel.text(
      speedVisible: false,
      showsTraffic: true,
      hasTrafficData: true,
      sample: TrafficSample(upload: 348, download: 2048)
    )

    XCTAssertNil(label)
  }

  func testShownWhenUserKeepsMenuBarSpeedOn() {
    let label = MenuBarTrafficStatusLabel.text(
      speedVisible: true,
      showsTraffic: true,
      hasTrafficData: true,
      sample: TrafficSample(upload: 348, download: 2048)
    )

    XCTAssertEqual(label, "↑348B/s\n↓2KB/s")
  }

  func testPreferenceAloneDoesNotShowSpeedsWhileStopped() {
    // The preference is permission to draw the rows, never a reason to.
    let label = MenuBarTrafficStatusLabel.text(
      speedVisible: true,
      showsTraffic: false,
      hasTrafficData: true,
      sample: TrafficSample(upload: 348, download: 2048)
    )

    XCTAssertNil(label)
  }

  func testHiddenWhenNotRunning() {
    let label = MenuBarTrafficStatusLabel.text(
      showsTraffic: false,
      hasTrafficData: true,
      sample: TrafficSample(upload: 100, download: 200)
    )

    XCTAssertNil(label)
  }

  func testHiddenWhenRunningButNoSamplesYet() {
    let label = MenuBarTrafficStatusLabel.text(
      showsTraffic: true,
      hasTrafficData: false,
      sample: .zero
    )

    XCTAssertNil(label)
  }

  func testShownForIdleRunningSampleToAvoidFlicker() {
    // Running with at least one sample but currently idle keeps a stable
    // 0 B/s label instead of flickering the status item text in and out.
    let label = MenuBarTrafficStatusLabel.text(
      showsTraffic: true,
      hasTrafficData: true,
      sample: .zero
    )

    XCTAssertEqual(label, "↑0B/s\n↓0B/s")
  }
}

final class MenuBarStatusItemImageTests: XCTestCase {
  func testRenderCompositesLogoAndBothTrafficRowsIntoOneTemplateImage() {
    let lines = MenuBarTrafficStatusLabel.Lines(upload: "↑48B/s", download: "↓22KB/s")

    let image = MenuBarStatusItemImage.render(lines: lines, logo: solidLogo())

    // MenuBarExtra only renders a single-Image label through the status item's
    // native image slot, so everything must live in this one template image.
    XCTAssertTrue(image.isTemplate)
    XCTAssertEqual(image.size.height, MenuBarStatusItemImage.rowHeight * 2)
    XCTAssertGreaterThan(
      image.size.width,
      MenuBarStatusItemImage.logoPointSize + MenuBarStatusItemImage.logoTextGap
    )

    guard let rep = image.representations.first as? NSBitmapImageRep else {
      return XCTFail("Expected a pre-rasterized bitmap representation")
    }
    let logoRegionMaxX = Int(MenuBarStatusItemImage.logoPointSize * 2)
    XCTAssertGreaterThan(
      alphaPixels(in: rep, xRange: 0..<logoRegionMaxX),
      0,
      "Logo must be drawn into the composite image"
    )
    // Upload row occupies the top half, download row the bottom half. Both must
    // carry real pixels — the empty-image / clipped-second-row regressions both
    // fail here.
    XCTAssertGreaterThan(
      alphaPixels(in: rep, xRange: logoRegionMaxX..<rep.pixelsWide, yRange: 0..<rep.pixelsHigh / 2),
      0,
      "Upload row must be drawn"
    )
    XCTAssertGreaterThan(
      alphaPixels(in: rep, xRange: logoRegionMaxX..<rep.pixelsWide, yRange: rep.pixelsHigh / 2..<rep.pixelsHigh),
      0,
      "Download row must be drawn"
    )
  }

  func testRenderKeepsOneWidthWhateverTheReading() {
    // The status item is as wide as this image; a width that followed the text would shove every
    // menu bar item to its left once a second as the rate changes.
    let readings = [0, 7, 512, 1_023, 1_024, 48_000, 1_048_575, 1_048_576, 12_900_000, 999_000_000, 1_048_471_142]
    let widths = Set(readings.map { bytesPerSecond in
      let lines = MenuBarTrafficStatusLabel.lines(
        showsTraffic: true,
        hasTrafficData: true,
        sample: TrafficSample(upload: bytesPerSecond, download: readings.last! - bytesPerSecond)
      )!
      return MenuBarStatusItemImage.render(lines: lines, logo: solidLogo()).size.width
    })

    XCTAssertEqual(widths.count, 1, "Widths: \(widths.sorted())")
    XCTAssertEqual(
      widths.first,
      MenuBarStatusItemImage.logoPointSize + MenuBarStatusItemImage.logoTextGap + ceil(MenuBarStatusItemImage.referenceTextWidth)
    )
    XCTAssertEqual(
      MenuBarStatusItemImage.render(lines: .init(upload: "↑0B/s", download: "↓0B/s"), logo: nil).size.width,
      MenuBarStatusItemImage.render(lines: .init(upload: "↑999.9MB/s", download: "↓1024KB/s"), logo: nil).size.width
    )
  }

  func testRenderLeadingAlignsTheShorterReadingNextToTheLogo() throws {
    let image = MenuBarStatusItemImage.render(lines: .init(upload: "↑2KB/s", download: "↓0B/s"), logo: solidLogo())
    let rep = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
    let scale = CGFloat(rep.pixelsWide) / image.size.width
    let textMinX = Int((MenuBarStatusItemImage.logoPointSize + MenuBarStatusItemImage.logoTextGap) * scale)
    let firstTextColumns = textMinX..<(textMinX + Int(4 * scale))
    let rightQuarter = (rep.pixelsWide * 3 / 4)..<rep.pixelsWide

    // A short reading starts right after the logo gap; the fixed-width slack sits after the text.
    XCTAssertGreaterThan(alphaPixels(in: rep, xRange: firstTextColumns), 0)
    XCTAssertEqual(alphaPixels(in: rep, xRange: rightQuarter), 0)
  }

  func testRenderWithoutLogoStillDrawsBothRows() {
    let lines = MenuBarTrafficStatusLabel.Lines(upload: "↑0B/s", download: "↓0B/s")

    let image = MenuBarStatusItemImage.render(lines: lines, logo: nil)

    XCTAssertTrue(image.isTemplate)
    guard let rep = image.representations.first as? NSBitmapImageRep else {
      return XCTFail("Expected a pre-rasterized bitmap representation")
    }
    XCTAssertGreaterThan(alphaPixels(in: rep, yRange: 0..<rep.pixelsHigh / 2), 0)
    XCTAssertGreaterThan(alphaPixels(in: rep, yRange: rep.pixelsHigh / 2..<rep.pixelsHigh), 0)
  }

  func testMenuBarLogoAssetGlyphFillsItsCanvas() throws {
    // Both menu bar paths draw the whole asset canvas into a 16pt box, so any transparent
    // padding in the PNGs shrinks the cat. The original asset left ~45% padding and rendered
    // the glyph at ~8pt next to the traffic rows.
    let logo = try XCTUnwrap(NSImage(named: "ClashMaxMenuBarLogo"))
    let side = 64
    let rep = try XCTUnwrap(NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    logo.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.restoreGraphicsState()

    var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
    for x in 0..<side {
      for y in 0..<side where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
        minX = min(minX, x); maxX = max(maxX, x)
        minY = min(minY, y); maxY = max(maxY, y)
      }
    }
    XCTAssertGreaterThanOrEqual(maxX, 0, "Logo drew no pixels")
    let fill = Double(max(maxX - minX, maxY - minY) + 1) / Double(side)
    XCTAssertGreaterThan(fill, 0.85)
  }

  private func solidLogo() -> NSImage {
    NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
      NSColor.black.setFill()
      rect.fill()
      return true
    }
  }

  private func alphaPixels(
    in rep: NSBitmapImageRep,
    xRange: Range<Int>? = nil,
    yRange: Range<Int>? = nil
  ) -> Int {
    var count = 0
    for x in xRange ?? 0..<rep.pixelsWide {
      for y in yRange ?? 0..<rep.pixelsHigh {
        if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.1 {
          count += 1
        }
      }
    }
    return count
  }
}

final class LogLevelStyleTests: XCTestCase {
  func testLogLevelAliasesUseConsistentSeverityColors() {
    for level in ["error", "fatal", "panic"] {
      XCTAssertEqual(LogLevelStyle.color(for: level), .red)
    }
    for level in ["warn", "warning"] {
      XCTAssertEqual(LogLevelStyle.color(for: level), .orange)
    }
    for level in ["debug", "trace"] {
      XCTAssertEqual(LogLevelStyle.color(for: level), .purple)
    }
    for level in ["info", "information", "unknown"] {
      XCTAssertEqual(LogLevelStyle.color(for: level), .secondary)
    }
  }
}

final class MenuBarNodeSelectionTests: XCTestCase {
  func testSelectorGroupsKeepOnlyManualSelectorGroupsInProfileOrder() {
    let groups = [
      group(name: "Fallback", type: "Fallback"),
      group(name: "Auto", type: "URLTest"),
      group(name: "Elite", type: "Selector"),
      group(name: "Region", type: "select"),
    ]

    let result = MenuBarNodeSelection.selectorGroups(from: groups, runMode: .rule)

    XCTAssertEqual(result.map(\.name), ["Elite", "Region"])
  }

  func testGlobalGroupOnlyAppearsInGlobalMode() {
    let groups = [
      group(name: "Elite", type: "Selector"),
      group(name: "GLOBAL", type: "Selector"),
    ]

    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(from: groups, runMode: .rule).map(\.name),
      ["Elite"]
    )
    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(from: groups, runMode: .direct).map(\.name),
      ["Elite"]
    )
    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(from: groups, runMode: .global).map(\.name),
      ["Elite", "GLOBAL"]
    )
  }

  func testSelectorGroupsSkipGroupsWithoutSelectableNodes() {
    let groups = [
      group(name: "Elite", type: "Selector"),
      ProxyGroup(
        name: "Empty",
        type: "Selector",
        selected: nil,
        nodes: [node("Locked", selectable: false)]
      ),
    ]

    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(from: groups, runMode: .rule).map(\.name),
      ["Elite"]
    )
  }

  func testSelectorGroupsExcludePinnedGroupsToAvoidDuplicateRows() {
    let groups = [
      group(name: "Elite", type: "Selector"),
      group(name: "Region", type: "select"),
      group(name: "Backup", type: "Selector"),
    ]

    // Pinned groups already render as their own flat rows, so the node-selection
    // section must drop them (case-insensitively) to avoid duplicate rows.
    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(
        from: groups,
        runMode: .rule,
        excludingPinned: ["region"]
      ).map(\.name),
      ["Elite", "Backup"]
    )

    // Back-compatible default keeps every selector group when nothing is pinned.
    XCTAssertEqual(
      MenuBarNodeSelection.selectorGroups(from: groups, runMode: .rule).map(\.name),
      ["Elite", "Region", "Backup"]
    )
  }

  func testCurrentSelectionLabelPrefersConfiguredSelectionThenFirstSelectable() {
    let configured = ProxyGroup(
      name: "Elite",
      type: "Selector",
      selected: "JP",
      nodes: [node("JP"), node("US")]
    )
    XCTAssertEqual(MenuBarNodeSelection.currentSelectionLabel(for: configured), "JP")

    let unset = ProxyGroup(
      name: "Region",
      type: "Selector",
      selected: nil,
      nodes: [node("Locked", selectable: false), node("HK")]
    )
    XCTAssertEqual(MenuBarNodeSelection.currentSelectionLabel(for: unset), "HK")

    let empty = ProxyGroup(
      name: "Empty",
      type: "Selector",
      selected: nil,
      nodes: [node("Locked", selectable: false)]
    )
    XCTAssertEqual(
      MenuBarNodeSelection.currentSelectionLabel(for: empty),
      String(localized: "Select")
    )
  }

  func testRunningPickerUsesOnlyTheNodeReportedByTheController() {
    var group = ProxyGroup(name: "Proxy", type: "Selector", selected: nil, nodes: [node("HK"), node("JP")])
    for unreported in [nil, ""] as [String?] {
      group.selected = unreported
      XCTAssertEqual(MenuBarNodeSelection.currentSelectionLabel(for: group, isCoreRunning: true), String(localized: "Select"))
      XCTAssertNil(DashboardProxySelectionState.currentNode(in: group, isCoreRunning: true))
    }
    group.selected = "JP"
    XCTAssertEqual(MenuBarNodeSelection.currentSelectionLabel(for: group, isCoreRunning: true), "JP")
    XCTAssertEqual(DashboardProxySelectionState.currentNode(in: group, isCoreRunning: true)?.name, "JP")
  }

  func testGroupRowLayoutKeepsFourRowsAndMovesTheRestIntoOneMenu() {
    let groups = (1...9).map { group(name: "G\($0)", type: "Selector") }

    let layout = MenuBarNodeSelection.GroupRowLayout(groups: groups)

    XCTAssertEqual(MenuBarNodeSelection.flatGroupLimit, 4)
    XCTAssertEqual(layout.flatGroups.map(\.name), ["G1", "G2", "G3", "G4"])
    XCTAssertEqual(layout.overflowGroups.map(\.name), ["G5", "G6", "G7", "G8", "G9"], "Overflow keeps profile order")

    let exact = MenuBarNodeSelection.GroupRowLayout(groups: Array(groups.prefix(4)))
    XCTAssertEqual(exact.flatGroups.count, 4)
    XCTAssertTrue(exact.overflowGroups.isEmpty, "No More menu while every group fits")

    let few = MenuBarNodeSelection.GroupRowLayout(groups: Array(groups.prefix(2)))
    XCTAssertEqual(few.flatGroups.map(\.name), ["G1", "G2"])
    XCTAssertTrue(few.overflowGroups.isEmpty)

    XCTAssertEqual(MenuBarNodeSelection.GroupRowLayout(groups: []), MenuBarNodeSelection.GroupRowLayout(groups: [], flatLimit: 0))
    XCTAssertEqual(MenuBarNodeSelection.GroupRowLayout(groups: groups, flatLimit: -1).overflowGroups.count, 9)
  }

  func testNodeMenuTitleAppendsDelayExceptWhenUnknown() {
    XCTAssertEqual(
      MenuBarNodeSelection.nodeMenuTitle(for: node("JP", delayState: .measured(73))),
      "JP · 73 ms"
    )
    XCTAssertEqual(
      MenuBarNodeSelection.nodeMenuTitle(for: node("JP", delayState: .testing)),
      "JP · Testing"
    )
    XCTAssertEqual(
      MenuBarNodeSelection.nodeMenuTitle(for: node("JP", delayState: .timeout)),
      "JP · Timeout"
    )
    XCTAssertEqual(
      MenuBarNodeSelection.nodeMenuTitle(for: node("JP", delayState: .error("x"))),
      "JP · No result"
    )
    // Unknown is omitted so large node menus stay readable.
    XCTAssertEqual(
      MenuBarNodeSelection.nodeMenuTitle(for: node("JP", delayState: .unknown)),
      "JP"
    )
  }

  private func group(name: String, type: String, selected: String? = nil) -> ProxyGroup {
    ProxyGroup(
      name: name,
      type: type,
      selected: selected,
      nodes: [node("[vless]JP Nano"), node("[vless]US LAS")]
    )
  }

  private func node(
    _ name: String,
    selectable: Bool = true,
    delayState: ProxyDelayState = .unknown
  ) -> ProxyNode {
    ProxyNode(name: name, type: "vless", delay: nil, isSelectable: selectable, delayState: delayState)
  }
}

/// Issue #29: the status item speed rows are opt-out, so the store has to treat a
/// never-written key as "on" while still honoring an explicit off.
@MainActor
final class MenuBarTrafficSpeedSettingTests: XCTestCase {
  func testDefaultsToVisibleWhenTheUserNeverChose() {
    let settings = makeSettings(defaults: makeDefaults())

    XCTAssertTrue(settings.menuBarTrafficSpeedVisible)
  }

  func testTurningItOffSurvivesRelaunch() {
    let defaults = makeDefaults()
    let settings = makeSettings(defaults: defaults)

    settings.menuBarTrafficSpeedVisible = false

    // `bool(forKey:)` reads false for both "off" and "never written", so the
    // reload has to come from a fresh store rather than the raw default.
    XCTAssertFalse(makeSettings(defaults: defaults).menuBarTrafficSpeedVisible)
  }

  func testTurningItBackOnSurvivesRelaunch() {
    let defaults = makeDefaults()
    let settings = makeSettings(defaults: defaults)
    settings.menuBarTrafficSpeedVisible = false

    settings.menuBarTrafficSpeedVisible = true

    XCTAssertTrue(makeSettings(defaults: defaults).menuBarTrafficSpeedVisible)
  }

  func testBackupSnapshotCarriesTheChoice() {
    let settings = makeSettings(defaults: makeDefaults())
    settings.menuBarTrafficSpeedVisible = false

    let restored = makeSettings(defaults: makeDefaults())
    restored.applyBackupSnapshot(settings.backupSnapshot())

    XCTAssertFalse(restored.menuBarTrafficSpeedVisible)
  }

  func testBackupsWrittenBeforeTheSettingExistedRestoreAsVisible() throws {
    let legacy = makeSettings(defaults: makeDefaults())
    legacy.menuBarTrafficSpeedVisible = false
    var payload = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy.backupSnapshot()))
        as? [String: Any]
    )
    // Without this the removal could be a no-op and the assertion below would
    // pass whether or not the decoder actually defaults the missing key.
    XCTAssertNotNil(payload.removeValue(forKey: "menuBarTrafficSpeedVisible"))

    let decoded = try JSONDecoder().decode(
      BackupSettingsSnapshot.self,
      from: JSONSerialization.data(withJSONObject: payload)
    )

    XCTAssertTrue(decoded.menuBarTrafficSpeedVisible)
  }

  private func makeDefaults() -> UserDefaults {
    let suiteName = "io.github.clashmax.tests.menuBarTrafficSpeed.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
    return defaults
  }

  private func makeSettings(defaults: UserDefaults) -> PersistedSettingsStore {
    PersistedSettingsStore(loginItemService: MenuBarTrafficSpeedLoginItemService(), defaults: defaults)
  }
}

private final class MenuBarTrafficSpeedLoginItemService: LoginItemManaging {
  var status: SMAppService.Status = .notRegistered

  func register() throws {
    status = .enabled
  }

  func unregister() async throws {
    status = .notRegistered
  }

  func openSystemSettingsLoginItems() {}
}
