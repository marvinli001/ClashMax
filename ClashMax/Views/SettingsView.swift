import AppKit
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

enum SettingsCategory: String, CaseIterable, Identifiable {
  case general, shortcuts, runtime, subscriptions, system, maintenance
  var id: String { rawValue }

  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .shortcuts: String(localized: "Shortcuts")
    case .runtime: String(localized: "Runtime & Network")
    case .subscriptions: String(localized: "Subscriptions & Rules")
    case .system: String(localized: "System Integration")
    case .maintenance: String(localized: "Maintenance")
    }
  }

  var symbolName: String {
    switch self {
    case .general: "switch.2"
    case .shortcuts: "keyboard"
    case .runtime: "network"
    case .subscriptions: "arrow.triangle.2.circlepath"
    case .system: "checkmark.shield"
    case .maintenance: "wrench.and.screwdriver"
    }
  }
}

struct SettingsSearchEntry: Identifiable, Equatable {
  let category: SettingsCategory
  let title: String
  var localizedTitle: String { NSLocalizedString(title, comment: "") }
  var id: String { category.rawValue + ":" + title }

  static let all: [SettingsSearchEntry] = [
    .init(category: .general, title: "Appearance"),
    .init(category: .general, title: "Language"),
    .init(category: .general, title: "Menu Bar Traffic Speed"),
    .init(category: .general, title: "Launch at Login"),
    .init(category: .general, title: "Auto-Connect on Launch"),
    .init(category: .general, title: "Silent Start"),
    .init(category: .general, title: "Login Item Status"),
    .init(category: .shortcuts, title: "Shortcuts"),
    .init(category: .runtime, title: "Mixed Port"),
    .init(category: .runtime, title: "Controller Port"),
    .init(category: .runtime, title: "Allow LAN"),
    .init(category: .runtime, title: "IPv6"),
    .init(category: .runtime, title: "Enable DNS Override"),
    .init(category: .runtime, title: "Delay Test Mode"),
    .init(category: .runtime, title: "Log Level"),
    .init(category: .runtime, title: "Unified Delay"),
    .init(category: .subscriptions, title: "User Agent"),
    .init(category: .subscriptions, title: "Request Timeout"),
    .init(category: .subscriptions, title: "Use Local Clash Proxy"),
    .init(category: .subscriptions, title: "Use System Proxy"),
    .init(category: .subscriptions, title: "Ignore TLS Errors"),
    .init(category: .subscriptions, title: "Automatic Updates"),
    .init(category: .subscriptions, title: "Default Subscription Interval"),
    .init(category: .subscriptions, title: "Background Check Interval"),
    .init(category: .subscriptions, title: "Retry Backoff Cap"),
    .init(category: .subscriptions, title: "Notify Update Failures"),
    .init(category: .subscriptions, title: "Rule Overlay"),
    .init(category: .subscriptions, title: "Geo Databases"),
    .init(category: .system, title: "Proxy Routing"),
    .init(category: .system, title: "Network Policies"),
    .init(category: .system, title: "TUN Helper"),
    .init(category: .system, title: "System Extension"),
    .init(category: .system, title: "NE Diagnostics"),
    .init(category: .system, title: "Transparent Proxy Status"),
    .init(category: .maintenance, title: "Local Backup"),
    .init(category: .maintenance, title: "App Package"),
    .init(category: .maintenance, title: "Bundled Core"),
  ]

  static func matches(_ query: String) -> [SettingsSearchEntry] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return all.filter { $0.localizedTitle.localizedCaseInsensitiveContains(query) || $0.title.localizedCaseInsensitiveContains(query) || $0.category.title.localizedCaseInsensitiveContains(query) }
  }
}

struct SettingsView: View {
  @Environment(AppModel.self) private var appModel
  @Environment(PersistedSettingsStore.self) private var settings
  @Environment(AppUpdateController.self) private var appUpdateController
  private let bundledCoreInfo: BundledCoreInfo
  @State private var isRuleOverlayPresented = false
  @State private var isGeoDatabasePresented = false
  @State private var isApplyingRuleOverlay = false
  @State private var ruleOverlayApplyError: String?
  @State private var isNetworkPoliciesPresented = false
  @State private var isBackupExportPresented = false
  @State private var isBackupRestorePresented = false
  /// Fourteen bindings most people never touch; folded until asked for, so the page stays short.
  @State private var isShortcutsExpanded = true
  @State private var category: SettingsCategory = .general
  @State private var settingsSearch = ""
  @State private var searchTarget: SettingsSearchEntry?

  init(bundledCoreInfo: BundledCoreInfo = BundledCoreInfo()) {
    self.bundledCoreInfo = bundledCoreInfo
  }

  /// Commit the rule overlay draft. Kept out of `body` so the popover only ever holds a synchronous
  /// closure (an `async` one stored on a `View` crashes the compiler in IRGen).
  private func applyGlobalRuleOverlay(_ draft: RuleOverlaySettings) {
    guard !isApplyingRuleOverlay else { return }
    isApplyingRuleOverlay = true
    ruleOverlayApplyError = nil
    Task {
      let didApply = await appModel.updateGlobalRuleOverlay(draft)
      isApplyingRuleOverlay = false
      if didApply {
        isRuleOverlayPresented = false
      } else {
        // Keep the popover open with the draft intact: a rejected overlay is still work in progress.
        ruleOverlayApplyError = appModel.lastError
      }
    }
  }

  var body: some View {
    AdaptivePage(title: "Settings") {
      EmptyView()
    } content: {
      HStack(alignment: .top, spacing: 0) {
        settingsNavigation
          .frame(width: 184)
        Divider()
        ScrollViewReader { proxy in
          settingsForm
            .task(id: searchTarget?.id) {
              guard let searchTarget else { return }
              await Task.yield()
              proxy.scrollTo(searchTarget.title, anchor: .top)
            }
        }
      }
    }
    .sheet(isPresented: $isBackupExportPresented) {
      BackupExportSheet(
        onCancel: { isBackupExportPresented = false },
        onExport: { includeSecrets, password, passwordConfirmation in
          isBackupExportPresented = false
          appModel.exportBackup(
            includeSecrets: includeSecrets,
            password: password,
            passwordConfirmation: passwordConfirmation
          )
        }
      )
    }
    .sheet(isPresented: $isBackupRestorePresented, onDismiss: {
      appModel.clearPendingBackupRestore()
    }) {
      BackupRestoreSheet(
        onCancel: {
          appModel.clearPendingBackupRestore()
          isBackupRestorePresented = false
        },
        onRestoreFinished: {
          isBackupRestorePresented = false
        }
      )
      .environment(appModel)
    }
  }

