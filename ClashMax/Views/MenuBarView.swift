import AppKit
import SwiftUI

enum MenuBarPanelLayout {
  /// Control Center's panel width — the native analog for a rich menu bar panel.
  static let width: CGFloat = 320
  /// Inset between the content and the system panel's own edge. `MenuBarExtra`'s
  /// window style already draws the rounded, blurred panel on macOS 26, so this
  /// is the *only* chrome the app contributes — no second card, no border.
  static let padding: CGFloat = 12
  /// One width for every trailing control in the panel's control rows — Run Mode,
  /// Profile, and each proxy-group selector. Shared so the popups line up on both
  /// edges instead of each sizing to its own content, and generous enough that a
  /// typical node name ("[vless]JP Nano") reads in full next to its delay chip.
  ///
  /// It is a fixed width, not a minimum: it doubles as the cap that keeps an
  /// overlong subscription node name truncating *inside* the popup instead of
  /// widening the row and squeezing the group name out of the panel.
  static let trailingControlWidth: CGFloat = 162
  static let trailingControlCornerRadius: CGFloat = 5
  static let statusCornerRadius: CGFloat = 8
  static let trafficChartHeight: CGFloat = 52
  static let footerButtonMinWidth: CGFloat = 0
  static let plannedWidthRange: ClosedRange<CGFloat> = 300...330
}

/// The whole panel presented by `MenuBarExtra(...).menuBarExtraStyle(.window)`.
///
/// The panel background is the system's, not the app's: on macOS 26 the window
/// style already renders the rounded, blurred, light/dark-adaptive menu bar
/// panel with its own shadow, exactly like Control Center and Wi-Fi. So this
/// view contributes content and padding only. An earlier version wrapped the
/// content in its own `NSVisualEffectView` card (rounded rect + separator
/// border + outer margin), which stacked a second panel inside the system one
/// and read as a double background — do not reintroduce a full-panel background
/// here; only nested sections (status chip, controls) get their own material.
struct MenuBarView: View {
  @Environment(AppModel.self) private var appModel
  @Environment(RuntimeDataStore.self) private var runtimeData
  @Environment(AppUpdateController.self) private var appUpdateController
  @State private var panelVisible = false

