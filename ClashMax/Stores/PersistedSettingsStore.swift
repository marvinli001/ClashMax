import Foundation
import ServiceManagement

@MainActor
@Observable
final class PersistedSettingsStore {
  var overrides: RuntimeOverrides {
    didSet {
      saveRuntimeSettings(overrides)
    }
  }

  var proxyRoutingMode: ProxyRoutingMode = .systemProxy {
    didSet {
      saveCodable(proxyRoutingMode, forKey: Self.proxyRoutingModeDefaultsKey)
    }
  }

  var systemProxySettings = SystemProxySettings.default {
    didSet {
      saveCodable(systemProxySettings, forKey: Self.systemProxySettingsDefaultsKey)
    }
  }

  var ipv6Enabled = false {
    didSet {
      overrides.ipv6Enabled = ipv6Enabled
      defaults.set(ipv6Enabled, forKey: Self.ipv6EnabledDefaultsKey)
    }
  }

  var tunSettings = TunSettings.default {
    didSet {
      overrides.tunSettings = tunSettings
      saveCodable(tunSettings, forKey: Self.tunSettingsDefaultsKey)
    }
  }

  var networkExtensionRoutingSettings = NetworkExtensionRoutingSettings.default {
    didSet {
      saveCodable(networkExtensionRoutingSettings, forKey: Self.networkExtensionRoutingSettingsDefaultsKey)
    }
  }

  var ruleOverlaySettings = RuleOverlaySettings.disabled {
    didSet {
      overrides.ruleOverlay = ruleOverlaySettings
      saveCodable(ruleOverlaySettings, forKey: Self.ruleOverlaySettingsDefaultsKey)
    }
  }

  var delayTestSettings = DelayTestSettings.default {
    didSet {
      overrides.unifiedDelay = delayTestSettings.unifiedDelay
      saveCodable(delayTestSettings, forKey: Self.delayTestSettingsDefaultsKey)
    }
  }

  /// Mirrored into `overrides` like the settings above, so the next generated runtime config carries
  /// `geo-auto-update`, `geo-update-interval`, `geodata-mode` and `geox-url` (roadmap B5).
  var geoDatabaseSettings = GeoDatabaseSettings.default {
    didSet {
      overrides.geoDatabase = geoDatabaseSettings
      saveCodable(geoDatabaseSettings, forKey: Self.geoDatabaseSettingsDefaultsKey)
    }
  }

  var subscriptionFetchSettings = SubscriptionFetchSettings.default {
    didSet {
      saveCodable(subscriptionFetchSettings, forKey: Self.subscriptionFetchSettingsDefaultsKey)
      onSubscriptionFetchSettingsChange?()
    }
  }

  var menuBarPinnedGroupSettings = MenuBarPinnedGroupSettings.default {
    didSet {
      saveCodable(menuBarPinnedGroupSettings, forKey: Self.menuBarPinnedGroupSettingsDefaultsKey)
    }
  }

  /// Whether the status item shows the live upload/download rows next to the logo.
  /// Defaults to on so existing installs keep the 1.0.22 behavior; turning it off
  /// only changes what the status item draws, never traffic polling itself.
  var menuBarTrafficSpeedVisible = true {
    didSet {
      defaults.set(menuBarTrafficSpeedVisible, forKey: Self.menuBarTrafficSpeedVisibleDefaultsKey)
    }
  }

  var proxyPageSettings = ProxyPageSettings.default {
    didSet {
      saveCodable(proxyPageSettings, forKey: Self.proxyPageSettingsDefaultsKey)
    }
  }

  var globalShortcutSettings = GlobalShortcutSettings.default {
    didSet {
      saveCodable(globalShortcutSettings, forKey: Self.globalShortcutSettingsDefaultsKey)
      onGlobalShortcutSettingsChange?(globalShortcutSettings)
    }
  }

  var externalDashboardProfiles: [ExternalDashboardProfile] = [] {
    didSet {
      saveCodable(externalDashboardProfiles, forKey: Self.externalDashboardProfilesDefaultsKey)
    }
  }