  private var settingsForm: some View {
    @Bindable var settings = settings
    return
      Form {
        if category == .general {
          Section("General") {
            SettingsToggleRow(
              "Menu Bar Traffic Speed",
              description: "Show live upload and download speeds next to the menu bar icon.",
              isOn: Binding(
                get: { appModel.menuBarTrafficSpeedVisible },
                set: { appModel.setMenuBarTrafficSpeedVisible($0) }
              )
            )
            .help("Turning this off leaves only the ClashMax icon in the menu bar. Traffic monitoring and the menu bar panel's traffic chart are unaffected.")
            SettingsControlRow("Appearance", description: "Choose the app color scheme.") {
              Picker("Appearance", selection: $settings.appTheme) {
                ForEach(AppTheme.allCases) { theme in
                  Text(theme.displayName).tag(theme)
                }
              }
              .labelsHidden()
              .pickerStyle(.segmented)
              .frame(width: 220, alignment: .trailing)
            }
            SettingsControlRow(
              "Language",
              description: String(
                format: String(localized: "Current app language: %@. Change per-app language in macOS Language & Region, then reopen ClashMax if needed."),
                AppLocalization.currentLanguageDisplayName
              )
            ) {
              Button {
                AppLocalization.openLanguageAndRegionSettings()
              } label: {
                Label("Open Language & Region", systemImage: "globe")
              }
              .help("Open System Settings > General > Language & Region.")
            }
          }
        }

        if category == .maintenance {
          Section("Backup & Restore") {
            SettingsControlRow("Local Backup", description: backupRestoreDescription) {
              HStack(spacing: 8) {
                Button {
                  isBackupExportPresented = true
                } label: {
                  Label("Export", systemImage: "square.and.arrow.up")
                }

                Button {
                  isBackupRestorePresented = true
                } label: {
                  Label("Restore", systemImage: "arrow.clockwise")
                }
                .disabled(appModel.isCoreRunning)
                .help("Stop the core before restoring a backup.")
              }
            }
          }

          Section("Updates") {
            UpdateVersionRow(
              title: "App Package",
              description: appUpdateController.statusMessage,
              version: appUpdateController.versionSummary
            ) {
              CheckForUpdatesButton(updateController: appUpdateController)
            }

            UpdateVersionRow(
              title: "Bundled Core",
              description: bundledCoreInfo.statusMessage,
              version: bundledCoreInfo.versionSummary
            )
          }
        }

        if category == .general {
          Section("Launch") {
            SettingsToggleRow(
              "Launch at Login",
              description: "Register ClashMax as a macOS login item.",
              isOn: Binding(
                get: { settings.launchSettings.launchAtLogin },
                set: { appModel.setLaunchAtLogin($0) }
              )
            )

            SettingsToggleRow(
              "Auto-Connect on Launch",
              description: "Automatically start the proxy using the selected profile and routing mode when ClashMax launches.",
              isOn: Binding(
                get: { settings.launchSettings.autoConnectOnLaunch },
                set: { settings.setAutoConnectOnLaunch($0) }
              )
            )

            SettingsToggleRow(
              "Silent Start",
              description: "Start at login without showing the main window; ClashMax stays in the menu bar.",
              isOn: Binding(
                get: { settings.launchSettings.silentStart },
                set: { appModel.setSilentStart($0) }
              )
            )
            .help("Applies to login-item startup only. Opening ClashMax yourself always shows the main window.")

            SettingsControlRow("Login Item Status", description: settings.launchSettings.statusMessage) {
              Button {
                appModel.openLoginItemsSettings()
              } label: {
                Label("Open Login Items", systemImage: "gearshape")
              }
              .help("Open System Settings > General > Login Items & Extensions.")
            }
          }
        }

        if category == .shortcuts {
          Section(isExpanded: $isShortcutsExpanded) {
            GlobalShortcutSettingsView(
              settings: $settings.globalShortcutSettings,
              registrationStatus: appModel.shortcutRegistrationStatus
            ).id("Shortcuts")
          } header: {
            Text("Shortcuts")
          }
        }

        if category == .runtime {
          Section("Runtime") {
            PortControl(
              title: "Mixed Port",
              description: "HTTP and SOCKS inbound port used by Mihomo.",
              value: Binding(
                get: { settings.overrides.mixedPort },
                set: { appModel.setMixedPort($0) }
              )
            )
            PortControl(
              title: "Controller Port",
              description: "Local controller API port bound to 127.0.0.1.",
              value: Binding(
                get: { settings.externalControllerSettings.port },
                set: { port in
                  var controllerSettings = settings.externalControllerSettings
                  controllerSettings.port = port
                  _ = appModel.updateExternalControllerSettings(controllerSettings)
                }
              )
            )
            SettingsToggleRow(
              "Allow LAN",
              description: "Allow devices on this LAN to use the proxy port.",
              isOn: Binding(
                get: { settings.overrides.allowLan },
                set: { appModel.setAllowLAN($0) }
              )
            )
            SettingsToggleRow(
              "IPv6",
              description: "Enable Mihomo IPv6 support in the runtime profile.",
              isOn: Binding(
                get: { appModel.ipv6Enabled },
                set: { appModel.setIPv6Enabled($0) }
              )
            )
            SettingsToggleRow(
              "Enable DNS Override",
              description: "Write app-managed DNS options into the runtime profile.",
              isOn: Binding(
                get: { settings.overrides.dnsEnabled ?? false },
                set: { appModel.setDNSOverrideEnabled($0) }
              )
            )
            SettingsControlRow("Delay Test Mode", description: settings.delayTestSettings.mode.description) {
              Picker(
                "Delay Test Mode",
                selection: Binding(
                  get: { settings.delayTestSettings.mode },
                  set: { newValue in
                    var delaySettings = settings.delayTestSettings
                    delaySettings.mode = newValue
                    appModel.updateDelayTestSettings(delaySettings)
                  }
                )
              ) {
                ForEach(DelayTestMode.allCases) { mode in
                  Text(mode.displayName).tag(mode)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .frame(width: 180, alignment: .trailing)
            }
            SettingsToggleRow(
              "Unified Delay",
              description: "Measure a second handshake and report that one, so the figure excludes first-connection setup. Mihomo URL mode has the core do it; Ping mode sends the second probe from ClashMax.",
              isOn: Binding(
                get: { settings.delayTestSettings.unifiedDelay },
                set: { newValue in
                  var delaySettings = settings.delayTestSettings
                  delaySettings.unifiedDelay = newValue
                  appModel.updateDelayTestSettings(delaySettings)
                }
              )
            )
            ExternalControlSettingsRow()
            SettingsControlRow("Log Level", description: "Runtime logging verbosity.") {
              Picker("Log Level", selection: Binding(
                get: { settings.overrides.logLevel },
                set: { appModel.setLogLevel($0) }
              )) {
                Text("Info").tag("info")
                Text("Warning").tag("warning")
                Text("Error").tag("error")
                Text("Debug").tag("debug")
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .frame(width: 120, alignment: .trailing)
            }
            if let message = appModel.runtimeSettingsApplyStatusMessage {
              Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }

        if category == .subscriptions {
          Section("Subscriptions") {
            SettingsControlRow(
              "User Agent",
              description: "Client identity sent when fetching subscription profiles."
            ) {
              TextField(
                "User Agent",
                text: Binding(
                  get: { settings.subscriptionFetchSettings.userAgent },
                  set: { settings.subscriptionFetchSettings.userAgent = $0 }
                )
              )
              .textFieldStyle(.roundedBorder)
              .frame(width: 220, alignment: .trailing)
            }
            SettingsControlRow(
              "Request Timeout",
              description: "Network timeout used for each subscription fetch attempt."
            ) {
              NumberStepperField(
                accessibilityLabel: "Request Timeout",
                value: Binding(
                  get: { settings.subscriptionFetchSettings.timeoutSeconds },
                  set: { settings.subscriptionFetchSettings.timeoutSeconds = $0 }
                ),
                range: SubscriptionFetchSettings.minimumTimeoutSeconds...SubscriptionFetchSettings.maximumTimeoutSeconds,
                step: 5
              )
            }
            SettingsToggleRow(
              "Use Local Clash Proxy",
              description: "Retry failed direct fetches through ClashMax's current mixed-port on 127.0.0.1.",
              isOn: $settings.subscriptionFetchSettings.useLocalClashProxy
            )
            SettingsToggleRow(
              "Use System Proxy",
              description: "Retry failed subscription fetches through the current macOS proxy settings.",
              isOn: $settings.subscriptionFetchSettings.useSystemProxy
            )
            SettingsToggleRow(
              "Ignore TLS Errors",
              description: "Allow subscription servers with invalid certificates. Use only for trusted panels.",
              isOn: $settings.subscriptionFetchSettings.allowsInsecureTLS
            )
            SettingsToggleRow(
              "Automatic Updates",
              description: "Refresh subscriptions using per-profile policy, remote metadata, and the global fallback interval.",
              isOn: $settings.subscriptionFetchSettings.automaticUpdatesEnabled
            )
            SettingsControlRow(
              "Default Subscription Interval",
              description: "Fallback interval used when a subscription does not publish profile-update-interval."
            ) {
              NumberStepperField(
                accessibilityLabel: "Default Subscription Interval",
                value: Binding(
                  get: { settings.subscriptionFetchSettings.defaultUpdateIntervalMinutes },
                  set: { settings.subscriptionFetchSettings.defaultUpdateIntervalMinutes = SubscriptionUpdatePolicy.normalizedInterval($0) }
                ),
                range: SubscriptionUpdatePolicy.minimumIntervalMinutes...SubscriptionUpdatePolicy.maximumIntervalMinutes,
                step: 60
              )
            }
            SettingsControlRow(
              "Background Check Interval",
              description: "How often ClashMax wakes to check whether any subscription is due."
            ) {
              NumberStepperField(
                accessibilityLabel: "Background Check Interval",
                value: Binding(
                  get: { settings.subscriptionFetchSettings.backgroundCheckIntervalMinutes },
                  set: { settings.subscriptionFetchSettings.backgroundCheckIntervalMinutes = SubscriptionUpdatePolicy.normalizedInterval($0) }
                ),
                range: SubscriptionUpdatePolicy.minimumIntervalMinutes...SubscriptionUpdatePolicy.maximumIntervalMinutes,
                step: 30
              )
            }
            SettingsControlRow(
              "Retry Backoff Cap",
              description: "Maximum delay after repeated subscription update failures."
            ) {
              NumberStepperField(
                accessibilityLabel: "Retry Backoff Cap",
                value: Binding(
                  get: { settings.subscriptionFetchSettings.retryCapMinutes },
                  set: { settings.subscriptionFetchSettings.retryCapMinutes = SubscriptionUpdatePolicy.normalizedInterval($0) }
                ),
                range: SubscriptionUpdatePolicy.minimumIntervalMinutes...SubscriptionUpdatePolicy.maximumIntervalMinutes,
                step: 30
              )
            }
            SettingsToggleRow(
              "Notify Update Failures",
              description: "Show a macOS notification when automatic subscription refresh fails.",
              isOn: $settings.subscriptionFetchSettings.notifyOnUpdateFailure
            )
          }

          Section("Rules") {
            if appModel.lastRuntimeApplyOutcome != nil {
              RuntimeApplyOutcomeBanner()
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
            SettingsControlRow("Rule Overlay", description: settings.ruleOverlaySettings.summary) {
              Button {
                isRuleOverlayPresented = true
              } label: {
                Label("Configure", systemImage: "slider.horizontal.3")
              }
              .popover(isPresented: $isRuleOverlayPresented, arrowEdge: .bottom) {
                RuleOverlayDraftPopover(
                  baseline: settings.ruleOverlaySettings,
                  pendingSummary: appModel.runtimeApplyMode(for: .rules).pendingSummary,
                  isApplying: isApplyingRuleOverlay,
                  errorMessage: ruleOverlayApplyError
                ) { draft in
                  applyGlobalRuleOverlay(draft)
                }
                .frame(width: 560)
                .padding(18)
              }
            }

            // Geo data is what GEOSITE/GEOIP rules match against, so it belongs with the rules rather
            // than with the network plumbing (roadmap B5).
            SettingsControlRow("Geo Databases", description: settings.geoDatabaseSettings.summary) {
              Button {
                isGeoDatabasePresented = true
              } label: {
                Label("Configure", systemImage: "globe")
              }
              .popover(isPresented: $isGeoDatabasePresented, arrowEdge: .bottom) {
                GeoDatabaseSettingsPopover(
                  baseline: settings.geoDatabaseSettings,
                  diagnosis: appModel.geoDatabaseDiagnostics,
                  isUpdating: appModel.geoDatabaseUpdateInFlight,
                  canUpdateNow: appModel.canUpdateGeoDatabases,
                  updateStatusMessage: appModel.geoDatabaseUpdateStatusMessage,
                  onUpdateNow: { appModel.updateGeoDatabases() },
                  onSave: { draft in
                    guard appModel.updateGeoDatabaseSettings(draft) else { return }
                    isGeoDatabasePresented = false
                  }
                )
                .frame(width: 560)
                .padding(18)
                .task {
                  appModel.refreshGeoDatabaseInventory()
                }
              }
            }
          }
        }

        if category == .system {
          Section("System") {
            SettingsControlRow("Proxy Routing", description: "Routing mode used when the core starts.") {
              Picker("Proxy Routing", selection: Binding(
                get: { settings.proxyRoutingMode },
                set: { appModel.requestProxyRoutingMode($0) }
              )) {
                ForEach(ProxyRoutingMode.allCases) { mode in
                  Label(mode.displayName, systemImage: mode.symbolName).tag(mode)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .frame(width: 180, alignment: .trailing)
              .help("Start uses this routing mode.")
            }

            SettingsControlRow("Network Policies", description: settings.networkPolicySettings.summary) {
              Button {
                isNetworkPoliciesPresented = true
              } label: {
                Label("Configure", systemImage: "wifi.router")
              }
              .popover(isPresented: $isNetworkPoliciesPresented, arrowEdge: .bottom) {
                NetworkPolicySettingsPopover(
                  settings: $settings.networkPolicySettings,
                  currentNetwork: appModel.currentNetwork,
                  statusMessage: appModel.networkPolicyStatusMessage,
                  lastAppliedPolicyID: appModel.lastAppliedNetworkPolicyID,
                  onRefresh: {
                    appModel.refreshCurrentNetworkPolicyState()
                  },
                  onApplyCurrent: {
                    appModel.applyMatchingNetworkPolicyForCurrentNetwork()
                  },
                  onApplyRule: { rule in
                    appModel.applyNetworkPolicy(rule)
                  },
                  onResolveSSIDAvailability: {
                    appModel.resolveCurrentNetworkSSIDAvailability()
                  }
                )
                .frame(width: 560)
                .padding(18)
                .onAppear {
                  appModel.refreshCurrentNetworkPolicyState()
                }
              }
            }

            if settings.proxyRoutingMode == .tun {
              SettingsControlRow("TUN Helper Status", description: appModel.tunHelperPreparationState.message) {
                ViewThatFits(in: .horizontal) {
                  helperActionButtons
                  helperActionButtonRows
                }
              }
              .id("TUN Helper")
              .onAppear {
                appModel.refreshHelperRegistrationStatus()
              }
            } else if settings.proxyRoutingMode == .neProxy {
              SettingsControlRow(
                "TUN Helper",
                description: "NE Proxy mode does not touch the privileged TUN helper."
              ) {
                Image(systemName: "checkmark.shield")
                  .foregroundStyle(.secondary)
              }
            } else {
              SettingsControlRow(
                "TUN Helper",
                description: "System Proxy mode does not need a privileged helper. Switch to TUN if you want VPN-style routing for non-HTTP traffic."
              ) {
                Image(systemName: "checkmark.shield")
                  .foregroundStyle(.secondary)
              }
            }
          }

          if settings.proxyRoutingMode != .neProxy {
            Section("NE Proxy") {
              Text("Select NE Proxy routing to view extension settings.")
                .foregroundStyle(.secondary)
                .id("System Extension")
                .id("NE Diagnostics")
                .id("Transparent Proxy Status")
            }
          }
          if settings.proxyRoutingMode == .neProxy {
            Section("NE Proxy") {
              SettingsControlRow("System Extension", description: appModel.networkExtensionController.statusMessage) {
                ViewThatFits(in: .horizontal) {
                  networkExtensionActionButtons
                  networkExtensionActionButtonRows
                }
              }
              .onAppear {
                appModel.refreshNetworkExtensionStatus()
              }

              SettingsControlRow(
                "Transparent Proxy Status",
                description: appModel.networkExtensionController.tunnelStatusMessage
              ) {
                Label(
                  appModel.networkExtensionController.vpnStatus.displayName,
                  systemImage: networkExtensionStatusSymbol
                )
                .foregroundStyle(appModel.networkExtensionController.vpnStatus.isActive ? .green : .secondary)
              }

              SettingsControlRow(
                "NE Diagnostics",
                description: networkExtensionDiagnosticsSummary
              ) {
                Button {
                  appModel.refreshNetworkExtensionStatus()
                } label: {
                  Label("Refresh", systemImage: "arrow.clockwise")
                }
              }

              if let error = appModel.networkExtensionController.recentError {
                Text(error)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(3)
              }

              if let error = appModel.networkExtensionSystemDNSState.errorMessage {
                Text(String(format: String(localized: "DNS: %@"), error))
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(3)
              }
            }
          }
        }
      }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .onAppear {
        appModel.refreshLaunchSettings()
      }
  }

  private var settingsNavigation: some View {
    VStack(spacing: 10) {
      WorkspaceSearchField(prompt: String(localized: "Search settings"), text: $settingsSearch)
        .padding(.horizontal, 8)
      if settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        List(selection: $category) {
          ForEach(SettingsCategory.allCases) { item in
            Label {
              Text(item.title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: item.symbolName)
            }
            .tag(item)
            .help(item.title)
          }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
      } else {
        let matches = SettingsSearchEntry.matches(settingsSearch)
        if matches.isEmpty {
          Text("No matching settings").font(.callout).foregroundStyle(.secondary).padding(8)
          Spacer()
        } else {
          List(matches) { item in
            Button {
              category = item.category
              searchTarget = item
            } label: {
              VStack(alignment: .leading, spacing: 3) {
                Text(item.localizedTitle).lineLimit(2)
                Text(item.category.title).font(.caption).foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.localizedTitle)
          }
          .listStyle(.sidebar)
        }
      }
    }
    .padding(.top, 8)
  }

  private var backupRestoreDescription: String {
    if appModel.isCoreRunning {
      return String(localized: "Export is available. Stop the core before restoring.")
    }
    if let message = appModel.backupRestoreStatusMessage {
      return message
    }
    return String(localized: "Export or merge-restore profiles, settings, rules, provider options, and proxy selections.")
  }

  private var isHelperBusy: Bool {
    appModel.tunHelperPreparationState == .checking
  }

  private var helperBusyIndicator: some View {
    Group {
      if isHelperBusy {
        ProgressView()
          .controlSize(.small)
          .help("Talking to the TUN helper…")
      }
    }
  }

  private var helperActionButtons: some View {
    HStack(spacing: 8) {
      helperBusyIndicator
      helperRegisterButton
      helperOpenSettingsButton
      helperRepairButton
    }
  }

  private var helperActionButtonRows: some View {
    VStack(alignment: .trailing, spacing: 8) {
      HStack(spacing: 8) {
        helperRegisterButton
        helperOpenSettingsButton
      }
      HStack(spacing: 8) {
        helperBusyIndicator
        helperRepairButton
      }
    }
  }

  private var helperRegisterButton: some View {
    Button {
      appModel.registerHelper()
    } label: {
      Label("Register", systemImage: "checkmark.shield")
    }
    .disabled(isHelperBusy)
  }

  private var helperOpenSettingsButton: some View {
    Button {
      appModel.openHelperApprovalSettings()
    } label: {
      Label("Open Settings", systemImage: "gearshape")
    }
    .help("Open System Settings > General > Login Items & Extensions.")
  }

  private var helperRepairButton: some View {
    Button {
      appModel.repairHelperRegistration()
    } label: {
      Label("Repair", systemImage: "wrench.and.screwdriver")
    }
    .disabled(isHelperBusy)
  }

  private var networkExtensionActionButtons: some View {
    HStack(spacing: 8) {
      Button {
        appModel.installNetworkExtension()
      } label: {
        Label("Install", systemImage: "puzzlepiece")
      }

      Button {
        appModel.openNetworkExtensionSettings()
      } label: {
        Label("Approve", systemImage: "gearshape")
      }
      .help("Open System Settings > General > Login Items & Extensions > Network Extensions.")

      Button {
        appModel.refreshNetworkExtensionStatus()
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }

      Button {
        appModel.repairNetworkExtensionDNS()
      } label: {
        Label("Repair DNS", systemImage: "wrench.and.screwdriver")
      }
      .disabled(!appModel.canRepairNetworkExtensionDNS)
    }
  }

  private var networkExtensionStatusSymbol: String {
    switch appModel.networkExtensionController.vpnStatus {
    case .notConfigured:
      "checkmark.circle"
    case .connecting, .connected, .reasserting, .disconnecting:
      "network"
    case .invalid, .disconnected:
      "xmark.circle"
    }
  }

  private var networkExtensionDiagnosticsSummary: String {
    let diagnostics = appModel.networkExtensionController.diagnostics
    let dnsRuntime = appModel.networkExtensionRoutingSettings.dnsFakeIPEnabled
      ? String(localized: "fake-ip")
      : String(localized: "profile")
    return String(
      format: String(localized: "TCP %lld, UDP %lld, DNS captures %lld, DNS datagrams %lld, SOCKS failures %lld, DNS %@, system DNS %@."),
      diagnostics.activeTCPBridgeCount,
      diagnostics.activeUDPBridgeCount,
      diagnostics.dnsCaptureCount,
      diagnostics.dnsDatagramCount,
      diagnostics.socksHandshakeFailureCount,
      dnsRuntime,
      appModel.networkExtensionSystemDNSState.displayName
    )
  }

  private var networkExtensionActionButtonRows: some View {
    VStack(alignment: .trailing, spacing: 8) {
      HStack(spacing: 8) {
        Button {
          appModel.installNetworkExtension()
        } label: {
          Label("Install", systemImage: "puzzlepiece")
        }

        Button {
          appModel.openNetworkExtensionSettings()
        } label: {
          Label("Approve", systemImage: "gearshape")
        }
        .help("Open System Settings > General > Login Items & Extensions > Network Extensions.")
      }
      Button {
        appModel.refreshNetworkExtensionStatus()
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      Button {
        appModel.repairNetworkExtensionDNS()
      } label: {
        Label("Repair DNS", systemImage: "wrench.and.screwdriver")
      }
      .disabled(!appModel.canRepairNetworkExtensionDNS)
    }
  }
}

private struct BackupExportSheet: View {
  @State private var includeSecrets = false
  @State private var password = ""
  @State private var passwordConfirmation = ""
  let onCancel: () -> Void
  let onExport: (Bool, String?, String?) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("Export ClashMax Backup", systemImage: "square.and.arrow.up")
        .font(.headline)

      Toggle("Include encrypted secrets", isOn: $includeSecrets)

      Text(
        includeSecrets
          ? "The password protects subscription secrets and full profile YAML. The backup also contains redacted YAML for compatibility."
          : "Profile YAML may contain proxy passwords, UUIDs, tokens, and provider URLs. Passwordless exports redact detected YAML credentials."
      )
      .font(.caption)
      .foregroundStyle(.secondary)

      if includeSecrets {
        SecureField("Backup Password", text: $password)
          .textFieldStyle(.roundedBorder)
        SecureField("Confirm Password", text: $passwordConfirmation)
          .textFieldStyle(.roundedBorder)
        if let passwordError {
          Label(passwordError, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
        }
      }

      HStack {
        Spacer()
        Button(String(localized: "Cancel"), action: onCancel)
        Button(String(localized: "Export")) {
          onExport(includeSecrets, includeSecrets ? password : nil, includeSecrets ? passwordConfirmation : nil)
        }
        .keyboardShortcut(.defaultAction)
        .disabled(passwordError != nil)
      }
    }
    .padding(20)
    .frame(width: 380)
  }

  private var passwordError: String? {
    guard includeSecrets else { return nil }
    if password.isEmpty {
      return String(localized: "Password is required for encrypted secret export.")
    }
    if password != passwordConfirmation {
      return String(localized: "Passwords do not match.")
    }
    return nil
  }
}

private struct BackupRestoreSheet: View {
  @Environment(AppModel.self) private var appModel
  @State private var password = ""
  @State private var isRestoring = false
  let onCancel: () -> Void
  let onRestoreFinished: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("Restore ClashMax Backup", systemImage: "arrow.clockwise")
        .font(.headline)

      if let preview = appModel.pendingBackupRestorePreview {
        backupPreview(preview)
      } else {
        CenteredUnavailableState(
          title: "No backup selected",
          systemImage: "externaldrive.badge.plus",
          message: "Choose a .clashmax-backup file to preview before restore."
        )
        Button {
          appModel.chooseBackupForRestore()
        } label: {
          Label("Choose Backup", systemImage: "folder")
        }
      }

      if let preview = appModel.pendingBackupRestorePreview, preview.hasEncryptedSecrets {
        SecureField("Backup Password", text: $password)
          .textFieldStyle(.roundedBorder)
        Text("Leave blank to restore without encrypted secrets.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      HStack {
        Spacer()
        Button(String(localized: "Cancel"), action: onCancel)
        Button {
          appModel.chooseBackupForRestore()
        } label: {
          Label("Choose", systemImage: "folder")
        }
        Button(String(localized: "Restore")) {
          restore()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(appModel.pendingBackupRestorePreview == nil || appModel.isCoreRunning || isRestoring)
      }
    }
    .padding(20)
    .frame(width: 430)
  }

  private func backupPreview(_ preview: BackupRestorePreview) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(preview.fileName)
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
      BackupRestoreFactRow(title: "Profiles", value: "\(preview.profileCount)")
      BackupRestoreFactRow(title: "Settings", value: preview.hasSettings ? String(localized: "Included") : String(localized: "Missing"))
      BackupRestoreFactRow(title: "Proxy Selections", value: "\(preview.proxySelectionProfileCount)")
      BackupRestoreFactRow(
        title: "Secrets",
        value: preview.hasEncryptedSecrets
          ? String(localized: "Encrypted")
          : String(format: String(localized: "%lld omitted"), Int64(preview.omittedSecretSummary.totalCount))
      )
    }
  }

  private func restore() {
    isRestoring = true
    Task { @MainActor in
      let restored = await appModel.restorePendingBackup(password: password.isEmpty ? nil : password)
      isRestoring = false
      if restored {
        onRestoreFinished()
      }
    }
  }
}

private struct BackupRestoreFactRow: View {
  let title: String
  let value: String

  var body: some View {
    HStack {
      Text(localizedSettingsText(title))
        .foregroundStyle(.secondary)
      Spacer()
      Text(value)
        .fontWeight(.medium)
    }
    .font(.callout)
  }
}

private struct GlobalShortcutSettingsView: View {
  @Binding var settings: GlobalShortcutSettings
  let registrationStatus: GlobalShortcutRegistrationStatus?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Configure global shortcuts for high-frequency proxy actions. Click a field, press the keys you want, then switch the shortcut on.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      LazyVStack(alignment: .leading, spacing: 8) {
        ForEach(GlobalShortcutAction.allCases) { action in
          GlobalShortcutBindingRow(action: action, settings: $settings)
        }
      }

      if let error = settings.validationError {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.orange)
          .lineLimit(2)
      }

      if let error = registrationStatus?.errorMessage {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .lineLimit(3)
      }
    }
  }
}

private struct GlobalShortcutBindingRow: View {
  let action: GlobalShortcutAction
  @Binding var settings: GlobalShortcutSettings

  var body: some View {
    HStack(spacing: 10) {
      Label(action.displayName, systemImage: action.symbolName)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)

      KeyboardShortcuts.Recorder(shortcut: recordedShortcut)
        .shortcutValidation(validate)
        .frame(width: 150)

      Toggle("", isOn: Binding(
        get: { binding.enabled },
        set: { enabled in
          settings.set(binding.shortcut, for: action, enabled: enabled)
        }
      ))
      .labelsHidden()
      .toggleStyle(.switch)
      .disabled(binding.shortcut == nil)
      .help("Enable global shortcut")
      // Fourteen identical switches: VoiceOver needs the action each one controls.
      .accessibilityLabel(action.displayName)
    }
    .font(.caption)
  }

  private var binding: GlobalShortcutBinding {
    settings.mergedBindings.first { $0.action == action } ?? GlobalShortcutBinding(action: action)
  }

  /// The recorder reads and writes ClashMax's own settings instead of the package's
  /// `UserDefaults` storage, which is what backup, restore, and client migration operate on.
  /// Recording enables the shortcut: pressing keys into the field is the user asking for it.
  private var recordedShortcut: Binding<KeyboardShortcuts.Shortcut?> {
    Binding(
      get: { binding.shortcut?.shortcut },
      set: { recorded in
        guard let recorded else {
          settings.set(nil, for: action, enabled: false)
          return
        }
        settings.set(KeyboardShortcutDescriptor(recorded), for: action, enabled: true)
      }
    )
  }

  /// The recorder already rejects menu-item collisions and warns about system ones. These are
  /// ClashMax's own rules on top: Command alone is too easy to hit by accident, and two
  /// actions sharing a combination would make the whole set fail validation.
  private func validate(_ recorded: KeyboardShortcuts.Shortcut) -> KeyboardShortcuts.ValidationResult {
    let descriptor = KeyboardShortcutDescriptor(recorded)
    if descriptor.modifiers == [.command] {
      return .disallow(
        reason: String(localized: "Use at least one modifier besides Command for global shortcuts.")
      )
    }
    if let conflict = settings.mergedBindings.first(where: { $0.action != action && $0.shortcut == descriptor }) {
      return .disallow(
        reason: String(format: String(localized: "Already used by %@."), conflict.action.displayName)
      )
    }
    return .allow
  }
}

private struct NetworkPolicySettingsPopover: View {
  @Binding var settings: NetworkPolicySettings
  let currentNetwork: WiFiNetworkSnapshot
  let statusMessage: String?
  let lastAppliedPolicyID: NetworkPolicyRule.ID?
  let onRefresh: () -> Void
  let onApplyCurrent: () -> Void
  let onApplyRule: (NetworkPolicyRule) -> Void
  let onResolveSSIDAvailability: () -> Void
  @State private var name = ""
  @State private var ssid = ""
  @State private var proxyRoutingMode = ProxyRoutingMode.systemProxy
  @State private var enableSystemProxy = true
  @State private var autoStartRuntime = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      popoverHeader("Network Policies", systemImage: "wifi.router")

      Toggle("Apply saved policies automatically on network changes", isOn: $settings.autoApplyEnabled)
        .toggleStyle(.checkbox)

      Picker("When no SSID matches", selection: $settings.unmatchedBehavior) {
        ForEach(NetworkPolicyUnmatchedBehavior.allCases) { behavior in
          Text(behavior.displayName).tag(behavior)
        }
      }
      .pickerStyle(.menu)
      Text(settings.unmatchedBehavior.description)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      HStack(spacing: 10) {
        Label(
          statusMessage ?? String(localized: "Current network not checked."),
          systemImage: currentNetwork.statusSymbolName
        )
        .font(.caption)
        .foregroundStyle(currentNetwork.isBlockedByLocationAuthorization ? .orange : .secondary)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        Spacer()
        if let recoveryTitle = NetworkPolicyStatusPresenter.recoveryActionTitle(for: currentNetwork) {
          Button(recoveryTitle) {
            onResolveSSIDAvailability()
          }
          .help("macOS only reveals Wi-Fi network names to apps with Location Services access.")
        }
        Button {
          onRefresh()
        } label: {
          Image(systemName: "arrow.clockwise")
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help("Refresh current network")

        Button {
          onApplyCurrent()
        } label: {
          Label("Apply Current", systemImage: "bolt")
        }
        .disabled(settings.rules.isEmpty)
        .help("Apply the saved policy matching the current Wi-Fi SSID.")
      }

      VStack(alignment: .leading, spacing: 10) {
        TextField("Policy Name", text: $name)
          .textFieldStyle(.roundedBorder)
        TextField("Wi-Fi SSID", text: $ssid)
          .textFieldStyle(.roundedBorder)

        Picker("Routing", selection: $proxyRoutingMode) {
          ForEach(ProxyRoutingMode.allCases) { mode in
            Label(mode.displayName, systemImage: mode.symbolName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        Toggle("Enable System Proxy when this policy selects System Proxy", isOn: $enableSystemProxy)
          .toggleStyle(.checkbox)
          .disabled(proxyRoutingMode != .systemProxy)

        Toggle("Start runtime automatically for this policy", isOn: $autoStartRuntime)
          .toggleStyle(.checkbox)

        HStack {
          if let error = draftRule.validationError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(2)
          }
          Spacer()
          Button {
            addRule()
          } label: {
            Label("Add Policy", systemImage: "plus")
          }
          .disabled(draftRule.validationError != nil)
        }
      }

      Divider()

      if settings.rules.isEmpty {
        Text("No network policies")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(settings.rules.enumerated()), id: \.element.id) { index, rule in
            networkPolicyRow(rule, at: index)
          }
        }
      }
    }
  }

  private var draftRule: NetworkPolicyRule {
    NetworkPolicyRule(
      name: name,
      ssid: ssid,
      proxyRoutingMode: proxyRoutingMode,
      enableSystemProxy: proxyRoutingMode == .systemProxy && enableSystemProxy,
      autoStartRuntime: autoStartRuntime
    )
  }

  private func networkPolicyRow(_ rule: NetworkPolicyRule, at index: Int) -> some View {
    HStack(spacing: 10) {
      Image(systemName: rule.proxyRoutingMode.symbolName)
        .foregroundStyle(.secondary)
        .frame(width: 18)
      VStack(alignment: .leading, spacing: 2) {
        Text(rule.name)
          .font(.callout)
          .lineLimit(1)
        Text(rule.description)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      Spacer()
      if lastAppliedPolicyID == rule.id {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .help("Last applied policy")
      }
      Button {
        onApplyRule(rule)
      } label: {
        Image(systemName: "play.fill")
          .frame(width: 22, height: 22)
      }
      .buttonStyle(.borderless)
      .help("Apply policy")
      Button {
        removeRule(at: index)
      } label: {
        Image(systemName: "trash")
          .frame(width: 22, height: 22)
      }
      .buttonStyle(.borderless)
      .help("Remove policy")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(.quaternary, in: SurfaceRadius.shape(SurfaceRadius.chip))
  }

  private func addRule() {
    let rule = draftRule
    guard rule.validationError == nil else { return }
    settings.rules.append(rule)
    name = ""
    ssid = ""
    proxyRoutingMode = .systemProxy
    enableSystemProxy = true
    autoStartRuntime = false
  }

  private func removeRule(at index: Int) {
    guard settings.rules.indices.contains(index) else { return }
    settings.rules.remove(at: index)
  }
}

private struct ExternalDashboardProfilesPopover: View {
  let profiles: [ExternalDashboardProfile]
  @Binding var name: String
  @Binding var urlString: String
  @Binding var readOnly: Bool
  @Binding var secret: String
  @Binding var trustedForSecretAutofill: Bool
  @Binding var error: String?
  let onAdd: () -> Void
  let onDelete: (ExternalDashboardProfile) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      popoverHeader("External Dashboards", systemImage: "rectangle.3.group")

      Text("Dashboard secrets are stored in Keychain. Saved profiles keep only the Keychain account reference.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      VStack(alignment: .leading, spacing: 10) {
        TextField("Name", text: $name)
          .textFieldStyle(.roundedBorder)
        TextField("Dashboard URL", text: $urlString)
          .textFieldStyle(.roundedBorder)
        Toggle("Read-only dashboard", isOn: $readOnly)
          .toggleStyle(.checkbox)
          .onChange(of: readOnly) { _, newValue in
            if newValue {
              trustedForSecretAutofill = false
            }
          }
        SecureField("Dashboard Secret", text: $secret)
          .textFieldStyle(.roundedBorder)
          .disabled(readOnly)
        if !readOnly {
          Toggle("Trust this dashboard to receive the API secret automatically", isOn: $trustedForSecretAutofill)
            .toggleStyle(.checkbox)
          Text("Trusted read-write dashboards receive the secret in the URL fragment. Remote dashboards that are not trusted open without the secret, and the menu offers one-time copy instead.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.red)
              .lineLimit(2)
          }
          Spacer()
          Button {
            onAdd()
          } label: {
            Label("Add Dashboard", systemImage: "plus")
          }
        }
      }

      Divider()

      if profiles.isEmpty {
        Text("No dashboards")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(profiles) { profile in
            HStack(spacing: 10) {
              Image(systemName: profile.readOnly ? "eye" : "pencil")
                .foregroundStyle(.secondary)
                .frame(width: 18)
              VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                  .lineLimit(1)
                Text(profile.url.absoluteString)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              Spacer()
              if profile.secretAccount != nil {
                Image(systemName: "key")
                  .foregroundStyle(.secondary)
                  .help("Secret stored in Keychain")
              }
              if !profile.readOnly, profile.trustedForSecretAutofill {
                Image(systemName: "shield.checkered")
                  .foregroundStyle(.secondary)
                  .help("Trusted for automatic secret autofill")
              }
              Button {
                onDelete(profile)
              } label: {
                Image(systemName: "trash")
                  .frame(width: 22, height: 22)
              }
              .buttonStyle(.borderless)
              .help("Remove dashboard")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary, in: SurfaceRadius.shape(SurfaceRadius.chip))
          }
        }
      }
    }
  }
}

/// Rule overlay editor with an explicit commit.
///
/// Issue #15: the editor used to write straight into the stored settings as the user typed, so there
/// was no moment at which "this is the change" was known — nothing could preflight it, nothing could
/// reload the core for it, and nothing could report what happened. Editing a local draft and
/// committing once gives the boundary a place to be stated before Apply and confirmed after it.
///
/// `onApply` is deliberately synchronous: the callers wrap their own `Task`. Storing an `async`
/// closure on a `View` crashes swift-frontend in IRGen.
/// The L3 editor for roadmap B5: `geo-auto-update`, `geo-update-interval`, `geodata-mode` and the
/// four `geox-url` sources, plus the on-disk state and a manual refresh.
///
/// The four URLs are separate fields rather than one blob because a single bad one silently breaks
/// only the database it feeds — `GeoSite.dat` can be current while `geoip.metadb` never downloads —
/// and the validation reports which one is wrong.
struct GeoDatabaseSettingsPopover: View {
  let baseline: GeoDatabaseSettings
  let diagnosis: GeoDatabaseDiagnosticsSnapshot
  let isUpdating: Bool
  let canUpdateNow: Bool
  let updateStatusMessage: String?
  let onUpdateNow: () -> Void
  let onSave: (GeoDatabaseSettings) -> Void