  var body: some View {
    let runtime = MenuBarRuntimePresentation(appModel: appModel)

    VStack(alignment: .leading, spacing: 8) {
      MenuBarHeader(
        runtime: runtime,
        profileName: activeProfileName,
        ownerName: appModel.runtimeOwner.menuBarDisplayName
      )

      VStack(spacing: 6) {
        Button {
          runRuntime()
        } label: {
          Label(primaryActionTitle, systemImage: primaryActionSymbol)
            .font(.system(.callout, design: .rounded).weight(.semibold))
            .frame(maxWidth: .infinity)
        }
        .modifier(RuntimePrimaryActionStyle(canStop: appModel.canStopRuntime))
        .buttonBorderShape(.roundedRectangle)
        .controlSize(.regular)
        .disabled(primaryActionDisabled)
        .help(runtime.detail ?? primaryActionTitle)

        if !runtime.showsTraffic {
          MenuBarStatusMessage(runtime: runtime)
          if appModel.launchConnectionFailure != nil {
            Button(String(localized: "Open ClashMax for details and recovery steps.")) {
              AppDelegate.showMainWindow()
            }
            .buttonStyle(.link)
            .font(.caption)
          }
        }
      }

      Divider()

      if runtime.showsTraffic {
        if let traffic = MenuBarTrafficSection.live(in: runtimeData, panelVisible: panelVisible) {
          traffic
        } else {
          // Keep the panel's intrinsic size without observing traffic or retaining animations.
          VStack(spacing: 6) {
            MenuBarInfoRow(title: String(localized: "Traffic"), value: "", systemImage: "arrow.up.arrow.down")
            Color.clear.frame(height: MenuBarPanelLayout.trafficChartHeight)
          }
          .hidden()
        }

        Divider()
      }

      VStack(spacing: 7) {
        // Two different "modes", named for what they decide: how traffic reaches the core
        // (Traffic Capture: System Proxy / TUN / NE, plus the System Proxy switch that only
        // applies to the first), then where the core sends it (Run Mode: Rule / Global / Direct).
        MenuBarProxyModeSelector()

        MenuBarControlRow(title: String(localized: "System Proxy"), systemImage: "network.badge.shield.half.filled") {
          Toggle("", isOn: Binding(
            get: { appModel.systemProxyEnabled },
            set: { appModel.setSystemProxyEnabled($0) }
          ))
          .labelsHidden()
          .toggleStyle(.switch)
          .accessibilityLabel(String(localized: "System Proxy"))
        }
        .disabled(appModel.proxyRoutingMode != .systemProxy)
        .help(
          appModel.proxyRoutingMode == .systemProxy
            ? String(localized: "System Proxy")
            : String(localized: "System Proxy requires System Proxy routing.")
        )

        Divider()

        MenuBarControlRow(title: String(localized: "Run Mode"), systemImage: "slider.horizontal.3") {
          MenuBarPopUpSelection(
            selection: appModel.overrides.mode,
            items: { RunMode.allCases.map { PopUpSelectionItem(value: $0, title: $0.displayName, systemImage: $0.menuBarSymbolName) } },
            onSelect: { appModel.requestMode($0) }
          ) {
            Label(
              appModel.overrides.mode.displayName,
              systemImage: appModel.overrides.mode.menuBarSymbolName
            )
          }
        }

        MenuBarControlRow(title: String(localized: "Profile"), systemImage: "rectangle.stack") {
          let activatingID = appModel.profileCoordinator.activatingProfileID
          MenuBarPopUpSelection(
            selection: appModel.profileCoordinator.confirmedProfileID,
            items: {
              appModel.profileStore.profiles.map {
                PopUpSelectionItem(value: $0.id, title: $0.name, systemImage: $0.menuBarSymbolName)
              }
            },
            onSelect: { id in
              if let profile = appModel.profileStore.profiles.first(where: { $0.id == id }) {
                appModel.selectProfile(profile)
              }
            }
          ) {
            if let activatingID, let profile = appModel.profileStore.profiles.first(where: { $0.id == activatingID }) {
              HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(profile.name)
              }
              .accessibilityValue(String(localized: "Applying"))
            } else {
              Label(activeProfileName, systemImage: activeProfileSymbolName)
            }
          }
          .disabled(appModel.profileStore.profiles.isEmpty)
        }

        // Pinned groups are the ones the user asked to see first, so they lead the list.
        if !appModel.pinnedMenuBarProxyGroups.isEmpty {
          MenuBarPinnedGroupsSection(groups: appModel.pinnedMenuBarProxyGroups)
        }

        let groupLayout = MenuBarNodeSelection.GroupRowLayout(groups: nodeSelectorGroups)
        ForEach(groupLayout.flatGroups) { group in
          MenuBarGroupSelectionRow(group: group, systemImage: MenuBarNodeSelection.groupSymbolName)
        }

        if !groupLayout.overflowGroups.isEmpty {
          MenuBarMoreGroupsRow(groups: groupLayout.overflowGroups)
        }

        MenuBarRouteFrontmostSection(groups: appModel.visibleProxyGroups)
      }

      Divider()

      HStack(spacing: 8) {
        Button {
          AppDelegate.showMainWindow()
        } label: {
          Label("Open Main Window", systemImage: "macwindow")
            .frame(maxWidth: .infinity)
        }
        Menu {
          Button(String(localized: "Update Subscription")) { appModel.updateActiveSubscription() }
            .disabled(!(appModel.profileStore.activeProfile?.isSubscription ?? false))
          Button(String(localized: "Update All")) { appModel.updateAllSubscriptions() }
            .disabled(!appModel.profileStore.profiles.contains(where: \.isSubscription))
          Button(String(localized: "Test All Groups")) { appModel.testDelayForAllProxyGroups() }
            .disabled(!appModel.canControlRuntimeProxies || appModel.visibleProxyGroups.isEmpty)
          Button(String(localized: "Update Providers")) {
            appModel.updateAllProxyProviders()
            appModel.updateAllRuleProviders()
          }
          .disabled(!appModel.canControlRuntimeProxies)
          Divider()
          CheckForUpdatesButton(updateController: appUpdateController)
          Divider()
          Button(String(localized: "Quit")) { NSApp.terminate(nil) }
        } label: {
          Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .fixedSize()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(MenuBarPanelLayout.padding)
    .frame(width: MenuBarPanelLayout.width)
    .background(MenuBarPanelVisibility(isVisible: $panelVisible))
  }

  private var activeProfileName: String {
    if appModel.profileCoordinator.confirmedProfileID != nil, let profile = appModel.profileStore.activeProfile {
      return profile.name
    }
    return appModel.profileStore.profiles.isEmpty ? String(localized: "No Profile") : String(localized: "Select Profile")
  }

  private var activeProfileSymbolName: String {
    appModel.profileStore.activeProfile?.menuBarSymbolName ?? "rectangle.stack"
  }

  private var nodeSelectorGroups: [ProxyGroup] {
    MenuBarNodeSelection.selectorGroups(
      from: appModel.visibleProxyGroups,
      runMode: appModel.overrides.mode,
      excludingPinned: appModel.pinnedMenuBarProxyGroups.map(\.name)
    )
  }

  private var primaryActionDisabled: Bool {
    if appModel.canStopRuntime { return false }
    if appModel.dashboardRuntimeState.isStarting { return true }
    return appModel.readinessIssue != nil
  }

  private var primaryActionTitle: String {
    appModel.canStopRuntime ? String(localized: "Stop Core") : String(localized: "Start Core")
  }

  private var primaryActionSymbol: String {
    appModel.canStopRuntime ? "stop.fill" : "play.fill"
  }

  private func runRuntime() {
    guard !primaryActionDisabled else { return }
    if appModel.canStopRuntime {
      appModel.stop()
    } else {
      appModel.start()
    }
  }
}

struct MenuBarRuntimePresentation {
  let title: String
  let detail: String?
  let symbolName: String
  let tint: Color
  let showsTraffic: Bool

  @MainActor
  init(appModel: AppModel) {
    self.init(
      previewRuntimeActive: appModel.previewRuntimeActive,
      dashboardRuntimeState: appModel.launchConnectionTask == nil ? appModel.dashboardRuntimeState : .starting,
      runtimeOwner: appModel.runtimeOwner,
      tunnelCoreRunning: appModel.tunnelCoreRunning,
      isRunning: appModel.isRunning,
      hasActiveProfile: appModel.profileStore.activeProfile != nil,
      missingBundledCore: appModel.readinessIssue == AppError.missingBundledCore.description,
      readinessIssue: appModel.readinessIssue,
      launchFailure: appModel.launchConnectionFailure
    )
  }

  init(
    previewRuntimeActive: Bool = false,
    dashboardRuntimeState: DashboardRuntimeState,
    runtimeOwner: RuntimeOwner,
    tunnelCoreRunning: Bool = false,
    isRunning: Bool = false,
    hasActiveProfile: Bool = true,
    missingBundledCore: Bool = false,
    readinessIssue: String? = nil,
    launchFailure: String? = nil
  ) {
    if let launchFailure {
      title = String(localized: "Auto-Connect Failed")
      detail = launchFailure
      symbolName = "exclamationmark.triangle.fill"
      tint = .red
      showsTraffic = false
      return
    }
    if previewRuntimeActive {
      title = String(localized: "Preview")
      detail = String(localized: "Preview runtime is active.")
      symbolName = "eye"
      tint = .blue
      showsTraffic = false
      return
    }

    switch dashboardRuntimeState {
    case let .crashed(message):
      title = String(localized: "Crashed")
      detail = message
      symbolName = "xmark.octagon.fill"
      tint = .red
      showsTraffic = false
      return
    case .starting:
      title = String(localized: "Starting")
      detail = String(localized: "Core is starting.")
      symbolName = "arrow.triangle.2.circlepath"
      tint = .orange
      showsTraffic = false
      return
    default:
      break
    }

    if runtimeOwner == .networkExtension {
      title = String(localized: "Running NE")
      detail = String(localized: "Network Extension owns transparent proxy routing.")
      symbolName = "network"
      tint = .green
      showsTraffic = true
    } else if tunnelCoreRunning || runtimeOwner == .tunnel {
      title = String(localized: "Running TUN")
      detail = String(localized: "TUN helper owns VPN-style routing.")
      symbolName = "point.topleft.down.curvedto.point.bottomright.up"
      tint = .green
      showsTraffic = true
    } else if isRunning || dashboardRuntimeState.isRunning {
      title = String(localized: "Running")
      detail = String(localized: "User-mode core is running.")
      symbolName = "shield.lefthalf.filled"
      tint = .green
      showsTraffic = true
    } else if !hasActiveProfile {
      title = String(localized: "No Profile")
      detail = String(localized: "Select a profile to start ClashMax.")
      symbolName = "doc.badge.plus"
      tint = .secondary
      showsTraffic = false
    } else if missingBundledCore {
      title = String(localized: "No Core")
      detail = String(localized: "Bundled Mihomo core is unavailable.")
      symbolName = "externaldrive.badge.xmark"
      tint = .red
      showsTraffic = false
    } else if let readinessIssue {
      title = String(localized: "Needs Setup")
      detail = readinessIssue
      symbolName = "exclamationmark.triangle.fill"
      tint = .orange
      showsTraffic = false
    } else {
      title = String(localized: "Stopped")
      detail = String(localized: "Profile and core are ready.")
      symbolName = "shield"
      tint = .secondary
      showsTraffic = false
    }
  }
}

/// Builds the compact upload/download labels shown on the menu bar status item.
///
/// Reuses `TrafficSample.format(_:)` so the units stay consistent with the rest of
/// the app, and keeps the "only while running with live data, and only if the user
/// asked for it" decision in one testable place. Returns `nil` when the menu bar
/// should show its icon alone.
enum MenuBarTrafficStatusLabel {
  struct Lines: Equatable {
    let upload: String
    let download: String
  }

  /// - Parameter speedVisible: the Settings preference from issue #29. It gates the
  ///   status item only; the panel's traffic section and the polling behind it are
  ///   deliberately untouched.
  static func lines(
    speedVisible: Bool = true,
    showsTraffic: Bool,
    hasTrafficData: Bool,
    sample: TrafficSample
  ) -> Lines? {
    guard speedVisible, showsTraffic, hasTrafficData else { return nil }
    return Lines(
      upload: "↑\(compact(sample.upload))",
      download: "↓\(compact(sample.download))"
    )
  }

  static func text(
    speedVisible: Bool = true,
    showsTraffic: Bool,
    hasTrafficData: Bool,
    sample: TrafficSample
  ) -> String? {
    let statusLines = lines(
      speedVisible: speedVisible,
      showsTraffic: showsTraffic,
      hasTrafficData: hasTrafficData,
      sample: sample
    )
    guard let statusLines else { return nil }
    return "\(statusLines.upload)\n\(statusLines.download)"
  }

  /// Reuses `TrafficSample.format` so the menu bar units stay consistent with the
  /// rest of the app, then strips the internal number/unit spacing so the status
  /// item keeps narrow rows (Discussion #20). This is the
  /// same unit rule, not a second one.
  private static func compact(_ bytesPerSecond: Int) -> String {
    TrafficSample.format(bytesPerSecond).replacingOccurrences(of: " ", with: "")
  }
}

/// Single row that merges the former "Proxy Routing" picker and the "Quick" icon
/// strip into one control. Each option is an icon plus a short label (System / TUN
/// / NE) and selecting one calls the same `appModel.requestProxyRoutingMode(_:)`
/// the quick buttons used, so the proxy state machine, TUN/NE/System Proxy
/// behavior, and runtime config are unchanged. Internal (not private) so layout
/// tests can render it directly.
struct MenuBarProxyModeSelector: View {
  @Environment(AppModel.self) private var appModel

  var body: some View {
    MenuBarControlRow(
      title: String(localized: "Traffic Capture"),
      systemImage: appModel.proxyRoutingMode.symbolName
    ) {
      HStack(spacing: 8) {
        ForEach(ProxyRoutingMode.allCases) { mode in
          Button {
            appModel.requestProxyRoutingMode(mode)
          } label: {
            MenuBarProxyModeOptionLabel(mode: mode)
          }
          .buttonStyle(.borderless)
          .foregroundStyle(appModel.proxyRoutingMode == mode ? Color.accentColor : Color.secondary)
          .help(mode.displayName)
        }
      }
    }
  }
}

/// Trailing label for one proxy-mode option: the routing mode's icon and a short,
/// fixed abbreviation. The enclosing button tints it (accent when selected,
/// secondary otherwise), matching the old quick-button highlight. The labels stay
/// English so they read the same in both locales. Internal so layout tests can
/// size the row without an `AppModel`.
struct MenuBarProxyModeOptionLabel: View {
  let mode: ProxyRoutingMode

  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: mode.symbolName)
      Text(verbatim: MenuBarProxyModeOptionLabel.shortLabel(for: mode))
    }
    .font(.caption)
    .lineLimit(1)
    .fixedSize()
  }

  static func shortLabel(for mode: ProxyRoutingMode) -> String {
    switch mode {
    case .systemProxy: "System"
    case .tun: "TUN"
    case .neProxy: "NE"
    }
  }
}