  var networkPolicySettings = NetworkPolicySettings.default {
    didSet {
      saveCodable(networkPolicySettings, forKey: Self.networkPolicySettingsDefaultsKey)
    }
  }

  var appTheme = AppTheme.system {
    didSet {
      saveCodable(appTheme, forKey: Self.appThemeDefaultsKey)
    }
  }

  var externalControllerSettings = ExternalControllerSettings.default {
    didSet {
      syncExternalControllerSettings()
      saveExternalControllerSettings(externalControllerSettings)
    }
  }

  private(set) var appliedRuntimeSettingsSnapshot: AppliedRuntimeSettingsSnapshot?
  private(set) var launchSettings = LaunchSettings.default
  private(set) var initialTunHelperPromptHandled: Bool

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let loginItemService: any LoginItemManaging

  /// Fired after `subscriptionFetchSettings` changes. Assigned by `AppModel.init`.
  /// Unlike the `@Published` publisher this replaces, this runs *after* the property is
  /// updated, so a handler that re-reads the store observes the new value.
  @ObservationIgnored var onSubscriptionFetchSettingsChange: (() -> Void)?
  /// Fired after `globalShortcutSettings` changes. Assigned by `AppModel.init`.
  @ObservationIgnored var onGlobalShortcutSettingsChange: ((GlobalShortcutSettings) -> Void)?

  static let autoConnectOnLaunchDefaultsKey = "io.github.clashmax.autoConnectOnLaunch"
  static let silentStartDefaultsKey = "io.github.clashmax.silentStart"
  static let launchAtLoginDesiredDefaultsKey = "io.github.clashmax.launchAtLoginDesired"
  static let initialTunHelperPromptHandledDefaultsKey = "io.github.clashmax.initialTunHelperPromptHandled"
  private static let proxyRoutingModeDefaultsKey = "io.github.clashmax.proxyRoutingMode"
  private static let systemProxySettingsDefaultsKey = "io.github.clashmax.systemProxySettings"
  private static let runtimeSettingsDefaultsKey = "io.github.clashmax.runtimeSettings"
  private static let ipv6EnabledDefaultsKey = "io.github.clashmax.ipv6Enabled"
  private static let tunSettingsDefaultsKey = "io.github.clashmax.tunSettings"
  private static let tunDNSDefaultsVersionKey = "io.github.clashmax.tunDNSDefaultsVersion"
  private static let currentTunDNSDefaultsVersion = 1
  private static let networkExtensionRoutingSettingsDefaultsKey = "io.github.clashmax.networkExtensionRoutingSettings"
  private static let ruleOverlaySettingsDefaultsKey = "io.github.clashmax.ruleOverlaySettings"
  private static let delayTestSettingsDefaultsKey = "io.github.clashmax.delayTestSettings"
  private static let geoDatabaseSettingsDefaultsKey = "io.github.clashmax.geoDatabaseSettings"
  private static let subscriptionFetchSettingsDefaultsKey = "io.github.clashmax.subscriptionFetchSettings"
  private static let menuBarPinnedGroupSettingsDefaultsKey = "io.github.clashmax.menuBarPinnedGroupSettings"
  private static let menuBarTrafficSpeedVisibleDefaultsKey = "io.github.clashmax.menuBarTrafficSpeedVisible"
  private static let proxyPageSettingsDefaultsKey = "io.github.clashmax.proxyPageSettings"
  private static let globalShortcutSettingsDefaultsKey = "io.github.clashmax.globalShortcutSettings"
  private static let externalDashboardProfilesDefaultsKey = "io.github.clashmax.externalDashboardProfiles"
  private static let networkPolicySettingsDefaultsKey = "io.github.clashmax.networkPolicySettings"
  private static let appThemeDefaultsKey = "io.github.clashmax.appTheme"
  private static let externalControllerSettingsDefaultsKey = "io.github.clashmax.externalControllerSettings"
  private static let externalControllerCORSSettingsDefaultsKey = "io.github.clashmax.externalControllerCORSSettings"
  private static let appliedRuntimeSettingsSnapshotDefaultsKey = "io.github.clashmax.appliedRuntimeSettingsSnapshot"
  private static let persistedSecretPlaceholder = "__clashmax_per_run_secret__"

