import AppKit
import Foundation

enum ProfileActivationMode {
  case running, preview, stopped
}

@MainActor
@Observable
final class ProfileCoordinator {
  private(set) var isAddingSubscription = false
  private(set) var updatingProfileIDs: Set<Profile.ID> = []
  private(set) var message: String?
  /// Set when the last provider-options mutation was reverted because the runtime rejected it. The
  /// coordinator's `message` is cleared by the failure path above it, so without this flag the
  /// rollback would reach the user as a bare error and their edit would look like it vanished
  /// (issue #15).
  private(set) var didRollBackLastProviderOptions = false

  private(set) var activatingProfileID: Profile.ID?
  @ObservationIgnored private var profileChangeTail: Task<Void, Never>?
  private var needsConfirmedStop = false
  @ObservationIgnored private var previousConfirmedProfile: Profile?
  var confirmedProfileID: Profile.ID? {
    activatingProfileID == nil && !needsConfirmedStop ? profileStore.activeProfileID : nil
  }

  private let profileStore: ProfileStore
  private let proxyPreview: ProxyPreviewStore
  private let subscriptionScheduler: SubscriptionAutoUpdateScheduler
  @ObservationIgnored private var hooks = ProfileCoordinatorHooks()

  init(
    profileStore: ProfileStore,
    proxyPreview: ProxyPreviewStore,
    subscriptionAutoUpdateRetryDelay: TimeInterval = 15 * 60
  ) {
    self.profileStore = profileStore
    self.proxyPreview = proxyPreview
    subscriptionScheduler = SubscriptionAutoUpdateScheduler(retryDelay: subscriptionAutoUpdateRetryDelay)
  }

  func configureRuntimeHooks(
    automaticSubscriptionUpdatesEnabled: @escaping () -> Bool,
    subscriptionUpdateSettings: @escaping () -> SubscriptionFetchSettings,
    subscriptionFetchOptions: @escaping (Profile?) async throws -> SubscriptionFetchOptions,
    preflightValidator: @escaping () -> any SubscriptionProfilePreflightValidating,
    reloadActiveRuntimeConfigIfNeeded: @escaping (Profile.ID, String) async throws -> Void,
    appendAppLog: @escaping (String, String) -> Void,
    notifySubscriptionUpdateFailure: @escaping (String, String) -> Void,
    clearRuntimeProxyGroups: @escaping () -> Void,
    auditAfterUpdate: @escaping (Profile.ID, Bool) async -> Void = { _, _ in }
  ) {
    hooks = ProfileCoordinatorHooks(
      automaticSubscriptionUpdatesEnabled: automaticSubscriptionUpdatesEnabled,
      subscriptionUpdateSettings: subscriptionUpdateSettings,
      subscriptionFetchOptions: subscriptionFetchOptions,
      preflightValidator: preflightValidator,
      reloadActiveRuntimeConfigIfNeeded: reloadActiveRuntimeConfigIfNeeded,
      appendAppLog: appendAppLog,
      notifySubscriptionUpdateFailure: notifySubscriptionUpdateFailure,
      clearRuntimeProxyGroups: clearRuntimeProxyGroups,
      auditAfterUpdate: auditAfterUpdate
    )
  }

  func configureRuntimeHooks(
    prepareProfileActivation: @escaping () async throws -> ProfileActivationMode,
    startProfileRuntime: @escaping (ProfileActivationMode) async throws -> Void
  ) {
    hooks.prepareProfileActivation = prepareProfileActivation
    hooks.startProfileRuntime = startProfileRuntime
  }