/// Decides which proxy groups the menu bar node-selection popup offers.
///
/// Mirrors the proxies page: only Selector groups accept manual selection, and
/// the built-in GLOBAL group is only actionable while Mihomo runs in global
/// mode. Groups without selectable nodes would render an empty menu, so they
/// are dropped as well. Profile order is preserved.
enum MenuBarNodeSelection {
  static let globalGroupName = "GLOBAL"

  /// Stable fallback symbol for a selector-group row. The runtime model does not
  /// expose a per-group icon yet (Discussion #20 treats icons as non-blocking), so
  /// this reuses the glyph the Proxies navigator already uses for selectable groups.
  static let groupSymbolName = "point.3.connected.trianglepath.dotted"

  /// How many selector groups get a row of their own. The rest share one "More Proxy Groups" menu, so
  /// a profile with dozens of groups cannot push the System Proxy switch, the footer buttons and Quit
  /// below the bottom of the screen — the panel is a plain VStack with no scroll view.
  static let flatGroupLimit = 4

  /// The selector groups split into rows and overflow, both in the order given (profile order).
  struct GroupRowLayout: Equatable {
    let flatGroups: [ProxyGroup]
    let overflowGroups: [ProxyGroup]

    init(groups: [ProxyGroup], flatLimit: Int = MenuBarNodeSelection.flatGroupLimit) {
      let limit = max(0, flatLimit)
      flatGroups = Array(groups.prefix(limit))
      overflowGroups = Array(groups.dropFirst(limit))
    }
  }