  @State private var draft: GeoDatabaseSettings

  init(
    baseline: GeoDatabaseSettings,
    diagnosis: GeoDatabaseDiagnosticsSnapshot,
    isUpdating: Bool = false,
    canUpdateNow: Bool = false,
    updateStatusMessage: String? = nil,
    onUpdateNow: @escaping () -> Void,
    onSave: @escaping (GeoDatabaseSettings) -> Void
  ) {
    self.baseline = baseline
    self.diagnosis = diagnosis
    self.isUpdating = isUpdating
    self.canUpdateNow = canUpdateNow
    self.updateStatusMessage = updateStatusMessage
    self.onUpdateNow = onUpdateNow
    self.onSave = onSave
    _draft = State(initialValue: baseline)
  }

  private var validationError: String? {
    draft.validationError
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      status
      Divider()
      schedule
      Divider()
      sources
      Divider()
      footer
    }
    .onChange(of: baseline) { oldValue, newValue in
      // Same rule as the rule-overlay editor: adopt an outside change only while the draft is
      // untouched, so a background edit never swallows what the user has typed.
      guard draft == oldValue else { return }
      draft = newValue
    }
  }

  private var status: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(diagnosis.headline)
        .font(.callout.weight(.medium))
      Text(diagnosis.reason)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      ForEach(Array(diagnosis.facts.enumerated()), id: \.offset) { _, fact in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(fact.title)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .frame(width: 120, alignment: .leading)
          Text(fact.value)
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      HStack(spacing: 8) {
        Button {
          onUpdateNow()
        } label: {
          if isUpdating {
            ProgressView()
              .controlSize(.small)
          } else {
            Text("Update Now")
          }
        }
        .controlSize(.small)
        .disabled(!canUpdateNow)
        .help(diagnosis.reason)

        if let updateStatusMessage {
          Text(updateStatusMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .padding(.top, 2)
    }
  }

  private var schedule: some View {
    VStack(alignment: .leading, spacing: 10) {
      Toggle(isOn: $draft.autoUpdateEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Update Automatically")
          Text("The core re-downloads the databases on its own schedule while it is running.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      HStack(spacing: 10) {
        Text("Interval")
          .frame(width: 120, alignment: .leading)
        NumberStepperField(
          accessibilityLabel: "Geo update interval in hours",
          value: $draft.updateIntervalHours,
          range: GeoDatabaseSettings.minimumUpdateIntervalHours...GeoDatabaseSettings.maximumUpdateIntervalHours
        )
        Text("hours")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .disabled(!draft.autoUpdateEnabled)

      Toggle(isOn: $draft.geodataMode) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Use dat-format GeoIP data")
          // These are two different files with two different URLs, which is why the toggle changes
          // which source below is the live one.
          Text("Off uses geoip.metadb from the mmdb source; on uses GeoIP.dat from the GeoIP (dat) source.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private var sources: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Sources")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      urlField(title: "GeoSite", text: $draft.geoSiteURL, isLive: true)
      urlField(title: "GeoIP (mmdb)", text: $draft.mmdbURL, isLive: !draft.geodataMode)
      urlField(title: "GeoIP (dat)", text: $draft.geoIPURL, isLive: draft.geodataMode)
      urlField(title: "ASN", text: $draft.asnURL, isLive: true)
    }
  }

  private func urlField(
    title: LocalizedStringResource,
    text: Binding<String>,
    isLive: Bool
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(title)
        .font(.caption)
        .foregroundStyle(isLive ? .secondary : .tertiary)
        .frame(width: 120, alignment: .leading)
      TextField("", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.caption)
        .accessibilityLabel(Text(title))
    }
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let validationError {
        Label(validationError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }

      Text("Saved changes are written into the runtime config; a running core reloads them.")
        .font(.caption)
        .foregroundStyle(.tertiary)
        .fixedSize(horizontal: false, vertical: true)

      HStack(spacing: 10) {
        Button(String(localized: "Restore Defaults")) {
          draft = .default
        }
        .disabled(draft.isDefault)

        Spacer()

        Button(String(localized: "Save")) {
          onSave(draft)
        }
        .keyboardShortcut(.defaultAction)
        .disabled(validationError != nil || draft == baseline)
      }
    }
  }
}

struct RuleOverlayDraftPopover: View {
  let baseline: RuleOverlaySettings
  let pendingSummary: String
  let applyTitle: LocalizedStringResource
  let isApplying: Bool
  let errorMessage: String?
  let onApply: (RuleOverlaySettings) -> Void

  @State private var draft: RuleOverlaySettings

  init(
    baseline: RuleOverlaySettings,
    pendingSummary: String,
    applyTitle: LocalizedStringResource = "Apply",
    isApplying: Bool = false,
    errorMessage: String? = nil,
    onApply: @escaping (RuleOverlaySettings) -> Void
  ) {
    self.baseline = baseline
    self.pendingSummary = pendingSummary
    self.applyTitle = applyTitle
    self.isApplying = isApplying
    self.errorMessage = errorMessage
    self.onApply = onApply
    _draft = State(initialValue: baseline)
  }

  private var pendingChangeCount: Int {
    draft.pendingChangeCount(comparedTo: baseline)
  }

  private var validationError: String? {
    draft.validationError
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      RuleOverlaySettingsEditor(settings: $draft)
      Divider()
      commitFooter
    }
    .onChange(of: baseline) { oldValue, newValue in
      // Adopt an outside change only when the draft is still untouched, so a background edit can
      // never swallow rules the user has typed but not applied yet.
      guard draft == oldValue else { return }
      draft = newValue
    }
  }

  private var commitFooter: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          Text(pendingSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(pendingChangeSummary)
            .font(.caption.weight(.medium))
            .foregroundStyle(pendingChangeCount > 0 ? .primary : .secondary)
        }
        .fixedSize(horizontal: false, vertical: true)

        Spacer(minLength: 12)

        Button(String(localized: "Revert")) {
          draft = baseline
        }
        .disabled(pendingChangeCount == 0 || isApplying)

        Button {
          onApply(draft)
        } label: {
          if isApplying {
            ProgressView()
              .controlSize(.small)
          } else {
            Text(applyTitle)
          }
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
        .disabled(pendingChangeCount == 0 || isApplying || validationError != nil)
      }

      if let message = validationError ?? errorMessage {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var pendingChangeSummary: String {
    let count = pendingChangeCount
    guard count > 0 else {
      return String(localized: "No pending changes")
    }
    return String(format: String(localized: "%lld changes pending"), Int64(count))
  }
}

struct RuleOverlaySettingsEditor: View {
  @Binding var settings: RuleOverlaySettings
  let showsHeader: Bool
  let showsEnableToggle: Bool
  @State private var position = RuleOverlayPosition.prepend
  @State private var ruleCategory = RuleBuilderCategory.domain
  @State private var kind = ManagedRuleOverlayRule.Kind.domainSuffix
  @State private var value = ""
  @State private var policy = "DIRECT"
  @State private var noResolve = false
  @State private var disabledRuleMode = RuleDisableMatchMode.contains
  @State private var disabledRulePattern = ""

  init(
    settings: Binding<RuleOverlaySettings>,
    showsHeader: Bool = true,
    showsEnableToggle: Bool = true
  ) {
    _settings = settings
    self.showsHeader = showsHeader
    self.showsEnableToggle = showsEnableToggle
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if showsHeader {
        popoverHeader("Rule Overlay", systemImage: "list.bullet.rectangle")
      }

      if showsEnableToggle {
        Toggle("Enable Rule Overlay", isOn: $settings.enabled)
          .toggleStyle(.switch)
      }

      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 12) {
          ruleInputSection
            .frame(minWidth: 260, maxWidth: .infinity, alignment: .topLeading)
          disabledRuleInputSection
            .frame(minWidth: 260, maxWidth: .infinity, alignment: .topLeading)
        }

        VStack(alignment: .leading, spacing: 12) {
          ruleInputSection
          disabledRuleInputSection
        }
      }

      Divider()

      ruleListsSection
    }
  }