  // Keep the save, runtime transition and any recovery in request order across suspension points.
  private func enqueueProfileChange<T: Sendable>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
    let previous = profileChangeTail
    let task = Task { @MainActor in
      await previous?.value
      return try await operation()
    }
    profileChangeTail = Task { _ = await task.result }
    return try await task.value
  }

  func confirmSelectionIfIdle() {
    guard activatingProfileID == nil else { return }
    needsConfirmedStop = false
    previousConfirmedProfile = nil
  }

  func waitForProfileChanges() async {
    await profileChangeTail?.value
  }

  func importProfile(_ save: @escaping @MainActor () async throws -> Profile) async throws -> Profile {
    try await enqueueProfileChange {
      let profile = try await save()
      do {
        _ = try await self.activate(profile)
        return profile
      } catch {
        throw AppError.profileActivationFailed(String(
          format: String(localized: "Saved %@. Select it in Profiles to retry activation. %@"),
          profile.name, UserFacingError.message(for: error)
        ))
      }
    }
  }

  @discardableResult
  func importLocalProfile(from url: URL) async throws -> Profile {
    let profile = try await importProfile {
      try await self.profileStore.importLocalConfig(from: url, activate: false)
    }
    message = "Imported profile \(profile.name)."
    return profile
  }

  @discardableResult
  func addSubscription(
    name: String = "",
    url: URL,
    displayNameHint: String? = nil,
    providerOptions: SubscriptionProviderOptions = .default,
    updatePolicy: SubscriptionUpdatePolicy = .default,
    upstreamEndpointID: UUID? = nil,
    session: URLSession = .shared,
    fetchOptions: SubscriptionFetchOptions = SubscriptionFetchOptions(),
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator(),
    onImported: ((Profile) -> Void)? = nil
  ) async throws -> Profile? {
    guard !isAddingSubscription else { return nil }
    isAddingSubscription = true
    message = nil
    defer { isAddingSubscription = false }

    let profile = try await importProfile {
      let profile = try await self.profileStore.addSubscription(
        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
        url: url,
        displayNameHint: displayNameHint,
        providerOptions: providerOptions,
        updatePolicy: updatePolicy,
        upstreamEndpointID: upstreamEndpointID,
        session: session,
        fetchOptions: fetchOptions,
        preflightValidator: preflightValidator,
        activate: false
      )
      onImported?(profile)
      self.rescheduleSubscriptionAutoUpdates()
      return profile
    }
    message = "Added subscription \(profile.name)."
    return profile
  }

  func updateActiveSubscription(
    session: URLSession = .shared,
    fetchOptions: SubscriptionFetchOptions = SubscriptionFetchOptions(),
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator()
  ) async throws -> Bool {
    guard let profile = profileStore.activeProfile else { return false }
    return try await updateSubscription(
      profile,
      session: session,
      fetchOptions: fetchOptions,
      preflightValidator: preflightValidator
    )
  }

  @discardableResult
  func updateSubscription(
    _ profile: Profile,
    session: URLSession = .shared,
    fetchOptions: SubscriptionFetchOptions = SubscriptionFetchOptions(),
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator()
  ) async throws -> Bool {
    let updated = try await updateSubscriptionWithoutPostActions(
      profile,
      session: session,
      fetchOptions: fetchOptions,
      preflightValidator: preflightValidator
    )
    await refreshPreviewAndWait()
    rescheduleSubscriptionAutoUpdates()
    return updated
  }

  @discardableResult
  func updateSubscriptionSource(
    _ profile: Profile,
    url: URL,
    displayNameHint: String? = nil,
    session: URLSession = .shared,
    fetchOptions: SubscriptionFetchOptions = SubscriptionFetchOptions(),
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator()
  ) async throws -> Bool {
    guard profile.isSubscription else {
      throw AppError.invalidProfileConfig("Only subscription profiles can update their source URL.")
    }
    guard !updatingProfileIDs.contains(profile.id) else { return false }

    setProfile(profile.id, updating: true)
    message = nil
    defer { setProfile(profile.id, updating: false) }

    try await profileStore.updateSubscriptionSource(
      profile,
      url: url,
      displayNameHint: displayNameHint,
      session: session,
      fetchOptions: fetchOptions,
      preflightValidator: preflightValidator
    )
    let name = profileStore.profiles.first { $0.id == profile.id }?.name ?? profile.name
    message = "Updated subscription source for \(name)."
    await refreshPreviewAndWait()
    loadSelectionsForActiveProfile()
    try await hooks.reloadActiveRuntimeConfigIfNeeded(
      profile.id,
      "Subscription source updated: Mihomo reloaded"
    )
    rescheduleSubscriptionAutoUpdates()
    return true
  }

  @discardableResult
  func updateSubscriptionSourceAndProviderOptions(
    _ profile: Profile,
    url: URL,
    displayNameHint: String? = nil,
    options: SubscriptionProviderOptions,
    session: URLSession = .shared,
    fetchOptions: SubscriptionFetchOptions = SubscriptionFetchOptions(),
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator()
  ) async throws -> Bool {
    guard profile.isSubscription else {
      throw AppError.invalidProfileConfig("Only subscription profiles can update their source URL.")
    }
    guard !updatingProfileIDs.contains(profile.id) else { return false }

    setProfile(profile.id, updating: true)
    message = nil
    defer { setProfile(profile.id, updating: false) }

    try await profileStore.updateSubscriptionSourceAndProviderOptions(
      profile,
      url: url,
      displayNameHint: displayNameHint,
      options: options,
      session: session,
      fetchOptions: fetchOptions,
      preflightValidator: preflightValidator
    )
    let name = profileStore.profiles.first { $0.id == profile.id }?.name ?? profile.name
    message = "Updated subscription source and provider options for \(name)."
    await refreshPreviewAndWait()
    loadSelectionsForActiveProfile()
    try await hooks.reloadActiveRuntimeConfigIfNeeded(
      profile.id,
      "Subscription source and provider options updated: Mihomo reloaded"
    )
    rescheduleSubscriptionAutoUpdates()
    return true
  }

  func renameActiveProfile(to name: String) async throws {
    guard let profile = profileStore.activeProfile else { return }
    try await renameProfile(profile, to: name)
  }

  func renameProfile(_ profile: Profile, to name: String) async throws {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      throw AppError.invalidProfileConfig("Profile name cannot be empty.")
    }
    try await profileStore.rename(profile, to: trimmedName)
    message = "Renamed profile to \(trimmedName)."
    await refreshPreviewAndWait()
  }

  func resetSubscriptionName(_ profile: Profile) async throws {
    try await profileStore.resetSubscriptionName(profile)
    if let name = profileStore.profiles.first(where: { $0.id == profile.id })?.name {
      message = "Restored subscription name to \(name)."
    }
    await refreshPreviewAndWait()
  }

  func updateSubscriptionProviderOptions(
    _ profile: Profile,
    options: SubscriptionProviderOptions,
    preflightValidator: any SubscriptionProfilePreflightValidating = NoopSubscriptionProfilePreflightValidator()
  ) async throws {
    guard profile.isSubscription else {
      throw AppError.invalidProfileConfig("Only subscription profiles can update provider options.")
    }
    didRollBackLastProviderOptions = false
    let previousOptions = profileStore.profiles.first(where: { $0.id == profile.id })?.subscriptionProviderOptions
      ?? profile.subscriptionProviderOptions
    try await profileStore.updateSubscriptionProviderOptions(
      profile,
      options: options,
      preflightValidator: preflightValidator
    )
    message = "Updated provider options for \(profile.name)."
    if profile.id == profileStore.activeProfileID {
      do {
        await refreshPreviewAndWait()
        try await hooks.reloadActiveRuntimeConfigIfNeeded(
          profile.id,
          "Subscription provider options updated: Mihomo reloaded"
        )
      } catch {
        do {
          try await profileStore.updateSubscriptionProviderOptions(
            profile,
            options: previousOptions,
            preflightValidator: NoopSubscriptionProfilePreflightValidator()
          )
          await refreshPreviewAndWait()
          didRollBackLastProviderOptions = true
          message = "Rolled back provider options for \(profile.name) after runtime reload failed."
          hooks.appendAppLog("warn", "Rolled back provider options for \(profile.name) after runtime reload failed.")
        } catch {
          hooks.appendAppLog("error", "Provider options rollback failed for \(profile.name): \(UserFacingError.message(for: error))")
        }
        throw error
      }
    }
    rescheduleSubscriptionAutoUpdates()
  }

  func deleteActiveProfile() async throws {
    try await enqueueProfileChange {
      if let profile = self.profileStore.activeProfile {
        try await self.performDelete(profile)
      }
    }
  }

  func deleteProfile(_ profile: Profile) async throws {
    try await enqueueProfileChange { try await self.performDelete(profile) }
  }

  private func performDelete(_ profile: Profile) async throws {
    if profileStore.activeProfileID == profile.id {
      let replacement = profileStore.profiles.first { $0.id != profile.id }
      _ = try await activate(replacement, deleting: profile)
    } else {
      try await profileStore.delete(profile)
    }
    message = "Deleted profile \(profile.name)."
    proxyPreview.storeSelections([:], for: profile.id)
    loadSelectionsForActiveProfile()
    rescheduleSubscriptionAutoUpdates()
  }

  func selectProfile(_ profile: Profile) async throws -> ProfileActivationResult {
    try await enqueueProfileChange { try await self.activate(profile) }
  }

  private func activate(_ target: Profile?, deleting removedProfile: Profile? = nil) async throws -> ProfileActivationResult {
    if let target, !profileStore.profiles.contains(where: { $0.id == target.id }) {
      throw ProfileStoreError.profileNotFound
    }
    let previous = needsConfirmedStop ? previousConfirmedProfile : profileStore.activeProfile
    guard profileStore.activeProfileID != target?.id || needsConfirmedStop else { return .alreadyActive }

    activatingProfileID = target?.id ?? profileStore.activeProfileID
    defer { activatingProfileID = nil }
    let mode = try await hooks.prepareProfileActivation()
    needsConfirmedStop = false
    previousConfirmedProfile = nil
    do {
      try await applySelection(target)
      if target != nil {
        try await hooks.startProfileRuntime(mode)
      }
      if let removedProfile {
        do {
          try await profileStore.delete(removedProfile)
        } catch {
          if target != nil { _ = try await hooks.prepareProfileActivation() }
          throw error
        }
      }
    } catch {
      // The target might still own the process. Keep its selection until a later stop confirms cleanup.
      if case AppError.coreStopFailed = error {
        needsConfirmedStop = true
        previousConfirmedProfile = previous
        throw error
      }
      let failure = UserFacingError.message(for: error)
      do {
        try await applySelection(previous)
        if previous != nil, !(error is CancellationError), mode != .stopped {
          try await hooks.startProfileRuntime(mode)
        }
      } catch let recoveryError {
        if case AppError.coreStopFailed = recoveryError {
          needsConfirmedStop = true
          previousConfirmedProfile = previous
        }
        let summary: String
        if needsConfirmedStop {
          summary = String(localized: "Could not confirm that the runtime stopped.")
        } else {
          summary = String(localized: "The runtime is stopped.")
        }
        if profileStore.activeProfileID != previous?.id {
          needsConfirmedStop = true
          previousConfirmedProfile = previous
        }
        throw AppError.profileActivationFailed(String(
          format: String(localized: "%@ Previous profile recovery failed. %@ %@"),
          failure, UserFacingError.message(for: recoveryError), summary
        ))
      }
      if error is CancellationError || mode == .stopped || previous == nil { throw error }
      let restored = mode == .running
        ? String(localized: "The previous profile is running again.")
        : String(localized: "The previous profile preview is running again.")
      throw AppError.profileActivationFailed("\(restored) \(failure)")
    }
    return mode == .running ? .restarted : .selected
  }

  private func applySelection(_ profile: Profile?) async throws {
    try await profileStore.select(profile)
    hooks.clearRuntimeProxyGroups()
    loadSelectionsForActiveProfile()
    await refreshPreviewAndWait()
  }

  func clearMessage() {
    message = nil
  }

  private func setProfile(_ id: Profile.ID, updating isUpdating: Bool) {
    var ids = updatingProfileIDs
    if isUpdating {
      ids.insert(id)
    } else {
      ids.remove(id)
    }
    updatingProfileIDs = ids
  }

  func refreshPreview() -> Task<Void, Never>? {
    proxyPreview.refreshPreview(for: profileStore.activeProfile)
  }

  func refreshPreviewAndWait() async {
    await refreshPreview()?.value
  }

  func waitForPreviewRefresh() async {
    await proxyPreview.waitForRefresh()
  }

  func loadSelectionsForActiveProfile() {
    proxyPreview.loadSelections(for: profileStore.activeProfileID)
  }

  func rescheduleSubscriptionAutoUpdates(now: Date = Date()) {
    let settings = hooks.subscriptionUpdateSettings()
    subscriptionScheduler.reschedule(
      now: now,
      profiles: profileStore.profiles,
      automaticUpdatesEnabled: hooks.automaticSubscriptionUpdatesEnabled(),
      settings: settings,
      runDueUpdates: { [weak self] in
        await self?.runDueSubscriptionAutoUpdates(cancelScheduledTask: false)
      }
    )
    Task { @MainActor [weak self] in
      guard let self else { return }
      await profileStore.updateSubscriptionNextUpdateDates(
        subscriptionScheduler.nextUpdateDates(in: profileStore.profiles, now: now, settings: settings)
      )
    }
  }

  func updateDueSubscriptions() {
    Task { @MainActor [weak self] in
      await self?.runDueSubscriptionAutoUpdates(forceDueOnly: true)
    }
  }

  func updateAllSubscriptions() {
    Task { @MainActor [weak self] in
      await self?.runDueSubscriptionAutoUpdates(forceAll: true)
    }
  }

  /// The same forced update as `updateAllSubscriptions`, awaited, with what happened to each
  /// profile — so a Shortcuts action can report it instead of returning before anything ran
  /// (roadmap B3).
  func updateAllSubscriptionsReporting() async -> SubscriptionUpdateBatchReport {
    await runDueSubscriptionAutoUpdates(forceAll: true)
  }

  func cancelSubscriptionAutoUpdates() {
    subscriptionScheduler.cancel()
  }

  @discardableResult
  private func updateSubscriptionWithoutPostActions(
    _ profile: Profile,
    session: URLSession,
    fetchOptions: SubscriptionFetchOptions,
    preflightValidator: any SubscriptionProfilePreflightValidating,
    trigger: SubscriptionUpdateTrigger = .manual
  ) async throws -> Bool {
    guard profile.isSubscription else {
      throw AppError.invalidProfileConfig("Only subscription profiles can be updated.")
    }
    guard !updatingProfileIDs.contains(profile.id) else { return false }

    setProfile(profile.id, updating: true)
    message = nil
    defer { setProfile(profile.id, updating: false) }

    let startedAt = Date()
    try? await profileStore.markSubscriptionUpdateStarted(profileID: profile.id, at: startedAt)
    do {
      try await profileStore.updateSubscription(
        profile,
        session: session,
        fetchOptions: fetchOptions,
        preflightValidator: preflightValidator
      )
      let finishedAt = Date()
      let current = profileStore.profiles.first { $0.id == profile.id } ?? profile
      try? await profileStore.markSubscriptionUpdateSucceeded(
        profileID: profile.id,
        trigger: trigger,
        at: finishedAt,
        nextUpdateAt: subscriptionScheduler.updateDate(
          for: current,
          now: finishedAt,
          settings: hooks.subscriptionUpdateSettings()
        )
      )
      let name = profileStore.profiles.first { $0.id == profile.id }?.name ?? profile.name
      message = "Updated subscription \(name)."
      // Roadmap C1: every update is audited; what needs a look is announced, never a sheet.
      await hooks.auditAfterUpdate(profile.id, trigger == .automatic)
      return true
    } catch {
      let failedAt = Date()
      let current = profileStore.profiles.first { $0.id == profile.id } ?? profile
      let backoffUntil = subscriptionScheduler.failureBackoffDate(
        for: current,
        now: failedAt,
        settings: hooks.subscriptionUpdateSettings()
      )
      try? await profileStore.markSubscriptionUpdateFailed(
        profileID: profile.id,
        trigger: trigger,
        message: UserFacingError.message(for: error),
        failureKind: SubscriptionUpdateFailureKind.classify(error),
        at: failedAt,
        backoffUntil: backoffUntil,
        nextUpdateAt: backoffUntil,
        fetchDiagnostics: (error as? SubscriptionFetchError)?.diagnostics
      )
      throw error
    }
  }

  @discardableResult
  private func runDueSubscriptionAutoUpdates(
    forceDueOnly: Bool = false,
    forceAll: Bool = false,
    cancelScheduledTask: Bool = true
  ) async -> SubscriptionUpdateBatchReport {
    if cancelScheduledTask {
      subscriptionScheduler.cancel()
    } else {
      subscriptionScheduler.clearScheduledTask()
    }
    var report = SubscriptionUpdateBatchReport()
    guard forceDueOnly || forceAll || hooks.automaticSubscriptionUpdatesEnabled() else { return report }

    let now = Date()
    let settings = hooks.subscriptionUpdateSettings()
    let dueProfiles = forceAll
      ? profileStore.profiles.filter(\.isSubscription)
      : subscriptionScheduler.dueProfiles(from: profileStore.profiles, now: now, settings: settings)
    guard !dueProfiles.isEmpty else {
      rescheduleSubscriptionAutoUpdates(now: now)
      return report
    }

    var shouldRefreshPreview = false
    for profile in dueProfiles {
      do {
        let updated = try await updateSubscriptionWithoutPostActions(
          profile,
          session: .shared,
          fetchOptions: hooks.subscriptionFetchOptions(profile),
          preflightValidator: hooks.preflightValidator(),
          trigger: cancelScheduledTask ? .manual : .automatic
        )
        if updated {
          report.updated.append(profileStore.profiles.first { $0.id == profile.id }?.name ?? profile.name)
          hooks.appendAppLog("info", "Auto-updated subscription \(profile.name).")
          shouldRefreshPreview = shouldRefreshPreview || profile.id == profileStore.activeProfileID
        } else {
          report.skipped.append(profile.name)
          try? await profileStore.markSubscriptionUpdateFailed(
            profileID: profile.id,
            trigger: cancelScheduledTask ? .manual : .automatic,
            message: "Skipped because another update is already running.",
            failureKind: .skipped,
            at: Date(),
            backoffUntil: now.addingTimeInterval(60),
            nextUpdateAt: now.addingTimeInterval(60)
          )
        }
      } catch {
        report.failed.append(.init(profileName: profile.name, message: UserFacingError.message(for: error)))
        hooks.appendAppLog(
          "warn",
          "Could not auto-update subscription \(profile.name): \(UserFacingError.message(for: error))"
        )
        hooks.notifySubscriptionUpdateFailure(profile.name, UserFacingError.message(for: error))
      }
    }

    if shouldRefreshPreview {
      await refreshPreviewAndWait()
      loadSelectionsForActiveProfile()
    }
    rescheduleSubscriptionAutoUpdates()
    return report
  }
}