  static func selectorGroups(
    from groups: [ProxyGroup],
    runMode: RunMode,
    excludingPinned pinnedNames: [String] = []
  ) -> [ProxyGroup] {
    let pinned = Set(pinnedNames.map { $0.lowercased() })
    return groups.filter { group in
      guard group.allowsManualProxySelection else { return false }
      guard group.nodes.contains(where: \.isSelectable) else { return false }
      if pinned.contains(group.name.lowercased()) { return false }
      if group.name == globalGroupName {
        return runMode == .global
      }
      return true
    }
  }

  static func currentSelectionLabel(for group: ProxyGroup, isCoreRunning: Bool = false) -> String {
    group.displayedSelectionName(isCoreRunning: isCoreRunning) ?? String(localized: "Select")
  }

  /// Title for a node row inside a group menu: the node name plus its delay,
  /// reusing `ProxyDelayDisplay`. The `Unknown` state is omitted so large node
  /// menus stay readable; measured/testing/timeout/error are always shown.
  static func nodeMenuTitle(for node: ProxyNode) -> String {
    let state = node.resolvedDelayState
    if case .unknown = state {
      return node.name
    }
    return "\(node.name) · \(ProxyDelayDisplay(state: state).label)"
  }
}

/// One flat row per manually-selectable group. Replaces the old nested
/// "Node Selection" entry so each group's current node and node list are one
/// click closer (Discussion #20). Node lists stay inside a native `Menu` so a
/// group with hundreds of nodes still scrolls natively.
private struct MenuBarGroupSelectionRow: View {
  @Environment(AppModel.self) private var appModel
  let group: ProxyGroup
  let systemImage: String

