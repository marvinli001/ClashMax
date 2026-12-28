import AppKit
import Foundation
import ServiceManagement
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

private enum AppStartupAbort: Error {
  case waitingForTunHelper
}

private enum RuntimeSettingsApplyFailure: Error {
  case followUpFailed(String)
}

private enum RuntimeStopPurpose {
  case userInitiated
  case safetyShutdown
  case settingsApplyRestart
  case profileChange
  case termination

  var continuesAfterNetworkExtensionStopFailure: Bool {
    self == .termination
  }

  var schedulesPreviewRestart: Bool {
    self == .userInitiated
  }

  var preservesRuntimeSettingsApplyTask: Bool {
    self == .settingsApplyRestart
  }

  /// A start follows this stop without the user in between, so the ports the helper's Mihomo held
  /// are about to be bound again.
  var isFollowedByStart: Bool {
    self == .settingsApplyRestart || self == .profileChange
  }
}

private struct RuntimeStopResult {
  var coreStopError: Error?
  var helperStopError: Error?
  var networkExtensionStopError: Error?
  var networkExtensionDNSRestoreError: Error?
  var tunDNSRestoreError: Error?
  var systemProxyRestoreError: Error?
  var didRunLocalCleanup = false

  static let success = RuntimeStopResult(didRunLocalCleanup: true)

  var succeeded: Bool {
    coreStopError == nil
      && helperStopError == nil
      && networkExtensionStopError == nil
      && networkExtensionDNSRestoreError == nil
      && tunDNSRestoreError == nil
      && systemProxyRestoreError == nil
  }

  var localCleanupSucceeded: Bool {
    didRunLocalCleanup
      && coreStopError == nil
      && helperStopError == nil
      && networkExtensionDNSRestoreError == nil
      && tunDNSRestoreError == nil
      && systemProxyRestoreError == nil
  }

  var userFacingMessage: String? {
    if let networkExtensionDNSRestoreError {
      return "Could not restore Network Extension DNS settings: \(UserFacingError.message(for: networkExtensionDNSRestoreError))"
    }
    if let tunDNSRestoreError {
      return "Could not restore TUN DNS settings: \(UserFacingError.message(for: tunDNSRestoreError))"
    }
    if let systemProxyRestoreError {
      return "Could not restore System Proxy settings: \(UserFacingError.message(for: systemProxyRestoreError))"
    }
    if let helperStopError {
      return "Could not stop TUN helper cleanly: \(UserFacingError.message(for: helperStopError))"
    }
    if let networkExtensionStopError {
      return "Could not stop Network Extension cleanly: \(UserFacingError.message(for: networkExtensionStopError))"
    }
    if let coreStopError {
      return "Could not stop Mihomo cleanly: \(UserFacingError.message(for: coreStopError))"
    }
    return nil
  }
}

private struct NetworkExtensionStopCleanupResult {
  var transparentProxyStopError: Error?
  var dnsRestoreError: Error?
}

private extension TunDiagnosticsSnapshot {
  var repairableRoutingIssue: TunDiagnosticCheck? {
    checks.first { check in
      check.status == .fail && check.suggestedRepair == .routing
    } ?? checks.first { check in
      check.status == .warn && check.suggestedRepair == .routing
    }
  }

  var hasRepairableRoutingIssue: Bool {
    repairableRoutingIssue != nil
  }

  var repairableRoutingIssueMessage: String {
    guard let issue = repairableRoutingIssue else {
      return "a repairable routing issue"
    }
    return "\(issue.title) — \(issue.message)"
  }

  /// True when the only thing between this snapshot and a clean bill of health is a route
  /// warning that no live probe has contradicted yet. macOS split routes leave the default route
  /// on the physical interface even on a perfectly working TUN, so the route table alone must not
  /// be allowed to order a helper restart — the data plane decides (issue #19).
  var needsDataPlaneConfirmation: Bool {
    guard !externalProbeIncluded, let issue = repairableRoutingIssue else { return false }
    return issue.id == "default-route" && issue.status == .warn
  }
}

private enum LastErrorOrigin {
  case networkExtension
}

enum SystemDNSOverrideState: Equatable, Sendable {
  case inactive
  case applying
  case applied(serviceCount: Int)
  case restoring
  case restored
  case applyFailed(String)
  case restoreFailed(String)

  var displayName: String {
    switch self {
    case .inactive:
      return String(localized: "Inactive")
    case .applying:
      return String(localized: "Applying")
    case let .applied(serviceCount):
      return serviceCount > 0
        ? String(format: String(localized: "Applied (%lld)"), serviceCount)
        : String(localized: "Applied")
    case .restoring:
      return String(localized: "Restoring")
    case .restored:
      return String(localized: "Restored")
    case .applyFailed:
      return String(localized: "Apply Failed")
    case .restoreFailed:
      return String(localized: "Restore Failed")
    }
  }

  var errorMessage: String? {
    switch self {
    case let .applyFailed(message), let .restoreFailed(message):
      return message
    case .inactive, .applying, .applied, .restoring, .restored:
      return nil
    }
  }
}

typealias NetworkExtensionSystemDNSState = SystemDNSOverrideState

private extension SystemDNSOverrideState {
  var diagnosticsApplied: Bool {
    if case .applied = self {
      return true
    }
    return false
  }

  var diagnosticsStatus: String {
    switch self {
    case .inactive:
      return "inactive"
    case .applying:
      return "applying"
    case .applied:
      return "applied"
    case .restoring:
      return "restoring"
    case .restored:
      return "restored"
    case .applyFailed:
      return "apply_failed"
    case .restoreFailed:
      return "restore_failed"
    }
  }
}

struct AppNotice: Equatable, Identifiable {
  enum Tone: Equatable {
    case info
    case success
    case warning
  }

  let id: UUID
  var message: String
  var tone: Tone
  /// When the notice was posted; the in-window toast keys its auto-dismiss off this.
  var postedAt: Date

  init(id: UUID = UUID(), message: String, tone: Tone, postedAt: Date = Date()) {
    self.id = id
    self.message = message
    self.tone = tone
    self.postedAt = postedAt
  }

  var symbolName: String {
    switch tone {
    case .info:
      return "info.circle.fill"
    case .success:
      return "checkmark.circle.fill"
    case .warning:
      return "exclamationmark.triangle.fill"
    }
  }

  /// How long the toast stays up after the notice is posted. Warnings stay a little longer.
  var displayDuration: TimeInterval {
    tone == .warning ? 8 : 4
  }

  /// What is left of `displayDuration` at `now`. Counted from `postedAt`, not from when a window
  /// first showed the toast: a notice posted while the window was closed has already had its time,
  /// and opening the window later must not replay it for the full duration.
  func remainingDisplayDuration(now: Date = Date()) -> TimeInterval {
    displayDuration - now.timeIntervalSince(postedAt)
  }
}

/// Opens the Proxies page on one group. The dashboard's group rows and its Current Node popover set
/// it; `ProxiesView` consumes and clears it, the same hand-off `RoutingSimulationRequest` uses.
struct ProxiesPageRequest: Identifiable, Equatable {
  let id: UUID
  /// The group to select, or `nil` to show all groups. Either request clears the retained search.
  var groupName: String?

  init(id: UUID = UUID(), groupName: String?) {
    self.id = id
    self.groupName = groupName
  }
}

/// One error waiting for the user's acknowledgement.
///
/// Errors used to sit as a red line in the status strip, where they were easy to miss and
/// impossible to act on. Every published `lastError` now raises a native alert exactly once and
/// lands in the Logs page as the permanent record; the strip is left to the runtime state.
struct AppErrorAlert: Equatable, Identifiable {
  let id: UUID
  var message: String
  var details: String?

  init(id: UUID = UUID(), message: String, details: String? = nil) {
    self.id = id
    self.message = message
    self.details = details
  }
}

struct InitialTunHelperPrompt: Equatable {
  enum PrimaryAction: Equatable {
    case install
    case openSettings
    case relocate
  }

  /// The step the flow is waiting on. `primaryAction` and the sheet's step list
  /// are both derived from this so the button can never disagree with the
  /// progress the user sees.
  var stage: HelperSetupStage
  var statusMessage: String

  var primaryAction: PrimaryAction {
    switch stage {
    case .relocate:
      return .relocate
    case .approve:
      return .openSettings
    case .install, .ready, .failed:
      return .install
    }
  }

  var primaryButtonTitle: String {
    switch stage {
    case let .relocate(issue):
      return issue.allowsAutomaticRelocation
        ? String(localized: "Move to Applications")
        : String(localized: "Show in Finder")
    case .approve:
      return String(localized: "Open Login Items")
    case .failed:
      return String(localized: "Try Again")
    case .install, .ready:
      return String(localized: "Install Helper")
    }
  }

  /// True while macOS owns the next move and ClashMax is only watching for it.
  var isWaitingOnSystemSettings: Bool {
    stage == .approve
  }
}

struct RuntimeDiagnosticsReport: Equatable, Sendable {
  static let redactedSecret = "<redacted>"

  var generatedAt: Date
  var statusSummary: String
  var profileName: String
  var runtimeOwner: RuntimeOwner
  var routingMode: ProxyRoutingMode
  var runMode: RunMode
  var controllerHost: String
  var controllerPort: Int
  var controllerSecret: String
  var coreStatus: String
  var systemProxyEnabled: Bool
  var tunEnabled: Bool
  var networkExtensionEnabled: Bool
  var tunSystemDNS: String
  var networkExtensionSystemDNS: String
  var tunDNSMode: String
  /// `tun.dns-mode` as the running core reports it (`GET /configs`), "default" when unset or unread.
  var tunCoreDNSMode: String = TunDNSMode.unsetDisplayName
  var ruleOverlaySummary: String
  var helperDetail: TunnelHelperStatusDetail
  var tunDiagnostics: TunDiagnosticsSnapshot
  var networkExtensionDiagnostics: NetworkExtensionDiagnosticsSnapshot
  var readinessIssue: String?
  var lastError: String?
  var recentLogs: [String]
  var helperLogs: [String]
  var publicIPInfo: PublicIPInfo?
  var probeHost: String = ""
  var proxyEffect: ProxyEffectDiagnosticsSnapshot?
  var fakeIP: FakeIPDiagnosticsSnapshot?
  var geoDatabases: GeoDatabaseDiagnosticsSnapshot?
  /// Reported whenever the running config opened an inbound (roadmap C3). An exposed port is the
  /// kind of fact a bug report has to carry even when the reporter never noticed it.
  var listenerExposure: ListenerExposureSnapshot?
  /// The core's resident memory, when it has reported a reading (`/memory`).
  var coreMemory: CoreMemorySample?

  var plainText: String {
    let lines = rawLines().map(redacted)
    return lines.joined(separator: "\n")
  }

  private func rawLines() -> [String] {
    var lines = [
      "ClashMax Runtime Diagnostics",
      "Generated: \(generatedAt.formatted(date: .numeric, time: .standard))",
    ]
    lines.append(contentsOf: stateLines)
    lines.append(contentsOf: proxyEffectReportLines())
    if let fakeIP {
      lines.append(contentsOf: fakeIP.plainTextLines)
    }
    if let geoDatabases {
      lines.append(contentsOf: geoDatabases.plainTextLines)
    }
    if let listenerExposure {
      lines.append(contentsOf: listenerExposure.plainTextLines)
    }
    if let coreMemory, coreMemory.hasReading {
      lines.append("Core Memory: \(coreMemory.formattedInUse)")
    }
    if let readinessIssue {
      lines.append("Readiness: \(readinessIssue)")
    }
    if let lastError {
      lines.append("Last Error: \(lastError)")
    }
    if !tunDiagnostics.checks.isEmpty {
      lines.append("TUN Checks:")
      lines.append(contentsOf: tunDiagnostics.checks.map { "- \($0.title): \($0.status.displayName) - \($0.message)" })
    }
    if !helperLogs.isEmpty {
      lines.append("Helper Logs:")
      lines.append(contentsOf: helperLogs.suffix(Self.reportedHelperLogLimit).map { "- \($0)" })
    }
    if !recentLogs.isEmpty {
      lines.append("Runtime Logs:")
      lines.append(contentsOf: recentLogs.suffix(Self.reportedRuntimeLogLimit).map { "- \($0)" })
    }
    return lines
  }

  /// Status, routing, controller and helper facts — shared with the diagnostic bundle (roadmap A5),
  /// which arranges the rest of the report into its own sections.
  /// Shared with the diagnostic bundle so both name the same three DNS facts.
  var tunDNSLine: String {
    "TUN DNS: \(tunSystemDNS) / \(tunDNSMode) / dns-mode: \(tunCoreDNSMode)"
  }

  var stateLines: [String] {
    [
      "Status: \(statusSummary)",
      "Profile: \(profileName)",
      "Runtime Owner: \(runtimeOwner.rawValue)",
      "Routing Mode: \(routingMode.displayName)",
      "Run Mode: \(runMode.displayName)",
      "Controller: \(controllerHost):\(controllerPort)",
      "Controller Secret: \(controllerSecret)",
      "Core: \(coreStatus)",
      "System Proxy: \(systemProxyEnabled ? "enabled" : "disabled")",
      "TUN: \(tunEnabled ? "enabled" : "disabled")",
      "NE Proxy: \(networkExtensionEnabled ? "enabled" : "disabled")",
      tunDNSLine,
      "NE System DNS: \(networkExtensionSystemDNS)",
      "Rule Overlay: \(ruleOverlaySummary)",
      "Helper Service: \(helperDetail.serviceStatus.displayName)",
      "Helper Fingerprint: \(helperFingerprintSummary)",
      "Helper Protocol: \(helperDetail.protocolVersion.map { "v\($0)" } ?? "unknown")",
      "Helper Build: \(helperDetail.helperBuildVersion ?? "unknown")",
      "Helper Running: \(helperDetail.pid.map { "pid \($0)" } ?? (helperDetail.running ? "yes" : "no"))",
      "Helper Safe Paths: helper validates bundled core, runtime config, and work directory before launch",
      "Helper Status: \(helperDetail.message)",
      "TUN Diagnostics: \(tunDiagnostics.summaryLabel)",
      "NE Diagnostics: TCP \(networkExtensionDiagnostics.activeTCPBridgeCount), UDP \(networkExtensionDiagnostics.activeUDPBridgeCount), DNS \(networkExtensionDiagnostics.dnsCaptureCount)",
    ]
  }

  // A report that carries 12 runtime lines cannot explain a failure that took
  // longer than a few seconds to develop, which is what made ClashMax issues
  // unactionable (discussion #25). These are still small enough to paste.
  static let reportedRuntimeLogLimit = 200
  static let reportedHelperLogLimit = 40

  /// The diagnostic bundle passes `includingPublicIP: false` and states the address is redacted:
  /// even the masked form narrows the egress to one network, which a public bug report should not.
  func proxyEffectReportLines(includingPublicIP: Bool = true) -> [String] {
    var lines = includingPublicIP ? ["Public IP: \(publicIPSummary)"] : []
    lines.append(contentsOf: [
      "Public IP Region: \(publicIPRegionSummary)",
      "Probe Host: \(probeHost.isEmpty ? "—" : probeHost)",
    ])
    if let proxyEffect {
      lines.append("Current Node: \(proxyEffect.currentNodeSummary)")
      lines.append("Rule Policy: \(proxyEffect.probePolicy ?? "—")")
      lines.append("Rule Probe: \(proxyEffect.ruleProbeSummary)")
      lines.append("Proxy Effect: \(proxyEffect.statusLabel) - \(proxyEffect.reason)")
      if !proxyEffect.recoveryActions.isEmpty {
        lines.append("Recovery Actions:")
        lines.append(contentsOf: proxyEffect.recoveryActions.map { "- \($0)" })
      }
    }
    return lines
  }

  private var publicIPSummary: String {
    // The full egress IP is sensitive-by-default; the shared report only carries a masked form.
    publicIPInfo?.maskedAddress ?? "Unavailable"
  }

  private var publicIPRegionSummary: String {
    if let region = proxyEffect?.publicIPRegion {
      return region
    }
    // The country is known as soon as the lookup returns, before there is a node to judge it by.
    return publicIPInfo.map(ProxyEffectDiagnosticsBuilder.regionLabel(for:)) ?? "Unknown"
  }

  private var helperFingerprintSummary: String {
    guard helperDetail.fingerprintRecorded else {
      return "not recorded"
    }
    switch helperDetail.fingerprintMatches {
    case true:
      return "match"
    case false:
      return "mismatch"
    case nil:
      return "unknown"
    }
  }

  private func redacted(_ value: String) -> String {
    let trimmedSecret = controllerSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedSecret.isEmpty else {
      return value.replacingOccurrences(of: "Controller Secret: ", with: "Controller Secret: \(Self.redactedSecret)")
    }
    return value
      .replacingOccurrences(of: "Bearer \(trimmedSecret)", with: "Bearer \(Self.redactedSecret)")
      .replacingOccurrences(of: trimmedSecret, with: Self.redactedSecret)
  }
}

private enum EffectiveRuntimeConfigValidationIntent: Equatable {
  case disabled
  case validateOptionalCore
  case requireCore
}

struct ProviderSideLoadPreflightResult: Equatable, Sendable {
  var profileID: Profile.ID
  var fileName: String
  var checkedAt: Date
  var message: String?
}

enum ProviderSideLoadPreflightStatus: Equatable {
  case idle
  case running(ProviderSideLoadPreflightResult)
  case succeeded(ProviderSideLoadPreflightResult)
  case failed(ProviderSideLoadPreflightResult)

  func message(for profileID: Profile.ID) -> String? {
    switch self {
    case .idle:
      return nil
    case let .running(result):
      guard result.profileID == profileID else { return nil }
      return String(format: String(localized: "Preflighting provider file %@..."), result.fileName)
    case let .succeeded(result):
      guard result.profileID == profileID else { return nil }
      return String(format: String(localized: "Provider side-load preflight passed for %@."), result.fileName)
    case let .failed(result):
      guard result.profileID == profileID else { return nil }
      if let message = result.message, !message.isEmpty {
        return String(
          format: String(localized: "Provider side-load preflight failed for %@: %@"),
          result.fileName,
          message
        )
      }
      return String(format: String(localized: "Provider side-load preflight failed for %@."), result.fileName)
    }
  }

  func isRunning(for profileID: Profile.ID) -> Bool {
    guard case let .running(result) = self else { return false }
    return result.profileID == profileID
  }
}

enum ProxyGroupProfileOrdering {
  /// Restores the configured proxy-group order on runtime groups.
  ///
  /// Mihomo's `/proxies` response is a JSON object with no reliable ordering, so
  /// runtime groups are reordered to follow `profileOrder` (the profile preview
  /// groups parsed from the YAML `proxy-groups` list). Groups missing from
  /// `profileOrder` keep their original runtime order and are appended after the
  /// configuration-ordered groups.
  static func ordered(_ runtimeGroups: [ProxyGroup], matching profileOrder: [ProxyGroup]) -> [ProxyGroup] {
    guard !profileOrder.isEmpty else { return runtimeGroups }
    var rank: [String: Int] = [:]
    for (index, group) in profileOrder.enumerated() where rank[group.name] == nil {
      rank[group.name] = index
    }
    return runtimeGroups.enumerated().sorted { lhs, rhs in
      switch (rank[lhs.element.name], rank[rhs.element.name]) {
      case let (left?, right?):
        return left == right ? lhs.offset < rhs.offset : left < right
      case (.some, .none):
        return true
      case (.none, .some):
        return false
      case (.none, .none):
        return lhs.offset < rhs.offset
      }
    }
    .map(\.element)
  }
}

@MainActor
protocol ProviderSideLoadPreflightRunning {
  func preflight(
    profile: Profile,
    providerFileURL: URL,
    paths: RuntimePaths,
    overrides: RuntimeOverrides,
    selectionOverrides: [String: String],
    runtimeSnippets: [RuntimeSnippet],
    runtimeOptions: RuntimeConfigOptions,
    coreURL: URL
  ) async throws
}

@MainActor
struct MihomoProviderSideLoadPreflightRunner: ProviderSideLoadPreflightRunning {
  var materializer: RuntimeConfigMaterializer
  var runtimeConfigValidator: any RuntimeConfigValidating

  init(
    materializer: RuntimeConfigMaterializer = RuntimeConfigMaterializer(),
    runtimeConfigValidator: any RuntimeConfigValidating = MihomoRuntimeConfigValidator()
  ) {
    self.materializer = materializer
    self.runtimeConfigValidator = runtimeConfigValidator
  }

  func preflight(
    profile: Profile,
    providerFileURL: URL,
    paths: RuntimePaths,
    overrides: RuntimeOverrides,
    selectionOverrides: [String: String],
    runtimeSnippets: [RuntimeSnippet],
    runtimeOptions: RuntimeConfigOptions,
    coreURL: URL
  ) async throws {
    let preflightDirectory = paths.runtime.appendingPathComponent(
      "provider-side-load-preflight-\(UUID().uuidString)",
      isDirectory: true
    )
    try SecureFileIO.createPrivateDirectory(at: preflightDirectory)
    defer {
      try? FileManager.default.removeItem(at: preflightDirectory)
    }

    var preflightOverrides = overrides
    preflightOverrides.tunEnabled = false
    var options = runtimeOptions
    options.apply(profile: profile)
    options.runtimeSnippets = runtimeSnippets
    let materialization = try await materializer.materializeResult(
      RuntimeConfigMaterializationRequest(
        profileName: profile.name,
        sourcePath: profile.originalConfigPath,
        runtimeConfigURL: preflightDirectory.appendingPathComponent("runtime.yaml"),
        providerContentURL: preflightDirectory.appendingPathComponent("provider.txt"),
        overrides: preflightOverrides,
        selectionOverrides: selectionOverrides,
        options: options,
        retainedGenerationCount: 0,
        sideLoadedProviderContentPath: providerFileURL.path
      )
    )
    try await runtimeConfigValidator.validate(
      coreURL: coreURL,
      configURL: materialization.runtimeConfigURL,
      workDirectory: preflightDirectory
    )
  }
}

@MainActor
@Observable
final class AppModel {
  var selectedSection: AppSection = .home
  var overrides: RuntimeOverrides {
    get { settings.overrides }
    set { settings.overrides = newValue }
  }

  var proxyRoutingMode: ProxyRoutingMode {
    get { settings.proxyRoutingMode }
    set { settings.proxyRoutingMode = newValue }
  }

  var systemProxySettings: SystemProxySettings {
    get { settings.systemProxySettings }
    set { settings.systemProxySettings = newValue }
  }

  var ipv6Enabled: Bool {
    get { settings.ipv6Enabled }
    set { setIPv6Enabled(newValue) }
  }

  var tunSettings: TunSettings {
    get { settings.tunSettings }
    set { settings.tunSettings = newValue }
  }

  var networkExtensionRoutingSettings: NetworkExtensionRoutingSettings {
    get { settings.networkExtensionRoutingSettings }
    set { settings.networkExtensionRoutingSettings = newValue }
  }

  var ruleOverlaySettings: RuleOverlaySettings {
    get { settings.ruleOverlaySettings }
    set { settings.ruleOverlaySettings = newValue }
  }

  var delayTestSettings: DelayTestSettings {
    get { settings.delayTestSettings }
    set { settings.delayTestSettings = newValue }
  }

  var geoDatabaseSettings: GeoDatabaseSettings {
    get { settings.geoDatabaseSettings }
    set { settings.geoDatabaseSettings = newValue }
  }

  var proxyPageSettings: ProxyPageSettings {
    get { settings.proxyPageSettings }
    set { settings.proxyPageSettings = newValue }
  }

  var appTheme: AppTheme {
    get { settings.appTheme }
    set { settings.appTheme = newValue }
  }

  var externalControllerSettings: ExternalControllerSettings {
    get { settings.externalControllerSettings }
    set { settings.externalControllerSettings = newValue }
  }

  var menuBarPinnedGroupSettings: MenuBarPinnedGroupSettings {
    get { settings.menuBarPinnedGroupSettings }
    set { settings.menuBarPinnedGroupSettings = newValue }
  }

  var menuBarTrafficSpeedVisible: Bool {
    get { settings.menuBarTrafficSpeedVisible }
    set { settings.menuBarTrafficSpeedVisible = newValue }
  }

  var globalShortcutSettings: GlobalShortcutSettings {
    get { settings.globalShortcutSettings }
    set { settings.globalShortcutSettings = newValue }
  }

  var externalDashboardProfiles: [ExternalDashboardProfile] {
    get { settings.externalDashboardProfiles }
    set { settings.externalDashboardProfiles = newValue }
  }

  var networkPolicySettings: NetworkPolicySettings {
    get { settings.networkPolicySettings }
    set { settings.networkPolicySettings = newValue }
  }

  var launchSettings: LaunchSettings { settings.launchSettings }

  /// Log level the user currently has selected in Settings. Log views and the
  /// diagnostics report key their visibility off this so that choosing Debug
  /// actually surfaces debug entries.
  var selectedLogLevel: String { overrides.logLevel }
  /// True while the selected log level asks for verbose output. Views use it to
  /// explain an empty Debug filter rather than showing a bare "no logs".
  var isVerboseLogLevelSelected: Bool { LogVisibility.isVerbose(logLevel: selectedLogLevel) }
  private(set) var runtimeOwner: RuntimeOwner = .stopped
  let isVisualFixture: Bool
  private(set) var proxySelectionInFlightGroups = Set<ProxyGroup.ID>()
  var systemProxyEnabled: Bool {
    get { systemProxy.enabled }
    set { systemProxy.enabled = newValue }
  }

  var tunEnabled = false
  private(set) var tunHelperPID: Int?
  var networkExtensionEnabled: Bool {
    runtimeOwner == .networkExtension && networkExtensionController.vpnStatus.isActive
  }

  var canRepairNetworkExtensionDNS: Bool {
    runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
      || systemProxyController.hasManagedSystemDNSState
  }

  var canRepairTunDNS: Bool {
    runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || systemProxyController.hasManagedSystemDNSState
  }

  /// Whether the last diagnostics pass saw macOS still pointing apps at a loopback proxy the
  /// running runtime does not serve. Gates the visibility of the "disable residual System Proxy"
  /// action, which stays hidden while there is nothing stranded to clean up.
  var hasResidualSystemProxy: Bool {
    !residualSystemProxyEntries.isEmpty
  }

  var canDisableResidualSystemProxy: Bool {
    hasResidualSystemProxy && !residualSystemProxyDisableInFlight
  }

  var canRepairTunRouting: Bool {
    runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || tunHelperStopUnconfirmed
      || tunDiagnostics.primaryIssue != nil
      || systemProxyController.hasManagedSystemDNSState
  }

  var tunnelCoreRunning = false
  private(set) var networkExtensionSystemDNSState: SystemDNSOverrideState = .inactive
  private(set) var tunSystemDNSState: SystemDNSOverrideState = .inactive
  private(set) var tunDiagnostics: TunDiagnosticsSnapshot = .empty
  /// Loopback proxies macOS still points apps at on a port the running runtime does not serve,
  /// as observed by the last diagnostics pass. Drives the "disable residual System Proxy"
  /// action, which disables exactly these entries rather than guessing at ports (issue #19).
  private(set) var residualSystemProxyEntries: [LocalSystemProxyEntry] = []
  private(set) var residualSystemProxyDisableInFlight = false
  private(set) var tunHelperPreparationState: TunHelperPreparationState = .idle
  private(set) var tunHelperStatusDetail: TunnelHelperStatusDetail = .unknown
  var isAddingSubscription: Bool { profileCoordinator.isAddingSubscription }
  private(set) var startInFlight = false
  private(set) var runtimeDataLoading = false
  private(set) var sessionStartedAt: Date?
  private var startValidationFailure: (profileID: Profile.ID, message: String)?
  var activeStartValidationFailure: String? {
    guard let failure = startValidationFailure, failure.profileID == profileStore.activeProfileID else { return nil }
    return failure.message
  }

  private var networkExtensionCoreCrashMessage: String?
  var proxyGroups: [ProxyGroup] {
    get { runtimeData.proxyGroups }
    set { runtimeData.proxyGroups = newValue }
  }

  var proxyProviders: [ProxyProvider] {
    get { runtimeData.proxyProviders }
    set { runtimeData.proxyProviders = newValue }
  }

  var ruleProviders: [RuleProvider] {
    get { runtimeData.ruleProviders }
    set { runtimeData.ruleProviders = newValue }
  }

  var rules: [RuntimeRule] {
    get { runtimeData.rules }
    set { runtimeData.rules = newValue }
  }

  var connections: [ConnectionSnapshot] {
    get { runtimeData.connections }
    set { runtimeData.replaceConnections(newValue) }
  }

  var logs: [LogEntry] { runtimeData.logs }

  var helperLogs: [String] = []
  private(set) var initialTunHelperPrompt: InitialTunHelperPrompt?
  private(set) var initialTunHelperPromptActionInFlight = false
  private(set) var initialTunHelperPromptFailure: String?
  private(set) var shortcutRegistrationStatus: GlobalShortcutRegistrationStatus?
  var trafficSample: TrafficSample {
    get { runtimeData.trafficSample }
    set { runtimeData.trafficSample = newValue }
  }

  var trafficHistory: [TrafficSample] {
    get { runtimeData.trafficHistory }
    set { runtimeData.trafficHistory = newValue }
  }

  var publicIPInfoState: PublicIPInfoState { publicIP.state }
  private(set) var appNotice: AppNotice?
  private(set) var runtimeSettingsApplyState: RuntimeSettingsApplyState = .idle
  private(set) var effectiveRuntimeConfigState: EffectiveRuntimeConfigState = .idle
  var hasLoadedEffectiveRuntimeConfigForActiveProfile: Bool {
    effectiveRuntimeConfigSnapshotForActiveProfile != nil
  }

  private(set) var providerSideLoadPreflightStatus: ProviderSideLoadPreflightStatus = .idle
  var proxyDelayBatchProgress: ProxyDelayBatchProgress? { proxyDelayTests.proxyDelayBatchProgress }
  var aiServiceCheckRequest: AIServiceCheckRequest?
  var lastAIServiceReport: String?
  var aiServiceProbe: AIServiceProbe? {
    guard isRunning, let apiClient else { return nil }
    return AIServiceProbe(client: apiClient, mixedPort: currentRuntimeMixedPort)
  }

  var routingSimulationRequest: RoutingSimulationRequest?
  /// Raised by the Help menu and the Status page; the main window presents the diagnostic bundle
  /// sheet while it is set (roadmap A5).
  var isDiagnosticBundleSheetPresented = false
  /// The audit report the main window is showing (roadmap C1): raised by an import, the profile
  /// menu, or the Status page.
  var subscriptionAuditPresentation: SubscriptionAuditPresentation?
  var proxiesPageRequest: ProxiesPageRequest?
  /// What the last rule/DNS commit actually did to the runtime. Published so a successful hot
  /// reload is visible rather than merely "no red text", and so a rollback — the runtime rejected
  /// the edit and ClashMax restored the previous config — is never silent (issue #15).
  private(set) var lastRuntimeApplyOutcome: RuntimeApplyOutcome?
  @ObservationIgnored private var lastErrorOrigin: LastErrorOrigin?
  @ObservationIgnored private var isPublishingNetworkExtensionLastError = false
  @ObservationIgnored private var isPublishingLastErrorWithDetails = false
  var lastError: String? {
    didSet {
      if !isPublishingNetworkExtensionLastError {
        lastErrorOrigin = nil
      }
      if !isPublishingLastErrorWithDetails {
        lastErrorDetails = nil
      }
      // Every error reaches the Logs page and raises the alert once. Gated on an actual change so a
      // periodic check that keeps reporting the same failure neither floods the log nor re-opens
      // the alert the user just dismissed; flows that retry clear `lastError` first anyway.
      guard oldValue != lastError,
            let message = lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
            !message.isEmpty
      else { return }
      appendAppLog(level: "error", message: message)
      pendingErrorAlert = AppErrorAlert(message: message)
    }
  }

  private(set) var lastErrorDetails: String?
  /// The error alert the user has not acknowledged yet. Raised by `lastError`; cleared when the
  /// alert is dismissed, or by a sheet that already shows the same error inline.
  private(set) var pendingErrorAlert: AppErrorAlert?

  func acknowledgeErrorAlert() {
    pendingErrorAlert = nil
  }

  /// A view that presents `message` inline (the add-endpoint sheets keep their own banner next to
  /// the form) calls this so the same error is not raised a second time as an alert.
  func acknowledgeErrorAlert(matching message: String) {
    guard pendingErrorAlert?.message == message else { return }
    pendingErrorAlert = nil
  }

  /// Dismisses the transient notice, or only the one with `id` so a toast that timed out never
  /// takes a newer notice down with it.
  func dismissAppNotice(id: UUID? = nil) {
    if let id, appNotice?.id != id { return }
    appNotice = nil
  }

  func publishSubscriptionFailure(_ error: Error) {
    let preflightError = error as? SubscriptionPreflightValidationError
    // The preflight wrapper already carries the extracted short summary; using it
    // avoids re-truncating to the benign Mihomo log head (issue #7).
    let summary = preflightError?.message ?? UserFacingError.message(for: error)
    publishLastError(summary, details: preflightError?.fullMessage)
  }

  /// Sets `lastError` together with the copyable long-form text the banner
  /// shows under "Show Details". Assigning `lastError` alone clears the details.
  private func publishLastError(_ message: String, details: String?) {
    isPublishingLastErrorWithDetails = true
    lastError = message
    isPublishingLastErrorWithDetails = false
    lastErrorDetails = details
    if pendingErrorAlert?.message == message {
      pendingErrorAlert?.details = details
    }
  }

  private func publishWarningNotice(_ message: String, logMessage: String? = nil) {
    lastError = nil
    appNotice = AppNotice(message: message, tone: .warning)
    appendAppLog(level: "warn", message: logMessage ?? message)
  }

  /// The current network and the saved per-SSID policies applied when it changes. The members
  /// below are facades over it so views and tests keep reading them from here.
  let networkPolicy: NetworkPolicyCoordinator
  var currentNetwork: WiFiNetworkSnapshot { networkPolicy.currentNetwork }
  var currentNetworkSSID: String? { currentNetwork.ssid }
  var networkPolicyStatusMessage: String? { networkPolicy.networkPolicyStatusMessage }
  var lastAppliedNetworkPolicyID: NetworkPolicyRule.ID? { networkPolicy.lastAppliedNetworkPolicyID }
  private(set) var backupRestoreStatusMessage: String?
  private(set) var pendingBackupRestorePreview: BackupRestorePreview?
  var outboundProxyEndpoints: [OutboundProxyEndpoint] { outboundProxyEndpointsCoordinator.endpoints }
  var outboundProxyEndpointSecretStates: [UUID: OutboundProxyEndpointSecretState] {
    outboundProxyEndpointsCoordinator.secretStates
  }

  var outboundProxyEndpointTestStates: [UUID: OutboundProxyEndpointTestState] {
    outboundProxyEndpointsCoordinator.testStates
  }

  var outboundProxyEndpointLoadError: String? { outboundProxyEndpointsCoordinator.loadError }
  var updatingProfileIDs: Set<Profile.ID> { profileCoordinator.updatingProfileIDs }
  var profileOperationMessage: String? { profileCoordinator.message }
  var profilePreviewGroups: [ProxyGroup] {
    get { proxyPreview.profilePreviewGroups }
    set { proxyPreview.profilePreviewGroups = newValue }
  }

  var previewRuntimeActive: Bool {
    get { proxyPreview.previewRuntimeActive }
    set { proxyPreview.previewRuntimeActive = newValue }
  }

  var previewSelections: [String: String] {
    get { proxyPreview.previewSelections }
    set { proxyPreview.previewSelections = newValue }
  }

  var providerHealthChecksInFlight: Set<ProxyProvider.ID> { runtimeData.providerHealthChecksInFlight }
  var proxyProviderUpdatesInFlight: Set<ProxyProvider.ID> { runtimeData.proxyProviderUpdatesInFlight }
  var ruleProviderUpdatesInFlight: Set<RuleProvider.ID> { runtimeData.ruleProviderUpdatesInFlight }
  var closingConnectionIDs: Set<ConnectionSnapshot.ID> { runtimeData.closingConnectionIDs }
  var closingAllConnections: Bool {
    get { runtimeData.closingAllConnections }
    set { runtimeData.closingAllConnections = newValue }
  }

  let settings: PersistedSettingsStore
  let runtimeData = RuntimeDataStore()
  let publicIP: PublicIPCoordinator
  let proxyPreview: ProxyPreviewStore
  let profileCoordinator: ProfileCoordinator
  let systemProxy: SystemProxyCoordinator
  let profileStore: ProfileStore
  let outboundProxyEndpointStore: OutboundProxyEndpointStore
  /// The endpoint list, secret and test states over `outboundProxyEndpointStore`; the members above
  /// are facades over it so views and tests keep reading them from here.
  let outboundProxyEndpointsCoordinator: OutboundProxyEndpointsCoordinator
  let providerAnalytics: ProviderAnalyticsStore
  let coreController: CoreProcessController
  var systemProxyController: SystemProxyController { systemProxy.controller }
  let helperClient: TunnelHelperClient
  let installLocationInspector: any AppInstallLocationInspecting
  let networkExtensionController: NetworkExtensionController
  let runtimeSnippetLibrary: RuntimeSnippetLibraryStore
  private let tunnelReadinessProbe: CoreReadinessProbing
  private let proxyPortReadinessProbe: any ProxyPortReadinessProbing
  private let tunRuntimeInspector: any TunRuntimeInspecting
  private let tunRuntimeMutationGate = AsyncOperationGate()
  /// Single-node, group and batch delay probes plus the delay cache. Results land in `runtimeData`
  /// and `proxyPreview`, the same collections the facades below read.
  let proxyDelayTests: ProxyDelayTestCoordinator
  private let paths: RuntimePaths
  private let runtimeConfigMaterializer = RuntimeConfigMaterializer()
  @ObservationIgnored private var activeRuntimeConfigMaterialization: RuntimeConfigMaterializationResult?
  /// What the applied config says and the fake-ip baselines the diagnostics are judged against.
  /// The members below are facades over it so views and tests keep reading them from here.
  let runtimeDiagnostics = RuntimeDiagnosticsStore()
  var activeSnifferSettings: SnifferSettings? { runtimeDiagnostics.activeSnifferSettings }
  var activeSnifferSettingsChangedAt: Date? { runtimeDiagnostics.activeSnifferSettingsChangedAt }
  var activeDNSFacts: DNSRuntimeFacts? { runtimeDiagnostics.activeDNSFacts }
  var activeTunCongestionController: String? { runtimeDiagnostics.activeTunCongestionController }
  /// `tun.dns-mode` as the running core reports it through `GET /configs`. Nil until read, after a
  /// stop, when the read fails, or when the core leaves it unset; all of those read as "default".
  /// The controller is the source rather than the file because it is what the core holds, though
  /// a `PATCH` changes this value without re-creating the TUN listener (measured on v1.19.33).
  private(set) var activeTunDNSMode: String?
  @ObservationIgnored private var activeTunDNSModeTask: Task<Void, Never>?

  var tunCoreDNSModeDisplayName: String {
    TunDNSMode.displayName(forCoreValue: activeTunDNSMode)
  }

  var activeListenerFacts: ListenerRuntimeFacts? { runtimeDiagnostics.activeListenerFacts }
  var activeFindProcessMode: String? { runtimeDiagnostics.activeFindProcessMode }
  var dnsResolutionQuery: String {
    get { runtimeDiagnostics.dnsResolutionQuery }
    set { runtimeDiagnostics.dnsResolutionQuery = newValue }
  }

  var dnsResolutionQueryType: DNSQueryType {
    get { runtimeDiagnostics.dnsResolutionQueryType }
    set { runtimeDiagnostics.dnsResolutionQueryType = newValue }
  }

  var dnsResolutionOutcome: DNSResolutionOutcome { runtimeDiagnostics.dnsResolutionOutcome }
  var lastCoreLaunchAt: Date? { runtimeDiagnostics.lastCoreLaunchAt }
  var lastFakeIPFlushAt: Date? { runtimeDiagnostics.lastFakeIPFlushAt }
  var lastNetworkEnvironmentChangeAt: Date? { runtimeDiagnostics.lastNetworkEnvironmentChangeAt }
  private(set) var fakeIPFlushInFlight = false
  @ObservationIgnored private var fakeIPFlushTask: Task<Void, Never>?
  /// The geo databases on disk and the "update now" flow (roadmap B5). The members below are
  /// facades over it so views and tests keep reading them from here.
  let geoDatabases = GeoDatabaseStore()
  var geoDatabaseInventory: GeoDatabaseInventory? { geoDatabases.geoDatabaseInventory }
  var geoDatabaseUpdateInFlight: Bool { geoDatabases.geoDatabaseUpdateInFlight }
  var lastGeoDatabaseUpdateAt: Date? { geoDatabases.lastGeoDatabaseUpdateAt }
  var lastGeoDatabaseUpdateFailure: String? { geoDatabases.lastGeoDatabaseUpdateFailure }
  var geoDatabaseUpdateStatusMessage: String? { geoDatabases.geoDatabaseUpdateStatusMessage }
  // The five properties below are deliberately left observable: each is read by a
  // view-visible computed property (`canControlRuntimeProxies`, `canStopRuntime`,
  // `canRepairTunRouting`), so under Observation they are effectively view state.
  // They flip a handful of times per runtime transition, and the newly-correct
  // invalidation is the point — the runtime/repair buttons' enabled state could
  // previously go stale because these were never `@Published`. Everything else
  // private in this section is machinery and carries `@ObservationIgnored`.
  private var apiClient: (any MihomoAPIControlling)?
  private let autoConnectOnLaunch: Bool
  @ObservationIgnored private var didHandleProcessLaunch = false
  @ObservationIgnored private var launchSuperseded = false
  @ObservationIgnored private var profileInitializationTask: Task<Void, Never>?
  @ObservationIgnored private var launchRecoveryTask: Task<Void, Never>?
  @ObservationIgnored private var launchRecoveryError: String?
  private(set) var launchConnectionTask: Task<Void, Never>?
  private(set) var launchConnectionFailure: String?
  @ObservationIgnored private var startTask: Task<Void, Error>?
  @ObservationIgnored private var startTaskID: UUID?
  private var lifecycleStopInFlight = false
  @ObservationIgnored private var lifecycleStopTask: Task<RuntimeStopResult, Never>?
  @ObservationIgnored private var pendingStartAfterStop: Bool?
  @ObservationIgnored private var profileActivationInterrupted = false
  @ObservationIgnored private var profileCleanupRetryMode: ProfileActivationMode?
  @ObservationIgnored private var deferredProfileLifecycleCommand: Task<Void, Never>?
  private var tunLaunchInFlight = false
  private var tunStartAwaitingHelperReply = false
  private var tunHelperStopUnconfirmed = false
  @ObservationIgnored private var previewTask: Task<Void, Error>?
  @ObservationIgnored private var previewRuntimeRequested = false
  @ObservationIgnored private var previewRuntimeOverrides: RuntimeOverrides?
  @ObservationIgnored private var stopTask: Task<RuntimeStopResult, Never>?
  @ObservationIgnored private var stopTaskID: UUID?
  @ObservationIgnored private var stopTaskPurpose: RuntimeStopPurpose?
  @ObservationIgnored private var pendingModeTask: Task<Void, Never>?
  @ObservationIgnored private var pendingRoutingModeTask: Task<Void, Never>?
  @ObservationIgnored private var tunHelperPreparationTask: Task<Void, Never>?
  @ObservationIgnored private var didWarmTunHelperRegistrationOnLaunch = false
  @ObservationIgnored private var initialTunHelperPromptDeferredDuringSilentStart = false
  @ObservationIgnored private var initialTunHelperApprovalWatchTask: Task<Void, Never>?
  @ObservationIgnored private(set) lazy var appRelocationService = AppRelocationService()
  @ObservationIgnored private var launchAtLoginRepairAttempted = false

  /// Long-lived search coordinators for the Proxies page and the dashboard's
  /// Current Node card. The section switch in ContentView tears the page views
  /// down on every tab change, so view-owned coordinators lost their published
  /// snapshot each time and every return to the page repainted from empty —
  /// the visible "page takes a beat to appear" delay.
  /// Owning them here keeps the last snapshot alive across switches; the pages
  /// still resubmit on entry, and the coordinator's equality gate turns a
  /// no-change recompute into a no-op publish.
  let proxiesSearchCoordinator = ProxySearchCoordinator()
  let dashboardCurrentNodeCoordinator = ProxySearchCoordinator()
  /// The Routing page's selection, draft and open tool. Owned here for the same reason as the search
  /// coordinators: the page view is rebuilt on every section switch, and an unsaved snippet draft must
  /// survive that.
  let routingEditor = RoutingEditorState()
  @ObservationIgnored private var didResumeInitialTunHelperPromptAfterUserOpen = false
  @ObservationIgnored private var didWarmPreviewRuntimeOnLaunch = false
  @ObservationIgnored private var modeUpdateTask: Task<Void, Never>?
  @ObservationIgnored private var modeUpdateToken: UUID?
  @ObservationIgnored private var ipv6UpdateTask: Task<Void, Never>?
  @ObservationIgnored private var ipv6UpdateToken: UUID?
  @ObservationIgnored private var runtimeSettingsApplyTask: Task<Void, Never>?
  @ObservationIgnored private var runtimeSettingsApplyToken: UUID?
  @ObservationIgnored private var pendingRuntimeSettingsApplyReason: String?
  private var runtimeProxyProfileID: Profile.ID?
  @ObservationIgnored private var proxyContextID = UUID()
  @ObservationIgnored private var proxySelectionRevision = 0
  @ObservationIgnored private var pendingSelectionRestore: [String: String] = [:]
  private let proxySelectionGate = AsyncOperationGate()
  @ObservationIgnored private var proxySelectionTasks: [ProxyGroup.ID: Task<Void, Error>] = [:]
  @ObservationIgnored private var proxySelectionTokens: [ProxyGroup.ID: UUID] = [:]
  @ObservationIgnored private var providerHealthCheckTasks: [ProxyProvider.ID: Task<Void, Never>] = [:]
  @ObservationIgnored private var providerHealthCheckTokens: [ProxyProvider.ID: UUID] = [:]
  @ObservationIgnored private var proxyProviderUpdateTasks: [ProxyProvider.ID: Task<Void, Never>] = [:]
  @ObservationIgnored private var proxyProviderUpdateTokens: [ProxyProvider.ID: UUID] = [:]
  @ObservationIgnored private var ruleProviderUpdateTasks: [RuleProvider.ID: Task<Void, Never>] = [:]
  @ObservationIgnored private var ruleProviderUpdateTokens: [RuleProvider.ID: UUID] = [:]
  @ObservationIgnored private var proxyProviderBatchUpdateTask: Task<Void, Never>?
  @ObservationIgnored private var proxyProviderBatchUpdateToken: UUID?
  @ObservationIgnored private var ruleProviderBatchUpdateTask: Task<Void, Never>?
  @ObservationIgnored private var ruleProviderBatchUpdateToken: UUID?
  @ObservationIgnored private var connectionCloseTasks: [ConnectionSnapshot.ID: Task<Void, Never>] = [:]
  @ObservationIgnored private var connectionCloseTokens: [ConnectionSnapshot.ID: UUID] = [:]
  @ObservationIgnored private var closeAllConnectionsTask: Task<Void, Never>?
  @ObservationIgnored private var closeAllConnectionsToken: UUID?
  private var networkPolicyRestoreSnapshot: NetworkPolicyRestoreSnapshot? { networkPolicy.networkPolicyRestoreSnapshot }
  @ObservationIgnored private var runtimeReloadTask: Task<Void, Never>?
  @ObservationIgnored private var runtimeReloadToken: UUID?
  @ObservationIgnored private var runtimeReloadPending = false
  @ObservationIgnored private var tunSettingsApplyTask: Task<Void, Never>?
  @ObservationIgnored private var tunSettingsApplyToken: UUID?
  @ObservationIgnored private var pendingTunSettingsApply: TunSettings?
  @ObservationIgnored private var tunDNSRepairTask: Task<Void, Never>?
  @ObservationIgnored private var tunDNSRepairToken: UUID?
  @ObservationIgnored private var tunRoutingRepairTask: Task<Void, Never>?
  @ObservationIgnored private var tunRoutingRepairToken: UUID?
  @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
  @ObservationIgnored private var runtimeStreamToken: UUID?
  // REST and WebSocket both publish /connections. A refresh started before a stream event must
  // not replace that newer event (or undo a disconnect's invalidation) when its response arrives.
  @ObservationIgnored private var connectionReportRevision: UInt64 = 0
  @ObservationIgnored private var runtimeSnippetMutationInFlight = false
  @ObservationIgnored private var runtimeSnippetMutationWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var networkExtensionDiagnosticsTask: Task<Void, Never>?
  @ObservationIgnored private var tunDiagnosticsRevision: UInt64 = 0
  @ObservationIgnored private var tunDiagnosticsTask: Task<Void, Never>?
  @ObservationIgnored private var tunDiagnosticsSettleTask: Task<Void, Never>?
  @ObservationIgnored private var residualSystemProxyDisableTask: Task<Void, Never>?
  @ObservationIgnored private var publishedNetworkExtensionDiagnosticEventIDs: Set<String> = []
  private let externalDashboardSecretStore: any SecretStoring
  private let globalShortcutManager: GlobalShortcutManager
  private let backupRestoreService = BackupRestoreService()
  @ObservationIgnored private var providerSideLoadPreflightRunner: any ProviderSideLoadPreflightRunning = MihomoProviderSideLoadPreflightRunner()
  private let runtimeClient: (RuntimeOverrides) throws -> any MihomoAPIControlling
  private let bundledCoreURLProvider: () throws -> URL
  static let publicIPRefreshInterval: TimeInterval = 300
  static let silentStartDefaultsKey = PersistedSettingsStore.silentStartDefaultsKey
  static let launchAtLoginDesiredDefaultsKey = PersistedSettingsStore.launchAtLoginDesiredDefaultsKey
  static let startWallClockSeconds: TimeInterval = 22
  private static let previewRuntimeMixedPort = 17_890
  private static let previewRuntimeControllerPort = 19_097
  private static let runtimeStreamReconnectDelayNanoseconds: UInt64 = 1_000_000_000
  private static let tunHelperApprovalPollingAttempts = 8
  private static let tunHelperApprovalPollingIntervalNanoseconds: UInt64 = 1_000_000_000
  private static let tunControllerCleanupTimeoutSeconds: TimeInterval = 2

  static func bootstrap() -> AppModel {
    do {
      let paths = try RuntimePaths.live()
      return AppModel(paths: paths, isVisualFixture: !AppLaunchWarmupPolicy.shouldRunForCurrentProcess, wiFiLocationAuthorization: WiFiLocationAuthorization())
    } catch {
      let fallback = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ClashMax", isDirectory: true)
      let paths = RuntimePaths(
        appSupport: fallback,
        profiles: fallback.appendingPathComponent("Profiles", isDirectory: true),
        runtime: fallback.appendingPathComponent("Runtime", isDirectory: true),
        subscriptions: fallback.appendingPathComponent("Subscriptions", isDirectory: true),
        logs: fallback.appendingPathComponent("Logs", isDirectory: true)
      )
      try? paths.prepareDirectories()
      let model = AppModel(paths: paths, isVisualFixture: !AppLaunchWarmupPolicy.shouldRunForCurrentProcess, wiFiLocationAuthorization: WiFiLocationAuthorization())
      model.lastError = UserFacingError.message(for: error)
      return model
    }
  }

  init(
    paths: RuntimePaths,
    isVisualFixture: Bool = false,
    profileStore: ProfileStore? = nil,
    outboundProxyEndpointStore: OutboundProxyEndpointStore? = nil,
    coreController: CoreProcessController = CoreProcessController(),
    systemProxyController: SystemProxyController? = nil,
    helperClient: TunnelHelperClient = TunnelHelperClient(),
    installLocationInspector: any AppInstallLocationInspecting = BundleAppInstallLocationInspector(),
    networkExtensionController: NetworkExtensionController = NetworkExtensionController(),
    loginItemService: any LoginItemManaging = MainAppLoginItemService(),
    tunnelReadinessProbe: CoreReadinessProbing = MihomoCoreReadinessProbe(),
    proxyPortReadinessProbe: any ProxyPortReadinessProbing = SocksProxyReadinessProbe(),
    tunRuntimeInspector: any TunRuntimeInspecting = TunRuntimeInspector(),
    apiClient: (any MihomoAPIControlling)? = nil,
    pingTester: any PingTesting = SystemPingTester(),
    publicIPInfoClient: any PublicIPInfoFetching = PublicIPInfoClient(),
    defaults: UserDefaults = .standard,
    delayStateCacheTTL: TimeInterval = 600,
    externalDashboardSecretStore: any SecretStoring = KeychainStore(service: "\(AppConstants.bundleIdentifier).external-dashboards"),
    runtimeSnippetLibrary: RuntimeSnippetLibraryStore? = nil,
    providerAnalytics: ProviderAnalyticsStore? = nil,
    currentNetworkProvider: any CurrentNetworkProviding = CoreWLANCurrentNetworkProvider(),
    networkEnvironmentMonitor: (any NetworkEnvironmentMonitoring)? = nil,
    wiFiLocationAuthorization: WiFiLocationAuthorization? = nil,
    globalShortcutRegistrar: (any GlobalShortcutRegistering)? = nil,
    bundledCoreURLProvider: (() throws -> URL)? = nil,
    providerSideLoadPreflightRunner: any ProviderSideLoadPreflightRunning = MihomoProviderSideLoadPreflightRunner(),
    runtimeClient: @escaping (RuntimeOverrides) throws -> any MihomoAPIControlling = {
      try MihomoAPIClient(baseURL: $0.endpoint.baseURL, secret: $0.secret)
    }
  ) {
    self.isVisualFixture = isVisualFixture
    self.paths = paths
    self.externalDashboardSecretStore = externalDashboardSecretStore
    globalShortcutManager = GlobalShortcutManager(registrar: globalShortcutRegistrar ?? KeyboardShortcutsRegistrar())
    self.runtimeClient = runtimeClient
    self.providerSideLoadPreflightRunner = providerSideLoadPreflightRunner
    self.bundledCoreURLProvider = bundledCoreURLProvider ?? Self.resolveBundledCoreURL
    self.profileStore = profileStore ?? ProfileStore(paths: paths)
    self.outboundProxyEndpointStore = outboundProxyEndpointStore
      ?? OutboundProxyEndpointStore(manifestURL: paths.outboundProxyEndpointManifestURL)
    outboundProxyEndpointsCoordinator = OutboundProxyEndpointsCoordinator(store: self.outboundProxyEndpointStore)
    self.runtimeSnippetLibrary = runtimeSnippetLibrary ?? RuntimeSnippetLibraryStore(paths: paths)
    self.providerAnalytics = providerAnalytics ?? ProviderAnalyticsStore(paths: paths)
    proxyPreview = ProxyPreviewStore(defaults: defaults)
    profileCoordinator = ProfileCoordinator(profileStore: self.profileStore, proxyPreview: proxyPreview)
    self.coreController = coreController
    self.helperClient = helperClient
    self.installLocationInspector = installLocationInspector
    self.networkExtensionController = networkExtensionController
    self.tunnelReadinessProbe = tunnelReadinessProbe
    self.proxyPortReadinessProbe = proxyPortReadinessProbe
    self.tunRuntimeInspector = tunRuntimeInspector
    proxyDelayTests = ProxyDelayTestCoordinator(
      runtimeData: runtimeData,
      proxyPreview: proxyPreview,
      pingTester: pingTester,
      delayStateCacheTTL: delayStateCacheTTL
    )
    publicIP = PublicIPCoordinator(
      client: publicIPInfoClient,
      refreshInterval: Self.publicIPRefreshInterval
    )
    self.apiClient = apiClient
    runtimeProxyProfileID = self.profileStore.activeProfileID
    systemProxy = SystemProxyCoordinator(
      controller: systemProxyController ?? SystemProxyController(snapshotDefaults: defaults),
      defaults: defaults
    )
    let settings = PersistedSettingsStore(loginItemService: loginItemService, defaults: defaults)
    self.settings = settings
    autoConnectOnLaunch = settings.launchSettings.autoConnectOnLaunch
    networkPolicy = NetworkPolicyCoordinator(
      settings: settings,
      currentNetworkProvider: currentNetworkProvider,
      networkEnvironmentMonitor: networkEnvironmentMonitor ?? NetworkEnvironmentMonitor(currentNetworkProvider: currentNetworkProvider),
      wiFiLocationAuthorization: wiFiLocationAuthorization
    )
    profileCoordinator.configureRuntimeHooks(
      automaticSubscriptionUpdatesEnabled: { [weak self] in
        self?.settings.subscriptionFetchSettings.automaticUpdatesEnabled ?? false
      },
      subscriptionUpdateSettings: { [weak self] in
        self?.settings.subscriptionFetchSettings ?? .default
      },
      subscriptionFetchOptions: { [weak self] profile in
        guard let self else { return SubscriptionFetchOptions() }
        if let profile {
          return try await subscriptionFetchOptions(for: profile)
        }
        return subscriptionFetchOptions
      },
      preflightValidator: { [weak self] in
        guard let self else { return NoopSubscriptionProfilePreflightValidator() }
        return subscriptionPreflightValidator()
      },
      reloadActiveRuntimeConfigIfNeeded: { [weak self] profileID, logMessage in
        guard let self else { return }
        try await reloadActiveRuntimeConfigIfNeeded(for: profileID, logMessage: logMessage)
      },
      appendAppLog: { [weak self] level, message in
        self?.appendAppLog(level: level, message: message)
      },
      notifySubscriptionUpdateFailure: { [weak self] profileName, message in
        self?.notifySubscriptionUpdateFailure(profileName: profileName, message: message)
      },
      clearRuntimeProxyGroups: { [weak self] in
        self?.proxyGroups = []
        self?.resetEffectiveRuntimeConfigPreview()
      },
      auditAfterUpdate: { [weak self] profileID, automatic in
        await self?.announceAuditAfterUpdate(profileID, automatic: automatic)
      }
    )
    profileCoordinator.configureRuntimeHooks(
      prepareProfileActivation: { [weak self] in
        guard let self else { throw CancellationError() }
        return try await prepareProfileActivation()
      },
      startProfileRuntime: { [weak self] mode in
        guard let self else { throw CancellationError() }
        try await startProfileRuntime(mode)
      }
    )
    proxyDelayTests.configureHooks(ProxyDelayTestCoordinator.Hooks(
      nativePingHost: { [weak self] node in
        self?.nativePingHost(for: node)
      },
      publishWarningNotice: { [weak self] message, logMessage in
        self?.publishWarningNotice(message, logMessage: logMessage)
      },
      reloadRuntimeData: { [weak self] in
        self?.reloadRuntimeData()
      }
    ))
    // The five hooks below replace Combine pipelines. `didSet` fires *after* the property is
    // updated, unlike @Published which published from `willSet` — see the priming calls and the
    // subscriptionFetchSettings note below.
    settings.onSubscriptionFetchSettingsChange = { [weak self] in
      self?.profileCoordinator.rescheduleSubscriptionAutoUpdates()
    }
    settings.onGlobalShortcutSettingsChange = { [weak self] settings in
      self?.installGlobalShortcuts(settings)
    }
    proxyPreview.onProfilePreviewGroupsChange = { [weak self] groups in
      guard let self, profileCoordinator.activatingProfileID == nil else { return }
      schedulePreviewRuntimeStartIfReady(profilePreviewGroups: groups)
    }
    self.profileStore.onActiveProfileChange = { [weak self] profileID in
      guard let self else { return }
      invalidateProxySelectionContext()
      proxyGroups = []
      proxyProviders = []
      proxyPreview.refreshPreview(for: nil)
      proxyPreview.loadSelections(for: profileID)
    }
    self.profileStore.onProfilesChange = { [weak self] profiles in
      Task { [weak self] in
        await self?.pruneRuntimeSnippetProfileBindings(validProfileIDs: Set(profiles.map(\.id)))
        await MainActor.run {
          self?.providerAnalytics.prune(validProfileIDs: Set(profiles.map(\.id)))
        }
      }
    }
    coreController.onStatusChange = { [weak self] status in
      guard self?.isVisualFixture != true else { return }
      self?.handleCoreStatusChange(status)
    }

    // Visual fixtures use temporary stores and never recover or register live system services.
    guard !isVisualFixture else { return }

    // @Published publishers emitted their current value on subscribe, so these three handlers each
    // ran once during setup. `didSet` does not fire during init, so prime them explicitly.
    // Only the first has an observable effect at init — it registers shortcuts restored from
    // defaults, and dropping it means a user's configured shortcuts are dead until they edit one
    // (pinned by testGlobalShortcutsAreRegisteredFromPersistedSettingsAtLaunch). The other two are
    // no-ops here (status is .stopped, preview groups are empty) and are kept for symmetry so the
    // set of primed handlers matches the set that was primed by subscription.
    // `onSubscriptionFetchSettingsChange` and `onProfilesChange` replaced `.dropFirst()` pipelines
    // and must NOT be primed.
    installGlobalShortcuts(settings.globalShortcutSettings)
    schedulePreviewRuntimeStartIfReady(profilePreviewGroups: proxyPreview.profilePreviewGroups)
    handleCoreStatusChange(coreController.status)
    networkPolicy.configureRuntimeHooks(
      isRunning: { [weak self] in self?.isRunning ?? false },
      startInFlight: { [weak self] in self?.startTask != nil || self?.startInFlight == true },
      canStopRuntime: { [weak self] in self?.hasRuntimeToStop ?? false },
      proxyRoutingMode: { [weak self] in self?.proxyRoutingMode ?? .systemProxy },
      systemProxyEnabled: { [weak self] in self?.systemProxyEnabled ?? false },
      setProxyRoutingMode: { [weak self] mode, preserveRestoreSnapshot in
        self?.setProxyRoutingMode(mode, preserveNetworkPolicyRestoreSnapshotOnRestart: preserveRestoreSnapshot)
      },
      startRuntimeAndWait: { [weak self] in
        self?.startFromNetworkPolicy()
        await self?.waitForRuntimeStartAttempt()
      },
      applySystemProxyEnabledState: { [weak self] enabled in
        try await self?.applySystemProxyEnabledState(enabled)
      },
      stopRuntime: { [weak self] in
        guard let self else { return NetworkPolicyRuntimeStopResult(succeeded: true) }
        let result = await stopRuntimeCoordinated()
        handleStopResult(result)
        return NetworkPolicyRuntimeStopResult(succeeded: result.succeeded, userFacingMessage: result.userFacingMessage)
      },
      setLastError: { [weak self] message in self?.lastError = message },
      publishNotice: { [weak self] notice in self?.appNotice = notice },
      publishWarningNotice: { [weak self] message in self?.publishWarningNotice(message) },
      appendAppLog: { [weak self] level, message in self?.appendAppLog(level: level, message: message) },
      recordNetworkEnvironmentChange: { [weak self] in self?.runtimeDiagnostics.recordNetworkEnvironmentChange() }
    )
    networkPolicy.observeWiFiLocationAuthorization()
    let recoverProxy = systemProxy.needsTerminationCleanup
    let recoverDNS = self.systemProxyController.hasManagedSystemDNSState
    if recoverProxy || recoverDNS, systemProxyController != nil || AppLaunchWarmupPolicy.shouldRunForCurrentProcess {
      launchRecoveryTask = Task { @MainActor [weak self] in
        guard let self else { return }
        var errors: [String] = []
        if recoverProxy, let message = await recoverDanglingSystemProxyIfNeeded() { errors.append(message) }
        if recoverDNS, let message = await recoverDanglingManagedDNSIfNeeded() { errors.append(message) }
        if !errors.isEmpty {
          launchRecoveryError = errors.joined(separator: "\n")
          lastError = launchRecoveryError
        }
        launchRecoveryTask = nil
      }
    }
    outboundProxyEndpointsCoordinator.startLoad()
    let needsManifestRefresh = self.profileStore.activeProfileID == nil
    refreshProfilePreview()
    loadPreviewSelectionsForActiveProfile()
    if needsManifestRefresh {
      profileInitializationTask = Task { @MainActor [weak self] in
        guard let self else { return }
        // onActiveProfileChange loads this profile's saved selections synchronously.
        await self.profileStore.waitForManifestLoad()
        await refreshProfilePreviewAndWait()
        profileCoordinator.rescheduleSubscriptionAutoUpdates()
        profileInitializationTask = nil
      }
    } else {
      profileCoordinator.rescheduleSubscriptionAutoUpdates()
    }
  }

  var isCoreRunning: Bool {
    if case .running = coreController.status { return true }
    return tunnelCoreRunning
  }

  #if DEBUG
    func configureVisualFixtureOwnership(startedAt: Date? = nil) {
      precondition(isVisualFixture)
      runtimeOwner = isCoreRunning ? .user : .stopped
      systemProxyEnabled = isCoreRunning
      sessionStartedAt = isCoreRunning ? startedAt ?? Date().addingTimeInterval(-3_600) : nil
    }
  #endif

  func waitForOutboundProxyEndpointLoad() async {
    await outboundProxyEndpointsCoordinator.waitForLoad()
  }

  func refreshOutboundProxyEndpoints() async {
    await outboundProxyEndpointsCoordinator.refresh()
  }

  @discardableResult
  func addOutboundProxyEndpoint(
    _ endpoint: OutboundProxyEndpoint,
    password: String?
  ) async -> Bool {
    do {
      try await outboundProxyEndpointsCoordinator.add(endpoint, password: password)
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  @discardableResult
  func addManualProxyProfile(
    endpoint: OutboundProxyEndpoint,
    password: String?,
    profileName: String = "",
    onImported: ((Profile) -> Void)? = nil
  ) async -> Bool {
    do {
      _ = try await profileCoordinator.importProfile { [self] in
        let endpointSnapshot = try await outboundProxyEndpointStore.rollbackSnapshot(
          additionalAffectedEndpointIDs: [endpoint.id]
        )
        let profileSnapshot = try await profileStore.rollbackSnapshot()
        do {
          try await outboundProxyEndpointStore.add(endpoint, password: password)
          let profile = try await profileStore.addManualProxyProfile(
            name: profileName,
            endpointID: endpoint.id,
            activate: false
          )
          var preflightOverrides = overrides
          preflightOverrides.tunEnabled = proxyRoutingMode == .tun
          preflightOverrides.tunSettings = tunSettings
          let runtimeOptions = try await resolvedRuntimeConfigOptions(
            for: profile,
            baseOptions: currentRoutingRuntimeConfigOptions()
          )
          try await preflightEffectiveRuntimeConfig(
            profile: profile,
            overrides: preflightOverrides,
            runtimeOptions: runtimeOptions
          )
          await refreshOutboundProxyEndpoints()
          onImported?(profile)
          return profile
        } catch {
          let operationError = error
          do {
            try await profileStore.restoreRollbackSnapshot(profileSnapshot)
            try await outboundProxyEndpointStore.restoreRollbackSnapshot(endpointSnapshot)
          } catch {
            appendAppLog(
              level: "error",
              message: "Manual proxy creation rollback failed."
            )
          }
          throw operationError
        }
      }
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  @discardableResult
  func setUpstreamEndpoint(
    _ endpointID: UUID?,
    for profile: Profile
  ) async -> Bool {
    let currentProfile = profileStore.profiles.first(where: { $0.id == profile.id }) ?? profile
    guard currentProfile.upstreamEndpointID != endpointID else {
      lastError = nil
      return true
    }
    do {
      var proposedProfile = currentProfile
      proposedProfile.upstreamEndpointID = endpointID
      var preflightOverrides = overrides
      preflightOverrides.tunEnabled = proxyRoutingMode == .tun
      preflightOverrides.tunSettings = tunSettings
      let proposedOptions = try await resolvedRuntimeConfigOptions(
        for: proposedProfile,
        baseOptions: currentRoutingRuntimeConfigOptions()
      )
      try await preflightEffectiveRuntimeConfig(
        profile: proposedProfile,
        overrides: preflightOverrides,
        runtimeOptions: proposedOptions
      )

      let previousEndpointID = currentProfile.upstreamEndpointID
      try await profileStore.updateUpstreamEndpoint(for: currentProfile, endpointID: endpointID)
      do {
        if currentProfile.id == profileStore.activeProfileID,
           isRunning || previewRuntimeActive
        {
          try await reloadActiveRuntimeConfigIfNeeded(
            for: currentProfile.id,
            logMessage: "Upstream proxy updated: Mihomo reloaded"
          )
        }
      } catch {
        let reloadError = error
        do {
          let storedProfile = profileStore.profiles.first(where: { $0.id == currentProfile.id })
            ?? proposedProfile
          try await profileStore.updateUpstreamEndpoint(
            for: storedProfile,
            endpointID: previousEndpointID
          )
          try await reloadActiveRuntimeConfigIfNeeded(
            for: currentProfile.id,
            logMessage: "Upstream proxy rollback: Mihomo reloaded"
          )
        } catch {
          appendAppLog(
            level: "error",
            message: "Upstream proxy rollback failed for \(currentProfile.name)."
          )
        }
        throw reloadError
      }

      resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: currentProfile.id)
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  @discardableResult
  func updateOutboundProxyEndpoint(
    _ endpoint: OutboundProxyEndpoint,
    password: String?
  ) async -> Bool {
    do {
      let previousResolved = try await outboundProxyEndpointStore.resolve(id: endpoint.id)
      let proposedResolved = ResolvedOutboundProxyEndpoint(
        endpoint: endpoint,
        password: endpoint.authentication == nil ? nil : (password ?? previousResolved.password)
      )
      _ = try SubscriptionProxySessionFactory.plan(for: proposedResolved)

      let references = try await profileStore.references(to: endpoint.id)
      var preflightOverrides = overrides
      preflightOverrides.tunEnabled = proxyRoutingMode == .tun
      preflightOverrides.tunSettings = tunSettings
      for reference in references {
        guard let referencedProfile = profileStore.profiles.first(where: { $0.id == reference.profileID }) else {
          continue
        }
        let options = try await resolvedRuntimeConfigOptions(
          for: referencedProfile,
          baseOptions: currentRoutingRuntimeConfigOptions(),
          endpointOverrides: [endpoint.id: proposedResolved]
        )
        try await preflightEffectiveRuntimeConfig(
          profile: referencedProfile,
          overrides: preflightOverrides,
          runtimeOptions: options
        )
      }

      let rollbackSnapshot = try await outboundProxyEndpointStore.rollbackSnapshot()
      try await outboundProxyEndpointStore.update(endpoint, password: password)
      do {
        if references.contains(where: { $0.profileID == profileStore.activeProfileID }),
           isRunning || previewRuntimeActive,
           let activeProfileID = profileStore.activeProfileID
        {
          try await reloadActiveRuntimeConfigIfNeeded(
            for: activeProfileID,
            logMessage: "Outbound proxy updated: Mihomo reloaded"
          )
        }
      } catch {
        let reloadError = error
        do {
          try await outboundProxyEndpointStore.restoreRollbackSnapshot(rollbackSnapshot)
          if let activeProfileID = profileStore.activeProfileID {
            try await reloadActiveRuntimeConfigIfNeeded(
              for: activeProfileID,
              logMessage: "Outbound proxy rollback: Mihomo reloaded"
            )
          }
        } catch {
          appendAppLog(level: "error", message: "Outbound proxy rollback failed for \(endpoint.name).")
        }
        throw reloadError
      }

      await refreshOutboundProxyEndpoints()
      outboundProxyEndpointsCoordinator.markUntested(endpoint.id)
      resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profileStore.activeProfileID)
      lastError = nil
      return true
    } catch {
      await refreshOutboundProxyEndpoints()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  @discardableResult
  func deleteOutboundProxyEndpoint(_ endpointID: UUID) async -> Bool {
    do {
      let references = try await profileStore.references(to: endpointID)
      guard references.isEmpty else {
        let names = references.map { "\($0.profileName) (\($0.kind.displayName))" }
          .joined(separator: ", ")
        throw AppError.invalidProfileConfig(
          "This proxy endpoint is still used by: \(names). Remove those bindings first."
        )
      }
      try await outboundProxyEndpointsCoordinator.delete(id: endpointID)
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func testOutboundProxyEndpoint(_ endpointID: UUID) async {
    if let message = await outboundProxyEndpointsCoordinator.test(endpointID) {
      publishWarningNotice(
        message,
        logMessage: "Outbound proxy connection test failed during transport."
      )
    } else {
      lastError = nil
    }
  }

  var isRunning: Bool {
    isCoreRunning && !previewRuntimeActive
  }

  var canStopRuntime: Bool {
    launchConnectionTask != nil || hasRuntimeToStop
  }

  private var hasRuntimeToStop: Bool {
    isRunning
      || dashboardRuntimeState.isStarting
      || lifecycleStopInFlight
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || tunHelperStopUnconfirmed
      || activeNetworkExtensionCoreCrashMessage != nil
      || runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
  }

  var runtimeSettingsApplyStatusMessage: String? {
    switch runtimeSettingsApplyState {
    case .idle:
      return nil
    case .pending:
      return String(localized: "Runtime settings pending.")
    case .applying:
      return String(localized: "Applying runtime settings.")
    case let .failed(message):
      return String(format: String(localized: "Runtime settings saved but not applied: %@"), message)
    case let .appliedWithFollowUpFailure(message):
      return String(
        format: String(localized: "Runtime settings applied, but proxy readiness or system proxy setup failed: %@"),
        message
      )
    }
  }

  var currentRuntimeOverrides: RuntimeOverrides {
    if isRunning, let snapshot = settings.appliedRuntimeSettingsSnapshot {
      return snapshot.overrides
    }
    return overrides
  }

  private var currentRuntimeMixedPort: Int {
    currentRuntimeOverrides.mixedPort
  }

  /// The geo settings the **running** core actually has, as opposed to the ones the user has saved.
  ///
  /// The two diverge whenever a save was accepted but its reload was not — the state Settings
  /// reports as "saved but could not be applied", where `updateGeoDatabaseSettings` deliberately
  /// keeps the new values on disk. `geodata-mode` decides whether the live GeoIP database is
  /// `GeoIP.dat` or `geoip.metadb`, and a custom `geox-url` decides where a refresh pulls from, so
  /// reading the saved value there would stat a file the core is not using and describe a refresh
  /// of it as success or failure of the wrong thing.
  var runtimeGeoDatabaseSettings: GeoDatabaseSettings {
    currentRuntimeOverrides.geoDatabase
  }

  private var canApplyRuntimeSettingsToCurrentRuntime: Bool {
    guard !previewRuntimeActive else { return false }
    return isRunning
      || tunnelCoreRunning
      || tunEnabled
      || runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
      || apiClient != nil
  }

  private var effectiveRuntimeOwnerForSettingsSnapshot: RuntimeOwner {
    if runtimeOwner != .stopped {
      return runtimeOwner
    }
    if tunnelCoreRunning || tunEnabled {
      return .tunnel
    }
    if networkExtensionController.vpnStatus.isActive || proxyRoutingMode == .neProxy {
      return .networkExtension
    }
    if apiClient != nil {
      return .user
    }
    if isCoreRunning {
      return .user
    }
    return .stopped
  }

  private func runtimeOverridesForSettingsSnapshot(owner: RuntimeOwner? = nil) -> RuntimeOverrides {
    let owner = owner ?? effectiveRuntimeOwnerForSettingsSnapshot
    var runtimeOverrides = overrides
    runtimeOverrides.tunEnabled = owner == .tunnel || proxyRoutingMode == .tun
    runtimeOverrides.tunSettings = tunSettings
    return runtimeOverrides
  }

  private func makeRuntimeSettingsSnapshot(owner: RuntimeOwner? = nil) -> AppliedRuntimeSettingsSnapshot {
    let owner = owner ?? effectiveRuntimeOwnerForSettingsSnapshot
    return AppliedRuntimeSettingsSnapshot(
      overrides: runtimeOverridesForSettingsSnapshot(owner: owner),
      proxyRoutingMode: proxyRoutingMode,
      systemProxySettings: systemProxySettings,
      networkExtensionRoutingSettings: networkExtensionRoutingSettings,
      runtimeOwner: owner,
      appliedAt: Date()
    )
  }

  private func seedAppliedRuntimeSettingsSnapshotIfNeeded() {
    guard settings.appliedRuntimeSettingsSnapshot == nil else { return }
    guard canApplyRuntimeSettingsToCurrentRuntime || startInFlight || systemProxyEnabled else { return }
    settings.recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot())
  }

  private func recordAppliedRuntimeSettingsSnapshot(_ snapshot: AppliedRuntimeSettingsSnapshot) {
    let previousGeoDatabase = settings.appliedRuntimeSettingsSnapshot?.overrides.geoDatabase
    var snapshot = snapshot
    snapshot.appliedAt = Date()
    settings.recordAppliedRuntimeSettingsSnapshot(snapshot)
    // The snapshot is what `runtimeGeoDatabaseSettings` reads, so a change to `geodata-mode` or a
    // mirror only becomes live here. Re-stat against the new names rather than leaving the panel
    // describing the databases of the previous config.
    if previousGeoDatabase != snapshot.overrides.geoDatabase {
      refreshGeoDatabaseInventory()
    }
  }

  var dashboardRuntimeState: DashboardRuntimeState {
    if let message = activeNetworkExtensionCoreCrashMessage {
      return .crashed(message: message)
    }
    let effectiveCoreStatus: CoreStatus = previewRuntimeActive ? .stopped : coreController.status
    return DashboardRuntimeState.resolve(
      startInFlight: startInFlight,
      tunnelCoreRunning: previewRuntimeActive ? false : tunnelCoreRunning,
      coreStatus: effectiveCoreStatus,
      readinessIssue: readinessIssue
    )
  }

  var statusSummary: String {
    if previewRuntimeActive {
      return "Preview"
    }
    if let message = activeNetworkExtensionCoreCrashMessage {
      return "Crashed: \(message)"
    }
    if tunnelCoreRunning {
      return "Running TUN"
    }
    if case let .crashed(message) = coreController.status {
      return "Crashed: \(message)"
    }
    if runtimeOwner == .networkExtension {
      return "Running NE"
    }
    switch coreController.status {
    case .stopped:
      return "Stopped"
    case .starting:
      return "Starting"
    case let .running(version):
      return version.map { "Running \($0)" } ?? "Running"
    case let .crashed(message):
      return "Crashed: \(message)"
    case .restarting:
      return "Restarting"
    }
  }

  var readinessIssue: String? {
    if profileStore.activeProfile == nil {
      return String(localized: "No active profile selected.")
    }
    if (try? bundledCoreURL()) == nil {
      return AppError.missingBundledCore.description
    }
    if proxyRoutingMode == .tun, !tunHelperPreparationState.allowsStartAttempt {
      return tunHelperPreparationState.message
    }
    return nil
  }

  private var activeNetworkExtensionCoreCrashMessage: String? {
    if case let .crashed(message) = coreController.status,
       runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive || networkExtensionCoreCrashMessage != nil
    {
      return message
    }
    return networkExtensionCoreCrashMessage
  }

  private func handleCoreStatusChange(_ status: CoreStatus) {
    guard case let .crashed(message) = status else { return }
    guard runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive else { return }
    networkExtensionCoreCrashMessage = message
  }

  var proxyGroupsUnavailableMessage: String {
    if profileStore.activeProfile == nil {
      return "Add or select a profile first."
    }
    if !isCoreRunning {
      return "No proxy groups were found in the active profile. Start it to let Mihomo parse provider subscriptions."
    }
    return "No proxy groups were reported by Mihomo. Refresh runtime data or check the active profile's proxy-groups."
  }

  var visibleProxyGroups: [ProxyGroup] {
    if isCoreRunning {
      guard runtimeProxyProfileID == profileStore.activeProfileID else { return [] }
      if previewRuntimeActive, proxyGroups.isEmpty {
        return profilePreviewGroups.map { group in
          var group = group
          group.selected = nil
          return group
        }
      }
      return ProxyGroupProfileOrdering.ordered(proxyGroups, matching: profilePreviewGroups)
    }
    return mergedPreviewSelections(into: profilePreviewGroups)
  }

  /// Single source of truth for the proxy-search/resolve pipeline shared by the Proxies page and the
  /// dashboard Current Node card. Both consume `visibleProxyGroups` (profile order + preview
  /// selections) plus `proxyProviders` so the dashboard resolves provider-backed members exactly like
  /// the Proxies page instead of reading the raw, unexpanded `runtimeData.proxyGroups` (issue #14).
  func proxySearchInput(searchText: String) -> ProxySearchPipeline.Input {
    ProxySearchPipeline.Input(
      groups: visibleProxyGroups,
      providers: proxyProviders,
      sortOrder: proxyPageSettings.sortOrder,
      searchText: searchText
    )
  }

  var isShowingProxyPreview: Bool {
    !isCoreRunning && !profilePreviewGroups.isEmpty
  }

  var canControlRuntimeProxies: Bool {
    isCoreRunning && apiClient != nil && runtimeProxyProfileID == profileStore.activeProfileID
  }

  var isProxyDelayBatchRunning: Bool {
    proxyDelayBatchProgress?.isRunning == true
  }

  var canSelectProxyOffline: Bool {
    !isCoreRunning && profileStore.activeProfile != nil && !profilePreviewGroups.isEmpty
  }

  /// Retained log entries the user can actually see under the selected runtime log level.
  var userVisibleLogs: [LogEntry] {
    LogVisibility.visibleEntries(in: logs, logLevel: selectedLogLevel)
  }

  /// The GeoIP host whose routing is simulated to detect an IP-check target that is sent to DIRECT.
  /// Uses the host of the most recent public-IP result, falling back to the default provider host.
  var proxyEffectProbeHost: String {
    if let host = publicIPInfoState.info?.sourceHost?.trimmingCharacters(in: .whitespacesAndNewlines),
       !host.isEmpty
    {
      return host
    }
    return ProxyEffectDiagnosticsInput.defaultProbeHost
  }

  /// Classifies whether the proxy is actually taking over outbound traffic (issue #13). The caller
  /// supplies the already-resolved current group/node so the dashboard reuses its shared off-main
  /// proxy-resolution pipeline instead of re-expanding providers here.
  func proxyEffectDiagnostics(
    currentGroup: ProxyGroup?,
    currentNode: ProxyNode?,
    hasMissingSelection: Bool
  ) -> ProxyEffectDiagnosticsSnapshot {
    ProxyEffectDiagnosticsBuilder.build(
      ProxyEffectDiagnosticsInput(
        publicIPInfo: publicIPInfoState.info,
        isCoreRunning: isCoreRunning,
        routingMode: proxyRoutingMode,
        runMode: currentRuntimeOverrides.mode,
        systemProxyEnabled: systemProxyEnabled,
        tunEnabled: tunEnabled,
        networkExtensionEnabled: networkExtensionEnabled,
        tunDiagnostics: tunDiagnostics,
        networkExtensionDiagnostics: networkExtensionController.diagnostics,
        currentGroupName: currentGroup?.name,
        currentNodeName: currentNode?.name ?? currentGroup?.selected,
        currentNodeType: currentNode?.type,
        hasMissingSelection: hasMissingSelection,
        runtimeRules: runtimeData.rules,
        probeHost: proxyEffectProbeHost
      )
    )
  }

  func runtimeDiagnosticsReport(now: Date = Date()) -> RuntimeDiagnosticsReport {
    let diagnosticOverrides = previewRuntimeActive ? (previewRuntimeOverrides ?? overrides) : overrides
    // Resolve the dashboard's current group/node through the same provider-expansion pipeline the
    // Current Node card uses. Copy Diagnostics is user-initiated, so a synchronous value-pipeline run
    // is acceptable here and keeps provider-backed selections from being reported as unavailable.
    let resolvedGroups = ProxySearchPipeline.run(proxySearchInput(searchText: "")).unfilteredGroups
    let selectableGroups = DashboardProxySelectionState.selectableGroups(from: resolvedGroups)
    let currentGroup = DashboardProxySelectionState.resolvedGroup(from: selectableGroups, preferredName: nil)
    let currentNode = currentGroup.flatMap { DashboardProxySelectionState.currentNode(in: $0, isCoreRunning: isCoreRunning) }
    let hasMissingSelection = currentGroup.map(DashboardProxySelectionState.hasMissingSelection) ?? false
    let proxyEffect = proxyEffectDiagnostics(
      currentGroup: currentGroup,
      currentNode: currentNode,
      hasMissingSelection: hasMissingSelection
    )
    return RuntimeDiagnosticsReport(
      generatedAt: now,
      statusSummary: statusSummary,
      profileName: profileStore.activeProfile?.name ?? "No Profile",
      runtimeOwner: runtimeOwner,
      routingMode: proxyRoutingMode,
      runMode: diagnosticOverrides.mode,
      controllerHost: diagnosticOverrides.externalControllerHost,
      controllerPort: diagnosticOverrides.externalControllerPort,
      controllerSecret: diagnosticOverrides.secret,
      coreStatus: coreDiagnosticsStatus,
      systemProxyEnabled: systemProxyEnabled,
      tunEnabled: tunEnabled,
      networkExtensionEnabled: networkExtensionEnabled,
      tunSystemDNS: tunSystemDNSState.displayName,
      networkExtensionSystemDNS: networkExtensionSystemDNSState.displayName,
      tunDNSMode: tunSettings.dnsFakeIPEnabled ? "fake-ip" : "profile",
      tunCoreDNSMode: tunCoreDNSModeDisplayName,
      ruleOverlaySummary: ruleOverlaySettings.summary,
      helperDetail: tunHelperStatusDetail,
      tunDiagnostics: tunDiagnostics,
      networkExtensionDiagnostics: networkExtensionController.diagnostics,
      readinessIssue: readinessIssue,
      lastError: lastError,
      // Level-aware: debug entries used to be dropped from the report at quiet levels, so the
      // diagnostics people attach to bug reports never contained the output they had turned on
      // (discussion #25).
      recentLogs: userVisibleLogs.map { entry in
        "\(entry.date.formatted(date: .omitted, time: .standard)) [\(entry.level)] \(entry.message)"
      },
      helperLogs: helperLogs,
      publicIPInfo: publicIPInfoState.info,
      probeHost: proxyEffectProbeHost,
      proxyEffect: proxyEffect,
      fakeIP: fakeIPDiagnostics,
      geoDatabases: geoDatabaseDiagnostics,
      listenerExposure: listenerExposureDiagnostics,
      coreMemory: runtimeData.memorySample
    )
  }

  func copyRuntimeDiagnostics() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      // The helper holds the core's own stdout/stderr in TUN mode. Refresh it here so a copied
      // report is complete for the people who actually file the issue (discussion #25).
      await refreshHelperLogsForDiagnostics()
      let report = runtimeDiagnosticsReport()
      // The report itself only strips the controller secret; its log lines can still quote a
      // subscription URL, a token or a Wi-Fi name, so it goes through the bundle's redactor too.
      let redacted = DiagnosticBundleRedactor(secrets: diagnosticSecrets()).redact(report.plainText)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(redacted.text, forType: .string)
      appNotice = AppNotice(message: String(localized: "Diagnostics copied."), tone: .success)
    }
  }

  private func refreshHelperLogsForDiagnostics() async {
    guard helperMayHoldCoreOutput || tunHelperStatusDetail.running else { return }
    let lines = await helperCoreOutputForStartFailure()
    guard !lines.isEmpty else { return }
    helperLogs = lines
  }

  func refreshEffectiveRuntimeConfigPreview(draftSnippet: RuntimeSnippet? = nil) async {
    guard let profile = profileStore.activeProfile else {
      effectiveRuntimeConfigState = .unavailable(String(localized: "No active profile selected."))
      return
    }
    effectiveRuntimeConfigState = .loading
    do {
      let snippets = await effectiveRuntimeSnippets(for: profile.id, draftSnippet: draftSnippet)
      let snapshot = try await makeEffectiveRuntimeConfigSnapshot(
        profile: profile,
        overrides: overrides,
        runtimeSnippets: snippets,
        preflight: .validateOptionalCore
      )
      guard profileStore.activeProfile?.id == profile.id else {
        resetEffectiveRuntimeConfigPreview()
        return
      }
      effectiveRuntimeConfigState = .loaded(snapshot)
      lastError = snapshot.preflightStatus.message
    } catch {
      let message = UserFacingError.message(for: error)
      effectiveRuntimeConfigState = .failed(message)
      lastError = message
    }
  }

  func copyEffectiveRuntimeConfigRedacted() {
    guard let snapshot = effectiveRuntimeConfigSnapshotForActiveProfile else {
      appNotice = AppNotice(message: String(localized: "Generate Effective Config before copying."), tone: .info)
      return
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(snapshot.redactedReportText, forType: .string)
    appNotice = AppNotice(message: String(localized: "Effective config copied."), tone: .success)
  }

  func exportEffectiveRuntimeConfigRedacted() {
    guard let snapshot = effectiveRuntimeConfigSnapshotForActiveProfile else {
      appNotice = AppNotice(message: String(localized: "Generate Effective Config before exporting."), tone: .info)
      return
    }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.plainText]
    panel.nameFieldStringValue = "clashmax-effective-runtime-config-redacted.txt"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try snapshot.redactedReportText.write(to: url, atomically: true, encoding: .utf8)
      appNotice = AppNotice(message: String(localized: "Effective config exported."), tone: .success)
    } catch {
      lastError = UserFacingError.message(for: error)
    }
  }

  private var effectiveRuntimeConfigSnapshotForActiveProfile: EffectiveRuntimeConfigSnapshot? {
    guard case let .loaded(snapshot) = effectiveRuntimeConfigState,
          snapshot.profileID == profileStore.activeProfile?.id
    else { return nil }
    return snapshot
  }

  private func resetEffectiveRuntimeConfigPreview() {
    if profileStore.activeProfile == nil {
      effectiveRuntimeConfigState = .unavailable(String(localized: "No active profile selected."))
    } else {
      effectiveRuntimeConfigState = .idle
    }
  }

  private func resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: Profile.ID? = nil) {
    switch effectiveRuntimeConfigState {
    case .loading:
      resetEffectiveRuntimeConfigPreview()
    case let .loaded(snapshot)
      where snapshot.profileID == invalidatedProfileID || snapshot.profileID != profileStore.activeProfile?.id:
      resetEffectiveRuntimeConfigPreview()
    default:
      break
    }
  }

  func openRuntimeLogs() {
    selectedSection = .logs
  }

  /// Switches to the Proxies page, focused on `groupName` when one is given.
  func openProxies(focusingGroup groupName: String? = nil) {
    proxiesPageRequest = ProxiesPageRequest(groupName: groupName)
    selectedSection = .proxies
  }

  /// Hands the pending Proxies page request to the page exactly once.
  func consumeProxiesPageRequest() -> ProxiesPageRequest? {
    guard let request = proxiesPageRequest else { return nil }
    proxiesPageRequest = nil
    return request
  }

  func openRoutingExplanation(for connection: ConnectionSnapshot) {
    let explanation = RuleExplanationBuilder().explanation(for: connection, rules: runtimeData.rules)
    routingSimulationRequest = RoutingSimulationRequest(
      connectionID: connection.id,
      target: explanation.target,
      input: explanation.simulationInput,
      explanation: explanation,
      domainVerdict: SnifferDiagnosticsBuilder.build(
        SnifferDiagnosticsInput(
          connection: connection,
          sniffer: activeSnifferSettings,
          snifferChangedAt: activeSnifferSettingsChangedAt,
          rules: runtimeData.rules
        )
      )
    )
    routingEditor.openTool(.simulator)
    selectedSection = .routing
  }

  /// Hands a connection's domain to the DNS resolution panel (roadmap A2). "Why did this go
  /// DIRECT?" is asked from a Connections row, and the answer usually starts with what the core's
  /// own resolver returns for that name — which is not necessarily what the Mac's resolver returns.
  func openDNSResolution(for connection: ConnectionSnapshot) {
    guard let domain = connection.domain, !domain.isEmpty else { return }
    routingEditor.selectedDiagnostic = .dnsResolution
    routingEditor.openTool(.diagnostics)
    selectedSection = .routing
    resolveDNS(for: domain)
  }

  func openLogsFolder() {
    try? paths.prepareDirectories()
    if !NSWorkspace.shared.open(paths.logs) {
      selectedSection = .logs
    }
  }

  private var coreDiagnosticsStatus: String {
    switch coreController.status {
    case .stopped:
      return "stopped"
    case .starting:
      return "starting"
    case let .running(version):
      return version.map { "running \($0)" } ?? "running"
    case let .crashed(message):
      return "crashed: \(message)"
    case .restarting:
      return "restarting"
    }
  }

  var proxyRuntimeActionMessage: String {
    if profileStore.activeProfile == nil {
      return "Add or select a profile before selecting proxies or testing delay."
    }
    if dashboardRuntimeState.isStarting {
      return "Wait for the core to finish starting before selecting proxies or testing delay."
    }
    if !isCoreRunning {
      return "Start the core before selecting proxies or testing delay."
    }
    return "Runtime controller is unavailable. Restart the core before selecting proxies or testing delay."
  }

  func importLocalProfile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.yaml, .yml, .text]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let profile = try await profileCoordinator.importLocalProfile(from: url)
        lastError = nil
        // Roadmap C1: every import ends on its audit report.
        if await auditProfile(profile.id, trigger: .imported) != nil, profileCoordinator.confirmedProfileID == profile.id {
          presentAuditReport(for: profile.id)
        }
      } catch {
        profileCoordinator.clearMessage()
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func providerSideLoadPreflightUnsupportedReason(for profile: Profile) -> String? {
    guard profile.isSubscription else {
      return String(localized: "Provider side-load preflight requires a subscription profile.")
    }
    guard profile.id == profileStore.activeProfileID else {
      return String(localized: "Select this profile before running provider side-load preflight.")
    }
    do {
      let source = try String(contentsOfFile: profile.originalConfigPath, encoding: .utf8)
      guard try ProfileConfigInspector.format(of: source) == .proxyProviderContent else {
        return String(localized: "Provider side-load preflight is only available for app-managed provider subscriptions.")
      }
      return nil
    } catch {
      return UserFacingError.message(for: error)
    }
  }

  func chooseProviderSideLoadPreflightFile(for profile: Profile) {
    if let reason = providerSideLoadPreflightUnsupportedReason(for: profile) {
      lastError = reason
      providerSideLoadPreflightStatus = .failed(
        ProviderSideLoadPreflightResult(
          profileID: profile.id,
          fileName: String(localized: "Provider file"),
          checkedAt: Date(),
          message: reason
        )
      )
      return
    }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.yaml, .yml, .text]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await preflightSideLoadedProviderContent(for: profile, providerFileURL: url)
    }
  }

  @discardableResult
  func preflightSideLoadedProviderContent(for profile: Profile, providerFileURL: URL) async -> Bool {
    let fileName = providerFileURL.lastPathComponent
    let targetProfile = profileStore.profiles.first { $0.id == profile.id } ?? profile
    if let reason = providerSideLoadPreflightUnsupportedReason(for: targetProfile) {
      providerSideLoadPreflightStatus = .failed(
        ProviderSideLoadPreflightResult(
          profileID: targetProfile.id,
          fileName: fileName,
          checkedAt: Date(),
          message: reason
        )
      )
      lastError = reason
      return false
    }

    providerSideLoadPreflightStatus = .running(
      ProviderSideLoadPreflightResult(
        profileID: targetProfile.id,
        fileName: fileName,
        checkedAt: Date(),
        message: nil
      )
    )
    lastError = nil
    await runtimeSnippetLibrary.waitForLoad()
    do {
      try await providerSideLoadPreflightRunner.preflight(
        profile: targetProfile,
        providerFileURL: providerFileURL,
        paths: paths,
        overrides: overrides,
        selectionOverrides: proxyPreview.storedSelections(for: targetProfile.id),
        runtimeSnippets: runtimeSnippetLibrary.snippets(applyingTo: targetProfile.id),
        runtimeOptions: resolvedRuntimeConfigOptions(
          for: targetProfile,
          baseOptions: currentRoutingRuntimeConfigOptions()
        ),
        coreURL: bundledCoreURL()
      )
      providerSideLoadPreflightStatus = .succeeded(
        ProviderSideLoadPreflightResult(
          profileID: targetProfile.id,
          fileName: fileName,
          checkedAt: Date(),
          message: nil
        )
      )
      appendAppLog(
        level: "info",
        message: "Provider side-load preflight passed for \(targetProfile.name) using \(fileName)."
      )
      return true
    } catch {
      let message = UserFacingError.message(for: error)
      providerSideLoadPreflightStatus = .failed(
        ProviderSideLoadPreflightResult(
          profileID: targetProfile.id,
          fileName: fileName,
          checkedAt: Date(),
          message: message
        )
      )
      lastError = message
      appendAppLog(
        level: "warn",
        message: "Provider side-load preflight failed for \(targetProfile.name) using \(fileName): \(message)"
      )
      return false
    }
  }

  func exportBackup(includeSecrets: Bool, password: String?, passwordConfirmation: String?) {
    if includeSecrets {
      guard let password, !password.isEmpty else {
        lastError = BackupRestoreError.passwordRequired.localizedDescription
        return
      }
      guard password == passwordConfirmation else {
        lastError = BackupRestoreError.passwordConfirmationMismatch.localizedDescription
        return
      }
    }

    let panel = NSSavePanel()
    panel.allowedContentTypes = [.clashMaxBackup]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = Self.defaultBackupFileName()
    guard panel.runModal() == .OK, let url = panel.url else { return }

    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let summary = try await backupRestoreService.exportBackup(
          to: url,
          profileStore: profileStore,
          settings: settings,
          proxyPreview: proxyPreview,
          runtimeSnippetLibrary: runtimeSnippetLibrary,
          outboundProxyStore: outboundProxyEndpointStore,
          includeSecrets: includeSecrets,
          password: password
        )
        backupRestoreStatusMessage = Self.exportBackupStatusMessage(summary: summary, fileName: url.lastPathComponent)
        lastError = nil
      } catch {
        backupRestoreStatusMessage = nil
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func chooseBackupForRestore() {
    guard !isCoreRunning else {
      lastError = BackupRestoreError.cannotRestoreWhileRunning.localizedDescription
      return
    }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.clashMaxBackup, .json]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }

    do {
      pendingBackupRestorePreview = try backupRestoreService.previewBackup(at: url)
      backupRestoreStatusMessage = nil
      lastError = nil
    } catch {
      pendingBackupRestorePreview = nil
      backupRestoreStatusMessage = nil
      lastError = UserFacingError.message(for: error)
    }
  }

  func clearPendingBackupRestore() {
    pendingBackupRestorePreview = nil
  }

  @discardableResult
  func restorePendingBackup(password: String?) async -> Bool {
    guard !isCoreRunning else {
      lastError = BackupRestoreError.cannotRestoreWhileRunning.localizedDescription
      return false
    }
    guard let preview = pendingBackupRestorePreview else { return false }

    do {
      let summary = try await backupRestoreService.restoreBackup(
        from: preview.url,
        password: password,
        profileStore: profileStore,
        settings: settings,
        proxyPreview: proxyPreview,
        runtimeSnippetLibrary: runtimeSnippetLibrary,
        outboundProxyStore: outboundProxyEndpointStore
      )
      await refreshOutboundProxyEndpoints()
      profileCoordinator.clearMessage()
      proxyGroups = []
      await refreshProfilePreviewAndWait()
      loadPreviewSelectionsForActiveProfile()
      profileCoordinator.rescheduleSubscriptionAutoUpdates()
      pendingBackupRestorePreview = nil
      backupRestoreStatusMessage = Self.restoreBackupStatusMessage(summary: summary, fileName: preview.fileName)
      lastError = nil
      return true
    } catch {
      backupRestoreStatusMessage = nil
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  private static func defaultBackupFileName(now: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let stamp = formatter.string(from: now)
      .replacingOccurrences(of: ":", with: "-")
    return "ClashMax-\(stamp).clashmax-backup"
  }

  private static func exportBackupStatusMessage(summary: BackupRestoreSummary, fileName: String) -> String {
    if summary.skippedSecretCount > 0 {
      return String(
        format: String(localized: "Exported %@ with %lld profile(s). %lld secret(s) were not included."),
        fileName,
        Int64(summary.importedProfileCount),
        Int64(summary.skippedSecretCount)
      )
    }
    return String(
      format: String(localized: "Exported %@ with %lld profile(s)."),
      fileName,
      Int64(summary.importedProfileCount)
    )
  }

  private static func restoreBackupStatusMessage(summary: BackupRestoreSummary, fileName: String) -> String {
    if summary.skippedSecretCount > 0 {
      return String(
        format: String(localized: "Restored %@ with %lld profile(s). %lld secret(s) were skipped."),
        fileName,
        Int64(summary.importedProfileCount),
        Int64(summary.skippedSecretCount)
      )
    }
    return String(
      format: String(localized: "Restored %@ with %lld profile(s)."),
      fileName,
      Int64(summary.importedProfileCount)
    )
  }

  @discardableResult
  func addSubscription(
    name: String = "",
    urlString: String,
    providerOptions: SubscriptionProviderOptions = .default,
    updatePolicy: SubscriptionUpdatePolicy = .default,
    upstreamEndpointID: UUID? = nil,
    session: URLSession = .shared,
    onImported: ((Profile) -> Void)? = nil
  ) async -> Bool {
    let trimmedURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let resolution = SubscriptionURLResolver.resolve(rawInput: trimmedURLString) else {
      profileCoordinator.clearMessage()
      lastError = "Invalid subscription URL."
      return false
    }

    lastError = nil
    profileCoordinator.clearMessage()

    do {
      var fetchOptions = providerOptions.fetchOptions(from: subscriptionFetchOptions)
      let resolvedUpstream: ResolvedOutboundProxyEndpoint?
      if let upstreamEndpointID {
        let endpoint = try await outboundProxyEndpointStore.resolve(id: upstreamEndpointID)
        guard endpoint.isReady else {
          throw OutboundProxyEndpointStoreError.passwordRequired
        }
        fetchOptions.profileUpstreamEndpoint = endpoint
        fetchOptions.retryOrder = [.profileUpstream]
        resolvedUpstream = endpoint
      } else {
        resolvedUpstream = nil
      }
      guard let profile = try await profileCoordinator.addSubscription(
        name: name,
        url: resolution.url,
        displayNameHint: resolution.displayNameHint,
        providerOptions: providerOptions,
        updatePolicy: updatePolicy,
        upstreamEndpointID: upstreamEndpointID,
        session: session,
        fetchOptions: fetchOptions,
        preflightValidator: subscriptionPreflightValidator(fixedUpstreamEndpoint: resolvedUpstream),
        onImported: onImported
      ) else {
        return false
      }
      // Roadmap C1: every import ends on its audit report, which is also where a subscription's
      // network-reachable listeners are asked about (C3) instead of being started silently.
      if await auditProfile(profile.id, trigger: .imported) != nil, profileCoordinator.confirmedProfileID == profile.id {
        presentAuditReport(for: profile.id)
      }
      return true
    } catch {
      profileCoordinator.clearMessage()
      publishSubscriptionFailure(error)
      return false
    }
  }

  func handleIncomingURL(_ url: URL) {
    if handleCommandURL(url) {
      return
    }
    guard SubscriptionURLResolver.resolve(url: url) != nil else {
      lastError = "Invalid subscription URL."
      return
    }
    selectedSection = .profiles
    Task { @MainActor [weak self] in
      _ = await self?.addSubscription(urlString: url.absoluteString)
    }
  }

  private func handleCommandURL(_ url: URL) -> Bool {
    guard url.scheme?.localizedCaseInsensitiveCompare("clashmax") == .orderedSame else {
      return false
    }
    cancelLaunchConnection()
    let action = commandURLAction(from: url)
    switch action {
    case "start":
      start()
    case "stop":
      stop()
    case "restart":
      restart()
    case "toggle-system-proxy":
      setSystemProxyEnabled(!systemProxyEnabled)
    case "system-proxy-on":
      setSystemProxyEnabled(true)
    case "system-proxy-off":
      setSystemProxyEnabled(false)
    case "routing-system-proxy":
      requestProxyRoutingMode(.systemProxy)
    case "routing-tun":
      requestProxyRoutingMode(.tun)
    case "routing-ne-proxy":
      requestProxyRoutingMode(.neProxy)
    case "update-due-subscriptions":
      selectedSection = .profiles
      updateDueSubscriptions()
    case "update-all-subscriptions":
      selectedSection = .profiles
      updateAllSubscriptions()
    case "apply-current-network-policy":
      selectedSection = .settings
      applyMatchingNetworkPolicyForCurrentNetwork()
    default:
      lastError = "Unsupported ClashMax command URL."
    }
    return true
  }

  private func installGlobalShortcuts(_ settings: GlobalShortcutSettings) {
    guard settings.validationError == nil else {
      globalShortcutManager.stop()
      shortcutRegistrationStatus = nil
      return
    }
    let registrationCount = settings.enabledBindings.count
    let failures = globalShortcutManager.apply(settings) { [weak self] action in
      self?.performGlobalShortcutAction(action)
    }
    shortcutRegistrationStatus = GlobalShortcutRegistrationStatus(
      registeredCount: max(0, registrationCount - failures.count),
      failures: failures
    )
  }

  func performGlobalShortcutAction(_ action: GlobalShortcutAction) {
    switch action {
    case .startStop:
      canStopRuntime ? stop() : start()
    case .start:
      start()
    case .stop:
      stop()
    case .restart:
      restart()
    case .ruleMode:
      requestMode(.rule)
    case .globalMode:
      requestMode(.global)
    case .directMode:
      requestMode(.direct)
    case .toggleSystemProxy:
      setSystemProxyEnabled(!systemProxyEnabled)
    case .systemProxyRouting:
      requestProxyRoutingMode(.systemProxy)
    case .tunRouting:
      requestProxyRoutingMode(.tun)
    case .neProxyRouting:
      requestProxyRoutingMode(.neProxy)
    case .updateAllSubscriptions:
      selectedSection = .profiles
      updateAllSubscriptions()
    case .applyCurrentNetworkPolicy:
      selectedSection = .settings
      applyMatchingNetworkPolicyForCurrentNetwork()
    case .openMainWindow:
      AppDelegate.showMainWindow()
    }
  }

  private func commandURLAction(from url: URL) -> String {
    if let host = url.host(percentEncoded: false)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !host.isEmpty
    {
      return host
    }
    return url.pathComponents
      .dropFirst()
      .first?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  func updateActiveSubscription() {
    guard let profile = profileStore.activeProfile else { return }
    Task {
      await updateSubscription(profile)
    }
  }

  func updateDueSubscriptions() {
    profileCoordinator.updateDueSubscriptions()
  }

  func updateAllSubscriptions() {
    profileCoordinator.updateAllSubscriptions()
  }

  @discardableResult
  func updateSubscriptionPolicy(_ profile: Profile, policy: SubscriptionUpdatePolicy) async -> Bool {
    do {
      try await profileStore.updateSubscriptionUpdatePolicy(profile, policy: policy)
      profileCoordinator.rescheduleSubscriptionAutoUpdates()
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func toggleMenuBarPinnedGroup(_ group: ProxyGroup) {
    var settings = menuBarPinnedGroupSettings
    settings.toggle(group.name)
    menuBarPinnedGroupSettings = settings
  }

  var pinnedMenuBarProxyGroups: [ProxyGroup] {
    let names = menuBarPinnedGroupSettings.groupNames
    guard !names.isEmpty else { return [] }
    return names.compactMap { name in
      visibleProxyGroups.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
  }

  @discardableResult
  func saveExternalDashboardProfile(_ profile: ExternalDashboardProfile, secret: String?) -> Bool {
    var nextProfile = profile
    let trimmedSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      if nextProfile.readOnly {
        if let account = nextProfile.secretAccount {
          try externalDashboardSecretStore.delete(account: account)
        }
        nextProfile.secretAccount = nil
        nextProfile.trustedForSecretAutofill = false
      } else if let trimmedSecret, !trimmedSecret.isEmpty {
        let account = nextProfile.secretAccount ?? "external-dashboard-\(nextProfile.id.uuidString)"
        try externalDashboardSecretStore.save(trimmedSecret, account: account)
        nextProfile.secretAccount = account
      } else if secret != nil, let account = nextProfile.secretAccount {
        try externalDashboardSecretStore.delete(account: account)
        nextProfile.secretAccount = nil
      }

      guard syncControllerCORSForAutomaticSecretIfNeeded(nextProfile) else {
        return false
      }

      var profiles = externalDashboardProfiles
      if let index = profiles.firstIndex(where: { $0.id == nextProfile.id }) {
        profiles[index] = nextProfile
      } else {
        profiles.append(nextProfile)
      }
      externalDashboardProfiles = profiles
      lastError = nil
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  private func syncControllerCORSForAutomaticSecretIfNeeded(_ profile: ExternalDashboardProfile) -> Bool {
    guard let origin = Self.corsOriginForAutomaticSecretDashboard(profile) else { return true }
    var controllerSettings = externalControllerSettings
    let origins = ExternalControllerCORSSettings.normalizedOrigins(
      controllerSettings.cors.allowedOrigins + [origin]
    )
    guard origins != controllerSettings.cors.allowedOrigins else { return true }
    controllerSettings.cors.allowedOrigins = origins
    return updateExternalControllerSettings(controllerSettings)
  }

  private static func corsOriginForAutomaticSecretDashboard(_ profile: ExternalDashboardProfile) -> String? {
    guard !profile.readOnly,
          profile.trustedForSecretAutofill || isLocalDashboardURL(profile.url)
    else { return nil }
    return ExternalControllerCORSSettings.origin(forDashboardURL: profile.url)
  }

  func deleteExternalDashboardProfile(_ profile: ExternalDashboardProfile) {
    if let account = profile.secretAccount {
      try? externalDashboardSecretStore.delete(account: account)
    }
    externalDashboardProfiles.removeAll { $0.id == profile.id }
  }

  func externalDashboardOpenPlan(for profile: ExternalDashboardProfile) -> ExternalDashboardOpenPlan {
    let secret = profile.readOnly
      ? nil
      : profile.secretAccount.flatMap { try? externalDashboardSecretStore.load(account: $0) }
      ?? externalControllerSettings.normalizedSecret
    return Self.dashboardOpenPlan(
      baseURL: profile.url,
      controllerHost: externalControllerSettings.normalizedHost,
      controllerPort: externalControllerSettings.normalizedPort,
      readOnly: profile.readOnly,
      trustedForSecretAutofill: profile.trustedForSecretAutofill,
      secret: secret
    )
  }

  func externalDashboardURL(for profile: ExternalDashboardProfile) -> URL {
    externalDashboardOpenPlan(for: profile).url
  }

  static func dashboardOpenPlan(
    baseURL: URL,
    controllerHost: String,
    controllerPort: Int,
    readOnly: Bool,
    trustedForSecretAutofill: Bool,
    secret: String?
  ) -> ExternalDashboardOpenPlan {
    let trimmedSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveSecret = trimmedSecret?.isEmpty == false ? trimmedSecret : nil
    let shouldAutofillSecret = !readOnly
      && effectiveSecret != nil
      && (trustedForSecretAutofill || isLocalDashboardURL(baseURL))

    if shouldAutofillSecret, let effectiveSecret {
      return ExternalDashboardOpenPlan(
        url: dashboardURL(
          baseURL: baseURL,
          controllerHost: controllerHost,
          controllerPort: controllerPort,
          secret: effectiveSecret
        ),
        secretDelivery: .fragment,
        secretForManualCopy: nil
      )
    }

    return sanitizedDashboardOpenPlan(
      baseURL: baseURL,
      controllerHost: controllerHost,
      controllerPort: controllerPort,
      secretForManualCopy: !readOnly ? effectiveSecret : nil
    )
  }

  private static func isLocalDashboardURL(_ url: URL) -> Bool {
    if url.isFileURL {
      return true
    }
    guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    else {
      return false
    }
    return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
  }

  private static func sanitizedDashboardOpenPlan(
    baseURL: URL,
    controllerHost: String,
    controllerPort: Int,
    secretForManualCopy: String?
  ) -> ExternalDashboardOpenPlan {
    ExternalDashboardOpenPlan(
      url: dashboardURL(
        baseURL: baseURL,
        controllerHost: controllerHost,
        controllerPort: controllerPort,
        secret: nil
      ),
      secretDelivery: secretForManualCopy == nil ? .none : .manualCopy,
      secretForManualCopy: secretForManualCopy
    )
  }

  static func dashboardURL(
    baseURL: URL,
    controllerHost: String,
    controllerPort: Int,
    secret: String?
  ) -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      return baseURL
    }
    var items = components.queryItems ?? []
    let fixedValues = [
      URLQueryItem(name: "hostname", value: controllerHost),
      URLQueryItem(name: "port", value: "\(controllerPort)"),
    ]
    for value in fixedValues {
      items.removeAll { $0.name.caseInsensitiveCompare(value.name) == .orderedSame }
      items.append(value)
    }
    items.removeAll { $0.name.caseInsensitiveCompare("secret") == .orderedSame }
    components.queryItems = items.isEmpty ? nil : items
    components.percentEncodedFragment = fragmentByUpdatingSecret(secret, in: components.fragment)
    return components.url ?? baseURL
  }

  private static func fragmentByUpdatingSecret(_ secret: String?, in fragment: String?) -> String? {
    let trimmedSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveSecret = trimmedSecret?.isEmpty == false ? trimmedSecret : nil
    guard let fragment, !fragment.isEmpty else {
      return effectiveSecret.map { queryByUpdatingSecret($0, in: "") ?? "secret=\($0)" }
    }

    if let separator = fragment.firstIndex(of: "?") {
      let prefix = String(fragment[..<separator])
      let query = String(fragment[fragment.index(after: separator)...])
      guard let updatedQuery = queryByUpdatingSecret(effectiveSecret, in: query), !updatedQuery.isEmpty else {
        let encodedPrefix = percentEncodedFragmentPrefix(prefix)
        return encodedPrefix.isEmpty ? nil : encodedPrefix
      }
      let encodedPrefix = percentEncodedFragmentPrefix(prefix)
      return encodedPrefix.isEmpty ? updatedQuery : "\(encodedPrefix)?\(updatedQuery)"
    }

    if fragment.contains("=") || fragment.contains("&") {
      return queryByUpdatingSecret(effectiveSecret, in: fragment)
    }

    guard let effectiveSecret else {
      return percentEncodedFragmentPrefix(fragment)
    }
    let query = queryByUpdatingSecret(effectiveSecret, in: "") ?? "secret=\(effectiveSecret)"
    return "\(percentEncodedFragmentPrefix(fragment))?\(query)"
  }

  private static func queryByUpdatingSecret(_ secret: String?, in query: String) -> String? {
    var components = URLComponents()
    components.query = query.isEmpty ? nil : query
    var items = components.queryItems ?? []
    items.removeAll { $0.name.caseInsensitiveCompare("secret") == .orderedSame }
    if let secret {
      items.append(URLQueryItem(name: "secret", value: secret))
    }
    components.queryItems = items.isEmpty ? nil : items
    return components.percentEncodedQuery
  }

  private static func percentEncodedFragmentPrefix(_ value: String) -> String {
    var allowed = CharacterSet.urlFragmentAllowed
    allowed.remove(charactersIn: "%?")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }

  /// The runtime facts that decide whether a pending edit hot-reloads, needs a restart, or waits
  /// for the next start. `effectiveRuntimeOwnerForSettingsSnapshot` is used rather than the raw
  /// `runtimeOwner` so a core that is up but has not published an owner yet still reads as live.
  var runtimeApplyContext: RuntimeApplyContext {
    RuntimeApplyContext(
      runtimeOwner: isRunning ? effectiveRuntimeOwnerForSettingsSnapshot : .stopped,
      previewRuntimeActive: previewRuntimeActive
    )
  }

  func runtimeApplyMode(for change: RuntimeChangeKind) -> RuntimeChangeApplyMode {
    RuntimeChangeApplyMode.resolve(change, in: runtimeApplyContext)
  }

  func clearRuntimeApplyOutcome() {
    lastRuntimeApplyOutcome = nil
  }

  private func publishRuntimeApplyOutcome(for change: RuntimeChangeKind, mode: RuntimeChangeApplyMode) {
    switch mode {
    case .hotReload:
      lastRuntimeApplyOutcome = .applied(change)
    case let .requiresRestart(reason):
      lastRuntimeApplyOutcome = .restartNeeded(change, reason)
    case .appliesOnNextStart:
      lastRuntimeApplyOutcome = .savedForNextStart(change)
    }
  }

  private func publishRuntimeApplyRollback(for change: RuntimeChangeKind, error: Error) {
    lastRuntimeApplyOutcome = .rolledBack(change, message: UserFacingError.message(for: error))
  }

  @discardableResult
  func updateGlobalRuleOverlay(_ overlay: RuleOverlaySettings) async -> Bool {
    lastRuntimeApplyOutcome = nil
    if let validationError = overlay.validationError {
      lastError = validationError
      return false
    }
    if let activeProfile = profileStore.activeProfile {
      do {
        var preflightOverrides = overrides
        preflightOverrides.ruleOverlay = overlay
        try await preflightEffectiveRuntimeConfig(
          profile: activeProfile,
          overrides: preflightOverrides
        )
      } catch {
        lastError = UserFacingError.message(for: error)
        return false
      }
    }
    let applyMode = runtimeApplyMode(for: .rules)
    let previousOverlay = ruleOverlaySettings
    ruleOverlaySettings = overlay
    guard let profileID = profileStore.activeProfileID, isRunning else {
      lastError = nil
      publishRuntimeApplyOutcome(for: .rules, mode: applyMode)
      return true
    }
    do {
      try await reloadActiveRuntimeConfigIfNeeded(for: profileID, logMessage: "Rule overlay updated")
      lastError = nil
      publishRuntimeApplyOutcome(for: .rules, mode: applyMode)
      return true
    } catch {
      // The reload is the only step that touches the core, so a throw here means the runtime is
      // still on the previous rules. Restore the stored overlay to match rather than leaving
      // settings claiming rules the core never accepted.
      ruleOverlaySettings = previousOverlay
      lastError = UserFacingError.message(for: error)
      publishRuntimeApplyRollback(for: .rules, error: error)
      return false
    }
  }

  @discardableResult
  func saveRuntimeSnippet(_ draft: RuntimeSnippet, preservingStoredEnabled: Bool = false) async -> Bool {
    await acquireRuntimeSnippetMutation()
    defer { finishRuntimeSnippetMutation() }
    guard !Task.isCancelled else { return false }
    await runtimeSnippetLibrary.waitForLoad()
    var snippet = draft
    // Resolve this after earlier list toggles have finished, not when the editor starts its task.
    // Its snapshot may still say enabled=true while a requested disable is being persisted.
    if preservingStoredEnabled, let stored = runtimeSnippetLibrary.snippets.first(where: { $0.id == draft.id }) {
      snippet.enabled = stored.enabled
    }
    if let validationError = snippet.validationError {
      lastError = validationError
      return false
    }
    var proposedSnippets = runtimeSnippetLibrary.snippets
    if let index = proposedSnippets.firstIndex(where: { $0.id == snippet.id }) {
      proposedSnippets[index] = snippet
    } else {
      proposedSnippets.append(snippet)
    }
    return await mutateRuntimeSnippetLibrary(
      change: RuntimeChangeKind(snippet.payload.kind),
      logMessage: "Runtime snippet updated"
    ) {
      try await runtimeSnippetLibrary.saveSnippet(snippet)
    } proposedSnippets: {
      proposedSnippets
    }
  }

  @discardableResult
  func deleteRuntimeSnippet(_ snippet: RuntimeSnippet) async -> Bool {
    await acquireRuntimeSnippetMutation()
    defer { finishRuntimeSnippetMutation() }
    guard !Task.isCancelled else { return false }
    await runtimeSnippetLibrary.waitForLoad()
    let proposedSnippets = runtimeSnippetLibrary.snippets.filter { $0.id != snippet.id }
    return await mutateRuntimeSnippetLibrary(
      change: RuntimeChangeKind(snippet.payload.kind),
      logMessage: "Runtime snippet deleted"
    ) {
      try await runtimeSnippetLibrary.deleteSnippet(id: snippet.id)
    } proposedSnippets: {
      proposedSnippets
    }
  }

  @discardableResult
  func setRuntimeSnippet(_ snippet: RuntimeSnippet, enabled: Bool) async -> Bool {
    await acquireRuntimeSnippetMutation()
    defer { finishRuntimeSnippetMutation() }
    guard !Task.isCancelled else { return false }
    await runtimeSnippetLibrary.waitForLoad()
    var proposedSnippets = runtimeSnippetLibrary.snippets
    if let index = proposedSnippets.firstIndex(where: { $0.id == snippet.id }) {
      proposedSnippets[index].enabled = enabled
      if let validationError = proposedSnippets[index].validationError {
        lastError = validationError
        return false
      }
    }
    return await mutateRuntimeSnippetLibrary(
      change: RuntimeChangeKind(snippet.payload.kind),
      logMessage: "Runtime snippet toggled"
    ) {
      try await runtimeSnippetLibrary.setSnippetEnabled(id: snippet.id, enabled: enabled)
    } proposedSnippets: {
      proposedSnippets
    }
  }

  @discardableResult
  func moveRuntimeSnippet(fromOffsets source: IndexSet, toOffset destination: Int) async -> Bool {
    await acquireRuntimeSnippetMutation()
    defer { finishRuntimeSnippetMutation() }
    guard !Task.isCancelled else { return false }
    await runtimeSnippetLibrary.waitForLoad()
    var proposedSnippets = runtimeSnippetLibrary.snippets
    moveSnippets(&proposedSnippets, fromOffsets: source, toOffset: destination)
    return await mutateRuntimeSnippetLibrary(
      change: .snippetOrder,
      logMessage: "Runtime snippets reordered"
    ) {
      try await runtimeSnippetLibrary.moveSnippet(fromOffsets: source, toOffset: destination)
    } proposedSnippets: {
      proposedSnippets
    }
  }

  /// The snippet quick rules collect in, if the user has added any. Views read it to show what a
  /// row's quick-rule state already is, without having to know how quick rules are stored.
  var quickRuleSnippet: RuntimeSnippet? {
    runtimeSnippetLibrary.snippets.first {
      $0.id == QuickRuleLibrary.snippetID && $0.payload.kind == .rules
    }
  }

  /// Whether `rule` is currently switched off by a quick-rule disable matcher.
  ///
  /// Only quick rules are consulted: the Rules page offers to undo what it itself wrote, and a rule
  /// disabled by a hand-written snippet or the global overlay belongs to the editor that owns it.
  func isDisabledByQuickRules(_ rule: RuntimeRule) -> Bool {
    guard let snippet = quickRuleSnippet, case let .rules(settings) = snippet.payload else {
      return false
    }
    return settings.disabledRuleMatchers.contains { $0.isExactDisable(of: rule.raw) }
  }

  /// Add a rule drafted from the Rules or Connections page.
  ///
  /// Issue #15 phase B: reaching a running config used to mean navigating to Routing, creating a
  /// snippet, picking a payload kind and filling a form. This lands the rule through the very same
  /// `saveRuntimeSnippet` path — preflight, hot reload, rollback on rejection, published outcome —
  /// so a quick rule is never a second, weaker way of changing the runtime.
  @discardableResult
  func addQuickRule(_ draft: QuickRuleDraft) async -> Bool {
    if let validationError = draft.validationError {
      lastRuntimeApplyOutcome = nil
      lastError = validationError
      return false
    }
    // Before reading the library: a quick rule added while it is still loading would be folded into
    // an empty snapshot and then appended as a second Quick Rules snippet.
    await runtimeSnippetLibrary.waitForLoad()
    return await saveRuntimeSnippet(quickRuleSnippet(applying: draft))
  }

  /// Turn a rule the active profile ships off (or back on) without editing the profile.
  @discardableResult
  func setRuntimeRuleDisabled(_ rule: RuntimeRule, disabled: Bool) async -> Bool {
    await runtimeSnippetLibrary.waitForLoad()
    let target = QuickRuleLibrary.targetSnippet(
      in: runtimeSnippetLibrary.snippets,
      activeProfileID: profileStore.activeProfileID
    )
    let updated = disabled
      ? QuickRuleLibrary.disabling(rule.raw, in: target)
      : QuickRuleLibrary.enabling(rule.raw, in: target)
    return await saveRuntimeSnippet(updated)
  }

  /// Whether adding `draft` would change nothing that reaches the core.
  func quickRuleIsAlreadyActive(_ draft: QuickRuleDraft) -> Bool {
    QuickRuleLibrary.isAlreadyActive(
      draft,
      in: quickRuleSnippet,
      activeProfileID: profileStore.activeProfileID
    )
  }

  /// The snippet that adding `draft` would produce, so a view can tell whether the rule is already
  /// in effect before committing a reload that would change nothing.
  func quickRuleSnippet(applying draft: QuickRuleDraft) -> RuntimeSnippet {
    QuickRuleLibrary.adding(
      draft,
      to: QuickRuleLibrary.targetSnippet(
        in: runtimeSnippetLibrary.snippets,
        activeProfileID: profileStore.activeProfileID
      )
    )
  }

  /// Keep preflight, persistence, reload and rollback in one ordered transaction. MainActor alone
  /// does not serialize an operation across awaits: an older save could otherwise finish after
  /// the next edit, or its rollback could erase that successful edit.
  private func acquireRuntimeSnippetMutation() async {
    if runtimeSnippetMutationInFlight {
      await withCheckedContinuation { runtimeSnippetMutationWaiters.append($0) }
    } else {
      runtimeSnippetMutationInFlight = true
    }
  }

  private func finishRuntimeSnippetMutation() {
    if runtimeSnippetMutationWaiters.isEmpty {
      runtimeSnippetMutationInFlight = false
    } else {
      runtimeSnippetMutationWaiters.removeFirst().resume()
    }
  }

  private func mutateRuntimeSnippetLibrary(
    change: RuntimeChangeKind,
    logMessage: String,
    mutation: () async throws -> Void,
    proposedSnippets proposedSnippetsProvider: () -> [RuntimeSnippet]
  ) async -> Bool {
    lastRuntimeApplyOutcome = nil
    await runtimeSnippetLibrary.waitForLoad()
    let activeProfileID = profileStore.activeProfileID
    let beforeSnippets = runtimeSnippetLibrary.snippets
    let beforeActiveSnippets = activeProfileID.map { runtimeSnippetLibrary.snippets(applyingTo: $0) } ?? []
    do {
      if let activeProfile = profileStore.activeProfile {
        let afterActiveSnippets = proposedSnippetsProvider().filter { $0.enabled && $0.applies(to: activeProfile.id) }
        if beforeActiveSnippets != afterActiveSnippets {
          try await preflightEffectiveRuntimeConfig(
            profile: activeProfile,
            runtimeSnippets: afterActiveSnippets
          )
        }
      }
      try await mutation()
      let afterActiveSnippets = activeProfileID.map { runtimeSnippetLibrary.snippets(applyingTo: $0) } ?? []
      var didReload = false
      if isRunning, let activeProfileID, beforeActiveSnippets != afterActiveSnippets {
        do {
          try await reloadActiveRuntimeConfigIfNeeded(for: activeProfileID, logMessage: logMessage)
          didReload = true
        } catch {
          do {
            try await runtimeSnippetLibrary.replaceSnippets(beforeSnippets)
          } catch {
            appendAppLog(
              level: "error",
              message: "Runtime snippet rollback failed: \(UserFacingError.message(for: error))"
            )
          }
          // Publish before rethrowing: the outer catch only knows the edit failed, not that the
          // stored snippets were silently reverted underneath the user (issue #15).
          publishRuntimeApplyRollback(for: change, error: error)
          throw error
        }
      }
      if beforeActiveSnippets != afterActiveSnippets {
        resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: activeProfileID)
      }
      lastError = nil
      // Not reloading means the edit never reached a running core — either nothing is running or the
      // snippet does not apply to the active profile — so it is a next-start change, not a live one.
      publishRuntimeApplyOutcome(for: change, mode: didReload ? runtimeApplyMode(for: change) : .appliesOnNextStart)
      return true
    } catch {
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  private func moveSnippets(_ snippets: inout [RuntimeSnippet], fromOffsets source: IndexSet, toOffset destination: Int) {
    let indexed = Array(snippets.enumerated())
    let moving = indexed.filter { source.contains($0.offset) }.map(\.element)
    guard !moving.isEmpty else { return }
    var remaining = indexed.filter { !source.contains($0.offset) }.map(\.element)
    let removedBeforeDestination = source.filter { $0 < destination }.count
    let insertionIndex = min(max(destination - removedBeforeDestination, 0), remaining.count)
    remaining.insert(contentsOf: moving, at: insertionIndex)
    snippets = remaining
  }

  private func pruneRuntimeSnippetProfileBindings(validProfileIDs: Set<Profile.ID>) async {
    await runtimeSnippetLibrary.waitForLoad()
    do {
      _ = try await runtimeSnippetLibrary.removeMissingProfileBindings(validProfileIDs: validProfileIDs)
    } catch {
      appendAppLog(level: "warn", message: "Runtime snippet profile binding cleanup failed: \(UserFacingError.message(for: error))")
    }
  }

  @discardableResult
  func updateSubscription(_ profile: Profile, session: URLSession = .shared) async -> Bool {
    lastError = nil
    profileCoordinator.clearMessage()

    do {
      let updated = try await profileCoordinator.updateSubscription(
        profile,
        session: session,
        fetchOptions: subscriptionFetchOptions(for: profile),
        preflightValidator: subscriptionPreflightValidator()
      )
      if updated, profile.id == profileStore.activeProfileID {
        resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profile.id)
        restartPreviewRuntimeIfNeeded(reason: "subscription update")
      }
      return updated
    } catch {
      profileCoordinator.clearMessage()
      publishSubscriptionFailure(error)
      return false
    }
  }

  @discardableResult
  func updateSubscriptionSource(_ profile: Profile, urlString: String, session: URLSession = .shared) async -> Bool {
    let trimmedURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let resolution = SubscriptionURLResolver.resolve(rawInput: trimmedURLString) else {
      profileCoordinator.clearMessage()
      lastError = "Invalid subscription URL."
      return false
    }

    lastError = nil
    profileCoordinator.clearMessage()

    do {
      let updated = try await profileCoordinator.updateSubscriptionSource(
        profile,
        url: resolution.url,
        displayNameHint: resolution.displayNameHint,
        session: session,
        fetchOptions: subscriptionFetchOptions(for: profile),
        preflightValidator: subscriptionPreflightValidator()
      )
      if updated {
        resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profile.id)
      }
      return updated
    } catch {
      profileCoordinator.clearMessage()
      publishSubscriptionFailure(error)
      return false
    }
  }

  @discardableResult
  func updateSubscriptionProviderOptions(
    _ profile: Profile,
    options: SubscriptionProviderOptions
  ) async -> Bool {
    lastError = nil
    lastRuntimeApplyOutcome = nil
    profileCoordinator.clearMessage()

    // The coordinator only reloads the core for the active profile, so editing any other profile is
    // a next-start change however the runtime is running.
    let reachesRunningRuntime = isRunning && profile.id == profileStore.activeProfileID
    let applyMode: RuntimeChangeApplyMode = reachesRunningRuntime
      ? runtimeApplyMode(for: .profileOptions)
      : .appliesOnNextStart

    do {
      try await profileCoordinator.updateSubscriptionProviderOptions(
        profile,
        options: options,
        preflightValidator: subscriptionPreflightValidator()
      )
      resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profile.id)
      publishRuntimeApplyOutcome(for: .profileOptions, mode: applyMode)
      return true
    } catch {
      // Read the rollback fact before clearing the coordinator, which drops the message describing it.
      if profileCoordinator.didRollBackLastProviderOptions {
        publishRuntimeApplyRollback(for: .profileOptions, error: error)
      }
      profileCoordinator.clearMessage()
      publishSubscriptionFailure(error)
      return false
    }
  }

  @discardableResult
  func updateSubscriptionSourceAndProviderOptions(
    _ profile: Profile,
    urlString: String,
    options: SubscriptionProviderOptions,
    session: URLSession = .shared
  ) async -> Bool {
    let trimmedURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let resolution = SubscriptionURLResolver.resolve(rawInput: trimmedURLString) else {
      profileCoordinator.clearMessage()
      lastError = "Invalid subscription URL."
      return false
    }

    lastError = nil
    profileCoordinator.clearMessage()

    do {
      let updated = try await profileCoordinator.updateSubscriptionSourceAndProviderOptions(
        profile,
        url: resolution.url,
        displayNameHint: resolution.displayNameHint,
        options: options,
        session: session,
        fetchOptions: subscriptionFetchOptions(for: profile, providerOptions: options),
        preflightValidator: subscriptionPreflightValidator()
      )
      if updated {
        resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profile.id)
      }
      return updated
    } catch {
      profileCoordinator.clearMessage()
      publishSubscriptionFailure(error)
      return false
    }
  }

  @discardableResult
  func renameActiveProfile(to name: String) async -> Bool {
    do {
      try await profileCoordinator.renameActiveProfile(to: name)
      lastError = nil
      return true
    } catch {
      profileCoordinator.clearMessage()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func renameProfile(_ profile: Profile, to name: String) {
    Task { @MainActor [weak self] in
      await self?.renameProfileAsync(profile, to: name)
    }
  }

  @discardableResult
  func renameProfileAsync(_ profile: Profile, to name: String) async -> Bool {
    do {
      try await profileCoordinator.renameProfile(profile, to: name)
      lastError = nil
      return true
    } catch {
      profileCoordinator.clearMessage()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  @discardableResult
  func resetSubscriptionName(_ profile: Profile) async -> Bool {
    do {
      try await profileCoordinator.resetSubscriptionName(profile)
      lastError = nil
      return true
    } catch {
      profileCoordinator.clearMessage()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func deleteActiveProfile() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await profileCoordinator.deleteActiveProfile()
        lastError = nil
      } catch {
        profileCoordinator.clearMessage()
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func deleteProfile(_ profile: Profile) {
    Task { @MainActor [weak self] in
      await self?.deleteProfileAsync(profile)
    }
  }

  @discardableResult
  func deleteProfileAsync(_ profile: Profile) async -> Bool {
    do {
      try await profileCoordinator.deleteProfile(profile)
      resetEffectiveRuntimeConfigPreviewIfNeeded(invalidatedProfileID: profile.id)
      lastError = nil
      return true
    } catch {
      profileCoordinator.clearMessage()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func selectProfile(_ profile: Profile) {
    Task { @MainActor [weak self] in
      await self?.selectProfileAsync(profile)
    }
  }

  @discardableResult
  func selectProfileAsync(_ profile: Profile) async -> Bool {
    do {
      let result = try await profileCoordinator.selectProfile(profile)
      guard result != .alreadyActive else { return false }
      lastError = nil
      return true
    } catch {
      profileCoordinator.clearMessage()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  private func setProvider(_ id: ProxyProvider.ID, healthCheckInFlight isRunning: Bool) {
    runtimeData.setProvider(id, healthCheckInFlight: isRunning)
  }

  private func setProxyProvider(_ id: ProxyProvider.ID, updateInFlight isRunning: Bool) {
    runtimeData.setProxyProvider(id, updateInFlight: isRunning)
  }

  private func setRuleProvider(_ id: RuleProvider.ID, updateInFlight isRunning: Bool) {
    runtimeData.setRuleProvider(id, updateInFlight: isRunning)
  }

  private func setConnection(_ id: ConnectionSnapshot.ID, closing isClosing: Bool) {
    runtimeData.setConnection(id, closing: isClosing)
  }

  private let bundledCoreInfo = BundledCoreInfo()

  private var subscriptionFetchOptions: SubscriptionFetchOptions {
    settings.subscriptionFetchSettings.fetchOptions(
      currentMixedPort: currentRuntimeMixedPort,
      compatibilityUserAgent: bundledCoreInfo.subscriptionCompatibilityUserAgent
    )
  }

  private func subscriptionFetchOptions(
    for profile: Profile,
    providerOptions: SubscriptionProviderOptions? = nil
  ) async throws -> SubscriptionFetchOptions {
    var options = (providerOptions ?? profile.subscriptionProviderOptions)
      .fetchOptions(from: subscriptionFetchOptions)
    if let endpointID = profile.upstreamEndpointID {
      let endpoint = try await outboundProxyEndpointStore.resolve(id: endpointID)
      guard endpoint.isReady else {
        throw OutboundProxyEndpointStoreError.passwordRequired
      }
      options.profileUpstreamEndpoint = endpoint
      options.retryOrder = [.profileUpstream]
    }
    return options
  }

  private func reloadActiveRuntimeConfigIfNeeded(for profileID: Profile.ID, logMessage: String) async throws {
    guard profileID == profileStore.activeProfileID, let apiClient else {
      return
    }
    if previewRuntimeActive {
      do {
        try await reloadPreviewRuntimeConfig(apiClient: apiClient, logMessage: logMessage)
      } catch {
        appendAppLog(level: "debug", message: "Preview runtime reload unavailable: \(UserFacingError.message(for: error))")
      }
      return
    }
    guard isCoreRunning else { return }
    let materialization: RuntimeConfigMaterializationResult
    if proxyRoutingMode == .tun {
      materialization = try await materializeTunRuntimeConfig(tunSettings)
    } else {
      materialization = try await materializeNonTunRuntimeConfig()
    }
    if try await restartForChangedProcessRoutes(materialization, reason: logMessage) { return }
    let runtimeConfig = materialization.runtimeConfigURL
    try await reloadRuntimeConfig(materialization, using: apiClient)
    appendAppLog(level: "info", message: "\(logMessage) \(runtimeConfig.path).")
    reloadRuntimeData()
  }

  private func subscriptionPreflightValidator(
    fixedUpstreamEndpoint: ResolvedOutboundProxyEndpoint? = nil
  ) -> any SubscriptionProfilePreflightValidating {
    MihomoSubscriptionProfilePreflightValidator(
      paths: paths,
      overrides: overrides,
      coreURLProvider: { [weak self] in
        guard let self else { throw AppError.missingBundledCore }
        return try bundledCoreURL()
      },
      runtimeSnippetsProvider: { [weak self] profileID in
        guard let self, let profileID else { return [] }
        await runtimeSnippetLibrary.waitForLoad()
        return runtimeSnippetLibrary.snippets(applyingTo: profileID)
      },
      runtimeEndpointOptionsProvider: { [weak self] profileID in
        if let fixedUpstreamEndpoint {
          var options = RuntimeConfigOptions.default
          options.upstreamProxyEndpoint = fixedUpstreamEndpoint
          return options
        }
        guard
          let self,
          let profileID,
          let profile = profileStore.profiles.first(where: { $0.id == profileID })
        else {
          return .default
        }
        return try await resolvedRuntimeConfigOptions(for: profile)
      }
    )
  }

  private func prepareProfileActivation() async throws -> ProfileActivationMode {
    guard !isVisualFixture else { return .stopped }
    profileActivationInterrupted = false
    if let lifecycleStopTask {
      try await checkStartCleanup(lifecycleStopTask.value, cause: nil)
    } else if let stopTask {
      try await checkStartCleanup(stopTask.value, cause: nil)
    }
    guard !profileActivationInterrupted, !lifecycleStopInFlight else { throw CancellationError() }

    let wasPreview = previewRuntimeActive
    if let previewTask {
      cancelPendingPreviewRuntimeStart()
      if case let .failure(error) = await previewTask.result, case AppError.coreStopFailed = error {
        throw error
      }
    }
    let hasLiveRuntime = isRunning || startTask != nil || startInFlight || tunHelperStopUnconfirmed
      || tunHelperPID != nil || runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive
    let mode = profileCleanupRetryMode ?? (hasLiveRuntime ? .running : (wasPreview || previewRuntimeActive ? .preview : .stopped))
    guard !profileActivationInterrupted else { throw CancellationError() }
    switch mode {
    case .stopped where profileCleanupRetryMode == nil:
      break
    case .running, .stopped:
      clearNetworkPolicyRestoreSnapshotForUserChange()
      beginLifecycleStop(restartAfterStop: nil, purpose: .profileChange)
      guard let lifecycleStopTask else { throw CancellationError() }
      let result = await lifecycleStopTask.value
      if !result.succeeded, !profileActivationInterrupted { profileCleanupRetryMode = mode }
      try checkStartCleanup(result, cause: nil)
    case .preview:
      let result = if profileCleanupRetryMode != nil, !previewRuntimeActive {
        await stopRuntimeCoordinated(.profileChange)
      } else {
        await leavePreviewRuntimeResult()
      }
      if !result.succeeded, !profileActivationInterrupted { profileCleanupRetryMode = mode }
      try checkStartCleanup(result, cause: nil)
    }
    profileCleanupRetryMode = nil
    guard !profileActivationInterrupted else { throw CancellationError() }
    return mode
  }

  private func startProfileRuntime(_ mode: ProfileActivationMode) async throws {
    guard !profileActivationInterrupted else { throw CancellationError() }
    do {
      switch mode {
      case .stopped:
        schedulePreviewRuntimeStartIfReady()
      case .running:
        try await launchStartTask().value
        guard isRunning else {
          try await cleanUpFailedStart()
          throw AppError.coreNotReady("Mihomo stopped during profile activation.")
        }
      case .preview:
        guard previewRuntimeRequested else { throw CancellationError() }
        let task = Task { try await self.startPreviewRuntime() }
        previewTask = task
        try await task.value
      }
      guard !profileActivationInterrupted else { throw CancellationError() }
    } catch {
      if let lifecycleStopTask {
        let result = await lifecycleStopTask.value
        if !result.succeeded, !profileActivationInterrupted { profileCleanupRetryMode = mode }
        try checkStartCleanup(result, cause: nil)
      }
      if case AppError.coreStopFailed = error {
        if !profileActivationInterrupted { profileCleanupRetryMode = mode }
        throw error
      }
      if profileActivationInterrupted { throw CancellationError() }
      throw error
    }
  }

  private func discardProfileRestartIntent() {
    profileActivationInterrupted = true
    deferredProfileLifecycleCommand?.cancel()
    deferredProfileLifecycleCommand = nil
    if profileCleanupRetryMode != nil || profileCoordinator.activatingProfileID != nil {
      profileCleanupRetryMode = .stopped
    }
  }

  private func deferDuringProfileActivation(_ command: @escaping @MainActor () -> Void) -> Bool {
    guard profileCoordinator.activatingProfileID != nil || launchRecoveryTask != nil
      || (profileInitializationTask != nil && profileStore.activeProfile == nil) else { return false }
    deferredProfileLifecycleCommand?.cancel()
    deferredProfileLifecycleCommand = Task { @MainActor in
      await waitForLaunchInitialization()
      await profileCoordinator.waitForProfileChanges()
      guard !Task.isCancelled else { return }
      deferredProfileLifecycleCommand = nil
      command()
    }
    return true
  }

  func start() {
    cancelLaunchConnection()
    guard !isVisualFixture, !deferDuringProfileActivation({ self.start() }) else { return }
    start(userInitiated: true)
  }

  private func startFromNetworkPolicy() {
    guard !deferDuringProfileActivation({ self.startFromNetworkPolicy() }) else { return }
    start(userInitiated: false)
  }

  private func start(userInitiated: Bool, onLaunch: Bool = false) {
    if userInitiated {
      clearNetworkPolicyRestoreSnapshotForUserChange()
    }
    if lifecycleStopInFlight
      || stopTask != nil
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || tunHelperStopUnconfirmed
      || tunHelperPID != nil
      || profileCleanupRetryMode != nil
    {
      pendingStartAfterStop = userInitiated
      if !lifecycleStopInFlight {
        beginLifecycleStop(restartAfterStop: userInitiated)
      }
      return
    }
    guard startTask == nil, !startInFlight else { return }
    if didHandleProcessLaunch, autoConnectOnLaunch { previewRuntimeRequested = true }
    launchConnectionFailure = nil
    if profileStore.activeProfile == nil {
      lastError = String(localized: "No active profile selected.")
      return
    }
    if (try? bundledCoreURL()) == nil {
      lastError = AppError.missingBundledCore.description
      return
    }
    if proxyRoutingMode == .tun, !tunHelperPreparationState.allowsStartAttempt {
      if tunHelperPreparationState.isFailure {
        lastError = tunHelperPreparationState.message
      } else {
        prepareTunHelperIfNeeded(force: false)
      }
      return
    }
    _ = launchStartTask(onLaunch: onLaunch)
  }

  private func launchStartTask(onLaunch: Bool = false) -> Task<Void, Error> {
    let pendingPreview = previewTask
    cancelPendingPreviewRuntimeStart()
    let taskID = UUID()
    startTaskID = taskID
    let task = Task { @MainActor [weak self] in
      _ = await pendingPreview?.result
      guard let self,
            startTaskID == taskID,
            !Task.isCancelled else { throw CancellationError() }
      try await performStart(taskID: taskID, onLaunch: onLaunch)
    }
    startTask = task
    return task
  }

  private func performStart(taskID: UUID, onLaunch: Bool) async throws {
    guard startTaskID == taskID else { throw CancellationError() }
    let profileID = profileStore.activeProfileID
    startValidationFailure = nil
    var completedSuccessfully = false
    startInFlight = true
    networkExtensionCoreCrashMessage = nil
    lastError = nil
    appNotice = nil
    defer {
      if startTaskID == taskID {
        startInFlight = false
        startTask = nil
        startTaskID = nil
        if completedSuccessfully {
          resumeDeferredSettingsAppliesAfterStart()
        }
      }
    }
    do {
      try await withTimeout(seconds: Self.startWallClockSeconds) { @Sendable [weak self] in
        guard let self else { return }
        try await runStartSequence(startRequestID: taskID, onLaunch: onLaunch)
      }
      completedSuccessfully = true
      profileCleanupRetryMode = nil
      profileCoordinator.confirmSelectionIfIdle()
    } catch is CancellationError {
      if !lifecycleStopInFlight {
        try await cleanUpFailedStart()
      }
      throw CancellationError()
    } catch AppStartupAbort.waitingForTunHelper {
      guard startTaskID == taskID, !lifecycleStopInFlight else { throw CancellationError() }
      try await cleanUpFailedStart()
      throw AppError.helperResponse(tunHelperPreparationState.message)
    } catch let error as OperationTimedOutError {
      guard startTaskID == taskID, !lifecycleStopInFlight else { throw CancellationError() }
      publishStartupDiagnostics(level: "error")
      let helperOwnedCore = helperMayHoldCoreOutput
      let cleanup = await stopRuntimeCoordinated()
      handleStopResult(cleanup)
      let diagnostics = await startFailureDiagnostics(helperOwnedCore: helperOwnedCore)
      lastError = "ClashMax could not start within \(Int(error.seconds))s.\(diagnostics.isEmpty ? "" : "\n\(diagnostics)")"
      try checkStartCleanup(cleanup, cause: lastError ?? error.localizedDescription)
      throw AppError.coreNotReady(lastError ?? error.localizedDescription)
    } catch {
      guard startTaskID == taskID, !lifecycleStopInFlight else { throw CancellationError() }
      publishStartupDiagnostics(level: "error")
      let helperOwnedCore = helperMayHoldCoreOutput
      let cleanup = await stopRuntimeCoordinated()
      handleStopResult(cleanup)
      let message = UserFacingError.message(for: error)
      if let profileID, let error = error as? AppError {
        switch error {
        case .configValidationFailed, .invalidProfileConfig:
          startValidationFailure = (profileID, message)
        default: break
        }
      }
      let diagnostics = await startFailureDiagnostics(
        helperOwnedCore: helperOwnedCore,
        includeCoreSummary: false
      )
      // Recovery steps and the core's own output (issue #33) go to the banner's
      // Details pane; the banner itself only shows three lines.
      publishLastError(
        diagnostics.isEmpty ? message : "\(message)\n\(diagnostics)",
        details: UserFacingError.details(for: error)
      )
      try checkStartCleanup(cleanup, cause: message)
      throw error
    }
  }

  private func cleanUpFailedStart() async throws {
    let cleanup = await stopRuntimeCoordinated()
    handleStopResult(cleanup)
    try checkStartCleanup(cleanup, cause: nil)
  }

  private func checkStartCleanup(_ result: RuntimeStopResult, cause: String?) throws {
    if let message = result.userFacingMessage {
      let failure = [cause, message].compactMap(\.self).joined(separator: "\n")
      throw AppError.coreStopFailed(failure)
    }
  }

  /// True while the privileged helper could be holding the core's stdout/stderr.
  /// Read *before* the failure stop, because stopping clears the TUN ownership
  /// flags this depends on.
  private var helperMayHoldCoreOutput: Bool {
    proxyRoutingMode == .tun
      || runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || tunHelperPID != nil
  }

  /// Everything the app knows about why a start failed, as one block appended to
  /// `lastError`.
  ///
  /// In TUN mode the core is launched by the helper, so `CoreProcessController`
  /// never sees it and `startupDiagnostics` is empty — which is why a failed TUN
  /// start used to surface nothing but "could not start within Ns" (discussion
  /// #25 — "永远只报超时"). The helper does capture the core's own stdout/stderr,
  /// so pull that buffer here instead of leaving the user with a bare timeout.
  /// Runs after the failure stop so the helper's `mihomo exited with code N`
  /// line is already in the buffer.
  private func startFailureDiagnostics(
    helperOwnedCore: Bool,
    includeCoreSummary: Bool = true
  ) async -> String {
    var sections: [String] = []
    if includeCoreSummary {
      let coreSummary = startupDiagnosticsSummary()
      if !coreSummary.isEmpty {
        sections.append(coreSummary)
      }
    }
    guard helperOwnedCore else { return sections.joined(separator: "\n") }
    let lines = await helperCoreOutputForStartFailure()
    guard !lines.isEmpty else { return sections.joined(separator: "\n") }
    helperLogs = lines
    let tail = Array(lines.suffix(Self.startFailureHelperLogLineLimit))
    for line in tail {
      appendAppLog(level: "error", message: "Helper core output: \(line)")
    }
    sections.append("Helper core output:\n\(tail.joined(separator: "\n"))")
    return sections.joined(separator: "\n")
  }

  private static let startFailureHelperLogLineLimit = 20

  /// Best-effort, bounded read of the helper's captured core output. A start has
  /// already failed here, so a helper that is itself unreachable must not add
  /// another stall or replace the real error.
  private func helperCoreOutputForStartFailure() async -> [String] {
    do {
      return try await withTimeout(seconds: 3) { @Sendable [helperClient] in
        try await helperClient.recentLogs()
      }
    } catch {
      return []
    }
  }

  private func resumeDeferredSettingsAppliesAfterStart() {
    if let reason = pendingRuntimeSettingsApplyReason {
      pendingRuntimeSettingsApplyReason = nil
      // A full runtime-settings apply reads the latest TUN settings as part of
      // its snapshot, so do not enqueue a second, duplicate TUN mutation.
      pendingTunSettingsApply = nil
      scheduleRunningRuntimeSettingsApply(reason: reason)
    } else if let settings = pendingTunSettingsApply {
      pendingTunSettingsApply = nil
      scheduleRunningTunSettingsApply(settings)
    }
  }

  private func checkStartRequest(_ requestID: UUID?) throws {
    try Task.checkCancellation()
    guard let requestID else { return }
    guard startTaskID == requestID, !lifecycleStopInFlight else {
      throw CancellationError()
    }
  }

  private func runStartSequence(startRequestID: UUID? = nil, onLaunch: Bool = false) async throws {
    cancelPendingPreviewRuntimeStart()
    if previewRuntimeActive {
      let previewStopResult = await leavePreviewRuntimeResult()
      if !previewStopResult.succeeded {
        throw AppError.coreStopFailed(previewStopResult.userFacingMessage ?? "Could not stop preview runtime.")
      }
    }
    try checkStartRequest(startRequestID)
    let profile = try requireActiveProfile()
    let routingMode = proxyRoutingMode
    let shouldUseTun = routingMode == .tun
    let shouldUseNetworkExtension = routingMode == .neProxy
    let networkExtensionSettings = networkExtensionRoutingSettings
    settings.syncExternalControllerSettings()
    let runtimeOwnerForStart: RuntimeOwner = shouldUseTun ? .tunnel : (shouldUseNetworkExtension ? .networkExtension : .user)
    var runtimeOverrides = overrides
    runtimeOverrides.tunEnabled = shouldUseTun
    runtimeOverrides.tunSettings = tunSettings
    let startSnapshot = AppliedRuntimeSettingsSnapshot(
      overrides: runtimeOverrides,
      proxyRoutingMode: routingMode,
      systemProxySettings: systemProxySettings,
      networkExtensionRoutingSettings: networkExtensionSettings,
      runtimeOwner: runtimeOwnerForStart,
      appliedAt: Date()
    )
    let runtimeConfigOptions = RuntimeConfigOptions(
      networkExtensionRoutingSettings: shouldUseNetworkExtension ? networkExtensionSettings : nil
    )
    systemProxyEnabled = false
    tunEnabled = false
    stopTunDiagnostics(clear: true)
    let materialization = try await generateRuntimeConfig(
      for: profile,
      overrides: startSnapshot.overrides,
      options: runtimeConfigOptions
    )
    let runtimeConfig = materialization.runtimeConfigURL
    let coreURL = try bundledCoreURL()
    appendAppLog(level: "info", message: "Runtime config path: \(runtimeConfig.path)")
    appendAppLog(level: "info", message: "Mihomo core path: \(coreURL.path)")
    let client = try runtimeClient(startSnapshot.overrides)
    apiClient = client
    try checkStartRequest(startRequestID)

    if shouldUseTun {
      let preparationState = onLaunch ? tunHelperPreparationState : await prepareTunHelperForStart()
      guard preparationState.isReady else {
        if preparationState.isFailure {
          throw AppError.helperResponse(preparationState.message)
        }
        throw AppStartupAbort.waitingForTunHelper
      }
      try checkStartRequest(startRequestID)
      tunLaunchInFlight = true
      tunStartAwaitingHelperReply = true
      let response: HelperClientResponse
      do {
        response = try await helperClient.startTunnel(
          coreURL: coreURL,
          configURL: runtimeConfig,
          workDirectory: paths.runtime,
          secret: startSnapshot.overrides.secret
        )
      } catch {
        tunStartAwaitingHelperReply = false
        throw error
      }
      tunStartAwaitingHelperReply = false
      try checkStartRequest(startRequestID)
      if !response.ok {
        throw AppError.helperResponse(response.userFacingMessage)
      }
      guard response.running else {
        throw AppError.helperResponse("Helper reported success but TUN is not running.")
      }
      tunHelperPID = response.pid > 0 ? response.pid : nil
      do {
        let version = try await tunnelReadinessProbe.waitUntilReady(api: startSnapshot.overrides.endpoint)
        appendAppLog(level: "info", message: "TUN Mihomo controller ready: \(startSnapshot.overrides.endpoint.host):\(startSnapshot.overrides.endpoint.port), version \(version)")
        if startSnapshot.overrides.tunSettings.systemDNSOverrideEnabled {
          try await applyTunSystemDNS(startSnapshot.overrides.tunSettings)
        } else {
          setTunSystemDNSState(.inactive)
        }
      } catch {
        _ = try? await restoreTunSystemDNS()
        _ = try? await stopTunnelHelperForCleanup()
        tunHelperPID = nil
        tunnelCoreRunning = false
        tunEnabled = false
        runtimeOwner = .stopped
        throw error
      }
      tunnelCoreRunning = true
      tunEnabled = true
      runtimeOwner = .tunnel
      tunLaunchInFlight = false
      activateRuntimeArtifacts(materialization, coreLaunched: true)
      refreshTunDiagnostics(includeExternal: true, runtimeOverrides: startSnapshot.overrides)
      scheduleTunDiagnosticsSettlePass(runtimeOverrides: startSnapshot.overrides)
      let coreStopResult = await coreController.stop()
      if let error = coreStopResult.error {
        throw error
      }
    } else {
      tunnelCoreRunning = false
      try await coreController.startUserMode(
        coreURL: coreURL,
        configURL: runtimeConfig,
        workDirectory: paths.runtime,
        api: startSnapshot.overrides.endpoint,
        proxyPort: startSnapshot.overrides.mixedPort
      )
      activateRuntimeArtifacts(materialization, coreLaunched: true)
      runtimeOwner = .user
      publishStartupDiagnostics()
    }
    try checkStartRequest(startRequestID)

    if shouldUseNetworkExtension {
      try await waitForMixedPortReadiness(port: startSnapshot.overrides.mixedPort)
      if networkExtensionSettings.dnsCaptureEnabled {
        try await proxyPortReadinessProbe.waitUntilOpen(
          host: NetworkExtensionRoutingSettings.defaultDNSListenHost,
          port: networkExtensionSettings.normalizedDNSListenPort,
          serviceName: "Mihomo DNS"
        )
      }
      appendAppLog(level: "info", message: "Starting NE transparent proxy; System Proxy off, TUN helper untouched.")
      for route in materialization.processRoutePlan.routes {
        try await proxyPortReadinessProbe.waitUntilReady(host: "127.0.0.1", port: route.port)
      }
      try await networkExtensionController.startTransparentProxy(
        configuration: .clashMax(overrides: startSnapshot.overrides, routingSettings: networkExtensionSettings,
                                 processRoutes: materialization.processRoutePlan.routes),
        allowSetup: !onLaunch
      )
      if networkExtensionSettings.systemDNSOverrideEnabled {
        try await applyNetworkExtensionSystemDNS(networkExtensionSettings)
      } else {
        setNetworkExtensionSystemDNSState(.inactive)
      }
      runtimeOwner = .networkExtension
      startNetworkExtensionDiagnosticsPolling()
      appendAppLog(level: "info", message: "NE transparent proxy requested: \(networkExtensionController.vpnStatus.displayName)")
    } else if routingMode == .systemProxy {
      try await applySystemProxySettings(startSnapshot)
      systemProxyEnabled = true
      try await activateSystemProxyGuardIfNeeded(startSnapshot)
    }
    try checkStartRequest(startRequestID)
    sessionStartedAt = Date()
    await refreshProfilePreviewAndWait()
    recordAppliedRuntimeSettingsSnapshot(startSnapshot)
    runtimeSettingsApplyState = .idle
    startStreams(client: client, logLevel: startSnapshot.overrides.logLevel)
    // Forced: whatever the card showed before this start was measured through a different path.
    refreshPublicIPInfo(force: true)
  }

  @discardableResult
  private func stopTunnelHelperForCleanup(verifyLateStart: Bool = false) async throws -> HelperClientResponse {
    var response = try await helperClient.stopTunnel()
    try validateStoppedTunnelHelperResponse(response)
    if verifyLateStart {
      // A cancelled XPC start may already be queued in the helper. Recheck for
      // a short bounded window and stop again if that late start becomes
      // visible after the first stop reply.
      for _ in 0..<3 {
        try await Task.sleep(nanoseconds: 200_000_000)
        let status = try await helperClient.status()
        guard status.ok else {
          throw AppError.helperResponse(status.userFacingMessage)
        }
        guard status.running else { continue }
        response = try await helperClient.stopTunnel()
        try validateStoppedTunnelHelperResponse(response)
      }
    }
    tunLaunchInFlight = false
    tunStartAwaitingHelperReply = false
    tunHelperStopUnconfirmed = false
    return response
  }

  private func validateStoppedTunnelHelperResponse(_ response: HelperClientResponse) throws {
    guard response.ok else {
      throw AppError.helperResponse(response.userFacingMessage)
    }
    guard !response.running else {
      throw AppError.helperResponse("Helper reported stop success but TUN is still running.")
    }
  }

  /// The SOCKS5 probe against the user-mode core's mixed-port, with the core's own explanation
  /// attached when it has one. The probe can only say "no SOCKS5 reply"; the core log says why
  /// (issue #33: `Start Mixed(http+socks) server error: ... address already in use`).
  private func waitForMixedPortReadiness(port: Int) async throws {
    let host = "127.0.0.1"
    do {
      try await proxyPortReadinessProbe.waitUntilReady(host: host, port: port)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Recorded in the controller's startup diagnostics, which the start-failure path republishes
      // to the app log and the settings-apply path reports through its own warning.
      throw coreController.explainMixedPortReadinessFailure(error, host: host, port: port)
    }
  }

  /// How long `stopRuntime` waits, after the helper confirms its Mihomo is gone, for the controller
  /// and mixed ports to actually stop accepting connections before a queued start may reuse them.
  /// Settable so tests can exercise the timeout branch without waiting it out.
  var helperPortReleaseWaitSeconds: TimeInterval = 3

  /// Issue #33, TUN -> NE Proxy. The helper's stop reply used to be the only gate between the root
  /// Mihomo going away and the user-mode Mihomo binding the same ports; anything the root process
  /// was still holding at that instant became `address already in use` for the new one. A port
  /// counts as released when nothing accepts on it *and* a fresh socket can bind it — the second
  /// half is the state the issue actually showed (lsof and connect both said "free", bind said
  /// "in use"). Bounded: a port that never frees is logged and left to the start-side preflight.
  private func waitForHelperPortsToRelease(ports: [Int], timeout: TimeInterval) async {
    let uniquePorts = Array(Set(ports)).sorted()
    guard !uniquePorts.isEmpty else { return }
    let host = "127.0.0.1"
    let started = Date()
    while true {
      var busy: [Int] = []
      for port in uniquePorts {
        let accepting = await proxyPortReadinessProbe.isAcceptingConnections(host: host, port: port)
        if accepting {
          busy.append(port)
          continue
        }
        let bindable = await proxyPortReadinessProbe.isPortBindable(host: host, port: port)
        if !bindable {
          busy.append(port)
        }
      }
      if busy.isEmpty {
        let waited = Date().timeIntervalSince(started)
        if waited > 0.25 {
          appendAppLog(level: "info", message: "TUN helper ports \(uniquePorts.map(String.init).joined(separator: ", ")) released after \(Int((waited * 1000).rounded()))ms.")
        }
        return
      }
      guard Date().timeIntervalSince(started) < timeout else {
        appendAppLog(
          level: "warn",
          message: "Port \(busy.map(String.init).joined(separator: ", ")) still accepts connections or refuses a bind \(Int((timeout * 1000).rounded()))ms after the TUN helper reported Mihomo stopped; a following start may find it busy."
        )
        return
      }
      await Self.sleepIgnoringCancellation(nanoseconds: 100_000_000)
    }
  }

  private nonisolated static func sleepIgnoringCancellation(nanoseconds: UInt64) async {
    let sleeper = Task.detached {
      try? await Task.sleep(nanoseconds: nanoseconds)
    }
    await sleeper.value
  }

  func stop() {
    cancelLaunchConnection()
    guard !isVisualFixture else { return }
    discardProfileRestartIntent()
    clearNetworkPolicyRestoreSnapshotForUserChange()
    pendingStartAfterStop = nil
    guard !lifecycleStopInFlight else { return }
    beginLifecycleStop(restartAfterStop: nil)
  }

  func restart() {
    cancelLaunchConnection()
    guard !isVisualFixture else { return }
    restart(preserveNetworkPolicyRestoreSnapshot: false)
  }

  private func restart(preserveNetworkPolicyRestoreSnapshot: Bool) {
    guard !deferDuringProfileActivation({ self.restart(preserveNetworkPolicyRestoreSnapshot: preserveNetworkPolicyRestoreSnapshot) }) else { return }
    if !preserveNetworkPolicyRestoreSnapshot {
      clearNetworkPolicyRestoreSnapshotForUserChange()
    }
    let userInitiatedStart = !preserveNetworkPolicyRestoreSnapshot
    pendingStartAfterStop = userInitiatedStart
    guard !lifecycleStopInFlight else { return }
    beginLifecycleStop(restartAfterStop: userInitiatedStart)
  }

  private func beginLifecycleStop(restartAfterStop: Bool?, purpose: RuntimeStopPurpose = .userInitiated) {
    pendingStartAfterStop = restartAfterStop
    guard !lifecycleStopInFlight else { return }
    lifecycleStopInFlight = true
    let activeStartTask = startTask
    activeStartTask?.cancel()
    cancelLifecycleMutationsForStopRequest()
    startTask = nil
    startTaskID = nil
    startInFlight = false
    let activePreviewTask = previewTask
    cancelPendingPreviewRuntimeStart()

    lifecycleStopTask = Task { @MainActor [weak self] in
      guard let self else { return .success }
      // Wait for a cancelled start to finish its own cleanup before issuing a
      // second stop. Mutating helper XPC requests retain their reply briefly,
      // so this also orders Stop after an already-delivered TUN start.
      _ = await activeStartTask?.result
      _ = await activePreviewTask?.result
      await launchRecoveryTask?.value
      let result = await stopRuntimeCoordinated(purpose)
      handleStopResult(result)
      lifecycleStopInFlight = false
      lifecycleStopTask = nil
      guard result.succeeded else {
        pendingStartAfterStop = nil
        return result
      }
      guard let queuedStart = pendingStartAfterStop else { return result }
      pendingStartAfterStop = nil
      start(userInitiated: queuedStart)
      return result
    }
  }

  private func cancelLifecycleMutationsForStopRequest() {
    runtimeSettingsApplyTask?.cancel()
    tunSettingsApplyTask?.cancel()
    tunDNSRepairTask?.cancel()
    tunRoutingRepairTask?.cancel()
  }

  private func cancelTunRoutingRepairForSupersedingSettings() {
    guard let task = tunRoutingRepairTask else { return }
    tunRoutingRepairToken = nil
    task.cancel()
  }

  func setProxyRoutingMode(
    _ mode: ProxyRoutingMode,
    preserveNetworkPolicyRestoreSnapshotOnRestart: Bool = false
  ) {
    if !preserveNetworkPolicyRestoreSnapshotOnRestart { cancelLaunchConnection() }
    guard proxyRoutingMode != mode else { return }
    appNotice = nil
    let shouldRestart = isRunning || startTask != nil || startInFlight
    if mode != .systemProxy, systemProxyEnabled {
      stopSystemProxyGuard()
      Task { @MainActor [weak self] in
        await self?.leaveSystemProxyThenApplyRoutingMode(
          mode,
          shouldRestart: shouldRestart,
          preserveNetworkPolicyRestoreSnapshotOnRestart: preserveNetworkPolicyRestoreSnapshotOnRestart
        )
      }
      return
    }
    applyProxyRoutingModeTransition(
      to: mode,
      shouldRestart: shouldRestart,
      preserveNetworkPolicyRestoreSnapshotOnRestart: preserveNetworkPolicyRestoreSnapshotOnRestart
    )
  }

  /// Serializes System Proxy teardown ahead of the runtime transition: the mode is only switched,
  /// and the runtime only started or restarted, once restoration SUCCEEDS. If it fails the app stays
  /// in System Proxy — otherwise (issue #19) TUN can come up while macOS still points HTTP/HTTPS at
  /// a dead ClashMax port and apps time out. Returns whether the mode was switched.
  @discardableResult
  private func leaveSystemProxyThenApplyRoutingMode(
    _ mode: ProxyRoutingMode,
    shouldRestart: Bool,
    preserveNetworkPolicyRestoreSnapshotOnRestart: Bool
  ) async -> Bool {
    do {
      _ = try await restoreSystemProxyState(disableWhenNoSnapshot: true)
    } catch {
      // Restore failed: macOS may still route through a ClashMax local port.
      // Do NOT switch modes or start/restart the runtime — that would bring
      // TUN/core up behind a dead System Proxy (issue #19). Stay in the
      // current System Proxy state (re-arm its guard) and surface the failure.
      try? await activateSystemProxyGuardIfNeeded()
      let detail = UserFacingError.message(for: error)
      lastError = detail
      appNotice = AppNotice(
        message: String(
          format: String(localized: "Could not turn off the System Proxy: %@. It stayed on, so your network still routes through ClashMax. Try again, or disable it in System Settings."),
          detail
        ),
        tone: .info
      )
      return false
    }
    systemProxyEnabled = false
    applyProxyRoutingModeTransition(
      to: mode,
      shouldRestart: shouldRestart,
      preserveNetworkPolicyRestoreSnapshotOnRestart: preserveNetworkPolicyRestoreSnapshotOnRestart
    )
    return true
  }

  /// Applies the published mode change and any TUN/helper/core (re)start the new
  /// routing mode requires. When leaving an enabled System Proxy this runs only
  /// after `restoreSystemProxyState` has resolved, so runtime startup is
  /// serialized behind System Proxy cleanup (issue #19).
  private func applyProxyRoutingModeTransition(
    to mode: ProxyRoutingMode,
    shouldRestart: Bool,
    preserveNetworkPolicyRestoreSnapshotOnRestart: Bool
  ) {
    launchConnectionFailure = nil
    proxyRoutingMode = mode
    if mode == .tun {
      resumeInitialTunHelperPromptDeferralForExplicitAction()
      presentTunHelperSetupForExplicitTunSelection()
      if tunHelperPreparationState.allowsStartAttempt, !shouldRestart {
        lastError = nil
      } else {
        prepareTunHelperIfNeeded(
          force: true,
          restartWhenReady: shouldRestart,
          preserveNetworkPolicyRestoreSnapshotOnRestart: preserveNetworkPolicyRestoreSnapshotOnRestart
        )
      }
    } else {
      cancelTunHelperPreparation(resetState: true)
    }
    if mode != .tun, shouldRestart {
      restart(preserveNetworkPolicyRestoreSnapshot: preserveNetworkPolicyRestoreSnapshotOnRestart)
    }
  }

  func setMixedPort(_ port: Int) {
    updateRuntimeOverridesForAutoApply(reason: "Mixed Port updated") { overrides in
      overrides.mixedPort = port
    }
  }

  func setAllowLAN(_ enabled: Bool) {
    updateRuntimeOverridesForAutoApply(reason: "Allow LAN updated") { overrides in
      overrides.allowLan = enabled
    }
  }

  func setDNSOverrideEnabled(_ enabled: Bool) {
    updateRuntimeOverridesForAutoApply(reason: "DNS override updated") { overrides in
      overrides.dnsEnabled = enabled
    }
  }

  func setLogLevel(_ level: String) {
    updateRuntimeOverridesForAutoApply(reason: "Log Level updated") { overrides in
      overrides.logLevel = level
    }
  }

  /// Persists the geo database settings and applies them through the ordinary running-settings path
  /// (roadmap B5). Validation runs first because a bad `geox-url` produces a config the core rejects
  /// on reload, and a rejected reload is a worse outcome than a refused Save.
  @discardableResult
  func updateGeoDatabaseSettings(_ newSettings: GeoDatabaseSettings) -> Bool {
    if let validationError = newSettings.validationError {
      lastError = validationError
      return false
    }
    guard newSettings != geoDatabaseSettings else { return true }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    geoDatabaseSettings = newSettings
    // `geodata-mode` changes which GeoIP file name is live, so the inventory has to be re-read
    // against the new names rather than kept from the old ones.
    refreshGeoDatabaseInventory()
    scheduleRunningRuntimeSettingsApply(reason: "Geo database settings updated")
    return true
  }

  /// Persists the delay-test settings, re-applying the runtime config when `unifiedDelay` changed.
  ///
  /// `unifiedDelay` is not a client-side toggle in `.mihomoURL` mode: it is generated into the
  /// runtime YAML as `unified-delay` and the **core** acts on it. Writing it to defaults without
  /// re-applying left the running core measuring on the old value while Settings showed the new
  /// one, so it goes through the ordinary running-settings path like every other generated key.
  /// The other two fields are read by ClashMax at probe time and need no reload.
  func updateDelayTestSettings(_ newSettings: DelayTestSettings) {
    guard newSettings != delayTestSettings else { return }
    let unifiedDelayChanged = newSettings.unifiedDelay != delayTestSettings.unifiedDelay
    if unifiedDelayChanged {
      seedAppliedRuntimeSettingsSnapshotIfNeeded()
    }
    delayTestSettings = newSettings
    guard unifiedDelayChanged else { return }
    scheduleRunningRuntimeSettingsApply(reason: "Unified delay updated")
  }

  @discardableResult
  func updateExternalControllerSettings(_ newSettings: ExternalControllerSettings) -> Bool {
    if let validationError = newSettings.validationError {
      lastError = validationError
      return false
    }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    externalControllerSettings = newSettings
    scheduleRunningRuntimeSettingsApply(reason: "Controller settings updated")
    return true
  }

  private func updateRuntimeOverridesForAutoApply(
    reason: String,
    update: (inout RuntimeOverrides) -> Void
  ) {
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    var updated = overrides
    update(&updated)
    guard updated != overrides else { return }
    overrides = updated
    scheduleRunningRuntimeSettingsApply(reason: reason)
  }

  private func scheduleRunningRuntimeSettingsApply(reason: String) {
    if startInFlight || startTask != nil {
      pendingRuntimeSettingsApplyReason = reason
      runtimeSettingsApplyState = .pending
      return
    }
    guard !lifecycleStopInFlight, stopTask == nil else {
      runtimeSettingsApplyState = .idle
      pendingRuntimeSettingsApplyReason = nil
      return
    }
    guard canApplyRuntimeSettingsToCurrentRuntime else {
      runtimeSettingsApplyState = .idle
      pendingRuntimeSettingsApplyReason = nil
      return
    }
    pendingRuntimeSettingsApplyReason = reason
    runtimeSettingsApplyState = .pending
    guard runtimeSettingsApplyTask == nil else { return }
    cancelTunRoutingRepairForSupersedingSettings()
    let token = UUID()
    runtimeSettingsApplyToken = token
    runtimeSettingsApplyTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.runtimeSettingsApplyToken == token {
          self.runtimeSettingsApplyTask = nil
          self.runtimeSettingsApplyToken = nil
        }
      }
      while runtimeSettingsApplyToken == token, !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: 50_000_000)
        } catch {
          return
        }
        guard runtimeSettingsApplyToken == token, !Task.isCancelled else { return }
        guard let reason = pendingRuntimeSettingsApplyReason else { return }
        pendingRuntimeSettingsApplyReason = nil
        runtimeSettingsApplyState = .applying
        do {
          try await applyRunningRuntimeSettings(reason: reason)
          guard runtimeSettingsApplyToken == token, !Task.isCancelled else { return }
          if pendingRuntimeSettingsApplyReason == nil {
            runtimeSettingsApplyState = .idle
            lastError = nil
            return
          } else {
            runtimeSettingsApplyState = .pending
          }
        } catch is CancellationError {
          return
        } catch let RuntimeSettingsApplyFailure.followUpFailed(message) {
          guard self.runtimeSettingsApplyToken == token else { return }
          if self.pendingRuntimeSettingsApplyReason != nil {
            self.runtimeSettingsApplyState = .pending
            continue
          }
          self.runtimeSettingsApplyState = .appliedWithFollowUpFailure(message)
          self.lastError = String(
            format: String(localized: "Runtime settings applied, but proxy readiness or system proxy setup failed: %@"),
            message
          )
          return
        } catch {
          guard runtimeSettingsApplyToken == token else { return }
          let message = UserFacingError.message(for: error)
          if tunHelperStopUnconfirmed {
            runtimeSettingsApplyTask = nil
            runtimeSettingsApplyToken = nil
            pendingRuntimeSettingsApplyReason = nil
            let stopResult = await stopRuntimeCoordinated(.safetyShutdown)
            handleStopResult(stopResult)
            runtimeSettingsApplyState = .failed(message)
            lastError = stopResult.succeeded
              ? "Runtime settings could not be applied after a TUN helper restart, so ClashMax stopped TUN safely: \(message)"
              : "Runtime settings could not be applied and TUN cleanup also failed: \(message)"
            return
          }
          if pendingRuntimeSettingsApplyReason != nil {
            runtimeSettingsApplyState = .pending
            continue
          }
          runtimeSettingsApplyState = .failed(message)
          lastError = String(
            format: String(localized: "Runtime settings saved but could not be applied: %@"),
            message
          )
          return
        }
      }
    }
  }

  private func applyRunningRuntimeSettings(reason: String) async throws {
    let target = makeRuntimeSettingsSnapshot()
    switch target.runtimeOwner {
    case .tunnel:
      try await applyRunningTunSettings(
        target.overrides.tunSettings,
        runtimeOverrides: target.overrides,
        reason: reason
      )
      recordAppliedRuntimeSettingsSnapshot(target)
    case .networkExtension:
      if networkExtensionRuntimeRestartRequired(for: target) {
        try await restartRuntimeForSettingsApply(reason: reason)
      } else {
        try await applyRunningNonTunRuntimeSettings(target, reason: reason)
      }
    case .user:
      try await applyRunningNonTunRuntimeSettings(target, reason: reason)
    case .preview, .stopped:
      return
    }
  }

  private func networkExtensionRuntimeRestartRequired(for target: AppliedRuntimeSettingsSnapshot) -> Bool {
    guard target.proxyRoutingMode == .neProxy || target.runtimeOwner == .networkExtension else {
      return false
    }
    guard let applied = settings.appliedRuntimeSettingsSnapshot else {
      return false
    }
    return applied.overrides.mixedPort != target.overrides.mixedPort
      || applied.overrides.endpoint != target.overrides.endpoint
  }

  private func applyRunningNonTunRuntimeSettings(
    _ target: AppliedRuntimeSettingsSnapshot,
    reason: String
  ) async throws {
    guard let currentClient = apiClient else {
      throw AppError.helperResponse(proxyRuntimeActionMessage)
    }
    let previouslyAppliedEndpoint = settings.appliedRuntimeSettingsSnapshot?.overrides.endpoint
    let materialization = try await materializeNonTunRuntimeConfig(target)
    if try await restartForChangedProcessRoutes(materialization, reason: reason) { return }
    let runtimeConfig = materialization.runtimeConfigURL
    try await reloadRuntimeConfig(materialization, using: currentClient)
    recordAppliedRuntimeSettingsSnapshot(target)
    appendAppLog(level: "info", message: "\(reason): Mihomo reloaded \(runtimeConfig.path).")

    let clientForRuntime: any MihomoAPIControlling
    if let appliedEndpoint = previouslyAppliedEndpoint,
       appliedEndpoint != target.overrides.endpoint
    {
      clientForRuntime = try MihomoAPIClient(baseURL: target.overrides.endpoint.baseURL, secret: target.overrides.secret)
    } else {
      clientForRuntime = currentClient
    }
    apiClient = clientForRuntime

    do {
      try await waitForMixedPortReadiness(port: target.overrides.mixedPort)

      if target.proxyRoutingMode == .systemProxy || systemProxyEnabled {
        try await applySystemProxySettings(target)
        systemProxyEnabled = true
        try await activateSystemProxyGuardIfNeeded(target)
      }

      if target.runtimeOwner == .networkExtension,
         target.networkExtensionRoutingSettings.dnsCaptureEnabled
      {
        try await proxyPortReadinessProbe.waitUntilOpen(
          host: NetworkExtensionRoutingSettings.defaultDNSListenHost,
          port: target.networkExtensionRoutingSettings.normalizedDNSListenPort,
          serviceName: "Mihomo DNS"
        )
      }
    } catch {
      let message = UserFacingError.message(for: error)
      appendAppLog(level: "warn", message: "\(reason): post-reload setup failed: \(message)")
      throw RuntimeSettingsApplyFailure.followUpFailed(message)
    }

    startStreams(client: clientForRuntime, logLevel: target.overrides.logLevel)
  }

  private func restartForChangedProcessRoutes(_ materialization: RuntimeConfigMaterializationResult, reason: String) async throws -> Bool {
    guard runtimeOwner == .networkExtension,
          materialization.processRoutePlan.routes != (activeRuntimeConfigMaterialization?.processRoutePlan.routes ?? []) else { return false }
    // providerConfiguration is read at tunnel start. Never reload new listener identities under
    // a running provider that is still sending flows according to the previous table.
    try await restartRuntimeForSettingsApply(reason: reason)
    return true
  }

  private func restartRuntimeForSettingsApply(reason: String) async throws {
    appendAppLog(level: "info", message: "\(reason): restarting runtime to apply the new NE endpoints.")
    let stopResult = await stopRuntimeCoordinated(.settingsApplyRestart)
    handleStopResult(stopResult)
    guard stopResult.succeeded else {
      throw AppError.coreStopFailed(stopResult.userFacingMessage ?? "Could not stop runtime before applying settings.")
    }
    try Task.checkCancellation()
    guard !lifecycleStopInFlight else { throw CancellationError() }
    startInFlight = true
    defer { startInFlight = false }
    do {
      try await withTimeout(seconds: Self.startWallClockSeconds) { @Sendable [weak self] in
        guard let self else { return }
        try await runStartSequence()
      }
    } catch {
      if !lifecycleStopInFlight, stopTask == nil {
        await handleStopResult(stopRuntimeCoordinated(.settingsApplyRestart))
      }
      throw error
    }
  }

  func setMode(_ mode: RunMode) {
    guard overrides.mode != mode else { return }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    overrides.mode = mode
    modeUpdateTask?.cancel()
    modeUpdateTask = nil
    modeUpdateToken = nil
    guard isRunning else { return }
    guard let apiClient else {
      lastError = proxyRuntimeActionMessage
      return
    }
    let token = UUID()
    modeUpdateToken = token
    modeUpdateTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if modeUpdateToken == token {
          modeUpdateTask = nil
          modeUpdateToken = nil
        }
      }
      do {
        try await apiClient.updateMode(mode)
        guard modeUpdateToken == token, !Task.isCancelled else { return }
        recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot())
      } catch is CancellationError {
        return
      } catch {
        guard modeUpdateToken == token else { return }
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func setIPv6Enabled(_ enabled: Bool) {
    guard ipv6Enabled != enabled else { return }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    settings.ipv6Enabled = enabled

    guard isRunning else { return }
    ipv6UpdateTask?.cancel()
    ipv6UpdateTask = nil
    ipv6UpdateToken = nil
    if proxyRoutingMode == .tun {
      scheduleRunningTunSettingsApply(tunSettings)
      return
    }
    guard let apiClient else {
      lastError = proxyRuntimeActionMessage
      return
    }
    let token = UUID()
    ipv6UpdateToken = token
    ipv6UpdateTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if ipv6UpdateToken == token {
          ipv6UpdateTask = nil
          ipv6UpdateToken = nil
        }
      }
      do {
        try await applyRunningIPv6Setting(enabled, apiClient: apiClient)
        guard ipv6UpdateToken == token, !Task.isCancelled else { return }
        recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot())
      } catch is CancellationError {
        return
      } catch {
        guard ipv6UpdateToken == token else { return }
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  private func applyRunningIPv6Setting(_ enabled: Bool, apiClient: any MihomoAPIControlling) async throws {
    guard runningIPv6UpdateRequiresConfigReload else {
      try await apiClient.updateIPv6(enabled)
      return
    }
    let materialization = try await materializeNonTunRuntimeConfig()
    if try await restartForChangedProcessRoutes(materialization, reason: "IPv6 settings") { return }
    let runtimeConfig = materialization.runtimeConfigURL
    try await reloadRuntimeConfig(materialization, using: apiClient)
    reloadRuntimeData()
    appendAppLog(level: "info", message: "IPv6 setting updated: Mihomo reloaded \(runtimeConfig.path).")
  }

  private var runningIPv6UpdateRequiresConfigReload: Bool {
    if overrides.dnsEnabled == true {
      return true
    }
    let isNetworkExtensionRuntime = proxyRoutingMode == .neProxy
      || runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
    guard isNetworkExtensionRuntime else { return false }
    return networkExtensionRoutingSettings.dnsCaptureEnabled || networkExtensionRoutingSettings.dnsFakeIPEnabled
  }

  private func materializeNonTunRuntimeConfig(
    _ snapshot: AppliedRuntimeSettingsSnapshot? = nil
  ) async throws -> RuntimeConfigMaterializationResult {
    let profile = try requireActiveProfile()
    var runtimeOverrides = snapshot?.overrides ?? overrides
    runtimeOverrides.tunEnabled = false
    let isNetworkExtensionRuntime = snapshot?.runtimeOwner == .networkExtension
      || snapshot?.proxyRoutingMode == .neProxy
      || proxyRoutingMode == .neProxy
      || runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
    let options = RuntimeConfigOptions(
      networkExtensionRoutingSettings: isNetworkExtensionRuntime
        ? (snapshot?.networkExtensionRoutingSettings ?? networkExtensionRoutingSettings)
        : nil,
      existingNEProcessRoutes: activeRuntimeConfigMaterialization?.processRoutePlan.routes ?? []
    )
    return try await generateRuntimeConfig(
      for: profile,
      overrides: runtimeOverrides,
      options: options
    )
  }

  private func makePreviewRuntimeOverrides(secret: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) -> RuntimeOverrides {
    var previewOverrides = overrides
    previewOverrides.mixedPort = Self.previewRuntimeMixedPort
    previewOverrides.externalControllerHost = "127.0.0.1"
    previewOverrides.externalControllerPort = Self.previewRuntimeControllerPort
    previewOverrides.secret = secret
    previewOverrides.allowLan = false
    previewOverrides.mode = .direct
    previewOverrides.tunEnabled = false
    previewOverrides.externalControllerCORS = ExternalControllerCORSSettings(
      enabled: false,
      allowPrivateNetwork: false,
      allowedOrigins: []
    )
    return previewOverrides
  }

  private func materializePreviewRuntimeConfig(
    for profile: Profile,
    overrides previewOverrides: RuntimeOverrides
  ) async throws -> RuntimeConfigMaterializationResult {
    try await generateRuntimeConfig(
      for: profile,
      overrides: previewOverrides
    )
  }

  private func reloadPreviewRuntimeConfig(
    apiClient: any MihomoAPIControlling,
    logMessage: String
  ) async throws {
    let profile = try requireActiveProfile()
    guard let previewOverrides = previewRuntimeOverrides else {
      appendAppLog(level: "debug", message: "\(logMessage) preview runtime reload skipped because preview settings are unavailable.")
      return
    }
    let materialization = try await materializePreviewRuntimeConfig(
      for: profile,
      overrides: previewOverrides
    )
    let runtimeConfig = materialization.runtimeConfigURL
    try await reloadRuntimeConfig(materialization, using: apiClient)
    appendAppLog(level: "debug", message: "\(logMessage) preview runtime reloaded \(runtimeConfig.path).")
    reloadRuntimeData()
  }

  func requestMode(_ mode: RunMode) {
    guard !isVisualFixture else { return }
    pendingModeTask?.cancel()
    pendingModeTask = nil
    guard overrides.mode != mode else { return }
    pendingModeTask = Task { @MainActor [weak self] in
      await Task.yield()
      guard let self, !Task.isCancelled else { return }
      setMode(mode)
      pendingModeTask = nil
    }
  }

  func requestProxyRoutingMode(_ mode: ProxyRoutingMode) {
    guard !isVisualFixture else { return }
    clearNetworkPolicyRestoreSnapshotForUserChange()
    pendingRoutingModeTask?.cancel()
    pendingRoutingModeTask = nil
    guard proxyRoutingMode != mode else { return }
    pendingRoutingModeTask = Task { @MainActor [weak self] in
      await Task.yield()
      guard let self, !Task.isCancelled else { return }
      setProxyRoutingMode(mode)
      pendingRoutingModeTask = nil
    }
  }

  func refreshCurrentNetworkPolicyState() {
    networkPolicy.refreshCurrentNetworkPolicyState()
  }

  /// Runs the recovery action the Network Policies panel is currently offering.
  func resolveCurrentNetworkSSIDAvailability() {
    networkPolicy.resolveCurrentNetworkSSIDAvailability()
  }

  func applyMatchingNetworkPolicyForCurrentNetwork() {
    cancelLaunchConnection()
    networkPolicy.applyMatchingNetworkPolicyForCurrentNetwork()
  }

  func handleNetworkEnvironmentMayHaveChanged(reason: String) {
    networkPolicy.handleNetworkEnvironmentMayHaveChanged(reason: reason)
  }

  func startNetworkEnvironmentMonitoring() {
    guard !isVisualFixture else { return }
    networkPolicy.startNetworkEnvironmentMonitoring()
  }

  func stopNetworkEnvironmentMonitoring() {
    networkPolicy.stopNetworkEnvironmentMonitoring()
  }

  func applyNetworkPolicy(_ rule: NetworkPolicyRule) {
    cancelLaunchConnection()
    networkPolicy.applyNetworkPolicy(rule)
  }

  /// Applies the current network's policy and returns the outcome, awaited (roadmap B3).
  func applyMatchingNetworkPolicyForCurrentNetworkAndWait() async -> NetworkPolicyApplyOutcome {
    cancelLaunchConnection()
    return await networkPolicy.applyMatchingNetworkPolicyForCurrentNetworkAndWait()
  }

  private func clearNetworkPolicyRestoreSnapshotForUserChange() {
    cancelLaunchConnection()
    networkPolicy.clearNetworkPolicyRestoreSnapshotForUserChange()
  }

  private func waitForRuntimeStartAttempt() async {
    await deferredProfileLifecycleCommand?.value
    _ = await startTask?.result
  }

  func handleProcessLaunch(event: NSAppleEventDescriptor?, warmupAllowed: Bool = AppLaunchWarmupPolicy.shouldRunForCurrentProcess) {
    guard warmupAllowed, !isVisualFixture, !didHandleProcessLaunch else { return }
    didHandleProcessLaunch = true
    if LaunchAtLoginRepairLaunchGate.shouldRun {
      repairLaunchAtLoginRegistrationOnLaunch()
    }
    if AppLaunchSource.isCommandLaunch(event) { launchSuperseded = true }
    if autoConnectOnLaunch || launchSuperseded {
      networkPolicy.beginLaunchDecision()
    }
    startNetworkEnvironmentMonitoring()
    if launchSuperseded {
      _ = networkPolicy.matchingLaunchRule()
      networkPolicy.finishLaunchDecision()
      return
    }
    guard autoConnectOnLaunch else {
      warmTunHelperRegistrationOnLaunch()
      warmPreviewRuntimeOnLaunch()
      return
    }

    launchConnectionTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        launchConnectionTask = nil
        networkPolicy.finishLaunchDecision()
        if !Task.isCancelled, launchConnectionFailure == nil { warmPreviewRuntimeOnLaunch() }
      }
      await waitForLaunchInitialization()
      guard !Task.isCancelled else { return }
      let rule = networkPolicy.matchingLaunchRule()
      if let launchRecoveryError {
        launchConnectionFailure = launchRecoveryError
        return
      }
      guard canConnectOnLaunch else { return }
      let failure: String?
      if let rule {
        let outcome = await networkPolicy.applyLaunchRule(rule) { [self] rule in
          // No interactive mode transition or helper installation during a launch.
          if proxyRoutingMode != rule.proxyRoutingMode { proxyRoutingMode = rule.proxyRoutingMode }
          return rule.autoStartRuntime ? await connectOnLaunch() : nil
        }
        if case let .failed(message) = outcome { failure = message } else { failure = nil }
      } else {
        failure = await connectOnLaunch()
      }
      guard !Task.isCancelled else { return }
      if let failure {
        launchConnectionFailure = failure
        if lastError != failure { lastError = failure }
      }
    }
  }

  private var canConnectOnLaunch: Bool {
    !Task.isCancelled && !hasRuntimeToStop && startTask == nil && !startInFlight
      && stopTask == nil && lifecycleStopTask == nil && pendingStartAfterStop == nil
      && tunHelperPID == nil && profileCleanupRetryMode == nil && profileCoordinator.activatingProfileID == nil
      && !systemProxy.needsTerminationCleanup && !systemProxyController.hasManagedSystemDNSState
      && (runtimeOwner == .stopped || runtimeOwner == .preview)
  }

  private func connectOnLaunch() async -> String? {
    if let blocker = intentStartBlocker { return blocker }
    let mode = proxyRoutingMode
    switch mode {
    case .systemProxy:
      break
    case .tun:
      await tunHelperPreparationTask?.value
      guard canConnectOnLaunch else { return nil }
      if let guidance = intentTunHelperStage.guidanceMessage {
        deferInitialTunHelperPromptDuringSilentStart()
        return guidance
      }
      if let failure = await probeAuthorizedTunHelper(requireStopped: true) { return failure }
    case .neProxy:
      if let failure = await networkExtensionController.automaticStartBlocker() { return failure }
    }
    guard canConnectOnLaunch, proxyRoutingMode == mode else { return nil }
    start(userInitiated: false, onLaunch: true)
    _ = await startTask?.result
    return isRunning ? nil : lastError ?? String(localized: "ClashMax did not start.")
  }

  func waitForLaunchInitialization() async {
    if let profileInitializationTask {
      await profileInitializationTask.value
    } else {
      await profileStore.waitForManifestLoad()
    }
    await launchRecoveryTask?.value
  }

  func cancelLaunchConnection() {
    launchSuperseded = true
    guard let launchConnectionTask, !launchConnectionTask.isCancelled else { return }
    launchConnectionTask.cancel()
    self.launchConnectionTask = nil
    _ = networkPolicy.matchingLaunchRule()
    networkPolicy.finishLaunchDecision()
  }

  func registerHelper() {
    guard !isVisualFixture else { return }
    prepareTunHelperIfNeeded(force: true)
  }

  func warmTunHelperRegistrationOnLaunch() {
    guard !isVisualFixture, !autoConnectOnLaunch else { return }
    guard !didWarmTunHelperRegistrationOnLaunch else { return }
    let serviceStatus = helperClient.serviceStatus
    if shouldDeferInitialTunHelperPromptDuringSilentStart(serviceStatus) {
      didWarmTunHelperRegistrationOnLaunch = true
      deferInitialTunHelperPromptDuringSilentStart()
      return
    }
    if shouldPresentInitialTunHelperPromptBeforeWarmup(serviceStatus) {
      didWarmTunHelperRegistrationOnLaunch = true
      presentInitialTunHelperPrompt(for: serviceStatus)
      return
    }
    didWarmTunHelperRegistrationOnLaunch = true
    guard canWarmTunHelperRegistrationOnLaunch(serviceStatus) else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      let state = await helperClient.warmRegistration()
      await updateTunHelperStatusDetail()
      switch state {
      case .registered, .ready:
        if tunHelperPreparationState == .idle || tunHelperPreparationState == .checking {
          applyTunHelperPreparationState(state)
        }
      case .requiresApproval:
        if proxyRoutingMode == .tun {
          applyTunHelperPreparationState(state)
        }
      case .idle, .checking, .notBootstrapped, .failed:
        if proxyRoutingMode == .tun {
          applyTunHelperPreparationState(state)
        }
      }
    }
  }

  func evaluateInitialTunHelperPromptOnLaunch() {
    guard !isVisualFixture, !autoConnectOnLaunch else { return }
    guard !settings.initialTunHelperPromptHandled else {
      initialTunHelperPrompt = nil
      return
    }
    let serviceStatus = helperClient.serviceStatus
    if shouldDeferInitialTunHelperPromptDuringSilentStart(serviceStatus) {
      deferInitialTunHelperPromptDuringSilentStart()
      return
    }
    presentInitialTunHelperPrompt(for: serviceStatus)
  }

  func resumeDeferredInitialTunHelperPromptAfterUserOpen() {
    guard initialTunHelperPromptDeferredDuringSilentStart else { return }
    didResumeInitialTunHelperPromptAfterUserOpen = true
    initialTunHelperPromptDeferredDuringSilentStart = false
    guard !settings.initialTunHelperPromptHandled else {
      initialTunHelperPrompt = nil
      return
    }
    presentInitialTunHelperPrompt(for: helperClient.serviceStatus)
  }

  /// Runs the primary button of the setup sheet. What that means depends on the
  /// stage, but the user only ever sees one obvious next step.
  func installInitialTunHelper() {
    guard !isVisualFixture else { return }
    guard !initialTunHelperPromptActionInFlight else { return }
    if case let .relocate(issue) = initialTunHelperPrompt?.stage {
      relocateAppForHelperSetup(issue: issue)
      return
    }
    initialTunHelperPromptActionInFlight = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        initialTunHelperPromptActionInFlight = false
      }
      do {
        lastError = nil
        initialTunHelperPromptFailure = nil
        try await helperClient.register()
        await updateTunHelperStatusDetail()
        syncInitialTunHelperPromptAfterUserAction()
      } catch {
        let message = UserFacingError.message(for: error)
        helperClient.statusMessage = message
        lastError = message
        initialTunHelperPromptFailure = message
        syncInitialTunHelperPromptAfterUserAction()
        await updateTunHelperStatusDetail()
      }
    }
  }

  /// Moves the bundle into /Applications (or reveals it when macOS is running a
  /// translocated copy that cannot move itself) and relaunches from there.
  private func relocateAppForHelperSetup(issue: AppInstallLocationIssue) {
    guard issue.allowsAutomaticRelocation else {
      appRelocationService.revealInFinder()
      return
    }
    initialTunHelperPromptActionInFlight = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let destination = try appRelocationService.relocateToApplications()
        await appRelocationService.relaunch(at: destination)
      } catch {
        initialTunHelperPromptActionInFlight = false
        let message = UserFacingError.message(for: error)
        initialTunHelperPromptFailure = message
        lastError = message
        syncInitialTunHelperPromptAfterUserAction()
      }
    }
  }

  /// "Later" stops the launch nag but must not disable the flow: the sheet comes
  /// back the moment the user actually asks for TUN, because that is the point
  /// where the helper stops being optional.
  func dismissInitialTunHelperPrompt() {
    settings.markInitialTunHelperPromptHandled()
    initialTunHelperPrompt = nil
    initialTunHelperPromptActionInFlight = false
    initialTunHelperPromptFailure = nil
    cancelInitialTunHelperApprovalWatch()
  }

  /// Re-reads the approval state whenever the user comes back to ClashMax.
  ///
  /// `SMAppService` publishes no change notification, so returning from System
  /// Settings is the strongest signal available that the toggle may have just
  /// been flipped.
  func refreshInitialTunHelperPromptOnActivation() {
    guard initialTunHelperPrompt != nil, !initialTunHelperPromptActionInFlight else { return }
    syncInitialTunHelperPromptAfterUserAction()
  }

  private func shouldPresentInitialTunHelperPromptBeforeWarmup(_ status: TunnelHelperServiceStatus) -> Bool {
    guard !settings.initialTunHelperPromptHandled else { return false }
    switch status {
    case .notRegistered, .requiresApproval:
      // TUN is the only mode that needs the helper, so a System Proxy or NE
      // user is never interrupted by a privileged-helper sheet before they have
      // even loaded a profile.
      return proxyRoutingMode == .tun
    case .enabled:
      settings.markInitialTunHelperPromptHandled()
      return false
    case .notFound, .unknown:
      return false
    }
  }

  /// Whether launch warmup may talk to `SMAppService` at all.
  ///
  /// Warmup must never install the privileged daemon for someone who has not
  /// asked for TUN — registering it is a system-wide change, and the sheet that
  /// explains it is deliberately not being shown in that case. Refreshing a
  /// helper that is already registered is fine.
  private func canWarmTunHelperRegistrationOnLaunch(_ status: TunnelHelperServiceStatus) -> Bool {
    switch status {
    case .enabled, .requiresApproval:
      return true
    case .notRegistered, .notFound, .unknown:
      return proxyRoutingMode == .tun
    }
  }

  private func shouldDeferInitialTunHelperPromptDuringSilentStart(_ status: TunnelHelperServiceStatus) -> Bool {
    guard settings.launchSettings.silentStart,
          !didResumeInitialTunHelperPromptAfterUserOpen,
          !settings.initialTunHelperPromptHandled
    else { return false }
    switch status {
    case .notRegistered, .requiresApproval:
      return true
    case .enabled, .notFound, .unknown:
      return false
    }
  }

  private func deferInitialTunHelperPromptDuringSilentStart() {
    initialTunHelperPromptDeferredDuringSilentStart = true
    initialTunHelperPrompt = nil
    initialTunHelperPromptActionInFlight = false
  }

  private func resumeInitialTunHelperPromptDeferralForExplicitAction() {
    didResumeInitialTunHelperPromptAfterUserOpen = true
    initialTunHelperPromptDeferredDuringSilentStart = false
    initialTunHelperPrompt = nil
    cancelInitialTunHelperApprovalWatch()
  }

  /// Presents the setup sheet because the user just asked for TUN, even if they
  /// dismissed the launch prompt earlier — at this point the helper is the only
  /// thing standing between them and the mode they picked.
  private func presentTunHelperSetupForExplicitTunSelection() {
    let status = helperClient.serviceStatus
    guard status != .enabled else { return }
    initialTunHelperPromptFailure = nil
    applyInitialTunHelperStage(
      HelperSetupPolicy.stage(
        locationIssue: installLocationInspector.locationIssue,
        serviceStatus: status
      )
    )
    guard initialTunHelperPrompt != nil else { return }
    revealMainWindowForHelperSetup()
  }

  /// The setup sheet is attached to the main window, but TUN is just as likely
  /// to be picked from the menu bar panel or a global shortcut — where setting
  /// the prompt alone would put the instructions somewhere nobody can see them.
  private func revealMainWindowForHelperSetup() {
    // Skipped under XCTest: raising a real window mid-suite would flip the
    // activation policy out from under every other test in the host app.
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
    AppDelegate.showMainWindow()
  }

  private func presentInitialTunHelperPrompt(for status: TunnelHelperServiceStatus) {
    guard !settings.initialTunHelperPromptHandled else {
      initialTunHelperPrompt = nil
      return
    }
    if status == .enabled {
      settings.markInitialTunHelperPromptHandled()
    }
    let stage = HelperSetupPolicy.stage(
      locationIssue: installLocationInspector.locationIssue,
      serviceStatus: status,
      failureMessage: initialTunHelperPromptFailure
    )
    // Launch path only: someone on System Proxy or NE never needs the helper, so
    // the sheet waits until they actually pick TUN, where
    // `presentTunHelperSetupForExplicitTunSelection` brings it back.
    guard stage == .ready || proxyRoutingMode == .tun else {
      initialTunHelperPrompt = nil
      return
    }
    applyInitialTunHelperStage(stage)
  }

  /// Recomputes which step the sheet is on from the current service status.
  ///
  /// Deliberately does not kick off another status refresh, so it is safe to
  /// call from `applyTunHelperPreparationState` — the preparation path is
  /// already the thing driving the status forward.
  private func refreshInitialTunHelperPromptStage() {
    let status = helperClient.serviceStatus
    if status == .enabled {
      settings.markInitialTunHelperPromptHandled()
    }
    // Registration got through in the end — possibly via the TUN preparation
    // path rather than this sheet — so an earlier registration error must not
    // keep the sheet parked on "Try Again" while approval is what's pending.
    if status == .requiresApproval || status == .enabled {
      initialTunHelperPromptFailure = nil
    }
    applyInitialTunHelperStage(
      HelperSetupPolicy.stage(
        locationIssue: installLocationInspector.locationIssue,
        serviceStatus: status,
        failureMessage: initialTunHelperPromptFailure
      )
    )
  }

  private func syncInitialTunHelperPromptAfterUserAction() {
    refreshInitialTunHelperPromptStage()
    if helperClient.serviceStatus != .notRegistered, proxyRoutingMode == .tun {
      refreshHelperRegistrationStatus()
    }
  }

  private func applyInitialTunHelperStage(_ stage: HelperSetupStage) {
    switch stage {
    case .ready:
      initialTunHelperPrompt = nil
      initialTunHelperPromptFailure = nil
      cancelInitialTunHelperApprovalWatch()
      return
    case .relocate, .install, .approve, .failed:
      initialTunHelperPrompt = InitialTunHelperPrompt(stage: stage, statusMessage: stage.guidanceMessage ?? "")
    }
    if HelperSetupPolicy.shouldPollForApproval(stage) {
      startInitialTunHelperApprovalWatch()
    } else {
      cancelInitialTunHelperApprovalWatch()
    }
  }

  /// Watches for the Login Items toggle while the sheet sits on the approval
  /// step. macOS never tells the app when approval lands, so the choice is
  /// polling or making the user press a button to find out — and making them
  /// press a button is exactly what strands people who do not know to.
  private func startInitialTunHelperApprovalWatch() {
    guard initialTunHelperApprovalWatchTask == nil else { return }
    initialTunHelperApprovalWatchTask = Task { @MainActor [weak self] in
      defer { self?.initialTunHelperApprovalWatchTask = nil }
      while !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: Self.tunHelperApprovalPollingIntervalNanoseconds)
        } catch {
          return
        }
        guard let self, !Task.isCancelled else { return }
        guard initialTunHelperPrompt?.isWaitingOnSystemSettings == true else { return }
        guard helperClient.serviceStatus == .enabled else { continue }
        syncInitialTunHelperPromptAfterUserAction()
        return
      }
    }
  }

  private func cancelInitialTunHelperApprovalWatch() {
    initialTunHelperApprovalWatchTask?.cancel()
    initialTunHelperApprovalWatchTask = nil
  }

  func warmPreviewRuntimeOnLaunch() {
    guard !didWarmPreviewRuntimeOnLaunch else { return }
    didWarmPreviewRuntimeOnLaunch = true
    previewRuntimeRequested = true
    schedulePreviewRuntimeStartIfReady()
  }

  func refreshHelperRegistrationStatus() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      let state = await helperClient.currentPreparationState()
      applyTunHelperPreparationState(state)
      await updateTunHelperStatusDetail()
    }
  }

  func repairHelperRegistration() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        tunHelperPreparationTask?.cancel()
        tunHelperPreparationTask = nil
        tunHelperPreparationState = .checking
        lastError = nil
        try await helperClient.repairRegistration()
        await updateTunHelperStatusDetail()
        guard proxyRoutingMode == .tun else {
          cancelTunHelperPreparation(resetState: true)
          return
        }
        let state = await helperClient.currentPreparationState()
        applyTunHelperPreparationState(state)
      } catch {
        let message = UserFacingError.message(for: error)
        helperClient.statusMessage = message
        tunHelperPreparationState = .failed(message)
        lastError = message
      }
    }
  }

  func unregisterHelper() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        tunHelperPreparationTask?.cancel()
        tunHelperPreparationTask = nil
        tunHelperPreparationState = .checking
        lastError = nil
        try await helperClient.unregister()
        tunHelperPID = nil
        if !tunEnabled, !tunnelCoreRunning {
          tunHelperPreparationState = .idle
        }
        await updateTunHelperStatusDetail()
      } catch {
        let message = UserFacingError.message(for: error)
        helperClient.statusMessage = message
        tunHelperPreparationState = .failed(message)
        lastError = message
        await updateTunHelperStatusDetail()
      }
    }
  }

  func resetHelperState() {
    helperClient.resetRegistrationState()
    if !tunEnabled, !tunnelCoreRunning {
      tunHelperPreparationState = .idle
    }
    tunHelperStatusDetail = .unknown
    refreshHelperRegistrationStatus()
  }

  func openHelperApprovalSettings() {
    helperClient.openApprovalSettings()
  }

  @discardableResult
  private func updateTunHelperStatusDetail() async -> TunnelHelperStatusDetail {
    let detail = await helperClient.statusDetail()
    tunHelperStatusDetail = detail
    if detail.running {
      tunHelperPID = detail.pid
      if !tunLaunchInFlight,
         !tunStartAwaitingHelperReply,
         runtimeOwner != .tunnel || !tunnelCoreRunning || lifecycleStopInFlight || stopTask != nil
      {
        // The helper can outlive the app after a crash or forced quit. Preserve
        // that fact so the next Start performs cleanup before launching another
        // helper-owned Mihomo process.
        tunHelperStopUnconfirmed = true
      }
    } else if detail.xpcReachable,
              detail.bootstrapped,
              runtimeOwner != .tunnel,
              !tunLaunchInFlight,
              !tunStartAwaitingHelperReply
    {
      // Only an authoritative, protocol-compatible XPC reply can clear a
      // previously uncertain helper stop.
      tunHelperPID = nil
      tunHelperStopUnconfirmed = false
    }
    return detail
  }

  func installNetworkExtension() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await networkExtensionController.activateSystemExtension()
      publishNetworkExtensionControllerError()
    }
  }

  func refreshNetworkExtensionStatus() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await networkExtensionController.refreshStatus()
      publishNetworkExtensionControllerError()
    }
  }

  func openNetworkExtensionSettings() {
    networkExtensionController.openSystemExtensionSettings()
  }

  private func publishNetworkExtensionControllerError() {
    if let error = networkExtensionController.recentError {
      setNetworkExtensionLastError(error)
    } else if lastErrorOrigin == .networkExtension {
      setNetworkExtensionLastError(nil)
    }
  }

  private func setNetworkExtensionLastError(_ message: String?) {
    isPublishingNetworkExtensionLastError = true
    lastError = message
    lastErrorOrigin = message == nil ? nil : .networkExtension
    isPublishingNetworkExtensionLastError = false
  }

  private func prepareTunHelperIfNeeded(
    openSystemSettings: Bool = true,
    force: Bool,
    restartWhenReady: Bool = false,
    preserveNetworkPolicyRestoreSnapshotOnRestart: Bool = false
  ) {
    guard proxyRoutingMode == .tun else {
      cancelTunHelperPreparation(resetState: true)
      return
    }
    if !force, tunHelperPreparationState == .checking {
      return
    }
    if !force, tunHelperPreparationState.allowsStartAttempt {
      if restartWhenReady {
        restart(preserveNetworkPolicyRestoreSnapshot: preserveNetworkPolicyRestoreSnapshotOnRestart)
      }
      return
    }
    tunHelperPreparationTask?.cancel()
    tunHelperPreparationState = .checking
    lastError = nil
    tunHelperPreparationTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let firstState = await helperClient.prepareForTunnelStart(
        openSystemSettingsWhenApprovalRequired: openSystemSettings
      )
      let finalState = await applyAndPollTunHelperPreparation(firstState)
      await updateTunHelperStatusDetail()
      tunHelperPreparationTask = nil
      if finalState.isReady, restartWhenReady, proxyRoutingMode == .tun {
        restart(preserveNetworkPolicyRestoreSnapshot: preserveNetworkPolicyRestoreSnapshotOnRestart)
      }
    }
  }

  private func prepareTunHelperForStart() async -> TunHelperPreparationState {
    tunHelperPreparationTask?.cancel()
    tunHelperPreparationTask = nil
    tunHelperPreparationState = .checking
    lastError = nil
    let state = await helperClient.prepareForTunnelStart(openSystemSettingsWhenApprovalRequired: true)
    applyTunHelperPreparationState(state)
    await updateTunHelperStatusDetail()
    if state.shouldPollForApproval {
      prepareTunHelperIfNeeded(openSystemSettings: false, force: true)
    }
    return state
  }

  private func applyAndPollTunHelperPreparation(_ initialState: TunHelperPreparationState) async -> TunHelperPreparationState {
    var state = initialState
    applyTunHelperPreparationState(state)
    guard state.shouldPollForApproval else { return state }

    for _ in 0..<Self.tunHelperApprovalPollingAttempts {
      do {
        try await Task.sleep(nanoseconds: Self.tunHelperApprovalPollingIntervalNanoseconds)
      } catch {
        return state
      }
      guard proxyRoutingMode == .tun, !Task.isCancelled else { return state }
      state = await helperClient.prepareForTunnelStart(openSystemSettingsWhenApprovalRequired: false)
      applyTunHelperPreparationState(state)
      if !state.shouldPollForApproval {
        return state
      }
    }
    return state
  }

  private func applyTunHelperPreparationState(_ state: TunHelperPreparationState) {
    tunHelperPreparationState = state
    // Selecting TUN runs the preparation path *and* shows the setup sheet, so
    // the sheet has to follow along — otherwise it keeps saying "install" while
    // the helper is already registered and waiting on the Login Items toggle.
    if initialTunHelperPrompt != nil, !initialTunHelperPromptActionInFlight {
      refreshInitialTunHelperPromptStage()
    }
    switch state {
    case .requiresApproval, .notBootstrapped:
      publishWarningNotice(state.message)
      lastError = nil
    case .failed:
      lastError = state.message
    case .idle, .checking, .registered, .ready:
      lastError = nil
    }
  }

  private func cancelTunHelperPreparation(resetState: Bool) {
    tunHelperPreparationTask?.cancel()
    tunHelperPreparationTask = nil
    if resetState {
      switch tunHelperPreparationState {
      case .ready, .registered:
        tunHelperPreparationState = .registered(TunnelHelperClient.registeredMessage)
      case .idle, .checking, .requiresApproval, .notBootstrapped, .failed:
        tunHelperPreparationState = .idle
      }
    }
  }

  func refreshLaunchSettings() {
    guard !isVisualFixture else { return }
    settings.refreshLaunchSettings()
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    Task { @MainActor [weak self] in
      await self?.updateLaunchAtLogin(enabled)
    }
  }

  @discardableResult
  func updateLaunchAtLogin(_ enabled: Bool) async -> Bool {
    do {
      lastError = nil
      try await settings.updateLaunchAtLogin(enabled)
      return true
    } catch {
      refreshLaunchSettings()
      lastError = UserFacingError.message(for: error)
      return false
    }
  }

  func setSilentStart(_ enabled: Bool) {
    settings.setSilentStart(enabled)
  }

  func setMenuBarTrafficSpeedVisible(_ visible: Bool) {
    settings.menuBarTrafficSpeedVisible = visible
  }

  func openLoginItemsSettings() {
    settings.openLoginItemsSettings()
  }

  /// One-shot launch-time repair of the login-item registration.
  func repairLaunchAtLoginRegistrationOnLaunch() {
    guard !launchAtLoginRepairAttempted else { return }
    launchAtLoginRepairAttempted = true
    settings.repairLaunchAtLoginRegistrationIfNeeded()
  }

  private func cancelRuntimeReload() {
    runtimeReloadTask?.cancel()
    runtimeReloadTask = nil
    runtimeReloadToken = nil
    runtimeReloadPending = false
    runtimeDataLoading = false
  }

  func reloadRuntimeData() {
    guard isCoreRunning, let apiClient else {
      cancelRuntimeReload()
      proxyGroups = []
      proxyProviders = []
      ruleProviders = []
      rules = []
      connections = []
      refreshProfilePreview()
      return
    }
    guard runtimeProxyProfileID == profileStore.activeProfileID else { return }
    if runtimeReloadTask != nil {
      runtimeReloadPending = true
      return
    }
    startRuntimeReload(apiClient: apiClient)
  }

  private func startRuntimeReload(apiClient: any MihomoAPIControlling, previewGroupsOnly: Bool = false) {
    let token = UUID()
    let context = proxyContextID
    let analyticsProfileID = runtimeProxyProfileID
    runtimeReloadToken = token
    runtimeDataLoading = true
    runtimeReloadTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.runtimeReloadToken == token {
          let shouldRunTrailing = self.runtimeReloadPending && self.canControlRuntimeProxies
          self.runtimeReloadTask = nil
          self.runtimeReloadToken = nil
          self.runtimeReloadPending = false
          if shouldRunTrailing {
            self.reloadRuntimeData()
          } else {
            self.runtimeDataLoading = false
          }
        }
      }
      do {
        let knownDelayStates = proxyDelayStateMap(from: proxyGroups)
        let cachedRuntimeGroups = proxyGroups
        let selectionRevision = proxySelectionRevision
        var runtimeGroups = try await apiClient.proxyGroups()
        guard runtimeReloadToken == token, !Task.isCancelled else { return }
        let refreshedProviders: [ProxyProvider]
        let didRefreshProviders: Bool
        do {
          refreshedProviders = try await apiClient.structuredProxyProviders()
          didRefreshProviders = true
        } catch {
          refreshedProviders = []
          didRefreshProviders = false
        }
        guard runtimeReloadToken == token, !Task.isCancelled else { return }
        if context == proxyContextID {
          if !pendingSelectionRestore.isEmpty {
            runtimeGroups = try await restorePendingProxySelections(
              in: runtimeGroups, providers: refreshedProviders, client: apiClient, context: context
            )
          }
          guard context == proxyContextID, runtimeReloadToken == token, !Task.isCancelled else { return }
          proxyProviders = providersPreservingKnownDelayStates(refreshedProviders)
          if proxySelectionRevision == selectionRevision {
            proxyGroups = enrichProxyGroupsWithKnownEndpoints(
              runtimeGroups,
              providers: refreshedProviders,
              cachedRuntimeGroups: cachedRuntimeGroups
            ).preservingKnownDelayStates(knownDelayStates, profileID: analyticsProfileID)
          } else {
            runtimeReloadPending = true
          }
        }
        guard !previewGroupsOnly else { return }
        let refreshedRuleProviders: [RuleProvider]
        let didRefreshRuleProviders: Bool
        do {
          refreshedRuleProviders = try await apiClient.ruleProviders()
          didRefreshRuleProviders = true
        } catch {
          refreshedRuleProviders = []
          didRefreshRuleProviders = false
        }
        guard runtimeReloadToken == token, !Task.isCancelled else { return }
        providerAnalytics.recordSnapshots(
          profileID: analyticsProfileID,
          proxyProviders: didRefreshProviders ? refreshedProviders : nil,
          ruleProviders: didRefreshRuleProviders ? refreshedRuleProviders : nil
        )
        guard context == proxyContextID else { return }
        ruleProviders = refreshedRuleProviders
        let refreshedRules = try await apiClient.rules()
        guard context == proxyContextID, runtimeReloadToken == token, !Task.isCancelled else { return }
        rules = refreshedRules
        let connectionRevision = connectionReportRevision
        let connectionsReport = try await apiClient.connections()
        guard context == proxyContextID, runtimeReloadToken == token, !Task.isCancelled else { return }
        if connectionReportRevision == connectionRevision {
          connections = connectionsReport.connections
          runtimeData.recordTrafficTotals(connectionsReport.totals)
        }
      } catch is CancellationError {
        return
      } catch {
        guard context == proxyContextID, runtimeReloadToken == token else { return }
        if !previewGroupsOnly { lastError = UserFacingError.message(for: error) }
      }
    }
  }

  func publicIPInfoNeedsRefresh(now: Date = Date()) -> Bool {
    publicIP.needsRefresh(isCoreRunning: isRunning, now: now)
  }

  /// Keyed on `isRunning`, not `isCoreRunning`: the loopback-only preview core also counts as a
  /// running core, and a probe made through it reports the un-proxied local address. That result
  /// then sat in the card for the whole refresh interval after the real start — the "public IP
  /// shows my own IP" report.
  func refreshPublicIPInfo(force: Bool = false, now: Date = Date()) {
    publicIP.refresh(isCoreRunning: isRunning, force: force, now: now)
  }

  func refreshTunDiagnostics(
    includeExternal: Bool = true,
    runtimeOverrides: RuntimeOverrides? = nil
  ) {
    guard runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning else {
      stopTunDiagnostics(clear: true)
      return
    }
    stopTunDiagnostics(clear: false)
    refreshActiveTunDNSMode()
    let revision = tunDiagnosticsRevision
    let overrides = runtimeOverrides ?? currentRuntimeOverrides
    tunDiagnosticsTask = Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await sampleTunDiagnostics(includeExternal: includeExternal, overrides: overrides, revision: revision)
      if revision == tunDiagnosticsRevision { tunDiagnosticsTask = nil }
    }
  }

  /// Re-inspects once the freshly started TUN has had a few seconds to settle. The first pass runs
  /// the instant the helper reports the tunnel up, which is before the route and the system DNS
  /// override are always live; a probe that lands in that window reports a DNS hijack or route
  /// warning that is already stale by the time anyone reads it, and nothing re-ran the checks until
  /// the user pressed refresh. Only a snapshot that reported an issue is worth the second pass.
  private func scheduleTunDiagnosticsSettlePass(runtimeOverrides: RuntimeOverrides) {
    tunDiagnosticsSettleTask?.cancel()
    let firstPass = tunDiagnosticsTask
    tunDiagnosticsSettleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      await firstPass?.value
      guard !Task.isCancelled, let self else { return }
      tunDiagnosticsSettleTask = nil
      guard runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning else { return }
      guard tunDiagnosticsTask == nil else { return }
      guard tunDiagnostics.overallStatus == .warn || tunDiagnostics.overallStatus == .fail else { return }
      refreshTunDiagnostics(includeExternal: tunDiagnostics.externalProbeIncluded, runtimeOverrides: runtimeOverrides)
    }
  }

  private func liveTunHelperStatus(using helperClient: TunnelHelperClient) async -> (pid: Int?, message: String?) {
    do {
      let response = try await withTimeout(seconds: 2.5) { @Sendable [helperClient] in
        try await helperClient.status()
      }
      let pid = response.running && response.pid > 0 ? response.pid : nil
      if let pid {
        return (pid, nil)
      }
      if response.ok {
        return (nil, "Helper responded but did not report a running Mihomo process.")
      }
      let message = response.userFacingMessage.trimmingCharacters(in: .whitespacesAndNewlines)
      return (
        nil,
        message.isEmpty
          ? "Helper responded but did not report a running Mihomo process."
          : message
      )
    } catch {
      return (
        nil,
        "Helper status probe failed: \(UserFacingError.message(for: error))"
      )
    }
  }

  /// Drops the diagnostics snapshot together with everything derived from it. The residual
  /// System Proxy list is only meaningful next to the pass that observed it: acting on a stale
  /// copy would disable proxies that a later runtime legitimately owns.
  private func clearTunDiagnostics() {
    tunDiagnostics = .empty
    residualSystemProxyEntries = []
    activeTunDNSModeTask?.cancel()
    activeTunDNSModeTask = nil
    activeTunDNSMode = nil
  }

  /// Rides along with every TUN inspection; nothing waits on it.
  private func refreshActiveTunDNSMode() {
    activeTunDNSModeTask?.cancel()
    guard let apiClient else {
      activeTunDNSMode = nil
      return
    }
    activeTunDNSModeTask = Task { @MainActor [weak self] in
      let value = try? await apiClient.tunDNSMode()
      guard !Task.isCancelled, let self else { return }
      activeTunDNSMode = value
    }
  }

  private func stopTunDiagnostics(clear: Bool) {
    tunDiagnosticsRevision &+= 1
    tunDiagnosticsTask?.cancel()
    tunDiagnosticsTask = nil
    tunDiagnosticsSettleTask?.cancel()
    tunDiagnosticsSettleTask = nil
    if clear {
      clearTunDiagnostics()
    }
  }

  func refreshHelperStatus() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      tunHelperPreparationTask?.cancel()
      tunHelperPreparationTask = nil
      tunHelperPreparationState = .checking
      lastError = nil
      do {
        let state = try await withTimeout(seconds: 2.5) { @Sendable [helperClient] in
          await helperClient.currentPreparationState()
        }
        applyTunHelperPreparationState(state)
        await updateTunHelperStatusDetail()
      } catch is OperationTimedOutError {
        let message = TunnelHelperClient.notBootstrappedMessage
        helperClient.statusMessage = message
        tunHelperPreparationState = .notBootstrapped(message)
        publishWarningNotice(message)
        lastError = nil
        await updateTunHelperStatusDetail()
        helperLogs = await helperLaunchdDiagnostics()
      } catch {
        let message = UserFacingError.message(for: error)
        helperClient.statusMessage = message
        tunHelperPreparationState = .notBootstrapped(message)
        publishWarningNotice(message)
        lastError = nil
        await updateTunHelperStatusDetail()
        helperLogs = await helperLaunchdDiagnostics()
      }
    }
  }

  func refreshHelperLogs() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let lines = try await withTimeout(seconds: 4) { @Sendable [helperClient] in
          try await helperClient.recentLogs()
        }
        helperLogs = lines
        await updateTunHelperStatusDetail()
      } catch is OperationTimedOutError {
        let message = TunnelHelperClient.notBootstrappedMessage
        helperClient.statusMessage = message
        helperLogs = await helperLaunchdDiagnostics()
        publishWarningNotice(message)
        lastError = nil
        await updateTunHelperStatusDetail()
      } catch {
        let message = UserFacingError.message(for: error)
        helperClient.statusMessage = message
        helperLogs = await helperLaunchdDiagnostics()
        publishWarningNotice(message)
        lastError = nil
        await updateTunHelperStatusDetail()
      }
    }
  }

  private func helperLaunchdDiagnostics() async -> [String] {
    do {
      let output = try await ProcessCommandRunner(timeout: 2).run(
        "/bin/launchctl",
        ["print", "system/\(clashMaxHelperMachServiceName)"]
      )
      let diagnosticPrefixes = [
        "state =",
        "job state =",
        "last exit code =",
        "program identifier =",
        "parent bundle version =",
        "path =",
      ]
      let lines = output
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { line in diagnosticPrefixes.contains { line.hasPrefix($0) } }
      return lines.isEmpty
        ? ["launchctl did not return helper diagnostics."]
        : lines
    } catch {
      return ["launchctl helper diagnostics unavailable: \(UserFacingError.message(for: error))"]
    }
  }

  func selectProxy(group: ProxyGroup, node: ProxyNode) {
    guard node.isSelectable else {
      lastError = "\(node.name) cannot be selected from the runtime."
      return
    }
    guard group.allowsManualProxySelection else {
      lastError = "\(group.name) is managed automatically by Mihomo."
      return
    }
    if isCoreRunning, let apiClient, runtimeProxyProfileID == profileStore.activeProfileID {
      beginProxySelection(group: group, nodeName: node.name, client: apiClient)
    } else if canSelectProxyOffline {
      persistSelectedProxy(groupName: group.name, nodeName: node.name, profileID: profileStore.activeProfileID)
      lastError = nil
    } else {
      lastError = proxyRuntimeActionMessage
    }
  }

  func testDelay(for node: ProxyNode) {
    if let group = visibleProxyGroups.first(where: { group in
      group.nodes.contains { $0.id == node.id || $0.name == node.name }
    }) {
      testDelay(in: group, for: node)
      return
    }

    let fallbackGroup = ProxyGroup(name: "", type: "select", selected: nil, nodes: [node])
    testDelay(in: fallbackGroup, for: node)
  }

  func testDelay(in group: ProxyGroup, testURL: URL? = nil) {
    let selectableNodes = group.nodes.filter { $0.isSelectable && $0.supportsDelayTesting }
    guard !selectableNodes.isEmpty else {
      publishWarningNotice("\(group.name) has no selectable nodes to test.")
      return
    }
    for node in selectableNodes {
      testDelay(in: group, for: node, testURL: testURL, reloadAfterCompletion: false)
    }
  }

  func testDelayForAllProxyGroups(testURL: URL? = nil) {
    startProxyDelayBatch(overrideTestURL: testURL)
  }

  func cancelProxyDelayBatch() {
    proxyDelayTests.cancelBatch()
  }

  func updateProxyPageSettings(_ update: (inout ProxyPageSettings) -> Void) {
    var nextSettings = proxyPageSettings
    update(&nextSettings)
    proxyPageSettings = nextSettings
  }

  func customDelayTestURL(forGroupName groupName: String) -> URL? {
    proxyPageSettings.customDelayTestURL(forGroupName: groupName)
  }

  func testDelay(in group: ProxyGroup, for node: ProxyNode, testURL: URL? = nil) {
    testDelay(in: group, for: node, testURL: testURL, reloadAfterCompletion: true)
  }

  private func testDelay(
    in group: ProxyGroup,
    for node: ProxyNode,
    testURL: URL?,
    reloadAfterCompletion: Bool
  ) {
    guard node.isSelectable else {
      publishWarningNotice("\(node.name) cannot be tested from the runtime.")
      return
    }
    // Reserved outbounds (REJECT / PASS …) always answer their delay endpoint with 503, so the
    // probe is skipped rather than recorded as a node failure.
    guard node.supportsDelayTesting else {
      publishWarningNotice("\(node.name) is a built-in outbound with no connection to measure.")
      return
    }
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    let settings = delayTestSettings
    let effectiveTestURL = testURL ?? customDelayTestURL(forGroupName: group.name) ?? AppConstants.defaultDelayTestURL
    let nodeKey = proxyNodeKey(group: group, node: node, testURL: effectiveTestURL)
    let taskKey = proxyDelayTaskKey(group: group, node: node)
    proxyDelayTests.testDelay(
      for: node,
      in: group,
      nodeKey: nodeKey,
      taskKey: taskKey,
      apiClient: apiClient,
      settings: settings,
      testURL: effectiveTestURL,
      reloadAfterCompletion: reloadAfterCompletion
    )
  }

  private func startProxyDelayBatch(overrideTestURL: URL?) {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !proxyDelayTests.isBatchTaskActive else { return }
    // Reserved outbounds (REJECT / PASS …) are skipped rather than probed: mihomo answers their
    // delay endpoint with a guaranteed 503, which used to surface as a real node failure and left
    // every batch reporting "partially completed" with one unavoidable error.
    let items = visibleProxyGroups.flatMap { group in
      group.nodes.filter { $0.isSelectable && $0.supportsDelayTesting }.map { node in
        let effectiveTestURL = overrideTestURL
          ?? customDelayTestURL(forGroupName: group.name)
          ?? AppConstants.defaultDelayTestURL
        return ProxyDelayBatchItem(
          groupName: group.name,
          node: node,
          nodeKey: proxyNodeKey(group: group, node: node, testURL: effectiveTestURL),
          taskKey: proxyDelayTaskKey(group: group, node: node),
          testURL: effectiveTestURL,
          previousState: node.resolvedDelayState,
          nativePingHost: nativePingHost(for: node)
        )
      }
    }
    guard !items.isEmpty else {
      lastError = "No selectable proxy groups to test."
      return
    }

    proxyDelayTests.startBatch(items: items, apiClient: apiClient, settings: delayTestSettings)
  }

  func healthCheckProvider(_ provider: ProxyProvider) {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !providerHealthChecksInFlight.contains(provider.id),
          providerHealthCheckTasks[provider.id] == nil,
          providerHealthCheckTokens[provider.id] == nil
    else { return }
    setProvider(provider.id, healthCheckInFlight: true)
    let token = UUID()
    providerHealthCheckTokens[provider.id] = token
    providerHealthCheckTasks[provider.id] = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.providerHealthCheckTokens[provider.id] == token {
          self.providerHealthCheckTasks[provider.id] = nil
          self.providerHealthCheckTokens[provider.id] = nil
          self.setProvider(provider.id, healthCheckInFlight: false)
        }
      }
      do {
        try await apiClient.healthCheckProvider(named: provider.name)
        guard providerHealthCheckTokens[provider.id] == token, !Task.isCancelled else { return }
        reloadRuntimeData()
      } catch is CancellationError {
        return
      } catch {
        guard providerHealthCheckTokens[provider.id] == token, !Task.isCancelled else { return }
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func updateProxyProvider(_ provider: ProxyProvider) {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !proxyProviderUpdatesInFlight.contains(provider.id),
          proxyProviderUpdateTasks[provider.id] == nil,
          proxyProviderUpdateTokens[provider.id] == nil
    else { return }
    let analyticsProfileID = profileStore.activeProfileID
    setProxyProvider(provider.id, updateInFlight: true)
    let token = UUID()
    proxyProviderUpdateTokens[provider.id] = token
    proxyProviderUpdateTasks[provider.id] = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.proxyProviderUpdateTokens[provider.id] == token {
          self.proxyProviderUpdateTasks[provider.id] = nil
          self.proxyProviderUpdateTokens[provider.id] = nil
          self.setProxyProvider(provider.id, updateInFlight: false)
        }
      }
      do {
        try await apiClient.updateProxyProvider(named: provider.name)
        guard proxyProviderUpdateTokens[provider.id] == token, !Task.isCancelled else { return }
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .proxy,
          providerName: provider.name,
          succeeded: true
        )
        reloadRuntimeData()
      } catch is CancellationError {
        return
      } catch {
        guard proxyProviderUpdateTokens[provider.id] == token, !Task.isCancelled else { return }
        let message = UserFacingError.message(for: error)
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .proxy,
          providerName: provider.name,
          succeeded: false,
          errorMessage: message
        )
        lastError = message
      }
    }
  }

  func updateAllProxyProviders() {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard proxyProviderBatchUpdateTask == nil else { return }
    let providers = proxyProviders.filter { provider in
      !proxyProviderUpdatesInFlight.contains(provider.id)
        && proxyProviderUpdateTasks[provider.id] == nil
        && proxyProviderUpdateTokens[provider.id] == nil
    }
    guard !providers.isEmpty else { return }
    let analyticsProfileID = profileStore.activeProfileID
    let token = UUID()
    proxyProviderBatchUpdateToken = token
    providers.forEach { setProxyProvider($0.id, updateInFlight: true) }
    proxyProviderBatchUpdateTask = Task { @MainActor [weak self] in
      guard let self else { return }
      var failures: [(String, String)] = []
      defer {
        self.providerAnalytics.flushPendingAttempts()
        if self.proxyProviderBatchUpdateToken == token {
          self.proxyProviderBatchUpdateTask = nil
          self.proxyProviderBatchUpdateToken = nil
          providers.forEach { self.setProxyProvider($0.id, updateInFlight: false) }
        }
      }
      for provider in providers {
        let failure: String?
        do {
          try await apiClient.updateProxyProvider(named: provider.name)
          failure = nil
        } catch is CancellationError {
          return
        } catch {
          let message = UserFacingError.message(for: error)
          failure = message
          failures.append((provider.name, message))
        }
        guard !Task.isCancelled else { return }
        guard let analyticsProfileID, profileStore.profiles.contains(where: { $0.id == analyticsProfileID }) else { continue }
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .proxy,
          providerName: provider.name,
          succeeded: failure == nil,
          errorMessage: failure,
          isBatchUpdate: true
        )
      }
      guard proxyProviderBatchUpdateToken == token, !Task.isCancelled else { return }
      if !failures.isEmpty {
        lastError = Self.providerUpdateFailureSummary(kind: "proxy provider", failures: failures)
      }
      reloadRuntimeData()
    }
  }

  func updateRuleProvider(_ provider: RuleProvider) {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !ruleProviderUpdatesInFlight.contains(provider.id),
          ruleProviderUpdateTasks[provider.id] == nil,
          ruleProviderUpdateTokens[provider.id] == nil
    else { return }
    let analyticsProfileID = profileStore.activeProfileID
    setRuleProvider(provider.id, updateInFlight: true)
    let token = UUID()
    ruleProviderUpdateTokens[provider.id] = token
    ruleProviderUpdateTasks[provider.id] = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.ruleProviderUpdateTokens[provider.id] == token {
          self.ruleProviderUpdateTasks[provider.id] = nil
          self.ruleProviderUpdateTokens[provider.id] = nil
          self.setRuleProvider(provider.id, updateInFlight: false)
        }
      }
      do {
        try await apiClient.updateRuleProvider(named: provider.name)
        guard ruleProviderUpdateTokens[provider.id] == token, !Task.isCancelled else { return }
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .rule,
          providerName: provider.name,
          succeeded: true
        )
        reloadRuntimeData()
      } catch is CancellationError {
        return
      } catch {
        guard ruleProviderUpdateTokens[provider.id] == token, !Task.isCancelled else { return }
        let message = UserFacingError.message(for: error)
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .rule,
          providerName: provider.name,
          succeeded: false,
          errorMessage: message
        )
        lastError = message
      }
    }
  }

  func updateAllRuleProviders() {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard ruleProviderBatchUpdateTask == nil else { return }
    let providers = ruleProviders.filter { provider in
      !ruleProviderUpdatesInFlight.contains(provider.id)
        && ruleProviderUpdateTasks[provider.id] == nil
        && ruleProviderUpdateTokens[provider.id] == nil
    }
    guard !providers.isEmpty else { return }
    let analyticsProfileID = profileStore.activeProfileID
    let token = UUID()
    ruleProviderBatchUpdateToken = token
    providers.forEach { setRuleProvider($0.id, updateInFlight: true) }
    ruleProviderBatchUpdateTask = Task { @MainActor [weak self] in
      guard let self else { return }
      var failures: [(String, String)] = []
      defer {
        self.providerAnalytics.flushPendingAttempts()
        if self.ruleProviderBatchUpdateToken == token {
          self.ruleProviderBatchUpdateTask = nil
          self.ruleProviderBatchUpdateToken = nil
          providers.forEach { self.setRuleProvider($0.id, updateInFlight: false) }
        }
      }
      for provider in providers {
        let failure: String?
        do {
          try await apiClient.updateRuleProvider(named: provider.name)
          failure = nil
        } catch is CancellationError {
          return
        } catch {
          let message = UserFacingError.message(for: error)
          failure = message
          failures.append((provider.name, message))
        }
        guard !Task.isCancelled else { return }
        guard let analyticsProfileID, profileStore.profiles.contains(where: { $0.id == analyticsProfileID }) else { continue }
        providerAnalytics.recordUpdateAttempt(
          profileID: analyticsProfileID,
          kind: .rule,
          providerName: provider.name,
          succeeded: failure == nil,
          errorMessage: failure,
          isBatchUpdate: true
        )
      }
      guard ruleProviderBatchUpdateToken == token, !Task.isCancelled else { return }
      if !failures.isEmpty {
        lastError = Self.providerUpdateFailureSummary(kind: "rule provider", failures: failures)
      }
      reloadRuntimeData()
    }
  }

  private static func providerUpdateFailureSummary(kind: String, failures: [(String, String)]) -> String {
    let prefix = failures.count == 1
      ? "Failed to update 1 \(kind)"
      : "Failed to update \(failures.count) \(kind)s"
    let details = failures
      .prefix(3)
      .map { "\($0.0): \($0.1)" }
      .joined(separator: "; ")
    let suffix = failures.count > 3 ? "; ..." : ""
    return "\(prefix): \(details)\(suffix)"
  }

  static func proxyDelayBatchUnits(
    items: [ProxyDelayBatchItem],
    settings: DelayTestSettings
  ) -> [ProxyDelayBatchUnit] {
    ProxyDelayTestCoordinator.proxyDelayBatchUnits(items: items, settings: settings)
  }

  func closeConnection(_ connection: ConnectionSnapshot) {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !closingConnectionIDs.contains(connection.id),
          connectionCloseTasks[connection.id] == nil,
          connectionCloseTokens[connection.id] == nil
    else { return }
    setConnection(connection.id, closing: true)
    let token = UUID()
    connectionCloseTokens[connection.id] = token
    connectionCloseTasks[connection.id] = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.connectionCloseTokens[connection.id] == token {
          self.connectionCloseTasks[connection.id] = nil
          self.connectionCloseTokens[connection.id] = nil
          self.setConnection(connection.id, closing: false)
        }
      }
      do {
        try await apiClient.closeConnection(id: connection.id)
        guard connectionCloseTokens[connection.id] == token, !Task.isCancelled else { return }
        removeConnection(id: connection.id)
      } catch is CancellationError {
        return
      } catch {
        guard connectionCloseTokens[connection.id] == token, !Task.isCancelled else { return }
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func closeAllRuntimeConnections() {
    guard let apiClient = runtimeAPIClientForProxyAction() else { return }
    guard !closingAllConnections else { return }
    connectionCloseTasks.values.forEach { $0.cancel() }
    connectionCloseTasks.removeAll()
    connectionCloseTokens.removeAll()
    for id in closingConnectionIDs {
      setConnection(id, closing: false)
    }
    closingAllConnections = true
    let token = UUID()
    closeAllConnectionsToken = token
    closeAllConnectionsTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.closeAllConnectionsToken == token {
          self.closeAllConnectionsTask = nil
          self.closeAllConnectionsToken = nil
          self.closingAllConnections = false
        }
      }
      do {
        try await apiClient.closeAllConnections()
        guard closeAllConnectionsToken == token, !Task.isCancelled else { return }
        runtimeData.replaceConnections([])
      } catch is CancellationError {
        return
      } catch {
        guard closeAllConnectionsToken == token else { return }
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  func setSystemProxyEnabled(_ enabled: Bool) {
    guard !isVisualFixture else { return }
    clearNetworkPolicyRestoreSnapshotForUserChange()
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await applySystemProxyEnabledState(enabled)
      } catch {
        lastError = UserFacingError.message(for: error)
      }
    }
  }

  private func applySystemProxyEnabledState(_ enabled: Bool) async throws {
    if enabled {
      seedAppliedRuntimeSettingsSnapshotIfNeeded()
      proxyRoutingMode = .systemProxy
      try await applySystemProxySettings()
      systemProxyEnabled = true
      try await activateSystemProxyGuardIfNeeded()
      recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot(owner: effectiveRuntimeOwnerForSettingsSnapshot))
    } else {
      _ = try await restoreSystemProxyState(disableWhenNoSnapshot: true)
      systemProxyEnabled = false
    }
  }

  func updateSystemProxySettings(_ settings: SystemProxySettings) -> Bool {
    if let validationError = settings.validationError {
      lastError = validationError
      return false
    }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    systemProxySettings = settings
    if systemProxyEnabled {
      Task { @MainActor [weak self] in
        guard let self else { return }
        do {
          try await applySystemProxySettings()
          try await activateSystemProxyGuardIfNeeded()
          recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot())
          lastError = nil
        } catch {
          lastError = UserFacingError.message(for: error)
        }
      }
    }
    return true
  }

  @discardableResult
  func updateTunSettings(_ settings: TunSettings) -> Bool {
    if let validationError = settings.validationError {
      lastError = validationError
      return false
    }
    seedAppliedRuntimeSettingsSnapshotIfNeeded()
    tunSettings = settings
    if proxyRoutingMode == .tun {
      if isRunning {
        scheduleRunningTunSettingsApply(settings)
      } else if startInFlight || startTask != nil {
        pendingTunSettingsApply = settings
      }
    }
    return true
  }

  private func scheduleRunningTunSettingsApply(_ settings: TunSettings) {
    guard !lifecycleStopInFlight, stopTask == nil else {
      pendingTunSettingsApply = nil
      return
    }
    pendingTunSettingsApply = settings
    guard tunSettingsApplyTask == nil else { return }
    cancelTunRoutingRepairForSupersedingSettings()
    let token = UUID()
    tunSettingsApplyToken = token
    tunSettingsApplyTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.tunSettingsApplyToken == token {
          self.tunSettingsApplyTask = nil
          self.tunSettingsApplyToken = nil
        }
      }
      while tunSettingsApplyToken == token, !Task.isCancelled {
        guard let settings = pendingTunSettingsApply else { return }
        pendingTunSettingsApply = nil
        do {
          try await applyRunningTunSettings(settings, reason: "TUN settings updated")
        } catch is CancellationError {
          return
        } catch {
          guard tunSettingsApplyToken == token else { return }
          let message = UserFacingError.message(for: error)
          if tunHelperStopUnconfirmed {
            tunSettingsApplyTask = nil
            tunSettingsApplyToken = nil
            pendingTunSettingsApply = nil
            let stopResult = await stopRuntimeCoordinated(.safetyShutdown)
            handleStopResult(stopResult)
            lastError = stopResult.succeeded
              ? "TUN settings could not be applied after helper restart, so ClashMax stopped TUN safely: \(message)"
              : "TUN settings could not be applied and TUN cleanup also failed: \(message)"
            return
          }
          // If a newer save arrived while this operation was in flight, apply
          // that latest value before surfacing an obsolete failure.
          if pendingTunSettingsApply == nil {
            lastError = "Could not apply TUN settings without restart: \(message)"
            return
          }
          continue
        }
        guard tunSettingsApplyToken == token, !Task.isCancelled else { return }
        if pendingTunSettingsApply == nil {
          recordAppliedRuntimeSettingsSnapshot(makeRuntimeSettingsSnapshot(owner: .tunnel))
          lastError = nil
        }
      }
    }
  }

  private func applyRunningTunSettings(
    _ settings: TunSettings,
    runtimeOverrides: RuntimeOverrides? = nil,
    reason: String
  ) async throws {
    try await tunRuntimeMutationGate.run { @Sendable [weak self] in
      guard let self else { return }
      try await performRunningTunSettings(
        settings,
        runtimeOverrides: runtimeOverrides,
        reason: reason
      )
    }
  }

  private func performRunningTunSettings(
    _ settings: TunSettings,
    runtimeOverrides: RuntimeOverrides?,
    reason: String
  ) async throws {
    guard runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning else { return }
    var effectiveOverrides = runtimeOverrides ?? runtimeOverridesForSettingsSnapshot(owner: .tunnel)
    effectiveOverrides.tunEnabled = true
    effectiveOverrides.tunSettings = settings
    let materialization = try await materializeTunRuntimeConfig(settings, runtimeOverrides: effectiveOverrides)
    let runtimeConfig = materialization.runtimeConfigURL
    let previouslyAppliedEndpoint = self.settings.appliedRuntimeSettingsSnapshot?.overrides.endpoint
    let controllerIdentityChanged = previouslyAppliedEndpoint.map { $0 != effectiveOverrides.endpoint } ?? false
    var didRestartHelper = false
    if controllerIdentityChanged {
      appendAppLog(
        level: "info",
        message: "\(reason): controller endpoint or secret changed; restarting the helper to verify the new authenticated controller."
      )
      try await restartRunningTunHelper(
        runtimeConfig: runtimeConfig,
        settings: settings,
        runtimeOverrides: effectiveOverrides,
        reason: reason
      )
      activateRuntimeArtifacts(materialization, coreLaunched: true)
      didRestartHelper = true
    } else if let apiClient {
      do {
        try await reloadRuntimeConfig(materialization, using: apiClient)
        appendAppLog(level: "info", message: "\(reason): Mihomo reloaded \(runtimeConfig.path).")
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        appendAppLog(
          level: "warn",
          message: "\(reason): Mihomo reload failed, restarting helper instead: \(UserFacingError.message(for: error))"
        )
        try await restartRunningTunHelper(
          runtimeConfig: runtimeConfig,
          settings: settings,
          runtimeOverrides: effectiveOverrides,
          reason: reason
        )
        activateRuntimeArtifacts(materialization, coreLaunched: true)
        didRestartHelper = true
      }
    } else {
      appendAppLog(level: "warn", message: "\(reason): controller unavailable, restarting helper instead.")
      try await restartRunningTunHelper(
        runtimeConfig: runtimeConfig,
        settings: settings,
        runtimeOverrides: effectiveOverrides,
        reason: reason
      )
      activateRuntimeArtifacts(materialization, coreLaunched: true)
      didRestartHelper = true
    }
    didRestartHelper = try await verifyRunningTunFacts(
      runtimeConfig: runtimeConfig,
      settings: settings,
      runtimeOverrides: effectiveOverrides,
      reason: reason,
      didRestartHelper: didRestartHelper
    )
    if !didRestartHelper {
      try await reconcileTunSystemDNS(for: settings)
    }
    let clientForRuntime: any MihomoAPIControlling
    if controllerIdentityChanged || apiClient == nil {
      clientForRuntime = try MihomoAPIClient(
        baseURL: effectiveOverrides.endpoint.baseURL,
        secret: effectiveOverrides.secret
      )
    } else if let apiClient {
      clientForRuntime = apiClient
    } else {
      throw AppError.helperResponse("TUN controller client is unavailable after applying runtime settings.")
    }
    apiClient = clientForRuntime
    startStreams(client: clientForRuntime, logLevel: effectiveOverrides.logLevel)
    refreshTunDiagnostics(includeExternal: false, runtimeOverrides: effectiveOverrides)
  }

  private func materializeTunRuntimeConfig(
    _ settings: TunSettings,
    runtimeOverrides: RuntimeOverrides? = nil
  ) async throws -> RuntimeConfigMaterializationResult {
    let profile = try requireActiveProfile()
    var runtimeOverrides = runtimeOverrides ?? overrides
    runtimeOverrides.tunEnabled = true
    runtimeOverrides.tunSettings = settings
    return try await generateRuntimeConfig(
      for: profile,
      overrides: runtimeOverrides
    )
  }

  private func restartRunningTunHelper(
    runtimeConfig: URL,
    settings: TunSettings,
    runtimeOverrides: RuntimeOverrides? = nil,
    reason: String
  ) async throws {
    let runtimeOverrides = runtimeOverrides ?? runtimeOverridesForSettingsSnapshot(owner: .tunnel)
    try Task.checkCancellation()
    do {
      let response = try await helperClient.restartTunnel(
        coreURL: bundledCoreURL(),
        configURL: runtimeConfig,
        workDirectory: paths.runtime,
        secret: runtimeOverrides.secret
      )
      try Task.checkCancellation()
      if !response.ok {
        throw AppError.helperResponse(response.userFacingMessage)
      }
      guard response.running else {
        throw AppError.helperResponse("Helper reported restart success but TUN is not running.")
      }
      tunHelperPID = response.pid > 0 ? response.pid : nil
      let version = try await tunnelReadinessProbe.waitUntilReady(api: runtimeOverrides.endpoint)
      appendAppLog(level: "info", message: "\(reason): TUN helper restarted, controller ready with version \(version).")
      try await reconcileTunSystemDNS(for: settings)
      tunnelCoreRunning = true
      tunEnabled = true
      runtimeOwner = .tunnel
      tunHelperStopUnconfirmed = false
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // restartTunnel is destructive: the old helper-owned process may already
      // be gone even when replacement launch/readiness fails. Preserve that
      // uncertainty so the caller performs a safety shutdown instead of
      // continuing to publish a stale Running TUN state.
      tunHelperStopUnconfirmed = true
      throw error
    }
  }

  private func verifyRunningTunFacts(
    runtimeConfig: URL,
    settings: TunSettings,
    runtimeOverrides: RuntimeOverrides,
    reason: String,
    didRestartHelper: Bool
  ) async throws -> Bool {
    var didRestartHelper = didRestartHelper
    let postReloadSnapshot = await routingSnapshotConfirmedByDataPlane(
      inspectTunRuntimeNow(
        includeExternal: false,
        runtimeOverrides: runtimeOverrides
      ),
      runtimeOverrides: runtimeOverrides
    )
    guard postReloadSnapshot.hasRepairableRoutingIssue else {
      return didRestartHelper
    }

    if !didRestartHelper {
      appendAppLog(
        level: "warn",
        message: "\(reason): runtime diagnostics still report \(postReloadSnapshot.repairableRoutingIssueMessage); restarting the helper instead."
      )
      try await restartRunningTunHelper(
        runtimeConfig: runtimeConfig,
        settings: settings,
        runtimeOverrides: runtimeOverrides,
        reason: reason
      )
      didRestartHelper = true
      let postRestartSnapshot = await routingSnapshotConfirmedByDataPlane(
        inspectTunRuntimeNow(
          includeExternal: false,
          runtimeOverrides: runtimeOverrides
        ),
        runtimeOverrides: runtimeOverrides
      )
      if postRestartSnapshot.hasRepairableRoutingIssue {
        tunHelperStopUnconfirmed = true
        throw AppError.helperResponse(
          "\(reason): after restarting the helper, TUN diagnostics still report \(postRestartSnapshot.repairableRoutingIssueMessage)"
        )
      }
      return didRestartHelper
    }

    tunHelperStopUnconfirmed = true
    throw AppError.helperResponse(
      "\(reason): after restarting the helper, TUN diagnostics still report \(postReloadSnapshot.repairableRoutingIssueMessage)"
    )
  }

  func updateNetworkExtensionRoutingSettings(_ settings: NetworkExtensionRoutingSettings) -> Bool {
    if let validationError = settings.validationError {
      lastError = validationError
      return false
    }
    networkExtensionRoutingSettings = settings
    if runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive {
      restart()
    }
    return true
  }

  private func applyNetworkExtensionSystemDNS(
    _ settings: NetworkExtensionRoutingSettings,
    restoreOnFailure: Bool = true
  ) async throws {
    setNetworkExtensionSystemDNSState(.applying)
    do {
      let result = try await systemProxyController.applyDNS(
        servers: settings.effectiveSystemDNSServers,
        restoreOnFailure: restoreOnFailure
      )
      setNetworkExtensionSystemDNSState(.applied(serviceCount: result.appliedServiceCount))
      appendAppLog(
        level: "info",
        message: "NE system DNS override applied to \(result.appliedServiceCount) service(s): \(settings.effectiveSystemDNSServers.joined(separator: ", "))"
      )
    } catch {
      let message = UserFacingError.message(for: error)
      setNetworkExtensionSystemDNSState(.applyFailed(message))
      throw error
    }
  }

  private func applyTunSystemDNS(_ settings: TunSettings, restoreOnFailure: Bool = true) async throws {
    setTunSystemDNSState(.applying)
    do {
      let result = try await systemProxyController.applyDNS(
        servers: settings.effectiveSystemDNSServers,
        restoreOnFailure: restoreOnFailure
      )
      setTunSystemDNSState(.applied(serviceCount: result.appliedServiceCount))
      appendAppLog(
        level: "info",
        message: "TUN system DNS override applied to \(result.appliedServiceCount) service(s): \(settings.effectiveSystemDNSServers.joined(separator: ", "))"
      )
    } catch {
      let message = UserFacingError.message(for: error)
      setTunSystemDNSState(.applyFailed(message))
      throw error
    }
  }

  @discardableResult
  private func restoreNetworkExtensionSystemDNS() async throws -> SystemDNSRestoreResult {
    setNetworkExtensionSystemDNSState(.restoring)
    do {
      let result = try await systemProxyController.restoreDNS()
      setNetworkExtensionSystemDNSState(result.restoredSnapshotCount > 0 ? .restored : .inactive)
      if result.restoredSnapshotCount > 0 {
        appendAppLog(level: "info", message: "NE system DNS restored for \(result.restoredSnapshotCount) service(s).")
      }
      return result
    } catch {
      let message = UserFacingError.message(for: error)
      setNetworkExtensionSystemDNSState(.restoreFailed(message))
      throw error
    }
  }

  @discardableResult
  private func restoreTunSystemDNS() async throws -> SystemDNSRestoreResult {
    setTunSystemDNSState(.restoring)
    do {
      let result = try await systemProxyController.restoreDNS()
      setTunSystemDNSState(result.restoredSnapshotCount > 0 ? .restored : .inactive)
      if result.restoredSnapshotCount > 0 {
        appendAppLog(level: "info", message: "TUN system DNS restored for \(result.restoredSnapshotCount) service(s).")
      }
      return result
    } catch {
      let message = UserFacingError.message(for: error)
      setTunSystemDNSState(.restoreFailed(message))
      throw error
    }
  }

  private func reconcileTunSystemDNS(for settings: TunSettings) async throws {
    if settings.systemDNSOverrideEnabled {
      // A failed multi-service update must not leave a partially rewritten DNS
      // configuration behind. Restore the captured pre-ClashMax snapshot and
      // keep the failure state visible for recovery.
      try await applyTunSystemDNS(settings, restoreOnFailure: true)
    } else if systemProxyController.hasManagedSystemDNSState {
      _ = try await restoreTunSystemDNS()
    } else {
      setTunSystemDNSState(.inactive)
    }
  }

  private func setNetworkExtensionSystemDNSState(_ state: SystemDNSOverrideState) {
    networkExtensionSystemDNSState = state
    networkExtensionController.updateSystemDNSOverrideDiagnostics(
      applied: state.diagnosticsApplied,
      status: state.diagnosticsStatus
    )
  }

  private func setTunSystemDNSState(_ state: SystemDNSOverrideState) {
    tunSystemDNSState = state
  }

  func repairNetworkExtensionDNS() {
    guard !isVisualFixture else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        if runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive {
          if networkExtensionRoutingSettings.systemDNSOverrideEnabled {
            try await applyNetworkExtensionSystemDNS(networkExtensionRoutingSettings, restoreOnFailure: false)
          } else if systemProxyController.hasManagedSystemDNSState {
            _ = try await restoreNetworkExtensionSystemDNS()
          } else {
            setNetworkExtensionSystemDNSState(.inactive)
          }
        } else if systemProxyController.hasManagedSystemDNSState {
          _ = try await restoreNetworkExtensionSystemDNS()
        } else {
          setNetworkExtensionSystemDNSState(.inactive)
        }
        lastError = nil
      } catch {
        lastError = "Could not repair Network Extension DNS settings: \(UserFacingError.message(for: error))"
      }
    }
  }

  func repairTunDNS() {
    guard !isVisualFixture else { return }
    guard !lifecycleStopInFlight, stopTask == nil else { return }
    guard tunRoutingRepairTask == nil else { return }
    guard tunDNSRepairTask == nil else { return }
    let token = UUID()
    tunDNSRepairToken = token
    tunDNSRepairTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if tunDNSRepairToken == token {
          tunDNSRepairTask = nil
          tunDNSRepairToken = nil
        }
      }
      do {
        try await tunRuntimeMutationGate.run { @Sendable [weak self] in
          guard let self else { return }
          try await performTunDNSRepair()
        }
      } catch is CancellationError {
        return
      } catch {
        guard tunDNSRepairToken == token else { return }
        lastError = "Could not repair TUN DNS settings: \(UserFacingError.message(for: error))"
      }
    }
  }

  private func performTunDNSRepair() async throws {
    if runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning {
      let runtimeOverrides = runtimeOverridesForSettingsSnapshot(owner: .tunnel)
      try await reconcileTunSystemDNS(for: runtimeOverrides.tunSettings)
      refreshTunDiagnostics(includeExternal: false, runtimeOverrides: runtimeOverrides)
    } else if systemProxyController.hasManagedSystemDNSState {
      _ = try await restoreTunSystemDNS()
      refreshTunDiagnostics(includeExternal: false)
    } else {
      setTunSystemDNSState(.inactive)
      refreshTunDiagnostics(includeExternal: false)
    }
    lastError = nil
  }

  func repairTunRouting() {
    guard !isVisualFixture else { return }
    guard !lifecycleStopInFlight, stopTask == nil else { return }
    guard runtimeSettingsApplyTask == nil,
          tunSettingsApplyTask == nil,
          tunDNSRepairTask == nil else { return }
    guard tunRoutingRepairTask == nil else { return }
    let token = UUID()
    tunRoutingRepairToken = token
    tunRoutingRepairTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if tunRoutingRepairToken == token {
          tunRoutingRepairToken = nil
        }
        tunRoutingRepairTask = nil
      }
      do {
        try await tunRuntimeMutationGate.run { @Sendable [weak self] in
          guard let self else { return }
          try await performTunRoutingRepair()
        }
      } catch is CancellationError {
        return
      } catch {
        guard tunRoutingRepairToken == token else { return }
        let repairMessage = UserFacingError.message(for: error)
        appendAppLog(level: "warn", message: "TUN routing repair failed: \(repairMessage)")
        // Avoid self-await when safety shutdown cancels and drains other TUN
        // mutations before stopping the helper.
        tunRoutingRepairTask = nil
        tunRoutingRepairToken = nil
        let result = await stopRuntimeCoordinated(.safetyShutdown)
        handleStopResult(result)
        if result.succeeded {
          lastError = "ClashMax stopped TUN safely because the routing repair could not complete. \(repairMessage)"
        } else {
          lastError = "Could not repair TUN routing. \(repairMessage)"
        }
      }
    }
  }

  private func performTunRoutingRepair() async throws {
    if runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning {
      var runtimeOverrides = runtimeOverridesForSettingsSnapshot(owner: .tunnel)
      let settings = runtimeOverrides.tunSettings
      runtimeOverrides.tunEnabled = true
      runtimeOverrides.tunSettings = settings
      try await reconcileTunSystemDNS(for: settings)
      let materialization = try await materializeTunRuntimeConfig(
        settings,
        runtimeOverrides: runtimeOverrides
      )
      let runtimeConfig = materialization.runtimeConfigURL
      var didRestartHelper = false
      if let apiClient {
        do {
          try await reloadRuntimeConfig(materialization, using: apiClient)
          appendAppLog(level: "info", message: "TUN routing repair reloaded \(runtimeConfig.path).")
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          appendAppLog(
            level: "warn",
            message: "TUN routing repair reload failed, restarting helper instead: \(UserFacingError.message(for: error))"
          )
          try await restartRunningTunHelper(
            runtimeConfig: runtimeConfig,
            settings: settings,
            runtimeOverrides: runtimeOverrides,
            reason: "TUN routing repair"
          )
          activateRuntimeArtifacts(materialization, coreLaunched: true)
          didRestartHelper = true
        }
      } else {
        try await restartRunningTunHelper(
          runtimeConfig: runtimeConfig,
          settings: settings,
          runtimeOverrides: runtimeOverrides,
          reason: "TUN routing repair"
        )
        activateRuntimeArtifacts(materialization, coreLaunched: true)
        didRestartHelper = true
      }

      let postReloadSnapshot = await routingSnapshotConfirmedByDataPlane(
        inspectTunRuntimeNow(
          includeExternal: false,
          runtimeOverrides: runtimeOverrides
        ),
        runtimeOverrides: runtimeOverrides
      )
      if !didRestartHelper, postReloadSnapshot.hasRepairableRoutingIssue {
        try await restartRunningTunHelper(
          runtimeConfig: runtimeConfig,
          settings: settings,
          runtimeOverrides: runtimeOverrides,
          reason: "TUN routing repair"
        )
        activateRuntimeArtifacts(materialization, coreLaunched: true)
        didRestartHelper = true
        let postRestartSnapshot = await routingSnapshotConfirmedByDataPlane(
          inspectTunRuntimeNow(
            includeExternal: false,
            runtimeOverrides: runtimeOverrides
          ),
          runtimeOverrides: runtimeOverrides
        )
        if postRestartSnapshot.hasRepairableRoutingIssue {
          throw AppError.helperResponse(
            "After restarting the helper, TUN diagnostics still report \(postRestartSnapshot.repairableRoutingIssueMessage)"
          )
        }
      } else if didRestartHelper, postReloadSnapshot.hasRepairableRoutingIssue {
        throw AppError.helperResponse(
          "After restarting the helper, TUN diagnostics still report \(postReloadSnapshot.repairableRoutingIssueMessage)"
        )
      }
      reloadRuntimeData()
    } else if systemProxyController.hasManagedSystemDNSState {
      _ = try await restoreTunSystemDNS()
      stopTunDiagnostics(clear: true)
    } else {
      setTunSystemDNSState(.inactive)
      stopTunDiagnostics(clear: true)
    }
    lastError = nil
  }

  private func inspectTunRuntimeNow(
    includeExternal: Bool,
    runtimeOverrides: RuntimeOverrides? = nil
  ) async -> TunDiagnosticsSnapshot {
    guard runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning else {
      stopTunDiagnostics(clear: true)
      return .empty
    }
    stopTunDiagnostics(clear: false)
    refreshActiveTunDNSMode()
    return await sampleTunDiagnostics(
      includeExternal: includeExternal, overrides: runtimeOverrides ?? currentRuntimeOverrides, revision: tunDiagnosticsRevision
    )
  }

  private func sampleTunDiagnostics(includeExternal: Bool, overrides: RuntimeOverrides, revision: UInt64) async -> TunDiagnosticsSnapshot {
    let helperStatus = await liveTunHelperStatus(using: helperClient)
    guard !Task.isCancelled else { return .empty }
    let systemProxyState = await sampleLocalSystemProxyState()
    guard !Task.isCancelled else { return .empty }
    let servedPorts: Set<Int> = [overrides.mixedPort]
    let snapshot = await tunRuntimeInspector.inspect(TunRuntimeInspectionConfiguration(
      api: overrides.endpoint, tunSettings: overrides.tunSettings,
      helperPID: helperStatus.pid, helperStatusMessage: helperStatus.message,
      systemDNSState: tunSystemDNSState, systemProxyState: systemProxyState,
      servedLocalProxyPorts: servedPorts, includeExternal: includeExternal
    ))
    if !Task.isCancelled, revision == tunDiagnosticsRevision {
      tunHelperPID = helperStatus.pid
      residualSystemProxyEntries = systemProxyState.residualEntries(servedPorts: servedPorts)
      tunDiagnostics = snapshot
    }
    return snapshot
  }

  /// Second opinion before a routing repair escalates to a helper restart. The repair paths
  /// inspect without external probes because they run on every settings apply, but that cheap
  /// pass cannot tell a dead TUN from a split-routed working one. When a bare route warning is
  /// the sole complaint, this re-inspects once with live probes: if traffic is flowing the check
  /// downgrades to `.info` and the restart is skipped (issue #19). Any other issue is returned
  /// untouched, so the common paths keep paying nothing for the probes.
  private func routingSnapshotConfirmedByDataPlane(
    _ snapshot: TunDiagnosticsSnapshot,
    runtimeOverrides: RuntimeOverrides
  ) async -> TunDiagnosticsSnapshot {
    guard snapshot.needsDataPlaneConfirmation else { return snapshot }
    return await inspectTunRuntimeNow(includeExternal: true, runtimeOverrides: runtimeOverrides)
  }

  private func sampleLocalSystemProxyState() async -> LocalSystemProxyObservation {
    do {
      let entries = try await withTimeout(seconds: 6) { @Sendable [systemProxyController] in
        try await systemProxyController.localProxyEntries()
      }
      return .entries(entries)
    } catch is CancellationError {
      return .notSampled
    } catch {
      return .unavailable(UserFacingError.message(for: error))
    }
  }

  /// Turns off exactly the leftover loopback proxies the last diagnostics pass observed. TUN
  /// routes traffic itself, so a proxy still pointing at a port ClashMax does not serve only
  /// breaks the apps that honor it (issue #19); no helper restart can clear that.
  func disableResidualSystemProxy() {
    guard !isVisualFixture else { return }
    guard !residualSystemProxyEntries.isEmpty, residualSystemProxyDisableTask == nil else { return }
    let entries = residualSystemProxyEntries
    residualSystemProxyDisableInFlight = true
    residualSystemProxyDisableTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        residualSystemProxyDisableTask = nil
        residualSystemProxyDisableInFlight = false
      }
      do {
        let didChange = try await systemProxyController.disableMatchingProxy(
          hosts: Set(entries.map(\.host)),
          ports: Set(entries.map(\.port))
        )
        appendAppLog(
          level: didChange ? "info" : "warn",
          message: didChange
            ? "Disabled residual System Proxy entries: \(entries.map(\.summary).joined(separator: ", "))."
            : "Residual System Proxy entries were already gone: \(entries.map(\.summary).joined(separator: ", "))."
        )
        residualSystemProxyEntries = []
        lastError = nil
        refreshTunDiagnostics(includeExternal: false)
      } catch is CancellationError {
        return
      } catch {
        lastError = "Could not disable the residual System Proxy: \(UserFacingError.message(for: error))"
      }
    }
  }

  private func applySystemProxySettings(_ snapshot: AppliedRuntimeSettingsSnapshot? = nil) async throws {
    try await systemProxy.apply(
      settings: snapshot?.systemProxySettings ?? systemProxySettings,
      mixedPort: snapshot?.overrides.mixedPort ?? overrides.mixedPort
    )
  }

  private func activateSystemProxyGuardIfNeeded(_ snapshot: AppliedRuntimeSettingsSnapshot? = nil) async throws {
    try await systemProxy.activateGuardIfNeeded(
      settings: snapshot?.systemProxySettings ?? systemProxySettings,
      mixedPort: snapshot?.overrides.mixedPort ?? overrides.mixedPort,
      onWarning: { [weak self] warning in
        self?.appendAppLog(level: "warn", message: warning)
        self?.appNotice = AppNotice(
          message: String(format: String(localized: "System Proxy was changed externally: %@"), warning),
          tone: .info
        )
      },
      onError: { [weak self] error in
        self?.lastError = UserFacingError.message(for: error)
      }
    )
  }

  private func stopSystemProxyGuard() {
    systemProxy.stopGuard()
  }

  private func recoverDanglingManagedDNSIfNeeded() async -> String? {
    setNetworkExtensionSystemDNSState(.restoring)
    setTunSystemDNSState(.restoring)
    do {
      let result = try await systemProxyController.restoreDNS()
      let restoredState: SystemDNSOverrideState = result.restoredSnapshotCount > 0 ? .restored : .inactive
      setNetworkExtensionSystemDNSState(restoredState)
      setTunSystemDNSState(restoredState)
      if result.restoredSnapshotCount > 0 {
        appendAppLog(level: "info", message: "Managed system DNS restored from a previous run for \(result.restoredSnapshotCount) service(s).")
      }
    } catch {
      let message = UserFacingError.message(for: error)
      setNetworkExtensionSystemDNSState(.restoreFailed(message))
      setTunSystemDNSState(.restoreFailed(message))
      return "Could not restore managed DNS settings from a previous run: \(message)"
    }
    return nil
  }

  private var shouldStopNetworkExtensionRuntime: Bool {
    runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
      || networkExtensionCoreCrashMessage != nil
  }

  private var shouldRestoreNetworkExtensionDNS: Bool {
    shouldStopNetworkExtensionRuntime && systemProxyController.hasManagedSystemDNSState
  }

  private var shouldRestoreTunDNS: Bool {
    (runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || tunHelperStopUnconfirmed
      || tunHelperPID != nil)
      && systemProxyController.hasManagedSystemDNSState
  }

  private func disableRunningTunBeforeStop() async {
    guard let apiClient else { return }
    do {
      try await withTimeout(seconds: Self.tunControllerCleanupTimeoutSeconds) { @Sendable [apiClient] in
        try await apiClient.setTunEnabled(false)
      }
      appendAppLog(level: "info", message: "Requested Mihomo to disable TUN before stopping the helper.")
    } catch is CancellationError {
      return
    } catch {
      appendAppLog(
        level: "warn",
        message: "Could not disable Mihomo TUN before helper stop: \(UserFacingError.message(for: error))"
      )
    }
  }

  private func stopNetworkExtensionIfNeeded() async -> NetworkExtensionStopCleanupResult {
    var result = NetworkExtensionStopCleanupResult()
    let shouldRestoreDNS = shouldRestoreNetworkExtensionDNS
    guard shouldStopNetworkExtensionRuntime else {
      if shouldRestoreDNS {
        do {
          _ = try await restoreNetworkExtensionSystemDNS()
        } catch {
          result.dnsRestoreError = error
        }
      }
      return result
    }
    do {
      _ = try await networkExtensionController.stopTransparentProxy()
      stopNetworkExtensionDiagnosticsPolling()
      publishNetworkExtensionControllerError()
    } catch {
      result.transparentProxyStopError = error
      return result
    }
    if shouldRestoreDNS {
      do {
        _ = try await restoreNetworkExtensionSystemDNS()
      } catch {
        result.dnsRestoreError = error
      }
    }
    return result
  }

  private func startNetworkExtensionDiagnosticsPolling() {
    networkExtensionDiagnosticsTask?.cancel()
    publishedNetworkExtensionDiagnosticEventIDs = []
    networkExtensionController.refreshDiagnostics()
    publishNetworkExtensionDiagnostics()

    networkExtensionDiagnosticsTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        guard runtimeOwner == .networkExtension || networkExtensionController.vpnStatus.isActive else {
          return
        }
        networkExtensionController.refreshDiagnostics()
        publishNetworkExtensionDiagnostics()
        do {
          try await Task.sleep(nanoseconds: 1_000_000_000)
        } catch {
          return
        }
      }
    }
  }

  private func stopNetworkExtensionDiagnosticsPolling() {
    networkExtensionDiagnosticsTask?.cancel()
    networkExtensionDiagnosticsTask = nil
  }

  private func publishNetworkExtensionDiagnostics() {
    let diagnostics = networkExtensionController.diagnostics
    for event in diagnostics.recentBypasses where publishedNetworkExtensionDiagnosticEventIDs.insert(event.id).inserted {
      appendAppLog(level: "debug", message: networkExtensionDiagnosticLogMessage(prefix: "NE bypass", event: event))
    }
    for event in diagnostics.recentErrors where publishedNetworkExtensionDiagnosticEventIDs.insert(event.id).inserted {
      appendAppLog(level: "error", message: networkExtensionDiagnosticLogMessage(prefix: "NE error", event: event))
    }
    if publishedNetworkExtensionDiagnosticEventIDs.count > 80 {
      let retainedIDs = Set((diagnostics.recentBypasses + diagnostics.recentErrors).map(\.id))
      publishedNetworkExtensionDiagnosticEventIDs = publishedNetworkExtensionDiagnosticEventIDs.intersection(retainedIDs)
    }
  }

  private func networkExtensionDiagnosticLogMessage(prefix: String, event: NetworkExtensionDiagnosticEvent) -> String {
    let context = [
      event.flowProtocol?.displayName,
      event.remoteEndpoint,
      event.sourceAppSigningIdentifier.map { "source=\($0)" },
    ]
    .compactMap(\.self)
    .filter { !$0.isEmpty }
    .joined(separator: " ")
    if !context.isEmpty {
      return "\(prefix): \(event.message) \(context)"
    }
    return "\(prefix): \(event.message)"
  }

  @discardableResult
  private func restoreSystemProxyState(disableWhenNoSnapshot: Bool) async throws -> SystemProxyRestoreResult {
    let appliedSnapshot = settings.appliedRuntimeSettingsSnapshot
    return try await systemProxy.restore(
      settings: appliedSnapshot?.systemProxySettings ?? systemProxySettings,
      mixedPort: appliedSnapshot?.overrides.mixedPort ?? overrides.mixedPort,
      additionalPorts: knownLocalProxyPorts(),
      disableWhenNoSnapshot: disableWhenNoSnapshot
    )
  }

  /// Local proxy ports ClashMax may have pointed System Proxy at across its own
  /// runtimes: the current mixed port, the last applied mixed port, and the
  /// preview runtime port. Residual cleanup must consider all of them so a stale
  /// proxy left on a non-current port — notably the preview port 17890 — is still
  /// detected and disabled instead of being silently "verified" away (issue #19).
  private func knownLocalProxyPorts() -> Set<Int> {
    var ports: Set<Int> = [overrides.mixedPort, Self.previewRuntimeMixedPort]
    if let appliedPort = settings.appliedRuntimeSettingsSnapshot?.overrides.mixedPort {
      ports.insert(appliedPort)
    }
    return ports
  }

  var needsTerminationCleanup: Bool {
    launchConnectionTask != nil || launchRecoveryTask != nil || startTask != nil || previewTask != nil
      || deferredProfileLifecycleCommand != nil
      || lifecycleStopInFlight
      || lifecycleStopTask != nil
      || startInFlight
      || isCoreRunning
      || tunEnabled
      || tunnelCoreRunning
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || tunHelperStopUnconfirmed
      || tunHelperPID != nil
      || runtimeOwner == .networkExtension
      || networkExtensionController.vpnStatus.isActive
      || systemProxyController.hasManagedSystemDNSState
      || systemProxy.needsTerminationCleanup
  }

  @discardableResult
  func prepareForTermination() async -> Bool {
    cancelLaunchConnection()
    discardProfileRestartIntent()
    previewRuntimeRequested = false
    pendingStartAfterStop = nil
    if let lifecycleStopTask {
      _ = await lifecycleStopTask.value
    }
    lifecycleStopInFlight = true
    let activeStartTask = startTask
    activeStartTask?.cancel()
    startTask = nil
    startTaskID = nil
    startInFlight = false
    let activePreviewTask = previewTask
    cancelPendingPreviewRuntimeStart()
    pendingModeTask?.cancel()
    pendingModeTask = nil
    pendingRoutingModeTask?.cancel()
    pendingRoutingModeTask = nil
    stopNetworkEnvironmentMonitoring()
    profileCoordinator.cancelSubscriptionAutoUpdates()
    cancelRuntimeActionTasks()
    cancelTunHelperPreparation(resetState: false)
    _ = await activeStartTask?.result
    _ = await activePreviewTask?.result
    await launchRecoveryTask?.value
    let result = await stopRuntimeCoordinated(.termination)
    handleStopResult(result)
    lifecycleStopInFlight = false
    return result.localCleanupSucceeded
  }

  func enterPreviewRuntime() {
    previewRuntimeRequested = true
    schedulePreviewRuntimeStartIfReady()
  }

  private func schedulePreviewRuntimeStartIfReady(profilePreviewGroups groups: [ProxyGroup]? = nil) {
    guard previewTask == nil else { return }
    guard canStartPreviewRuntime(profilePreviewGroups: groups) else { return }

    previewTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 50_000_000)
      guard let self, !Task.isCancelled else { return }
      guard canStartPreviewRuntime() else {
        previewTask = nil
        return
      }
      try await startPreviewRuntime()
    }
  }

  private func restartPreviewRuntimeIfNeeded(reason: String) {
    guard previewRuntimeRequested, !isRunning, !startInFlight else { return }
    cancelPendingPreviewRuntimeStart()
    previewTask = Task { @MainActor [weak self] in
      guard let self else { return }
      if previewRuntimeActive {
        let result = await leavePreviewRuntimeResult(cancelsPendingStart: false)
        guard result.succeeded else {
          previewTask = nil
          if let message = result.userFacingMessage {
            appendAppLog(level: "debug", message: "Preview runtime restart skipped after \(reason): \(message)")
          }
          return
        }
      }
      guard !Task.isCancelled else {
        previewTask = nil
        return
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
      guard !Task.isCancelled else {
        previewTask = nil
        return
      }
      guard canStartPreviewRuntime() else {
        previewTask = nil
        return
      }
      try await startPreviewRuntime()
    }
  }

  private func canStartPreviewRuntime(profilePreviewGroups groups: [ProxyGroup]? = nil) -> Bool {
    !isVisualFixture && previewRuntimeRequested
      && launchConnectionTask == nil && startTask == nil && !startInFlight
      && !isCoreRunning
      && profileStore.activeProfile != nil
      && readinessIssue == nil
      && !(groups ?? profilePreviewGroups).isEmpty
  }

  private func cancelPendingPreviewRuntimeStart() {
    previewTask?.cancel()
    previewTask = nil
  }

  func leavePreviewRuntime() async {
    previewRuntimeRequested = false
    let activePreviewTask = previewTask
    cancelPendingPreviewRuntimeStart()
    _ = await activePreviewTask?.result
    _ = await leavePreviewRuntimeResult(cancelsPendingStart: false)
  }

  private func leavePreviewRuntimeResult(cancelsPendingStart: Bool = true) async -> RuntimeStopResult {
    var result = RuntimeStopResult()
    if cancelsPendingStart {
      cancelPendingPreviewRuntimeStart()
    }
    guard previewRuntimeActive else {
      previewRuntimeOverrides = nil
      return result
    }
    cancelRuntimeActionTasks()
    stopTunDiagnostics(clear: true)
    runtimeData.flushPendingLogs()
    let networkExtensionStopResult = await stopNetworkExtensionIfNeeded()
    if let error = networkExtensionStopResult.transparentProxyStopError {
      result.networkExtensionStopError = error
      handleStopResult(result)
      return result
    }
    result.networkExtensionDNSRestoreError = networkExtensionStopResult.dnsRestoreError
    apiClient = nil
    cancelRuntimeStreams()
    let coreStopResult = await coreController.stop()
    if let error = coreStopResult.error {
      result.coreStopError = error
      handleStopResult(result)
      return result
    }
    proxyGroups = []
    proxyProviders = []
    previewRuntimeActive = false
    previewRuntimeOverrides = nil
    runtimeOwner = .stopped
    if result.succeeded {
      clearActiveRuntimeArtifacts()
    }
    return result
  }

  private func startPreviewRuntime() async throws {
    defer { previewTask = nil }
    do {
      let profile = try requireActiveProfile()
      let previewOverrides = makePreviewRuntimeOverrides()
      let materialization = try await materializePreviewRuntimeConfig(
        for: profile,
        overrides: previewOverrides
      )
      let runtimeConfig = materialization.runtimeConfigURL
      let client = try runtimeClient(previewOverrides)
      previewRuntimeOverrides = previewOverrides
      previewRuntimeActive = true
      runtimeOwner = .preview
      try Task.checkCancellation()
      try await coreController.startUserMode(
        coreURL: bundledCoreURL(),
        configURL: runtimeConfig,
        workDirectory: paths.runtime,
        api: previewOverrides.endpoint,
        proxyPort: previewOverrides.mixedPort
      )
      activateRuntimeArtifacts(materialization, coreLaunched: true)
      try Task.checkCancellation()
      apiClient = client
      try Task.checkCancellation()
      if profileStore.activeProfileID == profile.id {
        startRuntimeReload(apiClient: client, previewGroupsOnly: true)
      }
      try Task.checkCancellation()
    } catch {
      let stopResult = await coreController.stop()
      if let stopError = stopResult.error {
        if !profileActivationInterrupted { profileCleanupRetryMode = .preview }
        let failure = UserFacingError.message(for: stopError)
        appendAppLog(level: "error", message: failure)
        throw AppError.coreStopFailed(failure)
      }
      previewRuntimeActive = false
      previewRuntimeOverrides = nil
      apiClient = nil
      runtimeOwner = .stopped
      if !(error is CancellationError) {
        appendAppLog(level: "debug", message: "Preview runtime unavailable: \(UserFacingError.message(for: error))")
      }
      throw error
    }
  }

  private func stopRuntimeCoordinated(_ purpose: RuntimeStopPurpose = .userInitiated) async -> RuntimeStopResult {
    if let activeStopTask = stopTask {
      let inFlightPurpose = stopTaskPurpose
      let result = await activeStopTask.value
      if purpose != .settingsApplyRestart,
         inFlightPurpose == .settingsApplyRestart
      {
        stopTask = nil
        stopTaskID = nil
        stopTaskPurpose = nil
        return await runStopRuntimeTask(purpose: purpose)
      }
      guard purpose == .termination,
            inFlightPurpose != .termination,
            result.networkExtensionStopError != nil,
            !result.didRunLocalCleanup,
            needsTerminationCleanup
      else {
        return result
      }
      stopTask = nil
      stopTaskID = nil
      stopTaskPurpose = nil
      return await runStopRuntimeTask(purpose: .termination)
    }
    return await runStopRuntimeTask(purpose: purpose)
  }

  private func runStopRuntimeTask(purpose: RuntimeStopPurpose) async -> RuntimeStopResult {
    let taskID = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self else { return RuntimeStopResult.success }
      return await stopRuntime(purpose: purpose)
    }
    stopTask = task
    stopTaskID = taskID
    stopTaskPurpose = purpose
    let result = await task.value
    if stopTaskID == taskID {
      stopTask = nil
      stopTaskID = nil
      stopTaskPurpose = nil
    }
    return result
  }

  private func handleStopResult(_ result: RuntimeStopResult) {
    guard !result.succeeded, let message = result.userFacingMessage else { return }
    if result.systemProxyRestoreError == nil,
       result.helperStopError == nil,
       result.networkExtensionStopError != nil
    {
      setNetworkExtensionLastError(message)
    } else {
      lastError = message
    }
    appendAppLog(level: "error", message: message)
  }

  private func cancelRuntimeActionTasks(preservingRuntimeSettingsApply: Bool = false) {
    modeUpdateTask?.cancel()
    modeUpdateTask = nil
    modeUpdateToken = nil

    ipv6UpdateTask?.cancel()
    ipv6UpdateTask = nil
    ipv6UpdateToken = nil

    if !preservingRuntimeSettingsApply {
      runtimeSettingsApplyTask?.cancel()
      runtimeSettingsApplyTask = nil
      runtimeSettingsApplyToken = nil
      pendingRuntimeSettingsApplyReason = nil
    }

    invalidateProxySelectionContext()

    proxyDelayTests.cancelAll()

    providerHealthCheckTasks.values.forEach { $0.cancel() }
    providerHealthCheckTasks.removeAll()
    providerHealthCheckTokens.removeAll()
    for id in providerHealthChecksInFlight {
      setProvider(id, healthCheckInFlight: false)
    }

    proxyProviderUpdateTasks.values.forEach { $0.cancel() }
    proxyProviderUpdateTasks.removeAll()
    proxyProviderUpdateTokens.removeAll()
    proxyProviderBatchUpdateTask?.cancel()
    proxyProviderBatchUpdateTask = nil
    proxyProviderBatchUpdateToken = nil
    for id in proxyProviderUpdatesInFlight {
      setProxyProvider(id, updateInFlight: false)
    }

    ruleProviderUpdateTasks.values.forEach { $0.cancel() }
    ruleProviderUpdateTasks.removeAll()
    ruleProviderUpdateTokens.removeAll()
    ruleProviderBatchUpdateTask?.cancel()
    ruleProviderBatchUpdateTask = nil
    ruleProviderBatchUpdateToken = nil
    providerAnalytics.flushPendingAttempts()
    for id in ruleProviderUpdatesInFlight {
      setRuleProvider(id, updateInFlight: false)
    }

    connectionCloseTasks.values.forEach { $0.cancel() }
    connectionCloseTasks.removeAll()
    connectionCloseTokens.removeAll()
    for id in closingConnectionIDs {
      setConnection(id, closing: false)
    }

    closeAllConnectionsTask?.cancel()
    closeAllConnectionsTask = nil
    closeAllConnectionsToken = nil
    closingAllConnections = false

    cancelRuntimeReload()

    tunSettingsApplyTask?.cancel()
    tunSettingsApplyTask = nil
    tunSettingsApplyToken = nil
    pendingTunSettingsApply = nil

    tunDNSRepairTask?.cancel()
    tunDNSRepairTask = nil
    tunDNSRepairToken = nil

    tunRoutingRepairTask?.cancel()
    tunRoutingRepairTask = nil
    tunRoutingRepairToken = nil
  }

  private func stopRuntime(purpose: RuntimeStopPurpose) async -> RuntimeStopResult {
    var result = RuntimeStopResult()
    let helperLaunchRaceWasPossible = tunLaunchInFlight || tunStartAwaitingHelperReply
    let helperStopWasRequired = helperLaunchRaceWasPossible
      || runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || tunHelperStopUnconfirmed
      || tunHelperPID != nil
    let runtimeSettingsApplyToDrain = purpose.preservesRuntimeSettingsApplyTask
      ? nil
      : runtimeSettingsApplyTask
    let tunSettingsApplyToDrain = tunSettingsApplyTask
    let tunDNSRepairToDrain = tunDNSRepairTask
    let tunRoutingRepairToDrain = tunRoutingRepairTask
    cancelRuntimeActionTasks(preservingRuntimeSettingsApply: purpose.preservesRuntimeSettingsApplyTask)
    await runtimeSettingsApplyToDrain?.value
    await tunSettingsApplyToDrain?.value
    await tunDNSRepairToDrain?.value
    await tunRoutingRepairToDrain?.value
    stopTunDiagnostics(clear: true)
    runtimeData.flushPendingLogs()
    let networkExtensionStopResult = await stopNetworkExtensionIfNeeded()
    result.networkExtensionDNSRestoreError = networkExtensionStopResult.dnsRestoreError
    if let error = networkExtensionStopResult.transparentProxyStopError {
      result.networkExtensionStopError = error
      guard purpose.continuesAfterNetworkExtensionStopFailure else {
        return result
      }
    }
    let mustStopTunnelHelper = helperStopWasRequired
      || tunLaunchInFlight
      || tunStartAwaitingHelperReply
      || runtimeOwner == .tunnel
      || tunEnabled
      || tunnelCoreRunning
      || tunHelperStopUnconfirmed
      || tunHelperPID != nil
    let mustRestoreTunDNS = shouldRestoreTunDNS
    if runtimeOwner == .tunnel || tunEnabled || tunnelCoreRunning {
      await disableRunningTunBeforeStop()
    }
    if mustRestoreTunDNS {
      do {
        _ = try await restoreTunSystemDNS()
      } catch {
        result.tunDNSRestoreError = error
      }
    }
    if result.networkExtensionStopError == nil,
       result.networkExtensionDNSRestoreError == nil,
       result.tunDNSRestoreError == nil,
       systemProxyController.hasManagedSystemDNSState
    {
      do {
        let dnsResult = try await systemProxyController.restoreDNS()
        let restoredState: SystemDNSOverrideState = dnsResult.restoredSnapshotCount > 0 ? .restored : .inactive
        setNetworkExtensionSystemDNSState(restoredState)
        setTunSystemDNSState(restoredState)
      } catch {
        result.tunDNSRestoreError = error
      }
    }
    result.didRunLocalCleanup = true
    apiClient = nil
    cancelPublicIPInfoRefresh(clearState: true)
    cancelRuntimeStreams()
    stopNetworkExtensionDiagnosticsPolling()
    let coreStopResult = await coreController.stop()
    if let error = coreStopResult.error {
      result.coreStopError = error
    }
    runtimeData.clearRuntimeCollections()
    if mustStopTunnelHelper {
      let helperRuntimeOverrides = settings.appliedRuntimeSettingsSnapshot?.overrides ?? overrides
      // Only a stop that hands the ports straight to another core needs to see them released; a
      // plain Stop or Quit must not stall on a port some other program legitimately owns.
      let startFollows = pendingStartAfterStop != nil || purpose.isFollowedByStart
      do {
        _ = try await stopTunnelHelperForCleanup(
          verifyLateStart: helperLaunchRaceWasPossible || tunLaunchInFlight || tunStartAwaitingHelperReply
        )
        if startFollows {
          await waitForHelperPortsToRelease(
            ports: [helperRuntimeOverrides.endpoint.port, helperRuntimeOverrides.mixedPort],
            timeout: helperPortReleaseWaitSeconds
          )
        }
      } catch {
        tunHelperStopUnconfirmed = true
        result.helperStopError = error
      }
    }
    tunHelperPID = nil
    tunnelCoreRunning = false
    if mustStopTunnelHelper {
      // Only verify helper state when the helper could actually own a process.
      // `mustStopTunnelHelper` already covers every case the probe can change
      // (tunHelperStopUnconfirmed, a known helper PID, TUN ownership, an
      // in-flight launch). On a System Proxy or NE stop the helper was never
      // involved, and probing it costs a full `bootstrapStatusTimeoutSeconds`
      // XPC round-trip whenever SMAppService reports the daemon `.enabled` but
      // launchd cannot reach it — a stall on every stop, and on the failure
      // cleanup that publishes a start error.
      await updateTunHelperStatusDetail()
    }
    sessionStartedAt = nil
    previewRuntimeActive = false
    previewRuntimeOverrides = nil
    runtimeOwner = .stopped
    networkExtensionCoreCrashMessage = nil
    await refreshProfilePreviewAndWait()
    if systemProxy.needsTerminationCleanup {
      do {
        _ = try await restoreSystemProxyState(disableWhenNoSnapshot: systemProxyEnabled)
      } catch {
        result.systemProxyRestoreError = error
      }
    }
    tunEnabled = false
    if result.succeeded {
      profileCleanupRetryMode = nil
      profileCoordinator.confirmSelectionIfIdle()
      clearActiveRuntimeArtifacts()
      settings.clearAppliedRuntimeSettingsSnapshot()
      runtimeSettingsApplyState = .idle
    }
    if result.succeeded, purpose.schedulesPreviewRestart, profileCoordinator.activatingProfileID == nil {
      schedulePreviewRuntimeStartIfReady()
    }
    return result
  }

  private func cancelPublicIPInfoRefresh(clearState: Bool) {
    publicIP.cancel(clearState: clearState)
  }

  private func requireActiveProfile() throws -> Profile {
    guard let profile = profileStore.activeProfile else {
      throw AppError.noActiveProfile
    }
    return profile
  }

  @discardableResult
  private func refreshProfilePreview() -> Task<Void, Never>? {
    profileCoordinator.refreshPreview()
  }

  private func refreshProfilePreviewAndWait() async {
    await profileCoordinator.refreshPreviewAndWait()
  }

  func waitForProfilePreviewRefresh() async {
    await profileCoordinator.waitForPreviewRefresh()
  }

  private func runtimeAPIClientForProxyAction() -> (any MihomoAPIControlling)? {
    guard canControlRuntimeProxies, let apiClient else {
      publishWarningNotice(proxyRuntimeActionMessage)
      return nil
    }
    return apiClient
  }

  private func invalidateProxySelectionContext() {
    proxyContextID = UUID()
    pendingSelectionRestore.removeAll()
    proxySelectionTasks.values.forEach { $0.cancel() }
    proxySelectionTasks.removeAll()
    proxySelectionTokens.removeAll()
    proxySelectionInFlightGroups.removeAll()
  }

  private func restorePendingProxySelections(
    in groups: [ProxyGroup], providers: [ProxyProvider], client: any MihomoAPIControlling, context: UUID
  ) async throws -> [ProxyGroup] {
    let selectors = groups.filter { $0.allowsManualProxySelection && pendingSelectionRestore[$0.name] != nil }
    let candidates = ResolvedProxyCatalog(groups: selectors, providers: providers).groups
    var attempted: [String: String] = [:]
    for group in candidates {
      guard proxySelectionTokens[group.id] == nil, let desired = pendingSelectionRestore[group.name] else { continue }
      if group.selected == desired {
        pendingSelectionRestore.removeValue(forKey: group.name)
        continue
      }
      guard group.nodes.contains(where: { $0.isSelectable && $0.name == desired }) else { continue }
      do {
        let applied = try await proxySelectionGate.run { @MainActor in
          guard context == self.proxyContextID else { throw CancellationError() }
          guard self.proxySelectionTokens[group.id] == nil, self.pendingSelectionRestore[group.name] == desired else { return false }
          try await client.selectProxy(group: group.name, proxy: desired)
          return true
        }
        guard context == proxyContextID else { throw CancellationError() }
        if applied { attempted[group.name] = desired }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        guard context == proxyContextID else { throw CancellationError() }
        appendAppLog(level: "warn", message: UserFacingError.message(for: error))
      }
    }
    guard !attempted.isEmpty else { return groups }
    let readback = try await client.proxyGroups()
    guard context == proxyContextID, !Task.isCancelled else { throw CancellationError() }
    for (name, desired) in attempted where pendingSelectionRestore[name] == desired {
      if readback.first(where: { $0.name == name })?.selected == desired {
        pendingSelectionRestore.removeValue(forKey: name)
      } else {
        appendAppLog(level: "warn", message: String(format: String(localized: "ClashMax could not switch to %@."), desired))
      }
    }
    return readback
  }

  @discardableResult
  private func beginProxySelection(
    group: ProxyGroup, nodeName: String, client: any MihomoAPIControlling
  ) -> Task<Void, Error> {
    let groupID = group.id
    let profileID = runtimeProxyProfileID
    let previousSelection = group.selected
    let token = UUID()
    proxySelectionTasks[groupID]?.cancel()
    proxySelectionTokens[groupID] = token
    proxySelectionInFlightGroups.insert(groupID)
    let task = Task { @MainActor in
      defer {
        if proxySelectionTokens[groupID] == token {
          proxySelectionTasks[groupID] = nil
          proxySelectionTokens[groupID] = nil
          proxySelectionInFlightGroups.remove(groupID)
        }
      }
      do {
        try await proxySelectionGate.run { @MainActor [self] in
          guard proxySelectionTokens[groupID] == token else { throw CancellationError() }
          try await client.selectProxy(group: group.name, proxy: nodeName)
          guard proxySelectionTokens[groupID] == token else { throw CancellationError() }
          let groups = try await client.proxyGroups()
          guard proxySelectionTokens[groupID] == token, isCoreRunning, !Task.isCancelled else { throw CancellationError() }
          let actual = groups.first { $0.name == group.name }
          proxySelectionRevision &+= 1
          if let index = proxyGroups.firstIndex(where: { $0.id == groupID }) {
            proxyGroups[index].selected = actual?.selected
          } else if let actual {
            proxyGroups.append(actual)
          }
          guard actual?.selected == nodeName else {
            throw ClashMaxIntentError(String(format: String(localized: "ClashMax could not switch to %@."), nodeName))
          }
          pendingSelectionRestore.removeValue(forKey: group.name)
          persistSelectedProxy(groupName: group.name, nodeName: nodeName, profileID: profileID)
          lastError = nil
          reloadRuntimeData()
        }
        guard proxySelectionTokens[groupID] == token, !Task.isCancelled else { throw CancellationError() }
        await refreshAfterProxySelection(groupName: group.name, previousSelection: previousSelection, newSelection: nodeName)
      } catch {
        guard proxySelectionTokens[groupID] == token, !Task.isCancelled else { throw CancellationError() }
        lastError = UserFacingError.message(for: error)
        throw error
      }
    }
    proxySelectionTasks[groupID] = task
    return task
  }

  private func persistSelectedProxy(groupName: String, nodeName: String, profileID: Profile.ID?) {
    previewSelections[groupName] = nodeName
    proxyPreview.saveSelections(for: profileID)
  }

  private func refreshAfterProxySelection(groupName: String, previousSelection: String?, newSelection: String) async {
    guard isRunning, previousSelection != newSelection else { return }
    publicIP.cancel(clearState: true)
    refreshPublicIPInfo(force: true)
    if runtimeOwner == .tunnel || tunnelCoreRunning || tunEnabled {
      clearTunDiagnostics()
      refreshTunDiagnostics()
    }
    guard proxyPageSettings.closesOldConnectionsAfterSwitch, let apiClient else { return }
    let profileID = profileStore.activeProfileID
    let streamToken = runtimeStreamToken
    let selectionToken = proxySelectionTokens[groupName]
    let connectionRevision = connectionReportRevision
    // The connections stream can be idle when its page is closed. Query the core at switch time.
    let report = try? await apiClient.connections()
    guard !Task.isCancelled, isRunning, profileID == profileStore.activeProfileID, streamToken == runtimeStreamToken,
          selectionToken == proxySelectionTokens[groupName]
    else { return }
    if let report, connectionRevision == connectionReportRevision {
      connections = report.connections
    }
    for connection in connections where connection.usesDifferentProxy(than: newSelection, in: groupName) {
      closeConnection(connection)
    }
  }

  private func proxyNodeKey(group: ProxyGroup, node: ProxyNode, testURL: URL = AppConstants.defaultDelayTestURL) -> ProxyNodeKey {
    ProxyNodeKey(
      profileID: profileStore.activeProfileID,
      groupName: group.name,
      nodeName: node.name,
      providerName: node.providerName,
      testURL: testURL
    )
  }

  private func proxyDelayTaskKey(group: ProxyGroup, node: ProxyNode) -> ProxyNodeKey {
    proxyNodeKey(group: group, node: node)
  }

  private func removeConnection(id: ConnectionSnapshot.ID) {
    connectionReportRevision &+= 1
    runtimeData.removeConnection(id: id)
  }

  private func proxyDelayStateMap(from groups: [ProxyGroup]) -> [ProxyNodeKey: ProxyDelayState] {
    proxyDelayTests.delayStateMap(from: groups) { group, node in
      proxyNodeKey(group: group, node: node)
    }
  }

  private func providersPreservingKnownDelayStates(_ providers: [ProxyProvider]) -> [ProxyProvider] {
    proxyDelayTests.providersPreservingKnownDelayStates(
      providers,
      activeProfileID: profileStore.activeProfileID?.uuidString
    )
  }

  private func nativePingHost(for node: ProxyNode) -> String? {
    if let endpoint = proxyEndpoint(from: node) {
      return endpoint.host
    }
    if let providerName = node.providerName,
       let provider = proxyProviders.first(where: { $0.name == providerName }),
       let providerNode = provider.proxies.first(where: { $0.name == node.name }),
       let endpoint = proxyEndpoint(from: providerNode)
    {
      return endpoint.host
    }
    let endpointMaps = [
      proxyEndpointMap(from: proxyProviders),
      proxyEndpointMap(from: profilePreviewGroups),
      proxyEndpointMap(from: proxyGroups),
    ]
    return endpointMaps.lazy.compactMap { $0[node.name]?.host }.first
  }

  private func enrichProxyGroupsWithKnownEndpoints(
    _ groups: [ProxyGroup],
    providers: [ProxyProvider],
    cachedRuntimeGroups: [ProxyGroup]
  ) -> [ProxyGroup] {
    let providerNames = proxyProviderNameMap(from: providers)
    let endpointMaps = [
      proxyEndpointMap(from: providers),
      proxyEndpointMap(from: profilePreviewGroups),
      proxyEndpointMap(from: cachedRuntimeGroups),
    ]
    return groups.map { group in
      var group = group
      group.nodes = group.nodes.map { node in
        guard proxyEndpoint(from: node) == nil,
              let endpoint = endpointMaps.lazy.compactMap({ $0[node.name] }).first
        else {
          if node.providerName == nil, let providerName = providerNames[node.name] {
            var node = node
            node.providerName = providerName
            return node
          }
          return node
        }
        var node = node
        node.serverHost = endpoint.host
        node.serverPort = endpoint.port
        if node.providerName == nil {
          node.providerName = providerNames[node.name]
        }
        return node
      }
      return group
    }
  }

  private func proxyProviderNameMap(from providers: [ProxyProvider]) -> [String: String] {
    var providerNames: [String: String] = [:]
    var ambiguousNames = Set<String>()
    for provider in providers {
      for node in provider.proxies {
        if let existing = providerNames[node.name], existing != provider.name {
          ambiguousNames.insert(node.name)
        } else {
          providerNames[node.name] = provider.name
        }
      }
    }
    for name in ambiguousNames {
      providerNames[name] = nil
    }
    return providerNames
  }

  private func proxyEndpointMap(from providers: [ProxyProvider]) -> [String: ProxyNodeEndpoint] {
    providers.reduce(into: [String: ProxyNodeEndpoint]()) { result, provider in
      for node in provider.proxies {
        guard result[node.name] == nil, let endpoint = proxyEndpoint(from: node) else { continue }
        result[node.name] = endpoint
      }
    }
  }

  private func proxyEndpointMap(from groups: [ProxyGroup]) -> [String: ProxyNodeEndpoint] {
    groups.reduce(into: [String: ProxyNodeEndpoint]()) { result, group in
      for node in group.nodes {
        guard result[node.name] == nil, let endpoint = proxyEndpoint(from: node) else { continue }
        result[node.name] = endpoint
      }
    }
  }

  private func proxyEndpoint(from node: ProxyNode) -> ProxyNodeEndpoint? {
    guard let host = node.serverHost?.trimmingCharacters(in: .whitespacesAndNewlines),
          !host.isEmpty
    else { return nil }
    return ProxyNodeEndpoint(host: host, port: node.serverPort)
  }

  private func syncExternalControllerSettings() {
    settings.syncExternalControllerSettings()
  }

  private var protectedRuntimeArtifactURLs: [URL] {
    activeRuntimeConfigMaterialization?.artifactURLs ?? []
  }

  private func reloadRuntimeConfig(_ materialization: RuntimeConfigMaterializationResult, using client: any MihomoAPIControlling) async throws {
    // Drain selector PUTs to this controller before replacing groups that may reuse their names.
    try await proxySelectionGate.run { @MainActor in
      guard materialization.profileID == self.profileStore.activeProfileID else { throw CancellationError() }
      try await client.reloadConfig(path: materialization.runtimeConfigURL.path, force: true)
      try Task.checkCancellation()
      guard materialization.profileID == self.profileStore.activeProfileID else { throw CancellationError() }
      self.activateRuntimeArtifacts(materialization, coreLaunched: false)
    }
  }

  /// `coreLaunched` is true when this config came with a new core process (start or helper
  /// restart) and false for a hot reload into the running one.
  private func activateRuntimeArtifacts(_ materialization: RuntimeConfigMaterializationResult, coreLaunched: Bool) {
    cancelRuntimeReload()
    invalidateProxySelectionContext()
    runtimeProxyProfileID = materialization.profileID
    if !materialization.usesSharedSelectionCache {
      pendingSelectionRestore = proxyPreview.storedSelections(for: materialization.profileID)
        .filter { !materialization.rawDefaultSelectionGroups.contains($0.key) }
    }
    activeRuntimeConfigMaterialization = materialization
    runtimeData.setProcessRoutePlan(materialization.processRoutePlan)
    if coreLaunched {
      runtimeDiagnostics.recordCoreLaunch()
    }
    runtimeDiagnostics.refreshAppliedConfigFacts(from: materialization.runtimeConfigURL)
    refreshGeoDatabaseInventory()
  }

  /// What can keep a process rule from matching, for the app picker and the quick-rule sheet.
  var processRuleCoverageNotes: [ProcessRuleCoverage.Note] {
    ProcessRuleCoverage.notes(routingMode: proxyRoutingMode, findProcessMode: isRunning ? activeFindProcessMode : nil, plan: runtimeData.processRoutePlan, appliedAt: runtimeData.processRoutesAppliedAt)
  }

  private func clearActiveRuntimeArtifacts() {
    activeRuntimeConfigMaterialization = nil
    runtimeProxyProfileID = nil
    runtimeData.setProcessRoutePlan(.init())
    runtimeDiagnostics.clearRuntimeFacts()
  }

  /// Whether the running config exposes an inbound to the rest of the network (roadmap C3).
  var listenerExposureDiagnostics: ListenerExposureSnapshot {
    ListenerExposureDiagnosticsBuilder.snapshot(for: ListenerExposureInput(
      isCoreRunning: isCoreRunning,
      facts: activeListenerFacts,
      allowLan: currentRuntimeOverrides.allowLan
    ))
  }

  /// What the core's own resolver says about the name in the DNS panel (roadmap A2).
  var dnsResolutionDiagnostics: DNSResolutionSnapshot {
    DNSResolutionDiagnosticsBuilder.snapshot(for: DNSResolutionInput(
      isCoreRunning: isCoreRunning,
      dnsFacts: activeDNSFacts,
      query: dnsResolutionQuery,
      queryType: dnsResolutionQueryType,
      outcome: dnsResolutionOutcome,
      rules: rules
    ))
  }

  var canResolveDNSQuery: Bool {
    guard apiClient != nil, !runtimeDiagnostics.isResolvingDNS else { return false }
    let input = DNSResolutionInput(
      isCoreRunning: isCoreRunning,
      dnsFacts: activeDNSFacts,
      query: dnsResolutionQuery,
      queryType: dnsResolutionQueryType,
      outcome: dnsResolutionOutcome,
      rules: []
    )
    return input.hasQuery && DNSResolutionDiagnosticsBuilder.snapshot(for: input).canQuery
  }

  /// Points the DNS panel at a name and resolves it, so a Connections or Routing row can hand its
  /// own domain over instead of making the user retype it.
  func resolveDNS(for name: String, type: DNSQueryType? = nil) {
    dnsResolutionQuery = name
    if let type {
      dnsResolutionQueryType = type
    }
    resolveDNSQuery()
  }

  /// Asks the running core to resolve the panel's name through its **own** resolver (roadmap A2).
  func resolveDNSQuery() {
    runtimeDiagnostics.resolveDNSQuery(using: apiClient)
  }

  var fakeIPDiagnostics: FakeIPDiagnosticsSnapshot {
    FakeIPDiagnosticsBuilder.snapshot(for: FakeIPDiagnosticsInput(
      isCoreRunning: isCoreRunning,
      dnsFacts: activeDNSFacts,
      coreLaunchedAt: lastCoreLaunchAt,
      lastFlushAt: lastFakeIPFlushAt,
      networkChangedAt: lastNetworkEnvironmentChangeAt,
      profileContentFetchedAt: profileStore.activeProfile?.subscriptionMetadata?.lastFetchedAt
    ))
  }

  var canFlushFakeIPCache: Bool {
    apiClient != nil && !fakeIPFlushInFlight && fakeIPDiagnostics.canFlush
  }

  /// Drops the core's whole fake-ip table (roadmap A3). Cheap and safe — the next DNS query
  /// re-allocates — and the only alternative previously on offer was restarting the core.
  func flushFakeIPCache() {
    guard fakeIPFlushTask == nil, apiClient != nil else { return }
    fakeIPFlushInFlight = true
    fakeIPFlushTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        fakeIPFlushInFlight = false
        fakeIPFlushTask = nil
      }
      guard let apiClient else { return }
      do {
        try await apiClient.flushFakeIPCache()
        guard !Task.isCancelled else { return }
        runtimeDiagnostics.recordFakeIPFlush()
        appendAppLog(level: "info", message: "Flushed the core's fake-ip cache.")
      } catch is CancellationError {
        return
      } catch {
        let message = UserFacingError.message(for: error)
        appendAppLog(level: "warn", message: "Fake-ip cache flush failed: \(message)")
        lastError = "Could not flush the fake-ip cache: \(message)"
      }
    }
  }

  /// Stats the geo databases in the core's working directory (roadmap B5). Safe to call with the
  /// core down — the files outlive it, and their age is exactly what the diagnosis is about.
  func refreshGeoDatabaseInventory() {
    geoDatabases.refreshGeoDatabaseInventory(at: paths.runtime, settings: runtimeGeoDatabaseSettings)
  }

  /// Which geo databases the running config actually references. Unknown while the core is down or
  /// its rule list has not arrived, because an empty rule list must not be read as "no geo rules" —
  /// that is the reading that would let the UI call a silent no-op a successful refresh.
  var geoRuleRequirements: GeoRuleRequirements {
    guard isCoreRunning, !rules.isEmpty else { return .unknown }
    return GeoRuleRequirements.requirements(for: rules)
  }

  var geoDatabaseDiagnostics: GeoDatabaseDiagnosticsSnapshot {
    GeoDatabaseDiagnosticsBuilder.snapshot(for: GeoDatabaseDiagnosticsInput(
      isCoreRunning: isCoreRunning,
      settings: runtimeGeoDatabaseSettings,
      inventory: geoDatabaseInventory,
      requirements: geoRuleRequirements,
      lastUpdateAt: lastGeoDatabaseUpdateAt,
      lastUpdateFailure: lastGeoDatabaseUpdateFailure
    ))
  }

  var canUpdateGeoDatabases: Bool {
    apiClient != nil && !geoDatabaseUpdateInFlight && geoDatabaseDiagnostics.canUpdate
  }

  /// Asks the core to re-download the geo databases (roadmap B5); see
  /// `GeoDatabaseStore.updateGeoDatabases` for how the outcome is judged from the disk.
  func updateGeoDatabases() {
    geoDatabases.updateGeoDatabases(
      at: paths.runtime,
      settings: runtimeGeoDatabaseSettings,
      requirements: geoRuleRequirements,
      apiClient: { [weak self] in self?.apiClient },
      appendAppLog: { [weak self] level, message in self?.appendAppLog(level: level, message: message) },
      reportError: { [weak self] message in self?.lastError = message }
    )
  }

  /// Apply a repair offered by `SnifferDiagnostics` through the ordinary snippet path — preflight,
  /// hot reload, rollback on rejection — so a one-click fix is never a second, weaker way of
  /// changing the runtime (the same reasoning as quick rules in issue #15).
  @discardableResult
  func applySnifferFix(_ fix: SnifferDiagnosticsFix) async -> Bool {
    await runtimeSnippetLibrary.waitForLoad()
    let target = SnifferFixLibrary.targetSnippet(
      in: runtimeSnippetLibrary.snippets,
      activeProfileID: profileStore.activeProfileID
    )
    return await saveRuntimeSnippet(SnifferFixLibrary.adding(fix, to: target))
  }

  /// Answers only "would Mihomo still accept the config?" — every caller gates a mutation on that and
  /// none of them render the inspector, so this deliberately skips building the snapshot's layers,
  /// redacted YAML and line diff. Use `makeEffectiveRuntimeConfigSnapshot` when the payload is needed.
  func preflightEffectiveRuntimeConfig(
    profile: Profile? = nil,
    overrides: RuntimeOverrides? = nil,
    runtimeSnippets: [RuntimeSnippet]? = nil,
    selectionOverrides: [String: String]? = nil,
    runtimeOptions: RuntimeConfigOptions? = nil
  ) async throws {
    let targetProfile = try profile ?? requireActiveProfile()
    let snippets: [RuntimeSnippet]
    if let runtimeSnippets {
      snippets = runtimeSnippets
    } else {
      await runtimeSnippetLibrary.waitForLoad()
      snippets = runtimeSnippetLibrary.snippets(applyingTo: targetProfile.id)
    }
    let resolved = try await resolveEffectiveRuntimeConfigPreflight(
      profile: targetProfile,
      runtimeOptions: runtimeOptions,
      preflight: .requireCore
    )
    let status = try await EffectiveRuntimeConfigBuilder(
      materializer: runtimeConfigMaterializer
    ).validate(
      profile: targetProfile,
      paths: paths,
      overrides: overrides ?? self.overrides,
      selectionOverrides: selectionOverrides ?? proxyPreview.storedSelections(for: targetProfile.id),
      runtimeSnippets: snippets,
      options: resolved.options,
      preflight: resolved.mode
    )
    if case let .failed(message) = status {
      throw AppError.configValidationFailed(message)
    }
  }

  private struct ResolvedEffectiveRuntimeConfigPreflight {
    var mode: EffectiveRuntimeConfigPreflightMode
    var optionalCoreErrorMessage: String?
    var options: RuntimeConfigOptions
  }

  private func resolveEffectiveRuntimeConfigPreflight(
    profile: Profile,
    runtimeOptions: RuntimeConfigOptions?,
    preflight: EffectiveRuntimeConfigValidationIntent
  ) async throws -> ResolvedEffectiveRuntimeConfigPreflight {
    let preflightMode: EffectiveRuntimeConfigPreflightMode
    let optionalCoreErrorMessage: String?
    switch preflight {
    case .disabled:
      optionalCoreErrorMessage = nil
      preflightMode = .disabled
    case .validateOptionalCore:
      do {
        let coreURL = try bundledCoreURL()
        optionalCoreErrorMessage = nil
        preflightMode = .validate(coreURL: coreURL, validator: MihomoRuntimeConfigValidator())
      } catch {
        optionalCoreErrorMessage = UserFacingError.message(for: error)
        preflightMode = .disabled
      }
    case .requireCore:
      optionalCoreErrorMessage = nil
      preflightMode = try .validate(coreURL: bundledCoreURL(), validator: MihomoRuntimeConfigValidator())
    }
    let effectiveRuntimeOptions: RuntimeConfigOptions
    if let runtimeOptions {
      effectiveRuntimeOptions = runtimeOptions
    } else {
      effectiveRuntimeOptions = try await resolvedRuntimeConfigOptions(for: profile)
    }
    return ResolvedEffectiveRuntimeConfigPreflight(
      mode: preflightMode,
      optionalCoreErrorMessage: optionalCoreErrorMessage,
      options: effectiveRuntimeOptions
    )
  }

  private func makeEffectiveRuntimeConfigSnapshot(
    profile: Profile,
    overrides: RuntimeOverrides,
    selectionOverrides: [String: String]? = nil,
    runtimeSnippets: [RuntimeSnippet],
    runtimeOptions: RuntimeConfigOptions? = nil,
    preflight: EffectiveRuntimeConfigValidationIntent
  ) async throws -> EffectiveRuntimeConfigSnapshot {
    let resolved = try await resolveEffectiveRuntimeConfigPreflight(
      profile: profile,
      runtimeOptions: runtimeOptions,
      preflight: preflight
    )
    let preflightMode = resolved.mode
    let optionalCoreErrorMessage = resolved.optionalCoreErrorMessage
    let effectiveRuntimeOptions = resolved.options
    var snapshot = try await EffectiveRuntimeConfigBuilder(
      materializer: runtimeConfigMaterializer
    ).snapshot(
      profile: profile,
      paths: paths,
      overrides: overrides,
      selectionOverrides: selectionOverrides ?? proxyPreview.storedSelections(for: profile.id),
      runtimeSnippets: runtimeSnippets,
      options: effectiveRuntimeOptions,
      preflight: preflightMode
    )
    if let optionalCoreErrorMessage {
      snapshot.preflightStatus = .failed(optionalCoreErrorMessage)
    }
    if preflight == .requireCore, case let .failed(message) = snapshot.preflightStatus {
      throw AppError.configValidationFailed(message)
    }
    return snapshot
  }

  private func effectiveRuntimeSnippets(
    for profileID: Profile.ID,
    draftSnippet: RuntimeSnippet?
  ) async -> [RuntimeSnippet] {
    await runtimeSnippetLibrary.waitForLoad()
    var snippets = runtimeSnippetLibrary.snippets
    if let draftSnippet {
      if let index = snippets.firstIndex(where: { $0.id == draftSnippet.id }) {
        snippets[index] = draftSnippet
      } else {
        snippets.append(draftSnippet)
      }
    }
    return snippets.filter { $0.enabled && $0.applies(to: profileID) }
  }

  private func generateRuntimeConfig(
    for profile: Profile,
    overrides: RuntimeOverrides? = nil,
    options: RuntimeConfigOptions = .default
  ) async throws -> RuntimeConfigMaterializationResult {
    let effectiveOverrides = overrides ?? self.overrides
    var effectiveOptions = options
    effectiveOptions.apply(profile: profile)
    await runtimeSnippetLibrary.waitForLoad()
    effectiveOptions.runtimeSnippets = runtimeSnippetLibrary.snippets(applyingTo: profile.id)
    effectiveOptions = try await resolvedRuntimeConfigOptions(
      for: profile,
      baseOptions: effectiveOptions
    )
    let materialization = try await runtimeConfigMaterializer.materializeResult(
      RuntimeConfigMaterializationRequest(
        profileID: profile.id,
        profileName: profile.name,
        sourcePath: profile.originalConfigPath,
        runtimeConfigURL: paths.runtimeConfigURL(for: profile),
        providerContentURL: paths.runtimeProviderContentURL(for: profile),
        overrides: effectiveOverrides,
        selectionOverrides: proxyPreview.storedSelections(for: profile.id),
        options: effectiveOptions,
        protectedArtifactURLs: protectedRuntimeArtifactURLs
      )
    )
    for note in materialization.normalizationNotes {
      appendAppLog(level: "info", message: "Runtime config: \(note)")
    }
    return materialization
  }

  private func resolvedRuntimeConfigOptions(
    for profile: Profile,
    baseOptions: RuntimeConfigOptions = .default,
    endpointOverrides: [UUID: ResolvedOutboundProxyEndpoint] = [:]
  ) async throws -> RuntimeConfigOptions {
    var options = baseOptions
    if case let .manualProxy(endpointID) = profile.source {
      options.manualProxyEndpoint = if let overridden = endpointOverrides[endpointID] {
        overridden
      } else {
        try await outboundProxyEndpointStore.resolve(id: endpointID)
      }
    }
    if let endpointID = profile.upstreamEndpointID {
      options.upstreamProxyEndpoint = if let overridden = endpointOverrides[endpointID] {
        overridden
      } else {
        try await outboundProxyEndpointStore.resolve(id: endpointID)
      }
    }
    return options
  }

  private func currentRoutingRuntimeConfigOptions() -> RuntimeConfigOptions {
    RuntimeConfigOptions(
      networkExtensionRoutingSettings: proxyRoutingMode == .neProxy ? networkExtensionRoutingSettings : nil,
      existingNEProcessRoutes: activeRuntimeConfigMaterialization?.processRoutePlan.routes ?? []
    )
  }

  private func bundledCoreURL() throws -> URL {
    try bundledCoreURLProvider()
  }

  private static func resolveBundledCoreURL() throws -> URL {
    // The shipping core is a single universal binary. The per-architecture name is
    // only a fallback for working copies that predate the universal merge; it must
    // never win over `mihomo`, or a checkout with a stale Intel-only file left in
    // Resources/Core would run the core under Rosetta.
    let architecture = ProcessInfo.processInfo.machineHardwareName.contains("x86") ? "amd64" : "arm64"
    let candidates = [
      AppConstants.bundledCoreRoot.appendingPathComponent("mihomo"),
      AppConstants.bundledCoreRoot.appendingPathComponent("mihomo-darwin-\(architecture)"),
    ]
    guard let core = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
      throw AppError.missingBundledCore
    }
    return core
  }

  private func startStreams(client: any MihomoAPIControlling, logLevel: String? = nil) {
    cancelRuntimeStreams()
    let token = UUID()
    runtimeStreamToken = token
    let logLevel = logLevel ?? settings.appliedRuntimeSettingsSnapshot?.overrides.logLevel ?? overrides.logLevel
    streamTasks = [
      Task { [weak self] in
        await self?.runTrafficStream(client: client, token: token)
      },
      Task { [weak self] in
        await self?.runMemoryStream(client: client, token: token)
      },
      Task { [weak self] in
        await self?.runLogStream(client: client, logLevel: logLevel, token: token)
      },
      Task { [weak self] in
        await self?.runConnectionStream(client: client, token: token)
      },
    ]
    reloadRuntimeData()
  }

  private func cancelRuntimeStreams() {
    runtimeStreamToken = nil
    runtimeData.dnsLogIndex = ConnectionDNSLogIndex()
    connectionReportRevision &+= 1
    streamTasks.forEach { $0.cancel() }
    streamTasks.removeAll()
  }

  private func shouldKeepRuntimeStreamsRunning(token: UUID) -> Bool {
    runtimeStreamToken == token && isCoreRunning && apiClient != nil
  }

  private func runTrafficStream(client: any MihomoAPIControlling, token: UUID) async {
    while shouldRetryRuntimeStream(token: token) {
      do {
        for try await sample in client.trafficStream() {
          guard !Task.isCancelled else { return }
          appendTrafficSample(sample)
        }
      } catch is CancellationError {
        return
      } catch {
        guard shouldRetryRuntimeStream(token: token) else { return }
      }

      guard shouldRetryRuntimeStream(token: token) else { return }
      clearStaleTrafficSampleDuringReconnect()
      guard await waitBeforeRuntimeStreamReconnect(token: token) else { return }
    }
  }

  /// Mirrors `runTrafficStream`, including the reconnect clear: a memory reading from a core that
  /// has since been replaced is worse than no reading, because nothing on screen says it is stale.
  private func runMemoryStream(client: any MihomoAPIControlling, token: UUID) async {
    while shouldRetryRuntimeStream(token: token) {
      do {
        for try await sample in client.memoryStream() {
          guard !Task.isCancelled else { return }
          runtimeData.appendMemorySample(sample)
        }
      } catch is CancellationError {
        return
      } catch {
        guard shouldRetryRuntimeStream(token: token) else { return }
      }

      guard shouldRetryRuntimeStream(token: token) else { return }
      clearStaleMemorySampleDuringReconnect()
      guard await waitBeforeRuntimeStreamReconnect(token: token) else { return }
    }
  }

  private func runLogStream(client: any MihomoAPIControlling, logLevel: String, token: UUID) async {
    while shouldRetryRuntimeStream(token: token) {
      do {
        for try await entry in client.logStream(level: logLevel) {
          guard !Task.isCancelled else { return }
          if logLevel == "debug" { runtimeData.dnsLogIndex.record(entry) }
          runtimeData.appendLog(entry)
        }
      } catch is CancellationError {
        return
      } catch {
        guard shouldRetryRuntimeStream(token: token) else { return }
      }

      guard await waitBeforeRuntimeStreamReconnect(token: token) else { return }
    }
  }

  private func runConnectionStream(client: any MihomoAPIControlling, token: UUID) async {
    while shouldRetryRuntimeStream(token: token) {
      do {
        for try await report in client.connectionStream(interval: 1000) {
          guard shouldRetryRuntimeStream(token: token) else { return }
          connectionReportRevision &+= 1
          runtimeData.recordTrafficTotals(report.totals)
          await runtimeData.updateConnections(report.connections)
        }
      } catch is CancellationError {
        return
      } catch {
        guard shouldRetryRuntimeStream(token: token) else { return }
      }

      guard shouldRetryRuntimeStream(token: token) else { return }
      // Same reasoning as the memory stream: the totals of a core that has since been replaced
      // would read as this session's.
      connectionReportRevision &+= 1
      runtimeData.clearTrafficTotals()
      guard await waitBeforeRuntimeStreamReconnect(token: token) else { return }
    }
  }

  private func shouldRetryRuntimeStream(token: UUID) -> Bool {
    !Task.isCancelled && shouldKeepRuntimeStreamsRunning(token: token)
  }

  private func waitBeforeRuntimeStreamReconnect(token: UUID) async -> Bool {
    do {
      try await Task.sleep(nanoseconds: Self.runtimeStreamReconnectDelayNanoseconds)
      return shouldRetryRuntimeStream(token: token)
    } catch {
      return false
    }
  }

  private func clearStaleTrafficSampleDuringReconnect() {
    guard runtimeData.trafficSample != .zero else { return }
    runtimeData.appendTrafficSample(.zero)
  }

  private func appendTrafficSample(_ sample: TrafficSample) {
    runtimeData.appendTrafficSample(sample)
  }

  private func clearStaleMemorySampleDuringReconnect() {
    guard runtimeData.memorySample != .zero else { return }
    runtimeData.memorySample = .zero
  }

  private func appendAppLog(level: String, message: String) {
    runtimeData.appendLog(level: level, message: message)
  }

  private func notifySubscriptionUpdateFailure(profileName: String, message: String) {
    guard settings.subscriptionFetchSettings.notifyOnUpdateFailure else { return }
    let content = UNMutableNotificationContent()
    content.title = String(localized: "Subscription Update Failed")
    content.subtitle = profileName
    content.body = message
    let request = UNNotificationRequest(
      identifier: "subscription-update-\(profileName)-\(Date().timeIntervalSince1970)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      UNUserNotificationCenter.current().add(request)
    }
  }

  private func publishStartupDiagnostics(level fallbackLevel: String = "info") {
    for diagnostic in coreController.startupDiagnostics {
      appendAppLog(level: startupDiagnosticLogLevel(for: diagnostic, fallbackLevel: fallbackLevel), message: diagnostic)
    }
    if !coreController.recentCoreLog.isEmpty {
      appendAppLog(level: "error", message: "Core tail: \(coreController.recentCoreLog)")
    }
  }

  private func startupDiagnosticLogLevel(for message: String, fallbackLevel: String) -> String {
    let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if Self.informationalStartupDiagnosticPrefixes.contains(where: { normalized.hasPrefix($0) }) {
      return "info"
    }
    // Issue #33: a port that is mid-release and a relaunch that recovered from it are part of a
    // start that went fine; only the give-up lines below are failures.
    if normalized.hasPrefix("port "), normalized.contains("refuses a bind but nothing accepts") {
      return "info"
    }
    if normalized.hasPrefix("mihomo pid "), normalized.contains("did not exit after sigterm") {
      return "warn"
    }
    if normalized.hasPrefix("mihomo pid "), normalized.contains("could not bind controller port") {
      return "warn"
    }
    if normalized.hasPrefix("retry could not stop the previous core:") {
      return "warn"
    }
    if Self.failureStartupDiagnosticPrefixes.contains(where: { normalized.hasPrefix($0) }) {
      return "error"
    }
    return fallbackLevel
  }

  private static let informationalStartupDiagnosticPrefixes = [
    "validating runtime config:",
    "using mihomo core:",
    "reaping stale clashmax-managed mihomo processes",
    "checking runtime ports:",
    "runtime ports released after",
    "launching mihomo with config:",
    "mihomo launch pid:",
    "mihomo controller ready:",
  ]

  private static let failureStartupDiagnosticPrefixes = [
    "port ",
    "readiness failed:",
    "mixed-port readiness failed:",
    "mihomo exited before controller readiness:",
    "core tail:",
  ]

  private func startupDiagnosticsSummary() -> String {
    var lines = coreController.startupDiagnostics
    if !coreController.recentCoreLog.isEmpty {
      lines.append("Core tail:\n\(coreController.recentCoreLog)")
    }
    return lines.joined(separator: "\n")
  }

  private func mergedPreviewSelections(into groups: [ProxyGroup]) -> [ProxyGroup] {
    proxyPreview.mergedPreviewSelections(into: groups)
  }

  private func loadPreviewSelectionsForActiveProfile() {
    profileCoordinator.loadSelectionsForActiveProfile()
  }

  private func recoverDanglingSystemProxyIfNeeded() async -> String? {
    let snapshot = settings.appliedRuntimeSettingsSnapshot
    do {
      let result = try await systemProxy.restore(
        settings: snapshot?.systemProxySettings ?? systemProxySettings,
        mixedPort: snapshot?.overrides.mixedPort ?? overrides.mixedPort,
        additionalPorts: knownLocalProxyPorts(),
        disableWhenNoSnapshot: false
      )
      if result.didFallbackDisable {
        appendAppLog(level: "info", message: "Cleared stale System Proxy settings left by a previous ClashMax session after restore verification.")
      }
      return nil
    } catch {
      return "Could not verify stale System Proxy settings from a previous ClashMax session: \(UserFacingError.message(for: error))"
    }
  }
}

// MARK: - Subscription audit (roadmap C1)

/// Which profile's audit report the main window is showing.
struct SubscriptionAuditPresentation: Identifiable, Equatable {
  var profileID: Profile.ID
  var id: Profile.ID { profileID }
}

extension AppModel {
  /// Compares a profile's current source with what ClashMax generates from it, stores the report on
  /// the profile, and returns it. The generation uses the user's settings but none of their snippets,
  /// so every difference is a decision about the profile, not something the user wrote.
  @discardableResult
  func auditProfile(
    _ profileID: Profile.ID,
    trigger: SubscriptionAuditReport.Trigger,
    now: Date = Date()
  ) async -> SubscriptionAuditReport? {
    guard let profile = profileStore.profiles.first(where: { $0.id == profileID }) else { return nil }
    if case .manualProxy = profile.source { return nil }
    guard let source = await Self.readDiagnosticText(URL(fileURLWithPath: profile.originalConfigPath)) else {
      return nil
    }
    var auditOverrides = overrides
    auditOverrides.tunEnabled = proxyRoutingMode == .tun
    auditOverrides.tunSettings = tunSettings
    var runtimeYAML: String?
    var failure: String?
    do {
      var options = currentRoutingRuntimeConfigOptions()
      options.apply(profile: profile)
      options = try await resolvedRuntimeConfigOptions(for: profile, baseOptions: options)
      let finalOptions = options
      let profileName = profile.name
      runtimeYAML = try await Task.detached(priority: .userInitiated) {
        try ConfigNormalizer().runtimeConfig(
          from: source,
          providerContentPath: "provider.yaml",
          profileName: profileName,
          overrides: auditOverrides,
          options: finalOptions
        )
      }.value
    } catch {
      failure = UserFacingError.message(for: error)
    }
    let policy = profile.subscriptionProviderOptions.exposedListenerPolicy
    let generatedYAML = runtimeYAML
    let failureMessage = failure
    let report = await Task.detached(priority: .userInitiated) {
      SubscriptionAuditBuilder.build(
        sourceYAML: source,
        runtimeYAML: generatedYAML,
        generationFailure: failureMessage,
        listenerPolicy: profile.isSubscription ? policy : .allowExposed,
        trigger: trigger,
        generatedAt: now
      )
    }.value
    do {
      try await profileStore.recordAudit(report, for: profileID)
    } catch {
      appendAppLog(level: "warn", message: "Could not save the audit report for \(profile.name): \(UserFacingError.message(for: error))")
    }
    return report
  }

  /// After an update the report is never a sheet: a background refresh must not interrupt, and a
  /// manual one already says it finished. What needs a look is announced instead and stays marked
  /// on the profile until it is opened.
  func announceAuditAfterUpdate(_ profileID: Profile.ID, automatic: Bool) async {
    guard let report = await auditProfile(profileID, trigger: automatic ? .automaticUpdate : .updated),
          report.needsAttention,
          let profile = profileStore.profiles.first(where: { $0.id == profileID })
    else { return }
    let message = String(
      format: String(localized: "%@ asks for settings that need your review. Open its audit report from the profile."),
      profile.name
    )
    appendAppLog(level: "warn", message: "Subscription audit for \(profile.name) needs review.")
    if automatic {
      notifySubscriptionAudit(profileName: profile.name, message: message)
    } else {
      publishWarningNotice(message)
    }
  }

  func presentAuditReport(for profileID: Profile.ID) {
    subscriptionAuditPresentation = SubscriptionAuditPresentation(profileID: profileID)
  }

  func acknowledgeAuditReport(for profileID: Profile.ID) {
    Task { @MainActor [weak self] in
      try? await self?.profileStore.acknowledgeAudit(for: profileID)
    }
  }

  /// Roadmap C3: the user's answer to "start the listeners this subscription opens to the network?",
  /// applied through the ordinary provider-options path (preflight, reload, rollback), then audited
  /// again so the report shows the new state.
  @discardableResult
  func setInheritedListenerPolicy(_ policy: InheritedListenerPolicy, for profileID: Profile.ID) async -> Bool {
    guard let profile = profileStore.profiles.first(where: { $0.id == profileID }) else { return false }
    var options = profile.subscriptionProviderOptions
    options.exposedListenerPolicy = policy
    guard await updateSubscriptionProviderOptions(profile, options: options) else { return false }
    await auditProfile(profileID, trigger: profile.subscriptionDiagnostics.latestAudit?.trigger ?? .updated)
    try? await profileStore.acknowledgeAudit(for: profileID)
    return true
  }

  /// Profiles whose newest audit has something unreviewed, for the Status page.
  var profilesNeedingAuditReview: [Profile] {
    profileStore.profiles.filter { $0.subscriptionDiagnostics.latestAudit?.needsAttention == true }
  }

  private func notifySubscriptionAudit(profileName: String, message: String) {
    let content = UNMutableNotificationContent()
    content.title = String(localized: "Subscription Needs Review")
    content.subtitle = profileName
    content.body = message
    let request = UNNotificationRequest(
      identifier: "subscription-audit-\(profileName)-\(Date().timeIntervalSince1970)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      UNUserNotificationCenter.current().add(request)
    }
  }
}

// MARK: - Diagnostic bundle (roadmap A5)

extension AppModel {
  /// Collects everything the diagnostic bundle reports and hands it to the builder, which redacts
  /// it before anything can be shown, copied or written.
  func makeDiagnosticBundle(now: Date = Date()) async -> DiagnosticBundle {
    // The helper holds the core's own output in TUN mode; without this the bundle would carry an
    // empty helper section for exactly the reports that need it (discussion #25).
    await refreshHelperLogsForDiagnostics()
    runtimeData.flushPendingLogs()
    let report = runtimeDiagnosticsReport(now: now)
    let profile = profileStore.activeProfile

    var snapshot = effectiveRuntimeConfigSnapshotForActiveProfile
    var snapshotFailure: String?
    if snapshot == nil, let profile {
      do {
        snapshot = try await makeEffectiveRuntimeConfigSnapshot(
          profile: profile,
          overrides: overrides,
          runtimeSnippets: effectiveRuntimeSnippets(for: profile.id, draftSnippet: nil),
          preflight: .disabled
        )
      } catch {
        snapshotFailure = UserFacingError.message(for: error)
      }
    }

    let materialization = isRunning ? activeRuntimeConfigMaterialization : nil
    let loadedYAML = await Self.readDiagnosticText(materialization?.runtimeConfigURL)
    let providerContent = await Self.readDiagnosticText(materialization?.providerContentURL)
    let profileSource = await Self.readDiagnosticText(profile.map { URL(fileURLWithPath: $0.originalConfigPath) })

    let config: DiagnosticBundleConfigSource
    if let materialization, let loadedYAML {
      config = .loadedByCore(yaml: loadedYAML, path: materialization.runtimeConfigURL.path)
    } else if let profile, let snapshot {
      config = .generated(yaml: snapshot.redactedFinalYAML, profileName: profile.name)
    } else if profile == nil {
      config = .unavailable("no active profile is selected, so there is no runtime config to show")
    } else {
      config = .unavailable("the effective config could not be generated: \(snapshotFailure ?? "unknown error")")
    }

    let runningCore: String? = if isRunning, case let .running(version) = coreController.status {
      version ?? "running, version not reported"
    } else {
      nil
    }
    let lastAppliedPolicyName = lastAppliedNetworkPolicyID.flatMap { id in
      networkPolicySettings.rules.first { $0.id == id }?.name
    }

    let input = DiagnosticBundleInput(
      generatedAt: now,
      versions: .current(bundledCore: bundledCoreInfo.version, runningCore: runningCore),
      report: report,
      config: config,
      dnsOverride: snapshot?.dnsOverride,
      sniffer: snapshot?.sniffer,
      runningCoreSniffing: isRunning ? activeSnifferSettings.map(\.isSniffingEnabled) : nil,
      dnsResolution: dnsResolutionDiagnostics,
      aiServiceReport: lastAIServiceReport,
      network: DiagnosticBundleNetwork(
        wiFi: currentNetwork,
        savedPolicyCount: networkPolicySettings.rules.count,
        autoApplyEnabled: networkPolicySettings.autoApplyEnabled,
        lastAppliedPolicyName: lastAppliedPolicyName,
        policyStatus: networkPolicyStatusMessage,
        lastNetworkChange: lastNetworkEnvironmentChangeAt
      ),
      logs: runtimeData.logs,
      coreProcessOutput: coreController.recentCoreLog,
      secrets: diagnosticSecrets(providerContentPath: materialization?.providerContentURL?.path),
      credentialSourceYAMLs: [profileSource, providerContent].compactMap(\.self)
        + profileStore.profiles.map(\.subscriptionProviderOptions.runtimeMergeYAML).filter { !$0.isEmpty }
    )
    // Parsing a large subscription for its credentials takes long enough to stall the UI.
    return await Task.detached(priority: .userInitiated) {
      DiagnosticBundleBuilder.build(input)
    }.value
  }

  /// Every value the app holds as a secret, for the redactor that guards both the bundle and the
  /// copied diagnostics report.
  func diagnosticSecrets(providerContentPath: String? = nil) -> DiagnosticBundleSecrets {
    var ssids = networkPolicySettings.rules.map(\.ssid)
    ssids.append(contentsOf: [currentNetwork.ssid, networkPolicyRestoreSnapshot?.ssid].compactMap(\.self))
    return DiagnosticBundleSecrets(
      controllerSecrets: [overrides.secret, currentRuntimeOverrides.secret, previewRuntimeOverrides?.secret]
        .compactMap(\.self),
      subscriptionURLs: profileStore.profiles.compactMap(profileStore.subscriptionURLString(for:)),
      ssids: ssids,
      publicIPAddresses: [publicIPInfoState.info?.ipAddress].compactMap(\.self),
      providerContentPaths: [providerContentPath].compactMap(\.self),
      // A panel that authenticates by header carries the account token there, not in the URL.
      otherSecrets: profileStore.profiles.flatMap { $0.subscriptionProviderOptions.requestHeaders.map(\.value) },
      homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
    )
  }

  private nonisolated static func readDiagnosticText(_ url: URL?) async -> String? {
    guard let url else { return nil }
    return await Task.detached(priority: .userInitiated) {
      try? String(contentsOf: url, encoding: .utf8)
    }.value
  }
}

// MARK: - Shortcuts (roadmap B3)

/// The in-process surface the Shortcuts actions drive. Each awaited entry point runs the same code
/// path as the control in the app, so an action reports what actually happened instead of opening a
/// `clashmax://` URL and returning before anything ran.
extension AppModel: ClashMaxIntentControlling {
  var intentLifecyclePhase: ClashMaxIntentLifecyclePhase {
    if profileCoordinator.activatingProfileID != nil || deferredProfileLifecycleCommand != nil
      || startTask != nil || startInFlight || lifecycleStopInFlight || stopTask != nil
      || pendingStartAfterStop != nil || tunLaunchInFlight || tunStartAwaitingHelperReply
    {
      return .transitioning
    }
    switch dashboardRuntimeState {
    case .running:
      return .running(session: sessionStartedAt)
    case .starting:
      return .transitioning
    case let .crashed(message):
      return .crashed(message)
    case .stopped, .blocked:
      return canStopRuntime ? .stopIncomplete : .stopped
    }
  }

  var intentStartBlocker: String? {
    if profileStore.activeProfile == nil {
      return String(localized: "No active profile selected.")
    }
    if (try? bundledCoreURL()) == nil {
      return AppError.missingBundledCore.description
    }
    return nil
  }

  var intentTunHelperStage: HelperSetupStage {
    let stage = HelperSetupPolicy.stage(
      locationIssue: installLocationInspector.locationIssue,
      serviceStatus: helperClient.serviceStatus,
      failureMessage: initialTunHelperPromptFailure
    )
    if stage == .ready, tunHelperPreparationState.isFailure {
      return .failed(tunHelperPreparationState.message)
    }
    return stage
  }

  var intentProfiles: [ClashMaxIntentProfile] {
    profileStore.profiles.map { profile in
      ClashMaxIntentProfile(id: profile.id, name: profile.name, isActive: profile.id == profileCoordinator.confirmedProfileID)
    }
  }

  var intentProxyGroups: [ProxyGroup] {
    isRunning ? visibleProxyGroups : []
  }

  func prepareTunHelperForIntent() async -> String? {
    if tunHelperPreparationState.isReady { return nil }
    return await probeAuthorizedTunHelper(requireStopped: false)
  }

  private func probeAuthorizedTunHelper(requireStopped: Bool) async -> String? {
    tunHelperPreparationState = .checking
    // Unlike prepareForTunnelStart, this probe never registers or repairs the service.
    let state = await helperClient.currentPreparationState(requireStopped: requireStopped)
    guard !Task.isCancelled else {
      if tunHelperPreparationState == .checking { tunHelperPreparationState = .idle }
      return nil
    }
    applyTunHelperPreparationState(state)
    return state.isReady ? nil : state.message
  }

  func setSystemProxyEnabledForIntent(_ enabled: Bool) async throws {
    clearNetworkPolicyRestoreSnapshotForUserChange()
    do {
      try await applySystemProxyEnabledState(enabled)
    } catch {
      lastError = UserFacingError.message(for: error)
      throw error
    }
  }

  func setProxyRoutingModeForIntent(_ mode: ProxyRoutingMode) async throws {
    clearNetworkPolicyRestoreSnapshotForUserChange()
    pendingRoutingModeTask?.cancel()
    pendingRoutingModeTask = nil
    guard proxyRoutingMode != mode else { return }
    appNotice = nil
    let shouldRestart = isRunning || startTask != nil || startInFlight
    if mode != .systemProxy, systemProxyEnabled {
      stopSystemProxyGuard()
      let switched = await leaveSystemProxyThenApplyRoutingMode(
        mode,
        shouldRestart: shouldRestart,
        preserveNetworkPolicyRestoreSnapshotOnRestart: false
      )
      guard switched else {
        throw ClashMaxIntentError(lastError ?? String(localized: "Could not turn off the System Proxy."))
      }
      return
    }
    applyProxyRoutingModeTransition(
      to: mode,
      shouldRestart: shouldRestart,
      preserveNetworkPolicyRestoreSnapshotOnRestart: false
    )
  }

  func selectProfileForIntent(id: Profile.ID) async throws -> ProfileActivationResult {
    guard let profile = profileStore.profiles.first(where: { $0.id == id }) else {
      throw ClashMaxIntentError(String(localized: "That profile no longer exists in ClashMax."))
    }
    do {
      let result = try await profileCoordinator.selectProfile(profile)
      lastError = nil
      return result
    } catch {
      lastError = UserFacingError.message(for: error)
      throw error
    }
  }

  /// The running-core half of `selectProxy`, awaited. Offline selection is deliberately not
  /// offered: a Shortcut that "selects" a node on a stopped core changes nothing it can observe.
  func selectProxyForIntent(groupName: String, nodeName: String) async throws {
    guard isRunning, let apiClient else {
      throw ClashMaxIntentError(String(localized: "ClashMax is not running. Start it before selecting a node."))
    }
    guard let group = visibleProxyGroups.first(where: { $0.name == groupName }) else {
      throw ClashMaxIntentError(String(format: String(localized: "The running profile has no proxy group named %@."), groupName))
    }
    try await beginProxySelection(group: group, nodeName: nodeName, client: apiClient).value
  }

  func updateAllSubscriptionsForIntent() async -> SubscriptionUpdateBatchReport {
    await profileCoordinator.updateAllSubscriptionsReporting()
  }

  func applyCurrentNetworkPolicyForIntent() async -> NetworkPolicyApplyOutcome {
    await applyMatchingNetworkPolicyForCurrentNetworkAndWait()
  }
}

private struct ProxyNodeEndpoint {
  var host: String
  var port: Int?
}

@MainActor
protocol LoginItemManaging: AnyObject {
  var status: SMAppService.Status { get }
  func register() throws
  func unregister() async throws
  func openSystemSettingsLoginItems()
}

enum LaunchAtLoginRepairPolicy {
  static func shouldAttemptRepair(desired: Bool, status: SMAppService.Status) -> Bool {
    guard desired else { return false }
    switch status {
    case .notRegistered, .notFound:
      return true
    case .enabled, .requiresApproval:
      return false
    @unknown default:
      return false
    }
  }
}

final class MainAppLoginItemService: LoginItemManaging {
  private let service: SMAppService

  init(service: SMAppService = .mainApp) {
    self.service = service
  }

  var status: SMAppService.Status {
    service.status
  }

  func register() throws {
    try service.register()
  }

  func unregister() async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      service.unregister { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  func openSystemSettingsLoginItems() {
    SMAppService.openSystemSettingsLoginItems()
  }
}

private extension ProcessInfo {
  var machineHardwareName: String {
    var systemInfo = utsname()
    uname(&systemInfo)
    let mirror = Mirror(reflecting: systemInfo.machine)
    return mirror.children.reduce(into: "") { result, element in
      guard let value = element.value as? Int8, value != 0 else { return }
      result.append(Character(UnicodeScalar(UInt8(value))))
    }
  }
}

extension UTType {
  static var clashMaxBackup: UTType {
    UTType(filenameExtension: "clashmax-backup") ?? .json
  }

  static var yaml: UTType {
    UTType(filenameExtension: "yaml") ?? .text
  }

  static var yml: UTType {
    UTType(filenameExtension: "yml") ?? .text
  }
}

private extension [ProxyGroup] {
  func preservingKnownDelayStates(_ knownStates: [ProxyNodeKey: ProxyDelayState], profileID: Profile.ID?) -> [ProxyGroup] {
    map { group in
      var group = group
      group.nodes = group.nodes.map { node in
        let key = ProxyNodeKey(
          profileID: profileID,
          groupName: group.name,
          nodeName: node.name,
          providerName: node.providerName
        )
        guard let state = knownStates[key] else {
          return node
        }
        var node = node
        node.delayState = state
        if let delay = state.measuredDelay, node.delay == nil {
          node.delay = delay
        }
        return node
      }
      return group
    }
  }
}