/// What one "update all subscriptions" pass did, profile by profile.
struct SubscriptionUpdateBatchReport: Equatable, Sendable {
  struct Failure: Equatable, Sendable {
    var profileName: String
    var message: String
  }

  var updated: [String] = []
  /// Skipped because an update of the same profile was already running.
  var skipped: [String] = []
  var failed: [Failure] = []

  var isEmpty: Bool {
    updated.isEmpty && skipped.isEmpty && failed.isEmpty
  }
}

typealias ProfileOperationsStore = ProfileCoordinator

private struct ProfileCoordinatorHooks {
  var automaticSubscriptionUpdatesEnabled: () -> Bool = { false }
  var subscriptionUpdateSettings: () -> SubscriptionFetchSettings = { .default }
  var subscriptionFetchOptions: (Profile?) async throws -> SubscriptionFetchOptions = {
    _ in SubscriptionFetchOptions()
  }

  var preflightValidator: () -> any SubscriptionProfilePreflightValidating = {
    NoopSubscriptionProfilePreflightValidator()
  }

  var reloadActiveRuntimeConfigIfNeeded: (Profile.ID, String) async throws -> Void = { _, _ in }
  var appendAppLog: (String, String) -> Void = { _, _ in }
  var notifySubscriptionUpdateFailure: (String, String) -> Void = { _, _ in }
  var clearRuntimeProxyGroups: () -> Void = {}
  var auditAfterUpdate: (Profile.ID, Bool) async -> Void = { _, _ in }
  var prepareProfileActivation: () async throws -> ProfileActivationMode = { .stopped }
  var startProfileRuntime: (ProfileActivationMode) async throws -> Void = { _ in }
}