  var body: some View {
    MenuBarControlRow(title: group.name, systemImage: systemImage) {
      MenuBarPopUpSelection(
        selection: group.selected,
        items: {
          group.nodes.filter(\.isSelectable).map {
            PopUpSelectionItem(value: $0.name, title: MenuBarNodeSelection.nodeMenuTitle(for: $0))
          }
        },
        onSelect: { name in
          guard let node = group.nodes.first(where: { $0.name == name && $0.isSelectable }) else { return }
          appModel.selectProxy(group: group, node: node)
        }
      ) {
        MenuBarGroupSelectionLabel(
          selectedNode: MenuBarNodeSelection.currentSelectionLabel(for: group, isCoreRunning: appModel.isCoreRunning)
        )
      }
      .disabled(!appModel.canSelectProxyNodesFromMenuBar || group.nodes.filter(\.isSelectable).isEmpty)
    }
  }
}

/// The selector groups past `MenuBarNodeSelection.flatGroupLimit`, one submenu each. A submenu holds
/// the same node buttons a group row does, so selection, the checkmark and the delays match.
private struct MenuBarMoreGroupsRow: View {
  @Environment(AppModel.self) private var appModel
  let groups: [ProxyGroup]

  var body: some View {
    MenuBarControlRow(title: String(localized: "More Proxy Groups"), systemImage: "ellipsis.circle") {
      MenuBarSelectionMenu {
        ForEach(groups) { group in
          Menu {
            MenuBarGroupNodeButtons(group: group)
          } label: {
            Text(verbatim: "\(group.name) · \(MenuBarNodeSelection.currentSelectionLabel(for: group, isCoreRunning: appModel.isCoreRunning))")
          }
          .disabled(!appModel.canSelectProxyNodesFromMenuBar)
        }
      } value: {
        Text(String(localized: "\(groups.count) more"))
      }
    }
  }
}