  private var ruleListsSection: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .top, spacing: 12) {
        RuleOverlayRuleList(title: "Before Profile Rules", rules: $settings.prependRules)
          .frame(minWidth: 180, maxWidth: .infinity, alignment: .topLeading)
        RuleDisableMatcherList(matchers: $settings.disabledRuleMatchers)
          .frame(minWidth: 180, maxWidth: .infinity, alignment: .topLeading)
        RuleOverlayRuleList(title: "After Profile Rules", rules: $settings.appendRules)
          .frame(minWidth: 180, maxWidth: .infinity, alignment: .topLeading)
      }

      VStack(alignment: .leading, spacing: 12) {
        RuleOverlayRuleList(title: "Before Profile Rules", rules: $settings.prependRules)
        RuleDisableMatcherList(matchers: $settings.disabledRuleMatchers)
        RuleOverlayRuleList(title: "After Profile Rules", rules: $settings.appendRules)
      }
    }
  }

  private var ruleInputSection: some View {
    RuleOverlayEditorSection(title: "Add Rule", systemImage: "plus.circle") {
      VStack(alignment: .leading, spacing: 10) {
        Picker("Position", selection: $position) {
          ForEach(RuleOverlayPosition.allCases) { position in
            Text(position.displayName).tag(position)
          }
        }
        .pickerStyle(.segmented)

        Picker("Rule Category", selection: $ruleCategory) {
          ForEach(RuleBuilderCategory.allCases) { category in
            Text(category.displayName).tag(category)
          }
        }
        .pickerStyle(.menu)
        .onChange(of: ruleCategory) { _, category in
          kind = category.defaultKind
          prepareDraftForKind(kind)
        }

        Picker("Rule Type", selection: $kind) {
          ForEach(ruleCategory.kinds) { kind in
            Text(kind.displayName).tag(kind)
          }
        }
        .pickerStyle(.menu)
        .onChange(of: kind) { _, nextKind in
          ruleCategory = RuleBuilderCategory.category(for: nextKind)
          prepareDraftForKind(nextKind)
        }

        if kind == .subRule {
          SubRuleConditionPicker(condition: $value)
        } else if kind.requiresValue {
          TextField(LocalizedStringKey(kind.valuePlaceholder), text: $value)
            .textFieldStyle(.roundedBorder)
        }

        if ruleCategory == .process {
          ProcessRuleAppChooser { app in
            kind = .processPathRegex
            value = AppProcessRule.bundlePathPattern(for: app.bundleURL)
          }
        }

        TextField(LocalizedStringKey(kind.policyPlaceholder), text: $policy)
          .textFieldStyle(.roundedBorder)

        Text("Runtime: \(draftRule.runtimeRule)")
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)

        if kind.allowsNoResolve {
          Toggle("No Resolve", isOn: $noResolve)
            .toggleStyle(.checkbox)
        }

        HStack {
          if let error = draftRule.validationError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(2)
          }
          Spacer()
          Button {
            addRule()
          } label: {
            Label("Add Rule", systemImage: "plus")
          }
          .disabled(!settings.enabled || draftRule.validationError != nil)
        }
      }
    }
  }

  private var disabledRuleInputSection: some View {
    RuleOverlayEditorSection(title: "Disable Profile Rule", systemImage: "nosign") {
      VStack(alignment: .leading, spacing: 10) {
        Picker("Match", selection: $disabledRuleMode) {
          ForEach(RuleDisableMatchMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        TextField("Rule pattern", text: $disabledRulePattern)
          .textFieldStyle(.roundedBorder)

        HStack {
          if let error = draftDisabledRuleMatcher.validationError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(2)
          }
          Spacer()
          Button {
            addDisabledRuleMatcher()
          } label: {
            Label("Disable Rule", systemImage: "nosign")
          }
          .disabled(!settings.enabled || draftDisabledRuleMatcher.validationError != nil)
        }
      }
    }
  }

  private var draftRule: ManagedRuleOverlayRule {
    ManagedRuleOverlayRule(kind: kind, value: value, policy: policy, noResolve: noResolve)
  }

  private var draftDisabledRuleMatcher: ManagedRuleDisableMatcher {
    ManagedRuleDisableMatcher(mode: disabledRuleMode, pattern: disabledRulePattern)
  }

  private func addRule() {
    let rule = draftRule
    guard rule.validationError == nil else { return }
    switch position {
    case .prepend:
      settings.prependRules.append(rule)
    case .append:
      settings.appendRules.append(rule)
    }
    value = ""
    if !kind.allowsNoResolve {
      noResolve = false
    }
    if kind == .subRule {
      value = "NETWORK,tcp"
    }
  }

  private func addDisabledRuleMatcher() {
    let matcher = draftDisabledRuleMatcher
    guard matcher.validationError == nil else { return }
    settings.disabledRuleMatchers.append(matcher)
    disabledRulePattern = ""
  }

  private func prepareDraftForKind(_ nextKind: ManagedRuleOverlayRule.Kind) {
    if !nextKind.allowsNoResolve {
      noResolve = false
    }
    if nextKind == .subRule {
      let candidate = ManagedRuleOverlayRule(kind: .subRule, value: value, policy: policy)
      if candidate.validationError != nil {
        value = "NETWORK,tcp"
      }
    } else if value.contains(",") {
      value = ""
    }
  }
}