@MainActor
private final class SubscriptionAutoUpdateScheduler {
  private let initialRetryDelay: TimeInterval
  private var task: Task<Void, Never>?

  init(retryDelay: TimeInterval) {
    initialRetryDelay = retryDelay
  }

  func cancel() {
    task?.cancel()
    task = nil
  }

  func clearScheduledTask() {
    task = nil
  }

  func reschedule(
    now: Date,
    profiles: [Profile],
    automaticUpdatesEnabled: Bool,
    settings: SubscriptionFetchSettings,
    runDueUpdates: @escaping () async -> Void
  ) {
    cancel()
    guard automaticUpdatesEnabled,
          let nextUpdateAt = nextWakeDate(in: profiles, now: now, settings: settings)
    else {
      return
    }

    let delay = max(1, nextUpdateAt.timeIntervalSince(now))
    task = Task { @MainActor in
      do {
        try await Task.sleep(nanoseconds: Self.nanoseconds(for: delay))
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await runDueUpdates()
    }
  }

  func dueProfiles(from profiles: [Profile], now: Date, settings: SubscriptionFetchSettings) -> [Profile] {
    profiles.filter { profile in
      guard let updateAt = updateDate(for: profile, now: now, settings: settings) else { return false }
      return updateAt <= now
    }
  }

  func nextUpdateDates(
    in profiles: [Profile],
    now: Date,
    settings: SubscriptionFetchSettings
  ) -> [Profile.ID: Date?] {
    profiles.reduce(into: [Profile.ID: Date?]()) { result, profile in
      guard profile.isSubscription else { return }
      result[profile.id] = updateDate(for: profile, now: now, settings: settings)
    }
  }

  func updateDate(for profile: Profile, now: Date, settings: SubscriptionFetchSettings) -> Date? {
    guard profile.isSubscription,
          let intervalMinutes = profile.subscriptionUpdatePolicy.effectiveIntervalMinutes(
            remoteIntervalMinutes: profile.subscriptionMetadata?.updateIntervalMinutes,
            globalDefaultMinutes: settings.defaultUpdateIntervalMinutes
          )
    else { return nil }

    let baseDate = (profile.subscriptionMetadata?.lastFetchedAt ?? profile.updatedAt)
      .addingTimeInterval(TimeInterval(intervalMinutes * 60))
    if let backoffDate = profile.subscriptionUpdateStatus.backoffUntil,
       backoffDate > now,
       baseDate <= now
    {
      return backoffDate
    }
    return baseDate
  }

  func failureBackoffDate(for profile: Profile, now: Date, settings: SubscriptionFetchSettings) -> Date {
    let failureCount = max(1, profile.subscriptionUpdateStatus.consecutiveFailures + 1)
    let multiplier = pow(2.0, Double(min(failureCount - 1, 8)))
    let cappedSeconds = min(initialRetryDelay * multiplier, TimeInterval(settings.retryCapMinutes * 60))
    return now.addingTimeInterval(cappedSeconds)
  }

  private func nextWakeDate(in profiles: [Profile], now: Date, settings: SubscriptionFetchSettings) -> Date? {
    let nextProfileUpdate = profiles
      .compactMap { updateDate(for: $0, now: now, settings: settings) }
      .min()
    let backgroundWake = now.addingTimeInterval(TimeInterval(settings.backgroundCheckIntervalMinutes * 60))
    guard let nextProfileUpdate else { return backgroundWake }
    return min(nextProfileUpdate, backgroundWake)
  }

  private static func nanoseconds(for seconds: TimeInterval) -> UInt64 {
    UInt64(max(0, seconds) * 1_000_000_000)
  }
}