private struct MenuBarGroupNodeButtons: View {
  @Environment(AppModel.self) private var appModel
  let group: ProxyGroup

  var body: some View {
    ForEach(group.nodes.filter(\.isSelectable)) { node in
      Button {
        appModel.selectProxy(group: group, node: node)
      } label: {
        Label(
          MenuBarNodeSelection.nodeMenuTitle(for: node),
          systemImage: node.name == group.selected ? "checkmark.circle.fill" : "circle"
        )
      }
    }
  }
}

private struct MenuBarPinnedGroupsSection: View {
  let groups: [ProxyGroup]

  var body: some View {
    VStack(spacing: 7) {
      ForEach(groups.prefix(MenuBarPinnedGroupSettings.maximumPinnedGroups)) { group in
        MenuBarGroupSelectionRow(group: group, systemImage: "pin.fill")
      }
    }
  }
}

struct MenuBarHeader: View {
  let runtime: MenuBarRuntimePresentation
  let profileName: String
  let ownerName: String

  var body: some View {
    HStack(spacing: 8) {
      ZStack {
        Circle()
          .fill(runtime.tint.opacity(0.16))
        Image("ClashMaxMonoLogo")
          .renderingMode(.template)
          .resizable()
          .scaledToFit()
          .frame(width: 15, height: 15)
          .foregroundStyle(runtime.tint)
      }
      .frame(width: 26, height: 26)

      VStack(alignment: .leading, spacing: 2) {
        Text("ClashMax")
          .font(.headline)
          .lineLimit(1)

        Text(profileName)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .help(profileName)

        Text(String(format: String(localized: "Owner: %@"), ownerName))
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }
      .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      .layoutPriority(1)

      Spacer(minLength: 6)

      Text(runtime.title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(runtime.tint)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(runtime.tint.opacity(0.12), in: Capsule())
    }
  }
}

struct MenuBarStatusMessage: View {
  let runtime: MenuBarRuntimePresentation

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(runtime.title)
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)

      if let detail = runtime.detail, !detail.isEmpty {
        Text(detail)
          .help(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(7)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: MenuBarPanelLayout.statusCornerRadius, style: .continuous))
  }
}

// MenuBarExtra can keep its content mounted while the panel is ordered out.
// Observe the hosting window itself, independently of the main window's scene phase.
struct MenuBarPanelVisibility: NSViewRepresentable {
  @Binding var isVisible: Bool

  func makeNSView(context: Context) -> Probe { Probe() }

  func updateNSView(_ view: Probe, context: Context) {
    view.visibility = $isVisible
  }

  final class Probe: NSView {
    var visibility: Binding<Bool>?
    private var orderObservation: NSKeyValueObservation?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
      // Ordering the panel on screen can precede its first occlusion notification by several frames.
      orderObservation = window?.observe(\.isVisible) { [weak self] _, _ in
        self?.refreshVisibility()
      }
      if let window {
        center.addObserver(self, selector: #selector(occlusionDidChange(_:)),
                           name: NSWindow.didChangeOcclusionStateNotification, object: window)
      }
      refreshVisibility()
    }