  init(
    loginItemService: any LoginItemManaging = MainAppLoginItemService(),
    defaults: UserDefaults = .standard
  ) {
    self.loginItemService = loginItemService
    self.defaults = defaults
    var launchOverrides = RuntimeOverrides.defaultForLaunch()
    if let runtimeSettings = Self.loadCodable(
      PersistedRuntimeSettings.self,
      forKey: Self.runtimeSettingsDefaultsKey,
      defaults: defaults
    ) {
      runtimeSettings.apply(to: &launchOverrides)
    }
    overrides = launchOverrides
    initialTunHelperPromptHandled = defaults.bool(forKey: Self.initialTunHelperPromptHandledDefaultsKey)
    let storedProxyRoutingMode = Self.loadCodable(
      ProxyRoutingMode.self,
      forKey: Self.proxyRoutingModeDefaultsKey,
      defaults: defaults
    ) ?? .systemProxy
    proxyRoutingMode = storedProxyRoutingMode
    systemProxySettings = Self.loadCodable(
      SystemProxySettings.self,
      forKey: Self.systemProxySettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    ipv6Enabled = defaults.bool(forKey: Self.ipv6EnabledDefaultsKey)
    let loadedTunSettings = Self.loadCodable(
      TunSettings.self,
      forKey: Self.tunSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    tunSettings = Self.migrateTunDNSDefaultsIfNeeded(loadedTunSettings, defaults: defaults)
    networkExtensionRoutingSettings = Self.loadCodable(
      NetworkExtensionRoutingSettings.self,
      forKey: Self.networkExtensionRoutingSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    ruleOverlaySettings = Self.loadCodable(
      RuleOverlaySettings.self,
      forKey: Self.ruleOverlaySettingsDefaultsKey,
      defaults: defaults
    ) ?? .disabled
    delayTestSettings = Self.loadCodable(
      DelayTestSettings.self,
      forKey: Self.delayTestSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    geoDatabaseSettings = Self.loadCodable(
      GeoDatabaseSettings.self,
      forKey: Self.geoDatabaseSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    subscriptionFetchSettings = Self.loadCodable(
      SubscriptionFetchSettings.self,
      forKey: Self.subscriptionFetchSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    menuBarPinnedGroupSettings = Self.loadCodable(
      MenuBarPinnedGroupSettings.self,
      forKey: Self.menuBarPinnedGroupSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    // `defaults.bool(forKey:)` cannot express "on unless the user turned it off",
    // so read the raw object: a missing key means the user never chose, and the
    // status item keeps showing speeds.
    menuBarTrafficSpeedVisible = defaults.object(forKey: Self.menuBarTrafficSpeedVisibleDefaultsKey) as? Bool ?? true
    proxyPageSettings = Self.loadCodable(
      ProxyPageSettings.self,
      forKey: Self.proxyPageSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    globalShortcutSettings = Self.loadCodable(
      GlobalShortcutSettings.self,
      forKey: Self.globalShortcutSettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    externalDashboardProfiles = Self.loadCodable(
      [ExternalDashboardProfile].self,
      forKey: Self.externalDashboardProfilesDefaultsKey,
      defaults: defaults
    ) ?? [
      ExternalDashboardProfile(name: "YACD", url: URL(string: "https://yacd.metacubex.one")!, readOnly: true),
      ExternalDashboardProfile(name: "MetaCubeX", url: URL(string: "https://metacubex.github.io/metacubexd")!, readOnly: true),
    ]
    networkPolicySettings = Self.loadCodable(
      NetworkPolicySettings.self,
      forKey: Self.networkPolicySettingsDefaultsKey,
      defaults: defaults
    ) ?? .default
    appTheme = Self.loadCodable(
      AppTheme.self,
      forKey: Self.appThemeDefaultsKey,
      defaults: defaults
    ) ?? .system
    let migratedCORSSettings = Self.loadCodable(
      ExternalControllerCORSSettings.self,
      forKey: Self.externalControllerCORSSettingsDefaultsKey,
      defaults: defaults
    ).map(ExternalControllerCORSSettings.removingLegacyDefaultPanelOrigins)
    externalControllerSettings = Self.loadExternalControllerSettings(
      defaults: defaults,
      migratedCORSSettings: migratedCORSSettings
    )
    appliedRuntimeSettingsSnapshot = Self.loadCodable(
      AppliedRuntimeSettingsSnapshot.self,
      forKey: Self.appliedRuntimeSettingsSnapshotDefaultsKey,
      defaults: defaults
    )
    overrides.tunSettings = tunSettings
    overrides.ruleOverlay = ruleOverlaySettings
    overrides.ipv6Enabled = ipv6Enabled
    overrides.unifiedDelay = delayTestSettings.unifiedDelay
    overrides.geoDatabase = geoDatabaseSettings
    syncExternalControllerSettings()
    refreshLaunchSettings()
  }

  func refreshLaunchSettings() {
    let refreshed = LaunchSettings(
      launchAtLogin: Self.isLoginItemRegistered(loginItemService.status),
      autoConnectOnLaunch: defaults.bool(forKey: Self.autoConnectOnLaunchDefaultsKey),
      silentStart: defaults.bool(forKey: Self.silentStartDefaultsKey),
      statusMessage: Self.loginItemStatusMessage(for: loginItemService.status)
    )
    // Called from applicationDidBecomeActive, so skip the publish when nothing
    // actually changed.
    guard refreshed != launchSettings else { return }
    launchSettings = refreshed
  }

  @discardableResult
  func updateLaunchAtLogin(_ enabled: Bool) async throws -> Bool {
    // Intent is stored before talking to SMAppService so a failed registration
    // still leaves a record of what the user asked for; the launch-time repair
    // path retries from that intent once the underlying condition clears.
    defaults.set(enabled, forKey: Self.launchAtLoginDesiredDefaultsKey)
    if enabled {
      try loginItemService.register()
    } else {
      try await loginItemService.unregister()
    }
    refreshLaunchSettings()
    if loginItemService.status == .requiresApproval {
      loginItemService.openSystemSettingsLoginItems()
    }
    return true
  }

  /// Re-asserts the login-item registration when the user previously enabled
  /// launch-at-login but macOS no longer has an active registration for this
  /// app — typically because the registered copy was moved, rebuilt, or
  /// deleted, which strands the Background Task Management record. A pending
  /// System Settings approval is deliberately left alone: register() cannot
  /// override the user's decision there, and re-asserting would only churn the
  /// BTM record.
  func repairLaunchAtLoginRegistrationIfNeeded() {
    guard LaunchAtLoginRepairPolicy.shouldAttemptRepair(
      desired: defaults.bool(forKey: Self.launchAtLoginDesiredDefaultsKey),
      status: loginItemService.status
    ) else { return }
    try? loginItemService.register()
    refreshLaunchSettings()
  }

  func setAutoConnectOnLaunch(_ enabled: Bool) {
    defaults.set(enabled, forKey: Self.autoConnectOnLaunchDefaultsKey)
    refreshLaunchSettings()
  }

  func setSilentStart(_ enabled: Bool) {
    defaults.set(enabled, forKey: Self.silentStartDefaultsKey)
    refreshLaunchSettings()
  }

  func markInitialTunHelperPromptHandled() {
    initialTunHelperPromptHandled = true
    defaults.set(true, forKey: Self.initialTunHelperPromptHandledDefaultsKey)
  }

  func openLoginItemsSettings() {
    loginItemService.openSystemSettingsLoginItems()
  }

  func backupSnapshot() -> BackupSettingsSnapshot {
    BackupSettingsSnapshot(
      runtimeSettings: PersistedRuntimeSettings(overrides: overrides),
      proxyRoutingMode: proxyRoutingMode,
      systemProxySettings: systemProxySettings,
      ipv6Enabled: ipv6Enabled,
      tunSettings: tunSettings,
      networkExtensionRoutingSettings: networkExtensionRoutingSettings,
      ruleOverlaySettings: ruleOverlaySettings,
      delayTestSettings: delayTestSettings,
      geoDatabaseSettings: geoDatabaseSettings,
      subscriptionFetchSettings: subscriptionFetchSettings,
      menuBarPinnedGroupSettings: menuBarPinnedGroupSettings,
      menuBarTrafficSpeedVisible: menuBarTrafficSpeedVisible,
      proxyPageSettings: proxyPageSettings,
      globalShortcutSettings: globalShortcutSettings,
      externalDashboardProfiles: externalDashboardProfiles,
      networkPolicySettings: networkPolicySettings,
      appTheme: appTheme,
      externalControllerSettings: BackupExternalControllerSettings(settings: externalControllerSettings)
    )
  }

  func applyBackupSnapshot(_ snapshot: BackupSettingsSnapshot) {
    proxyRoutingMode = snapshot.proxyRoutingMode
    systemProxySettings = snapshot.systemProxySettings
    ipv6Enabled = snapshot.ipv6Enabled
    tunSettings = snapshot.tunSettings
    networkExtensionRoutingSettings = snapshot.networkExtensionRoutingSettings
    ruleOverlaySettings = snapshot.ruleOverlaySettings
    delayTestSettings = snapshot.delayTestSettings
    geoDatabaseSettings = snapshot.geoDatabaseSettings
    subscriptionFetchSettings = snapshot.subscriptionFetchSettings
    menuBarPinnedGroupSettings = snapshot.menuBarPinnedGroupSettings
    menuBarTrafficSpeedVisible = snapshot.menuBarTrafficSpeedVisible
    proxyPageSettings = snapshot.proxyPageSettings
    globalShortcutSettings = snapshot.globalShortcutSettings
    externalDashboardProfiles = snapshot.externalDashboardProfiles
    networkPolicySettings = snapshot.networkPolicySettings
    appTheme = snapshot.appTheme
    externalControllerSettings = snapshot.externalControllerSettings.restoredSettings()

    var restoredOverrides = overrides
    snapshot.runtimeSettings.apply(to: &restoredOverrides)
    restoredOverrides.ipv6Enabled = ipv6Enabled
    restoredOverrides.tunSettings = tunSettings
    restoredOverrides.ruleOverlay = ruleOverlaySettings
    restoredOverrides.unifiedDelay = delayTestSettings.unifiedDelay
    restoredOverrides.geoDatabase = geoDatabaseSettings
    restoredOverrides.externalControllerHost = externalControllerSettings.normalizedHost
    restoredOverrides.externalControllerPort = externalControllerSettings.normalizedPort
    restoredOverrides.secret = externalControllerSettings.normalizedSecret
    restoredOverrides.externalControllerCORS = externalControllerSettings.runtimeCORS
    overrides = restoredOverrides
    clearAppliedRuntimeSettingsSnapshot()
    refreshLaunchSettings()
  }

  func updateTunSettings(_ settings: TunSettings) {
    tunSettings = settings
  }

  func syncExternalControllerSettings() {
    let settings = externalControllerSettings
    overrides.externalControllerHost = settings.normalizedHost
    overrides.externalControllerPort = settings.normalizedPort
    overrides.secret = settings.normalizedSecret
    overrides.externalControllerCORS = settings.runtimeCORS
  }

  func recordAppliedRuntimeSettingsSnapshot(_ snapshot: AppliedRuntimeSettingsSnapshot) {
    appliedRuntimeSettingsSnapshot = snapshot
    saveCodable(
      sanitizedAppliedRuntimeSettingsSnapshot(snapshot),
      forKey: Self.appliedRuntimeSettingsSnapshotDefaultsKey
    )
  }

  func clearAppliedRuntimeSettingsSnapshot() {
    appliedRuntimeSettingsSnapshot = nil
    defaults.removeObject(forKey: Self.appliedRuntimeSettingsSnapshotDefaultsKey)
  }

  private func saveExternalControllerSettings(_ settings: ExternalControllerSettings) {
    var sanitized = settings
    sanitized.secret = Self.persistedSecretPlaceholder
    saveCodable(sanitized, forKey: Self.externalControllerSettingsDefaultsKey)
  }

  private func saveRuntimeSettings(_ overrides: RuntimeOverrides) {
    saveCodable(PersistedRuntimeSettings(overrides: overrides), forKey: Self.runtimeSettingsDefaultsKey)
  }

  private func sanitizedAppliedRuntimeSettingsSnapshot(
    _ snapshot: AppliedRuntimeSettingsSnapshot
  ) -> AppliedRuntimeSettingsSnapshot {
    var sanitized = snapshot
    sanitized.overrides.secret = Self.persistedSecretPlaceholder
    return sanitized
  }

  private static func loadExternalControllerSettings(
    defaults: UserDefaults,
    migratedCORSSettings: ExternalControllerCORSSettings?
  ) -> ExternalControllerSettings {
    var settings = loadCodable(
      ExternalControllerSettings.self,
      forKey: Self.externalControllerSettingsDefaultsKey,
      defaults: defaults
    ) ?? ExternalControllerSettings(cors: migratedCORSSettings ?? .default)
    settings.secret = ExternalControllerSettings.generateSecret()
    settings.cors = ExternalControllerCORSSettings.removingLegacyDefaultPanelOrigins(settings.cors)
    return settings
  }

  private func saveCodable<T: Encodable>(_ value: T, forKey key: String) {
    guard let data = try? JSONEncoder().encode(value) else { return }
    defaults.set(data, forKey: key)
  }

  private static func loadCodable<T: Decodable>(_ type: T.Type, forKey key: String, defaults: UserDefaults) -> T? {
    guard let data = defaults.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private static func migrateTunDNSDefaultsIfNeeded(_ settings: TunSettings, defaults: UserDefaults) -> TunSettings {
    let storedVersion = defaults.integer(forKey: tunDNSDefaultsVersionKey)
    guard storedVersion < currentTunDNSDefaultsVersion else {
      return settings
    }
    defaults.set(currentTunDNSDefaultsVersion, forKey: tunDNSDefaultsVersionKey)
    guard settings.dns == .legacyEmpty else {
      return settings
    }
    var migrated = settings
    migrated.dns = .default
    saveCodable(migrated, forKey: tunSettingsDefaultsKey, defaults: defaults)
    return migrated
  }

  private static func saveCodable<T: Encodable>(_ value: T, forKey key: String, defaults: UserDefaults) {
    guard let data = try? JSONEncoder().encode(value) else { return }
    defaults.set(data, forKey: key)
  }

  private static func isLoginItemRegistered(_ status: SMAppService.Status) -> Bool {
    // .requiresApproval reads as OFF: macOS will not launch the app in that
    // state (the user disabled it in System Settings or never approved it), so
    // showing the toggle as on would misreport what happens at next login.
    // The status message row carries the approval instructions.
    switch status {
    case .enabled:
      return true
    case .requiresApproval, .notRegistered, .notFound:
      return false
    @unknown default:
      return false
    }
  }

  private static func loginItemStatusMessage(for status: SMAppService.Status) -> String {
    switch status {
    case .enabled:
      return String(localized: "ClashMax will launch when you log in.")
    case .requiresApproval:
      return String(localized: "Approve ClashMax in System Settings > General > Login Items & Extensions.")
    case .notRegistered:
      return String(localized: "Launch at login is not registered.")
    case .notFound:
      return String(localized: "macOS could not find the ClashMax login item service.")
    @unknown default:
      return String(localized: "macOS reported an unknown login item state.")
    }
  }
}