private enum RuleOverlayPosition: String, CaseIterable, Identifiable {
  case prepend
  case append

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .prepend:
      return String(localized: "Before profile")
    case .append:
      return String(localized: "After profile")
    }
  }
}

private enum RuleBuilderCategory: String, CaseIterable, Identifiable {
  case domain
  case ip
  case source
  case port
  case provider
  case process
  case geo
  case fallback

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .domain:
      String(localized: "Domain")
    case .ip:
      String(localized: "IP")
    case .source:
      String(localized: "Source")
    case .port:
      String(localized: "Port")
    case .provider:
      String(localized: "Provider")
    case .process:
      String(localized: "Process")
    case .geo:
      String(localized: "Geo")
    case .fallback:
      String(localized: "Fallback")
    }
  }

  var kinds: [ManagedRuleOverlayRule.Kind] {
    switch self {
    case .domain:
      [.domain, .domainSuffix, .domainKeyword]
    case .ip:
      [.ipCIDR, .ipCIDR6]
    case .source:
      [.srcGeoIP, .srcIPASN, .srcIPCIDR, .srcIPSuffix]
    case .port:
      [.dstPort, .srcPort, .inPort]
    case .provider:
      [.ruleSet, .subRule]
    case .process:
      [.processPathRegex, .processName, .processPath]
    case .geo:
      [.geoSite, .geoIP]
    case .fallback:
      [.match]
    }
  }

  var defaultKind: ManagedRuleOverlayRule.Kind {
    kinds[0]
  }

  static func category(for kind: ManagedRuleOverlayRule.Kind) -> RuleBuilderCategory {
    allCases.first { $0.kinds.contains(kind) } ?? .domain
  }
}