    @objc private func occlusionDidChange(_ notification: Notification) {
      refreshVisibility(checkOcclusion: true)
    }

    private nonisolated func refreshVisibility(checkOcclusion: Bool = false) {
      // Window attachment can happen during a SwiftUI update. Read the final state next turn.
      DispatchQueue.main.async { [weak self] in
        guard let self, let visibility else { return }
        let visible = window?.isVisible == true && (!checkOcclusion || window?.occlusionState.contains(.visible) == true)
        if visibility.wrappedValue != visible { visibility.wrappedValue = visible }
      }
    }
  }
}

struct MenuBarInfoRow: View {
  let title: String
  let value: String
  let systemImage: String

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: systemImage)
        .foregroundStyle(.secondary)
        .frame(width: 15)

      Text(title)
        .foregroundStyle(.secondary)

      Spacer(minLength: 6)

      Text(value)
        .fontWeight(.medium)
        .lineLimit(1)
        .truncationMode(.middle)
        // The row carries the traffic rate, which mihomo re-reports once a
        // second. Rolling the digits keeps the number as calm as the chart
        // below it instead of snapping a new string into place every tick.
        .contentTransition(.numericText())
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: value)
    }
    .font(.caption)
  }
}

struct MenuBarTrafficSection: View {
  let sample: TrafficSample
  let history: [TrafficSample]
  let sampleCount: Int

  static func live(in runtimeData: RuntimeDataStore, panelVisible: Bool) -> Self? {
    guard panelVisible else { return nil }
    return Self(
      sample: runtimeData.trafficSample,
      history: runtimeData.trafficHistory,
      sampleCount: runtimeData.trafficSampleCount
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      MenuBarInfoRow(
        title: String(localized: "Traffic"),
        value: valueLabel,
        systemImage: "arrow.up.arrow.down"
      )

      TrafficSparkline(
        samples: chartSamples,
        sampleCount: sampleCount,
        inset: 4,
        downloadLineWidth: 1.8,
        uploadLineWidth: 1.6,
        baselineOpacity: 0.16
      )
      .frame(height: MenuBarPanelLayout.trafficChartHeight)
      .accessibilityLabel(Text("Traffic"))
      .accessibilityValue(Text(valueLabel))
    }
  }

  private var valueLabel: String {
    history.isEmpty ? String(localized: "Waiting for runtime data") : sample.shortLabel
  }

  private var chartSamples: [TrafficSample] {
    history.isEmpty ? Self.emptyChartSamples : history
  }

  private static let emptyChartSamples = Array(repeating: TrafficSample.zero, count: 6)
}

struct MenuBarControlRow<Control: View>: View {
  let title: String
  let systemImage: String
  @ViewBuilder var control: Control

  var body: some View {
    HStack(spacing: 6) {
      Label(title, systemImage: systemImage)
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        // Group names get about 120pt here; the tooltip is the only way to read a truncated one.
        .help(title)

      control
        .controlSize(.small)
        .layoutPriority(1)
    }
  }
}

/// Value shown by a group-selection row's `MenuBarSelectionMenu`: the current
/// node's name, nothing else. The row used to carry a compact delay chip too, but
/// inside the fixed control column that chip only ate the name's characters — a
/// collapsed row read `[vless]...Nano Unknown` where the name is what identifies
/// the selection. Per-node delays live in the expanded node menu instead, where
/// there is room for them (`MenuBarNodeSelection.nodeMenuTitle`). The name keeps
/// middle truncation so a long subscription alias still shows both its prefix tag
/// and the part that distinguishes it.
struct MenuBarGroupSelectionLabel: View {
  let selectedNode: String

  var body: some View {
    Text(selectedNode)
      .lineLimit(1)
      .truncationMode(.middle)
      .help(selectedNode)
  }
}

struct MenuBarFooterButtonLabel: View {
  let title: LocalizedStringKey
  let systemImage: String

  var body: some View {
    Label(title, systemImage: systemImage)
      .lineLimit(1)
      .truncationMode(.tail)
      .minimumScaleFactor(0.78)
      .frame(minWidth: MenuBarPanelLayout.footerButtonMinWidth, maxWidth: .infinity)
  }
}

private extension AppModel {
  /// Same gate the proxies page uses for node selection: live runtime control,
  /// or offline preview selection that is persisted for the next start.
  var canSelectProxyNodesFromMenuBar: Bool {
    canControlRuntimeProxies || canSelectProxyOffline
  }
}

extension RuntimeOwner {
  var menuBarDisplayName: String {
    switch self {
    case .stopped:
      String(localized: "Stopped")
    case .user:
      String(localized: "User Mode")
    case .tunnel:
      String(localized: "TUN Helper")
    case .networkExtension:
      String(localized: "NE Proxy")
    case .preview:
      String(localized: "Preview")
    }
  }
}

private extension RunMode {
  var menuBarSymbolName: String {
    switch self {
    case .rule:
      "list.bullet.rectangle"
    case .global:
      "globe"
    case .direct:
      "arrow.right.circle"
    }
  }
}

private extension Profile {
  var menuBarSymbolName: String {
    isSubscription ? "arrow.triangle.2.circlepath.circle" : "doc.text"
  }
}

/// The panel's one trailing control: a menu drawn as a fixed-width popup button.
/// Run Mode, Profile, and every proxy-group selector share its bezel and width
/// (through `MenuBarPopUpSelection`), so the rows line up on both edges and no
/// value can widen its row.
///
/// It is deliberately not a stock `Picker`/`Menu` bezel. A macOS popup button
/// sizes itself to its own content and a SwiftUI frame can only *compress* it,
/// never stretch it — measured: `.frame(width:)` leaves a short picker at its
/// intrinsic width and centers it, and a `Menu` discards its label's layout
/// entirely (an overlong node name grew the bezel instead of truncating). Routing
/// the menu through a custom `ButtonStyle` is what moves the layout from AppKit
/// back into SwiftUI, which is where the shared width becomes ours to set.
///
/// The pull-down form is kept only for a row whose menu nests submenus (More Proxy Groups); a
/// one-of-many row uses `MenuBarPopUpSelection`, the same control opening a native pop-up menu.
struct MenuBarSelectionMenu<Content: View, Value: View>: View {
  @ViewBuilder var content: Content
  @ViewBuilder var value: Value

  var body: some View {
    Menu {
      content
    } label: {
      MenuBarSelectionValue { value }
    }
    .menuStyle(.button)
    .buttonStyle(MenuBarSelectionMenuStyle())
    .menuIndicator(.hidden)
    .frame(width: MenuBarPanelLayout.trailingControlWidth)
  }
}

/// `MenuBarSelectionMenu`'s fixed-width control for a one-of-many choice: the menu opens over the
/// control with the current value checked, as a native pop-up button's does, instead of dropping
/// below it.
struct MenuBarPopUpSelection<Selection: Hashable, Value: View>: View {
  let selection: Selection?
  let items: () -> [PopUpSelectionItem<Selection>]
  let onSelect: (Selection) -> Void
  @ViewBuilder var value: Value

  var body: some View {
    PopUpSelectionButton(selection: selection, items: items, onSelect: onSelect) {
      MenuBarSelectionValue { value }
    }
    .buttonStyle(MenuBarSelectionMenuStyle())
    .frame(width: MenuBarPanelLayout.trailingControlWidth)
  }
}

private struct MenuBarSelectionValue<Value: View>: View {
  @ViewBuilder var value: Value

  var body: some View {
    HStack(spacing: 4) {
      value
        .lineLimit(1)

      Spacer(minLength: 2)

      Image(systemName: "chevron.up.chevron.down")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
    }
    .font(.subheadline)
  }
}

/// Draws the popup-button bezel `MenuBarSelectionMenu` needs. Being a custom
/// style is the point — see that type — so keep the frame/padding here rather
/// than reaching for a stock bordered style.
private struct MenuBarSelectionMenuStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    Bezel(configuration: configuration)
  }

  private struct Bezel: View {
    @Environment(\.isEnabled) private var isEnabled
    let configuration: ButtonStyleConfiguration

    private var shape: RoundedRectangle {
      RoundedRectangle(cornerRadius: MenuBarPanelLayout.trailingControlCornerRadius, style: .continuous)
    }

    var body: some View {
      configuration.label
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary, in: shape)
        .contentShape(shape)
        .opacity(opacity)
    }

    private var opacity: Double {
      guard isEnabled else { return 0.45 }
      return configuration.isPressed ? 0.75 : 1
    }
  }
}