private struct SubRuleConditionPicker: View {
  @Binding var condition: String

  var body: some View {
    Picker("Condition", selection: networkBinding) {
      ForEach(SubRuleNetworkCondition.allCases) { condition in
        Text(condition.displayName).tag(condition)
      }
    }
    .pickerStyle(.segmented)
  }

  private var networkBinding: Binding<SubRuleNetworkCondition> {
    Binding(
      get: {
        SubRuleNetworkCondition(condition: condition) ?? .tcp
      },
      set: { nextValue in
        condition = nextValue.ruleCondition
      }
    )
  }
}

private enum SubRuleNetworkCondition: String, CaseIterable, Identifiable {
  case tcp
  case udp

  var id: String { rawValue }

  init?(condition: String) {
    let parts = condition
      .split(separator: ",", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard parts.count == 2,
          parts[0].caseInsensitiveCompare("NETWORK") == .orderedSame
    else {
      return nil
    }
    self.init(rawValue: parts[1].lowercased())
  }

  var displayName: String {
    switch self {
    case .tcp:
      return String(localized: "Network TCP")
    case .udp:
      return String(localized: "Network UDP")
    }
  }

  var ruleCondition: String {
    "NETWORK,\(rawValue)"
  }
}

private struct RuleOverlayEditorSection<Content: View>: View {
  @Environment(\.colorScheme) private var colorScheme
  let title: LocalizedStringResource
  let systemImage: String
  let content: Content

  init(title: LocalizedStringResource, systemImage: String, @ViewBuilder content: () -> Content) {
    self.title = title
    self.systemImage = systemImage
    self.content = content()
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text(title)
      } icon: {
        Image(systemName: systemImage)
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .lineLimit(1)

      content
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .background(RuleOverlaySurface.section(for: colorScheme), in: shape)
    .overlay {
      shape.strokeBorder(RuleOverlaySurface.border(for: colorScheme).opacity(0.72), lineWidth: 1)
    }
  }
}

private struct RuleOverlayRuleList: View {
  let title: LocalizedStringResource
  @Binding var rules: [ManagedRuleOverlayRule]
  @State private var draggedRuleID: UUID?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)

      if rules.isEmpty {
        Text("Empty")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        ForEach(Array(rules.enumerated()), id: \.element.id) { index, rule in
          RuleOverlayEditableRuleRow(
            rule: Binding(
              get: { rules[index] },
              set: { rules[index] = $0 }
            ),
            canMoveUp: index > 0,
            canMoveDown: index < rules.count - 1,
            onMoveUp: { moveRule(from: index, by: -1) },
            onMoveDown: { moveRule(from: index, by: 1) },
            onDuplicate: { duplicateRule(at: index) },
            onDelete: { rules.remove(at: index) }
          )
          .onDrag {
            draggedRuleID = rule.id
            return NSItemProvider(object: rule.id.uuidString as NSString)
          }
          .onDrop(
            of: [UTType.text],
            delegate: RuleOverlayRuleDropDelegate(target: rule, rules: $rules, draggedRuleID: $draggedRuleID)
          )
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func moveRule(from index: Int, by offset: Int) {
    let destination = index + offset
    guard rules.indices.contains(index), rules.indices.contains(destination) else { return }
    rules.swapAt(index, destination)
  }

  private func duplicateRule(at index: Int) {
    guard rules.indices.contains(index) else { return }
    var copy = rules[index]
    copy.id = UUID()
    rules.insert(copy, at: index + 1)
  }
}

private struct RuleDisableMatcherList: View {
  @Binding var matchers: [ManagedRuleDisableMatcher]
  @State private var draggedMatcherID: UUID?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Disabled Profile Rules")
        .font(.caption)
        .foregroundStyle(.secondary)

      if matchers.isEmpty {
        Text("Empty")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        ForEach(Array(matchers.enumerated()), id: \.element.id) { index, matcher in
          RuleOverlayEditableMatcherRow(
            matcher: Binding(
              get: { matchers[index] },
              set: { matchers[index] = $0 }
            ),
            canMoveUp: index > 0,
            canMoveDown: index < matchers.count - 1,
            onMoveUp: { moveMatcher(from: index, by: -1) },
            onMoveDown: { moveMatcher(from: index, by: 1) },
            onDuplicate: { duplicateMatcher(at: index) },
            onDelete: { matchers.remove(at: index) }
          )
          .onDrag {
            draggedMatcherID = matcher.id
            return NSItemProvider(object: matcher.id.uuidString as NSString)
          }
          .onDrop(
            of: [UTType.text],
            delegate: RuleOverlayMatcherDropDelegate(target: matcher, matchers: $matchers, draggedMatcherID: $draggedMatcherID)
          )
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func moveMatcher(from index: Int, by offset: Int) {
    let destination = index + offset
    guard matchers.indices.contains(index), matchers.indices.contains(destination) else { return }
    matchers.swapAt(index, destination)
  }

  private func duplicateMatcher(at index: Int) {
    guard matchers.indices.contains(index) else { return }
    var copy = matchers[index]
    copy.id = UUID()
    matchers.insert(copy, at: index + 1)
  }
}

private struct RuleOverlayEditableRuleRow: View {
  @Binding var rule: ManagedRuleOverlayRule
  let canMoveUp: Bool
  let canMoveDown: Bool
  let onMoveUp: () -> Void
  let onMoveDown: () -> Void
  let onDuplicate: () -> Void
  let onDelete: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Image(systemName: "line.3.horizontal")
          .foregroundStyle(.tertiary)
          .help("Drag to reorder")

        Picker("Rule Type", selection: Binding(
          get: { rule.kind },
          set: { kind in
            rule.kind = kind
            if !kind.allowsNoResolve {
              rule.noResolve = false
            }
            if kind == .subRule {
              if SubRuleNetworkCondition(condition: rule.value) == nil {
                rule.value = "NETWORK,tcp"
              }
            } else if rule.value.contains(",") {
              rule.value = ""
            }
          }
        )) {
          ForEach(ManagedRuleOverlayRule.Kind.allCases) { kind in
            Text(kind.displayName).tag(kind)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(width: 128)
        .help(rule.kind.displayName)

        if rule.kind == .subRule {
          SubRuleConditionPicker(condition: $rule.value)
            .frame(width: 150)
        } else if rule.kind.requiresValue {
          TextField(LocalizedStringKey(rule.kind.valuePlaceholder), text: $rule.value)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 80)
        }

        TextField(LocalizedStringKey(rule.kind.policyPlaceholder), text: $rule.policy)
          .textFieldStyle(.roundedBorder)
          .frame(minWidth: 72, idealWidth: 92, maxWidth: 120)
      }

      // The checkbox and row buttons share the preview line: on one line with the fields, an
      // IP-CIDR row needed ~560pt and ran past the 460pt profile editor sheet.
      HStack(spacing: 8) {
        Text(rule.runtimeRule)
          .font(.system(.caption2, design: .monospaced))
          .foregroundStyle(rule.validationError == nil ? Color.secondary : Color.orange)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(rule.runtimeRule)
          .frame(maxWidth: .infinity, alignment: .leading)

        if rule.kind.allowsNoResolve {
          Toggle("No Resolve", isOn: $rule.noResolve)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .fixedSize()
        }

        RuleOverlayRowButtons(
          canMoveUp: canMoveUp,
          canMoveDown: canMoveDown,
          onMoveUp: onMoveUp,
          onMoveDown: onMoveDown,
          onDuplicate: onDuplicate,
          onDelete: onDelete
        )
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .ruleOverlayListRow()
  }
}

private struct RuleOverlayEditableMatcherRow: View {
  @Binding var matcher: ManagedRuleDisableMatcher
  let canMoveUp: Bool
  let canMoveDown: Bool
  let onMoveUp: () -> Void
  let onMoveDown: () -> Void
  let onDuplicate: () -> Void
  let onDelete: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "line.3.horizontal")
        .foregroundStyle(.tertiary)
        .help("Drag to reorder")

      Picker("Match", selection: $matcher.mode) {
        ForEach(RuleDisableMatchMode.allCases) { mode in
          Text(mode.displayName).tag(mode)
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .frame(width: 92)

      TextField("Rule pattern", text: $matcher.pattern)
        .textFieldStyle(.roundedBorder)

      RuleOverlayRowButtons(
        canMoveUp: canMoveUp,
        canMoveDown: canMoveDown,
        onMoveUp: onMoveUp,
        onMoveDown: onMoveDown,
        onDuplicate: onDuplicate,
        onDelete: onDelete
      )
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .ruleOverlayListRow()
  }
}

private struct RuleOverlayRowButtons: View {
  let canMoveUp: Bool
  let canMoveDown: Bool
  let onMoveUp: () -> Void
  let onMoveDown: () -> Void
  let onDuplicate: () -> Void
  let onDelete: () -> Void

  var body: some View {
    HStack(spacing: 3) {
      Button(action: onMoveUp) {
        Image(systemName: "arrow.up")
          .frame(width: 18, height: 18)
      }
      .buttonStyle(.borderless)
      .disabled(!canMoveUp)
      .help("Move up")

      Button(action: onMoveDown) {
        Image(systemName: "arrow.down")
          .frame(width: 18, height: 18)
      }
      .buttonStyle(.borderless)
      .disabled(!canMoveDown)
      .help("Move down")

      Button(action: onDuplicate) {
        Image(systemName: "plus.square.on.square")
          .frame(width: 18, height: 18)
      }
      .buttonStyle(.borderless)
      .help("Duplicate")

      Button(action: onDelete) {
        Image(systemName: "trash")
          .frame(width: 18, height: 18)
      }
      .buttonStyle(.borderless)
      .help("Remove")
    }
  }
}

private struct RuleOverlayRuleDropDelegate: DropDelegate {
  let target: ManagedRuleOverlayRule
  @Binding var rules: [ManagedRuleOverlayRule]
  @Binding var draggedRuleID: UUID?

  func dropEntered(info: DropInfo) {
    guard let draggedRuleID,
          draggedRuleID != target.id,
          let from = rules.firstIndex(where: { $0.id == draggedRuleID }),
          let to = rules.firstIndex(where: { $0.id == target.id })
    else { return }
    rules.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
  }

  func performDrop(info: DropInfo) -> Bool {
    draggedRuleID = nil
    return true
  }
}

private struct RuleOverlayMatcherDropDelegate: DropDelegate {
  let target: ManagedRuleDisableMatcher
  @Binding var matchers: [ManagedRuleDisableMatcher]
  @Binding var draggedMatcherID: UUID?

  func dropEntered(info: DropInfo) {
    guard let draggedMatcherID,
          draggedMatcherID != target.id,
          let from = matchers.firstIndex(where: { $0.id == draggedMatcherID }),
          let to = matchers.firstIndex(where: { $0.id == target.id })
    else { return }
    matchers.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
  }

  func performDrop(info: DropInfo) -> Bool {
    draggedMatcherID = nil
    return true
  }
}

private struct RuleOverlayListRowModifier: ViewModifier {
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    let shape = SurfaceRadius.shape(SurfaceRadius.chip)
    content
      .background(RuleOverlaySurface.row(for: colorScheme), in: shape)
      .overlay {
        shape.strokeBorder(RuleOverlaySurface.border(for: colorScheme).opacity(0.52), lineWidth: 1)
      }
  }
}

private extension View {
  func ruleOverlayListRow() -> some View {
    modifier(RuleOverlayListRowModifier())
  }
}

private enum RuleOverlaySurface {
  static func section(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark ? Color.primary.opacity(0.035) : Color(nsColor: .controlBackgroundColor)
  }

  static func row(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark ? Color.primary.opacity(0.045) : Color(nsColor: .textBackgroundColor)
  }

  static func border(for colorScheme: ColorScheme) -> Color {
    Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.32 : 0.50)
  }
}

private struct SettingsToggleRow: View {
  let title: String
  let description: String?
  @Binding var isOn: Bool

  init(_ title: String, description: String? = nil, isOn: Binding<Bool>) {
    self.title = title
    self.description = description
    _isOn = isOn
  }

  var body: some View {
    SettingsControlRow(title, description: description) {
      Toggle(localizedSettingsText(title), isOn: $isOn)
        .labelsHidden()
        .toggleStyle(.switch)
        .accessibilityLabel(localizedSettingsText(title))
    }
  }
}

private struct SettingsControlRow<Control: View>: View {
  let title: String
  let description: String?
  let control: Control

  init(_ title: String, description: String? = nil, @ViewBuilder control: () -> Control) {
    self.title = title
    self.description = description
    self.control = control()
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .center, spacing: 16) {
        titleBlock
        Spacer(minLength: 16)
        control
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .leading, spacing: 8) {
        titleBlock
        control
          .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var titleBlock: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(localizedSettingsText(title))
        .foregroundStyle(.primary)
      if let description {
        Text(localizedSettingsText(description))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .layoutPriority(1)
    .id(title)
  }
}

private struct UpdateVersionRow<Action: View>: View {
  let title: String
  let description: String
  let version: String
  let action: Action

  init(
    title: String,
    description: String,
    version: String,
    @ViewBuilder action: () -> Action
  ) {
    self.title = title
    self.description = description
    self.version = version
    self.action = action()
  }

  init(
    title: String,
    description: String,
    version: String
  ) where Action == EmptyView {
    self.title = title
    self.description = description
    self.version = version
    action = EmptyView()
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .center, spacing: 16) {
        titleBlock
        Spacer(minLength: 16)
        versionLabel
        action
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .leading, spacing: 8) {
        titleBlock
        HStack(spacing: 10) {
          versionLabel
          action
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .id(title)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var titleBlock: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(localizedSettingsText(title))
        .foregroundStyle(.primary)
      Text(localizedSettingsText(description))
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
    }
    .layoutPriority(1)
  }

  private var versionLabel: some View {
    Text(version)
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }
}

private struct ExternalControlSettingsRow: View {
  @Environment(AppModel.self) private var appModel
  @Environment(PersistedSettingsStore.self) private var settings
  @State private var isControllerPresented = false
  @State private var isCORSPresented = false
  @State private var draft = ExternalControllerSettings.default
  @State private var addressDraft = ExternalControllerSettings.default.address
  @State private var secretDraft = ""
  @State private var error: String?
  @State private var corsDraft = ExternalControllerCORSSettings.default
  @State private var originDraft = ""
  @State private var corsError: String?
  @State private var suppressControllerPresentation = false
  @State private var controllerHealth = ExternalControlHealthResult.idle
  @State private var dashboardHealth: [ExternalDashboardProfile.ID: ExternalControlHealthResult] = [:]
  @State private var isDashboardProfilesPresented = false
  @State private var dashboardNameDraft = ""
  @State private var dashboardURLDraft = "https://yacd.metacubex.one"
  @State private var dashboardReadOnlyDraft = true
  @State private var dashboardSecretDraft = ""
  @State private var dashboardTrustedForSecretAutofillDraft = false
  @State private var dashboardError: String?
  private let healthChecker = ExternalControlHealthChecker()

  var body: some View {
    HStack(alignment: .center, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text("External Control")
            .foregroundStyle(.primary)
          corsSettingsButton
        }

        Text(description)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
          .multilineTextAlignment(.leading)
      }
      .layoutPriority(1)

      Spacer(minLength: 16)

      dashboardProfilesButton
      dashboardMenu

      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }
    .contentShape(Rectangle())
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityAddTraits(.isButton)
    .onTapGesture {
      guard !suppressControllerPresentation else {
        suppressControllerPresentation = false
        return
      }
      presentControllerSettings()
    }
    .sheet(isPresented: $isControllerPresented) {
      ExternalControlSettingsSheet(
        draft: $draft,
        addressDraft: $addressDraft,
        secretDraft: $secretDraft,
        error: $error,
        onCancel: {
          isControllerPresented = false
        },
        onSave: save
      )
      .frame(width: 520)
      .padding(24)
    }
  }

  private var dashboardMenu: some View {
    Menu {
      ForEach(settings.externalDashboardProfiles) { profile in
        dashboardProfileMenu(for: profile)
      }
      Divider()
      Button {
        runControllerHealthCheck()
      } label: {
        Label("Health Check", systemImage: "heart.text.square")
      }
      Label(controllerHealth.displayMessage, systemImage: healthSymbol(for: controllerHealth))
    } label: {
      Image(systemName: "safari")
        .frame(width: 22, height: 22)
    }
    .help(controllerHealth.displayMessage)
  }

  @ViewBuilder
  private func dashboardProfileMenu(for profile: ExternalDashboardProfile) -> some View {
    let plan = appModel.externalDashboardOpenPlan(for: profile)
    Menu {
      Button {
        NSWorkspace.shared.open(plan.url)
      } label: {
        Label("Open Dashboard", systemImage: "safari")
      }
      if let secret = plan.secretForManualCopy {
        Button {
          copyToPasteboard(secret)
        } label: {
          Label("Copy API Secret", systemImage: "key")
        }
      }
      Button {
        runDashboardHealthCheck(profile)
      } label: {
        Label("Health Check", systemImage: "heart.text.square")
      }
      if let result = dashboardHealth[profile.id] {
        Divider()
        Label(result.displayMessage, systemImage: healthSymbol(for: result))
      }
    } label: {
      Label(profile.name, systemImage: dashboardProfileSymbol(for: profile, plan: plan))
    }
  }

  private var dashboardProfilesButton: some View {
    Button {
      suppressControllerPresentation = true
      resetDashboardDraft()
      isDashboardProfilesPresented = true
      Task { suppressControllerPresentation = false }
    } label: {
      Image(systemName: "rectangle.3.group")
        .frame(width: 22, height: 22)
    }
    .buttonStyle(.borderless)
    .help("Manage external dashboard profiles")
    .popover(isPresented: $isDashboardProfilesPresented, arrowEdge: .bottom) {
      ExternalDashboardProfilesPopover(
        profiles: settings.externalDashboardProfiles,
        name: $dashboardNameDraft,
        urlString: $dashboardURLDraft,
        readOnly: $dashboardReadOnlyDraft,
        secret: $dashboardSecretDraft,
        trustedForSecretAutofill: $dashboardTrustedForSecretAutofillDraft,
        error: $dashboardError,
        onAdd: saveDashboardProfile,
        onDelete: deleteDashboardProfile
      )
      .frame(width: 540)
      .padding(18)
    }
  }

  private var description: String {
    let controllerSettings = settings.externalControllerSettings
    let state = controllerSettings.enabled ? String(localized: "Enabled") : String(localized: "Disabled")
    return String(
      format: String(localized: "%@ for external web dashboards at %@ with Bearer auth."),
      state,
      controllerSettings.address
    )
  }

  private var corsSettingsButton: some View {
    Button {
      suppressControllerPresentation = true
      syncCORSDraft()
      isCORSPresented = true
      Task { suppressControllerPresentation = false }
    } label: {
      Image(systemName: "gearshape")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 18, height: 18)
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .help("Configure external control CORS")
    .popover(isPresented: $isCORSPresented, arrowEdge: .bottom) {
      ExternalControlCORSSettingsPopover(
        draft: $corsDraft,
        originDraft: $originDraft,
        error: $corsError,
        onCancel: {
          isCORSPresented = false
        },
        onSave: saveCORS
      )
      .frame(width: 520)
      .padding(18)
    }
  }

  private func presentControllerSettings() {
    syncDraft()
    isControllerPresented = true
  }

  private func syncDraft() {
    draft = settings.externalControllerSettings
    addressDraft = draft.address
    secretDraft = draft.normalizedSecret
    error = nil
  }

  private func syncCORSDraft() {
    corsDraft = settings.externalControllerSettings.cors
    corsDraft.allowedOrigins = ExternalControllerCORSSettings.normalizedOrigins(corsDraft.allowedOrigins)
    originDraft = ""
    corsError = nil
  }

  private func save() {
    guard let parsed = Self.parseAddress(addressDraft) else {
      error = String(localized: "Listen address must use 127.0.0.1:<port>, for example 127.0.0.1:9097.")
      return
    }
    draft.host = parsed.host
    draft.port = parsed.port
    draft.secret = secretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    draft.cors.enabled = draft.enabled
    draft.cors.allowedOrigins = ExternalControllerCORSSettings.normalizedOrigins(draft.cors.allowedOrigins)
    if let validationError = draft.validationError {
      error = validationError
      return
    }
    guard appModel.updateExternalControllerSettings(draft) else {
      error = appModel.lastError
      return
    }
    isControllerPresented = false
  }

  private func saveCORS() {
    corsDraft.allowedOrigins = ExternalControllerCORSSettings.normalizedOrigins(corsDraft.allowedOrigins)
    if let validationError = corsDraft.validationError {
      corsError = validationError
      return
    }
    var controllerSettings = settings.externalControllerSettings
    corsDraft.enabled = controllerSettings.enabled
    controllerSettings.cors = corsDraft
    guard appModel.updateExternalControllerSettings(controllerSettings) else {
      corsError = appModel.lastError
      return
    }
    isCORSPresented = false
  }

  private func resetDashboardDraft() {
    dashboardNameDraft = ""
    dashboardURLDraft = "https://yacd.metacubex.one"
    dashboardReadOnlyDraft = true
    dashboardSecretDraft = ""
    dashboardTrustedForSecretAutofillDraft = false
    dashboardError = nil
  }

  private func saveDashboardProfile() {
    let trimmedName = dashboardNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      dashboardError = String(localized: "Dashboard name cannot be empty.")
      return
    }
    guard let url = URL(string: dashboardURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)),
          ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    else {
      dashboardError = String(localized: "Dashboard URL must start with http or https.")
      return
    }
    let profile = ExternalDashboardProfile(
      name: trimmedName,
      url: url,
      readOnly: dashboardReadOnlyDraft,
      trustedForSecretAutofill: !dashboardReadOnlyDraft && dashboardTrustedForSecretAutofillDraft
    )
    let secret = dashboardReadOnlyDraft ? nil : dashboardSecretDraft
    guard appModel.saveExternalDashboardProfile(profile, secret: secret) else {
      dashboardError = appModel.lastError
      return
    }
    resetDashboardDraft()
  }

  private func deleteDashboardProfile(_ profile: ExternalDashboardProfile) {
    appModel.deleteExternalDashboardProfile(profile)
    dashboardHealth[profile.id] = nil
  }

  private func runControllerHealthCheck() {
    controllerHealth = .checking
    let controllerSettings = settings.externalControllerSettings
    Task { @MainActor in
      controllerHealth = await healthChecker.checkController(settings: controllerSettings)
    }
  }

  private func runDashboardHealthCheck(_ profile: ExternalDashboardProfile) {
    dashboardHealth[profile.id] = .checking
    Task { @MainActor in
      dashboardHealth[profile.id] = await healthChecker.checkDashboard(baseURL: profile.url)
    }
  }

  private func healthSymbol(for result: ExternalControlHealthResult) -> String {
    switch result.status {
    case .idle:
      "heart"
    case .checking:
      "arrow.triangle.2.circlepath"
    case .healthy:
      "checkmark.circle.fill"
    case .failed:
      "exclamationmark.triangle.fill"
    }
  }

  private func dashboardProfileSymbol(for profile: ExternalDashboardProfile, plan: ExternalDashboardOpenPlan) -> String {
    switch plan.secretDelivery {
    case .fragment:
      "shield.checkered"
    case .manualCopy:
      "key"
    case .none:
      profile.readOnly ? "eye" : "pencil"
    }
  }

  private func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }

  private static func parseAddress(_ value: String) -> (host: String, port: Int)? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2,
          ExternalControllerSettings.isAllowedControllerHost(parts[0]),
          let port = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
    else {
      return nil
    }
    return (ExternalControllerSettings.defaultHost, port)
  }
}

private struct ExternalControlCORSSettingsPopover: View {
  @Binding var draft: ExternalControllerCORSSettings
  @Binding var originDraft: String
  @Binding var error: String?

  let onCancel: () -> Void
  let onSave: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("External Control CORS Settings", systemImage: "network")
        .font(.title3.weight(.semibold))

      Toggle("Allow Private Network Access", isOn: $draft.allowPrivateNetwork)
        .toggleStyle(.switch)

      VStack(alignment: .leading, spacing: 8) {
        Text("Allowed Origins")
          .font(.headline)

        VStack(spacing: 8) {
          ForEach(Array(draft.allowedOrigins.enumerated()), id: \.offset) { index, _ in
            HStack(spacing: 8) {
              TextField("https://dashboard.example", text: originBinding(at: index))
                .textFieldStyle(.roundedBorder)
              Button {
                draft.allowedOrigins.remove(at: index)
              } label: {
                Image(systemName: "trash")
                  .frame(width: 22, height: 22)
              }
              .buttonStyle(.borderedProminent)
              .tint(.red)
              .controlSize(.small)
              .help("Remove origin")
            }
          }
        }

        HStack(spacing: 8) {
          TextField("https://dashboard.example", text: $originDraft)
            .textFieldStyle(.roundedBorder)
            .onSubmit(addOrigin)
          Button(String(localized: "Add"), action: addOrigin)
            .disabled(originDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        Text("Always includes: \(ExternalControllerCORSSettings.fixedLocalOrigins.joined(separator: ", "))")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
          .background(.quaternary, in: SurfaceRadius.shape(SurfaceRadius.chip))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }

      if let error {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .lineLimit(2)
      }

      HStack {
        Spacer()
        Button(String(localized: "Cancel"), action: onCancel)
          .keyboardShortcut(.cancelAction)
        Button(String(localized: "Save"), action: onSave)
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func originBinding(at index: Int) -> Binding<String> {
    Binding(
      get: {
        guard draft.allowedOrigins.indices.contains(index) else { return "" }
        return draft.allowedOrigins[index]
      },
      set: { value in
        guard draft.allowedOrigins.indices.contains(index) else { return }
        draft.allowedOrigins[index] = value
      }
    )
  }

  private func addOrigin() {
    let trimmed = originDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    guard ExternalControllerCORSSettings.isValidOrigin(trimmed) else {
      error = ExternalControllerCORSSettings.invalidOriginMessage(trimmed)
      return
    }
    draft.allowedOrigins = ExternalControllerCORSSettings.normalizedOrigins(draft.allowedOrigins + [trimmed])
    originDraft = ""
    error = nil
  }
}

private struct ExternalControlSettingsSheet: View {
  @Binding var draft: ExternalControllerSettings
  @Binding var addressDraft: String
  @Binding var secretDraft: String
  @Binding var error: String?
  @State private var revealsSecret = false

  let onCancel: () -> Void
  let onSave: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("External Controller Listen Address", systemImage: "network")
        .font(.title3.weight(.semibold))

      VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .center, spacing: 14) {
          Text("Enable External Controller")
            .frame(width: 170, alignment: .leading)
          Toggle("Enable External Controller", isOn: $draft.enabled)
            .labelsHidden()
            .toggleStyle(.switch)
            .onChange(of: draft.enabled) { _, enabled in
              if !enabled {
                revealsSecret = false
              }
            }
        }

        labeledField("Controller Listen Address") {
          HStack(spacing: 8) {
            TextField("127.0.0.1:9097", text: $addressDraft)
              .textFieldStyle(.roundedBorder)
              .monospacedDigit()
              .disabled(!draft.enabled)
            copyButton(value: addressDraft, isEnabled: draft.enabled, help: "Copy listen address")
          }
        }

        labeledField("API Access Secret") {
          HStack(spacing: 8) {
            Group {
              if revealsSecret {
                TextField("set-your-secret", text: $secretDraft)
              } else {
                SecureField("set-your-secret", text: $secretDraft)
              }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(!draft.enabled)
            Button {
              revealsSecret.toggle()
            } label: {
              Image(systemName: revealsSecret ? "eye.slash" : "eye")
                .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .disabled(!draft.enabled)
            .help(revealsSecret ? "Hide API secret" : "Reveal API secret")
            copyButton(value: secretDraft, isEnabled: draft.enabled, help: "Copy API secret")
          }
        }
      }

      if let error {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .lineLimit(2)
      }

      Divider()

      HStack {
        Spacer()
        Button(String(localized: "Cancel"), action: onCancel)
          .keyboardShortcut(.cancelAction)
        Button(String(localized: "Save"), action: onSave)
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    HStack(alignment: .center, spacing: 14) {
      Text(localizedSettingsText(title))
        .frame(width: 170, alignment: .leading)
      content()
    }
  }

  private func copyButton(value: String, isEnabled: Bool, help: LocalizedStringResource) -> some View {
    Button {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(value, forType: .string)
    } label: {
      Image(systemName: "doc.on.doc")
        .frame(width: 22, height: 22)
    }
    .buttonStyle(.borderless)
    .disabled(!isEnabled || value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    .help(Text(help))
    .accessibilityLabel(Text(help))
  }
}

private func localizedSettingsText(_ value: String) -> String {
  NSLocalizedString(value, comment: "")
}

private func popoverHeader(_ title: LocalizedStringResource, systemImage: String) -> some View {
  Label {
    Text(title)
  } icon: {
    Image(systemName: systemImage)
  }
  .font(.title3.weight(.semibold))
}

private struct PortControl: View {
  private static let portRange = 1024...65535

  let title: String
  var description: String?
  @Binding var value: Int

  var body: some View {
    SettingsControlRow(title, description: description) {
      NumberStepperField(
        accessibilityLabel: title,
        value: $value,
        range: Self.portRange
      )
    }
  }
}

private struct NumberStepperField: View {
  let accessibilityLabel: String
  @Binding var value: Int
  let range: ClosedRange<Int>
  var step = 1
  var fieldWidth: CGFloat = 82
  @State private var draft = ""
  @FocusState private var isFocused: Bool

  var body: some View {
    HStack(spacing: 8) {
      // The draft commits on Return, focus loss, or the stepper — never per
      // keystroke. Ports feed updateRuntimeOverridesForAutoApply, so a live
      // commit would push transient values like "1789" (while typing "17890")
      // into a running core.
      TextField("", text: $draft)
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.trailing)
        .monospacedDigit()
        .frame(width: fieldWidth)
        .accessibilityLabel(localizedSettingsText(accessibilityLabel))
        .focused($isFocused)
        .onSubmit(commitDraft)
        .onChange(of: isFocused) { _, focused in
          if !focused {
            commitDraft()
          }
        }
        .onAppear(perform: syncDraft)
        .onChange(of: value) { _, _ in
          syncDraft()
        }

      Stepper(localizedSettingsText(accessibilityLabel), value: clampedValue, in: range, step: step)
        .labelsHidden()
    }
  }

  private var clampedValue: Binding<Int> {
    Binding(
      get: { clamped(value) },
      set: { newValue in value = clamped(newValue) }
    )
  }

  private func commitDraft() {
    guard let parsed = Int(draft) else {
      syncDraft()
      return
    }
    let committed = clamped(parsed)
    // Focus loss commits unconditionally, so skip the binding write when the
    // number didn't change — port bindings re-apply runtime settings on set.
    if committed != value {
      value = committed
    }
    syncDraft()
  }

  private func syncDraft() {
    let current = "\(clamped(value))"
    if draft != current {
      draft = current
    }
  }

  private func clamped(_ value: Int) -> Int {
    min(max(value, range.lowerBound), range.upperBound)
  }
}
