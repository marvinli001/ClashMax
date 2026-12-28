import AppKit
@testable import ClashMax
import Observation
import ServiceManagement
import SwiftUI
import XCTest
import Yams

@MainActor
final class DashboardRuntimeStateTests: XCTestCase {
  private static let proxyRoutingModeDefaultsKey = "io.github.clashmax.proxyRoutingMode"
  private static let systemProxySettingsDefaultsKey = "io.github.clashmax.systemProxySettings"
  private static let runtimeSettingsDefaultsKey = "io.github.clashmax.runtimeSettings"
  private static let tunSettingsDefaultsKey = "io.github.clashmax.tunSettings"
  private static let tunDNSDefaultsVersionKey = "io.github.clashmax.tunDNSDefaultsVersion"
  private static let networkExtensionRoutingSettingsDefaultsKey = "io.github.clashmax.networkExtensionRoutingSettings"
  private static let delayTestSettingsDefaultsKey = "io.github.clashmax.delayTestSettings"
  private static let proxyPageSettingsDefaultsKey = "io.github.clashmax.proxyPageSettings"
  private static let externalControllerSettingsDefaultsKey = "io.github.clashmax.externalControllerSettings"

  override func setUp() {
    super.setUp()
    do {
      try Self.installFakeBundledCoreForAppModelTests()
    } catch {
      XCTFail("Could not install fake bundled core for AppModel tests: \(error)")
    }
    Self.clearSharedRoutingDefaults()
  }

  override func tearDown() {
    Self.clearSharedRoutingDefaults()
    super.tearDown()
  }

  func testNoActiveProfileBlocksDashboard() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )

    guard case let .blocked(reason) = model.dashboardRuntimeState else {
      XCTFail("Expected dashboard to be blocked without an active profile.")
      return
    }

    XCTAssertEqual(reason, String(localized: "No active profile selected."))
  }

  func testVisualFixtureNeverWarmsARealPreviewCore() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let source = paths.appSupport.appendingPathComponent("fixture.yaml")
    try Self.writeProxyConfig(named: "Example", to: source)
    _ = try await store.importLocalConfig(from: source)
    var bundledCoreLookups = 0
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: PersistedSettingsStore.autoConnectOnLaunchDefaultsKey)
    let model = AppModel(
      paths: paths,
      isVisualFixture: true,
      profileStore: store,
      coreController: .visualFixture(status: .stopped),
      defaults: defaults,
      bundledCoreURLProvider: {
        bundledCoreLookups += 1
        throw AppError.missingBundledCore
      }
    )
    model.profilePreviewGroups = [ProxyGroup(name: "Example", type: "select", selected: "DIRECT", nodes: [ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true)])]
    model.handleProcessLaunch(event: nil, warmupAllowed: true)
    XCTAssertNil(model.launchConnectionTask)
    model.warmPreviewRuntimeOnLaunch()
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertEqual(bundledCoreLookups, 0)
    XCTAssertEqual(model.coreController.status, .stopped)
    XCTAssertFalse(model.previewRuntimeActive)
  }

  func testEffectiveRuntimePreviewResolvesProfileUpstreamAndRedactsEndpointPassword() async throws {
    let paths = try Self.makeRuntimePaths()
    let sourceURL = paths.appSupport.appendingPathComponent("upstream-preview.yaml")
    try """
    proxies:
      - name: Node
        type: ss
        server: node.example
        port: 443
        cipher: aes-128-gcm
        password: node-secret
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Node, DIRECT]
    rules:
      - MATCH,Proxy
    """.write(to: sourceURL, atomically: true, encoding: .utf8)

    let secrets = InMemorySecretStore()
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Office upstream",
      kind: .http,
      host: "upstream.example",
      port: 8443,
      authentication: OutboundProxyAuthentication(username: "alice"),
      httpOptions: OutboundProxyHTTPOptions(
        tlsEnabled: true,
        serverName: "upstream.example"
      )
    )
    try await endpointStore.add(endpoint, password: "endpoint-preview-secret")

    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let imported = try await profileStore.importLocalConfig(from: sourceURL)
    try await profileStore.updateUpstreamEndpoint(for: imported, endpointID: endpoint.id)
    let profile = try XCTUnwrap(profileStore.profiles.first)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "never-matched"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )

    await model.waitForOutboundProxyEndpointLoad()
    XCTAssertEqual(profileStore.activeProfileID, profile.id)
    // The inspector preview is the only surface that builds a full snapshot; the mutation preflight
    // deliberately validates without producing one.
    await model.refreshEffectiveRuntimeConfigPreview()
    guard case let .loaded(snapshot) = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected a loaded effective config, got \(model.effectiveRuntimeConfigState)")
    }
    XCTAssertEqual(snapshot.preflightStatus, .passed)

    XCTAssertTrue(snapshot.layers.contains { $0.id == "upstream-proxy" && $0.isActive })
    XCTAssertTrue(snapshot.redactedFinalYAML.contains("dialer-proxy"))
    XCTAssertTrue(snapshot.redactedFinalYAML.contains("__clashmax_outbound_"))
    XCTAssertTrue(snapshot.redactedFinalYAML.contains("<redacted>"))
    XCTAssertFalse(snapshot.redactedFinalYAML.contains("endpoint-preview-secret"))
    XCTAssertFalse(snapshot.diffRows.contains { $0.text.contains("endpoint-preview-secret") })
  }

  func testAddManualProxyProfileAtomicallyCreatesSharedEndpointAndProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let secrets = InMemorySecretStore()
    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "never-matched"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Manual SOCKS",
      kind: .socks5,
      host: "127.0.0.1",
      port: 1080
    )

    let didAdd = await model.addManualProxyProfile(
      endpoint: endpoint,
      password: nil,
      profileName: "Manual route"
    )

    XCTAssertTrue(didAdd, model.lastError ?? "manual profile creation returned false")
    let storedEndpoints = try await endpointStore.endpoints()
    XCTAssertEqual(storedEndpoints, [endpoint])
    let profile = try XCTUnwrap(profileStore.profiles.first)
    XCTAssertEqual(profile.name, "Manual route")
    XCTAssertEqual(profile.source, .manualProxy(endpointID: endpoint.id))
    XCTAssertEqual(profileStore.activeProfileID, profile.id)
    XCTAssertEqual(model.outboundProxyEndpoints, [endpoint])
  }

  func testSetProfileUpstreamCanBindAndDisableSharedEndpoint() async throws {
    let paths = try Self.makeRuntimePaths()
    let sourceURL = paths.appSupport.appendingPathComponent("bind-upstream.yaml")
    try """
    proxies:
      - { name: Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """.write(to: sourceURL, atomically: true, encoding: .utf8)
    let secrets = InMemorySecretStore()
    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let profile = try await profileStore.importLocalConfig(from: sourceURL)
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Shared HTTP",
      kind: .http,
      host: "upstream.example",
      port: 8080
    )
    try await endpointStore.add(endpoint, password: nil)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "never-matched"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )

    let didBind = await model.setUpstreamEndpoint(endpoint.id, for: profile)
    XCTAssertTrue(didBind, model.lastError ?? "upstream binding returned false")
    XCTAssertEqual(profileStore.profiles.first?.upstreamEndpointID, endpoint.id)

    let updated = try XCTUnwrap(profileStore.profiles.first)
    let didDisable = await model.setUpstreamEndpoint(nil, for: updated)
    XCTAssertTrue(didDisable, model.lastError ?? "upstream disable returned false")
    XCTAssertNil(profileStore.profiles.first?.upstreamEndpointID)
  }

  func testDeleteOutboundEndpointReportsReferencingProfiles() async throws {
    let paths = try Self.makeRuntimePaths()
    let secrets = InMemorySecretStore()
    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Referenced",
      kind: .socks5,
      host: "127.0.0.1",
      port: 1080
    )
    try await endpointStore.add(endpoint, password: nil)
    _ = try await profileStore.addManualProxyProfile(name: "Manual reference", endpointID: endpoint.id)
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      defaults: Self.makeIsolatedDefaults()
    )

    let didDelete = await model.deleteOutboundProxyEndpoint(endpoint.id)

    XCTAssertFalse(didDelete)
    XCTAssertTrue(model.lastError?.contains("Manual reference") == true)
    let storedEndpoints = try await endpointStore.endpoints()
    XCTAssertEqual(storedEndpoints, [endpoint])
  }

  func testEditingActiveEndpointRestoresMetadataAndRuntimeAfterReloadFailure() async throws {
    let paths = try Self.makeRuntimePaths()
    let sourceURL = paths.appSupport.appendingPathComponent("endpoint-rollback.yaml")
    try """
    proxies:
      - { name: Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """.write(to: sourceURL, atomically: true, encoding: .utf8)
    let secrets = InMemorySecretStore()
    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let imported = try await profileStore.importLocalConfig(from: sourceURL)
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Rollback upstream",
      kind: .socks5,
      host: "old.example",
      port: 1080
    )
    try await endpointStore.add(endpoint, password: nil)
    try await profileStore.updateUpstreamEndpoint(for: imported, endpointID: endpoint.id)
    let profile = try XCTUnwrap(profileStore.profiles.first)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessages: ["reload rejected", nil]
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "never-matched"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    var edited = endpoint
    edited.host = "new.example"

    let didUpdate = await model.updateOutboundProxyEndpoint(edited, password: nil)

    XCTAssertFalse(didUpdate)
    let restoredEndpoint = try await endpointStore.resolve(id: endpoint.id)
    let reloadRequestCount = await client.reloadRequestPaths().count
    XCTAssertEqual(restoredEndpoint.endpoint.host, "old.example")
    XCTAssertEqual(reloadRequestCount, 2)
    XCTAssertTrue(model.lastError?.contains("reload rejected") == true)
  }

  func testAddingSubscriptionShowsLoadingUntilRequestFinishes() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = AppModel(paths: paths, profileStore: store, bundledCoreURLProvider: { preflightCore })
    let recorder = URLProtocolRecorder(
      responseBody: "proxies:\n  - name: DIRECT\n    type: direct\n",
      responseDelay: 0.2
    )
    let session = URLSession(configuration: recorder.configuration)

    let addTask = Task {
      await model.addSubscription(
        name: "Remote",
        urlString: "https://example.com/sub",
        session: session
      )
    }

    await waitUntil { model.isAddingSubscription }

    XCTAssertTrue(model.isAddingSubscription)
    XCTAssertTrue(store.profiles.isEmpty)

    let didAdd = await addTask.value
    XCTAssertTrue(didAdd)
    XCTAssertFalse(model.isAddingSubscription)
    XCTAssertEqual(store.profiles.count, 1)
  }

  func testDeletingActiveProfilePublishesStatusMessage() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: DIRECT
        type: direct
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let model = AppModel(paths: paths, profileStore: store)

    await model.deleteProfileAsync(profile)

    XCTAssertTrue(store.profiles.isEmpty)
    XCTAssertNil(store.activeProfileID)
    XCTAssertEqual(model.profileOperationMessage, "Deleted profile profile.")
  }

  func testRenamingSpecificProfileDoesNotChangeActiveSelection() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: DIRECT
        type: direct
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let firstProfile = try await store.importLocalConfig(from: configURL)
    let secondProfile = try await store.importLocalConfig(from: configURL)
    let model = AppModel(paths: paths, profileStore: store)

    await model.renameProfileAsync(firstProfile, to: "Office")

    XCTAssertEqual(store.profiles.first(where: { $0.id == firstProfile.id })?.name, "Office")
    XCTAssertEqual(store.activeProfileID, secondProfile.id)
    XCTAssertEqual(model.profileOperationMessage, "Renamed profile to Office.")
  }

  func testUpdatingSpecificSubscriptionTracksRowAndRefreshesConfig() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let initialSession = URLSession(
      configuration: URLProtocolRecorder.configurationReturning("proxies:\n  - name: DIRECT\n    type: direct\n")
    )
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: initialSession
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = AppModel(paths: paths, profileStore: store, bundledCoreURLProvider: { preflightCore })
    let recorder = URLProtocolRecorder(
      responseBody: "mixed-port: 9001\nproxies:\n  - name: DIRECT\n    type: direct\n",
      responseDelay: 0.2
    )
    let updateSession = URLSession(configuration: recorder.configuration)

    let updateTask = Task {
      await model.updateSubscription(profile, session: updateSession)
    }

    await waitUntil { model.updatingProfileIDs.contains(profile.id) }

    XCTAssertTrue(model.updatingProfileIDs.contains(profile.id))

    let didUpdate = await updateTask.value

    XCTAssertTrue(didUpdate, model.lastError ?? "subscription update returned false without lastError")
    XCTAssertFalse(model.updatingProfileIDs.contains(profile.id))
    XCTAssertEqual(
      try String(contentsOfFile: profile.originalConfigPath, encoding: .utf8),
      "mixed-port: 9001\nproxies:\n  - name: DIRECT\n    type: direct\n"
    )
    XCTAssertEqual(recorder.lastRequest?.url?.absoluteString, "https://example.com/sub")
    XCTAssertEqual(model.profileOperationMessage, "Updated subscription Remote.")
  }

  func testUpdatingSubscriptionSourceAndProviderOptionsReloadsRunningRuntimeOnceWithFinalProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let secrets = InMemorySecretStore()
    let store = ProfileStore(paths: paths, keychain: secrets)
    let oldSource = """
    proxies:
      - { name: Old Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Old Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/old")!,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(oldSource))
    )
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    await model.refreshEffectiveRuntimeConfigPreview()
    guard case .loaded = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }

    let header = SubscriptionRequestHeader(name: "X-Panel-Token", value: "secret")
    let options = SubscriptionProviderOptions(requestHeaders: [header], fetchProxy: .direct)
    let newSource = """
    proxies:
      - { name: New Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [New Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """
    let recorder = URLProtocolRecorder(responseBody: newSource)
    let didUpdate = await model.updateSubscriptionSourceAndProviderOptions(
      profile,
      urlString: "https://example.com/new",
      options: options,
      session: URLSession(configuration: recorder.configuration)
    )

    XCTAssertTrue(didUpdate)
    XCTAssertEqual(recorder.lastRequest?.value(forHTTPHeaderField: "X-Panel-Token"), "secret")
    XCTAssertEqual(try secrets.load(account: "subscription.\(profile.id.uuidString)"), "https://example.com/new")
    XCTAssertEqual(store.profiles.first?.subscriptionProviderOptions, options)
    XCTAssertEqual(model.effectiveRuntimeConfigState, .idle)
    let reloadPaths = await client.reloadRequestPaths()
    XCTAssertEqual(reloadPaths.count, 1)
    let runtimePath = try XCTUnwrap(reloadPaths.first)
    let runtimeConfig = try String(contentsOfFile: runtimePath, encoding: .utf8)
    XCTAssertTrue(runtimeConfig.contains("New Node"))
    XCTAssertFalse(runtimeConfig.contains("Old Node"))
  }

  func testRuntimeSnippetChangesReloadOnlyWhenActiveProfileBindingChanges() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstConfigURL = paths.appSupport.appendingPathComponent("first.yaml")
    let secondConfigURL = paths.appSupport.appendingPathComponent("second.yaml")
    try Self.writeProxyConfig(named: "Japan", to: firstConfigURL)
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let activeProfile = try await store.importLocalConfig(from: firstConfigURL)
    let inactiveProfile = try await store.importLocalConfig(from: secondConfigURL)
    try await store.select(activeProfile)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    // Validate the snippet preflight against a stub core instead of spawning the
    // real bundled mihomo, which the unsigned test host kills (SIGKILL → exit 9).
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: activeProfile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let inactiveSnippet = RuntimeSnippet(
      name: "Inactive",
      binding: .profiles([inactiveProfile.id]),
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "inactive.example", policy: "DIRECT"),
          ]
        )
      )
    )
    let activeSnippet = RuntimeSnippet(
      name: "Active",
      binding: .profiles([activeProfile.id]),
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "active.example", policy: "DIRECT"),
          ]
        )
      )
    )

    let didSaveInactiveSnippet = await model.saveRuntimeSnippet(inactiveSnippet)
    XCTAssertTrue(didSaveInactiveSnippet)
    let inactiveReloadPaths = await client.reloadRequestPaths()
    XCTAssertEqual(inactiveReloadPaths.count, 0)

    // Nothing reached the running core, so this is a next-start change rather than a live one.
    XCTAssertEqual(model.lastRuntimeApplyOutcome, .savedForNextStart(.rules))

    let didSaveActiveSnippet = await model.saveRuntimeSnippet(activeSnippet)
    XCTAssertTrue(didSaveActiveSnippet)
    XCTAssertEqual(model.lastRuntimeApplyOutcome, .applied(.rules))
    let reloadPaths = await client.reloadRequestPaths()
    XCTAssertEqual(reloadPaths.count, 1)
    let runtimeConfig = try String(contentsOfFile: XCTUnwrap(reloadPaths.first), encoding: .utf8)
    XCTAssertTrue(runtimeConfig.contains("DOMAIN-SUFFIX,active.example,DIRECT"))
    XCTAssertFalse(runtimeConfig.contains("inactive.example"))
  }

  /// The menu bar's "Route This Site or App…" lands through the same quick-rule path as the
  /// Connections page: the rule reaches the running core by reload, and the verdict is computed
  /// against the refreshed rule list.
  func testMenuBarRouteThisSiteAppliesLiveThroughQuickRules() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("route.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    try await store.select(profile)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let chrome = FrontmostAppSnapshot(
      name: "Google Chrome",
      bundleIdentifier: "com.google.Chrome",
      bundleURL: URL(fileURLWithPath: "/Applications/Google Chrome.app", isDirectory: true),
      executableURL: URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    )
    let draft = try XCTUnwrap(FrontmostRoutePolicy.draft(for: .site(host: "github.com"), app: chrome, target: .direct))

    let didApply = await model.addQuickRule(draft)

    XCTAssertTrue(didApply)
    XCTAssertEqual(model.lastRuntimeApplyOutcome, .applied(.rules))
    let reloadPaths = await client.reloadRequestPaths()
    XCTAssertEqual(reloadPaths.count, 1)
    let runtimeConfig = try String(contentsOfFile: XCTUnwrap(reloadPaths.first), encoding: .utf8)
    XCTAssertTrue(runtimeConfig.contains("DOMAIN-SUFFIX,github.com,DIRECT"))
    XCTAssertTrue(model.quickRuleIsAlreadyActive(draft))

    // The core reports the refreshed list with its own camelCased types.
    model.runtimeData.rules = [
      RuntimeRule(index: 0, type: "DomainSuffix", payload: "github.com", policy: "DIRECT", raw: "DomainSuffix,github.com,DIRECT"),
      RuntimeRule(index: 1, type: "Match", payload: "", policy: "Proxy", raw: "Match,Proxy"),
    ]
    guard case let .winning(rule, _) = model.quickRuleVerdict(for: draft) else {
      return XCTFail("Expected the menu bar rule to be the one that matches")
    }
    XCTAssertEqual(rule.payload, "github.com")
    XCTAssertEqual(rule.policy, "DIRECT")
  }

  func testSavingARoutingDraftKeepsTheSnippetTheListSwitchedOff() async throws {
    // Draft with an unsaved edit -> the list's switch turns the snippet off -> Save. The editor's
    // draft still says enabled=true; the save must not switch the snippet back on.
    let model = try AppModel(paths: Self.makeRuntimePaths(), defaults: Self.makeIsolatedDefaults())
    let editor = model.routingEditor
    let snippet = RuntimeSnippet(
      name: "Office",
      enabled: true,
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [ManagedRuleOverlayRule(kind: .domainSuffix, value: "office.example", policy: "DIRECT")]
        )
      )
    )
    let didSave = await model.saveRuntimeSnippet(snippet)
    XCTAssertTrue(didSave)
    editor.load(snippet)
    editor.draftSnippet.name = "Office (edited)"
    XCTAssertTrue(editor.draftHasUnsavedChanges)

    let didToggle = await model.setRuntimeSnippet(snippet, enabled: false)
    XCTAssertTrue(didToggle)
    let stored = try XCTUnwrap(model.runtimeSnippetLibrary.snippets.first { $0.id == snippet.id })
    XCTAssertFalse(stored.enabled)
    // The draft was opened before the switch and still carries the old value.
    XCTAssertTrue(editor.draftSnippet.enabled)
    XCTAssertTrue(editor.draftHasUnsavedChanges, "The rename is still unsaved")

    let didSaveDraft = await model.saveRuntimeSnippet(editor.snippetForSaving(in: model.runtimeSnippetLibrary.snippets))
    XCTAssertTrue(didSaveDraft)

    let saved = try XCTUnwrap(model.runtimeSnippetLibrary.snippets.first { $0.id == snippet.id })
    XCTAssertFalse(saved.enabled, "Saving an edit must not re-enable a snippet the list switched off")
    XCTAssertEqual(saved.name, "Office (edited)")
  }

  func testDetachedDraftsCanBeSavedDisabledWithoutReloadingTheRunningCore() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], connectionsResponse: [], testDelayResult: 0)
    let model = try await makeRunningRuntimeModel(
      client: client,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe()
    )
    let editor = model.routingEditor
    for draft in [RuntimeSnippet.defaultDNSPatchSnippet, .defaultSnifferSnippet, .defaultRawYAMLSnippet] {
      editor.beginDetachedDraft(draft)
      editor.draftSnippet.enabled = false
      let didSave = await model.saveRuntimeSnippet(editor.snippetForSaving(in: model.runtimeSnippetLibrary.snippets))
      XCTAssertTrue(didSave)
      let saved = try XCTUnwrap(model.runtimeSnippetLibrary.snippets.first { $0.id == draft.id })
      XCTAssertFalse(saved.enabled)
      XCTAssertTrue(try model.runtimeSnippetLibrary.snippets(applyingTo: XCTUnwrap(model.profileStore.activeProfileID)).isEmpty)
    }
    let reloads = await client.reloadRequestPaths()
    XCTAssertTrue(reloads.isEmpty, "Saving a disabled draft must never briefly apply it to the running core")
    _ = await model.prepareForTermination()
  }

  func testSavingDraftWhileItsDisableIsStillPersistingKeepsBothEdits() async throws {
    let paths = try Self.makeRuntimePaths()
    let disk = GatedSnippetDiskIO()
    let library = RuntimeSnippetLibraryStore(paths: paths, diskIO: disk)
    let model = try AppModel(paths: paths, defaults: Self.makeIsolatedDefaults(), runtimeSnippetLibrary: library)
    let snippet = RuntimeSnippet(name: "Draft", payload: .rules(RuleOverlaySettings(enabled: true)))
    let didSeed = await model.saveRuntimeSnippet(snippet)
    XCTAssertTrue(didSeed)
    model.routingEditor.load(snippet)
    model.routingEditor.draftSnippet.name = "Edited"

    await disk.holdNextSave()
    let disable = Task { await model.setRuntimeSnippet(snippet, enabled: false) }
    await waitUntil { await disk.isHoldingSave() }
    let staleDraft = model.routingEditor.snippetForSaving(in: library.snippets)
    XCTAssertTrue(staleDraft.enabled, "The pending list switch has not reached the store yet")
    let save = Task { await model.saveRuntimeSnippet(staleDraft, preservingStoredEnabled: true) }
    await settle()
    await disk.releaseSave()
    let didDisable = await disable.value
    let didSave = await save.value
    XCTAssertTrue(didDisable)
    XCTAssertTrue(didSave)
    let stored = try XCTUnwrap(library.snippets.first)
    XCTAssertFalse(stored.enabled)
    XCTAssertEqual(stored.name, "Edited", "An older disk write must not discard the new draft")
    let persisted = await disk.snapshot()
    XCTAssertEqual(persisted, library.snippets)
  }

  func testActiveRuntimeSnippetRollsBackWhenReloadFails() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload rejected"
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    await model.runtimeSnippetLibrary.waitForLoad()
    let stableSnippet = RuntimeSnippet(
      name: "Stable",
      binding: .profiles([profile.id]),
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "stable.example", policy: "DIRECT"),
          ]
        )
      )
    )
    try await model.runtimeSnippetLibrary.saveSnippet(stableSnippet)
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let rejectedSnippet = RuntimeSnippet(
      name: "Rejected",
      binding: .profiles([profile.id]),
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "rejected.example", policy: "DIRECT"),
          ]
        )
      )
    )

    let didSave = await model.saveRuntimeSnippet(rejectedSnippet)

    XCTAssertFalse(didSave)
    XCTAssertEqual(model.runtimeSnippetLibrary.snippets, [stableSnippet])
    XCTAssertTrue(model.lastError?.contains("reload rejected") == true)
    // The snippet the user just saved was silently restored to its previous state; that has to be
    // reported, not merely logged (issue #15).
    guard case let .rolledBack(change, message)? = model.lastRuntimeApplyOutcome else {
      return XCTFail("expected a reported rollback, got \(String(describing: model.lastRuntimeApplyOutcome))")
    }
    XCTAssertEqual(change, .rules)
    XCTAssertTrue(message.contains("reload rejected"))
    let reloadRequestCount = await client.reloadRequestPaths().count
    XCTAssertEqual(reloadRequestCount, 1)

    let reloadedLibrary = RuntimeSnippetLibraryStore(paths: paths)
    await reloadedLibrary.waitForLoad()
    XCTAssertEqual(reloadedLibrary.snippets, [stableSnippet])
  }

  func testUpdatingProviderOptionsRollsBackWhenActiveRuntimeReloadFails() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let source = """
    proxies:
      - { name: Old Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Old Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(source))
    )
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload rejected"
    )
    // Stub the preflight core (real bundled mihomo is SIGKILLed in the unsigned
    // test host); the preflight must pass so the reload step can be exercised.
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    let nextOptions = SubscriptionProviderOptions(primaryGroupName: "Manual")
    let didUpdate = await model.updateSubscriptionProviderOptions(profile, options: nextOptions)

    XCTAssertFalse(didUpdate)
    XCTAssertEqual(store.profiles.first?.subscriptionProviderOptions, profile.subscriptionProviderOptions)
    let reloadRequestCount = await client.reloadRequestPaths().count
    XCTAssertEqual(reloadRequestCount, 1)
    XCTAssertTrue(model.lastError?.contains("reload rejected") == true)
    guard case let .rolledBack(change, message)? = model.lastRuntimeApplyOutcome else {
      return XCTFail("expected a reported rollback, got \(String(describing: model.lastRuntimeApplyOutcome))")
    }
    XCTAssertEqual(change, .profileOptions)
    XCTAssertTrue(message.contains("reload rejected"))
  }

  func testRuntimeReloadFailureKeepsPreviousActiveArtifactsProtected() async throws {
    let paths = try Self.makeRuntimePaths()
    let source = """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#Provider%20Node
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(source))
    )
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessages: [nil, "reload rejected", "reload rejected", "reload rejected"]
    )
    let fakeCoreURL = paths.appSupport.appendingPathComponent("mihomo")
    try """
    #!/bin/sh
    exit 0
    """.write(to: fakeCoreURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCoreURL.path)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { fakeCoreURL }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    let firstOptions = SubscriptionProviderOptions(primaryGroupName: "Manual 1")
    let didApplyFirstOptions = await model.updateSubscriptionProviderOptions(profile, options: firstOptions)
    XCTAssertTrue(didApplyFirstOptions)
    let reloadPathsAfterSuccess = await client.reloadRequestPaths()
    let firstRuntimePath = try XCTUnwrap(reloadPathsAfterSuccess.first)
    let firstRuntimeURL = URL(fileURLWithPath: firstRuntimePath)
    let firstProviderPath = try Self.providerContentPath(in: firstRuntimeURL)
    XCTAssertTrue(FileManager.default.fileExists(atPath: firstRuntimeURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: firstProviderPath))

    for index in 2...4 {
      let currentProfile = try XCTUnwrap(store.activeProfile)
      let didUpdate = await model.updateSubscriptionProviderOptions(
        currentProfile,
        options: SubscriptionProviderOptions(primaryGroupName: "Manual \(index)")
      )
      XCTAssertFalse(didUpdate)
    }

    let reloadPathsAfterFailures = await client.reloadRequestPaths()
    XCTAssertEqual(reloadPathsAfterFailures.count, 4)
    XCTAssertTrue(FileManager.default.fileExists(atPath: firstRuntimeURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: firstProviderPath))
    XCTAssertTrue(model.lastError?.contains("reload rejected") == true)
  }

  func testProxyGroupsUnavailableMessageExplainsMissingProfileGroupsBeforeStart() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: DIRECT
        type: direct
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let model = AppModel(paths: paths, profileStore: store)

    XCTAssertEqual(
      model.proxyGroupsUnavailableMessage,
      "No proxy groups were found in the active profile. Start it to let Mihomo parse provider subscriptions."
    )
  }

  func testStoppedProfileShowsLocalProxyPreview() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - { name: '[Hy2]HK Hysteria', type: hysteria2, server: example.com, port: 443, password: password }
      - { name: '[vless]JP Nano', type: vless, server: example.net, port: 443, uuid: 00000000-0000-0000-0000-000000000000 }
    proxy-groups:
      - { name: Elite, type: select, proxies: ['[Hy2]HK Hysteria', '[vless]JP Nano', DIRECT] }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let model = AppModel(paths: paths, profileStore: store)
    await model.waitForProfilePreviewRefresh()

    XCTAssertEqual(model.visibleProxyGroups.map(\.name), ["Elite"])
    XCTAssertEqual(model.visibleProxyGroups.first?.nodes.map(\.type), ["hysteria2", "vless", "direct"])
  }

  func testStoppedProxySelectionPersistsAsPreviewWhileDelayRequiresRuntime() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - { name: Japan, type: vless, server: example.net, port: 443, uuid: 00000000-0000-0000-0000-000000000000 }
    proxy-groups:
      - { name: Elite, type: select, proxies: [Japan, DIRECT], default-selected: Japan }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let second = try await store.importLocalConfig(from: configURL)
    let first = try await store.importLocalConfig(from: configURL)
    let defaults = UserDefaults(suiteName: "ClashMaxPreviewTests-\(UUID().uuidString)")!
    let model = AppModel(paths: paths, profileStore: store, defaults: defaults)
    await model.waitForProfilePreviewRefresh()
    let group = try XCTUnwrap(model.visibleProxyGroups.first)
    let node = try XCTUnwrap(group.nodes.first { $0.name == "DIRECT" })

    model.selectProxy(group: group, node: node)

    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.previewSelections[group.name], node.name)

    model.testDelay(for: node)

    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertEqual(model.appNotice?.message, "Start the core before selecting proxies or testing delay.")

    let selectedSecond = await model.selectProfileAsync(second)
    XCTAssertTrue(selectedSecond)
    XCTAssertNil(model.previewSelections[group.name])
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "Japan")

    let selectedFirst = await model.selectProfileAsync(first)
    XCTAssertTrue(selectedFirst)
    XCTAssertEqual(model.previewSelections[group.name], "DIRECT")
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "DIRECT")
  }

  func testEarlyRuntimeAPIClientDoesNotEnableDelayBeforeCoreIsRunning() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - { name: Japan, type: vless, server: example.net, port: 443, uuid: 00000000-0000-0000-0000-000000000000 }
    proxy-groups:
      - { name: Elite, type: select, proxies: [Japan, DIRECT] }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 73)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertFalse(model.canControlRuntimeProxies)

    model.testDelay(for: group.nodes[0])

    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(model.lastError, nil)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertEqual(model.appNotice?.message, "Start the core before selecting proxies or testing delay.")
    XCTAssertEqual(delayRequestCount, 0)
  }

  func testPreviewRuntimeWarmupStartsWhenProfilePreviewBecomesAvailable() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )
    await model.waitForProfilePreviewRefresh()
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true)]
    )
    model.profilePreviewGroups = []

    model.warmPreviewRuntimeOnLaunch()
    model.profilePreviewGroups = [group]

    // `previewRuntimeActive` flips before the core's readiness wait, which is a real suspension
    // point now that the controller probe races the core's output (issue #33); wait for the
    // state the assertions below actually describe.
    for _ in 0..<500 where launcher.launchCount < 1 || !model.previewRuntimeActive || !model.canControlRuntimeProxies {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(model.previewRuntimeActive)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.canControlRuntimeProxies)
    XCTAssertEqual(model.runtimeOwner, .preview)

    let runtimeConfigPath = try XCTUnwrap(launcher.launchedConfigPaths.first)
    let runtimeConfig = try String(contentsOfFile: runtimeConfigPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: runtimeConfig) as? [String: Any])
    XCTAssertEqual(yaml["mixed-port"] as? Int, 17_890)
    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:19097")
    XCTAssertEqual(yaml["allow-lan"] as? Bool, false)
    XCTAssertEqual(yaml["mode"] as? String, "direct")
    XCTAssertNil(yaml["external-controller-cors"])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])
    XCTAssertEqual(tun["enable"] as? Bool, false)
  }

  func testPreviewRuntimeFallsBackToProfilePreviewGroupsWhenRuntimeGroupsAreUnavailable() async throws {
    let previewGroup = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let model = try await makeRunningRuntimeModel(client: client)
    model.previewRuntimeActive = true
    model.proxyGroups = []
    model.profilePreviewGroups = [previewGroup]

    XCTAssertTrue(model.isCoreRunning)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(model.visibleProxyGroups.map(\.name), ["Proxy"])
    XCTAssertEqual(model.visibleProxyGroups.first?.nodes.map(\.name), ["Japan"])
  }

  func testPreviewRuntimeWarmupIsIdempotent() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )
    await model.waitForProfilePreviewRefresh()

    model.warmPreviewRuntimeOnLaunch()

    for _ in 0..<500 where launcher.launchCount < 1 || !model.previewRuntimeActive {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    model.warmPreviewRuntimeOnLaunch()
    try? await Task.sleep(nanoseconds: 120_000_000)

    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(model.previewRuntimeActive)
  }

  func testStartCancelsPendingPreviewRuntimeRequestBeforeItCanLaunch() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true)]
    )
    model.profilePreviewGroups = [group]

    model.warmPreviewRuntimeOnLaunch()
    model.start()

    for _ in 0..<300 where !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    try? await Task.sleep(nanoseconds: 120_000_000)

    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(model.isRunning, model.lastError ?? model.statusSummary)
    XCTAssertFalse(model.previewRuntimeActive)
    XCTAssertEqual(model.runtimeOwner, .user)
  }

  func testStartStopsActivePreviewRuntimeBeforeStartingUserRuntime() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )
    await model.waitForProfilePreviewRefresh()
    model.warmPreviewRuntimeOnLaunch()
    for _ in 0..<500 where launcher.launchCount < 1 || !model.previewRuntimeActive {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    model.start()

    for _ in 0..<500 where !model.isRunning || model.runtimeOwner != .user {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertTrue(model.isRunning, model.lastError ?? model.statusSummary)
    XCTAssertFalse(model.previewRuntimeActive)
    XCTAssertEqual(model.runtimeOwner, .user)
  }

  func testStopRestartsPreviewRuntimeWhenWarmupWasRequested() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )
    await model.waitForProfilePreviewRefresh()
    model.warmPreviewRuntimeOnLaunch()
    for _ in 0..<500 where launcher.launchCount < 1 || !model.previewRuntimeActive {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    model.start()
    for _ in 0..<500 where !model.isRunning || model.runtimeOwner != .user {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    model.stop()

    for _ in 0..<6_000 where launcher.launchCount < 3 || !model.previewRuntimeActive || model.runtimeOwner != .preview {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(launcher.launchCount, 3)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.previewRuntimeActive)
    XCTAssertEqual(model.runtimeOwner, .preview)
  }

  func testSelectingProfileRestartsActivePreviewRuntimeForNewProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstConfigURL = paths.appSupport.appendingPathComponent("first.yaml")
    let secondConfigURL = paths.appSupport.appendingPathComponent("second.yaml")
    try Self.writeProxyConfig(named: "Japan", to: firstConfigURL)
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let firstProfile = try await store.importLocalConfig(from: firstConfigURL)
    let secondProfile = try await store.importLocalConfig(from: secondConfigURL)
    let launcher = CountingProcessLauncher()
    let model = try makeProfileSelectionModel(paths: paths, store: store, launcher: launcher)
    let didSelectFirstProfile = await model.selectProfileAsync(firstProfile)
    XCTAssertTrue(didSelectFirstProfile)
    XCTAssertEqual(launcher.launchCount, 0)
    model.warmPreviewRuntimeOnLaunch()
    await waitUntil { model.previewRuntimeActive && model.canControlRuntimeProxies }
    XCTAssertEqual(launcher.launchCount, 1)

    let didSelectSecondProfile = await model.selectProfileAsync(secondProfile)
    XCTAssertTrue(didSelectSecondProfile)
    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertTrue(model.previewRuntimeActive)
    XCTAssertEqual(model.runtimeOwner, .preview)
    XCTAssertFalse(model.isRunning)
    let runtimeConfigPath = try XCTUnwrap(launcher.launchedConfigPaths.last)
    let runtimeConfig = try String(contentsOfFile: runtimeConfigPath, encoding: .utf8)
    XCTAssertTrue(runtimeConfig.contains("Singapore"))
    XCTAssertFalse(runtimeConfig.contains("Japan"))
    await model.leavePreviewRuntime()
  }

  func testPreviewRuntimeAllowsDelayTestingWhileMainProxySwitchIsOff() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 73)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyGroups = [group]
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    model.previewRuntimeActive = true

    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.canControlRuntimeProxies)

    model.testDelay(for: group.nodes[0])

    await waitUntil { await client.delayRequestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 73 }

    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(delayRequestCount, 1)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
  }

  func testProxyPageRefreshIsDisabledWhileRuntimeIsStarting() {
    XCTAssertFalse(ProxiesPageActionState.canRefresh(isStarting: true))
    XCTAssertTrue(ProxiesPageActionState.canRefresh(isStarting: false))
  }

  /// The node list's highlight only browses; it must close when the highlighted node leaves the
  /// displayed group (search, sort, or a runtime reload) instead of describing a node that is gone.
  func testProxyNodeSelectionPolicyDropsNodesThatLeftTheGroup() {
    let nodes = [
      ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
      ProxyNode(name: "Korea", type: "vless", delay: nil, isSelectable: true),
    ]

    XCTAssertEqual(ProxyNodeSelectionPolicy.resolvedSelection(current: "Korea", nodes: nodes), "Korea")
    XCTAssertNil(ProxyNodeSelectionPolicy.resolvedSelection(current: "Missing", nodes: nodes))
    XCTAssertNil(ProxyNodeSelectionPolicy.resolvedSelection(current: "Korea", nodes: []))
    XCTAssertNil(ProxyNodeSelectionPolicy.resolvedSelection(current: nil, nodes: nodes))
  }

  func testProxyPageLoadingSkeletonUsesUnfilteredGroups() {
    XCTAssertTrue(
      ProxyPageVisibilityPolicy.showsLoadingSkeleton(
        unfilteredGroupCount: 0,
        hasActiveProfile: true,
        isRuntimeDataLoading: true,
        isStarting: false
      )
    )
    XCTAssertFalse(
      ProxyPageVisibilityPolicy.showsLoadingSkeleton(
        unfilteredGroupCount: 1,
        hasActiveProfile: true,
        isRuntimeDataLoading: true,
        isStarting: false
      )
    )
    XCTAssertFalse(
      ProxyPageVisibilityPolicy.showsLoadingSkeleton(
        unfilteredGroupCount: 0,
        hasActiveProfile: false,
        isRuntimeDataLoading: true,
        isStarting: false
      )
    )
  }

  func testAppThemeDefaultsToSystemAndPersists() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let firstModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(firstModel.appTheme, .system)

    firstModel.appTheme = .dark

    let secondModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(secondModel.appTheme, .dark)
  }

  func testAppThemeMapsToSwiftUIColorSchemeAndAppKitAppearance() {
    XCTAssertNil(AppTheme.system.preferredColorScheme)
    XCTAssertNil(AppTheme.system.nsAppearanceName)

    XCTAssertEqual(AppTheme.light.preferredColorScheme, .light)
    XCTAssertEqual(AppTheme.light.nsAppearanceName, .aqua)

    XCTAssertEqual(AppTheme.dark.preferredColorScheme, .dark)
    XCTAssertEqual(AppTheme.dark.nsAppearanceName, .darkAqua)
  }

  func testExternalControllerSettingsPersistButRegeneratesRuntimeSecret() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let firstModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )
    let settings = ExternalControllerSettings(
      enabled: false,
      host: "localhost",
      port: 19197,
      secret: "saved-secret",
      cors: ExternalControllerCORSSettings(
        enabled: true,
        allowPrivateNetwork: false,
        allowedOrigins: ["https://custom.example"]
      )
    )

    firstModel.externalControllerSettings = settings

    XCTAssertEqual(firstModel.overrides.externalControllerHost, "127.0.0.1")
    XCTAssertEqual(firstModel.overrides.externalControllerPort, 19197)
    XCTAssertEqual(firstModel.overrides.secret, "saved-secret")
    XCTAssertFalse(firstModel.overrides.externalControllerCORS.enabled)

    let secondModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(secondModel.externalControllerSettings.enabled, settings.enabled)
    XCTAssertEqual(secondModel.externalControllerSettings.host, settings.host)
    XCTAssertEqual(secondModel.externalControllerSettings.port, settings.port)
    XCTAssertEqual(secondModel.externalControllerSettings.cors, settings.cors)
    XCTAssertNotEqual(secondModel.externalControllerSettings.secret, settings.secret)
    XCTAssertEqual(secondModel.overrides.externalControllerHost, "127.0.0.1")
    XCTAssertEqual(secondModel.overrides.externalControllerPort, 19197)
    XCTAssertNotEqual(secondModel.overrides.secret, "saved-secret")
    XCTAssertFalse(secondModel.overrides.secret.isEmpty)
    XCTAssertFalse(secondModel.overrides.externalControllerCORS.enabled)
  }

  func testExternalControllerSettingsValidationRequiresIPv4LoopbackHost() {
    var settings = ExternalControllerSettings(host: "127.0.0.1", port: 9097, secret: "secret-token")

    XCTAssertNil(settings.validationError)

    for host in ["localhost", "::1", "", "0.0.0.0"] {
      settings.host = host

      XCTAssertEqual(settings.normalizedHost, "127.0.0.1")
      XCTAssertEqual(settings.address, "127.0.0.1:9097")
      XCTAssertEqual(
        settings.validationError,
        String(localized: "Controller host must stay on 127.0.0.1.")
      )
    }
  }

  func testRuntimeDiagnosticsReportRedactsControllerSecret() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )
    model.externalControllerSettings = ExternalControllerSettings(
      host: "127.0.0.1",
      port: 19097,
      secret: "secret-token"
    )
    model.lastError = "Controller rejected Bearer secret-token"
    model.helperLogs = ["state = running", "last exit code = 0", "debug secret-token"]
    model.runtimeData.appendLog(level: "debug", message: "curl -H Authorization: Bearer secret-token")
    model.runtimeData.flushPendingLogs()

    let report = model.runtimeDiagnosticsReport(now: Date(timeIntervalSince1970: 1_700_000_000))
    let text = report.plainText

    XCTAssertFalse(text.contains("secret-token"))
    XCTAssertTrue(text.contains("Controller Secret: \(RuntimeDiagnosticsReport.redactedSecret)"))
    XCTAssertTrue(text.contains("Bearer \(RuntimeDiagnosticsReport.redactedSecret)"))
    XCTAssertTrue(text.contains("debug \(RuntimeDiagnosticsReport.redactedSecret)"))
    // Proxy-effect diagnostics are part of the copyable report (issue #13).
    XCTAssertTrue(text.contains("Proxy Effect:"))
    XCTAssertTrue(text.contains("Probe Host:"))
    XCTAssertTrue(text.contains("Public IP:"))
  }

  func testRuntimeDiagnosticsReportIncludesProxyEffectPublicIPAndProbe() {
    let info = PublicIPInfo(
      ipAddress: "203.0.113.10",
      countryCode: "CN",
      countryName: "China",
      sourceName: "test",
      sourceHost: "api.ip.sb",
      fetchedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let proxyEffect = ProxyEffectDiagnosticsBuilder.build(
      ProxyEffectDiagnosticsInput(
        publicIPInfo: info,
        isCoreRunning: true,
        routingMode: .systemProxy,
        runMode: .rule,
        systemProxyEnabled: true,
        currentGroupName: "Proxies",
        currentNodeName: "JP-01",
        currentNodeType: "vless",
        probeHost: "api.ip.sb"
      )
    )
    let report = RuntimeDiagnosticsReport(
      generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
      statusSummary: "Running",
      profileName: "Profile",
      runtimeOwner: .user,
      routingMode: .systemProxy,
      runMode: .rule,
      controllerHost: "127.0.0.1",
      controllerPort: 9097,
      controllerSecret: "secret-token",
      coreStatus: "Running",
      systemProxyEnabled: true,
      tunEnabled: false,
      networkExtensionEnabled: false,
      tunSystemDNS: "Off",
      networkExtensionSystemDNS: "Off",
      tunDNSMode: "profile",
      ruleOverlaySummary: "Disabled",
      helperDetail: .unknown,
      tunDiagnostics: .empty,
      networkExtensionDiagnostics: .empty,
      readinessIssue: nil,
      lastError: nil,
      recentLogs: [],
      helperLogs: [],
      publicIPInfo: info,
      probeHost: "api.ip.sb",
      proxyEffect: proxyEffect
    )

    let text = report.plainText

    XCTAssertTrue(text.contains("Public IP: 203.xxx.xxx.10"))
    XCTAssertTrue(text.contains("Public IP Region: China (CN)"))
    XCTAssertTrue(text.contains("Probe Host: api.ip.sb"))
    XCTAssertTrue(text.contains("Current Node: Proxies / JP-01"))
    XCTAssertTrue(text.contains("Rule Policy:"))
    XCTAssertTrue(text.contains("Proxy Effect: Warn"))
    // The full egress IP is never written into the shared report.
    XCTAssertFalse(text.contains("203.0.113.10"))
    XCTAssertFalse(text.contains("secret-token"))
    XCTAssertTrue(text.contains("Controller Secret: \(RuntimeDiagnosticsReport.redactedSecret)"))
  }

  func testRuntimeDiagnosticsReportResolvesProviderBackedProxyEffectSelection() async throws {
    let korean = "韩国 SK[M][Trojan][倍率:0.6]"
    let info = Self.makePublicIPInfo(
      ip: "198.51.100.9",
      fetchedAt: Date(timeIntervalSince1970: 1_700_000_000),
      countryCode: "US",
      countryName: "United States"
    )
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      publicIPInfoClient: RecordingPublicIPInfoFetcher(infos: [info]),
      defaults: Self.makeIsolatedDefaults()
    )
    model.tunnelCoreRunning = true
    model.proxyRoutingMode = ProxyRoutingMode.systemProxy
    model.systemProxyEnabled = true
    model.proxyGroups = [
      ProxyGroup(
        name: "Proxy",
        type: "select",
        selected: korean,
        nodes: [
          ProxyNode(name: "Provider: Remote", type: "provider", delay: nil, isSelectable: true),
          ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
        ]
      ),
    ]
    model.proxyProviders = [
      ProxyProvider(
        name: "Remote",
        type: "http",
        vehicleType: nil,
        updatedAt: nil,
        proxies: [ProxyNode(name: korean, type: "trojan", delay: 142, isSelectable: true)]
      ),
    ]
    model.refreshPublicIPInfo(force: true)
    try await Self.waitForPublicIPInfo(model, expectedIP: "198.51.100.9")

    let text = model.runtimeDiagnosticsReport(now: Date(timeIntervalSince1970: 1_700_000_000)).plainText

    XCTAssertTrue(text.contains("Current Node: Proxy / \(korean)"))
    XCTAssertTrue(text.contains("Proxy Effect: Pass"))
    XCTAssertFalse(text.contains("The selected node is unavailable in runtime data"))
  }

  func testRuntimeDiagnosticsReportUsesPreciseHelperFingerprintState() {
    func report(fingerprintRecorded: Bool, fingerprintMatches: Bool?) -> String {
      var helperDetail = TunnelHelperStatusDetail.unknown
      helperDetail.fingerprintRecorded = fingerprintRecorded
      helperDetail.fingerprintMatches = fingerprintMatches

      return RuntimeDiagnosticsReport(
        generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
        statusSummary: "Stopped",
        profileName: "No Profile",
        runtimeOwner: .stopped,
        routingMode: .systemProxy,
        runMode: .rule,
        controllerHost: "127.0.0.1",
        controllerPort: 9097,
        controllerSecret: "secret",
        coreStatus: "Stopped",
        systemProxyEnabled: false,
        tunEnabled: false,
        networkExtensionEnabled: false,
        tunSystemDNS: "Off",
        networkExtensionSystemDNS: "Off",
        tunDNSMode: "profile",
        ruleOverlaySummary: "Disabled",
        helperDetail: helperDetail,
        tunDiagnostics: .empty,
        networkExtensionDiagnostics: .empty,
        readinessIssue: nil,
        lastError: nil,
        recentLogs: [],
        helperLogs: []
      ).plainText
    }

    XCTAssertTrue(report(fingerprintRecorded: false, fingerprintMatches: nil).contains("Helper Fingerprint: not recorded"))
    XCTAssertTrue(report(fingerprintRecorded: true, fingerprintMatches: nil).contains("Helper Fingerprint: unknown"))
    XCTAssertTrue(report(fingerprintRecorded: true, fingerprintMatches: true).contains("Helper Fingerprint: match"))
    XCTAssertTrue(report(fingerprintRecorded: true, fingerprintMatches: false).contains("Helper Fingerprint: mismatch"))
  }

  func testRuleOverlaySettingsPersistIntoRuntimeOverrides() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let firstModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )
    let overlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "corp.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .match, policy: "Proxy"),
      ],
      disabledRuleMatchers: [
        ManagedRuleDisableMatcher(mode: .contains, pattern: "ads.example"),
      ]
    )

    firstModel.ruleOverlaySettings = overlay

    let secondModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(secondModel.ruleOverlaySettings, overlay)
    XCTAssertEqual(secondModel.overrides.ruleOverlay, overlay)
  }

  func testGlobalRuleOverlayPreflightFailureDoesNotPersistWithActiveProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - MATCH,DIRECT
    """.write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let rejectingCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "bad-preflight.example"
    )
    let model = AppModel(
      paths: paths,
      profileStore: store,
      defaults: defaults,
      bundledCoreURLProvider: { rejectingCore }
    )
    let overlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "bad-preflight.example", policy: "DIRECT"),
      ]
    )

    let didUpdate = await model.updateGlobalRuleOverlay(overlay)

    XCTAssertFalse(didUpdate)
    XCTAssertEqual(model.ruleOverlaySettings, .disabled)
    XCTAssertTrue(model.lastError?.contains("rejected by test core") == true)
    // Nothing was stored and nothing was reverted, so there is no apply outcome to report.
    XCTAssertNil(model.lastRuntimeApplyOutcome)

    let reloadedModel = AppModel(
      paths: paths,
      profileStore: store,
      defaults: defaults,
      bundledCoreURLProvider: { rejectingCore }
    )
    XCTAssertEqual(reloadedModel.ruleOverlaySettings, .disabled)
  }

  func testGlobalRuleOverlaySavesWithoutActiveProfileWhenCoreWouldReject() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let rejectingCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "bad-preflight.example"
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults,
      bundledCoreURLProvider: { rejectingCore }
    )
    let overlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "bad-preflight.example", policy: "DIRECT"),
      ]
    )

    let didUpdate = await model.updateGlobalRuleOverlay(overlay)

    XCTAssertTrue(didUpdate)
    XCTAssertEqual(model.ruleOverlaySettings, overlay)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.lastRuntimeApplyOutcome, .savedForNextStart(.rules))
  }

  func testGlobalRuleOverlayReachesTheRunningCoreAndReportsItApplied() async throws {
    // Issue #15: the Settings rule overlay used to be written straight to disk with nothing
    // reloading the core, so an edit made while running changed no traffic at all.
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let overlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "live.example", policy: "DIRECT"),
      ]
    )

    let didUpdate = await model.updateGlobalRuleOverlay(overlay)

    XCTAssertTrue(didUpdate)
    XCTAssertEqual(model.ruleOverlaySettings, overlay)
    XCTAssertEqual(model.lastRuntimeApplyOutcome, .applied(.rules))
    let reloadPaths = await client.reloadRequestPaths()
    XCTAssertEqual(reloadPaths.count, 1)
    let runtimeConfig = try String(contentsOfFile: XCTUnwrap(reloadPaths.first), encoding: .utf8)
    XCTAssertTrue(runtimeConfig.contains("DOMAIN-SUFFIX,live.example,DIRECT"))
  }

  func testGlobalRuleOverlayRestoresPreviousRulesAndReportsTheRollbackWhenReloadFails() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload rejected"
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: defaults,
      bundledCoreURLProvider: { preflightCore }
    )
    let stableOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "stable.example", policy: "DIRECT"),
      ]
    )
    model.ruleOverlaySettings = stableOverlay
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: profile.originalConfigPath),
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let rejectedOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "rejected.example", policy: "DIRECT"),
      ]
    )

    let didUpdate = await model.updateGlobalRuleOverlay(rejectedOverlay)

    XCTAssertFalse(didUpdate)
    // Stored settings must match what the core is actually running, and the user must be told the
    // edit was taken back rather than finding it gone.
    XCTAssertEqual(model.ruleOverlaySettings, stableOverlay)
    XCTAssertTrue(model.lastError?.contains("reload rejected") == true)
    guard case let .rolledBack(change, message)? = model.lastRuntimeApplyOutcome else {
      return XCTFail("expected a reported rollback, got \(String(describing: model.lastRuntimeApplyOutcome))")
    }
    XCTAssertEqual(change, .rules)
    XCTAssertTrue(message.contains("reload rejected"))

    let reloadedModel = AppModel(
      paths: paths,
      profileStore: store,
      defaults: defaults,
      bundledCoreURLProvider: { preflightCore }
    )
    XCTAssertEqual(reloadedModel.ruleOverlaySettings, stableOverlay)
  }

  func testTunSettingsMigratesMissingRouteExcludeAddressesFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "stack": "gvisor",
        "device": "utun9",
        "autoRoute": false,
        "strictRoute": true,
        "autoDetectInterface": false,
        "dnsHijack": ["any:53"],
        "mtu": 1400,
      ],
      forKey: Self.tunSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.tunSettings.stack, .gvisor)
    XCTAssertEqual(model.tunSettings.device, "utun9")
    XCTAssertFalse(model.tunSettings.autoRoute)
    XCTAssertTrue(model.tunSettings.strictRoute)
    XCTAssertFalse(model.tunSettings.autoDetectInterface)
    XCTAssertEqual(model.tunSettings.dnsHijack, ["any:53"])
    XCTAssertEqual(model.tunSettings.mtu, 1400)
    XCTAssertEqual(model.tunSettings.routeExcludeAddresses, [])
    XCTAssertTrue(model.tunSettings.dnsFakeIPEnabled)
    XCTAssertEqual(model.tunSettings.fakeIPRange, "198.18.0.1/16")
    XCTAssertTrue(model.tunSettings.systemDNSOverrideEnabled)
    XCTAssertEqual(model.tunSettings.effectiveSystemDNSServers, ["114.114.114.114"])
    XCTAssertEqual(model.tunSettings.dns, .default)
    XCTAssertEqual(model.overrides.tunSettings, model.tunSettings)
  }

  func testNewTunSettingsUseDefaultDNSOverlay() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.tunSettings.dns, .default)
    XCTAssertEqual(model.tunSettings.dns.nameserver, ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"])
    XCTAssertEqual(model.tunSettings.dns.fallback, ["tls://8.8.4.4", "tls://1.1.1.1"])
    XCTAssertTrue(model.tunSettings.dns.fakeIPFilter.contains("*.local"))
  }

  func testTunDNSDefaultsMigrationFillsEmptyLegacyOverlay() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "stack": "mixed",
        "device": "utun1024",
        "autoRoute": true,
        "strictRoute": false,
        "autoDetectInterface": true,
        "dnsHijack": ["any:53"],
        "mtu": 1500,
        "routeExcludeAddresses": [],
        "dnsFakeIPEnabled": true,
        "fakeIPRange": "198.18.0.1/16",
        "systemDNSOverrideEnabled": true,
        "systemDNSServers": ["114.114.114.114"],
        "dns": [:],
      ],
      forKey: Self.tunSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.tunSettings.dns, .default)
    XCTAssertEqual(defaults.integer(forKey: Self.tunDNSDefaultsVersionKey), 1)
  }

  func testTunDNSDefaultsMigrationPreservesCustomOverlay() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "stack": "mixed",
        "device": "utun1024",
        "autoRoute": true,
        "strictRoute": false,
        "autoDetectInterface": true,
        "dnsHijack": ["any:53"],
        "mtu": 1500,
        "routeExcludeAddresses": [],
        "dnsFakeIPEnabled": true,
        "fakeIPRange": "198.18.0.1/16",
        "systemDNSOverrideEnabled": true,
        "systemDNSServers": ["114.114.114.114"],
        "dns": [
          "nameserver": ["https://dns.example/dns-query"],
          "fakeIPFilter": ["*.custom"],
        ],
      ],
      forKey: Self.tunSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.tunSettings.dns.nameserver, ["https://dns.example/dns-query"])
    XCTAssertEqual(model.tunSettings.dns.fakeIPFilter, ["*.custom"])
    XCTAssertEqual(defaults.integer(forKey: Self.tunDNSDefaultsVersionKey), 1)
  }

  func testNetworkExtensionRoutingSettingsMigratesMissingFieldsFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [:],
      forKey: Self.networkExtensionRoutingSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertTrue(model.networkExtensionRoutingSettings.excludeLAN)
    XCTAssertTrue(model.networkExtensionRoutingSettings.dnsCaptureEnabled)
    XCTAssertTrue(model.networkExtensionRoutingSettings.dnsFakeIPEnabled)
    XCTAssertEqual(model.networkExtensionRoutingSettings.dnsListenPort, 1053)
    XCTAssertTrue(model.networkExtensionRoutingSettings.systemDNSOverrideEnabled)
    XCTAssertEqual(model.networkExtensionRoutingSettings.effectiveSystemDNSServers, ["114.114.114.114"])
    XCTAssertEqual(model.networkExtensionRoutingSettings.customRouteExcludeCIDRs, [])
    XCTAssertEqual(
      model.networkExtensionRoutingSettings.effectiveRouteExcludeCIDRs,
      NetworkExtensionRoutingSettings.defaultLANRouteExcludeCIDRs
    )
  }

  func testNetworkExtensionRoutingSettingsMigratesPersistedLegacyFakeIPDNS() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      ["excludeLAN": false, "dnsFakeIP": true, "customRouteExcludeCIDRs": ["100.64.0.0/10"]],
      forKey: Self.networkExtensionRoutingSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertFalse(model.networkExtensionRoutingSettings.excludeLAN)
    XCTAssertTrue(model.networkExtensionRoutingSettings.dnsFakeIPEnabled)
    XCTAssertEqual(model.networkExtensionRoutingSettings.customRouteExcludeCIDRs, ["100.64.0.0/10"])
  }

  func testUpdatingTunSettingsRejectsInvalidCIDRAndSystemDNS() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )

    var settings = TunSettings.default
    settings.routeExcludeAddresses = ["foo/24"]

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN route exclude CIDR: foo/24")

    settings = .default
    settings.systemDNSServers = ["not-a-dns-server"]

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN system DNS server: not-a-dns-server")

    settings = .default
    settings.dns = TunDNSSettings(nameserver: ["bad resolver"])

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN DNS nameserver: bad resolver")

    settings = .default
    settings.dns = TunDNSSettings(nameserver: ["999.1.1.1"])

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN DNS nameserver: 999.1.1.1")

    settings = .default
    settings.dns = TunDNSSettings(nameserver: ["https://999.1.1.1/dns-query"])

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN DNS nameserver: https://999.1.1.1/dns-query")

    settings = .default
    settings.dns = TunDNSSettings(defaultNameserver: ["https://dns.alidns.com/dns-query"])

    XCTAssertFalse(model.updateTunSettings(settings))
    XCTAssertEqual(model.lastError, "Invalid TUN DNS default-nameserver: https://dns.alidns.com/dns-query")
  }

  func testExternalControllerSettingsMigratesMissingCORSFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "enabled": false,
        "host": "localhost",
        "port": 19197,
        "secret": "saved-secret",
      ],
      forKey: Self.externalControllerSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertFalse(model.externalControllerSettings.enabled)
    XCTAssertEqual(model.externalControllerSettings.host, "localhost")
    XCTAssertEqual(model.externalControllerSettings.port, 19197)
    XCTAssertEqual(model.externalControllerSettings.cors, .default)
    XCTAssertNotEqual(model.externalControllerSettings.secret, "saved-secret")
    XCTAssertFalse(model.externalControllerSettings.secret.isEmpty)
    XCTAssertEqual(model.overrides.externalControllerHost, "127.0.0.1")
    XCTAssertEqual(model.overrides.externalControllerPort, 19197)
    XCTAssertFalse(model.overrides.externalControllerCORS.enabled)
  }

  func testExternalDashboardProfileStoresSecretOutsidePersistedProfileAndDowngradesRemoteWriteToCopy() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let dashboardSecrets = InMemorySecretStore()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults,
      externalDashboardSecretStore: dashboardSecrets
    )

    let profile = ExternalDashboardProfile(
      name: "Local YACD",
      url: URL(string: "https://yacd.example")!,
      readOnly: false
    )

    XCTAssertTrue(model.saveExternalDashboardProfile(profile, secret: "dashboard-secret"))
    let saved = try XCTUnwrap(model.externalDashboardProfiles.first { $0.name == "Local YACD" })
    let account = try XCTUnwrap(saved.secretAccount)
    let encodedProfiles = try String(data: JSONEncoder().encode(model.externalDashboardProfiles), encoding: .utf8)

    XCTAssertEqual(dashboardSecrets.storedValues[account], "dashboard-secret")
    XCTAssertFalse(encodedProfiles?.contains("dashboard-secret") == true)
    let plan = model.externalDashboardOpenPlan(for: saved)
    let queryItems = URLComponents(url: plan.url, resolvingAgainstBaseURL: false)?.queryItems ?? []

    XCTAssertEqual(plan.secretDelivery, .manualCopy)
    XCTAssertEqual(plan.secretForManualCopy, "dashboard-secret")
    XCTAssertNil(queryItems.first { $0.name.caseInsensitiveCompare("secret") == .orderedSame })
    XCTAssertNil(URLComponents(url: plan.url, resolvingAgainstBaseURL: false)?.fragment)
    XCTAssertFalse(model.externalControllerSettings.cors.allowedOrigins.contains("https://yacd.example"))
  }

  func testReadOnlyExternalDashboardDoesNotExposeControllerSecret() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let dashboardSecrets = InMemorySecretStore()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults,
      externalDashboardSecretStore: dashboardSecrets
    )
    let profile = ExternalDashboardProfile(
      name: "Read Only",
      url: URL(string: "https://yacd.example?theme=dark&secret=embedded")!,
      readOnly: true
    )

    XCTAssertTrue(model.saveExternalDashboardProfile(profile, secret: "dashboard-secret"))
    let saved = try XCTUnwrap(model.externalDashboardProfiles.first { $0.name == "Read Only" })
    let url = model.externalDashboardURL(for: saved)
    let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

    XCTAssertEqual(queryItems.first { $0.name == "theme" }?.value, "dark")
    XCTAssertEqual(queryItems.first { $0.name == "hostname" }?.value, model.externalControllerSettings.normalizedHost)
    XCTAssertEqual(queryItems.first { $0.name == "port" }?.value, "\(model.externalControllerSettings.normalizedPort)")
    XCTAssertNil(queryItems.first { $0.name.caseInsensitiveCompare("secret") == .orderedSame })
    XCTAssertNil(saved.secretAccount)
    XCTAssertEqual(model.externalDashboardOpenPlan(for: saved).secretDelivery, .none)
  }

  func testTrustedExternalDashboardUsesFragmentSecretAndRemovesQuerySecret() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let dashboardSecrets = InMemorySecretStore()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults,
      externalDashboardSecretStore: dashboardSecrets
    )
    let profile = ExternalDashboardProfile(
      name: "Trusted Remote",
      url: URL(string: "https://yacd.example/app?theme=dark&secret=embedded#/proxies?secret=old&tab=rules")!,
      readOnly: false,
      trustedForSecretAutofill: true
    )

    XCTAssertTrue(model.saveExternalDashboardProfile(profile, secret: "dashboard secret"))
    let saved = try XCTUnwrap(model.externalDashboardProfiles.first { $0.name == "Trusted Remote" })
    let plan = model.externalDashboardOpenPlan(for: saved)
    let components = try XCTUnwrap(URLComponents(url: plan.url, resolvingAgainstBaseURL: false))
    let queryItems = components.queryItems ?? []
    let fragment = try XCTUnwrap(components.fragment)
    let fragmentQuery = String(fragment.split(separator: "?", maxSplits: 1).last ?? "")
    var fragmentComponents = URLComponents()
    fragmentComponents.query = fragmentQuery
    let fragmentItems = fragmentComponents.queryItems ?? []

    XCTAssertEqual(plan.secretDelivery, .fragment)
    XCTAssertNil(plan.secretForManualCopy)
    XCTAssertEqual(queryItems.first { $0.name == "theme" }?.value, "dark")
    XCTAssertEqual(queryItems.first { $0.name == "hostname" }?.value, model.externalControllerSettings.normalizedHost)
    XCTAssertEqual(queryItems.first { $0.name == "port" }?.value, "\(model.externalControllerSettings.normalizedPort)")
    XCTAssertNil(queryItems.first { $0.name.caseInsensitiveCompare("secret") == .orderedSame })
    XCTAssertTrue(fragment.hasPrefix("/proxies?"))
    XCTAssertEqual(fragmentItems.first { $0.name == "tab" }?.value, "rules")
    XCTAssertEqual(fragmentItems.first { $0.name.caseInsensitiveCompare("secret") == .orderedSame }?.value, "dashboard secret")
    XCTAssertEqual(model.externalControllerSettings.cors.allowedOrigins, ["https://yacd.example"])
    XCTAssertEqual(model.overrides.externalControllerCORS.allowedOrigins, ["https://yacd.example"])
  }

  func testLocalExternalDashboardAutofillsSecretWithoutTrustedFlag() throws {
    let plan = AppModel.dashboardOpenPlan(
      baseURL: URL(string: "http://localhost:9090/ui?secret=old")!,
      controllerHost: "127.0.0.1",
      controllerPort: 9097,
      readOnly: false,
      trustedForSecretAutofill: false,
      secret: "local-secret"
    )
    let components = try XCTUnwrap(URLComponents(url: plan.url, resolvingAgainstBaseURL: false))

    XCTAssertEqual(plan.secretDelivery, .fragment)
    XCTAssertNil((components.queryItems ?? []).first { $0.name.caseInsensitiveCompare("secret") == .orderedSame })
    XCTAssertEqual(components.fragment, "secret=local-secret")
  }

  func testExternalDashboardProfileDecodesTrustedAutofillAsFalseByDefault() throws {
    let data = """
    {
      "id": "\(UUID().uuidString)",
      "name": "Legacy",
      "url": "https://yacd.example",
      "readOnly": false,
      "secretAccount": "external-dashboard-legacy"
    }
    """.data(using: .utf8)!

    let decoded = try JSONDecoder().decode(ExternalDashboardProfile.self, from: data)

    XCTAssertFalse(decoded.trustedForSecretAutofill)
  }

  func testExternalControllerSettingsMigratesPartialNestedCORSFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "enabled": true,
        "host": "localhost",
        "port": 19198,
        "secret": "saved-secret",
        "cors": [
          "enabled": true,
        ],
      ],
      forKey: Self.externalControllerSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertTrue(model.externalControllerSettings.enabled)
    XCTAssertEqual(model.externalControllerSettings.host, "localhost")
    XCTAssertEqual(model.externalControllerSettings.port, 19198)
    XCTAssertTrue(model.externalControllerSettings.cors.enabled)
    XCTAssertEqual(model.externalControllerSettings.cors.allowPrivateNetwork, ExternalControllerCORSSettings.default.allowPrivateNetwork)
    XCTAssertEqual(model.externalControllerSettings.cors.allowedOrigins, ExternalControllerCORSSettings.default.allowedOrigins)
    XCTAssertNotEqual(model.externalControllerSettings.secret, "saved-secret")
    XCTAssertEqual(model.overrides.externalControllerHost, "127.0.0.1")
    XCTAssertTrue(model.overrides.externalControllerCORS.enabled)
    XCTAssertEqual(model.overrides.externalControllerCORS.allowedOrigins, ExternalControllerCORSSettings.default.allowedOrigins)
  }

  func testExternalControllerSettingsRemovesLegacyDefaultPanelCORSOriginsOnLoad() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "enabled": true,
        "host": "127.0.0.1",
        "port": 19198,
        "secret": "saved-secret",
        "cors": [
          "enabled": true,
          "allowPrivateNetwork": true,
          "allowedOrigins": [
            "https://custom.example",
            "https://yacd.metacubex.one",
            "https://metacubex.github.io",
            "https://board.zash.run.place",
          ],
        ],
      ],
      forKey: Self.externalControllerSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.externalControllerSettings.cors.allowedOrigins, ["https://custom.example"])
    XCTAssertEqual(model.overrides.externalControllerCORS.allowedOrigins, ["https://custom.example"])
  }

  func testRuntimeOverridesMigratesMissingNestedSettings() throws {
    let data = try JSONSerialization.data(
      withJSONObject: [
        "mixedPort": 7891,
        "externalControllerHost": "localhost",
        "externalControllerPort": 19197,
        "secret": "secret-token",
        "allowLan": true,
        "mode": "global",
        "logLevel": "debug",
        "unifiedDelay": true,
        "dnsEnabled": true,
        "tunEnabled": true,
      ]
    )

    let decoded = try JSONDecoder().decode(RuntimeOverrides.self, from: data)

    XCTAssertEqual(decoded.mixedPort, 7891)
    XCTAssertEqual(decoded.externalControllerHost, "127.0.0.1")
    XCTAssertEqual(decoded.externalControllerPort, 19197)
    XCTAssertEqual(decoded.secret, "secret-token")
    XCTAssertTrue(decoded.allowLan)
    XCTAssertFalse(decoded.ipv6Enabled)
    XCTAssertEqual(decoded.mode, .global)
    XCTAssertEqual(decoded.logLevel, "debug")
    XCTAssertTrue(decoded.unifiedDelay)
    XCTAssertEqual(decoded.dnsEnabled, true)
    XCTAssertTrue(decoded.tunEnabled)
    XCTAssertEqual(decoded.externalControllerCORS, .default)
    XCTAssertEqual(decoded.tunSettings, .default)
  }

  func testDelayTestSettingsMigratesMissingTimeoutFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "mode": "nativePing",
        "unifiedDelay": true,
      ],
      forKey: Self.delayTestSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.delayTestSettings.mode, .nativePing)
    XCTAssertTrue(model.delayTestSettings.unifiedDelay)
    XCTAssertEqual(model.delayTestSettings.timeoutMilliseconds, DelayTestSettings.default.timeoutMilliseconds)
    XCTAssertTrue(model.overrides.unifiedDelay)
  }

  func testProxyPageSettingsPersistAcrossStoreReloads() throws {
    let defaults = try Self.makeIsolatedDefaults()
    let first = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    first.proxyPageSettings = ProxyPageSettings(
      viewMode: .allGroups,
      sortOrder: .delay,
      nodePresentation: .list,
      showsNodeDetails: false,
      closesOldConnectionsAfterSwitch: true,
      customDelayTestURLsByGroupName: [
        "Proxy": " https://example.com/delay ",
        "Auto": "https://example.com/auto",
      ]
    )

    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(reloaded.proxyPageSettings.viewMode, .allGroups)
    XCTAssertEqual(reloaded.proxyPageSettings.sortOrder, .delay)
    XCTAssertEqual(reloaded.proxyPageSettings.nodePresentation, .list)
    XCTAssertFalse(reloaded.proxyPageSettings.showsNodeDetails)
    XCTAssertTrue(reloaded.proxyPageSettings.closesOldConnectionsAfterSwitch)
    XCTAssertEqual(
      reloaded.proxyPageSettings.customDelayTestURLText(forGroupName: "Proxy"),
      "https://example.com/delay"
    )
    XCTAssertEqual(
      reloaded.proxyPageSettings.customDelayTestURLText(forGroupName: "Auto"),
      "https://example.com/auto"
    )
  }

  func testProxyPageSettingsMigratesMissingFieldsFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "sortOrder": "delay",
        "customDelayTestURLsByGroupName": [
          " Proxy ": " https://example.com/delay ",
          "Empty": "",
        ],
      ],
      forKey: Self.proxyPageSettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.proxyPageSettings.viewMode, ProxyPageSettings.default.viewMode)
    XCTAssertEqual(model.proxyPageSettings.sortOrder, .delay)
    XCTAssertEqual(model.proxyPageSettings.nodePresentation, ProxyPageSettings.default.nodePresentation)
    XCTAssertEqual(
      model.proxyPageSettings.customDelayTestURLText(forGroupName: "Proxy"),
      "https://example.com/delay"
    )
    XCTAssertEqual(model.proxyPageSettings.customDelayTestURLText(forGroupName: "Empty"), "")
  }

  func testIPv6SettingPersistsAndSyncsRuntimeOverrides() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let firstModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertFalse(firstModel.ipv6Enabled)
    XCTAssertFalse(firstModel.overrides.ipv6Enabled)

    firstModel.setIPv6Enabled(true)

    XCTAssertTrue(firstModel.ipv6Enabled)
    XCTAssertTrue(firstModel.overrides.ipv6Enabled)

    let secondModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertTrue(secondModel.ipv6Enabled)
    XCTAssertTrue(secondModel.overrides.ipv6Enabled)
  }

  func testSystemProxySettingsMigratesMissingGuardIntervalFromUserDefaults() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    try Self.storeJSON(
      [
        "proxyHost": "192.168.1.20",
        "customBypassDomains": ["localhost", "*.corp"],
        "useDefaultBypass": false,
        "validateBypass": false,
        "guardEnabled": true,
      ],
      forKey: Self.systemProxySettingsDefaultsKey,
      defaults: defaults
    )

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.systemProxySettings.proxyHost, "192.168.1.20")
    XCTAssertEqual(model.systemProxySettings.customBypassDomains, ["localhost", "*.corp"])
    XCTAssertFalse(model.systemProxySettings.useDefaultBypass)
    XCTAssertFalse(model.systemProxySettings.validateBypass)
    XCTAssertTrue(model.systemProxySettings.guardEnabled)
    XCTAssertEqual(model.systemProxySettings.guardIntervalSeconds, SystemProxySettings.default.guardIntervalSeconds)
  }

  func testSystemProxySettingsFallsBackForWrongTypedGuardIntervalWithoutResettingSiblings() throws {
    let data = try JSONSerialization.data(
      withJSONObject: [
        "proxyHost": "192.168.1.20",
        "customBypassDomains": ["localhost", "*.corp"],
        "useDefaultBypass": false,
        "validateBypass": false,
        "guardEnabled": true,
        "guardIntervalSeconds": "slow",
      ]
    )

    let decoded = try JSONDecoder().decode(SystemProxySettings.self, from: data)

    XCTAssertEqual(decoded.proxyHost, "192.168.1.20")
    XCTAssertEqual(decoded.customBypassDomains, ["localhost", "*.corp"])
    XCTAssertFalse(decoded.useDefaultBypass)
    XCTAssertFalse(decoded.validateBypass)
    XCTAssertTrue(decoded.guardEnabled)
    XCTAssertEqual(decoded.guardIntervalSeconds, SystemProxySettings.default.guardIntervalSeconds)
  }

  func testExternalControllerCORSSettingsNormalizesOriginsWhenDecoded() throws {
    let data = try JSONSerialization.data(
      withJSONObject: [
        "enabled": true,
        "allowPrivateNetwork": false,
        "allowedOrigins": [
          " https://custom.example ",
          "https://custom.example",
          "\n",
          "HTTPS://PANEL.EXAMPLE",
        ],
      ]
    )

    let decoded = try JSONDecoder().decode(ExternalControllerCORSSettings.self, from: data)

    XCTAssertTrue(decoded.enabled)
    XCTAssertFalse(decoded.allowPrivateNetwork)
    XCTAssertEqual(decoded.allowedOrigins, ["https://custom.example", "HTTPS://PANEL.EXAMPLE"])
  }

  func testSystemProxySettingsNormalizesCustomBypassDomainsWhenDecoded() throws {
    let data = try JSONSerialization.data(
      withJSONObject: [
        "proxyHost": "192.168.1.20",
        "customBypassDomains": [
          " localhost ",
          "LOCALHOST",
          "",
          "\n",
          " *.corp ",
          "*.corp",
        ],
        "useDefaultBypass": false,
        "validateBypass": true,
        "guardEnabled": true,
        "guardIntervalSeconds": 10,
      ]
    )

    let decoded = try JSONDecoder().decode(SystemProxySettings.self, from: data)

    XCTAssertEqual(decoded.customBypassDomains, ["localhost", "*.corp"])
    XCTAssertFalse(decoded.useDefaultBypass)
    XCTAssertTrue(decoded.validateBypass)
    XCTAssertTrue(decoded.guardEnabled)
    XCTAssertEqual(decoded.guardIntervalSeconds, 10)
  }

  func testPersistedSettingsRoundTripCurrentSchema() throws {
    try assertRoundTrip(
      DelayTestSettings(mode: .nativePing, unifiedDelay: true, timeoutMilliseconds: 2_500)
    )
    try assertRoundTrip(
      SubscriptionFetchSettings(
        userAgent: "Clash Verge/2.0.0",
        timeoutSeconds: 45,
        useLocalClashProxy: false,
        useSystemProxy: true,
        allowsInsecureTLS: true,
        automaticUpdatesEnabled: false,
        defaultUpdateIntervalMinutes: 2_880,
        backgroundCheckIntervalMinutes: 120,
        retryCapMinutes: 360,
        notifyOnUpdateFailure: true
      )
    )
    try assertRoundTrip(
      MenuBarPinnedGroupSettings(groupNames: ["Proxy", "Auto", "Fallback", "Ignored"])
    )
    try assertRoundTrip(
      ProxyPageSettings(
        viewMode: .allGroups,
        sortOrder: .delay,
        nodePresentation: .list,
        showsNodeDetails: false,
        closesOldConnectionsAfterSwitch: true,
        customDelayTestURLsByGroupName: ["Proxy": "https://example.com/delay"]
      )
    )
    try assertRoundTrip(
      NetworkPolicySettings(
        rules: [
          NetworkPolicyRule(
            name: "Office",
            ssid: "CorpWiFi",
            proxyRoutingMode: .systemProxy,
            enableSystemProxy: true
          ),
        ]
      )
    )
    try assertRoundTrip(
      ExternalControllerCORSSettings(
        enabled: true,
        allowPrivateNetwork: false,
        allowedOrigins: ["https://custom.example", "https://yacd.metacubex.one"]
      )
    )
    try assertRoundTrip(
      PersistedRuntimeSettings(
        mixedPort: 7891,
        allowLan: true,
        dnsEnabled: true,
        mode: .global,
        logLevel: "debug"
      )
    )
    try assertRoundTrip(
      ExternalControllerSettings(
        enabled: true,
        host: "localhost",
        port: 19197,
        secret: "secret-token",
        cors: ExternalControllerCORSSettings(enabled: false, allowPrivateNetwork: false, allowedOrigins: ["https://custom.example"])
      )
    )
    try assertRoundTrip(
      SystemProxySettings(
        proxyHost: "127.0.0.1",
        customBypassDomains: ["localhost", "*.corp"],
        useDefaultBypass: false,
        validateBypass: true,
        guardEnabled: true,
        guardIntervalSeconds: 10
      )
    )
    try assertRoundTrip(
      TunSettings(
        stack: .gvisor,
        device: "utun9",
        autoRoute: false,
        strictRoute: true,
        autoDetectInterface: false,
        dnsHijack: ["any:53"],
        mtu: 1400,
        routeExcludeAddresses: ["10.0.0.0/8"],
        dns: TunDNSSettings(
          fakeIPFilter: ["*.lan"],
          nameserver: ["223.5.5.5"],
          fallback: ["https://dns.google/dns-query"],
          proxyServerNameserver: ["119.29.29.29"],
          directNameserver: ["114.114.114.114"],
          nameserverPolicy: ["geosite:cn": "223.5.5.5"],
          hosts: ["router.lan": "192.168.1.1"]
        )
      )
    )
    try assertRoundTrip(
      NetworkExtensionRoutingSettings(
        excludeLAN: false,
        customRouteExcludeCIDRs: ["100.64.0.0/10", "2001:db8::/32"]
      )
    )
    try assertRoundTrip(
      RuntimeOverrides(
        mixedPort: 7891,
        externalControllerHost: "127.0.0.1",
        externalControllerPort: 19197,
        secret: "secret-token",
        allowLan: true,
        ipv6Enabled: true,
        mode: .global,
        logLevel: "debug",
        dnsEnabled: true,
        tunEnabled: true,
        unifiedDelay: true,
        externalControllerCORS: ExternalControllerCORSSettings(enabled: true, allowPrivateNetwork: false, allowedOrigins: ["https://custom.example"]),
        tunSettings: TunSettings(
          stack: .system,
          device: "utun10",
          autoRoute: true,
          strictRoute: true,
          autoDetectInterface: true,
          dnsHijack: ["any:53"],
          mtu: 1500,
          routeExcludeAddresses: ["192.168.0.0/16"]
        )
      )
    )
  }

  func testRuntimeSettingsPersistAcrossStoreReloads() throws {
    let defaults = try Self.makeIsolatedDefaults()
    let first = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    first.overrides.mixedPort = 17_891
    first.overrides.allowLan = true
    first.overrides.dnsEnabled = true
    first.overrides.logLevel = "debug"
    first.overrides.mode = .global

    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(reloaded.overrides.mixedPort, 17_891)
    XCTAssertTrue(reloaded.overrides.allowLan)
    XCTAssertEqual(reloaded.overrides.dnsEnabled, true)
    XCTAssertEqual(reloaded.overrides.logLevel, "debug")
    XCTAssertEqual(reloaded.overrides.mode, .global)
  }

  func testRuntimeSettingsPersistenceExcludesEphemeralRuntimeOverrides() throws {
    let defaults = try Self.makeIsolatedDefaults()
    let first = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    first.overrides.mixedPort = 17_892
    first.overrides.secret = "must-not-persist"
    first.overrides.tunEnabled = true

    let persistedData = try XCTUnwrap(defaults.data(forKey: Self.runtimeSettingsDefaultsKey))
    let persistedObject = try XCTUnwrap(
      JSONSerialization.jsonObject(with: persistedData) as? [String: Any]
    )
    XCTAssertEqual(persistedObject["mixedPort"] as? Int, 17_892)
    XCTAssertNil(persistedObject["secret"])
    XCTAssertNil(persistedObject["tunEnabled"])
    XCTAssertNil(persistedObject["externalControllerHost"])

    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(reloaded.overrides.mixedPort, 17_892)
    XCTAssertNotEqual(reloaded.overrides.secret, "must-not-persist")
    XCTAssertFalse(reloaded.overrides.secret.isEmpty)
    XCTAssertFalse(reloaded.overrides.tunEnabled)
  }

  func testPartialRuntimeSettingsDecodeUsesLaunchDefaults() throws {
    let data = try JSONSerialization.data(withJSONObject: ["mixedPort": 17_893])
    let decoded = try JSONDecoder().decode(PersistedRuntimeSettings.self, from: data)

    XCTAssertEqual(decoded.mixedPort, 17_893)
    XCTAssertFalse(decoded.allowLan)
    XCTAssertNil(decoded.dnsEnabled)
    XCTAssertEqual(decoded.mode, .rule)
    XCTAssertEqual(decoded.logLevel, "info")
  }

  func testAppModelRuntimeOverridesPersistAcrossModelReloads() throws {
    let defaults = try Self.makeIsolatedDefaults()
    let paths = try Self.makeRuntimePaths()
    let first = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    first.overrides.mixedPort = 17_894
    first.overrides.allowLan = true
    first.overrides.dnsEnabled = true
    first.overrides.logLevel = "warning"
    first.setMode(.direct)

    let reloaded = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(reloaded.overrides.mixedPort, 17_894)
    XCTAssertTrue(reloaded.overrides.allowLan)
    XCTAssertEqual(reloaded.overrides.dnsEnabled, true)
    XCTAssertEqual(reloaded.overrides.logLevel, "warning")
    XCTAssertEqual(reloaded.overrides.mode, .direct)
  }

  func testLaunchSettingsUseMainAppLoginServiceAndPersistSilentStart() async throws {
    let paths = try Self.makeRuntimePaths()
    let suiteName = "ClashMaxLaunchSettingsTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let service = FakeLoginItemService(status: .notRegistered)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: service,
      defaults: defaults
    )

    XCTAssertFalse(model.launchSettings.launchAtLogin)
    XCTAssertFalse(model.launchSettings.autoConnectOnLaunch)
    model.settings.setAutoConnectOnLaunch(true)
    XCTAssertTrue(model.launchSettings.autoConnectOnLaunch)
    XCTAssertFalse(model.launchSettings.silentStart)
    XCTAssertFalse(model.launchSettings.launchAtLogin)
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertNil(model.launchConnectionTask)

    await model.updateLaunchAtLogin(true)
    XCTAssertEqual(service.registerCount, 1)
    XCTAssertTrue(model.launchSettings.launchAtLogin)

    model.setSilentStart(true)
    XCTAssertTrue(model.launchSettings.silentStart)

    model.openLoginItemsSettings()
    XCTAssertEqual(service.openSettingsCount, 1)

    let reloaded = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: FakeLoginItemService(status: .enabled),
      defaults: defaults
    )
    XCTAssertTrue(reloaded.launchSettings.silentStart)
    reloaded.refreshLaunchSettings()
    XCTAssertTrue(reloaded.launchSettings.autoConnectOnLaunch)
    reloaded.settings.setAutoConnectOnLaunch(false)
    XCTAssertTrue(reloaded.launchSettings.launchAtLogin)
    XCTAssertTrue(reloaded.launchSettings.silentStart)
    XCTAssertFalse(reloaded.launchSettings.autoConnectOnLaunch)
    defaults.removeObject(forKey: PersistedSettingsStore.autoConnectOnLaunchDefaultsKey)
    model.refreshLaunchSettings()
    XCTAssertFalse(model.launchSettings.autoConnectOnLaunch)
    XCTAssertTrue(SettingsSearchEntry.all.contains(.init(category: .general, title: "Auto-Connect on Launch")))
  }

  private struct LaunchFixture {
    let model: AppModel
    let launcher: CountingProcessLauncher
    let validator: RecordingRuntimeConfigValidator
    let runner: GateableCommandRunner
    let helper: ReadyTunnelHelperTransport
    let service: StaticHelperService
    let requester: StaticSystemExtensionRequester
    let manager: RecordingTransparentProxyManager
    let monitor: ManualNetworkEnvironmentMonitor
    let disk: BlockingProfileManifestLoadDiskIO?

    @MainActor
    func launch(event: NSAppleEventDescriptor? = nil) async {
      model.handleProcessLaunch(event: event, warmupAllowed: true)
      await model.launchConnectionTask?.value
    }
  }

  private func makeLaunchFixture(
    mode: ProxyRoutingMode = .systemProxy,
    enabled: Bool = true,
    silent: Bool = false,
    hasProfile: Bool = true,
    blockManifest: Bool = false,
    missingCore: Bool = false,
    validation: Result<Void, Error> = .success(()),
    readiness: CoreReadinessProbing = RecordingCoreReadinessProbe(),
    provider: any CurrentNetworkProviding = StaticCurrentNetworkProvider(ssid: nil),
    helperStatus: SMAppService.Status = .enabled,
    recovery: (@MainActor (UserDefaults, GateableCommandRunner) async throws -> SystemProxyController)? = nil
  ) async throws -> LaunchFixture {
    let paths = try Self.makeRuntimePaths()
    addTeardownBlock { try? FileManager.default.removeItem(at: paths.appSupport) }
    let defaults = try Self.makeIsolatedDefaults()
    let login = FakeLoginItemService(status: .notRegistered)
    let settings = PersistedSettingsStore(loginItemService: login, defaults: defaults)
    settings.setAutoConnectOnLaunch(enabled)
    settings.setSilentStart(silent)
    settings.proxyRoutingMode = mode
    let original = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    if hasProfile {
      let source = paths.appSupport.appendingPathComponent("source.yaml")
      try Self.writeProxyConfig(named: "Example", to: source)
      let profile = try await original.importLocalConfig(from: source)
      ProxyPreviewStore(defaults: defaults).storeSelections(["Proxy": "DIRECT"], for: profile.id)
    }
    let disk = blockManifest ? BlockingProfileManifestLoadDiskIO(
      manifest: ProfileManifest(profiles: original.profiles, activeProfileID: original.activeProfileID)
    ) : nil
    let io: any ProfileDiskStoring = if let disk { disk } else { ProfileDiskIO() }
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore(), diskIO: io)
    let launcher = CountingProcessLauncher()
    let validator = RecordingRuntimeConfigValidator(result: validation)
    let runner = GateableCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let proxy = try await recovery?(defaults, runner) ?? SystemProxyController(commandRunner: runner)
    let helper = ReadyTunnelHelperTransport()
    let service = StaticHelperService(status: helperStatus)
    let requester = StaticSystemExtensionRequester(snapshots: [
      SystemExtensionSnapshot(isEnabled: true, isAwaitingUserApproval: false, isUninstalling: false),
    ])
    let manager = RecordingTransparentProxyManager()
    let monitor = ManualNetworkEnvironmentMonitor()
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let model = AppModel(
      paths: paths, profileStore: store,
      coreController: CoreProcessController(
        launcher: launcher, validator: validator, readinessProbe: readiness,
        reaper: RecordingCoreProcessReaper(), portChecker: EmptyRuntimePortChecker()
      ),
      systemProxyController: proxy,
      helperClient: TunnelHelperClient(
        transport: helper, service: service, fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
        registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
      ),
      installLocationInspector: StubInstallLocationInspector(issue: nil),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: requester, transparentProxyManager: manager,
        launchServicesRegistrar: RecordingLaunchServicesRegistrar(),
        diagnosticsURL: paths.runtime.appendingPathComponent("diagnostics.json")
      ),
      loginItemService: login,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      tunRuntimeInspector: RecordingTunRuntimeInspector(snapshots: []),
      publicIPInfoClient: RecordingPublicIPInfoFetcher(infos: [Self.makePublicIPInfo(ip: "192.0.2.1", fetchedAt: Date())]),
      defaults: defaults, currentNetworkProvider: provider, networkEnvironmentMonitor: monitor,
      bundledCoreURLProvider: {
        if missingCore { throw AppError.missingBundledCore }
        return paths.appSupport.appendingPathComponent("fake-mihomo")
      },
      runtimeClient: { _ in client }
    )
    return LaunchFixture(
      model: model, launcher: launcher, validator: validator, runner: runner, helper: helper,
      service: service, requester: requester, manager: manager, monitor: monitor, disk: disk
    )
  }

  func testProcessLaunchWaitsForManifestRestoresSelectionAndStartsOnlyOnceWithoutScenes() async throws {
    for (login, silent) in [(false, false), (true, false), (true, true)] {
      let f = try await makeLaunchFixture(silent: silent, blockManifest: true)
      let disk = try XCTUnwrap(f.disk)
      await disk.waitUntilLoadStarts()
      let event = NSAppleEventDescriptor.appleEvent(
        withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
        targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
      )
      if login {
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: OSType(keyAEPropData))
      }
      f.model.handleProcessLaunch(event: event, warmupAllowed: true)
      f.model.handleProcessLaunch(event: event, warmupAllowed: true)
      XCTAssertTrue(f.model.needsTerminationCleanup)
      XCTAssertNil(f.model.lastError)
      XCTAssertEqual(f.launcher.launchCount, 0)
      f.model.settings.setAutoConnectOnLaunch(false)
      await disk.releaseLoad()
      await f.model.launchConnectionTask?.value
      await f.launch(event: event)
      XCTAssertEqual(f.model.runtimeOwner, .user, f.model.lastError ?? "")
      XCTAssertTrue(f.model.systemProxyEnabled)
      XCTAssertEqual(f.runner.commands.filter { $0.contains("-setwebproxy ") }.count, 1)
      XCTAssertEqual(f.launcher.launchCount, 1)
      XCTAssertEqual(f.model.previewSelections["Proxy"], "DIRECT")
      let content = try XCTUnwrap(f.validator.validatedConfigContent)
      let yaml = try XCTUnwrap(Yams.load(yaml: content) as? [String: Any])
      let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
      XCTAssertEqual(groups.first?["default-selected"] as? String, "DIRECT")
      XCTAssertFalse(f.model.previewRuntimeActive)
      f.model.stop()
      await waitUntil { f.model.previewRuntimeActive }
      await f.launch()
      XCTAssertFalse(f.model.systemProxyEnabled)
      XCTAssertEqual(f.model.runtimeOwner, .preview)
      XCTAssertEqual(f.launcher.launchCount, 2)
      await f.model.prepareForTermination()
    }
  }

  func testProcessLaunchWaitsForEnabledHelperAndNeverRegistersIt() async throws {
    let f = try await makeLaunchFixture(mode: .tun, silent: true)
    await f.helper.holdNextStatus()
    f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
    await waitUntil { f.model.tunHelperPreparationState == .checking }
    f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
    f.model.warmTunHelperRegistrationOnLaunch()
    let before = await f.helper.startCount()
    XCTAssertEqual(before, 0)
    await f.helper.releaseStatus()
    await f.model.launchConnectionTask?.value
    let starts = await f.helper.startCount()
    XCTAssertEqual(starts, 1)
    XCTAssertEqual(f.launcher.launchCount, 0)
    XCTAssertEqual(f.model.runtimeOwner, .tunnel, f.model.lastError ?? "")
    XCTAssertEqual(f.service.registerCount + f.service.openSettingsCount, 0)
    XCTAssertTrue(f.runner.commands.contains { $0.contains("-setdnsservers ") })
    XCTAssertFalse(f.runner.commands.contains { $0.contains("-setwebproxy ") })
    await f.model.prepareForTermination()
  }

  func testProcessLaunchDoesNotInstallOrPromptForUnavailableHelper() async throws {
    for status: SMAppService.Status in [.notRegistered, .requiresApproval, .notFound] {
      let f = try await makeLaunchFixture(mode: .tun, silent: true, helperStatus: status)
      await f.launch()
      f.model.evaluateInitialTunHelperPromptOnLaunch()
      XCTAssertNil(f.model.initialTunHelperPrompt)
      XCTAssertNotNil(f.model.launchConnectionFailure)
      XCTAssertEqual(f.model.proxyRoutingMode, .tun)
      XCTAssertEqual(f.model.runtimeOwner, .stopped)
      let starts = await f.helper.startCount()
      XCTAssertEqual(starts + f.launcher.launchCount, 0)
      XCTAssertEqual(f.service.registerCount + f.service.openSettingsCount, 0)
      XCTAssertTrue(f.runner.commands.isEmpty)
      await f.model.prepareForTermination()
    }
  }

  func testProcessLaunchUsesOnlyAnApprovedConfiguredNEProxy() async throws {
    for status: NetworkExtensionTunnelStatus in [.disconnected, .notConfigured, .invalid] {
      let f = try await makeLaunchFixture(mode: .neProxy)
      f.manager.currentStatus = status
      await f.launch()
      XCTAssertTrue(f.requester.activatedIdentifiers.isEmpty)
      XCTAssertTrue(f.manager.legacyCleanupIdentifiers.isEmpty)
      XCTAssertEqual(f.model.proxyRoutingMode, .neProxy)
      XCTAssertFalse(f.model.systemProxyEnabled)
      if status == .disconnected {
        XCTAssertEqual(f.model.runtimeOwner, .networkExtension, f.model.lastError ?? "")
        XCTAssertEqual(f.launcher.launchCount, 1)
        XCTAssertEqual(f.manager.setupPermissions, [false])
      } else {
        XCTAssertNotNil(f.model.launchConnectionFailure)
        XCTAssertEqual(f.launcher.launchCount, 0)
        XCTAssertTrue(f.manager.startConfigurations.isEmpty)
        XCTAssertTrue(f.runner.commands.isEmpty)
      }
      await f.model.prepareForTermination()
    }
    let f = try await makeLaunchFixture(mode: .neProxy)
    f.requester.snapshots = [.init(isEnabled: false, isAwaitingUserApproval: true, isUninstalling: false)]
    await f.launch()
    XCTAssertTrue(f.requester.activatedIdentifiers.isEmpty)
    XCTAssertTrue(f.manager.startConfigurations.isEmpty)
    XCTAssertEqual(f.launcher.launchCount, 0)
    XCTAssertNotNil(f.model.launchConnectionFailure)
    await f.model.prepareForTermination()
  }

  func testProcessLaunchFailuresDoNotRetryOrEnableProxy() async throws {
    let fixtures = try await [
      makeLaunchFixture(hasProfile: false),
      makeLaunchFixture(missingCore: true),
      makeLaunchFixture(validation: .failure(AppError.configValidationFailed("invalid rule"))),
      makeLaunchFixture(readiness: FailingCoreReadinessProbe(message: "controller unavailable")),
    ]
    for (index, f) in fixtures.enumerated() {
      await f.launch()
      let error = try XCTUnwrap(f.model.lastError)
      f.model.acknowledgeErrorAlert()
      f.model.dismissAppNotice()
      await f.launch()
      XCTAssertEqual(MenuBarRuntimePresentation(appModel: f.model).detail, error)
      XCTAssertEqual(f.model.runtimeOwner, .stopped)
      XCTAssertFalse(f.model.systemProxyEnabled)
      XCTAssertEqual(f.launcher.launchCount, index == 3 ? 1 : 0)
      XCTAssertEqual(f.validator.didValidate, index >= 2)
      if index == 2 { XCTAssertNotNil(f.model.activeStartValidationFailure) }
      XCTAssertFalse(f.runner.commands.contains { $0.contains("-setwebproxy ") })
      await f.model.prepareForTermination()
    }
  }

  func testProcessLaunchYieldsToUserAndColdStopCommands() async throws {
    for action in ["stop", "url", "shortcut", "mode", "quit"] {
      let f = try await makeLaunchFixture(blockManifest: true)
      let disk = try XCTUnwrap(f.disk)
      await disk.waitUntilLoadStarts()
      f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
      let task = try XCTUnwrap(f.model.launchConnectionTask)
      switch action {
      case "stop": f.model.stop()
      case "url": try f.model.handleIncomingURL(XCTUnwrap(URL(string: "clashmax://stop")))
      case "shortcut": _ = try await ClashMaxIntentExecutor(controller: f.model).stop()
      case "mode": f.model.requestProxyRoutingMode(.neProxy)
      default: await f.model.prepareForTermination()
      }
      await disk.releaseLoad()
      await task.value
      await f.launch()
      if action == "mode" { await waitUntil { f.model.proxyRoutingMode == .neProxy } }
      XCTAssertEqual(f.launcher.launchCount, 0, action)
      XCTAssertEqual(f.model.runtimeOwner, .stopped)
      XCTAssertTrue(f.runner.commands.isEmpty)
      XCTAssertNil(f.model.launchConnectionFailure)
      await f.model.prepareForTermination()
    }

    let early = try await makeLaunchFixture()
    _ = try await ClashMaxIntentExecutor(controller: early.model).stop()
    await early.launch()
    XCTAssertEqual(early.launcher.launchCount, 0)
    XCTAssertTrue(early.runner.commands.isEmpty)
    await early.model.prepareForTermination()
  }

  func testProcessLaunchDisabledKeepsPreviewAndTestHostDoesNotWarmUp() async throws {
    let host = try await makeLaunchFixture()
    host.model.handleProcessLaunch(event: nil)
    await host.model.profileStore.waitForManifestLoad()
    XCTAssertNil(host.model.launchConnectionTask)
    XCTAssertEqual(host.launcher.launchCount, 0)
    XCTAssertTrue(host.runner.commands.isEmpty)
    let f = try await makeLaunchFixture(enabled: false)
    f.model.settings.setAutoConnectOnLaunch(true)
    await f.launch()
    await waitUntil { f.model.previewRuntimeActive }
    XCTAssertEqual(f.launcher.launchCount, 1)
    XCTAssertEqual(f.model.runtimeOwner, .preview)
    XCTAssertFalse(f.model.isRunning)
    XCTAssertTrue(f.runner.commands.isEmpty)
    await f.model.prepareForTermination()
  }

  func testProcessLaunchPolicyOwnsModeAndStartIncludingExplicitNoStart() async throws {
    let provider = MutableCurrentNetworkProvider(ssid: "work")
    let rule = NetworkPolicyRule(name: "Office", ssid: "Work", proxyRoutingMode: .neProxy, autoStartRuntime: true)
    let f = try await makeLaunchFixture(provider: provider)
    f.model.networkPolicySettings = NetworkPolicySettings(rules: [rule])
    f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
    f.monitor.emit(NetworkEnvironmentEvent(reason: "path", ssid: "work", pathStatus: "satisfied", isExpensive: false, isConstrained: false))
    await f.model.launchConnectionTask?.value
    f.model.handleNetworkEnvironmentMayHaveChanged(reason: "activation")
    try await Task.sleep(for: .milliseconds(850))
    XCTAssertEqual(f.model.runtimeOwner, .networkExtension)
    XCTAssertEqual(f.model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertEqual(f.model.proxyRoutingMode, .neProxy)
    XCTAssertEqual(f.launcher.launchCount, 1)
    XCTAssertEqual(f.manager.startConfigurations.count, 1)
    XCTAssertFalse(f.runner.commands.contains { $0.contains("-setwebproxy ") })
    let snapshot = try XCTUnwrap(f.model.networkPolicy.networkPolicyRestoreSnapshot)
    XCTAssertEqual(snapshot.proxyRoutingMode, .systemProxy)
    XCTAssertFalse(snapshot.runtimeWasRunning)
    XCTAssertTrue(snapshot.policyStartedRuntime)
    provider.ssid = "home"
    f.model.handleNetworkEnvironmentMayHaveChanged(reason: "ssid")
    await waitUntil { f.model.networkPolicy.networkPolicyRestoreSnapshot == nil && f.model.previewRuntimeActive }
    XCTAssertEqual(f.model.proxyRoutingMode, .systemProxy)
    XCTAssertEqual(f.model.runtimeOwner, .preview)
    XCTAssertEqual(f.manager.stopIdentifiers.count, 1)
    XCTAssertFalse(f.model.systemProxyEnabled)
    await f.model.prepareForTermination()
    provider.ssid = "work"

    let disabled = try await makeLaunchFixture(provider: provider)
    let noStart = NetworkPolicyRule(name: "Office", ssid: "Work", proxyRoutingMode: .tun, autoStartRuntime: false)
    disabled.model.networkPolicySettings = NetworkPolicySettings(rules: [noStart], unmatchedBehavior: .keepCurrent)
    await disabled.launch()
    XCTAssertEqual(disabled.model.lastAppliedNetworkPolicyID, noStart.id)
    XCTAssertEqual(disabled.model.proxyRoutingMode, .tun)
    XCTAssertNil(disabled.model.networkPolicy.networkPolicyRestoreSnapshot)
    XCTAssertEqual(disabled.launcher.launchCount, 0)
    let starts = await disabled.helper.startCount()
    XCTAssertEqual(starts, 0)
    XCTAssertTrue(disabled.runner.commands.isEmpty)
    await disabled.model.prepareForTermination()
  }

  func testProcessLaunchFallsBackToGlobalWhenNoAutomaticMatchIsAvailable() async throws {
    let rule = NetworkPolicyRule(name: "Office", ssid: "work", proxyRoutingMode: .tun)
    let providers = [
      StaticCurrentNetworkProvider(ssid: "home"),
      StaticCurrentNetworkProvider(ssid: nil),
      StaticCurrentNetworkProvider(unavailable: .locationAuthorizationDenied),
      StaticCurrentNetworkProvider(ssid: "work"),
    ]
    for provider in providers {
      let f = try await makeLaunchFixture(provider: provider)
      f.model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: provider.network.ssid != "work")
      await f.launch()
      XCTAssertEqual(f.model.runtimeOwner, .user)
      XCTAssertEqual(f.model.proxyRoutingMode, .systemProxy)
      XCTAssertEqual(f.launcher.launchCount, 1)
      XCTAssertNil(f.model.networkPolicy.networkPolicyRestoreSnapshot)
      XCTAssertNil(f.model.lastAppliedNetworkPolicyID)
      await f.model.prepareForTermination()
    }
  }

  func testProcessLaunchPolicyFailureCannotApplySystemProxyOrRetryOnActivation() async throws {
    let f = try await makeLaunchFixture(
      readiness: FailingCoreReadinessProbe(message: "controller unavailable"),
      provider: StaticCurrentNetworkProvider(ssid: "work")
    )
    let rule = NetworkPolicyRule(name: "Office", ssid: "work", autoStartRuntime: true)
    f.model.networkPolicySettings = NetworkPolicySettings(rules: [rule])
    await f.launch()
    f.model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    f.model.handleNetworkEnvironmentMayHaveChanged(reason: "activation")
    try await Task.sleep(for: .milliseconds(850))
    XCTAssertEqual(f.launcher.launchCount, 1)
    XCTAssertFalse(f.model.systemProxyEnabled)
    XCTAssertTrue(f.runner.commands.isEmpty)
    XCTAssertNil(f.model.lastAppliedNetworkPolicyID)
    XCTAssertNotNil(f.model.launchConnectionFailure)
    await f.model.prepareForTermination()
  }

  func testProcessLaunchWaitsForStaleProxyAndDNSBeforeApplyingNewSettings() async throws {
    let f = try await makeLaunchFixture { defaults, runner in
      let proxy = SystemProxyController(commandRunner: runner, snapshotDefaults: defaults)
      try await proxy.apply(host: "127.0.0.1", port: 7891)
      try await proxy.applyDNS(servers: ["192.0.2.53"])
      defaults.set(true, forKey: SystemProxyCoordinator.managedDefaultsKey)
      runner.arm()
      return proxy
    }
    f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
    await waitUntil { f.runner.gateReached }
    XCTAssertEqual(f.launcher.launchCount, 0)
    XCTAssertFalse(f.validator.didValidate)
    f.runner.release()
    await f.model.launchConnectionTask?.value
    let commands = f.runner.commands
    let dns = try XCTUnwrap(commands.lastIndex { $0.contains("-setdnsservers Wi-Fi Empty") })
    let start = try XCTUnwrap(commands.lastIndex { $0.contains("-setwebproxy Wi-Fi 127.0.0.1 7890") })
    XCTAssertLessThan(dns, start)
    XCTAssertTrue(f.model.systemProxyEnabled)
    XCTAssertEqual(f.launcher.launchCount, 1)
    await f.model.prepareForTermination()
  }

  func testProcessLaunchRecoveryFailureStopsBeforeStarting() async throws {
    for dns in [true, false] {
      let runner = FailableCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
      let f = try await makeLaunchFixture { defaults, _ in
        let proxy = SystemProxyController(commandRunner: runner, snapshotDefaults: defaults)
        if dns {
          try await proxy.applyDNS(servers: ["192.0.2.53"])
        } else {
          defaults.set(true, forKey: SystemProxyCoordinator.managedDefaultsKey)
        }
        runner.startFailing()
        return proxy
      }
      await f.launch()
      let error = try XCTUnwrap(f.model.launchConnectionFailure)
      XCTAssertTrue(error.contains(dns ? "DNS" : "System Proxy"))
      XCTAssertEqual(error, f.model.lastError)
      XCTAssertFalse(f.validator.didValidate)
      XCTAssertEqual(f.launcher.launchCount, 0)
      f.model.stopNetworkEnvironmentMonitoring()
    }
  }

  func testProcessLaunchDoesNotRepairAnUnreachableHelperOrResumeAfterStop() async throws {
    let failed = try await makeLaunchFixture(mode: .tun)
    await failed.helper.failStatus("Helper unavailable")
    await failed.launch()
    XCTAssertEqual(failed.model.launchConnectionFailure, "Helper unavailable")
    XCTAssertEqual(failed.service.registerCount + failed.service.unregisterCount + failed.service.openSettingsCount, 0)
    XCTAssertEqual(failed.model.runtimeOwner, .stopped)
    let starts = await failed.helper.startCount()
    XCTAssertEqual(starts, 0)
    await failed.model.prepareForTermination()

    let f = try await makeLaunchFixture(mode: .tun)
    await f.helper.holdNextStatus()
    f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
    let task = try XCTUnwrap(f.model.launchConnectionTask)
    await waitUntil { f.model.tunHelperPreparationState == .checking }
    f.model.stop()
    await f.helper.releaseStatus()
    await task.value
    let stoppedStarts = await f.helper.startCount()
    XCTAssertEqual(stoppedStarts, 0)
    XCTAssertFalse(f.model.isRunning)
    XCTAssertTrue(f.runner.commands.isEmpty)
    await f.model.prepareForTermination()
  }

  func testProcessLaunchYieldsToManualStartAndRestartDuringManifestLoad() async throws {
    for restart in [false, true] {
      let f = try await makeLaunchFixture(blockManifest: true)
      let disk = try XCTUnwrap(f.disk)
      await disk.waitUntilLoadStarts()
      f.model.handleProcessLaunch(event: nil, warmupAllowed: true)
      let task = try XCTUnwrap(f.model.launchConnectionTask)
      if restart { f.model.restart() } else { f.model.start() }
      await disk.releaseLoad()
      await task.value
      await waitUntil { f.model.systemProxyEnabled && !f.model.startInFlight }
      XCTAssertTrue(task.isCancelled)
      XCTAssertEqual(f.model.runtimeOwner, .user)
      XCTAssertEqual(f.launcher.launchCount, 1)
      XCTAssertNil(f.model.lastError)
      await f.model.prepareForTermination()
    }
  }

  func testProcessLaunchRespectsAlreadyQueuedExplicitStart() async throws {
    let f = try await makeLaunchFixture()
    await f.model.waitForLaunchInitialization()
    f.model.start()
    XCTAssertFalse(f.model.startInFlight)
    await f.launch()
    await waitUntil { f.model.systemProxyEnabled && !f.model.startInFlight }
    XCTAssertEqual(f.model.runtimeOwner, .user)
    XCTAssertEqual(f.launcher.launchCount, 1)
    XCTAssertEqual(f.runner.commands.filter { $0.contains("-setwebproxy ") }.count, 1)
    await f.model.prepareForTermination()
  }

  func testLaunchAtLoginRequiresApprovalReportsToggleOffWithApprovalMessage() async throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: FakeLoginItemService(status: .requiresApproval),
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertFalse(model.launchSettings.launchAtLogin)
    XCTAssertEqual(
      model.launchSettings.statusMessage,
      String(localized: "Approve ClashMax in System Settings > General > Login Items & Extensions.")
    )
  }

  func testUpdateLaunchAtLoginPersistsDesiredIntent() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    await model.updateLaunchAtLogin(true)
    XCTAssertTrue(defaults.bool(forKey: AppModel.launchAtLoginDesiredDefaultsKey))

    await model.updateLaunchAtLogin(false)
    XCTAssertFalse(defaults.bool(forKey: AppModel.launchAtLoginDesiredDefaultsKey))
  }

  func testRepairLaunchAtLoginReregistersWhenDesiredAndNotRegistered() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: AppModel.launchAtLoginDesiredDefaultsKey)
    let service = FakeLoginItemService(status: .notRegistered)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: service,
      defaults: defaults
    )

    model.repairLaunchAtLoginRegistrationOnLaunch()

    XCTAssertEqual(service.registerCount, 1)
    XCTAssertTrue(model.launchSettings.launchAtLogin)
  }

  func testRepairLaunchAtLoginSkipsWhenNotDesiredEnabledOrAwaitingApproval() async throws {
    let paths = try Self.makeRuntimePaths()

    // Not desired: never registers.
    let notDesired = FakeLoginItemService(status: .notRegistered)
    let notDesiredModel = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: notDesired,
      defaults: Self.makeIsolatedDefaults()
    )
    notDesiredModel.repairLaunchAtLoginRegistrationOnLaunch()
    XCTAssertEqual(notDesired.registerCount, 0)

    // Already enabled: nothing to repair.
    let enabledDefaults = try Self.makeIsolatedDefaults()
    enabledDefaults.set(true, forKey: AppModel.launchAtLoginDesiredDefaultsKey)
    let enabled = FakeLoginItemService(status: .enabled)
    let enabledModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: enabled,
      defaults: enabledDefaults
    )
    enabledModel.repairLaunchAtLoginRegistrationOnLaunch()
    XCTAssertEqual(enabled.registerCount, 0)

    // Awaiting approval: the user must act in System Settings; re-registering cannot
    // force it back on and would only churn the BTM record.
    let approvalDefaults = try Self.makeIsolatedDefaults()
    approvalDefaults.set(true, forKey: AppModel.launchAtLoginDesiredDefaultsKey)
    let awaitingApproval = FakeLoginItemService(status: .requiresApproval)
    let approvalModel = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: awaitingApproval,
      defaults: approvalDefaults
    )
    approvalModel.repairLaunchAtLoginRegistrationOnLaunch()
    XCTAssertEqual(awaitingApproval.registerCount, 0)
  }

  func testRepairLaunchAtLoginRunsOncePerProcess() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: AppModel.launchAtLoginDesiredDefaultsKey)
    let service = FakeLoginItemService(status: .notRegistered, registerKeepsStatus: true)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: service,
      defaults: defaults
    )

    model.repairLaunchAtLoginRegistrationOnLaunch()
    model.repairLaunchAtLoginRegistrationOnLaunch()

    XCTAssertEqual(service.registerCount, 1)
  }

  func testLaunchAtLoginToggleReportsRegistrationErrors() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = FakeLoginItemService(
      status: .notRegistered,
      registerError: NSError(
        domain: "ClashMaxTests.LoginItem",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "registration denied"]
      )
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      loginItemService: service,
      defaults: Self.makeIsolatedDefaults()
    )

    model.setLaunchAtLogin(true)

    for _ in 0..<50 where model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(service.registerCount, 1)
    XCTAssertEqual(model.lastError, "registration denied")
    XCTAssertFalse(model.launchSettings.launchAtLogin)
  }

  func testSystemProxySettingsNormalizeUnspecifiedHostBeforeApplyingProxy() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )
    var settings = SystemProxySettings.default
    settings.proxyHost = "0.0.0.0"
    settings.useDefaultBypass = false
    settings.customBypassDomains = ["localhost", "*.corp"]
    settings.guardEnabled = true
    settings.guardIntervalSeconds = 5

    XCTAssertEqual(settings.normalizedProxyHost, "127.0.0.1")
    XCTAssertTrue(model.updateSystemProxySettings(settings))
    model.setSystemProxyEnabled(true)

    await waitUntil { model.systemProxyEnabled && controller.guardState == .active }

    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(controller.guardState, .active)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 7890"))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setproxybypassdomains Wi-Fi localhost *.corp"))

    model.setSystemProxyEnabled(false)

    await waitUntil { !model.systemProxyEnabled && controller.guardState == .idle }

    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertEqual(controller.guardState, .idle)
  }

  func testApplyingCurrentNetworkPolicyUsesSavedRuleOnly() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "corpnet")
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule])

    model.applyMatchingNetworkPolicyForCurrentNetwork()

    for _ in 0..<40 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.currentNetworkSSID, "corpnet")
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(model.networkPolicyStatusMessage, "Applied Office Wi-Fi for corpnet.")
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 7890"))
  }

  /// Roadmap B3: the Shortcuts action awaits the same apply path and gets its outcome back, so a
  /// successful apply is known to be done — no polling — and its message is the status line's.
  func testAwaitedNetworkPolicyApplyReturnsTheAppliedOutcome() async throws {
    let paths = try Self.makeRuntimePaths()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "corpnet")
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule])

    let outcome = await model.applyMatchingNetworkPolicyForCurrentNetworkAndWait()

    XCTAssertEqual(outcome, .applied(String(format: String(localized: "Applied %@ for %@."), "Office Wi-Fi", "corpnet")))
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
  }

  func testAwaitedNetworkPolicyApplyReportsNoMatchAndPermissionGapsDistinctly() async throws {
    let paths = try Self.makeRuntimePaths()
    let unmatched = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "cafe")
    )
    unmatched.networkPolicySettings = NetworkPolicySettings(rules: [
      NetworkPolicyRule(name: "Office", ssid: "CorpNet", proxyRoutingMode: .systemProxy, enableSystemProxy: true),
    ])

    let noMatch = await unmatched.applyMatchingNetworkPolicyForCurrentNetworkAndWait()

    XCTAssertEqual(noMatch, .nothingToApply(String(format: String(localized: "No saved policy matches %@."), "cafe")))

    let blockedPaths = try Self.makeRuntimePaths()
    let blocked = try AppModel(
      paths: blockedPaths,
      profileStore: ProfileStore(paths: blockedPaths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(unavailable: .locationAuthorizationNotDetermined)
    )

    let gap = await blocked.applyMatchingNetworkPolicyForCurrentNetworkAndWait()

    XCTAssertEqual(gap, .failed(NetworkPolicyStatusPresenter.unavailableMessage(.locationAuthorizationNotDetermined)))
  }

  /// The surface a Shortcuts action reads before it acts: a fresh model is stopped, says why it
  /// cannot start, and refuses a node selection outright instead of storing it offline.
  func testIntentSurfaceOfAStoppedModelWithoutAProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertEqual(model.intentLifecyclePhase, .stopped)
    XCTAssertEqual(model.intentStartBlocker, String(localized: "No active profile selected."))
    XCTAssertEqual(model.intentProxyGroups, [])
    do {
      try await model.selectProxyForIntent(groupName: "Proxy", nodeName: "Tokyo")
      XCTFail("Selecting a node on a stopped core must fail.")
    } catch let error as ClashMaxIntentError {
      XCTAssertEqual(error.message, String(localized: "ClashMax is not running. Start it before selecting a node."))
    }
    do {
      _ = try await ClashMaxIntentExecutor(controller: model).start()
      XCTFail("Starting without an active profile must fail.")
    } catch let error as ClashMaxIntentError {
      XCTAssertEqual(error.message, String(localized: "No active profile selected."))
    }
    XCTAssertEqual(model.intentLifecyclePhase, .stopped)
  }

  /// Roadmap A5 end to end: the bundle a real model collects — subscription URL from the store,
  /// node password from the stored profile, header token from the provider options, SSIDs from the
  /// network state — carries none of them in the bytes it would write.
  func testDiagnosticBundleFromALiveModelCarriesNoPlantedSecret() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let token = "SUBTOKENabcdef123456"
    let subscriptionURL = try XCTUnwrap(URL(string: "https://sub.airport-example.net/api/v1/client/subscribe?token=\(token)"))
    let nodePassword = "node-pass-Q9w8E7r6"
    let headerSecret = "header-secret-9a8b7c"
    let recorder = URLProtocolRecorder(
      responseBody: """
      proxies:
        - {name: JP-01, type: ss, server: jp.node-example.com, port: 8388, cipher: aes-128-gcm, password: \(nodePassword)}
      proxy-groups:
        - {name: Proxy, type: select, proxies: [JP-01]}
      rules:
        - MATCH,Proxy
      """,
      responseHeaders: ["Content-Type": "text/yaml"]
    )
    let profile = try await store.addSubscription(
      name: "Airport",
      url: subscriptionURL,
      session: URLSession(configuration: recorder.configuration)
    )
    try await store.updateSubscriptionProviderOptions(
      profile,
      options: SubscriptionProviderOptions(requestHeaders: [SubscriptionRequestHeader(name: "X-Token", value: headerSecret)])
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "Marvin Home-5G")
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [
      NetworkPolicyRule(name: "Office", ssid: "CorpNet-Guest", proxyRoutingMode: .systemProxy, enableSystemProxy: true),
    ])
    model.refreshCurrentNetworkPolicyState()
    model.lastError = "fetch \(subscriptionURL.absoluteString) failed; node password \(nodePassword); X-Token \(headerSecret)"

    let bundle = await model.makeDiagnosticBundle()

    var secrets = [token, subscriptionURL.absoluteString, "sub.airport-example.net", nodePassword, headerSecret, "Marvin Home-5G", "CorpNet-Guest"]
    let controllerSecret = model.currentRuntimeOverrides.secret
    if controllerSecret.count >= DiagnosticBundleRedactor.minimumLiteralLength {
      secrets.append(controllerSecret)
    }
    for secret in secrets {
      XCTAssertNil(bundle.data.range(of: Data(secret.utf8)), "leaked: \(secret)")
    }
    XCTAssertTrue(bundle.contents.text.contains("Source: generated from the active profile Airport"))
    XCTAssertTrue(bundle.contents.text.contains("jp.node-example.com"))
  }

  /// Roadmap C1/C3 end to end: an added subscription that opens a listener to the network is
  /// audited and stored, the listener is not started until allowed, and allowing it goes through the
  /// provider-options path and shows up in the next report.
  func testSubscriptionAuditStoresTheReportAndGatesExposedListenersUntilAllowed() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let recorder = URLProtocolRecorder(
      responseBody: """
      listeners:
        - {name: lan-mixed, type: mixed, port: 7999}
      proxies:
        - {name: JP, type: ss, server: jp.example.com, port: 8388, cipher: aes-128-gcm, password: node-pass}
      proxy-groups:
        - {name: Proxy, type: select, proxies: [JP, DIRECT]}
      rules:
        - MATCH,Proxy
      """,
      responseHeaders: ["Content-Type": "text/yaml"]
    )
    let profile = try await store.addSubscription(
      name: "Airport",
      url: XCTUnwrap(URL(string: "https://sub.example.com/sub")),
      session: URLSession(configuration: recorder.configuration)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched") }
    )

    let audited = await model.auditProfile(profile.id, trigger: .imported)
    let report = try XCTUnwrap(audited)

    XCTAssertEqual(report.exposedListeners.map(\.name), ["lan-mixed"])
    XCTAssertTrue(report.needsListenerDecision)
    XCTAssertEqual(report.items.first { $0.key == "listeners" }?.disposition, .overridden)
    XCTAssertEqual(store.profiles.first?.subscriptionDiagnostics.latestAudit, report)
    XCTAssertEqual(model.profilesNeedingAuditReview.map(\.id), [profile.id])

    let allowed = await model.setInheritedListenerPolicy(.allowExposed, for: profile.id)

    XCTAssertTrue(allowed)
    let stored = try XCTUnwrap(store.profiles.first)
    XCTAssertEqual(stored.subscriptionProviderOptions.exposedListenerPolicy, .allowExposed)
    XCTAssertEqual(stored.subscriptionDiagnostics.latestAudit?.items.first { $0.key == "listeners" }?.disposition, .passedThrough)
    XCTAssertEqual(stored.subscriptionDiagnostics.latestAudit?.acknowledged, true)
    XCTAssertTrue(model.profilesNeedingAuditReview.isEmpty)

    // Every update is audited again, never as a sheet.
    let updated = await model.updateSubscription(stored, session: URLSession(configuration: recorder.configuration))

    XCTAssertTrue(updated)
    XCTAssertEqual(store.profiles.first?.subscriptionDiagnostics.latestAudit?.trigger, .updated)
    XCTAssertNil(model.subscriptionAuditPresentation)
  }

  func testNetworkPolicyRuleAutoStartDefaultsOffForLegacyDecoding() throws {
    let decoded = try JSONDecoder().decode(NetworkPolicyRule.self, from: Data("""
    {
      "id": "\(UUID().uuidString)",
      "name": "Office",
      "ssid": "CorpNet",
      "proxyRoutingMode": "systemProxy",
      "enableSystemProxy": true
    }
    """.utf8))
    let settings = try JSONDecoder().decode(NetworkPolicySettings.self, from: Data("""
    {
      "rules": []
    }
    """.utf8))

    XCTAssertFalse(decoded.autoStartRuntime)
    XCTAssertTrue(settings.autoApplyEnabled)
    XCTAssertEqual(settings.unmatchedBehavior, .keepCurrent)
    XCTAssertEqual(NetworkPolicySettings.default.unmatchedBehavior, .restorePreviousState)
  }

  func testNetworkPolicyRestoresPreviousStateAfterLeavingMatchedSSID() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: provider
    )
    model.setProxyRoutingMode(.neProxy)
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)

    provider.ssid = "home"
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where model.systemProxyEnabled || model.proxyRoutingMode != .neProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertTrue(model.networkPolicyStatusMessage?.localizedCaseInsensitiveContains("corpnet") == true)
  }

  /// Issue #26: losing the SSID because macOS withheld it is not the same as leaving the network.
  /// Restoring on a permission gap silently undoes the routing the matched policy set up.
  func testNetworkPolicyKeepsAppliedStateWhenSSIDIsHiddenByLocationAuthorization() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: provider
    )
    model.setProxyRoutingMode(.neProxy)
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertTrue(model.systemProxyEnabled)

    provider.network = .unavailable(.locationAuthorizationDenied)
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    // The apply is debounced by 650ms, so the window has to outlast it.
    for _ in 0..<200 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
      if model.currentNetwork.unavailableReason == .locationAuthorizationDenied { break }
    }

    XCTAssertEqual(model.currentNetwork.unavailableReason, .locationAuthorizationDenied)
    XCTAssertTrue(model.currentNetwork.isBlockedByLocationAuthorization)
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id, "policy must survive a permission gap")
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(
      model.networkPolicyStatusMessage,
      NetworkPolicyStatusPresenter.unavailableMessage(.locationAuthorizationDenied)
    )
  }

  /// The bug as reported: connected to Wi-Fi, but Settings only ever said "No Wi-Fi SSID detected."
  func testRefreshReportsLocationAuthorizationInsteadOfBareNoSSIDMessage() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(unavailable: .locationAuthorizationNotDetermined)
    )

    model.refreshCurrentNetworkPolicyState()

    XCTAssertNil(model.currentNetworkSSID)
    XCTAssertEqual(model.currentNetwork.recoveryAction, .requestLocationAuthorization)
    // The dead-end message is what the reporter saw; anything naming the permission is the fix.
    XCTAssertNotEqual(
      model.networkPolicyStatusMessage,
      NetworkPolicyStatusPresenter.unavailableMessage(nil)
    )
    XCTAssertEqual(
      model.networkPolicyStatusMessage,
      NetworkPolicyStatusPresenter.unavailableMessage(.locationAuthorizationNotDetermined)
    )
    XCTAssertNotNil(NetworkPolicyStatusPresenter.recoveryActionTitle(for: model.currentNetwork))
  }

  /// Genuinely leaving Wi-Fi must still restore, i.e. the fix above did not disable the feature.
  func testNetworkPolicyStillRestoresWhenWiFiIsSimplyOff() async throws {
    let paths = try Self.makeRuntimePaths()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: provider
    )
    model.setProxyRoutingMode(.neProxy)
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)

    provider.network = .unavailable(.wiFiPoweredOff)
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where model.systemProxyEnabled || model.proxyRoutingMode != .neProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
  }

  @MainActor
  func testLeavingRunningSystemProxySerializesRestoreBeforeRuntimeRestart() async throws {
    // Regression for issue #19: leaving an enabled System Proxy must finish the
    // System Proxy restore (teardown) BEFORE the runtime transition starts or
    // restarts the core. A fire-and-forget restore lets the core come up while
    // macOS still points HTTP/HTTPS at a now-dead ClashMax port. This drives the
    // same `setProxyRoutingMode` serialization the System Proxy -> TUN switch
    // uses; it targets `.neProxy` because that path restarts the core directly
    // and is observable, whereas the TUN helper path opens System Settings.
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let runner = GateableCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: runner),
      defaults: Self.makeIsolatedDefaults()
    )

    // Bring the core up so leaving System Proxy will trigger a restart.
    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    for _ in 0..<500 where !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(model.isRunning)

    // Enable System Proxy (commands pass straight through while un-armed).
    model.setSystemProxyEnabled(true)
    for _ in 0..<500 where !(model.systemProxyEnabled && model.proxyRoutingMode == .systemProxy) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)

    let launchesBeforeLeaving = launcher.launchCount

    // Stall the restore mid-flight, then leave System Proxy for .neProxy.
    runner.arm()
    model.setProxyRoutingMode(.neProxy)
    for _ in 0..<500 where !runner.gateReached {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(runner.gateReached, "restore should have started and suspended")

    // While restore is in flight the transition must not have proceeded: the mode
    // is unchanged, System Proxy is still marked enabled, and the core has not
    // been restarted.
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(launcher.launchCount, launchesBeforeLeaving, "core must not restart until restore completes")

    // Let the restore finish; only now may the transition and core restart run.
    runner.release()
    for _ in 0..<500 where !(model.proxyRoutingMode == .neProxy && !model.systemProxyEnabled) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)

    for _ in 0..<6_000 where launcher.launchCount <= launchesBeforeLeaving {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertGreaterThan(
      launcher.launchCount,
      launchesBeforeLeaving,
      "core should restart once the System Proxy restore has completed"
    )
  }

  @MainActor
  func testLeavingSystemProxyAbortsTransitionWhenRestoreFails() async throws {
    // Regression for issue #19: if the System Proxy restore FAILS while leaving an
    // enabled System Proxy, the app must NOT switch modes or start/restart the
    // runtime — that would bring TUN/core up while macOS still routes through a
    // now-dead ClashMax local port. The previous mode and System Proxy state must
    // be preserved and the failure surfaced. Uses `.neProxy` to drive the shared
    // transition path (the TUN helper path opens System Settings).
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let runner = FailableCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: runner),
      defaults: Self.makeIsolatedDefaults()
    )

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    for _ in 0..<500 where !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(model.isRunning)

    model.setSystemProxyEnabled(true)
    for _ in 0..<500 where !(model.systemProxyEnabled && model.proxyRoutingMode == .systemProxy) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)

    let launchesBeforeLeaving = launcher.launchCount

    // Make the restore fail, then attempt to leave System Proxy.
    runner.startFailing()
    model.setProxyRoutingMode(.neProxy)

    // Wait for whichever outcome lands: the regressed path flips the mode; the
    // fixed path surfaces a notice and stays in System Proxy.
    for _ in 0..<500 where model.proxyRoutingMode != .neProxy && model.appNotice == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    // A failed restore must leave mode + System Proxy untouched, not restart the
    // runtime, and surface the failure.
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertEqual(launcher.launchCount, launchesBeforeLeaving)
    XCTAssertNotNil(model.appNotice, "restore failure should surface an actionable notice")
    XCTAssertNotNil(model.lastError)

    // Confirm no deferred restart sneaks in afterwards.
    for _ in 0..<50 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertEqual(launcher.launchCount, launchesBeforeLeaving)
  }

  func testManualApplyCurrentRestoresPreviousStateWhenNoSSIDMatches() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: provider
    )
    model.setProxyRoutingMode(.neProxy)
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)

    provider.ssid = "home"
    model.applyMatchingNetworkPolicyForCurrentNetwork()
    for _ in 0..<120 where model.systemProxyEnabled || model.proxyRoutingMode != .neProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertTrue(model.networkPolicyStatusMessage?.localizedCaseInsensitiveContains("home") == true)
  }

  func testNetworkPolicyRestoreSnapshotSurvivesAutomaticRoutingRestart() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .neProxy,
      enableSystemProxy: false
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: provider,
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)
    model.start()
    for _ in 0..<500 where !model.isRunning || !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertTrue(model.isRunning, model.lastError ?? model.statusSummary)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<6_000 where model.runtimeOwner != .networkExtension || model.startInFlight || model.lastAppliedNetworkPolicyID != rule.id {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertGreaterThanOrEqual(launcher.launchCount, 2)

    provider.ssid = "home"
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<1_000 where model.lastAppliedNetworkPolicyID != nil || model.proxyRoutingMode != .systemProxy || !model.systemProxyEnabled || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
  }

  func testNetworkPolicyRestoresOriginalStateAfterMovingBetweenMatchedSSIDs() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let officeRule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let cafeRule = NetworkPolicyRule(
      name: "Cafe Wi-Fi",
      ssid: "CafeNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: provider
    )
    model.setProxyRoutingMode(.neProxy)
    model.networkPolicySettings = NetworkPolicySettings(rules: [officeRule, cafeRule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled || model.lastAppliedNetworkPolicyID != officeRule.id {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(model.lastAppliedNetworkPolicyID, officeRule.id)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)

    provider.ssid = "CafeNet"
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where model.lastAppliedNetworkPolicyID != cafeRule.id {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(model.lastAppliedNetworkPolicyID, cafeRule.id)
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)

    provider.ssid = "home"
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where model.lastAppliedNetworkPolicyID != nil || model.systemProxyEnabled || model.proxyRoutingMode != .neProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
  }

  func testManualRoutingChangePreventsNetworkPolicyRestore() async throws {
    let paths = try Self.makeRuntimePaths()
    let provider = MutableCurrentNetworkProvider(ssid: "corpnet")
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: provider
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)

    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    model.requestProxyRoutingMode(.neProxy)
    for _ in 0..<40 where model.proxyRoutingMode != .neProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    provider.ssid = "home"
    model.handleNetworkEnvironmentMayHaveChanged(reason: "path")
    try? await Task.sleep(nanoseconds: 800_000_000)

    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertFalse(model.systemProxyEnabled)
  }

  func testNetworkEnvironmentMonitorAppliesMatchingPolicyAfterDebounce() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let monitor = ManualNetworkEnvironmentMonitor()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: true
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults,
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "corpnet"),
      networkEnvironmentMonitor: monitor
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: true)
    model.startNetworkEnvironmentMonitoring()

    monitor.emit(NetworkEnvironmentEvent(reason: "path", ssid: "corpnet", pathStatus: "satisfied", isExpensive: false, isConstrained: false))

    for _ in 0..<120 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 7890"))
  }

  func testNetworkEnvironmentMonitorSkipsWhenAutoApplyIsDisabled() async throws {
    let paths = try Self.makeRuntimePaths()
    let monitor = ManualNetworkEnvironmentMonitor()
    let rule = NetworkPolicyRule(name: "Office Wi-Fi", ssid: "CorpNet", proxyRoutingMode: .systemProxy)
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      currentNetworkProvider: StaticCurrentNetworkProvider(ssid: "corpnet"),
      networkEnvironmentMonitor: monitor
    )
    model.networkPolicySettings = NetworkPolicySettings(rules: [rule], autoApplyEnabled: false)
    model.startNetworkEnvironmentMonitoring()

    monitor.emit(NetworkEnvironmentEvent(reason: "path", ssid: "corpnet", pathStatus: "satisfied", isExpensive: false, isConstrained: false))
    try? await Task.sleep(nanoseconds: 800_000_000)

    XCTAssertNil(model.lastAppliedNetworkPolicyID)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertEqual(model.networkPolicyStatusMessage, "Automatic network policy application is off.")
  }

  func testNetworkPolicyCanAutoStartRuntimeWhenRuleRequestsIt() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )
    await model.waitForProfilePreviewRefresh()
    let rule = NetworkPolicyRule(
      name: "Office Wi-Fi",
      ssid: "CorpNet",
      proxyRoutingMode: .systemProxy,
      enableSystemProxy: false,
      autoStartRuntime: true
    )

    model.applyNetworkPolicy(rule)
    await waitUntil { model.lastAppliedNetworkPolicyID == rule.id || model.lastError != nil }

    XCTAssertFalse(model.startInFlight)
    XCTAssertTrue(model.isRunning, model.lastError ?? model.statusSummary)
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertEqual(model.lastAppliedNetworkPolicyID, rule.id)
  }

  func testCommandURLTogglesSystemProxyWithoutSubscriptionImport() async throws {
    let paths = try Self.makeRuntimePaths()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: Self.makeIsolatedDefaults()
    )

    try model.handleIncomingURL(XCTUnwrap(URL(string: "clashmax://toggle-system-proxy")))

    for _ in 0..<40 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertNil(model.lastError)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 7890"))
  }

  func testSystemProxyRestoreIgnoresUnspecifiedRawProxyHosts() async throws {
    try await assertSystemProxyRestoreIgnoresUnspecifiedRawProxyHost("0.0.0.0", residualServer: "0.0.0.0")
    try await assertSystemProxyRestoreIgnoresUnspecifiedRawProxyHost("::", residualServer: "::")
  }

  func testSystemProxySettingsNormalizeUnspecifiedBindHostsToLoopback() {
    var ipv4 = SystemProxySettings.default
    ipv4.proxyHost = "0.0.0.0"
    XCTAssertEqual(ipv4.normalizedProxyHost, "127.0.0.1")

    var ipv6 = SystemProxySettings.default
    ipv6.proxyHost = "::"
    XCTAssertEqual(ipv6.normalizedProxyHost, "127.0.0.1")

    var bracketedIPv6 = SystemProxySettings.default
    bracketedIPv6.proxyHost = "[::]"
    XCTAssertEqual(bracketedIPv6.normalizedProxyHost, "127.0.0.1")

    var ipv4Mapped = SystemProxySettings.default
    ipv4Mapped.proxyHost = "::ffff:0.0.0.0"
    XCTAssertEqual(ipv4Mapped.normalizedProxyHost, "127.0.0.1")

    var bracketedIPv4Mapped = SystemProxySettings.default
    bracketedIPv4Mapped.proxyHost = "[::ffff:0.0.0.0]"
    XCTAssertEqual(bracketedIPv4Mapped.normalizedProxyHost, "127.0.0.1")

    var expandedIPv4Mapped = SystemProxySettings.default
    expandedIPv4Mapped.proxyHost = "0:0:0:0:0:ffff:0:0"
    XCTAssertEqual(expandedIPv4Mapped.normalizedProxyHost, "127.0.0.1")

    var custom = SystemProxySettings.default
    custom.proxyHost = "192.168.1.20"
    XCTAssertEqual(custom.normalizedProxyHost, "192.168.1.20")
  }

  func testSystemProxyGuardQueryWarningDoesNotBecomeGlobalError() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = GuardWarningCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )
    var settings = SystemProxySettings.default
    settings.guardEnabled = true
    settings.guardIntervalSeconds = 5

    XCTAssertTrue(model.updateSystemProxySettings(settings))
    model.setSystemProxyEnabled(true)

    for _ in 0..<100 {
      model.runtimeData.flushPendingLogs()
      if model.logs.contains(where: { $0.message.contains("could not read Wi-Fi proxy settings") }) {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    model.runtimeData.flushPendingLogs()

    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertNil(model.lastError)
    XCTAssertTrue(model.logs.contains { $0.level == "warn" && $0.message.contains("could not read Wi-Fi proxy settings") })
  }

  func testPublicIPRefreshSkipsDuplicateInFlightRequest() async throws {
    let paths = try Self.makeRuntimePaths()
    let info = Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: Date(timeIntervalSince1970: 1_000))
    let fetcher = RecordingPublicIPInfoFetcher(infos: [info], delayNanoseconds: 150_000_000)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      publicIPInfoClient: fetcher
    )
    model.tunnelCoreRunning = true

    model.refreshPublicIPInfo(force: true)
    model.refreshPublicIPInfo(force: true)
    try? await Task.sleep(nanoseconds: 20_000_000)

    let inFlightRequestCount = await fetcher.requestCount()
    XCTAssertEqual(inFlightRequestCount, 1)
    try await Self.waitForPublicIPInfo(model)
    XCTAssertEqual(model.publicIPInfoState.info, info)
  }

  func testPublicIPRefreshIntervalPreventsEarlyAutomaticRefresh() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstFetch = Date(timeIntervalSince1970: 1_000)
    let secondFetch = Date(timeIntervalSince1970: 1_300)
    let first = Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: firstFetch)
    let second = Self.makePublicIPInfo(ip: "198.51.100.9", fetchedAt: secondFetch)
    let fetcher = RecordingPublicIPInfoFetcher(infos: [first, second])
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      publicIPInfoClient: fetcher
    )
    model.tunnelCoreRunning = true

    model.refreshPublicIPInfo(force: true, now: firstFetch)
    try await Self.waitForPublicIPInfo(model)

    XCTAssertFalse(model.publicIPInfoNeedsRefresh(now: firstFetch.addingTimeInterval(299)))
    model.refreshPublicIPInfo(now: firstFetch.addingTimeInterval(299))
    let earlyRequestCount = await fetcher.requestCount()
    XCTAssertEqual(earlyRequestCount, 1)

    XCTAssertTrue(model.publicIPInfoNeedsRefresh(now: firstFetch.addingTimeInterval(300)))
    model.refreshPublicIPInfo(now: firstFetch.addingTimeInterval(300))
    try await Self.waitForPublicIPInfo(model, expectedIP: "198.51.100.9")
    let refreshedRequestCount = await fetcher.requestCount()
    XCTAssertEqual(refreshedRequestCount, 2)
    XCTAssertEqual(model.publicIPInfoState.info, second)
  }

  func testForcedPublicIPRefreshIgnoresFreshCache() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstFetch = Date(timeIntervalSince1970: 2_000)
    let first = Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: firstFetch)
    let second = Self.makePublicIPInfo(ip: "198.51.100.9", fetchedAt: firstFetch.addingTimeInterval(10))
    let fetcher = RecordingPublicIPInfoFetcher(infos: [first, second])
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      publicIPInfoClient: fetcher
    )
    model.tunnelCoreRunning = true

    model.refreshPublicIPInfo(force: true, now: firstFetch)
    try await Self.waitForPublicIPInfo(model)
    model.refreshPublicIPInfo(force: true, now: firstFetch.addingTimeInterval(10))
    try await Self.waitForPublicIPInfo(model, expectedIP: "198.51.100.9")

    let forcedRequestCount = await fetcher.requestCount()
    XCTAssertEqual(forcedRequestCount, 2)
    XCTAssertEqual(model.publicIPInfoState.info, second)
  }

  func testStoppingRuntimeCancelsAndClearsPublicIPState() async throws {
    let paths = try Self.makeRuntimePaths()
    let info = Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: Date(timeIntervalSince1970: 1_000))
    let fetcher = RecordingPublicIPInfoFetcher(infos: [info], delayNanoseconds: 800_000_000)
    let helperClient = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test-helper"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test-helper")
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helperClient,
      publicIPInfoClient: fetcher
    )
    model.tunnelCoreRunning = true

    model.refreshPublicIPInfo(force: true)
    try? await Task.sleep(nanoseconds: 20_000_000)
    model.stop()

    for _ in 0..<100 where model.publicIPInfoState != .idle {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let stoppedRequestCount = await fetcher.requestCount()
    XCTAssertEqual(stoppedRequestCount, 1)
    XCTAssertEqual(model.publicIPInfoState, .idle)
  }

  func testTerminationRestoresEnabledSystemProxy() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner, snapshotDefaults: defaults)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )

    model.setSystemProxyEnabled(true)

    for _ in 0..<100 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertTrue(model.needsTerminationCleanup)

    let didCleanUp = await model.prepareForTermination()

    XCTAssertTrue(didCleanUp)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertFalse(model.needsTerminationCleanup)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxystate Wi-Fi off"))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setsecurewebproxystate Wi-Fi off"))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setsocksfirewallproxystate Wi-Fi off"))
  }

  func testLaunchRecoveryDisablesDanglingPreviewPortSystemProxy() async throws {
    // Regression for issue #19: a previous ClashMax session can leave the system
    // proxy pointed at the preview runtime port (127.0.0.1:17890) with the managed
    // flag still set. Launch recovery must detect and disable that dangling proxy
    // even though the *current* mixed port is 7890; otherwise apps that honor the
    // system proxy connect to a dead listener and time out.
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: SystemProxyCoordinator.managedDefaultsKey)
    let commandRunner = SequencedRecordingCommandRunner(outputs: [
      "/usr/sbin/networksetup -listallnetworkservices": Array(repeating: "Wi-Fi\n", count: 6),
      "/usr/sbin/networksetup -getwebproxy Wi-Fi": [
        "Enabled: Yes\nServer: 127.0.0.1\nPort: 17890\n",
        "Enabled: Yes\nServer: 127.0.0.1\nPort: 17890\n",
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
      ],
      "/usr/sbin/networksetup -getsecurewebproxy Wi-Fi": Array(repeating: "Enabled: No\nServer:\nPort: 0\n", count: 6),
      "/usr/sbin/networksetup -getsocksfirewallproxy Wi-Fi": Array(repeating: "Enabled: No\nServer:\nPort: 0\n", count: 6),
      "/usr/sbin/networksetup -getproxybypassdomains Wi-Fi": Array(repeating: "There aren't any bypass domains set.\n", count: 6),
    ])
    let controller = SystemProxyController(commandRunner: commandRunner, snapshotDefaults: defaults)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )

    let disableWebProxyCommand = "/usr/sbin/networksetup -setwebproxystate Wi-Fi off"
    for _ in 0..<200 where !commandRunner.commands.contains(disableWebProxyCommand) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertTrue(
      commandRunner.commands.contains(disableWebProxyCommand),
      "Launch recovery must disable the dangling system proxy left on preview port 17890"
    )
    withExtendedLifetime(model) {}
  }

  func testStopAndTerminationShareSingleRuntimeTeardown() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = SlowRecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let controller = SystemProxyController(commandRunner: commandRunner, snapshotDefaults: defaults)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )

    model.setSystemProxyEnabled(true)

    for _ in 0..<100 where !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertTrue(model.systemProxyEnabled)

    model.stop()
    let didCleanUp = await model.prepareForTermination()

    XCTAssertTrue(didCleanUp)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertEqual(
      commandRunner.commands.filter { $0 == "/usr/sbin/networksetup -setwebproxystate Wi-Fi off" }.count,
      1
    )
    XCTAssertFalse(defaults.bool(forKey: "io.github.clashmax.systemProxyManaged"))
  }

  func testProxyDelayDisplayLabelsAndTones() {
    let noDelay = ProxyDelayDisplay(delay: nil)
    XCTAssertEqual(noDelay.label, "Unknown")
    XCTAssertEqual(noDelay.tone, .unavailable)

    let fast = ProxyDelayDisplay(delay: 100)
    XCTAssertEqual(fast.label, "100 ms")
    XCTAssertEqual(fast.tone, .fast)

    XCTAssertEqual(ProxyDelayDisplay(state: .testing).label, "Testing")
    XCTAssertEqual(ProxyDelayDisplay(state: .testing).tone, .testing)
    XCTAssertEqual(ProxyDelayDisplay(state: .timeout).label, "Timeout")
    XCTAssertEqual(ProxyDelayDisplay(state: .timeout).tone, .timeout)
    XCTAssertEqual(ProxyDelayDisplay(state: .error("failed")).label, "No result")
    XCTAssertEqual(ProxyDelayDisplay(state: .error("failed")).tone, .error)

    XCTAssertEqual(ProxyDelayDisplay(delay: 101).tone, .good)
    XCTAssertEqual(ProxyDelayDisplay(delay: 150).tone, .good)
    XCTAssertEqual(ProxyDelayDisplay(delay: 151).tone, .moderate)
    XCTAssertEqual(ProxyDelayDisplay(delay: 250).tone, .moderate)
    XCTAssertEqual(ProxyDelayDisplay(delay: 251).tone, .slow)
  }

  func testProxyDelayFailureKindLabels() {
    XCTAssertEqual(ProxyDelayFailureKind.timeout.displayName, String(localized: "Timeout"))
    XCTAssertEqual(ProxyDelayFailureKind.missingEndpoint.displayName, String(localized: "Missing endpoint"))
    XCTAssertEqual(ProxyDelayFailureKind.controllerUnavailable.displayName, String(localized: "Controller unavailable"))
    XCTAssertEqual(ProxyDelayFailureKind.cancelled.displayName, String(localized: "Cancelled"))
    XCTAssertEqual(ProxyDelayFailureKind.other.displayName, String(localized: "Error"))
  }

  func testProxySearchQuerySupportsCaseSensitiveWholeWordAndRegexTokens() {
    let japanNode = ProxyNode(
      name: "JP Tokyo",
      type: "vless",
      delay: 83,
      isSelectable: true,
      providerName: "Remote"
    )
    let japaneseNode = ProxyNode(
      name: "Japanese Relay",
      type: "vless",
      delay: 120,
      isSelectable: true,
      providerName: "Remote"
    )
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "JP Tokyo", nodes: [japanNode, japaneseNode])

    XCTAssertTrue(ProxySearchQuery(rawValue: "jp").matches(group: group, node: japanNode))
    XCTAssertFalse(ProxySearchQuery(rawValue: "case=true jp").matches(group: group, node: japanNode))
    XCTAssertTrue(ProxySearchQuery(rawValue: "case=true JP").matches(group: group, node: japanNode))
    XCTAssertFalse(ProxySearchQuery(rawValue: "word=true Japan").matches(group: group, node: japaneseNode))
    XCTAssertTrue(ProxySearchQuery(rawValue: "word=true Japanese").matches(group: group, node: japaneseNode))
    XCTAssertTrue(ProxySearchQuery(rawValue: "case=true regex=.*JP").matches(group: group, node: japanNode))
    XCTAssertFalse(ProxySearchQuery(rawValue: "case=true regex=.*jp").matches(group: group, node: japanNode))
  }

  func testProxyGroupSearchFilterNarrowsGroupsAndNodes() {
    let fastNode = ProxyNode(
      name: "JP Tokyo",
      type: "vless",
      delay: 83,
      isSelectable: true,
      providerName: "Remote"
    )
    let slowNode = ProxyNode(
      name: "US Relay",
      type: "trojan",
      delay: 260,
      isSelectable: true,
      providerName: "Backup"
    )
    let proxyGroup = ProxyGroup(name: "Proxy", type: "select", selected: "JP Tokyo", nodes: [fastNode, slowNode])
    let fallbackGroup = ProxyGroup(
      name: "Fallback",
      type: "select",
      selected: nil,
      nodes: [ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true)]
    )

    let providerFiltered = ProxyGroupSearchFilter.filteredGroups(
      from: [proxyGroup, fallbackGroup],
      searchQuery: ProxySearchQuery(rawValue: "provider=Remote delay<100")
    )
    XCTAssertEqual(providerFiltered.map(\.name), ["Proxy"])
    XCTAssertEqual(providerFiltered.first?.nodes.map(\.name), ["JP Tokyo"])

    let groupFiltered = ProxyGroupSearchFilter.filteredGroups(
      from: [proxyGroup, fallbackGroup],
      searchQuery: ProxySearchQuery(rawValue: "fallback")
    )
    XCTAssertEqual(groupFiltered.map(\.name), ["Fallback"])
    XCTAssertEqual(groupFiltered.first?.nodes.map(\.name), ["DIRECT"])
  }

  func testProxyPageSettingsDefaultsToProfileSortOrder() {
    XCTAssertEqual(ProxyPageSettings.default.sortOrder, .profile)
  }

  func testProxyGroupProfileOrderingFollowsConfiguredGroupOrder() {
    func group(_ name: String) -> ProxyGroup {
      ProxyGroup(name: name, type: "select", selected: nil, nodes: [])
    }
    let profileOrder = [group("B"), group("A")]

    // Runtime returns [A, B] but the configured order is [B, A].
    let ordered = ProxyGroupProfileOrdering.ordered([group("A"), group("B")], matching: profileOrder)
    XCTAssertEqual(ordered.map(\.name), ["B", "A"])

    // Groups missing from the profile keep their runtime order and move to the end.
    let orderedWithExtras = ProxyGroupProfileOrdering.ordered(
      [group("C"), group("A"), group("D"), group("B")],
      matching: profileOrder
    )
    XCTAssertEqual(orderedWithExtras.map(\.name), ["B", "A", "C", "D"])

    // Without a profile order to match, runtime order is preserved unchanged.
    XCTAssertEqual(
      ProxyGroupProfileOrdering.ordered([group("A"), group("B")], matching: []).map(\.name),
      ["A", "B"]
    )
  }

  func testDashboardProxyGroupsCardListsProfileOrderAndCountsTheRest() throws {
    func group(_ name: String) -> ProxyGroup {
      ProxyGroup(
        name: name,
        type: "select",
        selected: "\(name) node",
        nodes: [ProxyNode(name: "\(name) node", type: "vless", delay: nil, isSelectable: true)]
      )
    }
    let configured = (1...8).map { group("G\($0)") }
    let model = try AppModel(paths: Self.makeRuntimePaths(), defaults: Self.makeIsolatedDefaults())
    model.profilePreviewGroups = configured
    // `/proxies` is a JSON object, so the running core hands the groups back in no particular order.
    model.proxyGroups = [5, 2, 7, 0, 6, 1, 4, 3].map { configured[$0] }
    model.tunnelCoreRunning = true

    // The card reads `visibleProxyGroups`, exactly like the Proxies page.
    let summary = DashboardProxyGroupsSummary(groups: model.visibleProxyGroups)
    XCTAssertEqual(summary.rows.map(\.name), ["G1", "G2", "G3", "G4", "G5", "G6"])
    XCTAssertEqual(summary.hiddenCount, 2)

    XCTAssertEqual(DashboardProxyGroupsSummary.rowLimit, 6)
    XCTAssertEqual(DashboardProxyGroupsSummary(groups: Array(configured.prefix(6))).hiddenCount, 0)
    XCTAssertEqual(DashboardProxyGroupsSummary(groups: Array(configured.prefix(3))).rows.map(\.name), ["G1", "G2", "G3"])
    XCTAssertEqual(DashboardProxyGroupsSummary(groups: []).hiddenCount, 0)
    XCTAssertEqual(DashboardProxyGroupsSummary(groups: configured, limit: -1).hiddenCount, 8)
  }

  func testDashboardNumbersShowADashUntilTheCoreReports() {
    let fresh = DashboardRuntimeMetric.live(sample: nil, totals: nil, connectionCount: 0, memory: .zero, coreVersion: "Mihomo")
    let byKind = Dictionary(uniqueKeysWithValues: fresh.map { ($0.kind, $0) })
    XCTAssertEqual(fresh.map(\.kind), [.download, .upload, .connections, .memory])
    XCTAssertEqual(byKind[.memory]?.value, DashboardRuntimeMetric.placeholder, "The priming 0 B frame is not a reading")
    XCTAssertNil(byKind[.memory]?.numericValue)
    XCTAssertEqual(byKind[.download]?.value, DashboardRuntimeMetric.placeholder)
    XCTAssertEqual(byKind[.download]?.detail, String(format: String(localized: "This session %@"), DashboardRuntimeMetric.placeholder))
    XCTAssertEqual(byKind[.connections]?.value, 0.formatted())
    XCTAssertNil(byKind[.connections]?.detail)

    let memory = CoreMemorySample(inUse: 48_234_496, osLimit: 0)
    let running = DashboardRuntimeMetric.live(sample: TrafficSample(upload: 2_048, download: 1_048_576),
                                              totals: TrafficTotals(upload: 85, download: 3 * 1_073_741_824),
                                              connectionCount: 42, memory: memory, coreVersion: "Mihomo v1")
    let live = Dictionary(uniqueKeysWithValues: running.map { ($0.kind, $0) })
    func reading(_ kind: DashboardRuntimeMetric.Kind) -> String {
      [live[kind]?.value, live[kind]?.unit].compactMap(\.self).joined(separator: " ")
    }
    XCTAssertEqual(reading(.download), TrafficSample.format(1_048_576))
    XCTAssertEqual(reading(.upload), TrafficSample.format(2_048))
    XCTAssertEqual(live[.download]?.detail, String(format: String(localized: "This session %@"), "3.0 GB"))
    XCTAssertEqual(live[.upload]?.detail, String(format: String(localized: "This session %@"), "85 B"))
    XCTAssertEqual(live[.connections]?.value, 42.formatted())
    XCTAssertEqual(reading(.memory), memory.formattedInUse)
    XCTAssertEqual(live[.memory]?.numericValue, 48_234_496)
    XCTAssertEqual(live[.memory]?.detail, "Mihomo v1")
    let start = Date(timeIntervalSinceReferenceDate: 1000)
    XCTAssertEqual(dashboardDurationString(from: start, now: start.addingTimeInterval(3725)), "1:02:05")
    XCTAssertEqual(dashboardDurationString(from: nil), DashboardRuntimeMetric.placeholder)
    let facts = DashboardRuntimeMetric.launchFacts(runMode: "Rule", mixedPort: 7890, groupCount: 3, nodeCount: 18, coreVersion: "Mihomo v1")
    XCTAssertEqual(facts.map(\.kind), [.runMode, .mixedPort, .proxyGroups, .nodes])
    XCTAssertEqual(facts.map(\.value), ["Rule", "7890", "3", "18"])
    XCTAssertEqual(facts.last?.detail, "Mihomo v1")
  }

  func testDashboardRaisesOnlyFailingOrWarningTunChecks() {
    func check(_ id: String, _ status: TunDiagnosticStatus) -> TunDiagnosticCheck {
      TunDiagnosticCheck(id: id, title: id, status: status, message: "\(id) message")
    }
    func snapshot(_ checks: [TunDiagnosticCheck]) -> TunDiagnosticsSnapshot {
      TunDiagnosticsSnapshot(checks: checks, updatedAt: Date(), externalProbeIncluded: false)
    }

    // Nothing to say while the checks have not run or all of them pass: the strip already says TUN is on.
    XCTAssertEqual(DashboardTunAttention.issues(in: .empty), [])
    XCTAssertEqual(
      DashboardTunAttention.issues(in: snapshot([check("a", .pass), check("b", .info), check("c", .skipped)])),
      []
    )

    let issues = DashboardTunAttention.issues(in: snapshot([
      check("route", .warn),
      check("helper", .pass),
      check("dns", .fail),
    ]))
    XCTAssertEqual(issues.map(\.id), ["route", "dns"])
    // Failures lead the summary, and each verdict is in the user's language (it read "Warn" in zh-Hans).
    let summary = DashboardTunAttention.summary(of: issues)
    let dns = String(format: String(localized: "%@ (%@)"), "dns", TunDiagnosticStatus.fail.localizedDisplayName)
    let route = String(format: String(localized: "%@ (%@)"), "route", TunDiagnosticStatus.warn.localizedDisplayName)
    XCTAssertEqual(summary, [dns, route].formatted(.list(type: .and, width: .narrow)))
    XCTAssertFalse(summary.contains("/"), "No unexplained pass/warn/fail counters")
  }

  func testNEAttentionExpiresTransientErrorsWithoutResettingHistoricalCounters() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var diagnostics = NetworkExtensionDiagnosticsSnapshot.empty
    diagnostics.socksHandshakeFailureCount = 12
    diagnostics.recentErrors = [NetworkExtensionDiagnosticEvent(date: now, message: "A connection timed out")]
    let recent = DashboardNetworkExtensionAttention(diagnostics: diagnostics, dnsError: nil, now: now)
    XCTAssertTrue(recent.needsAttention)
    XCTAssertFalse(recent.isError, "A single connection failure is a warning, not a broken extension")
    XCTAssertEqual(recent.latestError?.message, "A connection timed out")

    let expired = DashboardNetworkExtensionAttention(
      diagnostics: diagnostics,
      dnsError: nil,
      now: now.addingTimeInterval(DashboardNetworkExtensionAttention.recentErrorInterval)
    )
    XCTAssertFalse(expired.needsAttention, "An unchanged diagnostics snapshot must expire too")
    XCTAssertNil(expired.latestError)
    XCTAssertEqual(diagnostics.socksHandshakeFailureCount, 12, "Status keeps the complete history")
  }

  func testNEAttentionUsesEventTimeInsteadOfSnapshotTimeOrArrayOrder() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var diagnostics = NetworkExtensionDiagnosticsSnapshot.empty
    diagnostics.updatedAt = now
    diagnostics.socksHandshakeFailureCount = 99
    let current = NetworkExtensionDiagnosticEvent(date: now.addingTimeInterval(-30), message: "Current")
    diagnostics.recentErrors = [
      current,
      NetworkExtensionDiagnosticEvent(date: now.addingTimeInterval(-600), message: "Historical"),
    ]
    XCTAssertEqual(DashboardNetworkExtensionAttention(diagnostics: diagnostics, dnsError: nil, now: now).latestError, current)
    diagnostics.recentErrors.removeFirst()
    XCTAssertFalse(DashboardNetworkExtensionAttention(diagnostics: diagnostics, dnsError: nil, now: now).needsAttention)
    diagnostics.recentErrors = []
    XCTAssertFalse(DashboardNetworkExtensionAttention(diagnostics: diagnostics, dnsError: nil, now: now).needsAttention)
  }

  func testNEAttentionKeepsUnresolvedDNSFailuresVisible() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let attention = DashboardNetworkExtensionAttention(diagnostics: .empty, dnsError: "DNS restore failed", now: now)
    XCTAssertTrue(attention.needsAttention)
    XCTAssertTrue(attention.isError)
    XCTAssertEqual(attention.dnsError, "DNS restore failed")
  }

  func testNodePickerListsSelectableNodesFilteredLikeTheProxiesPage() {
    let group = ProxyGroup(
      name: "Proxy",
      type: "Selector",
      selected: "JP 1",
      nodes: [
        ProxyNode(name: "JP 1", type: "vless", delay: 80, isSelectable: true),
        ProxyNode(name: "US 1", type: "trojan", delay: nil, isSelectable: true),
        ProxyNode(name: "JP 2", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "JP hidden", type: "vless", delay: nil, isSelectable: false),
      ]
    )

    XCTAssertEqual(DashboardNodePickerFilter.nodes(in: group, matching: "").map(\.name), ["JP 1", "US 1", "JP 2"])
    XCTAssertEqual(DashboardNodePickerFilter.nodes(in: group, matching: "  jp ").map(\.name), ["JP 1", "JP 2"])
    XCTAssertEqual(DashboardNodePickerFilter.nodes(in: group, matching: "type=trojan").map(\.name), ["US 1"])
    XCTAssertEqual(DashboardNodePickerFilter.nodes(in: group, matching: "nothing").map(\.name), [])

    // 1600 nodes filter well inside a keystroke.
    let large = ProxyGroup(
      name: "Large",
      type: "Selector",
      selected: "Node 0",
      nodes: (0..<1_600).map { ProxyNode(name: "Node \($0)", type: "vless", delay: nil, isSelectable: true) }
    )
    // Words are ANDed, as on the Proxies page: "Node" and "159".
    XCTAssertEqual(
      DashboardNodePickerFilter.nodes(in: large, matching: "Node 159").map(\.name),
      ["Node 159", "Node 1159"] + (1_590...1_599).map { "Node \($0)" }
    )
  }

  func testDashboardOpensTheProxiesPageOnAGroupExactlyOnce() throws {
    let model = try AppModel(paths: Self.makeRuntimePaths(), defaults: Self.makeIsolatedDefaults())
    XCTAssertNil(model.consumeProxiesPageRequest())

    model.openProxies(focusingGroup: "Streaming")
    XCTAssertEqual(model.selectedSection, .proxies)
    XCTAssertEqual(model.consumeProxiesPageRequest()?.groupName, "Streaming")
    XCTAssertNil(model.consumeProxiesPageRequest(), "A later visit starts where the user left the page")
    XCTAssertNil(model.proxiesPageRequest)

    model.selectedSection = .home
    model.openProxies()
    XCTAssertEqual(model.selectedSection, .proxies)
    let request = try XCTUnwrap(model.consumeProxiesPageRequest())
    XCTAssertNil(request.groupName)
  }

  func testNoticeTimeCountsFromWhenItWasPosted() {
    let posted = Date(timeIntervalSinceReferenceDate: 10_000)
    let info = AppNotice(message: "Copied", tone: .info, postedAt: posted)
    let warning = AppNotice(message: "Slow helper", tone: .warning, postedAt: posted)

    XCTAssertEqual(info.displayDuration, 4)
    XCTAssertEqual(warning.displayDuration, 8)
    XCTAssertEqual(info.remainingDisplayDuration(now: posted.addingTimeInterval(1)), 3, accuracy: 0.001)
    XCTAssertEqual(warning.remainingDisplayDuration(now: posted.addingTimeInterval(1)), 7, accuracy: 0.001)
    // Posted while no window was open: by the time one opens, its time is up and it is not shown.
    XCTAssertLessThanOrEqual(info.remainingDisplayDuration(now: posted.addingTimeInterval(600)), 0)
    XCTAssertLessThanOrEqual(warning.remainingDisplayDuration(now: posted.addingTimeInterval(8)), 0)
  }

  func testProxyNodeSorterKeepsProfileOrderButSortsByNameOnDemand() {
    let nodes = [
      ProxyNode(name: "z", type: "vless", delay: nil, isSelectable: true),
      ProxyNode(name: "a", type: "vless", delay: nil, isSelectable: true),
    ]

    XCTAssertEqual(ProxyNodeSorter.sorted(nodes, by: .profile).map(\.name), ["z", "a"])
    XCTAssertEqual(ProxyNodeSorter.sorted(nodes, by: .name).map(\.name), ["a", "z"])
  }

  func testProxyPreviewNoticeNamesThePreviewSource() {
    XCTAssertEqual(
      ProxyPreviewNoticeKind.resolve(previewRuntimeActive: true, isShowingProxyPreview: false),
      .previewRuntime
    )
    XCTAssertEqual(
      ProxyPreviewNoticeKind.resolve(previewRuntimeActive: false, isShowingProxyPreview: true),
      .offlinePreview
    )
    XCTAssertNil(ProxyPreviewNoticeKind.resolve(previewRuntimeActive: false, isShowingProxyPreview: false))
  }

  func testProviderSummaryRequiresProviders() {
    XCTAssertFalse(ProxyPageVisibilityPolicy.showsProviderSummary(providerCount: 0))
    XCTAssertTrue(ProxyPageVisibilityPolicy.showsProviderSummary(providerCount: 3))
  }

  func testVerboseOnlyLogsAreHiddenAtQuietLevels() {
    let entries = [
      LogEntry(level: "info", message: "Core ready"),
      LogEntry(level: "debug", message: "controller request body"),
      LogEntry(level: "info", message: "GET https://www.gstatic.com/generate_204"),
      LogEntry(level: "trace", message: "raw stream frame"),
    ]

    XCTAssertEqual(LogVisibility.visibleEntries(in: entries, logLevel: "info").map(\.message), ["Core ready"])
    XCTAssertEqual(LogVisibility.visibleEntries(in: entries, logLevel: "debug").map(\.message), entries.map(\.message))
  }

  /// Discussion #25: picking Debug reconfigured the core and resubscribed the
  /// `/logs` socket at `level=debug`, then filtered every arriving debug entry
  /// back out at quiet levels. The selected level is the authority.
  func testVerboseLogLevelShowsDebugEntries() {
    let entries = [
      LogEntry(level: "info", message: "Core ready"),
      LogEntry(level: "debug", message: "controller request body"),
      LogEntry(level: "trace", message: "raw stream frame"),
    ]

    let quietMessages = LogVisibility
      .visibleEntries(in: entries, logLevel: "info")
      .map(\.message)
    XCTAssertEqual(quietMessages, ["Core ready"])

    let debugMessages = LogVisibility
      .visibleEntries(in: entries, logLevel: "debug")
      .map(\.message)
    XCTAssertEqual(debugMessages, entries.map(\.message))

    let traceMessages = LogVisibility
      .visibleEntries(in: entries, logLevel: " TRACE ")
      .map(\.message)
    XCTAssertEqual(traceMessages, entries.map(\.message))
  }

  func testLogVisibilityTreatsOnlyDebugAndTraceAsVerbose() {
    XCTAssertTrue(LogVisibility.isVerbose(logLevel: "debug"))
    XCTAssertTrue(LogVisibility.isVerbose(logLevel: "Debug"))
    XCTAssertTrue(LogVisibility.isVerbose(logLevel: " trace\n"))
    XCTAssertFalse(LogVisibility.isVerbose(logLevel: "info"))
    XCTAssertFalse(LogVisibility.isVerbose(logLevel: "warning"))
    XCTAssertFalse(LogVisibility.isVerbose(logLevel: ""))
    XCTAssertFalse(LogVisibility.isVerbose(logLevel: nil))
  }

  func testUserVisibleLogsFollowSelectedLogLevel() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )
    model.overrides.logLevel = "info"
    model.runtimeData.appendLog(level: "info", message: "Core ready")
    model.runtimeData.appendLog(level: "debug", message: "controller request body")
    model.runtimeData.flushPendingLogs()

    XCTAssertFalse(model.isVerboseLogLevelSelected)
    XCTAssertEqual(model.userVisibleLogs.map(\.message), ["Core ready"])

    model.overrides.logLevel = "debug"
    XCTAssertTrue(model.isVerboseLogLevelSelected)
    XCTAssertEqual(
      model.userVisibleLogs.map(\.message),
      ["Core ready", "controller request body"]
    )
  }

  /// The copied report is what people attach to issues, so the debug output they
  /// deliberately turned on has to be in it (discussion #25).
  func testRuntimeDiagnosticsReportIncludesDebugLogsAtDebugLevel() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )
    model.overrides.logLevel = "debug"
    model.runtimeData.appendLog(level: "debug", message: "dns resolve example.com")
    model.runtimeData.flushPendingLogs()

    let text = model.runtimeDiagnosticsReport(now: Date(timeIntervalSince1970: 1_700_000_000)).plainText
    XCTAssertTrue(text.contains("dns resolve example.com"))

    model.overrides.logLevel = "info"
    let quietText = model.runtimeDiagnosticsReport(now: Date(timeIntervalSince1970: 1_700_000_000)).plainText
    XCTAssertFalse(quietText.contains("dns resolve example.com"))
  }

  /// A report capped at a dozen lines cannot explain a failure that took seconds
  /// to develop, which is what made ClashMax issues unactionable.
  func testRuntimeDiagnosticsReportRetainsEnoughLogLinesToDiagnose() {
    let runtimeLines = (1...400).map { "line \($0)" }
    let helperLines = (1...100).map { "helper \($0)" }
    let report = RuntimeDiagnosticsReport(
      generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
      statusSummary: "Stopped",
      profileName: "No Profile",
      runtimeOwner: .stopped,
      routingMode: .systemProxy,
      runMode: .rule,
      controllerHost: "127.0.0.1",
      controllerPort: 9097,
      controllerSecret: "secret",
      coreStatus: "Stopped",
      systemProxyEnabled: false,
      tunEnabled: false,
      networkExtensionEnabled: false,
      tunSystemDNS: "Off",
      networkExtensionSystemDNS: "Off",
      tunDNSMode: "profile",
      ruleOverlaySummary: "Disabled",
      helperDetail: .unknown,
      tunDiagnostics: .empty,
      networkExtensionDiagnostics: .empty,
      readinessIssue: nil,
      lastError: nil,
      recentLogs: runtimeLines,
      helperLogs: helperLines
    )
    let lines = report.plainText.components(separatedBy: "\n")

    XCTAssertGreaterThanOrEqual(RuntimeDiagnosticsReport.reportedRuntimeLogLimit, 200)
    XCTAssertGreaterThanOrEqual(RuntimeDiagnosticsReport.reportedHelperLogLimit, 40)
    // Newest entries are the tail, so the cap has to keep the *end* of the list.
    XCTAssertTrue(lines.contains("- line 400"))
    XCTAssertTrue(lines.contains("- line 201"))
    XCTAssertFalse(lines.contains("- line 200"))
    XCTAssertTrue(lines.contains("- helper 100"))
    XCTAssertTrue(lines.contains("- helper 61"))
    XCTAssertFalse(lines.contains("- helper 60"))
  }

  func testDashboardProxySelectionUsesPreferredGroupAndSelectedNode() throws {
    let groups = [
      ProxyGroup(
        name: "General",
        type: "Selector",
        selected: "Singapore",
        nodes: [
          ProxyNode(name: "Singapore", type: "proxy", delay: 82, isSelectable: true),
          ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: false),
        ]
      ),
      ProxyGroup(
        name: "Streaming",
        type: "Selector",
        selected: "Japan",
        nodes: [
          ProxyNode(name: "Japan", type: "hysteria2", delay: 157, isSelectable: true),
          ProxyNode(name: "Hong Kong", type: "vless", delay: 64, isSelectable: true),
        ]
      ),
    ]

    let group = try XCTUnwrap(DashboardProxySelectionState.resolvedGroup(from: groups, preferredName: "Streaming"))
    let node = try XCTUnwrap(DashboardProxySelectionState.currentNode(in: group))

    XCTAssertEqual(group.name, "Streaming")
    XCTAssertEqual(node.name, "Japan")
    XCTAssertEqual(ProxyDelayDisplay(state: node.resolvedDelayState).label, "157 ms")
  }

  func testDashboardProxySelectionFallsBackToFirstSelectableGroup() throws {
    let groups = [
      ProxyGroup(
        name: "Provider Only",
        type: "Provider",
        selected: nil,
        nodes: []
      ),
      ProxyGroup(
        name: "Elite",
        type: "Selector",
        selected: nil,
        nodes: [
          ProxyNode(name: "Tokyo", type: "vless", delay: nil, isSelectable: true),
        ]
      ),
    ]

    let group = try XCTUnwrap(DashboardProxySelectionState.resolvedGroup(from: groups, preferredName: "Missing"))
    let node = try XCTUnwrap(DashboardProxySelectionState.currentNode(in: group))

    XCTAssertEqual(group.name, "Elite")
    XCTAssertEqual(node.name, "Tokyo")
    XCTAssertEqual(ProxyDelayDisplay(state: node.resolvedDelayState).label, "Unknown")
  }

  func testDashboardProxySelectionIgnoresAutomaticGroups() throws {
    let groups = [
      ProxyGroup(
        name: "Auto",
        type: "URLTest",
        selected: "Japan",
        nodes: [
          ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
          ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
        ]
      ),
      ProxyGroup(
        name: "Fallback",
        type: "Fallback",
        selected: "Singapore",
        nodes: [
          ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
          ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
        ]
      ),
      ProxyGroup(
        name: "Elite",
        type: "Selector",
        selected: "Japan",
        nodes: [
          ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
          ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
        ]
      ),
    ]

    XCTAssertEqual(DashboardProxySelectionState.selectableGroups(from: groups).map(\.name), ["Elite"])

    let group = try XCTUnwrap(DashboardProxySelectionState.resolvedGroup(from: groups, preferredName: "Auto"))
    XCTAssertEqual(group.name, "Elite")
  }

  /// The running core reports `EasyTier` / `ZeroTier`, a profile preview the lower-cased YAML type;
  /// plain `capitalized` would turn both into "Easytier" / "Zerotier".
  func testDashboardTypeLabelKeepsOverlayOutboundCasing() {
    for type in ["EasyTier", "easytier"] {
      let node = ProxyNode(name: "overlay", type: type, delay: nil, isSelectable: true)
      XCTAssertEqual(DashboardProxySelectionState.typeLabel(for: node), "EasyTier")
    }
    for type in ["ZeroTier", "zerotier"] {
      let node = ProxyNode(name: "overlay", type: type, delay: nil, isSelectable: true)
      XCTAssertEqual(DashboardProxySelectionState.typeLabel(for: node), "ZeroTier")
    }
  }

  /// Every other adapter type: the core's own casing survives (`capitalized` read "Urltest",
  /// "Wireguard", "Anytls"), and only an all-lowercase profile type gains a capital.
  func testDashboardTypeLabelKeepsCoreAdapterCasing() {
    let expectations = [
      "URLTest": "URLTest",
      "WireGuard": "WireGuard",
      "ShadowsocksR": "ShadowsocksR",
      "AnyTLS": "AnyTLS",
      "LoadBalance": "LoadBalance",
      "Shadowsocks": "Shadowsocks",
      "trojan": "Trojan",
      "vless": "VLESS",
    ]
    for (type, label) in expectations {
      let node = ProxyNode(name: "node", type: type, delay: nil, isSelectable: true)
      XCTAssertEqual(DashboardProxySelectionState.typeLabel(for: node), label, type)
    }
  }

  func testDashboardCurrentNodeDoesNotFallBackToDirectWhenSelectedNodeMissing() throws {
    // Issue #14: a provider-backed selection (韩国 SK…) is configured, but the raw runtime group only
    // carries the unexpanded provider placeholder + DIRECT, so the named node is absent. The dashboard
    // current-node resolver must NOT silently fall back to DIRECT (or any other selectable node) — that
    // is exactly what made the dashboard show DIRECT while the selector group held a Korea node.
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "韩国 SK[M][Trojan][倍率:0.6]",
      nodes: [
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )

    XCTAssertNil(DashboardProxySelectionState.currentNode(in: group))
  }

  func testDashboardCurrentNodeFallsBackToFirstSelectableOnlyWhenNoSelection() throws {
    // Guard the fallback that the missing-selection fix must preserve: with no `selected`, the dashboard
    // still surfaces the first selectable node so an unconfigured selector is not left blank.
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: nil,
      nodes: [
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
        ProxyNode(name: "Tokyo", type: "vless", delay: 64, isSelectable: true),
      ]
    )

    XCTAssertEqual(DashboardProxySelectionState.currentNode(in: group)?.name, "DIRECT")
  }

  func testDashboardCurrentNodeResolvesProviderBackedSelectedNode() throws {
    // Issue #14: the selector points at a provider-backed Korea node, but the raw runtime group only
    // carries a `Provider:` placeholder + DIRECT. The dashboard must resolve providers (the same way
    // the Proxies page does) before picking the current node, so it surfaces the Korea node, not DIRECT.
    let korean = "韩国 SK[M][Trojan][倍率:0.6]"
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: korean,
      nodes: [
        ProxyNode(name: "Provider: Remote", type: "provider", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: nil,
      updatedAt: nil,
      proxies: [ProxyNode(name: korean, type: "trojan", delay: 142, isSelectable: true)]
    )

    let model = try AppModel(paths: Self.makeRuntimePaths(), defaults: Self.makeIsolatedDefaults())
    model.profilePreviewGroups = [group]
    model.proxyProviders = [provider]

    // Without provider resolution (the old raw-runtime-group data source) the Korea node is absent,
    // so the current node would be nil/DIRECT — exactly the issue #14 symptom.
    let rawGroup = try XCTUnwrap(
      DashboardProxySelectionState.resolvedGroup(
        from: DashboardProxySelectionState.selectableGroups(from: model.visibleProxyGroups),
        preferredName: "Proxy"
      )
    )
    XCTAssertNil(rawGroup.nodes.first(where: { $0.name == korean }))
    XCTAssertNil(DashboardProxySelectionState.currentNode(in: rawGroup))

    // The dashboard's resolved data source (shared with the Proxies page) surfaces the Korea node.
    let snapshot = ProxySearchPipeline.run(model.proxySearchInput(searchText: ""))
    let resolvedGroup = try XCTUnwrap(
      DashboardProxySelectionState.resolvedGroup(
        from: DashboardProxySelectionState.selectableGroups(from: snapshot.unfilteredGroups),
        preferredName: "Proxy"
      )
    )
    let node = try XCTUnwrap(DashboardProxySelectionState.currentNode(in: resolvedGroup))
    XCTAssertEqual(node.name, korean)
    XCTAssertNotEqual(node.name, "DIRECT")
    XCTAssertFalse(DashboardProxySelectionState.hasMissingSelection(in: resolvedGroup))
  }

  func testDashboardProxySearchInputUsesVisibleProxyGroupsNotRawRuntimeGroups() throws {
    // The dashboard current-node dropdown must consume the same source as the Proxies page —
    // `visibleProxyGroups` (profile order + preview selections) plus `proxyProviders` — rather than the
    // raw `runtimeData.proxyGroups`, which omits preview groups and provider expansion (issue #14).
    let korean = "韩国 SK[M][Trojan][倍率:0.6]"
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: korean,
      nodes: [
        ProxyNode(name: "Provider: Remote", type: "provider", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: nil,
      updatedAt: nil,
      proxies: [ProxyNode(name: korean, type: "trojan", delay: 142, isSelectable: true)]
    )

    let model = try AppModel(paths: Self.makeRuntimePaths(), defaults: Self.makeIsolatedDefaults())
    model.profilePreviewGroups = [group]
    model.proxyProviders = [provider]

    let input = model.proxySearchInput(searchText: "")
    XCTAssertEqual(input.groups, model.visibleProxyGroups)
    XCTAssertEqual(input.providers, model.proxyProviders)
    XCTAssertEqual(input.sortOrder, model.proxyPageSettings.sortOrder)
    XCTAssertEqual(input.searchText, "")
    // Guard against regressing to the raw runtime groups: here the core is stopped so the raw runtime
    // groups are empty while the visible (preview) groups carry the selector.
    XCTAssertTrue(model.proxyGroups.isEmpty)
    XCTAssertNotEqual(input.groups, model.proxyGroups)
    XCTAssertFalse(input.groups.isEmpty)
  }

  func testRunningWithoutRuntimeProxyGroupsDoesNotFallBackToStoppedPreview() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - { name: Japan, type: vless, server: example.net, port: 443, uuid: 00000000-0000-0000-0000-000000000000 }
    proxy-groups:
      - { name: Elite, type: select, proxies: [Japan, DIRECT] }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = AppModel(paths: paths, profileStore: store, coreController: controller)
    await model.waitForProfilePreviewRefresh()

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    XCTAssertTrue(model.isRunning)
    XCTAssertEqual(model.visibleProxyGroups, [])
  }

  func testDelayResultRemainsVisibleWhenReloadedProxyGroupsDoNotIncludeHistory() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try "proxies:\n  - { name: Japan, type: vless }\n"
      .write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResult: 73
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyGroups = [group]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: group.nodes[0])

    await waitUntil { await client.delayRequestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 73 }

    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(delayRequestCount, 1)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
  }

  /// Unified Delay in `.mihomoURL` is the core's job, not ClashMax's. `unified-delay` is written
  /// into the runtime YAML and the core applies it inside the single probe it already runs, so
  /// issuing a second `/proxies/{name}/delay` here measured nothing extra and made every failing
  /// node wait out two timeouts. It also meant the switch changed the measurement below the group
  /// promotion floor and did nothing above it, because a promoted group is one call by
  /// construction — the same setting with two meanings depending on how many nodes were on screen.
  func testUnifiedMihomoDelayLeavesTheSecondSampleToTheCore() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try "proxies:\n  - { name: Japan, type: vless, server: jp.example, port: 443 }\n"
      .write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true, serverHost: "jp.example", serverPort: 443)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [111, 73]
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults()
    )
    model.delayTestSettings = DelayTestSettings(mode: .mihomoURL, unifiedDelay: true)
    model.proxyGroups = [group]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: group.nodes[0])

    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 111 }
    await settle()

    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(delayRequestCount, 1, "The core repeats the handshake; ClashMax must not")
    XCTAssertEqual(
      model.proxyGroups.first?.nodes.first?.delay,
      111,
      "The reported delay is the core's answer to the one request that was made"
    )
  }

  /// The other half of the same contract: `.nativePing` never reaches the core, so nothing else is
  /// in a position to discount first-connection setup and ClashMax has to send the second probe
  /// itself. `73` is the second of the two seeded results.
  func testUnifiedNativePingProbesTwiceAndReportsTheSecondResult() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try "proxies:\n  - { name: Japan, type: vless, server: jp.example, port: 443 }\n"
      .write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true, serverHost: "jp.example", serverPort: 443)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 99)
    let pingTester = RecordingPingTester(results: [111, 73])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      pingTester: pingTester,
      defaults: Self.makeIsolatedDefaults()
    )
    await model.waitForProfilePreviewRefresh()
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: true)
    model.proxyGroups = [group]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: group.nodes[0])

    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 73 }

    let pingRequestCount = await pingTester.requestCount()
    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(pingRequestCount, 2)
    XCTAssertEqual(delayRequestCount, 0, "Native ping never reaches the core")
  }

  func testNativePingDelayUsesNodeServerHost() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try "proxies:\n  - { name: Japan, type: vless, server: jp.example, port: 443 }\n"
      .write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true, serverHost: "jp.example", serverPort: 443)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 99)
    let pingTester = RecordingPingTester(results: [44])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      pingTester: pingTester,
      defaults: Self.makeIsolatedDefaults()
    )
    await model.waitForProfilePreviewRefresh()
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: false)
    model.proxyGroups = [group]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: group.nodes[0])

    await waitUntil { await pingTester.requestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 44 }

    let requestedHosts = await pingTester.hosts()
    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(requestedHosts, ["jp.example"])
    XCTAssertEqual(delayRequestCount, 0)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 44)
  }

  func testNativePingDelayUsesPreviewServerHostWhenRuntimeOmitsEndpoint() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - { name: '[Hy2]HK Hysteria', type: hysteria2, server: example.com, port: 23006, password: password }
    proxy-groups:
      - { name: Elite, type: select, proxies: ['[Hy2]HK Hysteria', DIRECT] }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let runtimeGroup = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "[Hy2]HK Hysteria",
      nodes: [ProxyNode(name: "[Hy2]HK Hysteria", type: "Hysteria2", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [runtimeGroup], testDelayResult: 99)
    let pingTester = RecordingPingTester(results: [51])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      pingTester: pingTester,
      defaults: Self.makeIsolatedDefaults()
    )
    await model.waitForProfilePreviewRefresh()
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: false)
    model.proxyGroups = [runtimeGroup]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: runtimeGroup.nodes[0])

    await waitUntil { await pingTester.requestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 51 }
    // The measured delay lands one turn before the reload that republishes the node
    // with its resolved endpoint, so the host/port assertions below need their own wait.
    await waitUntil { model.proxyGroups.first?.nodes.first?.serverHost != nil }

    let requestedHosts = await pingTester.hosts()
    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(requestedHosts, ["example.com"])
    XCTAssertEqual(delayRequestCount, 0)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.serverHost, "example.com")
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.serverPort, 23006)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 51)
  }

  func testNativePingDelayUsesProviderServerHostWhenRuntimeOmitsEndpoint() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxy-providers:
      Remote:
        type: http
        url: https://sub.example/profile
        path: ./remote.yaml
    proxy-groups:
      - { name: Elite, type: select, use: [Remote] }
    rules:
      - MATCH,Elite
    """.write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let runtimeGroup = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "[Hy2]HK Hysteria",
      nodes: [ProxyNode(name: "[Hy2]HK Hysteria", type: "Hysteria2", delay: nil, isSelectable: true)]
    )
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: "HTTP",
      updatedAt: nil,
      proxies: [
        ProxyNode(
          name: "[Hy2]HK Hysteria",
          type: "Hysteria2",
          delay: nil,
          isSelectable: true,
          serverHost: "provider.example",
          serverPort: 443
        ),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [runtimeGroup],
      proxyProvidersResponse: [provider],
      testDelayResult: 99
    )
    let pingTester = RecordingPingTester(results: [62])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      pingTester: pingTester,
      defaults: Self.makeIsolatedDefaults()
    )
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: false)

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.reloadRuntimeData()

    await waitUntil { model.proxyGroups.first?.nodes.first?.serverHost != nil }

    let node = try XCTUnwrap(model.proxyGroups.first?.nodes.first)
    model.testDelay(for: node)

    await waitUntil { await pingTester.requestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.nodes.first?.delay == 62 }

    let requestedHosts = await pingTester.hosts()
    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(requestedHosts, ["provider.example"])
    XCTAssertEqual(delayRequestCount, 0)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.serverHost, "provider.example")
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.serverPort, 443)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 62)
  }

  func testNativePingDelayRequiresNodeServerHost() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let group = ProxyGroup(
      name: "Elite",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 99)
    let pingTester = RecordingPingTester(results: [44])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client,
      pingTester: pingTester,
      defaults: Self.makeIsolatedDefaults()
    )
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: false)
    model.proxyGroups = [group]

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.testDelay(for: group.nodes[0])

    await waitUntil { model.appNotice != nil }

    model.runtimeData.flushPendingLogs()

    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertTrue(model.appNotice?.message.contains("Japan") == true)
    XCTAssertTrue(model.logs.contains { entry in
      entry.level == "warn" && entry.message.contains("Native ping needs a server host")
    })
    let pingRequestCount = await pingTester.requestCount()
    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(pingRequestCount, 0)
    XCTAssertEqual(delayRequestCount, 0)
  }

  func testReloadRuntimeDataIncludesProxyProvidersAndConnections() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: "HTTP",
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
      proxies: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let ruleProvider = RuleProvider(
      name: "RemoteRules",
      type: "http",
      vehicleType: "HTTP",
      behavior: "domain",
      format: "yaml",
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
      ruleCount: 12
    )
    let connection = ConnectionSnapshot(
      id: "conn-1",
      network: "tcp",
      host: "example.com",
      upload: 4,
      download: 8,
      chain: ["Proxy", "Japan"],
      rule: "MATCH",
      startedAt: nil
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(
          name: "Proxy",
          type: "select",
          selected: "Japan",
          nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
        ),
      ],
      proxyProvidersResponse: [provider],
      ruleProvidersResponse: [ruleProvider],
      connectionsResponse: [connection],
      testDelayResult: 73
    )
    let model = AppModel(paths: paths, profileStore: store, coreController: controller, apiClient: client)

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.reloadRuntimeData()

    await waitUntil { !model.proxyProviders.isEmpty && !model.ruleProviders.isEmpty && !model.connections.isEmpty }

    XCTAssertEqual(model.proxyProviders, [provider])
    XCTAssertEqual(model.ruleProviders, [ruleProvider])
    XCTAssertEqual(model.connections, [connection])
  }

  func testRuntimeDataLoadingTracksInFlightReload() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResult: 73,
      proxyGroupsDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)

    XCTAssertFalse(model.runtimeDataLoading)

    model.reloadRuntimeData()

    await waitUntil { model.runtimeDataLoading }

    XCTAssertTrue(model.runtimeDataLoading)

    for _ in 0..<160 where model.runtimeDataLoading {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertFalse(model.runtimeDataLoading)
    XCTAssertEqual(model.proxyGroups, [group])
  }

  func testRuntimeDataLoadingClearsWhenReloadCannotRun() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(
          name: "Proxy",
          type: "select",
          selected: "Japan",
          nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
        ),
      ],
      testDelayResult: 73,
      proxyGroupsDelayNanoseconds: 200_000_000
    )
    let model = AppModel(paths: paths, profileStore: store, coreController: controller, apiClient: client)

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.reloadRuntimeData()

    await waitUntil { model.runtimeDataLoading }

    XCTAssertTrue(model.runtimeDataLoading)

    _ = await controller.stop()
    model.reloadRuntimeData()

    XCTAssertFalse(model.runtimeDataLoading)
    XCTAssertTrue(model.proxyGroups.isEmpty)
  }

  func testRuntimeDataLoadingClearsWhenRuntimeActionsAreCancelled() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(
          name: "Proxy",
          type: "select",
          selected: "Japan",
          nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
        ),
      ],
      testDelayResult: 73,
      proxyGroupsDelayNanoseconds: 200_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)

    model.reloadRuntimeData()

    await waitUntil { model.runtimeDataLoading }

    XCTAssertTrue(model.runtimeDataLoading)

    _ = await model.prepareForTermination()

    XCTAssertFalse(model.runtimeDataLoading)
  }

  func testProviderHealthAndConnectionCloseUseRuntimeAPI() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let provider = ProxyProvider(
      name: "Remote/sub",
      type: "http",
      vehicleType: "HTTP",
      updatedAt: nil,
      proxies: []
    )
    let connection = ConnectionSnapshot(
      id: "abc/123",
      network: "tcp",
      host: "example.com",
      upload: 4,
      download: 8,
      chain: ["Proxy"],
      rule: nil,
      startedAt: nil
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [provider],
      connectionsResponse: [],
      testDelayResult: 73
    )
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      apiClient: client
    )

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.connections = [connection]

    model.healthCheckProvider(provider)
    model.closeConnection(connection)

    for _ in 0..<80 {
      let healthCheckCount = await client.healthCheckRequestCount()
      let closedConnectionIDs = await client.closedConnectionIDs()
      if healthCheckCount > 0,
         !closedConnectionIDs.isEmpty,
         model.closingConnectionIDs.isEmpty,
         model.connections.isEmpty
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let healthCheckProviders = await client.healthCheckProviders()
    let closedConnectionIDs = await client.closedConnectionIDs()
    XCTAssertEqual(healthCheckProviders, ["Remote/sub"])
    XCTAssertEqual(closedConnectionIDs, ["abc/123"])
    XCTAssertTrue(model.connections.isEmpty)

    model.connections = [connection]
    model.closeAllRuntimeConnections()

    for _ in 0..<80 {
      let closeAllRequestCount = await client.closeAllRequestCount()
      if closeAllRequestCount > 0, !model.closingAllConnections, model.connections.isEmpty {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let closeAllRequestCount = await client.closeAllRequestCount()
    XCTAssertEqual(closeAllRequestCount, 1)
    XCTAssertTrue(model.connections.isEmpty)
  }

  func testRuntimeModeUpdatesUseLatestRequestOnly() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73,
      modeUpdateDelayNanoseconds: 60_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)

    model.setMode(.global)
    model.setMode(.direct)

    try? await Task.sleep(nanoseconds: 120_000_000)

    let modes = await client.updatedModes()
    XCTAssertEqual(modes, [.direct])
  }

  func testRuntimeIPv6TogglePatchesRunningCore() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client)

    model.setIPv6Enabled(true)

    for _ in 0..<20 {
      let values = await client.ipv6UpdateValues()
      if values == [true] {
        break
      }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let values = await client.ipv6UpdateValues()
    XCTAssertEqual(values, [true])
  }

  func testRuntimeIPv6ToggleReloadsManagedDNSConfig() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client)
    var overrides = model.overrides
    overrides.dnsEnabled = true
    model.overrides = overrides

    model.setIPv6Enabled(true)

    for _ in 0..<40 {
      let paths = await client.reloadRequestPaths()
      if !paths.isEmpty {
        break
      }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let reloadPaths = await client.reloadRequestPaths()
    let configPath = try XCTUnwrap(reloadPaths.first)
    let output = try String(contentsOfFile: configPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let ipv6Updates = await client.ipv6UpdateValues()
    let reloadForces = await client.reloadRequestForces()

    XCTAssertEqual(ipv6Updates, [])
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(yaml["ipv6"] as? Bool, true)
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["ipv6"] as? Bool, true)
  }

  func testRuntimeStreamsReconnectAndClearStaleTrafficSample() async throws {
    let client = ScriptedRuntimeStreamController()
    let model = try await makeRunningRuntimeModel(
      client: client,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe()
    )

    model.setLogLevel("debug")
    for _ in 0..<500 {
      if client.subscriptionCounts() == [1, 1, 1],
         client.connectionRequestCount() >= 1,
         !model.runtimeDataLoading,
         model.runtimeSettingsApplyState == .idle
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(client.subscriptionCounts(), [1, 1, 1])
    XCTAssertGreaterThanOrEqual(client.connectionRequestCount(), 1)
    XCTAssertFalse(model.runtimeDataLoading)
    XCTAssertTrue(client.yieldTraffic(TrafficSample(upload: 11, download: 22), subscription: 0))
    XCTAssertTrue(client.yieldLog(LogEntry(level: "info", message: "first stream"), subscription: 0))
    XCTAssertTrue(client.yieldConnections([], totals: TrafficTotals(upload: 700, download: 9_000), subscription: 0))

    for _ in 0..<300 {
      model.runtimeData.flushPendingLogs()
      if model.trafficSample == TrafficSample(upload: 11, download: 22),
         model.logs.contains(where: { $0.message == "first stream" }),
         model.runtimeData.trafficTotals == TrafficTotals(upload: 700, download: 9_000)
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(model.trafficSample, TrafficSample(upload: 11, download: 22))
    XCTAssertTrue(model.logs.contains { $0.message == "first stream" })
    XCTAssertEqual(model.runtimeData.trafficTotals, TrafficTotals(upload: 700, download: 9_000))

    client.finishTraffic(subscription: 0)
    client.failLog(subscription: 0)
    client.finishConnections(subscription: 0)

    for _ in 0..<300 where model.trafficSample != .zero || model.runtimeData.trafficTotals != nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertEqual(model.trafficSample, .zero)
    XCTAssertNil(model.runtimeData.trafficTotals, "A dropped connection stream must not keep the old core's totals")

    for _ in 0..<1_500 where client.subscriptionCounts() != [2, 2, 2] {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertEqual(client.subscriptionCounts(), [2, 2, 2])
    XCTAssertEqual(client.requestedLogLevels(), ["debug", "debug"])
    XCTAssertEqual(client.requestedConnectionIntervals(), [1_000, 1_000])

    XCTAssertTrue(client.yieldTraffic(TrafficSample(upload: 33, download: 44), subscription: 1))
    XCTAssertTrue(client.yieldLog(LogEntry(level: "warn", message: "reconnected stream"), subscription: 1))
    XCTAssertTrue(client.yieldConnections(
      [Self.streamConnection(id: "second")],
      totals: TrafficTotals(upload: 5, download: 6),
      subscription: 1
    ))

    for _ in 0..<300 {
      model.runtimeData.flushPendingLogs()
      if model.trafficSample == TrafficSample(upload: 33, download: 44),
         model.logs.contains(where: { $0.message == "reconnected stream" }),
         model.connections.map(\.id) == ["second"],
         model.runtimeData.trafficTotals == TrafficTotals(upload: 5, download: 6)
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(model.trafficSample, TrafficSample(upload: 33, download: 44))
    XCTAssertTrue(model.logs.contains { $0.message == "reconnected stream" })
    XCTAssertEqual(model.connections.map(\.id), ["second"])
    XCTAssertEqual(model.runtimeData.trafficTotals, TrafficTotals(upload: 5, download: 6), "A restarted core's totals start over")

    _ = await model.prepareForTermination()
  }

  func testDelayedRESTConnectionsCannotOverwriteANewerStreamReport() async throws {
    try await assertDelayedRESTConnectionsRespectStream(disconnect: false)
  }

  func testDelayedRESTConnectionsCannotRestoreTotalsAfterStreamDisconnect() async throws {
    try await assertDelayedRESTConnectionsRespectStream(disconnect: true)
  }

  private func assertDelayedRESTConnectionsRespectStream(disconnect: Bool) async throws {
    let client = ScriptedRuntimeStreamController()
    let model = try await makeRunningRuntimeModel(
      client: client,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe()
    )
    model.setLogLevel("debug")
    await waitUntil {
      client.subscriptionCounts() == [1, 1, 1] && !model.runtimeDataLoading
        && model.runtimeSettingsApplyState == .idle
    }
    XCTAssertEqual(client.subscriptionCounts(), [1, 1, 1])
    client.holdNextConnectionRequest()
    model.reloadRuntimeData()
    await waitUntil { client.hasHeldConnectionRequest() }
    XCTAssertTrue(client.hasHeldConnectionRequest())

    let totals = TrafficTotals(upload: 900, download: 12_000)
    XCTAssertTrue(client.yieldConnections([Self.streamConnection(id: "newer")], totals: totals, subscription: 0))
    await waitUntil { model.connections.map(\.id) == ["newer"] }
    XCTAssertEqual(model.runtimeData.trafficTotals, totals)
    if disconnect {
      client.finishConnections(subscription: 0)
      await waitUntil { model.runtimeData.trafficTotals == nil }
      XCTAssertNil(model.runtimeData.trafficTotals)
    }
    client.releaseConnectionRequest()
    await waitUntil { !model.runtimeDataLoading }

    XCTAssertEqual(model.connections.map(\.id), ["newer"], "A late REST snapshot must not resurrect older connection state")
    XCTAssertEqual(model.runtimeData.trafficTotals, disconnect ? nil : totals, "A late REST response must respect newer stream events")
    _ = await model.prepareForTermination()
  }

  func testRuntimeStreamReplacementRejectsOldGenerationAndStopPreventsReconnect() async throws {
    let client = ScriptedRuntimeStreamController()
    let model = try await makeRunningRuntimeModel(
      client: client,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe()
    )

    model.setLogLevel("debug")
    for _ in 0..<500 {
      if client.subscriptionCounts() == [1, 1, 1],
         client.connectionRequestCount() >= 1,
         !model.runtimeDataLoading,
         model.runtimeSettingsApplyState == .idle
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertEqual(client.subscriptionCounts(), [1, 1, 1])
    XCTAssertGreaterThanOrEqual(client.connectionRequestCount(), 1)
    XCTAssertFalse(model.runtimeDataLoading)

    model.setLogLevel("warn")
    for _ in 0..<500 {
      if client.subscriptionCounts() == [2, 2, 2],
         client.firstGenerationWasTerminated(),
         client.connectionRequestCount() >= 2,
         !model.runtimeDataLoading,
         model.runtimeSettingsApplyState == .idle
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(client.subscriptionCounts(), [2, 2, 2])
    XCTAssertTrue(client.firstGenerationWasTerminated())
    XCTAssertGreaterThanOrEqual(client.connectionRequestCount(), 2)
    XCTAssertFalse(model.runtimeDataLoading)
    XCTAssertFalse(client.yieldTraffic(TrafficSample(upload: 999, download: 999), subscription: 0))
    XCTAssertFalse(client.yieldLog(LogEntry(level: "error", message: "old generation"), subscription: 0))
    XCTAssertFalse(client.yieldConnections([Self.streamConnection(id: "old")], subscription: 0))

    XCTAssertTrue(client.yieldTraffic(TrafficSample(upload: 55, download: 66), subscription: 1))
    XCTAssertTrue(client.yieldLog(LogEntry(level: "info", message: "current generation"), subscription: 1))
    XCTAssertTrue(client.yieldConnections([Self.streamConnection(id: "current")], subscription: 1))

    for _ in 0..<300 {
      model.runtimeData.flushPendingLogs()
      if model.trafficSample == TrafficSample(upload: 55, download: 66),
         model.logs.contains(where: { $0.message == "current generation" }),
         model.connections.map(\.id) == ["current"]
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(model.trafficSample, TrafficSample(upload: 55, download: 66))
    XCTAssertFalse(model.logs.contains { $0.message == "old generation" })
    XCTAssertTrue(model.logs.contains { $0.message == "current generation" })
    XCTAssertEqual(model.connections.map(\.id), ["current"])

    client.finishTraffic(subscription: 1)
    for _ in 0..<300 where model.trafficSample != .zero {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTAssertEqual(model.trafficSample, .zero)
    XCTAssertFalse(client.logAndConnectionWereTerminated(subscription: 1))

    model.stop()
    for _ in 0..<1_000 {
      if !model.isCoreRunning,
         !model.systemProxyEnabled,
         !model.needsTerminationCleanup,
         client.logAndConnectionWereTerminated(subscription: 1)
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    try? await Task.sleep(nanoseconds: 1_600_000_000)

    XCTAssertEqual(client.subscriptionCounts(), [2, 2, 2])
    XCTAssertFalse(model.needsTerminationCleanup)
    XCTAssertTrue(client.logAndConnectionWereTerminated(subscription: 1))
    XCTAssertFalse(client.yieldLog(
      LogEntry(level: "error", message: "late stopped generation"),
      subscription: 1
    ))
    XCTAssertFalse(client.yieldConnections(
      [Self.streamConnection(id: "late-stopped")],
      subscription: 1
    ))
    model.runtimeData.flushPendingLogs()
    XCTAssertEqual(model.trafficSample, .zero)
    XCTAssertTrue(model.trafficHistory.isEmpty)
    XCTAssertFalse(model.logs.contains { $0.message == "late stopped generation" })
    XCTAssertTrue(model.connections.isEmpty)

    _ = await model.prepareForTermination()
  }

  func testRunningRuntimeSettingsApplyReloadsRuntimeAndMovesSystemProxyUsingAppliedSnapshot() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 73)
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let proxyReadiness = RecordingProxyPortReadinessProbe()
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let defaults = try Self.makeIsolatedDefaults()
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      proxyPortReadinessProbe: proxyReadiness,
      apiClient: client,
      defaults: defaults
    )
    var proxySettings = SystemProxySettings.default
    proxySettings.guardEnabled = true
    model.systemProxySettings = proxySettings
    model.systemProxyEnabled = true

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.setMixedPort(17_891)
    model.setAllowLAN(true)
    model.setDNSOverrideEnabled(true)
    model.setLogLevel("debug")

    for _ in 0..<120 {
      let paths = await client.reloadRequestPaths()
      if !paths.isEmpty,
         commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 17891"),
         model.settings.appliedRuntimeSettingsSnapshot?.overrides.mixedPort == 17_891,
         model.runtimeSettingsApplyState == .idle
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let reloadPaths = await client.reloadRequestPaths()
    let reloadPath = try XCTUnwrap(reloadPaths.last)
    let output = try String(contentsOfFile: reloadPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(yaml["mixed-port"] as? Int, 17_891)
    XCTAssertEqual(yaml["allow-lan"] as? Bool, true)
    XCTAssertEqual(yaml["log-level"] as? String, "debug")
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.mixedPort, 17_891)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.allowLan, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.dnsEnabled, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.logLevel, "debug")
    XCTAssertEqual(model.runtimeSettingsApplyState, .idle)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 17891"))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setsecurewebproxy Wi-Fi 127.0.0.1 17891"))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setsocksfirewallproxy Wi-Fi 127.0.0.1 17891"))
    XCTAssertEqual(proxyReadiness.requests.last, ProxyPortReadinessRequest(host: "127.0.0.1", port: 17_891))
    XCTAssertEqual(reloaded.overrides.mixedPort, 17_891)
    XCTAssertTrue(reloaded.overrides.allowLan)
    XCTAssertEqual(reloaded.overrides.dnsEnabled, true)
    XCTAssertEqual(reloaded.overrides.logLevel, "debug")
  }

  func testRuntimeSettingsApplyFailureKeepsPreviousAppliedSnapshot() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73,
      reloadFailureMessage: "reload refused"
    )
    let model = try await makeRunningRuntimeModel(client: client)

    XCTAssertTrue(model.canControlRuntimeProxies)
    model.setDNSOverrideEnabled(true)
    model.setLogLevel("debug")

    for _ in 0..<120 {
      if case .failed = model.runtimeSettingsApplyState {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.dnsEnabled, nil)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.logLevel, "info")
    XCTAssertEqual(model.currentRuntimeOverrides.dnsEnabled, nil)
    XCTAssertEqual(model.currentRuntimeOverrides.logLevel, "info")
    guard case let .failed(message) = model.runtimeSettingsApplyState else {
      return XCTFail("Expected failed runtime settings apply state, got \(model.runtimeSettingsApplyState).")
    }
    XCTAssertTrue(message.contains("reload refused"))
    XCTAssertEqual(model.overrides.dnsEnabled, true)
    XCTAssertEqual(model.overrides.logLevel, "debug")
  }

  func testRuntimeSettingsReloadSuccessKeepsAppliedSnapshotWhenReadinessFails() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 73)
    let proxyReadiness = RecordingProxyPortReadinessProbe(
      result: .failure(AppError.helperResponse("proxy readiness refused"))
    )
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let defaults = try Self.makeIsolatedDefaults()
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(
        commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
      ),
      proxyPortReadinessProbe: proxyReadiness,
      apiClient: client,
      defaults: defaults
    )

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    model.setDNSOverrideEnabled(true)
    model.setLogLevel("debug")

    for _ in 0..<120 {
      let reloadPaths = await client.reloadRequestPaths()
      if !reloadPaths.isEmpty,
         case .appliedWithFollowUpFailure = model.runtimeSettingsApplyState
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let reloadPaths = await client.reloadRequestPaths()
    let reloadForces = await client.reloadRequestForces()
    let reloadPath = try XCTUnwrap(reloadPaths.last)
    let output = try String(contentsOfFile: reloadPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(yaml["log-level"] as? String, "debug")
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.dnsEnabled, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.logLevel, "debug")
    XCTAssertEqual(model.currentRuntimeOverrides.dnsEnabled, true)
    XCTAssertEqual(model.currentRuntimeOverrides.logLevel, "debug")
    guard case let .appliedWithFollowUpFailure(message) = model.runtimeSettingsApplyState else {
      return XCTFail("Expected post-reload failure state, got \(model.runtimeSettingsApplyState).")
    }
    XCTAssertTrue(message.contains("proxy readiness refused"))
    XCTAssertTrue(model.runtimeSettingsApplyStatusMessage?.contains("proxy readiness refused") == true)
    XCTAssertEqual(model.overrides.dnsEnabled, true)
    XCTAssertEqual(model.overrides.logLevel, "debug")
    XCTAssertEqual(reloaded.overrides.dnsEnabled, true)
    XCTAssertEqual(reloaded.overrides.logLevel, "debug")
    XCTAssertEqual(proxyReadiness.requests.last, ProxyPortReadinessRequest(host: "127.0.0.1", port: 7_890))
  }

  func testAppliedRuntimeSnapshotPersistsRecoveryValuesWithoutRuntimeSecret() throws {
    let defaults = try Self.makeIsolatedDefaults()
    let store = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )
    var overrides = store.overrides
    overrides.secret = "must-not-persist"
    overrides.tunEnabled = true

    store.recordAppliedRuntimeSettingsSnapshot(
      AppliedRuntimeSettingsSnapshot(
        overrides: overrides,
        proxyRoutingMode: .systemProxy,
        systemProxySettings: .default,
        networkExtensionRoutingSettings: .default,
        runtimeOwner: .user,
        appliedAt: Date()
      )
    )

    let persistedData = try XCTUnwrap(defaults.data(forKey: "io.github.clashmax.appliedRuntimeSettingsSnapshot"))
    let persistedString = try XCTUnwrap(String(data: persistedData, encoding: .utf8))
    XCTAssertFalse(persistedString.contains("must-not-persist"))

    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    let snapshot = try XCTUnwrap(reloaded.appliedRuntimeSettingsSnapshot)
    XCTAssertEqual(snapshot.overrides.mixedPort, overrides.mixedPort)
    XCTAssertEqual(snapshot.overrides.tunEnabled, true)
    XCTAssertEqual(snapshot.proxyRoutingMode, .systemProxy)
    XCTAssertEqual(snapshot.runtimeOwner, .user)
    XCTAssertNotEqual(snapshot.overrides.secret, "must-not-persist")
    XCTAssertNotEqual(reloaded.overrides.secret, "must-not-persist")
    XCTAssertFalse(reloaded.overrides.tunEnabled)
  }

  func testPersistedRuntimePreferencesApplyOnNextGeneratedRuntimeConfig() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let defaults = try Self.makeIsolatedDefaults()
    let first = AppModel(
      paths: paths,
      profileStore: store,
      defaults: defaults
    )
    first.overrides.mixedPort = 17_891
    first.overrides.allowLan = true
    first.overrides.dnsEnabled = true
    first.overrides.logLevel = "debug"
    first.setMode(.global)
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(
        commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
      ),
      defaults: defaults,
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )

    model.start()
    for _ in 0..<160 where launcher.launchCount < 1 || !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let runtimeConfigPath = try XCTUnwrap(launcher.launchedConfigPaths.last)
    let runtimeConfig = try String(contentsOfFile: runtimeConfigPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: runtimeConfig) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(model.overrides.mixedPort, 17_891)
    XCTAssertTrue(model.overrides.allowLan)
    XCTAssertEqual(model.overrides.dnsEnabled, true)
    XCTAssertEqual(model.overrides.logLevel, "debug")
    XCTAssertEqual(model.overrides.mode, .global)
    XCTAssertEqual(yaml["mixed-port"] as? Int, 17_891)
    XCTAssertEqual(yaml["allow-lan"] as? Bool, true)
    XCTAssertEqual(yaml["log-level"] as? String, "debug")
    XCTAssertEqual(yaml["mode"] as? String, "global")
    XCTAssertEqual(dns["enable"] as? Bool, true)
  }

  func testNetworkExtensionIPv6ToggleReloadsDNSCaptureConfig() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.proxyRoutingMode = .neProxy
    model.networkExtensionRoutingSettings = NetworkExtensionRoutingSettings(
      dnsCaptureEnabled: true,
      dnsFakeIPEnabled: false,
      systemDNSOverrideEnabled: false
    )

    model.setIPv6Enabled(true)

    for _ in 0..<40 {
      let paths = await client.reloadRequestPaths()
      if !paths.isEmpty {
        break
      }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    let reloadPaths = await client.reloadRequestPaths()
    let configPath = try XCTUnwrap(reloadPaths.first)
    let output = try String(contentsOfFile: configPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let ipv6Updates = await client.ipv6UpdateValues()
    let reloadForces = await client.reloadRequestForces()

    XCTAssertEqual(ipv6Updates, [])
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(yaml["ipv6"] as? Bool, true)
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["listen"] as? String, "127.0.0.1:1053")
    XCTAssertEqual(dns["ipv6"] as? Bool, true)
  }

  func testNetworkExtensionMixedPortChangeUsesCoordinatedRestartAndUpdatesAppliedSnapshot() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyReadiness = RecordingProxyPortReadinessProbe()
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let defaults = try Self.makeIsolatedDefaults()
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: proxyReadiness,
      defaults: defaults,
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") }
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where proxyManager.startConfigurations.count < 1 || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(proxyManager.startConfigurations.first?.socksPort, 7_890)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.mixedPort, 7_890)

    model.setMixedPort(17_891)

    for _ in 0..<3_000 {
      if proxyManager.startConfigurations.count >= 2, !model.startInFlight, model.runtimeSettingsApplyState == .idle {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertEqual(proxyManager.startConfigurations.count, 2)
    XCTAssertEqual(proxyManager.startConfigurations.last?.socksPort, 17_891)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.runtimeOwner, .networkExtension)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.mixedPort, 17_891)
    XCTAssertTrue(proxyReadiness.requests.contains(ProxyPortReadinessRequest(host: "127.0.0.1", port: 7_890)))
    XCTAssertTrue(proxyReadiness.requests.contains(ProxyPortReadinessRequest(host: "127.0.0.1", port: 17_891)))
    XCTAssertEqual(model.runtimeSettingsApplyState, .idle)
  }

  func testSelectingProxyUsesLatestRequestPerGroup() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Hong Kong", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(name: "Proxy", type: "select", selected: "Singapore", nodes: group.nodes),
      ],
      testDelayResult: 73,
      selectProxyDelaysNanoseconds: [120_000_000, 10_000_000]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.selectProxy(group: group, node: group.nodes[1])
    model.selectProxy(group: group, node: group.nodes[2])

    try? await Task.sleep(nanoseconds: 180_000_000)

    let selectedProxyRequests = await client.selectedProxyRequests()
    let selectedNode = try XCTUnwrap(model.proxyGroups.first?.selected)
    XCTAssertEqual(selectedProxyRequests, ["Proxy:Singapore"])
    XCTAssertEqual(selectedNode, "Singapore")
    XCTAssertEqual(model.previewSelections["Proxy"], "Singapore")
  }

  func testSelectingProxyCanCloseConnectionsUsingPreviousNodeChain() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let staleConnection = ConnectionSnapshot(
      id: "stale",
      network: "tcp",
      host: "old.example",
      upload: 0,
      download: 0,
      chain: ["Japan", "Proxy", "Streaming"],
      rule: nil,
      startedAt: nil
    )
    let currentConnection = ConnectionSnapshot(
      id: "current",
      network: "tcp",
      host: "new.example",
      upload: 0,
      download: 0,
      chain: ["Singapore", "Proxy"],
      rule: nil,
      startedAt: nil
    )
    var otherGroupConnection = staleConnection
    otherGroupConnection.id = "other"
    otherGroupConnection.chain = ["Japan", "Other"]
    var earlierConnection = staleConnection
    earlierConnection.id = "earlier"
    earlierConnection.chain = ["Seoul", "Proxy"]
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(name: "Proxy", type: "select", selected: "Singapore", nodes: group.nodes),
      ],
      connectionsResponse: [staleConnection, earlierConnection, currentConnection, otherGroupConnection],
      testDelayResult: 73
    )
    let first = Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: Date())
    let second = Self.makePublicIPInfo(ip: "198.51.100.9", fetchedAt: Date())
    let model = try await makeRunningRuntimeModel(
      client: client, initialProxyGroups: [group], publicIPInfoClient: RecordingPublicIPInfoFetcher(infos: [first, second])
    )
    model.updateProxyPageSettings { $0.closesOldConnectionsAfterSwitch = true }
    model.refreshPublicIPInfo()
    try await Self.waitForPublicIPInfo(model, expectedIP: first.ipAddress)
    model.selectProxy(group: group, node: group.nodes[1])

    await waitUntil { Set(model.connections.map(\.id)) == ["current", "other"] && model.closingConnectionIDs.isEmpty }

    let selectedProxyRequests = await client.selectedProxyRequests()
    let closedConnectionIDs = await client.closedConnectionIDs()
    XCTAssertEqual(selectedProxyRequests, ["Proxy:Singapore"])
    XCTAssertEqual(Set(closedConnectionIDs), ["stale", "earlier"])
    XCTAssertFalse(model.connections.contains(where: { $0.id == "stale" }))
    XCTAssertTrue(model.connections.contains(where: { $0.id == "current" }))
    XCTAssertTrue(model.connections.contains(where: { $0.id == "other" }))
    try await Self.waitForPublicIPInfo(model, expectedIP: second.ipAddress)
  }

  func testSelectingAutomaticProxyGroupDoesNotCallRuntimeAPI() async throws {
    let group = ProxyGroup(
      name: "Auto",
      type: "url-test",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 73)
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.selectProxy(group: group, node: group.nodes[1])

    let selectedProxyRequestCount = await client.selectedProxyRequestCount()
    XCTAssertEqual(selectedProxyRequestCount, 0)
    XCTAssertEqual(model.proxyGroups.first?.selected, "Japan")
    XCTAssertEqual(model.lastError, "Auto is managed automatically by Mihomo.")
    XCTAssertNil(model.previewSelections["Auto"])
  }

  func testSelectingProxyInPreviewRuntimePersistsAndCallsRuntimeAPI() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(name: "Proxy", type: "select", selected: "DIRECT", nodes: group.nodes),
      ],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])
    model.previewRuntimeActive = true

    model.selectProxy(group: group, node: group.nodes[1])

    XCTAssertNil(model.previewSelections["Proxy"])
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "Japan")
    await waitUntil { !model.proxySelectionInFlightGroups.contains(group.id) }

    let selectedProxyRequests = await client.selectedProxyRequests()
    XCTAssertEqual(selectedProxyRequests, ["Proxy:DIRECT"])
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "DIRECT")
    XCTAssertEqual(model.previewSelections["Proxy"], "DIRECT")
  }

  func testFailedPreviewSelectionDoesNotCreateAPreference() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResult: 73,
      selectProxyFailureMessage: "switch refused"
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])
    model.previewRuntimeActive = true

    model.selectProxy(group: group, node: group.nodes[1])

    await waitUntil { model.lastError != nil }

    XCTAssertEqual(model.proxyGroups.first?.selected, "Japan")
    XCTAssertNil(model.previewSelections["Proxy"])
    XCTAssertEqual(model.lastError, "switch refused")
  }

  func testSelectingProxyInRuntimePersistsSelectionAfterSuccessfulAPIRequest() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [
        ProxyGroup(name: "Proxy", type: "select", selected: "DIRECT", nodes: group.nodes),
      ],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.selectProxy(group: group, node: group.nodes[1])

    await waitUntil { await client.selectedProxyRequestCount() != 0 }
    await waitUntil { model.proxyGroups.first?.selected == "DIRECT" }

    let selectedProxyRequests = await client.selectedProxyRequests()
    XCTAssertEqual(selectedProxyRequests, ["Proxy:DIRECT"])
    XCTAssertEqual(model.proxyGroups.first?.selected, "DIRECT")
    XCTAssertEqual(model.previewSelections["Proxy"], "DIRECT")
  }

  func testIntentSelectionRequiresMatchingReadbackBeforePersisting() async throws {
    let nodes = ["Japan", "DIRECT", "Returned"].map {
      ProxyNode(name: $0, type: "direct", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "Selector", selected: "Japan", nodes: nodes)
    var actual = group
    actual.selected = "Returned"
    let client = RecordingMihomoController(proxyGroupsResponse: [actual], testDelayResult: 0)
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])
    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    model.previewSelections = ["Proxy": "Japan"]
    model.proxyPreview.saveSelections(for: profileID)

    do {
      try await model.selectProxyForIntent(groupName: "Proxy", nodeName: "DIRECT")
      XCTFail("The controller accepted the request but still reports another member.")
    } catch {
      let requests = await client.selectedProxyRequests()
      XCTAssertEqual(requests, ["Proxy:DIRECT"])
    }
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "Returned")
    XCTAssertEqual(model.previewSelections["Proxy"], "Japan")
    XCTAssertEqual(model.proxyPreview.backupSelections()[profileID.uuidString]?["Proxy"], "Japan")
  }

  func testCompletingSelectionAfterProfileChangeDoesNotWriteToNewProfile() async throws {
    let group = ProxyGroup(name: "Proxy", type: "Selector", selected: "Japan", nodes: [
      ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true),
      ProxyNode(name: "DIRECT", type: "direct", delay: nil, isSelectable: true),
    ])
    var confirmed = group
    confirmed.selected = "DIRECT"
    let client = RecordingMihomoController(proxyGroupsResponse: [confirmed], testDelayResult: 0)
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])
    let store = model.profileStore
    let original = try XCTUnwrap(store.activeProfile)
    await client.onNextSelection {
      _ = try await store.importLocalConfig(from: URL(fileURLWithPath: original.originalConfigPath))
    }

    do {
      try await model.selectProxyForIntent(groupName: group.name, nodeName: "DIRECT")
      XCTFail("Selection for the previous profile must not report success.")
    } catch is CancellationError {}

    let requests = await client.selectedProxyRequests()
    XCTAssertEqual(requests, ["Proxy:DIRECT"])
    let nextID = try XCTUnwrap(store.activeProfileID)
    XCTAssertNotEqual(nextID, original.id)
    XCTAssertNil(model.proxyPreview.backupSelections()[nextID.uuidString])
    XCTAssertNil(model.previewSelections["Proxy"])
    XCTAssertTrue(model.visibleProxyGroups.isEmpty)
    XCTAssertNil(model.lastError)
  }

  func testHotReloadRestoresProviderSelectionOnceAndSubsequentRefreshShowsCoreSelection() async throws {
    let group = ProxyGroup(name: "Proxy", type: "Selector", selected: "Japan", nodes: [
      ProxyNode(name: "Japan", type: "direct", delay: nil, isSelectable: true),
      ProxyNode(name: "Provider: Remote", type: "provider", delay: nil, isSelectable: false, providerName: "Remote"),
    ])
    let provider = ProxyProvider(name: "Remote", type: "http", vehicleType: nil, updatedAt: nil, proxies: [
      ProxyNode(name: "Provider Node", type: "vless", delay: nil, isSelectable: true),
    ])
    var confirmed = group
    confirmed.selected = "Provider Node"
    let client = RecordingMihomoController(proxyGroupsResponses: [[group], [confirmed]], proxyProvidersResponse: [provider], testDelayResults: [0])
    let model = try await makeRunningRuntimeModel(client: client, proxyPortReadinessProbe: RecordingProxyPortReadinessProbe())
    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    model.previewSelections = ["Proxy": "Provider Node"]
    model.proxyPreview.saveSelections(for: profileID)

    model.setLogLevel("debug")
    await waitUntil { model.proxyGroups.first?.selected == "Provider Node" && !model.runtimeDataLoading }

    let reloads = await client.reloadRequestPaths()
    let restoreRequests = await client.selectedProxyRequests()
    let reads = await client.proxyGroupsRequestCount()
    XCTAssertEqual(reloads.count, 1)
    XCTAssertEqual(restoreRequests, ["Proxy:Provider Node"])
    XCTAssertGreaterThanOrEqual(reads, 2)
    XCTAssertEqual(model.proxyPreview.backupSelections()[profileID.uuidString]?["Proxy"], "Provider Node")

    await client.setProxyGroupsResponse([group])
    model.reloadRuntimeData()
    await waitUntil { !model.runtimeDataLoading }

    let allRequests = await client.selectedProxyRequests()
    XCTAssertEqual(allRequests, restoreRequests)
    XCTAssertEqual(model.visibleProxyGroups.first?.selected, "Japan")
    XCTAssertEqual(model.previewSelections["Proxy"], "Provider Node")
  }

  func testDelayTestingKeepsLatestResultForSameNode() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [111, 73],
      testDelayDelaysNanoseconds: [120_000_000, 10_000_000]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(for: group.nodes[0])
    await waitUntil { await client.delayRequestCount() != 0 }
    model.testDelay(for: group.nodes[0])

    try? await Task.sleep(nanoseconds: 180_000_000)

    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
  }

  func testDelayTestingKeepsLatestResultForSameNodeWithDifferentURLs() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let slowURL = try XCTUnwrap(URL(string: "https://slow.example.com/delay"))
    let fastURL = try XCTUnwrap(URL(string: "https://fast.example.com/delay"))
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [111, 73],
      testDelayDelaysNanoseconds: [120_000_000, 10_000_000]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group, for: group.nodes[0], testURL: slowURL)
    await waitUntil { await client.delayRequestCount() != 0 }
    model.testDelay(in: group, for: group.nodes[0], testURL: fastURL)

    try? await Task.sleep(nanoseconds: 180_000_000)

    let delayRequestURLs = await client.delayRequestURLs()
    XCTAssertEqual(delayRequestURLs, [slowURL, fastURL])
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
  }

  func testDelayTestingUsesGroupAwareKeysForDuplicateNodeNames() async throws {
    let groupA = ProxyGroup(
      name: "Proxy A",
      type: "select",
      selected: "Shared",
      nodes: [ProxyNode(name: "Shared", type: "vless", delay: nil, isSelectable: true)]
    )
    let groupB = ProxyGroup(
      name: "Proxy B",
      type: "select",
      selected: "Shared",
      nodes: [ProxyNode(name: "Shared", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [groupA, groupB],
      testDelayResults: [101, 202]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [groupA, groupB])

    model.testDelay(in: groupA, for: groupA.nodes[0])
    model.testDelay(in: groupB, for: groupB.nodes[0])

    await waitUntil { await client.delayRequestCount() >= 2 }
    for _ in 0..<50 where model.proxyGroups.compactMap({ $0.nodes.first?.delay }).count < 2 {
      await Task.yield()
    }

    let duplicateNameDelayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(duplicateNameDelayRequestCount, 2)
    XCTAssertEqual(model.proxyGroups.first(where: { $0.name == "Proxy A" })?.nodes.first?.delay, 101)
    XCTAssertEqual(model.proxyGroups.first(where: { $0.name == "Proxy B" })?.nodes.first?.delay, 202)
  }

  func testCustomDelayURLStateSurvivesRuntimeReload() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let customURL = try XCTUnwrap(URL(string: "https://example.com/custom-delay"))
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[group], [group]],
      testDelayResults: [73]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group, for: group.nodes[0], testURL: customURL)

    for _ in 0..<80 {
      let requestCount = await client.proxyGroupsRequestCount()
      if requestCount > 0, !model.runtimeDataLoading {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let delayRequestURLs = await client.delayRequestURLs()
    XCTAssertEqual(delayRequestURLs, [customURL])
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.resolvedDelayState, .measured(73))
  }

  func testGroupDelayTestingRunsSelectableNodesInGroup() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Provider: remote", type: "provider", delay: nil, isSelectable: false),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group)

    await waitUntil { await client.delayRequestCount() >= 2 }

    let groupDelayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(groupDelayRequestCount, 2)
    XCTAssertEqual(model.proxyGroups.first?.nodes[0].delay, 73)
    XCTAssertEqual(model.proxyGroups.first?.nodes[1].delay, 88)
    XCTAssertNil(model.proxyGroups.first?.nodes[2].delay)
  }

  func testBatchDelayTestingRunsAllVisibleSelectableNodesWithPerGroupCustomURLs() async throws {
    let groupA = ProxyGroup(
      name: "Proxy A",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Provider: remote", type: "provider", delay: nil, isSelectable: false),
      ]
    )
    let groupB = ProxyGroup(
      name: "Proxy B",
      type: "select",
      selected: "US",
      nodes: [
        ProxyNode(name: "US", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [groupA, groupB],
      testDelayResults: [73, 88, 99]
    )
    let defaults = try Self.makeIsolatedDefaults()
    let model = try await makeRunningRuntimeModel(
      client: client,
      initialProxyGroups: [groupA, groupB],
      defaults: defaults
    )
    model.updateProxyPageSettings { settings in
      settings.setCustomDelayTestURLText("https://a.example.com/delay", forGroupName: "Proxy A")
      settings.setCustomDelayTestURLText("https://b.example.com/delay", forGroupName: "Proxy B")
    }

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 3 }

    let delayRequestProxies = await client.delayRequestProxies()
    let delayRequestURLs = await client.delayRequestURLs()
    XCTAssertEqual(delayRequestProxies.sorted(), ["Japan", "Singapore", "US"])
    XCTAssertEqual(delayRequestURLs.filter { $0.absoluteString == "https://a.example.com/delay" }.count, 2)
    XCTAssertEqual(delayRequestURLs.filter { $0.absoluteString == "https://b.example.com/delay" }.count, 1)
    XCTAssertEqual(model.proxyDelayBatchProgress?.succeeded, 3)
    XCTAssertEqual(model.proxyDelayBatchProgress?.failureCount, 0)
    XCTAssertNil(model.proxyGroups.first(where: { $0.name == "Proxy A" })?.nodes[2].delay)
  }

  func testBatchDelayTestingClassifiesFailures() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Timeout", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Controller", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Broken", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[group]],
      testDelayResults: [73, 0, 0, 0],
      testDelayFailureMessages: [
        nil,
        "request timed out",
        "Could not connect to the server.",
        "provider failed",
      ]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 4 }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 1)
    XCTAssertEqual(progress.timedOut, 1)
    XCTAssertEqual(progress.failed, 2)
    XCTAssertEqual(Set(progress.failures.map(\.kind)), [.timeout, .controllerUnavailable, .other])
    let states = try XCTUnwrap(model.proxyGroups.first?.nodes.map(\.resolvedDelayState))
    XCTAssertEqual(states.filter { $0 == .measured(73) }.count, 1)
    XCTAssertEqual(states.filter { $0 == .timeout }.count, 1)
    XCTAssertTrue(states.contains { state in
      if case .error = state { return true }
      return false
    })
    model.runtimeData.flushPendingLogs()
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertTrue(model.appNotice?.message.contains("3") == true)
    XCTAssertTrue(model.logs.contains { entry in
      entry.level == "warn"
        && entry.message.contains("ClashMax batch delay diagnostics")
        && entry.message.contains("Failures:")
    })
  }

  func testSingleDelayFailurePublishesWarningNoticeAndLogInsteadOfGlobalError() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[group]],
      testDelayResults: [0],
      testDelayFailureMessages: ["Mihomo controller returned HTTP 503."]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group, for: group.nodes[0])

    for _ in 0..<80 where model.appNotice == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    model.runtimeData.flushPendingLogs()

    let state = try XCTUnwrap(model.proxyGroups.first?.nodes.first?.resolvedDelayState)
    if case let .error(message) = state {
      XCTAssertEqual(message, "Mihomo controller returned HTTP 503.")
    } else {
      XCTFail("Expected an error delay state, got \(state)")
    }
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertTrue(model.appNotice?.message.contains("Japan") == true)
    XCTAssertTrue(model.logs.contains { entry in
      entry.level == "warn" && entry.message.contains("Mihomo controller returned HTTP 503.")
    })
  }

  func testBatchDelayTestingSkipsBuiltInOutboundsThatCannotBeProbed() async throws {
    // Mirrors the GLOBAL group mihomo synthesizes: REJECT and friends sit next to real nodes and
    // are reported as selectable, but their delay endpoint always answers 503. Probing them left
    // every batch stuck at "partially completed" with one unavoidable failure.
    let group = ProxyGroup(
      name: "GLOBAL",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "DIRECT", type: "Direct", delay: nil, isSelectable: true),
        ProxyNode(name: "REJECT", type: "Reject", delay: nil, isSelectable: true),
        ProxyNode(name: "REJECT-DROP", type: "RejectDrop", delay: nil, isSelectable: true),
        ProxyNode(name: "PASS", type: "Pass", delay: nil, isSelectable: true),
        ProxyNode(name: "COMPATIBLE", type: "Compatible", delay: nil, isSelectable: true),
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88, 99]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 3 }

    let probed = await client.delayRequestProxies()
    XCTAssertEqual(probed.sorted(), ["COMPATIBLE", "DIRECT", "Japan"])

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.total, 3)
    XCTAssertEqual(progress.succeeded, 3)
    XCTAssertEqual(progress.failureCount, 0)
    XCTAssertTrue(progress.failures.isEmpty)
    XCTAssertEqual(progress.status, .completed)

    let nodes = try XCTUnwrap(model.proxyGroups.first?.nodes)
    XCTAssertNil(nodes.first { $0.name == "REJECT" }?.delay)
    XCTAssertEqual(nodes.first { $0.name == "REJECT" }?.resolvedDelayState, .unknown)
    XCTAssertNil(model.lastError)
  }

  func testSingleDelayTestOnBuiltInOutboundWarnsInsteadOfProbing() async throws {
    let group = ProxyGroup(
      name: "GLOBAL",
      type: "select",
      selected: "REJECT",
      nodes: [
        ProxyNode(name: "REJECT", type: "Reject", delay: nil, isSelectable: true),
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 73)
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group, for: group.nodes[0])

    for _ in 0..<80 where model.appNotice == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let delayRequestCount = await client.delayRequestCount()
    XCTAssertEqual(delayRequestCount, 0)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertTrue(model.appNotice?.message.contains("REJECT") == true)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.resolvedDelayState, .unknown)
  }

  func testGroupDelayTestingSkipsBuiltInOutboundsThatCannotBeProbed() async throws {
    let group = ProxyGroup(
      name: "GLOBAL",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "PASS-RULE", type: "PassRule", delay: nil, isSelectable: true),
        ProxyNode(name: "DIRECT", type: "Direct", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group)

    for _ in 0..<80 {
      if await client.delayRequestCount() >= 2 { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    // Settle so a late PASS-RULE probe would still be caught by the assertion below.
    for _ in 0..<10 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let probed = await client.delayRequestProxies()
    XCTAssertEqual(probed.sorted(), ["DIRECT", "Japan"])
    XCTAssertNil(model.lastError)
  }

  func testBatchDelayTestingReportsMissingEndpointForNativePing() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 0)
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])
    model.delayTestSettings = DelayTestSettings(mode: .nativePing, unifiedDelay: false, timeoutMilliseconds: 1_000)

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 1 }

    XCTAssertEqual(model.proxyDelayBatchProgress?.failures.first?.kind, .missingEndpoint)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
  }

  /// **The group size here is load-bearing.** Seven members keeps this group below
  /// `proxyDelayBatchUnits`' promotion floor, so the batch fans out one request per node — which is
  /// the only path on which "cancel keeps what already finished" is a meaningful claim. A whole-group
  /// request is atomic: the core answers for every member at once or not at all, so there is nothing
  /// partial to preserve. That case is covered separately by
  /// `testCancellingAnInFlightGroupRequestRecordsEveryMemberAsCancelled`. Do not raise this count to
  /// 8 — it silently moves the test onto the other path and stops testing what it names.
  func testBatchDelayTestingCanBeCancelledWithoutLosingCompletedResults() async throws {
    let nodes = (0..<7).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88, 99, 101, 102, 103, 104],
      testDelayDelaysNanoseconds: [
        10_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
      ]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { $0.succeeded == 1 }
    model.cancelProxyDelayBatch()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.wasCancelled }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 1)
    XCTAssertEqual(progress.cancelled, 6)
    XCTAssertEqual(progress.completed, 7)
    let measuredResults = model.proxyGroups
      .flatMap(\.nodes)
      .compactMap { node -> Int? in
        guard case let .measured(delay) = node.resolvedDelayState else { return nil }
        return delay
      }
    XCTAssertEqual(measuredResults.count, 1)
    XCTAssertTrue(Set([73, 88, 99, 101, 102, 103, 104]).isSuperset(of: measuredResults))
    XCTAssertFalse(
      model.proxyGroups.flatMap(\.nodes).contains { node in
        node.resolvedDelayState == .testing
      }
    )
  }

  func testBatchDelayTestingCoalescesProxyGroupPublishesForLargeNodeSet() async throws {
    // Issue #11: batch delay testing of a large node set used to publish `proxyGroups`
    // (and `proxyDelayBatchProgress`) once per node for the `.testing` phase and again per
    // result — ~192 `proxyGroups` updates for 96 nodes — which froze list scrolling while
    // "Test All" ran. The coalesced pipeline must keep the publish count far below the
    // per-node baseline while still landing every node's final measured state.
    let nodeCount = 96
    let nodes = (0..<nodeCount).map { index in
      ProxyNode(name: "Node \(String(format: "%03d", index))", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 000", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 50, count: nodeCount)
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    // Let any startup runtime load settle before we start counting publishes.
    for _ in 0..<200 where model.runtimeDataLoading {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    await Task.yield()

    // RuntimeDataStore and AppModel are @Observable now, so count proxyGroups and
    // proxyDelayBatchProgress mutations through Observation instead of Combine publishers.
    // Both counters re-arm synchronously, so every coalesced publish is tallied (a
    // per-node regression would still spike).
    let proxyGroupCounter = ObservationChangeCounter { _ = model.runtimeData.proxyGroups }
    let progressCounter = ObservationChangeCounter { _ = model.proxyDelayBatchProgress }

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == nodeCount }
    // Include the trailing runtime reload in the count by letting it settle.
    for _ in 0..<200 where model.runtimeDataLoading {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.completed, nodeCount)
    XCTAssertEqual(progress.succeeded, nodeCount)
    XCTAssertEqual(progress.failureCount, 0)
    let allNodes = model.proxyGroups.flatMap(\.nodes)
    XCTAssertEqual(allNodes.count, nodeCount)
    XCTAssertEqual(allNodes.filter { $0.resolvedDelayState == .measured(50) }.count, nodeCount)
    XCTAssertFalse(allNodes.contains { $0.resolvedDelayState == .testing })

    // The coalesced pipeline must batch publishes well below the per-node baseline (~192).
    XCTAssertLessThan(
      proxyGroupCounter.count,
      30,
      "proxyGroups must not publish per-node during a large batch (got \(proxyGroupCounter.count))"
    )
    XCTAssertLessThan(
      progressCounter.count,
      30,
      "batch progress must be coalesced, not published per-node (got \(progressCounter.count))"
    )
  }

  // MARK: - Issue #18: batch delay status semantics, stats, and failure details

  func testBatchProgressReportsCompletedWhenEveryNodeSucceeds() {
    var progress = ProxyDelayBatchProgress.started(total: 3)
    progress.recordSuccess()
    progress.recordSuccess()
    progress.recordSuccess()
    progress.finish()

    XCTAssertEqual(progress.status, .completed)
    XCTAssertEqual(progress.testedCount, 3)
    XCTAssertEqual(progress.untestedCount, 0)
    XCTAssertEqual(progress.cancelled, 0)
    XCTAssertFalse(progress.wasCancelled)
  }

  func testBatchProgressReportsPartiallyCompletedWithMixedResults() throws {
    var progress = ProxyDelayBatchProgress.started(total: 3)
    progress.recordSuccess()
    progress.recordFailure(
      Self.makeBatchFailure(node: "Tokyo", kind: .timeout, message: "request timed out")
    )
    progress.recordFailure(
      Self.makeBatchFailure(node: "Broken", kind: .other, message: "provider failed")
    )
    progress.finish()

    XCTAssertEqual(progress.status, .partiallyCompleted)
    XCTAssertEqual(progress.testedCount, 3)
    XCTAssertEqual(progress.failureCount, 2)
    XCTAssertEqual(progress.untestedCount, 0)
    let timeout = try XCTUnwrap(progress.failures.first { $0.kind == .timeout })
    XCTAssertEqual(timeout.nodeName, "Tokyo")
    XCTAssertEqual(timeout.message, "request timed out")
  }

  func testBatchProgressReportsFailedWhenEveryNodeFails() {
    var progress = ProxyDelayBatchProgress.started(total: 2)
    progress.recordFailure(
      Self.makeBatchFailure(node: "A", kind: .timeout, message: "timed out")
    )
    progress.recordFailure(
      Self.makeBatchFailure(node: "B", kind: .controllerUnavailable, message: "controller down")
    )
    progress.finish()

    XCTAssertEqual(progress.status, .failed)
    XCTAssertEqual(progress.succeeded, 0)
    XCTAssertEqual(progress.testedCount, 2)
    XCTAssertEqual(progress.untestedCount, 0)
  }

  func testBatchProgressReportsCancelledWhenNodesRemainUntested() {
    var progress = ProxyDelayBatchProgress.started(total: 4)
    progress.recordSuccess()
    progress.recordFailure(
      Self.makeBatchFailure(node: "B", kind: .timeout, message: "timed out")
    )
    // Two nodes never produced a result because the batch was cancelled mid-run.
    progress.recordFailure(
      Self.makeBatchFailure(node: "C", kind: .cancelled, message: "Cancelled before testing.")
    )
    progress.recordFailure(
      Self.makeBatchFailure(node: "D", kind: .cancelled, message: "Cancelled before testing.")
    )
    progress.finish()

    XCTAssertEqual(progress.status, .cancelled)
    XCTAssertEqual(progress.testedCount, 2)
    XCTAssertEqual(progress.untestedCount, 2)
    XCTAssertEqual(progress.cancelled, 2)
    XCTAssertTrue(progress.wasCancelled)
    let cancelledNodes = Set(progress.failures.filter { $0.kind == .cancelled }.map(\.nodeName))
    XCTAssertEqual(cancelledNodes, ["C", "D"])
  }

  func testBatchProgressIsNotCancelledWhenEveryNodeWasTested() {
    // Issue #18: once every node has a result there are no untested nodes, so even a late
    // cancellation request must not flip the strip to "cancelled" — it should report the real
    // completed/partial/failed outcome instead.
    var progress = ProxyDelayBatchProgress.started(total: 3)
    progress.recordSuccess()
    progress.recordSuccess()
    progress.recordFailure(
      Self.makeBatchFailure(node: "C", kind: .timeout, message: "timed out")
    )
    progress.finish()

    XCTAssertEqual(progress.untestedCount, 0)
    XCTAssertEqual(progress.cancelled, 0)
    XCTAssertNotEqual(progress.status, .cancelled)
    XCTAssertEqual(progress.status, .partiallyCompleted)
  }

  func testBatchProgressDiagnosticTextIncludesSummaryAndFailureDetails() {
    var progress = ProxyDelayBatchProgress.started(total: 3)
    progress.recordSuccess()
    progress.recordFailure(
      Self.makeBatchFailure(
        group: "Proxy A",
        node: "Tokyo",
        provider: "remote",
        kind: .timeout,
        message: "request timed out"
      )
    )
    progress.recordFailure(
      Self.makeBatchFailure(node: "Skipped", kind: .cancelled, message: "Cancelled before testing.")
    )
    progress.finish()

    let text = progress.diagnosticText
    XCTAssertTrue(text.contains("Total: 3"), text)
    XCTAssertTrue(text.contains("Tested: 2"), text)
    XCTAssertTrue(text.contains("Succeeded: 1"), text)
    XCTAssertTrue(text.contains("Timeouts: 1"), text)
    // Failure node name, category, and message must all be present.
    XCTAssertTrue(text.contains("Tokyo"), text)
    XCTAssertTrue(text.contains("timeout"), text)
    XCTAssertTrue(text.contains("request timed out"), text)
    // Cancelled/untested node is represented too.
    XCTAssertTrue(text.contains("Skipped"), text)
    XCTAssertTrue(text.contains("cancelled"), text)
  }

  /// Seven members for the same reason as the test above: this asserts *per-node* cancellation
  /// bookkeeping, which only the per-node path produces.
  func testBatchDelayTestingCancellationRecordsUntestedNodesInFailuresAndDiagnostics() async throws {
    let nodes = (0..<7).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88, 99, 101, 102, 103, 104],
      testDelayDelaysNanoseconds: [
        10_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
        600_000_000,
      ]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { $0.succeeded == 1 }
    model.cancelProxyDelayBatch()
    try await waitForBatchProgress(model) { !$0.isRunning }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.status, .cancelled)
    XCTAssertEqual(progress.testedCount, 1)
    XCTAssertEqual(progress.untestedCount, 6)
    XCTAssertEqual(progress.cancelled, 6)
    let cancelledFailures = progress.failures.filter { $0.kind == .cancelled }
    XCTAssertEqual(cancelledFailures.count, 6)
    XCTAssertTrue(cancelledFailures.allSatisfy { $0.nodeName.hasPrefix("Node ") })
    let firstCancelled = try XCTUnwrap(cancelledFailures.first)
    XCTAssertTrue(progress.diagnosticText.contains(firstCancelled.nodeName))
  }

  // MARK: - Roadmap A6: whole-group delay via `/group/{name}/delay`

  /// A group past the promotion floor must cost **one** request, not one per node. This is the
  /// entire point of A6: the maintainer's own profile runs ~1600 nodes, and the per-node fan-out
  /// behind it is where issues #10, #11 and #18 all originate.
  func testBatchDelayTestingUsesOneGroupRequestForALargeGroup() async throws {
    let nodes = (0..<9).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 73, count: 9)
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 9 }

    let groupRequests = await client.recordedGroupDelayRequests()
    XCTAssertEqual(groupRequests.count, 1)
    XCTAssertEqual(groupRequests.first?.group, "Proxy")

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 9)
    XCTAssertEqual(progress.status, .completed)
    XCTAssertFalse(model.proxyGroups.flatMap(\.nodes).contains { $0.resolvedDelayState == .testing })
  }

  /// The core **omits** a node that failed its probe from the group response instead of reporting
  /// an error, so absence is the failure signal. A build that reads a missing key as "no data"
  /// would quietly leave those nodes stuck in `.testing` and report fewer nodes than it tested —
  /// which is exactly the "cancelled but N/N tested" contradiction issue #18 was filed about.
  func testBatchDelayTestingRecordsGroupMembersTheCoreOmittedAsFailures() async throws {
    let nodes = (0..<9).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 73, count: 9)
    )
    await client.setGroupDelayOmittedNodes(["Node 3", "Node 7"])
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 9 }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 7)
    XCTAssertEqual(progress.testedCount, 9)
    XCTAssertEqual(progress.status, .partiallyCompleted)
    let failedNames = Set(progress.failures.map(\.nodeName))
    XCTAssertEqual(failedNames, ["Node 3", "Node 7"])
    XCTAssertTrue(progress.failures.allSatisfy { $0.kind == .timeout })
    // Every node ends the run with a state; none is left mid-test because the core said nothing
    // about it.
    XCTAssertFalse(model.proxyGroups.flatMap(\.nodes).contains { $0.resolvedDelayState == .testing })
  }

  /// A whole-group request is atomic — the core answers for every member at once or not at all —
  /// so cancelling one in flight has no partial results to keep. What it must still do is report
  /// that honestly: every member of the cancelled unit is recorded as cancelled and none is left
  /// counted as tested.
  func testCancellingAnInFlightGroupRequestRecordsEveryMemberAsCancelled() async throws {
    let nodes = (0..<9).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 73, count: 9),
      testDelayDelaysNanoseconds: Array(repeating: 600_000_000, count: 9)
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { $0.isRunning }
    model.cancelProxyDelayBatch()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.wasCancelled }

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.status, .cancelled)
    XCTAssertEqual(progress.succeeded, 0)
    XCTAssertEqual(progress.cancelled, 9)
    XCTAssertEqual(progress.testedCount, 0)
    XCTAssertEqual(progress.untestedCount, 9)
    XCTAssertFalse(model.proxyGroups.flatMap(\.nodes).contains { $0.resolvedDelayState == .testing })
  }

  /// The degradation path exists for exactly one situation: a core that does not have this group —
  /// either because it was renamed out from under the batch, or because the build is old enough
  /// that `/group/{name}/delay` is not routed at all. Both answer 404, which the API client maps
  /// onto `unknownProxyGroup`, and only that signal may re-expand into per-node requests.
  func testAGroupTheCoreDoesNotKnowDegradesToPerNodeRequests() async throws {
    let nodes = (0..<9).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 73, count: 9)
    )
    await client.setGroupDelayFailure(MihomoAPIClient.ClientError.unknownProxyGroup("Proxy"))
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 9 }

    let groupRequests = await client.recordedGroupDelayRequests()
    XCTAssertEqual(groupRequests.count, 1)
    let probed = await client.delayRequestProxies()
    XCTAssertEqual(probed.sorted(), nodes.map(\.name).sorted())

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 9)
    XCTAssertEqual(progress.status, .completed)
  }

  /// Any other failure — a 500, a dropped connection, a client-side timeout — must stay a failure
  /// of the one unit. Re-expanding there answers a single failed request with one request per
  /// member at the exact moment the core is least able to serve them, which on a 1200-node group
  /// is the request storm A6 exists to remove.
  func testAGenericGroupFailureDoesNotReExpandIntoPerNodeRequests() async throws {
    let nodes = (0..<9).map { index in
      ProxyNode(name: "Node \(index)", type: "vless", delay: nil, isSelectable: true)
    }
    let group = ProxyGroup(name: "Proxy", type: "select", selected: "Node 0", nodes: nodes)
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: Array(repeating: 73, count: 9)
    )
    await client.setGroupDelayFailureMessage("core is busy")
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.completed == 9 }

    let groupRequests = await client.recordedGroupDelayRequests()
    XCTAssertEqual(groupRequests.count, 1)
    let probed = await client.delayRequestProxies()
    XCTAssertTrue(probed.isEmpty, "A failed group request must not fan out into per-node probes")

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.succeeded, 0)
    XCTAssertEqual(progress.failures.count, 9)
    XCTAssertEqual(progress.status, .failed)
    XCTAssertTrue(progress.failures.allSatisfy { $0.message.contains("core is busy") })
    XCTAssertFalse(model.proxyGroups.flatMap(\.nodes).contains { $0.resolvedDelayState == .testing })
  }

  func testBatchDelayTestingCancelAfterCompletionDoesNotReportCancelled() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [group],
      testDelayResults: [73, 88]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelayForAllProxyGroups()
    try await waitForBatchProgress(model) { !$0.isRunning && $0.testedCount == 2 }
    // Cancelling after the batch has already finished must not retroactively flip it to cancelled.
    model.cancelProxyDelayBatch()

    let progress = try XCTUnwrap(model.proxyDelayBatchProgress)
    XCTAssertEqual(progress.status, .completed)
    XCTAssertEqual(progress.cancelled, 0)
    XCTAssertEqual(progress.testedCount, 2)
    XCTAssertFalse(progress.wasCancelled)
  }

  // MARK: - Unified Delay is a runtime key, not a client-side preference

  /// `unified-delay` is generated into the runtime YAML and the **core** acts on it. Writing the
  /// toggle straight to defaults left the running core measuring on the old value while Settings
  /// showed the new one, so it goes through the ordinary running-settings path.
  func testTogglingUnifiedDelayReloadsTheRunningCoreWithTheNewValue() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 73)
    let model = try await makeRunningRuntimeModel(client: client)

    var delaySettings = model.delayTestSettings
    XCTAssertFalse(delaySettings.unifiedDelay)
    delaySettings.unifiedDelay = true
    model.updateDelayTestSettings(delaySettings)

    await waitUntil {
      let paths = await client.reloadRequestPaths()
      return !paths.isEmpty && model.runtimeSettingsApplyState == .idle
    }

    let reloadPaths = await client.reloadRequestPaths()
    let reloadPath = try XCTUnwrap(reloadPaths.last)
    let output = try String(contentsOfFile: reloadPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    XCTAssertEqual(yaml["unified-delay"] as? Bool, true)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.unifiedDelay, true)
  }

  /// The other two delay-test fields are read by ClashMax at probe time, so reloading the core for
  /// them would drop every connection for nothing.
  func testChangingOnlyTheDelayTestModeDoesNotReloadTheCore() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 73)
    let model = try await makeRunningRuntimeModel(client: client)

    var delaySettings = model.delayTestSettings
    delaySettings.mode = .nativePing
    model.updateDelayTestSettings(delaySettings)
    await settle()

    let reloadPaths = await client.reloadRequestPaths()
    XCTAssertTrue(reloadPaths.isEmpty)
    XCTAssertEqual(model.delayTestSettings.mode, .nativePing)
  }

  // MARK: - Roadmap B5: geo diagnostics describe the running core

  /// After a save whose reload the core refused, `updateGeoDatabaseSettings` deliberately keeps the
  /// new values on disk and Settings says "saved but could not be applied". Diagnostics must still
  /// describe the file the core is actually using: `geodata-mode` decides whether the live GeoIP
  /// database is `GeoIP.dat` or `geoip.metadb`, so reading the saved value there stats a file the
  /// core is not using and reports a refresh of the wrong thing.
  func testGeoDiagnosticsDescribeTheAppliedSettingsRatherThanTheSavedOnes() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 73)
    let model = try await makeRunningRuntimeModel(client: client)

    var appliedOverrides = model.overrides
    appliedOverrides.geoDatabase.geodataMode = false
    model.settings.recordAppliedRuntimeSettingsSnapshot(
      AppliedRuntimeSettingsSnapshot(
        overrides: appliedOverrides,
        proxyRoutingMode: .systemProxy,
        systemProxySettings: .default,
        networkExtensionRoutingSettings: .default,
        runtimeOwner: .user,
        appliedAt: Date()
      )
    )
    // Written straight to the store, which is the state a refused reload leaves behind: saved, but
    // never applied.
    var saved = model.geoDatabaseSettings
    saved.geodataMode = true
    model.settings.geoDatabaseSettings = saved

    XCTAssertTrue(model.geoDatabaseSettings.geodataMode)
    XCTAssertFalse(model.runtimeGeoDatabaseSettings.geodataMode)

    let modeFact = try XCTUnwrap(model.geoDatabaseDiagnostics.facts.first { $0.key == .geodataMode })
    let appliedFact = try XCTUnwrap(
      GeoDatabaseDiagnosticsBuilder.snapshot(for: GeoDatabaseDiagnosticsInput(
        isCoreRunning: true,
        settings: appliedOverrides.geoDatabase
      )).facts.first { $0.key == .geodataMode }
    )
    let savedFact = try XCTUnwrap(
      GeoDatabaseDiagnosticsBuilder.snapshot(for: GeoDatabaseDiagnosticsInput(
        isCoreRunning: true,
        settings: saved
      )).facts.first { $0.key == .geodataMode }
    )
    XCTAssertNotEqual(appliedFact.value, savedFact.value)
    XCTAssertEqual(modeFact.value, appliedFact.value)
  }

  private static func makeBatchFailure(
    group: String = "Proxy",
    node: String,
    provider: String? = nil,
    kind: ProxyDelayFailureKind,
    message: String
  ) -> ProxyDelayBatchFailure {
    ProxyDelayBatchFailure(
      nodeKey: ProxyNodeKey(profileID: nil, groupName: group, nodeName: node, providerName: provider),
      groupName: group,
      nodeName: node,
      providerName: provider,
      kind: kind,
      message: message
    )
  }

  func testDelayCacheTTLStopsPreservingExpiredDelayAcrossReloads() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[group], [group], [group], [group]],
      testDelayResults: [73]
    )
    let model = try await makeRunningRuntimeModel(
      client: client,
      initialProxyGroups: [group],
      delayStateCacheTTL: 0.01
    )

    model.testDelay(in: group, for: group.nodes[0])
    for _ in 0..<80 where model.proxyGroups.first?.nodes.first?.delay != 73 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)

    try? await Task.sleep(nanoseconds: 25_000_000)
    let requestCountBeforeReload = await client.proxyGroupsRequestCount()
    model.reloadRuntimeData()
    for _ in 0..<80 {
      let requestCount = await client.proxyGroupsRequestCount()
      if requestCount > requestCountBeforeReload, !model.runtimeDataLoading {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertNil(model.proxyGroups.first?.nodes.first?.delay)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.resolvedDelayState, .unknown)
  }

  func testMeasuredDelaySurvivesExplicitRuntimeReloadWhenHistoryMissing() async throws {
    let group = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true)]
    )
    // Both reload responses omit any delay history; the measured result must persist.
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[group], [group], [group]],
      testDelayResults: [73]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [group])

    model.testDelay(in: group, for: group.nodes[0])
    for _ in 0..<200 where model.proxyGroups.first?.nodes.first?.resolvedDelayState != .measured(73) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.resolvedDelayState, .measured(73))

    // An explicit reload (e.g. switching back to the Proxies tab) must not flash Unknown.
    let requestCountBeforeReload = await client.proxyGroupsRequestCount()
    model.reloadRuntimeData()
    for _ in 0..<200 {
      let requestCount = await client.proxyGroupsRequestCount()
      if requestCount > requestCountBeforeReload, !model.runtimeDataLoading {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.delay, 73)
    XCTAssertEqual(model.proxyGroups.first?.nodes.first?.resolvedDelayState, .measured(73))
  }

  func testMeasuredDelaySurvivesProviderRefreshForProviderBackedVisibleNodes() async throws {
    // The group surfaces its selectable nodes from a provider: ProxiesView expands the
    // "provider"-type placeholder against runtimeData.proxyProviders, so the measured delay
    // lives on a provider proxy. A runtime reload / provider-metadata refresh must not wipe it.
    let providerNode = ProxyNode(
      name: "Japan",
      type: "vless",
      delay: nil,
      isSelectable: true,
      providerName: "Remote"
    )
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: "HTTP",
      updatedAt: nil,
      proxies: [providerNode]
    )
    let placeholderGroup = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [ProxyNode(name: "Provider: Remote", type: "provider", delay: nil, isSelectable: false)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[placeholderGroup], [placeholderGroup], [placeholderGroup]],
      proxyProvidersResponse: [provider],
      testDelayResults: [73]
    )
    let model = try await makeRunningRuntimeModel(client: client, initialProxyGroups: [placeholderGroup])
    model.proxyProviders = [provider]

    // Measure the delay on the catalog-expanded provider node (providerName-scoped key).
    let expandedGroup = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [providerNode]
    )
    model.testDelay(in: expandedGroup, for: providerNode)
    for _ in 0..<200 {
      let delayRequests = await client.delayRequestCount()
      let groupRequests = await client.proxyGroupsRequestCount()
      if delayRequests >= 1, groupRequests >= 1, !model.runtimeDataLoading,
         model.proxyProviders.first?.proxies.first != nil
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    // An explicit reload refreshes proxyProviders from the API (no delay history). The
    // provider-backed visible node must still resolve to the cached measured delay.
    let requestCountBeforeReload = await client.proxyGroupsRequestCount()
    model.reloadRuntimeData()
    for _ in 0..<200 {
      let requestCount = await client.proxyGroupsRequestCount()
      if requestCount > requestCountBeforeReload, !model.runtimeDataLoading {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let providerProxy = try XCTUnwrap(model.proxyProviders.first?.proxies.first)
    XCTAssertEqual(providerProxy.resolvedDelayState, .measured(73))
    XCTAssertEqual(providerProxy.delay, 73)
  }

  func testProviderHealthCheckIgnoresDuplicateProviderWhileRunning() async throws {
    let provider = ProxyProvider(name: "Remote", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73,
      healthCheckDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)

    model.healthCheckProvider(provider)
    model.healthCheckProvider(provider)

    try? await Task.sleep(nanoseconds: 120_000_000)

    let healthCheckProviders = await client.healthCheckProviders()
    XCTAssertEqual(healthCheckProviders, ["Remote"])
    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    XCTAssertFalse(
      model.providerAnalytics.summary(
        profileID: profileID,
        profileTraffic: nil,
        currentProxyProviders: nil,
        currentRuleProviders: nil
      ).hasData
    )
  }

  func testProviderUpdatesUseRuntimeAPIAndReload() async throws {
    let proxyProvider = ProxyProvider(name: "Remote/sub", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let ruleProvider = RuleProvider(
      name: "Rules/sub",
      type: "http",
      vehicleType: "HTTP",
      behavior: "domain",
      format: "yaml",
      updatedAt: nil,
      ruleCount: 3
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [proxyProvider],
      ruleProvidersResponse: [ruleProvider],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.proxyProviders = [proxyProvider]
    model.ruleProviders = [ruleProvider]

    model.updateProxyProvider(proxyProvider)
    model.updateRuleProvider(ruleProvider)

    for _ in 0..<80 {
      let proxyUpdates = await client.updatedProxyProviders()
      let ruleUpdates = await client.updatedRuleProviders()
      if proxyUpdates == ["Remote/sub"], ruleUpdates == ["Rules/sub"] {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let updatedProxyProviders = await client.updatedProxyProviders()
    let updatedRuleProviders = await client.updatedRuleProviders()
    let proxyGroupsRequestCount = await client.proxyGroupsRequestCount()
    XCTAssertEqual(updatedProxyProviders, ["Remote/sub"])
    XCTAssertEqual(updatedRuleProviders, ["Rules/sub"])
    XCTAssertTrue(model.proxyProviderUpdatesInFlight.isEmpty)
    XCTAssertTrue(model.ruleProviderUpdatesInFlight.isEmpty)
    XCTAssertGreaterThanOrEqual(proxyGroupsRequestCount, 1)

    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    let summary = model.providerAnalytics.summary(
      profileID: profileID,
      profileTraffic: nil,
      currentProxyProviders: nil,
      currentRuleProviders: nil
    )
    XCTAssertEqual(summary.rows.first(where: { $0.kind == .proxy })?.successRate, 1)
    XCTAssertEqual(summary.rows.first(where: { $0.kind == .rule })?.successRate, 1)
  }

  func testDuplicateProviderUpdateWhileRunningDoesNotRecordExtraAttempt() async throws {
    let provider = ProxyProvider(name: "Remote", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [provider],
      testDelayResult: 73,
      proxyProviderUpdateDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.proxyProviders = [provider]

    model.updateProxyProvider(provider)
    model.updateProxyProvider(provider)

    for _ in 0..<120 {
      let updates = await client.updatedProxyProviders()
      if updates.count == 1, model.proxyProviderUpdatesInFlight.isEmpty {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let updatedProxyProviders = await client.updatedProxyProviders()
    XCTAssertEqual(updatedProxyProviders, ["Remote"])

    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    let summary = model.providerAnalytics.summary(
      profileID: profileID,
      profileTraffic: nil,
      currentProxyProviders: nil,
      currentRuleProviders: nil
    )
    XCTAssertEqual(summary.updateAttemptCount, 1)
    XCTAssertEqual(summary.rows.first?.successRateSampleCount, 1)
  }

  func testUpdateAllProvidersSkipsDuplicateBatchWhileRunning() async throws {
    let first = ProxyProvider(name: "Remote A", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let second = ProxyProvider(name: "Remote B", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [first, second],
      testDelayResult: 73
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.proxyProviders = [first, second]

    model.updateAllProxyProviders()
    model.updateAllProxyProviders()

    for _ in 0..<80 where await client.updatedProxyProviders().count < 2 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let updatedProxyProviders = await client.updatedProxyProviders()
    XCTAssertEqual(updatedProxyProviders, ["Remote A", "Remote B"])
    XCTAssertTrue(model.proxyProviderUpdatesInFlight.isEmpty)

    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    let summary = model.providerAnalytics.summary(
      profileID: profileID,
      profileTraffic: nil,
      currentProxyProviders: nil,
      currentRuleProviders: nil
    )
    XCTAssertEqual(summary.updateAttemptCount, 2)
    XCTAssertEqual(summary.rows.first { $0.providerName == "Remote A" }?.successRateSampleCount, 1)
    XCTAssertEqual(summary.rows.first { $0.providerName == "Remote B" }?.successRateSampleCount, 1)
  }

  func testUpdateAllProvidersContinuesAfterPartialFailures() async throws {
    let firstProxyProvider = ProxyProvider(name: "Remote A", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let secondProxyProvider = ProxyProvider(name: "Remote B", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let firstRuleProvider = RuleProvider(
      name: "Rules A",
      type: "http",
      vehicleType: "HTTP",
      behavior: "domain",
      format: "yaml",
      updatedAt: nil,
      ruleCount: nil
    )
    let secondRuleProvider = RuleProvider(
      name: "Rules B",
      type: "http",
      vehicleType: "HTTP",
      behavior: "classical",
      format: "text",
      updatedAt: nil,
      ruleCount: nil
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [firstProxyProvider, secondProxyProvider],
      ruleProvidersResponse: [firstRuleProvider, secondRuleProvider],
      testDelayResult: 73,
      proxyProviderUpdateFailures: ["Remote A": "proxy update refused"],
      ruleProviderUpdateFailures: ["Rules A": "rule update refused"]
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.proxyProviders = [firstProxyProvider, secondProxyProvider]
    model.ruleProviders = [firstRuleProvider, secondRuleProvider]

    model.updateAllProxyProviders()

    for _ in 0..<80 {
      let updates = await client.updatedProxyProviders()
      if updates.count == 2, model.lastError?.contains("Remote A: proxy update refused") == true {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let updatedProxyProviders = await client.updatedProxyProviders()
    XCTAssertEqual(updatedProxyProviders, ["Remote A", "Remote B"])
    XCTAssertTrue(model.proxyProviderUpdatesInFlight.isEmpty)
    XCTAssertEqual(model.lastError, "Failed to update 1 proxy provider: Remote A: proxy update refused")

    model.lastError = nil
    model.updateAllRuleProviders()

    for _ in 0..<80 {
      let updates = await client.updatedRuleProviders()
      if updates.count == 2, model.lastError?.contains("Rules A: rule update refused") == true {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let updatedRuleProviders = await client.updatedRuleProviders()
    XCTAssertEqual(updatedRuleProviders, ["Rules A", "Rules B"])
    XCTAssertTrue(model.ruleProviderUpdatesInFlight.isEmpty)
    XCTAssertEqual(model.lastError, "Failed to update 1 rule provider: Rules A: rule update refused")

    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    let summary = model.providerAnalytics.summary(
      profileID: profileID,
      profileTraffic: nil,
      currentProxyProviders: nil,
      currentRuleProviders: nil
    )
    XCTAssertEqual(summary.rows.first { $0.kind == .proxy && $0.providerName == "Remote A" }?.successRate, 0)
    XCTAssertEqual(summary.rows.first { $0.kind == .proxy && $0.providerName == "Remote B" }?.successRate, 1)
    XCTAssertEqual(summary.rows.first { $0.kind == .rule && $0.providerName == "Rules A" }?.successRate, 0)
    XCTAssertEqual(summary.rows.first { $0.kind == .rule && $0.providerName == "Rules B" }?.successRate, 1)
  }

  func testClosingConnectionIgnoresDuplicateConnectionWhileRunning() async throws {
    let connection = ConnectionSnapshot(
      id: "abc/123",
      network: "tcp",
      host: "example.com",
      upload: 4,
      download: 8,
      chain: ["Proxy"],
      rule: nil,
      startedAt: nil
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73,
      closeConnectionDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.connections = [connection]

    model.closeConnection(connection)
    model.closeConnection(connection)

    try? await Task.sleep(nanoseconds: 120_000_000)

    let closedConnectionIDs = await client.closedConnectionIDs()
    XCTAssertEqual(closedConnectionIDs, ["abc/123"])
  }

  func testReloadRuntimeDataRunsTrailingRefreshForRequestsDuringInFlightReload() async throws {
    let initialGroup = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Japan",
      nodes: [
        ProxyNode(name: "Japan", type: "vless", delay: nil, isSelectable: true),
        ProxyNode(name: "Singapore", type: "vless", delay: nil, isSelectable: true),
      ]
    )
    let refreshedGroup = ProxyGroup(
      name: "Proxy",
      type: "select",
      selected: "Singapore",
      nodes: initialGroup.nodes
    )
    let client = RecordingMihomoController(
      proxyGroupsResponses: [[initialGroup], [refreshedGroup]],
      testDelayResults: [73],
      proxyGroupsDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)

    model.reloadRuntimeData()
    await waitUntil { await client.proxyGroupsRequestCount() != 0 }
    model.reloadRuntimeData()
    model.reloadRuntimeData()

    for _ in 0..<160 {
      let proxyGroupsRequestCount = await client.proxyGroupsRequestCount()
      if proxyGroupsRequestCount == 2, model.proxyGroups.first?.selected == "Singapore" {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let proxyGroupsRequestCount = await client.proxyGroupsRequestCount()
    XCTAssertEqual(proxyGroupsRequestCount, 2)
    XCTAssertEqual(model.proxyGroups.first?.selected, "Singapore")
  }

  func testRuntimeReloadSnapshotsUseCapturedActiveProfileID() async throws {
    let provider = ProxyProvider(
      name: "Remote",
      type: "http",
      vehicleType: "HTTP",
      updatedAt: nil,
      proxies: [ProxyNode(name: "Japan", type: "Vless", delay: nil, isSelectable: true)]
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      proxyProvidersResponse: [provider],
      testDelayResult: 73,
      proxyGroupsDelayNanoseconds: 80_000_000
    )
    let model = try await makeRunningRuntimeModel(client: client)
    guard let firstProfileID = model.profileStore.activeProfileID else {
      return XCTFail("Expected an active profile before runtime reload.")
    }

    model.reloadRuntimeData()
    await waitUntil { await client.proxyGroupsRequestCount() != 0 }

    model.reloadRuntimeData()
    let secondConfigURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxSecondProfile-\(UUID().uuidString).yaml")
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let secondProfile = try await model.profileStore.importLocalConfig(from: secondConfigURL)
    XCTAssertEqual(model.profileStore.activeProfileID, secondProfile.id)

    for _ in 0..<120 where model.runtimeDataLoading {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let firstSummary = model.providerAnalytics.summary(
      profileID: firstProfileID,
      profileTraffic: nil as SubscriptionTrafficUsage?,
      currentProxyProviders: nil as [ProxyProvider]?,
      currentRuleProviders: nil as [RuleProvider]?
    )
    let secondSummary = model.providerAnalytics.summary(
      profileID: secondProfile.id,
      profileTraffic: nil as SubscriptionTrafficUsage?,
      currentProxyProviders: nil as [ProxyProvider]?,
      currentRuleProviders: nil as [RuleProvider]?
    )
    XCTAssertEqual(firstSummary.rows.first?.providerName, "Remote")
    XCTAssertFalse(secondSummary.hasData)
    XCTAssertTrue(model.proxyProviders.isEmpty)
    XCTAssertFalse(model.runtimeDataLoading)
  }

  func testCancelledRuntimeActionsDoNotPublishStaleErrorsAfterTermination() async throws {
    let provider = ProxyProvider(name: "Remote", type: "http", vehicleType: "HTTP", updatedAt: nil, proxies: [])
    let connection = ConnectionSnapshot(
      id: "abc/123",
      network: "tcp",
      host: "example.com",
      upload: 4,
      download: 8,
      chain: ["Proxy"],
      rule: nil,
      startedAt: nil
    )
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 73,
      healthCheckDelayNanoseconds: 80_000_000,
      closeConnectionDelayNanoseconds: 80_000_000,
      proxyProviderUpdateDelayNanoseconds: 80_000_000,
      healthCheckFailureMessage: "stale provider failure",
      closeConnectionFailureMessage: "stale close failure",
      ignoreHealthCheckCancellation: true,
      ignoreCloseConnectionCancellation: true
    )
    let model = try await makeRunningRuntimeModel(client: client)
    model.connections = [connection]

    model.healthCheckProvider(provider)
    model.updateProxyProvider(provider)
    model.closeConnection(connection)

    await waitUntil {
      let healthCheckRequestCount = await client.healthCheckRequestCount()
      let closedConnectionIDs = await client.closedConnectionIDs()
      return healthCheckRequestCount > 0
        && model.proxyProviderUpdatesInFlight.contains(provider.id)
        && !closedConnectionIDs.isEmpty
    }

    let didCleanUp = await model.prepareForTermination()
    XCTAssertTrue(didCleanUp)

    try? await Task.sleep(nanoseconds: 120_000_000)

    XCTAssertNil(model.lastError)
    XCTAssertFalse(model.providerHealthChecksInFlight.contains(provider.id))
    XCTAssertFalse(model.proxyProviderUpdatesInFlight.contains(provider.id))
    XCTAssertFalse(model.closingConnectionIDs.contains(connection.id))

    let profileID = try XCTUnwrap(model.profileStore.activeProfileID)
    XCTAssertFalse(
      model.providerAnalytics.summary(
        profileID: profileID,
        profileTraffic: nil,
        currentProxyProviders: nil,
        currentRuleProviders: nil
      ).hasData
    )
  }

  func testSubscriptionUpdateFailureRecordsClassificationHistoryAndBackoff() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let originalSource = "proxies:\n  - name: DIRECT\n    type: direct\n"
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(originalSource))
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults()
    )
    let failureRecorder = URLProtocolRecorder(
      responseBody: "Forbidden",
      responseHeaders: ["Content-Type": "text/plain"],
      statusCode: 403
    )

    let didUpdate = await model.updateSubscription(
      profile,
      session: URLSession(configuration: failureRecorder.configuration)
    )

    XCTAssertFalse(didUpdate)
    XCTAssertEqual(try String(contentsOfFile: profile.originalConfigPath, encoding: .utf8), originalSource)
    let updatedProfile = try XCTUnwrap(store.profiles.first)
    XCTAssertEqual(updatedProfile.subscriptionUpdateStatus.result, .failed)
    XCTAssertEqual(updatedProfile.subscriptionUpdateStatus.consecutiveFailures, 1)
    XCTAssertNotNil(updatedProfile.subscriptionUpdateStatus.backoffUntil)
    XCTAssertEqual(updatedProfile.subscriptionUpdateStatus.backoffUntil, updatedProfile.subscriptionUpdateStatus.nextUpdateAt)
    XCTAssertEqual(updatedProfile.subscriptionDiagnostics.latestFetch?.httpStatusCode, 403)
    XCTAssertEqual(updatedProfile.subscriptionDiagnostics.updateHistory.first?.trigger, .manual)
    XCTAssertEqual(updatedProfile.subscriptionDiagnostics.updateHistory.first?.result, .failed)
    XCTAssertEqual(updatedProfile.subscriptionDiagnostics.updateHistory.first?.failureKind, .httpStatus)
    XCTAssertEqual(updatedProfile.subscriptionDiagnostics.updateHistory.first?.httpStatusCode, 403)
  }

  func testUpdatingSubscriptionRefreshesStoppedProxyPreview() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let initialSession = URLSession(configuration: URLProtocolRecorder.configurationReturning("""
    proxies:
      - { name: Old Node, type: vless, server: old.example, port: 443, uuid: 00000000-0000-0000-0000-000000000000 }
    proxy-groups:
      - { name: Old, type: select, proxies: [Old Node, DIRECT] }
    rules:
      - MATCH,Old
    """))
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: initialSession
    )
    // Stub the subscription preflight core; the real bundled mihomo is SIGKILLed
    // (exit 9) in the unsigned test host, which would fail the update spuriously.
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = AppModel(
      paths: paths,
      profileStore: store,
      bundledCoreURLProvider: { preflightCore }
    )

    let updateSession = URLSession(configuration: URLProtocolRecorder.configurationReturning("""
    proxies:
      - { name: New Node, type: hysteria2, server: new.example, port: 443, password: password }
    proxy-groups:
      - { name: New, type: select, proxies: [New Node, DIRECT] }
    rules:
      - MATCH,New
    """))
    await model.updateSubscription(profile, session: updateSession)

    XCTAssertEqual(model.visibleProxyGroups.map(\.name), ["New"])
    XCTAssertEqual(model.visibleProxyGroups.first?.nodes.map(\.type), ["hysteria2", "direct"])
    XCTAssertEqual(store.profiles.first?.subscriptionUpdateStatus.result, .succeeded)
    XCTAssertEqual(store.profiles.first?.subscriptionDiagnostics.updateHistory.first?.trigger, .manual)
    XCTAssertEqual(store.profiles.first?.subscriptionDiagnostics.updateHistory.first?.result, .succeeded)
  }

  func testStartInFlightTakesPriorityOverStoppedTunPath() {
    XCTAssertEqual(
      DashboardRuntimeState.resolve(
        startInFlight: true,
        tunnelCoreRunning: false,
        coreStatus: .stopped,
        readinessIssue: nil
      ),
      .starting
    )
  }

  func testLaunchTitleForReadyStateOmitsAppName() {
    XCTAssertEqual(DashboardRuntimeState.stopped.launchTitle, "Ready")
  }

  func testStartDefersPublishedStateChangesUntilNextActorTurn() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: DIRECT
        type: direct
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    try "mixed-port: 7890\nrules: []\n"
      .write(to: URL(fileURLWithPath: profile.originalConfigPath), atomically: true, encoding: .utf8)
    let model = try AppModel(paths: paths, profileStore: store, defaults: Self.makeIsolatedDefaults())

    model.start()

    XCTAssertFalse(model.startInFlight)
    XCTAssertNil(model.lastError)

    for _ in 0..<6_000 where model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertFalse(model.startInFlight)
    XCTAssertEqual(
      model.lastError,
      String(localized: "Profile must include at least one proxy or proxy provider.")
    )
  }

  func testFailedStartCleanupSkipsHelperStatusProbeWhenHelperWasNotInvolved() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: DIRECT
        type: direct
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    try "mixed-port: 7890\nrules: []\n"
      .write(to: URL(fileURLWithPath: profile.originalConfigPath), atomically: true, encoding: .utf8)

    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()

    for _ in 0..<6_000 where model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(
      model.lastError,
      String(localized: "Profile must include at least one proxy or proxy provider.")
    )
    // A System Proxy start never touches the privileged helper, so the failure
    // cleanup must not probe it. Against a helper that SMAppService reports
    // `.enabled` but launchd cannot reach, that probe blocks for the client's
    // full bootstrapStatusTimeoutSeconds before the error reaches the user.
    let statusCount = await helperTransport.statusCount()
    XCTAssertEqual(statusCount, 0)
  }

  func testTunDiagnosticsReportTheCoreDNSModeFromTheController() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let model = try await makeRunningTunnelModel(client: client, helperTransport: ReadyTunnelHelperTransport())
    XCTAssertTrue(model.runtimeDiagnosticsReport().tunDNSLine.hasSuffix("/ dns-mode: default"), "Unread reads as the core default")

    await client.setTunDNSModeResponse("native")
    model.refreshTunDiagnostics(includeExternal: false)
    await waitUntil { model.activeTunDNSMode == "native" }
    XCTAssertTrue(model.runtimeDiagnosticsReport().tunDNSLine.hasSuffix("/ dns-mode: native"))
    XCTAssertTrue(model.runtimeDiagnosticsReport().plainText.contains("dns-mode: native"))

    await client.setTunDNSModeResponse(nil)
    model.refreshTunDiagnostics(includeExternal: false)
    await waitUntil { model.activeTunDNSMode == nil }
    XCTAssertEqual(model.tunCoreDNSModeDisplayName, "default", "An unset core value is named, not left blank")
  }

  func testTunStopStillRefreshesHelperStatusDetail() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)
    XCTAssertFalse(model.tunHelperStatusDetail.xpcReachable)

    model.stop()
    for _ in 0..<600 where !model.tunHelperStatusDetail.xpcReachable {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    // The skip above must stay scoped to stops the helper had no part in: a TUN
    // stop still needs the authoritative reply to settle tunHelperStopUnconfirmed.
    XCTAssertTrue(model.tunHelperStatusDetail.xpcReachable)
  }

  func testStartAppliesSelectedSystemProxyRoutingMode() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()

    for _ in 0..<120 where !model.isRunning || !model.systemProxyEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertTrue(model.systemProxyEnabled)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setwebproxy Wi-Fi 127.0.0.1 7890"))
  }

  func testNetworkExtensionModeStartsUserCoreWithoutSystemProxyOrTunHelper() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let proxyPortReadiness = RecordingProxyPortReadinessProbe()
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
      transparentProxyManager: proxyManager
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      helperClient: helper,
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: proxyPortReadiness,
      defaults: Self.makeIsolatedDefaults()
    )
    XCTAssertTrue(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(excludeLAN: true, customRouteExcludeCIDRs: ["100.64.0.0/10"])
      )
    )
    model.requestProxyRoutingMode(.neProxy)
    await waitUntil { model.proxyRoutingMode == .neProxy }

    model.start()

    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertFalse(model.startInFlight)
    XCTAssertTrue(model.isRunning)
    XCTAssertFalse(model.systemProxyEnabled)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertEqual(launcher.launchCount, 1)
    let helperStartCount = await helperTransport.startCount()
    XCTAssertEqual(helperStartCount, 0)
    XCTAssertFalse(commandRunner.commands.contains { $0.contains("-setwebproxy") })
    XCTAssertEqual(proxyManager.legacyCleanupIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(proxyManager.startConfigurations.count, 1)
    XCTAssertEqual(proxyManager.startConfigurations.first?.socksHost, "127.0.0.1")
    XCTAssertEqual(proxyManager.startConfigurations.first?.socksPort, 7890)
    XCTAssertEqual(proxyManager.startConfigurations.first?.dnsCaptureEnabled, true)
    XCTAssertEqual(proxyManager.startConfigurations.first?.dnsListenHost, "127.0.0.1")
    XCTAssertEqual(proxyManager.startConfigurations.first?.dnsListenPort, 1053)
    XCTAssertEqual(proxyManager.startConfigurations.first?.dnsFakeIPEnabled, true)
    XCTAssertEqual(proxyManager.startConfigurations.first?.systemDNSOverrideEnabled, true)
    XCTAssertEqual(proxyManager.startConfigurations.first?.systemDNSServers, ["114.114.114.114"])
    XCTAssertEqual(proxyManager.startConfigurations.first?.systemDNSOverrideApplied, false)
    XCTAssertEqual(
      proxyManager.startConfigurations.first?.routeExcludeCIDRs,
      NetworkExtensionRoutingSettings.defaultLANRouteExcludeCIDRs + ["100.64.0.0/10"]
    )
    XCTAssertEqual(
      proxyPortReadiness.requests,
      [
        ProxyPortReadinessRequest(host: "127.0.0.1", port: 7890),
        ProxyPortReadinessRequest(host: "127.0.0.1", port: 1053, serviceName: "Mihomo DNS"),
      ]
    )
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114"))
    XCTAssertEqual(model.networkExtensionSystemDNSState, .applied(serviceCount: 1))

    let runtimeConfigPath = try XCTUnwrap(launcher.launchedConfigPaths.last)
    let runtimeConfig = try String(contentsOfFile: runtimeConfigPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: runtimeConfig) as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])
    XCTAssertEqual(tun["enable"] as? Bool, false)
    XCTAssertNil(tun["auto-redirect"])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["listen"] as? String, "127.0.0.1:1053")
    XCTAssertEqual(dns["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
  }

  func testRepairNetworkExtensionDNSWhileRunningReappliesOverrideWithoutRestore() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let systemProxyController = SystemProxyController(commandRunner: commandRunner)
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: systemProxyController,
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()

    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertEqual(model.networkExtensionSystemDNSState, .applied(serviceCount: 1))
    XCTAssertTrue(systemProxyController.hasManagedSystemDNSState)
    XCTAssertTrue(model.canRepairNetworkExtensionDNS)

    let commandsBeforeRepair = commandRunner.commands
    model.repairNetworkExtensionDNS()

    for _ in 0..<80 {
      let commands = commandRunner.commands
      let newCommands = commands.dropFirst(commandsBeforeRepair.count)
      if commands.filter({ $0 == "/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114" }).count >= 2
        || newCommands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty")
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    for _ in 0..<20 where model.networkExtensionSystemDNSState == .applying {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let commandsAfterRepair = commandRunner.commands
    XCTAssertEqual(
      commandsAfterRepair.filter { $0 == "/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114" }.count,
      2
    )
    XCTAssertFalse(
      commandsAfterRepair.dropFirst(commandsBeforeRepair.count).contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty")
    )
    XCTAssertEqual(model.networkExtensionSystemDNSState, .applied(serviceCount: 1))
    XCTAssertTrue(systemProxyController.hasManagedSystemDNSState)
  }

  func testUpdatingNetworkExtensionRoutingSettingsRestartsRunningNetworkExtension() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where proxyManager.startConfigurations.count < 1 || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(proxyManager.startConfigurations.count, 1)

    XCTAssertTrue(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(excludeLAN: false, customRouteExcludeCIDRs: ["100.64.0.0/10"])
      )
    )

    for _ in 0..<6_000 where proxyManager.startConfigurations.count < 2 || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertEqual(proxyManager.startConfigurations.last?.routeExcludeCIDRs, ["100.64.0.0/10"])
  }

  func testUpdatingNetworkExtensionRoutingSettingsOutsideNetworkExtensionModeOnlyPersists() throws {
    let paths = try Self.makeRuntimePaths()
    let launcher = CountingProcessLauncher()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      coreController: CoreProcessController(
        launcher: launcher,
        validator: RecordingRuntimeConfigValidator(result: .success(())),
        readinessProbe: RecordingCoreReadinessProbe(),
        reaper: RecordingCoreProcessReaper(),
        portChecker: EmptyRuntimePortChecker()
      ),
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertTrue(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(excludeLAN: false, customRouteExcludeCIDRs: ["100.64.0.0/10"])
      )
    )

    XCTAssertEqual(model.networkExtensionRoutingSettings.effectiveRouteExcludeCIDRs, ["100.64.0.0/10"])
    XCTAssertEqual(launcher.launchCount, 0)
    XCTAssertEqual(model.runtimeOwner, .stopped)
  }

  func testUpdatingNetworkExtensionRoutingSettingsRejectsInvalidCIDR() throws {
    let paths = try Self.makeRuntimePaths()
    let launcher = CountingProcessLauncher()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      coreController: CoreProcessController(
        launcher: launcher,
        validator: RecordingRuntimeConfigValidator(result: .success(())),
        readinessProbe: RecordingCoreReadinessProbe(),
        reaper: RecordingCoreProcessReaper(),
        portChecker: EmptyRuntimePortChecker()
      ),
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertFalse(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(excludeLAN: false, customRouteExcludeCIDRs: ["192.168.0.0/33"])
      )
    )

    XCTAssertEqual(model.networkExtensionRoutingSettings, .default)
    XCTAssertEqual(model.lastError, "Invalid NE route exclude CIDR: 192.168.0.0/33")
    XCTAssertEqual(launcher.launchCount, 0)
  }

  func testUpdatingNetworkExtensionRoutingSettingsRejectsInvalidDNSSettings() throws {
    let paths = try Self.makeRuntimePaths()
    let launcher = CountingProcessLauncher()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      coreController: CoreProcessController(
        launcher: launcher,
        validator: RecordingRuntimeConfigValidator(result: .success(())),
        readinessProbe: RecordingCoreReadinessProbe(),
        reaper: RecordingCoreProcessReaper(),
        portChecker: EmptyRuntimePortChecker()
      ),
      defaults: Self.makeIsolatedDefaults()
    )

    XCTAssertFalse(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(dnsListenPort: 0)
      )
    )
    XCTAssertEqual(model.lastError, "Invalid NE DNS listen port: 0")

    XCTAssertFalse(
      model.updateNetworkExtensionRoutingSettings(
        NetworkExtensionRoutingSettings(systemDNSServers: ["not-a-dns-server"])
      )
    )
    XCTAssertEqual(model.lastError, "Invalid NE system DNS server: not-a-dns-server")
    XCTAssertEqual(model.networkExtensionRoutingSettings, .default)
    XCTAssertEqual(launcher.launchCount, 0)
  }

  func testNetworkExtensionDiagnosticsPollingPublishesEventsAndStopsAfterStop() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let diagnosticsURL = paths.appSupport
      .appendingPathComponent("Diagnostics", isDirectory: true)
      .appendingPathComponent(NetworkExtensionRuntimeConstants.diagnosticsFilename)
    let controller = CoreProcessController(
      launcher: CountingProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
      transparentProxyManager: proxyManager,
      diagnosticsURL: diagnosticsURL
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.runtimeOwner, .networkExtension)

    try Self.writeNetworkExtensionDiagnostics(
      NetworkExtensionDiagnosticsSnapshot(
        activeBridgeCount: 1,
        bypassCount: 1,
        errorCount: 0,
        recentBypasses: [
          NetworkExtensionDiagnosticEvent(
            id: "bypass-before-stop",
            message: "Bypassed self/core flow.",
            sourceAppSigningIdentifier: "io.github.clashmax.ClashMax"
          ),
        ],
        recentErrors: [],
        updatedAt: Date()
      ),
      to: diagnosticsURL
    )

    for _ in 0..<300 {
      model.runtimeData.flushPendingLogs()
      if model.logs.contains(where: { $0.message.contains("bypass-before-stop") || $0.message.contains("NE bypass") }) {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    model.runtimeData.flushPendingLogs()
    XCTAssertTrue(model.logs.contains { $0.message.contains("NE bypass") && $0.message.contains("io.github.clashmax.ClashMax") })

    model.stop()
    for _ in 0..<160 where model.runtimeOwner != .stopped {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    model.runtimeData.flushPendingLogs()
    let logCountAfterStop = model.logs.count
    try Self.writeNetworkExtensionDiagnostics(
      NetworkExtensionDiagnosticsSnapshot(
        activeBridgeCount: 0,
        bypassCount: 2,
        errorCount: 0,
        recentBypasses: [
          NetworkExtensionDiagnosticEvent(id: "bypass-after-stop", message: "After stop bypass."),
        ],
        recentErrors: [],
        updatedAt: Date()
      ),
      to: diagnosticsURL
    )
    try? await Task.sleep(nanoseconds: 1_200_000_000)
    model.runtimeData.flushPendingLogs()

    XCTAssertEqual(model.logs.count, logCountAfterStop)
    XCTAssertFalse(model.logs.contains { $0.message.contains("After stop bypass") })
  }

  func testNetworkExtensionManualRefreshUpdatesDiagnosticsSnapshotWithoutPublishingRuntimeLogs() async throws {
    let paths = try Self.makeRuntimePaths()
    let diagnosticsURL = paths.appSupport
      .appendingPathComponent("Diagnostics", isDirectory: true)
      .appendingPathComponent(NetworkExtensionRuntimeConstants.diagnosticsFilename)
    let proxyManager = RecordingTransparentProxyManager(currentStatus: .notConfigured)
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(
        snapshots: [
          SystemExtensionSnapshot(
            isEnabled: true,
            isAwaitingUserApproval: false,
            isUninstalling: false
          ),
        ]
      ),
      transparentProxyManager: proxyManager,
      diagnosticsURL: diagnosticsURL
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      networkExtensionController: networkExtensionController,
      defaults: Self.makeIsolatedDefaults()
    )
    try Self.writeNetworkExtensionDiagnostics(
      NetworkExtensionDiagnosticsSnapshot(
        activeBridgeCount: 0,
        bypassCount: 1,
        errorCount: 1,
        recentBypasses: [
          NetworkExtensionDiagnosticEvent(id: "manual-refresh-bypass", message: "Manual refresh bypass."),
        ],
        recentErrors: [
          NetworkExtensionDiagnosticEvent(id: "manual-refresh-error", message: "Manual refresh error."),
        ],
        updatedAt: Date()
      ),
      to: diagnosticsURL
    )

    model.refreshNetworkExtensionStatus()
    for _ in 0..<60 where model.networkExtensionController.diagnostics.recentBypasses.isEmpty {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    model.runtimeData.flushPendingLogs()

    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertEqual(model.networkExtensionController.vpnStatus, .notConfigured)
    XCTAssertTrue(model.networkExtensionController.diagnostics.recentBypasses.contains { $0.id == "manual-refresh-bypass" })
    XCTAssertTrue(model.networkExtensionController.diagnostics.recentErrors.contains { $0.id == "manual-refresh-error" })
    XCTAssertFalse(model.logs.contains { $0.message.contains("NE bypass") || $0.message.contains("NE error") })
    XCTAssertFalse(model.logs.contains { $0.message.contains("Manual refresh") })
  }

  func testNetworkExtensionModeChecksMixedPortBeforeStartingTransparentProxy() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    proxyManager.onStart = { events.append("networkExtensionStart") }
    let proxyPortReadiness = RecordingProxyPortReadinessProbe()
    proxyPortReadiness.onProbe = { events.append("proxyPortReady") }
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: proxyPortReadiness,
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)

    model.start()

    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(Array(events.values.prefix(3)), ["proxyPortReady", "proxyPortReady", "networkExtensionStart"])
    XCTAssertEqual(
      proxyPortReadiness.requests,
      [
        ProxyPortReadinessRequest(host: "127.0.0.1", port: 7890),
        ProxyPortReadinessRequest(host: "127.0.0.1", port: 1053, serviceName: "Mihomo DNS"),
      ]
    )
  }

  func testNetworkExtensionMixedPortReadinessFailureStopsCoreAndSkipsTransparentProxy() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let proxyPortReadiness = RecordingProxyPortReadinessProbe(
      result: .failure(AppError.coreNotReady("mixed-port refused"))
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: proxyPortReadiness,
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)

    model.start()

    for _ in 0..<6_000 where model.startInFlight || model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.lastError?.contains("mixed-port refused") == true)
    XCTAssertEqual(proxyManager.startConfigurations, [])
    XCTAssertEqual(events.values, ["coreStop"])
  }

  func testNetworkExtensionMixedPortReadinessFailureNamesTheCoreBindErrorInTheBanner() async throws {
    // Issue #33 end to end for root cause A: the probe only knows "no SOCKS5 reply"; the banner
    // must carry the core's own "Start Mixed(http+socks) server error" explanation.
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = FakeProcessLauncher()
    launcher.process.stubbedOutputTail = """
    time="2026-09-16T07:04:17.614737000+08:00" level=info msg="HTTP proxy listening at: 127.0.0.1:7890"
    time="2026-09-16T07:04:17.614803000+08:00" level=error msg="Start Mixed(http+socks) server error: listen tcp 127.0.0.1:7890: bind: address already in use"
    """
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let proxyPortReadiness = RecordingProxyPortReadinessProbe(
      result: .failure(AppError.coreNotReady(
        "Mihomo mixed-port 127.0.0.1:7890 did not accept SOCKS5 traffic. Something accepted the TCP connection on 127.0.0.1:7890 but did not answer a SOCKS5 greeting within 0.5s; that listener is not Mihomo's mixed-port."
      ))
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: proxyPortReadiness,
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)

    model.start()
    await waitUntil { !model.startInFlight && model.lastError != nil }

    let banner = try XCTUnwrap(model.lastError)
    XCTAssertTrue(
      banner.hasPrefix("Mihomo controller did not become ready. Mihomo started but could not open its mixed-port 127.0.0.1:7890: address already in use."),
      banner
    )
    let details = try XCTUnwrap(model.lastErrorDetails)
    XCTAssertTrue(details.contains("Mihomo reported: Start Mixed(http+socks) server error: listen tcp 127.0.0.1:7890: bind: address already in use"), details)
    XCTAssertTrue(details.contains("sudo lsof -nP -iTCP:7890 -sTCP:LISTEN"), details)
    XCTAssertTrue(details.contains("Probe result: Mihomo mixed-port 127.0.0.1:7890 did not accept SOCKS5 traffic."), details)
    XCTAssertEqual(proxyManager.startConfigurations, [])
    XCTAssertFalse(model.isRunning)
    model.runtimeData.flushPendingLogs()
    let errorLogs = model.logs.filter { $0.level == "error" }.map(\.message)
    XCTAssertEqual(
      errorLogs.filter { $0.hasPrefix("Mixed-port readiness failed: Mihomo started but could not open its mixed-port") }.count,
      1,
      errorLogs.joined(separator: "\n")
    )
  }

  func testStartLogsWhenTheProfileDeclaresItsOwnInboundPorts() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try """
    port: 7890
    socks-port: 7891
    proxies:
      - { name: Japan, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Japan, DIRECT] }
    rules:
      - MATCH,Proxy
    """.write(to: configURL, atomically: true, encoding: .utf8)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()
    await waitUntil { model.isRunning || model.lastError != nil }

    XCTAssertNil(model.lastError)
    XCTAssertTrue(model.isRunning)
    let runtimeConfigPath = try XCTUnwrap(launcher.launchedConfigPaths.last)
    let yaml = try XCTUnwrap(Yams.load(yaml: String(contentsOfFile: runtimeConfigPath, encoding: .utf8)) as? [String: Any])
    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertNil(yaml["port"])
    XCTAssertNil(yaml["socks-port"])
    model.runtimeData.flushPendingLogs()
    let infoLogs = model.logs.filter { $0.level == "info" }.map(\.message)
    XCTAssertTrue(
      infoLogs.contains("Runtime config: Ignored the profile's own inbound listener ports (port: 7890, socks-port: 7891); ClashMax only exposes mixed-port."),
      infoLogs.joined(separator: "\n")
    )
  }

  func testStoppingNetworkExtensionStopsTunnelBeforeMihomoCore() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let commandRunner = DNSRestoreEventCommandRunner(outputs: Self.defaultNetworkSetupOutputs(), events: events)
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
      transparentProxyManager: proxyManager
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertFalse(model.startInFlight)

    model.stop()

    for _ in 0..<160 where model.runtimeOwner != .stopped {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(Array(events.values.prefix(3)), ["networkExtensionStop", "dnsRestore", "coreStop"])
    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
  }

  func testNetworkExtensionCoreCrashKeepsStopAvailableAndStopsTransparentProxy() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = FakeProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    launcher.process.finish(exitCode: 2)
    for _ in 0..<60 {
      if case .crashed = model.dashboardRuntimeState {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.dashboardRuntimeState, .crashed(message: "mihomo exited with code 2"))
    XCTAssertEqual(model.statusSummary, "Crashed: mihomo exited with code 2")
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.canStopRuntime)

    let redundantCoreStop = await controller.stop()
    XCTAssertTrue(redundantCoreStop.succeeded)
    XCTAssertEqual(model.dashboardRuntimeState, .crashed(message: "mihomo exited with code 2"))
    XCTAssertEqual(model.statusSummary, "Crashed: mihomo exited with code 2")
    XCTAssertTrue(model.canStopRuntime)

    model.stop()

    for _ in 0..<6_000 where model.runtimeOwner != .stopped {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
  }

  func testNetworkExtensionStopErrorKeepsMihomoCoreRunning() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    proxyManager.stopError = AppError.coreNotReady("transparent proxy stop refused")
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let systemProxyController = SystemProxyController(commandRunner: commandRunner)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: systemProxyController,
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertFalse(model.startInFlight)

    model.stop()

    for _ in 0..<160 where proxyManager.stopIdentifiers.isEmpty {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    for _ in 0..<160 where model.lastError?.contains("Could not stop Network Extension cleanly") != true {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(events.values, ["networkExtensionStop"])
    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertTrue(model.isRunning)
    XCTAssertTrue(systemProxyController.hasManagedSystemDNSState)
    XCTAssertFalse(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty"))
    XCTAssertTrue(model.lastError?.contains("Could not stop Network Extension cleanly") == true)
    XCTAssertTrue(model.lastError?.contains("transparent proxy stop refused") == true)
  }

  func testNetworkExtensionStopStillActiveKeepsMihomoCoreRunning() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected, stopStatus: .disconnecting)
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let systemProxyController = SystemProxyController(commandRunner: commandRunner)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: systemProxyController,
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<400 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertFalse(model.startInFlight)

    model.stop()

    for _ in 0..<160 where proxyManager.stopIdentifiers.isEmpty {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    for _ in 0..<160 where model.lastError?.contains("Could not stop Network Extension cleanly") != true {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(events.values, ["networkExtensionStop"])
    XCTAssertEqual(model.runtimeOwner, .networkExtension)
    XCTAssertTrue(model.isRunning)
    XCTAssertEqual(model.networkExtensionController.vpnStatus, .disconnecting)
    XCTAssertTrue(systemProxyController.hasManagedSystemDNSState)
    XCTAssertFalse(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty"))
    XCTAssertTrue(model.lastError?.contains("Could not stop Network Extension cleanly") == true)
    XCTAssertTrue(model.lastError?.contains("Disconnecting") == true)
  }

  func testTerminationAfterNetworkExtensionStopErrorStopsMihomoCoreAndClearsLocalRuntime() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    proxyManager.stopError = AppError.coreNotReady("transparent proxy stop refused")
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let publicIPInfo = Self.makePublicIPInfo(ip: "203.0.113.9", fetchedAt: Date(timeIntervalSince1970: 1_000))
    let publicIPFetcher = RecordingPublicIPInfoFetcher(infos: [publicIPInfo], delayNanoseconds: 800_000_000)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      publicIPInfoClient: publicIPFetcher,
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    model.refreshPublicIPInfo(force: true)
    try? await Task.sleep(nanoseconds: 20_000_000)

    let didCleanUp = await model.prepareForTermination()

    XCTAssertTrue(didCleanUp)
    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(Array(events.values.prefix(2)), ["networkExtensionStop", "coreStop"])
    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(model.publicIPInfoState, .idle)
    XCTAssertTrue(model.lastError?.contains("Could not stop Network Extension cleanly") == true)
    XCTAssertTrue(model.lastError?.contains("transparent proxy stop refused") == true)
  }

  func testTerminationAfterNetworkExtensionStopStillActiveStopsMihomoCoreAndKeepsError() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected, stopStatus: .disconnecting)
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let didCleanUp = await model.prepareForTermination()

    XCTAssertTrue(didCleanUp)
    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
    XCTAssertEqual(Array(events.values.prefix(2)), ["networkExtensionStop", "coreStop"])
    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(model.networkExtensionController.vpnStatus, .disconnecting)
    XCTAssertTrue(model.lastError?.contains("Could not stop Network Extension cleanly") == true)
    XCTAssertTrue(model.lastError?.contains("Disconnecting") == true)
  }

  func testTerminationReturnsFalseWhenMihomoCoreCannotStop() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = UnstoppableProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .connected)
    proxyManager.stopError = AppError.coreNotReady("transparent proxy stop refused")
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: proxyManager
      ),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    for _ in 0..<160 where model.runtimeOwner != .networkExtension || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let didCleanUp = await model.prepareForTermination()

    XCTAssertFalse(didCleanUp)
    XCTAssertEqual(Array(events.values.prefix(3)), ["networkExtensionStop", "coreStop", "coreKill"])
    XCTAssertTrue(launcher.process.isRunning)
    XCTAssertTrue(model.lastError?.contains("Could not stop Network Extension cleanly") == true)
  }

  func testNetworkExtensionStartFailureStopsMihomoCore() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(startStatus: .disconnected)
    proxyManager.lastDisconnectErrorMessage = "transparent proxy refused"
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
      transparentProxyManager: proxyManager
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()

    for _ in 0..<6_000 where model.startInFlight || model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(model.lastError, "transparent proxy refused")
    XCTAssertEqual(events.values, ["coreStop"])
    XCTAssertEqual(proxyManager.stopIdentifiers, [])
  }

  func testNetworkExtensionStartTimeoutWithActiveStatusStopsTransparentProxyBeforeCore() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let events = StopEventRecorder()
    let launcher = OrderedProcessLauncher(events: events)
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let proxyManager = RecordingTransparentProxyManager(currentStatus: .connecting, startStatus: .connecting)
    proxyManager.startError = NetworkExtensionControllerError.transparentProxyStartTimedOut(.connecting)
    proxyManager.onStop = { events.append("networkExtensionStop") }
    let networkExtensionController = NetworkExtensionController(
      systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
      transparentProxyManager: proxyManager
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()

    for _ in 0..<6_000 where model.startInFlight || model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.runtimeOwner, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.lastError?.contains("NE transparent proxy did not become connected before timeout") == true)
    XCTAssertEqual(Array(events.values.prefix(2)), ["networkExtensionStop", "coreStop"])
    XCTAssertEqual(proxyManager.stopIdentifiers, [NetworkExtensionController.providerBundleIdentifier])
  }

  func testProxyRoutingModesIncludeNEProxy() {
    XCTAssertTrue(ProxyRoutingMode.allCases.contains(.neProxy))
    XCTAssertEqual(ProxyRoutingMode.neProxy.displayName, String(localized: "NE Proxy"))
  }

  func testNetworkExtensionLegacyPersistedModeLoads() throws {
    let defaults = try Self.makeIsolatedDefaults()
    try defaults.set(
      XCTUnwrap("\"networkExtensionExperimental\"".data(using: .utf8)),
      forKey: Self.proxyRoutingModeDefaultsKey
    )
    let paths = try Self.makeRuntimePaths()

    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults
    )

    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertNil(model.lastError)
    XCTAssertNil(model.appNotice)
    let persistedData = try XCTUnwrap(defaults.data(forKey: Self.proxyRoutingModeDefaultsKey))
    let persistedMode = try JSONDecoder().decode(ProxyRoutingMode.self, from: persistedData)
    XCTAssertEqual(persistedMode, .neProxy)
    XCTAssertEqual(persistedMode.rawValue, "networkExtensionExperimental")
  }

  func testNetworkExtensionCanBeSelected() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )

    model.setProxyRoutingMode(.neProxy)

    XCTAssertEqual(model.proxyRoutingMode, .neProxy)
    XCTAssertNil(model.lastError)
    XCTAssertNil(model.appNotice)
  }

  /// Global shortcuts used to sit behind a developer switch and were silently dead without it.
  /// Configuring a binding is now enough for it to register.
  func testGlobalShortcutsRegisterAsSoonAsTheyAreConfigured() throws {
    let paths = try Self.makeRuntimePaths()
    let registrar = RecordingAppGlobalShortcutRegistrar()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      globalShortcutRegistrar: registrar
    )
    let shortcut = try XCTUnwrap(KeyboardShortcutDescriptor(string: "cmd+shift+p"))

    model.globalShortcutSettings = GlobalShortcutSettings(bindings: [
      GlobalShortcutBinding(action: .startStop, shortcut: shortcut, enabled: true),
    ])

    XCTAssertEqual(registrar.registrations.map(\.action), [.startStop])
    XCTAssertEqual(model.shortcutRegistrationStatus?.registeredCount, 1)
    XCTAssertTrue(model.shortcutRegistrationStatus?.failures.isEmpty == true)
  }

  func testGlobalShortcutRegistrationFailureUpdatesPublishedStatus() throws {
    let paths = try Self.makeRuntimePaths()
    let shortcut = try XCTUnwrap(KeyboardShortcutDescriptor(string: "cmd+shift+p"))
    let failure = GlobalShortcutRegistrationFailure(
      action: .startStop,
      shortcut: shortcut,
      reason: "taken by the system"
    )
    let registrar = RecordingAppGlobalShortcutRegistrar(failuresToReturn: [failure])
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults(),
      globalShortcutRegistrar: registrar
    )

    model.globalShortcutSettings = GlobalShortcutSettings(bindings: [
      GlobalShortcutBinding(action: .startStop, shortcut: shortcut, enabled: true),
    ])

    XCTAssertEqual(model.shortcutRegistrationStatus?.failures, [failure])
    XCTAssertTrue(model.shortcutRegistrationStatus?.errorMessage?.contains("taken by the system") == true)
  }

  func testGlobalShortcutsAreRegisteredFromPersistedSettingsAtLaunch() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let shortcut = try XCTUnwrap(KeyboardShortcutDescriptor(string: "cmd+shift+p"))

    // Seed the suite the way a previous launch would have left it. Assigning through a throwaway
    // store persists via its didSet, so this needs no knowledge of the defaults keys or encoding.
    let seed = PersistedSettingsStore(defaults: defaults)
    seed.globalShortcutSettings = GlobalShortcutSettings(bindings: [
      GlobalShortcutBinding(action: .startStop, shortcut: shortcut, enabled: true),
    ])

    let registrar = RecordingAppGlobalShortcutRegistrar()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: defaults,
      globalShortcutRegistrar: registrar
    )

    // Nothing is assigned to model.globalShortcutSettings here on purpose. Under the old
    // @Published pipeline, subscribing emitted the current value once, so installGlobalShortcuts
    // ran for free during setupBindings. `didSet` does not fire during init, so setupBindings now
    // primes this explicitly (installGlobalShortcuts(settings.globalShortcutSettings)) —
    // otherwise shortcuts a user already configured would never register at launch.
    XCTAssertEqual(registrar.registrations.map(\.action), [.startStop])
    XCTAssertEqual(model.shortcutRegistrationStatus?.registeredCount, 1)
  }

  func testSubscriptionFetchSettingsHookObservesTheNewValue() throws {
    let store = try PersistedSettingsStore(defaults: Self.makeIsolatedDefaults())

    // The real handler takes no parameter and re-reads the store, exactly like
    // ProfileCoordinator.rescheduleSubscriptionAutoUpdates does.
    var observed: SubscriptionFetchSettings?
    store.onSubscriptionFetchSettingsChange = { [weak store] in
      observed = store?.subscriptionFetchSettings
    }

    var updated = store.subscriptionFetchSettings
    updated.automaticUpdatesEnabled = true
    updated.defaultUpdateIntervalMinutes = 90
    store.subscriptionFetchSettings = updated

    // @Published published from willSet, so this read returned the OLD interval and subscription
    // auto-updates were rescheduled against stale settings. didSet fires after the write.
    XCTAssertEqual(observed?.defaultUpdateIntervalMinutes, 90)
    XCTAssertEqual(observed?.automaticUpdatesEnabled, true)
  }

  func testNetworkExtensionRefreshClearsPublishedApprovalErrorAfterApproval() async throws {
    let paths = try Self.makeRuntimePaths()
    let requester = StaticSystemExtensionRequester(activationState: .requiresApproval)
    let proxyManager = RecordingTransparentProxyManager(currentStatus: .notConfigured)
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: requester,
        transparentProxyManager: proxyManager
      ),
      defaults: Self.makeIsolatedDefaults()
    )

    model.installNetworkExtension()
    for _ in 0..<60 where model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(model.lastError, "System Extension requires approval in System Settings.")

    requester.snapshots = [
      SystemExtensionSnapshot(
        isEnabled: true,
        isAwaitingUserApproval: false,
        isUninstalling: false
      ),
    ]
    model.refreshNetworkExtensionStatus()
    for _ in 0..<60 where model.lastError != nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.networkExtensionController.systemExtensionState, .activated)
    XCTAssertEqual(model.networkExtensionController.vpnStatus, .notConfigured)
  }

  func testNetworkExtensionRefreshDoesNotClearNonNetworkExtensionError() async throws {
    let paths = try Self.makeRuntimePaths()
    let requester = StaticSystemExtensionRequester(
      snapshots: [
        SystemExtensionSnapshot(
          isEnabled: true,
          isAwaitingUserApproval: false,
          isUninstalling: false
        ),
      ]
    )
    let proxyManager = RecordingTransparentProxyManager(currentStatus: .notConfigured)
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: requester,
        transparentProxyManager: proxyManager
      ),
      defaults: Self.makeIsolatedDefaults()
    )
    model.lastError = "Non-NE validation failed."

    model.refreshNetworkExtensionStatus()
    for _ in 0..<60 where requester.propertyIdentifiers.isEmpty {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.lastError, "Non-NE validation failed.")
    XCTAssertEqual(model.networkExtensionController.systemExtensionState, .activated)
  }

  func testTunStartWaitsForControllerReadinessBeforePublishingRunningState() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = AppModel(
      paths: paths,
      profileStore: store,
      helperClient: helper,
      tunnelReadinessProbe: FailingCoreReadinessProbe(message: "controller refused connection")
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }
    XCTAssertTrue(model.tunHelperPreparationState.isReady)

    model.start()

    for _ in 0..<120 where model.startInFlight || model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let startCount = await helperTransport.startCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(startCount, 1)
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(model.lastError?.contains("controller refused connection") == true)
  }

  func testStoppingWhileTunHelperStartIsPendingStopsHelperAfterItsReply() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ControllableStartTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: RecordingTunRuntimeInspector(snapshots: [.empty]),
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()
    for _ in 0..<160 {
      let startCount = await helperTransport.startCount()
      if startCount == 1 { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    model.stop()
    await helperTransport.releaseNextStart()
    for _ in 0..<1_000 {
      let stopCount = await helperTransport.stopCount()
      if stopCount == 1, !model.needsTerminationCleanup { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let startCount = await helperTransport.startCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(startCount, 1)
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.startInFlight)
    XCTAssertFalse(model.isRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertNil(model.tunHelperPID)
  }

  func testStartRequestedDuringStopWaitsForPendingTunStartCleanup() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ControllableStartTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      tunRuntimeInspector: RecordingTunRuntimeInspector(snapshots: [.empty]),
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()
    for _ in 0..<160 {
      let startCount = await helperTransport.startCount()
      if startCount == 1 { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    model.stop()
    model.start()
    await helperTransport.releaseNextStart()
    for _ in 0..<1_000 {
      let startCount = await helperTransport.startCount()
      if startCount == 2 { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    await helperTransport.releaseNextStart()
    for _ in 0..<240 where !model.isRunning && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let startCount = await helperTransport.startCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(startCount, 2)
    XCTAssertEqual(stopCount, 1)
    XCTAssertTrue(model.isRunning)
    XCTAssertTrue(model.tunEnabled)
    XCTAssertNil(model.lastError)
  }

  func testTunStartAppliesSystemDNSAndStopRestoresIt() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()

    for _ in 0..<160 where !model.isRunning && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(model.isRunning)
    XCTAssertTrue(model.tunEnabled)
    XCTAssertEqual(model.tunHelperPID, 99)
    XCTAssertEqual(model.tunSystemDNSState, .applied(serviceCount: 1))
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114"))

    model.stop()
    for _ in 0..<160 where model.isRunning || model.tunnelCoreRunning || model.tunEnabled {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertFalse(model.isRunning)
    XCTAssertNil(model.tunHelperPID)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty"))
    XCTAssertEqual(model.tunSystemDNSState, .restored)
  }

  func testTunSystemDNSApplyFailureStopsHelperAndDoesNotPublishRunningState() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let commandRunner = FailingDNSApplyCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()

    for _ in 0..<160 where model.startInFlight || model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.isRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertNil(model.tunHelperPID)
    XCTAssertTrue(model.lastError?.contains("Injected DNS failure") == true)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty"))
  }

  func testTunStartPublishesDiagnosticsAfterSystemDNSApply() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let snapshot = Self.tunDiagnosticsSnapshot(
      checks: [
        TunDiagnosticCheck(id: "controller", title: "Controller", status: .pass, message: "ready"),
        TunDiagnosticCheck(id: "system-dns", title: "System DNS", status: .pass, message: "applied"),
      ],
      includeExternal: true,
      time: 1
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [snapshot])
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: inspector,
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()

    for _ in 0..<160 where model.tunDiagnostics.checks.isEmpty && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(model.isRunning)
    XCTAssertEqual(model.tunDiagnostics, snapshot)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.count, 1)
    XCTAssertEqual(configurations.first?.helperPID, 99)
    XCTAssertEqual(configurations.first?.systemDNSState, .applied(serviceCount: 1))
    XCTAssertEqual(configurations.first?.includeExternal, true)
  }

  func testTunDiagnosticFailureDoesNotUndoRunningTunnel() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let snapshot = Self.tunDiagnosticsSnapshot(
      checks: [
        TunDiagnosticCheck(
          id: "interface",
          title: "TUN Interface",
          status: .fail,
          message: "No utun interface was found."
        ),
      ],
      includeExternal: true,
      time: 2
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [snapshot])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: inspector,
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }

    model.start()

    for _ in 0..<160 where model.tunDiagnostics.checks.isEmpty && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(model.isRunning)
    XCTAssertTrue(model.tunEnabled)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.tunDiagnostics.overallStatus, .fail)
  }

  func testSwitchingNodeRetestsExternalConnectivityInTunMode() async throws {
    let target = ProxyNode(name: "B", type: "direct", delay: nil, isSelectable: true)
    var group = ProxyGroup(name: "Choice", type: "select", selected: "A", nodes: [target])
    let previousGroup = group
    group.selected = target.name
    let snapshots = [TunDiagnosticStatus.fail, .pass].enumerated().map { index, status in
      Self.tunDiagnosticsSnapshot(
        checks: [TunDiagnosticCheck(id: "external-tcp", title: "External TCP", status: status, message: status.displayName)],
        includeExternal: true, time: TimeInterval(index)
      )
    }
    let inspector = RecordingTunRuntimeInspector(snapshots: snapshots)
    let model = try await makeRunningTunnelModel(
      client: RecordingMihomoController(proxyGroupsResponse: [group], testDelayResult: 0),
      helperTransport: ReadyTunnelHelperTransport(), tunRuntimeInspector: inspector
    )
    model.proxyGroups = [previousGroup]
    model.refreshTunDiagnostics()
    await waitUntil { model.tunDiagnostics == snapshots[0] }

    try await model.selectProxyForIntent(groupName: group.name, nodeName: target.name)

    await waitUntil { model.tunDiagnostics == snapshots[1] }
    let requests = await inspector.configurations()
    XCTAssertEqual(requests.map(\.includeExternal), [true, true])
  }

  func testTunDiagnosticsManualRefreshUsesRequestedExternalProbeFlag() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let first = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "controller", title: "Controller", status: .pass, message: "ready")],
      includeExternal: true,
      time: 3
    )
    let second = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "external-tcp", title: "External TCP", status: .skipped, message: "skipped")],
      includeExternal: false,
      time: 4
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [first, second])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: inspector,
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }
    model.start()
    for _ in 0..<160 where model.tunDiagnostics.updatedAt != first.updatedAt && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    model.refreshTunDiagnostics(includeExternal: false)
    for _ in 0..<160 where model.tunDiagnostics.updatedAt != second.updatedAt {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.tunDiagnostics, second)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.map(\.includeExternal), [true, false])
  }

  func testTunDiagnosticsRefreshUsesLiveHelperStatusInsteadOfCachedStartupPID() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helper = TunnelHelperClient(
      transport: StoppedStatusAfterStartTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let snapshot = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "helper-pid", title: "Helper PID", status: .fail, message: "stopped")],
      includeExternal: false,
      time: 41
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [snapshot])
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: inspector,
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }
    model.start()

    for _ in 0..<160 where model.tunDiagnostics.updatedAt != snapshot.updatedAt && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(model.isRunning)
    XCTAssertNil(model.tunHelperPID)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.first?.helperPID, nil)
  }

  func testRepairTunDNSReappliesOverrideAndRefreshesDiagnostics() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let first = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "system-dns", title: "System DNS", status: .pass, message: "applied")],
      includeExternal: true,
      time: 5
    )
    let repaired = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "system-dns", title: "System DNS", status: .pass, message: "repaired")],
      includeExternal: false,
      time: 6
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [first, repaired])
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    // Build a running TUN model via makeRunningTunnelModel (mock controller, no
    // real start()) instead of AppModel.start(). The real start() creates a real
    // MihomoAPIClient and opens real 127.0.0.1:9097 HTTP/websocket connections
    // whose failures clobbered lastError and starved the repair task — the source
    // of this test's residual flake. repairTunDNS only needs tunnel running state.
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector,
      systemProxyController: SystemProxyController(commandRunner: commandRunner)
    )
    model.tunSettings = .default

    // Establish the pre-repair "applied" diagnostics baseline that the real start
    // sequence would have produced (refreshTunDiagnostics(includeExternal: true)
    // at the end of runStartSequence), consuming the inspector's `first` snapshot
    // so the single repair refresh below dispenses `repaired`.
    model.refreshTunDiagnostics(includeExternal: true)
    for _ in 0..<500 where model.tunDiagnostics.updatedAt != first.updatedAt {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let applyCommand = "/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114"
    let initialApplyCount = commandRunner.commands.filter { $0 == applyCommand }.count
    model.repairTunDNS()

    // Wait on the exact observable state the assertions check. `tunDiagnostics ==
    // repaired` is the repair path's terminal write (refreshTunDiagnostics's
    // detached task sets it after recording the includeExternal:false inspect
    // config and after tunSystemDNSState is already .applied).
    for _ in 0..<500 where commandRunner.commands.filter({ $0 == applyCommand }).count <= initialApplyCount
      || model.tunSystemDNSState != .applied(serviceCount: 1)
      || model.tunDiagnostics != repaired
    {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.tunSystemDNSState, .applied(serviceCount: 1))
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.tunDiagnostics, repaired)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.last?.includeExternal, false)
  }

  /// Issue #19: the runtime can look healthy while macOS still hands every app to a proxy port
  /// nothing serves. Diagnostics have to read the live state, and the fix is a proxy toggle —
  /// not a helper restart.
  func testResidualSystemProxyIsReadFromTheLiveStateAndDisabledOnDemand() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    var outputs = Self.defaultNetworkSetupOutputs()
    // A System Proxy stranded on the preview runtime port the running core does not serve.
    outputs["/usr/sbin/networksetup -getwebproxy Wi-Fi"] = "Enabled: Yes\nServer: 127.0.0.1\nPort: 17890\n"
    let commandRunner = RecordingCommandRunner(outputs: outputs)
    let inspector = RecordingTunRuntimeInspector(snapshots: [])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector,
      systemProxyController: SystemProxyController(commandRunner: commandRunner)
    )

    model.refreshTunDiagnostics(includeExternal: false)
    for _ in 0..<500 where !model.hasResidualSystemProxy {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertEqual(model.residualSystemProxyEntries.map(\.summary), ["Wi-Fi HTTP → 127.0.0.1:17890"])
    XCTAssertTrue(model.canDisableResidualSystemProxy)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.first?.servedLocalProxyPorts, [model.currentRuntimeOverrides.mixedPort])
    XCTAssertEqual(
      configurations.first?.systemProxyState,
      .entries([LocalSystemProxyEntry(service: "Wi-Fi", kind: "HTTP", host: "127.0.0.1", port: 17_890)])
    )

    let disableCommand = "/usr/sbin/networksetup -setwebproxystate Wi-Fi off"
    model.disableResidualSystemProxy()
    for _ in 0..<500 where !commandRunner.commands.contains(disableCommand) && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(commandRunner.commands.contains(disableCommand))
    XCTAssertNil(model.lastError)
    let restartCount = await helperTransport.restartCount()
    let startCount = await helperTransport.startCount()
    XCTAssertEqual(restartCount, 0)
    XCTAssertEqual(startCount, 0)
  }

  /// Issue #19: macOS split routes leave the default route on the physical interface even when
  /// TUN is carrying traffic. The cheap route-table pass cannot tell that apart from a dead TUN,
  /// so a bare route warning has to be confirmed by live probes before anything gets restarted.
  func testRoutingRepairConfirmsARouteWarningWithLiveProbesInsteadOfRestartingTheHelper() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeWarning = Self.tunDiagnosticsSnapshot(
      checks: [
        TunDiagnosticCheck(
          id: "default-route",
          title: "TUN Route",
          status: .warn,
          message: "Route to 1.1.1.1 is not using the configured TUN device."
        ),
      ],
      includeExternal: false,
      time: 11
    )
    let confirmed = Self.tunDiagnosticsSnapshot(
      checks: [
        TunDiagnosticCheck(
          id: "default-route",
          title: "TUN Route",
          status: .info,
          message: "Route to 1.1.1.1 is not using the configured TUN device. Live TCP and UDP probes still reached the network, so traffic is flowing."
        ),
      ],
      includeExternal: true,
      time: 12
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeWarning, confirmed])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )
    model.tunSettings = .default

    model.repairTunRouting()
    for _ in 0..<800 where model.tunDiagnostics != confirmed && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.tunDiagnostics, confirmed)
    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.map(\.includeExternal), [false, true])
    let restartCount = await helperTransport.restartCount()
    let startCount = await helperTransport.startCount()
    XCTAssertEqual(restartCount, 0, "Live probes contradicted the route warning, so nothing needed restarting.")
    XCTAssertEqual(startCount, 0)
  }

  func testTunStopDisablesMihomoTunBeforeStoppingHelper() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)

    model.stop()
    for _ in 0..<160 {
      let currentStopCount = await helperTransport.stopCount()
      if currentStopCount > 0, !model.tunnelCoreRunning, !model.tunEnabled { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let tunEnabledUpdates = await client.tunEnabledUpdateValues()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(tunEnabledUpdates, [false])
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
  }

  func testTunStopRejectsHelperReplyThatStillReportsRunning() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = StopStillRunningTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)

    model.stop()
    for _ in 0..<300 where model.lastError == nil || !model.needsTerminationCleanup {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let stopCount = await helperTransport.stopCount()
    XCTAssertTrue(model.lastError?.contains("Helper reported stop success but TUN is still running.") == true)
    XCTAssertTrue(model.needsTerminationCleanup)
    XCTAssertEqual(stopCount, 1)
  }

  func testTunStopWithHelperStopTimedOutKeepsCleanupPendingAndDropsTheQueuedStart() async throws {
    // Issue #33: the helper now answers ok:false running:true (stopTimedOut) instead of "stopped"
    // while its root Mihomo is still tearing down. A queued restart must not launch a user-mode
    // core next to it.
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = StopTimedOutTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)

    model.restart()
    await waitUntil { model.lastError != nil && model.runtimeOwner == .stopped }

    let banner = try XCTUnwrap(model.lastError)
    XCTAssertTrue(banner.hasPrefix("Could not stop TUN helper cleanly: TUN helper could not stop Mihomo (PID 99) in time"), banner)
    XCTAssertTrue(banner.contains("click Stop again"), banner)
    XCTAssertTrue(model.needsTerminationCleanup)
    // Give a wrongly re-queued start time to reach the transport (it would start with a second
    // stop cycle, because tunHelperStopUnconfirmed routes start() back through the stop path).
    try? await Task.sleep(nanoseconds: 300_000_000)
    let stopCount = await helperTransport.stopCount()
    let startCount = await helperTransport.startCount()
    XCTAssertEqual(stopCount, 1, "the queued start must be dropped, not turned into another stop cycle")
    XCTAssertEqual(startCount, 0, "the queued start must be dropped while the helper's Mihomo is unconfirmed")
    XCTAssertEqual(model.lastError, banner)
    XCTAssertFalse(model.startInFlight)
    XCTAssertFalse(model.isRunning)
  }

  func testTunStopWaitsForTheHelperPortsToStopAcceptingBeforeFinishing() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    // Both ports still answer for the first four polls (~400ms), then the root core is really gone.
    let probe = RecordingProxyPortReadinessProbe()
    probe.acceptingReplies = Array(repeating: true, count: 8)
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport, proxyPortReadinessProbe: probe)

    // Only a stop that hands the ports to a queued start waits for them; a plain Stop does not.
    model.stop()
    await waitUntil { !model.needsTerminationCleanup }
    XCTAssertEqual(probe.acceptingRequests, [], "a plain Stop must not probe the ports")
    XCTAssertEqual(probe.bindableRequests, [])
    model.tunnelCoreRunning = true
    model.tunEnabled = true

    model.restart()
    await waitUntil { probe.acceptingRequests.count >= 10 }
    // The queued restart then runs a TUN start against the fake transport; let it settle.
    await waitUntil { model.runtimeOwner != .stopped || model.lastError != nil }

    XCTAssertEqual(Set(probe.acceptingRequests.map(\.port)), [7890, 9097], "\(probe.acceptingRequests)")
    XCTAssertEqual(probe.acceptingRequests.count, 10, "four busy rounds of two ports plus the round that saw both free")
    model.runtimeData.flushPendingLogs()
    let logMessages = model.logs.map(\.message)
    XCTAssertTrue(
      logMessages.contains { $0.hasPrefix("TUN helper ports 7890, 9097 released after ") },
      logMessages.joined(separator: "\n")
    )
  }

  func testTunStopOnlyWarnsWhenTheHelperPortsNeverStopAccepting() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let probe = RecordingProxyPortReadinessProbe()
    // Nothing accepts, yet a bind still fails: the exact state root cause B leaves behind.
    probe.alwaysBindable = false
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport, proxyPortReadinessProbe: probe)
    model.helperPortReleaseWaitSeconds = 0.3

    model.restart()
    await waitUntil {
      model.runtimeData.flushPendingLogs()
      return model.logs.contains { $0.level == "warn" && $0.message.contains("after the TUN helper reported Mihomo stopped") }
    }

    let warnings = model.logs.filter { $0.level == "warn" }.map(\.message)
    XCTAssertTrue(
      warnings.contains { $0.hasPrefix("Port 7890, 9097 still accepts connections or refuses a bind 300ms after the TUN helper reported Mihomo stopped") },
      model.logs.map(\.message).joined(separator: "\n")
    )
    XCTAssertFalse(warnings.contains { $0.hasPrefix("Could not stop TUN helper") }, "a port that stays busy is a warning for the next start, not a stop failure")
    XCTAssertEqual(Set(probe.bindableRequests.map(\.port)), [7890, 9097])
    XCTAssertFalse(probe.acceptingRequests.isEmpty)
  }

  func testRunningTunSettingsSaveReloadsRuntimeConfig() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<160 {
      let reloadPaths = await client.reloadRequestPaths()
      if !reloadPaths.isEmpty || model.lastError != nil { break }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 0)
    XCTAssertNil(model.lastError)
  }

  func testRunningTunSettingsSaveInspectsTargetSettingsWhenAppliedSnapshotIsStale() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let inspector = RecordingTunRuntimeInspector(snapshots: [.empty, .empty])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )
    var staleSettings = TunSettings.default
    staleSettings.device = "utun-old"
    staleSettings.autoRoute = false
    staleSettings.routeExcludeAddresses = ["10.0.0.0/8"]
    staleSettings.dnsHijack = ["127.0.0.1:53"]
    staleSettings.dnsFakeIPEnabled = false
    staleSettings.systemDNSOverrideEnabled = false
    recordAppliedTunnelSnapshot(on: model, tunSettings: staleSettings)
    var targetSettings = TunSettings.default
    targetSettings.device = "utun2048"
    targetSettings.autoRoute = true
    targetSettings.routeExcludeAddresses = ["192.0.2.0/24"]
    targetSettings.dnsHijack = ["198.18.0.2:53"]
    targetSettings.dnsFakeIPEnabled = true
    targetSettings.systemDNSOverrideEnabled = false

    XCTAssertTrue(model.updateTunSettings(targetSettings))
    for _ in 0..<160 {
      let reloadPaths = await client.reloadRequestPaths()
      let configurations = await inspector.configurations()
      if !reloadPaths.isEmpty, configurations.count >= 2 {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.count, 2)
    XCTAssertTrue(configurations.allSatisfy { $0.tunSettings == targetSettings })
    XCTAssertFalse(configurations.contains { $0.tunSettings == staleSettings })
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(restartCount, 0)
    XCTAssertNil(model.lastError)
  }

  func testRunningTunRuntimeOverrideChangeReloadsConfigAndUpdatesAppliedSnapshotAfterVerification() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let inspector = RecordingTunRuntimeInspector(snapshots: [.empty])
    let defaults = try Self.makeIsolatedDefaults()
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector,
      defaults: defaults
    )

    model.setAllowLAN(true)

    for _ in 0..<160 {
      let reloadPaths = await client.reloadRequestPaths()
      let inspected = await inspector.configurations()
      if !reloadPaths.isEmpty, !inspected.isEmpty, model.runtimeSettingsApplyState == .idle {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadPaths = await client.reloadRequestPaths()
    let reloadPath = try XCTUnwrap(reloadPaths.last)
    let output = try String(contentsOfFile: reloadPath, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    let inspectionConfigurations = await inspector.configurations()
    let reloaded = PersistedSettingsStore(
      loginItemService: FakeLoginItemService(status: .notRegistered),
      defaults: defaults
    )

    XCTAssertEqual(yaml["allow-lan"] as? Bool, true)
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 0)
    XCTAssertFalse(inspectionConfigurations.isEmpty)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.runtimeOwner, .tunnel)
    XCTAssertEqual(model.settings.appliedRuntimeSettingsSnapshot?.overrides.allowLan, true)
    XCTAssertEqual(model.runtimeSettingsApplyState, .idle)
    XCTAssertTrue(model.overrides.allowLan)
    XCTAssertTrue(reloaded.overrides.allowLan)
    XCTAssertNil(model.lastError)
  }

  func testRunningTunSettingsSaveFallsBackToHelperRestartWhenReloadFails() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload refused"
    )
    let helperTransport = ReadyTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<300 {
      model.runtimeData.flushPendingLogs()
      let currentRestartCount = await helperTransport.restartCount()
      let loggedFallback = model.logs.contains { entry in
        entry.level == "warn"
          && entry.message.contains("reload refused")
          && entry.message.contains("restarting helper instead")
      }
      let loggedSuccess = model.logs.contains { entry in
        entry.level == "info"
          && entry.message.contains("TUN helper restarted, controller ready")
          && entry.message.contains("v-test")
      }
      if currentRestartCount == 1,
         loggedFallback,
         loggedSuccess,
         model.runtimeSettingsApplyState == .idle
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    model.runtimeData.flushPendingLogs()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertTrue(model.tunEnabled)
    XCTAssertNil(model.lastError)
    XCTAssertTrue(model.logs.contains { entry in
      entry.level == "warn"
        && entry.message.contains("reload refused")
        && entry.message.contains("restarting helper instead")
    })
    XCTAssertTrue(model.logs.contains { entry in
      entry.level == "info"
        && entry.message.contains("TUN helper restarted, controller ready")
        && entry.message.contains("v-test")
    })
    XCTAssertEqual(model.runtimeSettingsApplyState, .idle)

    _ = await model.prepareForTermination()
  }

  func testRunningTunSettingsSaveStopsTunnelWhenFallbackRestartFails() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload refused"
    )
    let helperTransport = FailingRestartTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<240 {
      if !model.tunnelCoreRunning,
         !model.tunEnabled,
         model.lastError?.contains("stopped TUN safely") == true
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let restartCount = await helperTransport.restartCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertTrue(model.lastError?.contains("stopped TUN safely") == true)
    XCTAssertTrue(model.lastError?.contains("restart refused") == true)
  }

  func testRunningTunSettingsSaveRestartsHelperWhenReloadLeavesRouteIssue() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 44
    )
    let repaired = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .pass, message: "ok")],
      includeExternal: false,
      time: 45
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue, repaired])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<160 {
      let currentRestartCount = await helperTransport.restartCount()
      if currentRestartCount > 0, model.tunDiagnostics.updatedAt == repaired.updatedAt {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(model.tunDiagnostics, repaired)
    XCTAssertNil(model.lastError)
  }

  func testRunningTunSettingsSaveStopsTunnelWhenHelperRestartLeavesRouteIssue() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 46
    )
    let stillBroken = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "still stale")],
      includeExternal: false,
      time: 47
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue, stillBroken])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<240 {
      if !model.tunnelCoreRunning,
         !model.tunEnabled,
         model.lastError?.contains("stopped TUN safely") == true
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(stopCount, 2)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertTrue(model.lastError?.contains("stopped TUN safely") == true)
    XCTAssertTrue(model.lastError?.contains("Default Route — still stale") == true)
  }

  func testRunningTunSettingsSaveSurfacesDNSApplyFailureWithoutHelperRestart() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let commandRunner = FailingDNSApplyCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      systemProxyController: SystemProxyController(commandRunner: commandRunner)
    )
    var settings = TunSettings.default
    settings.mtu = 1400

    XCTAssertTrue(model.updateTunSettings(settings))
    for _ in 0..<160 where model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 0)
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114"))
    XCTAssertTrue(model.lastError?.contains("Could not apply TUN settings without restart") == true)
    XCTAssertTrue(model.lastError?.contains("Injected DNS failure") == true)
  }

  func testRepairTunRoutingReloadsConfigWhenDiagnosticsClear() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let snapshot = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .pass, message: "ok")],
      includeExternal: false,
      time: 51
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [snapshot])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )

    model.repairTunRouting()
    for _ in 0..<160 where model.tunDiagnostics.updatedAt != snapshot.updatedAt && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 0)
    XCTAssertEqual(model.tunDiagnostics, snapshot)
    XCTAssertNil(model.lastError)
  }

  func testRepairTunRoutingInspectsTargetSettingsWhenAppliedSnapshotIsStale() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 57
    )
    let repaired = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .pass, message: "ok")],
      includeExternal: false,
      time: 58
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue, repaired])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )
    var staleSettings = TunSettings.default
    staleSettings.device = "utun-old"
    staleSettings.autoRoute = false
    staleSettings.routeExcludeAddresses = ["10.0.0.0/8"]
    staleSettings.dnsHijack = ["127.0.0.1:53"]
    staleSettings.dnsFakeIPEnabled = false
    staleSettings.systemDNSOverrideEnabled = false
    recordAppliedTunnelSnapshot(on: model, tunSettings: staleSettings)
    var targetSettings = TunSettings.default
    targetSettings.device = "utun2048"
    targetSettings.autoRoute = true
    targetSettings.routeExcludeAddresses = ["192.0.2.0/24"]
    targetSettings.dnsHijack = ["198.18.0.2:53"]
    targetSettings.dnsFakeIPEnabled = true
    targetSettings.systemDNSOverrideEnabled = false
    model.tunSettings = targetSettings

    model.repairTunRouting()
    for _ in 0..<160 {
      let restartCount = await helperTransport.restartCount()
      let configurations = await inspector.configurations()
      if restartCount > 0, configurations.count >= 2 {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let configurations = await inspector.configurations()
    XCTAssertEqual(configurations.count, 2)
    XCTAssertTrue(configurations.allSatisfy { $0.tunSettings == targetSettings })
    XCTAssertFalse(configurations.contains { $0.tunSettings == staleSettings })
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(model.tunDiagnostics, repaired)
    XCTAssertNil(model.lastError)
  }

  func testRepairTunRoutingRestartsHelperWhenReloadLeavesRouteIssue() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 52
    )
    let repaired = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .pass, message: "ok")],
      includeExternal: false,
      time: 53
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue, repaired])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )

    model.repairTunRouting()
    for _ in 0..<160 {
      let currentRestartCount = await helperTransport.restartCount()
      if currentRestartCount > 0, model.tunDiagnostics.updatedAt == repaired.updatedAt {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(model.tunDiagnostics, repaired)
    XCTAssertNil(model.lastError)
  }

  func testRepairTunRoutingStopsTunnelWhenRestartLeavesRouteIssue() async throws {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 54
    )
    let stillBroken = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "still stale")],
      includeExternal: false,
      time: 55
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue, stillBroken])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )

    model.repairTunRouting()
    for _ in 0..<160 {
      if !model.tunnelCoreRunning,
         !model.tunEnabled,
         model.tunDiagnostics == .empty,
         model.lastError?.contains("stopped TUN safely") == true
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(stopCount, 2)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertTrue(model.lastError?.contains("stopped TUN safely") == true)
    XCTAssertTrue(model.lastError?.contains("Default Route — still stale") == true)
  }

  func testRepairTunRoutingStopsTunnelWhenReloadFallbackRestartStillHasRouteIssue() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload refused"
    )
    let helperTransport = ReadyTunnelHelperTransport()
    let routeIssue = Self.tunDiagnosticsSnapshot(
      checks: [
        Self.nonRoutingControllerFailureCheck(),
        TunDiagnosticCheck(id: "default-route", title: "Default Route", status: .fail, message: "stale"),
      ],
      includeExternal: false,
      time: 56
    )
    let inspector = RecordingTunRuntimeInspector(snapshots: [routeIssue])
    let model = try await makeRunningTunnelModel(
      client: client,
      helperTransport: helperTransport,
      tunRuntimeInspector: inspector
    )

    model.repairTunRouting()
    for _ in 0..<160 {
      if !model.tunnelCoreRunning,
         !model.tunEnabled,
         model.tunDiagnostics == .empty,
         model.lastError?.contains("stopped TUN safely") == true
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let reloadForces = await client.reloadRequestForces()
    let restartCount = await helperTransport.restartCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(reloadForces, [true])
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(stopCount, 2)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertTrue(model.lastError?.contains("stopped TUN safely") == true)
    XCTAssertTrue(model.lastError?.contains("Default Route — stale") == true)
  }

  func testRepairTunRoutingStopsTunnelWhenRestartFails() async throws {
    let client = RecordingMihomoController(
      proxyGroupsResponse: [],
      testDelayResult: 0,
      reloadFailureMessage: "reload refused"
    )
    let helperTransport = FailingRestartTunnelHelperTransport()
    let model = try await makeRunningTunnelModel(client: client, helperTransport: helperTransport)

    model.repairTunRouting()
    for _ in 0..<160 {
      if !model.tunnelCoreRunning,
         !model.tunEnabled,
         model.tunDiagnostics == .empty,
         model.lastError?.contains("stopped TUN safely") == true
      {
        break
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let restartCount = await helperTransport.restartCount()
    let stopCount = await helperTransport.stopCount()
    XCTAssertEqual(restartCount, 1)
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.tunnelCoreRunning)
    XCTAssertFalse(model.tunEnabled)
    XCTAssertTrue(model.lastError?.contains("stopped TUN safely") == true)
  }

  func testTunTerminationRestoresSystemDNSAndClearsDiagnostics() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ReadyTunnelHelperTransport()
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let snapshot = Self.tunDiagnosticsSnapshot(
      checks: [TunDiagnosticCheck(id: "controller", title: "Controller", status: .pass, message: "ready")],
      includeExternal: true,
      time: 7
    )
    let commandRunner = RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: SystemProxyController(commandRunner: commandRunner),
      helperClient: helper,
      tunnelReadinessProbe: RecordingCoreReadinessProbe(),
      tunRuntimeInspector: RecordingTunRuntimeInspector(snapshots: [snapshot]),
      defaults: Self.makeIsolatedDefaults()
    )
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.tunHelperPreparationState.isReady }
    model.start()
    for _ in 0..<160 where model.tunDiagnostics.updatedAt != snapshot.updatedAt && model.lastError == nil {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    let didCleanUp = await model.prepareForTermination()
    let stopCount = await helperTransport.stopCount()

    XCTAssertTrue(didCleanUp)
    XCTAssertEqual(stopCount, 1)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(model.tunSystemDNSState, .restored)
    XCTAssertEqual(model.tunDiagnostics.checks, [])
    XCTAssertTrue(commandRunner.commands.contains("/usr/sbin/networksetup -setdnsservers Wi-Fi Empty"))
  }

  func testSelectingProfileWhileRunningRestartsRuntimeWithNewProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstConfigURL = paths.appSupport.appendingPathComponent("first.yaml")
    let secondConfigURL = paths.appSupport.appendingPathComponent("second.yaml")
    try Self.writeProxyConfig(named: "Japan", to: firstConfigURL)
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: firstConfigURL)
    let secondProfile = try await store.importLocalConfig(from: secondConfigURL)
    try await store.select(store.profiles[0])
    let launcher = CountingProcessLauncher()
    let model = try makeProfileSelectionModel(paths: paths, store: store, launcher: launcher)

    model.start()
    await waitUntil { model.runtimeOwner == .user && model.isRunning && !model.startInFlight }
    XCTAssertEqual(launcher.launchCount, 1)

    let didSelect = await model.selectProfileAsync(secondProfile)

    XCTAssertTrue(didSelect)
    XCTAssertEqual(store.activeProfileID, secondProfile.id)
    XCTAssertTrue(model.isRunning)
    XCTAssertFalse(model.startInFlight)
    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertTrue(launcher.launchedConfigPaths.last?.contains(secondProfile.id.uuidString) == true)
    let cleanedUp = await model.prepareForTermination()
    XCTAssertTrue(cleanedUp)
  }

  func testProfileActivationAppliesImportedFileAndSubscriptionBeforeReturning() async throws {
    let (coordinator, store, first, source) = try await makeProfileActivationFixture()
    var stopped: [Profile.ID] = []
    var started: [Profile.ID] = []
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: {
        try stopped.append(XCTUnwrap(store.activeProfileID))
        return .running
      },
      startProfileRuntime: { mode in
        XCTAssertEqual(mode, .running)
        try started.append(XCTUnwrap(store.activeProfileID))
      }
    )

    let local = try await coordinator.importLocalProfile(from: source)
    XCTAssertEqual(stopped, [first.id])
    XCTAssertEqual(started, [local.id])

    let yaml = try String(contentsOf: source, encoding: .utf8)
    let added = try await coordinator.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.test/profile")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(yaml))
    )
    let subscription = try XCTUnwrap(added)
    XCTAssertEqual(stopped, [first.id, local.id])
    XCTAssertEqual(started, [local.id, subscription.id])
    XCTAssertEqual(store.activeProfileID, subscription.id)
  }

  func testProfileActivationDoesNotStartWhenStopFailsAndAllowsRetry() async throws {
    let (coordinator, store, first, source) = try await makeProfileActivationFixture()
    let target = try await store.importLocalConfig(from: source, activate: false)
    var refusesStop = true
    var starts: [Profile.ID] = []
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: {
        if refusesStop { throw AppError.coreStopFailed("still running") }
        return .running
      },
      startProfileRuntime: { _ in try starts.append(XCTUnwrap(store.activeProfileID)) }
    )

    await XCTAssertThrowsErrorAsync { try await coordinator.selectProfile(target) }
    XCTAssertEqual(store.activeProfileID, first.id)
    XCTAssertTrue(starts.isEmpty)

    refusesStop = false
    let result = try await coordinator.selectProfile(target)
    XCTAssertEqual(result, .restarted)
    XCTAssertEqual(store.activeProfileID, target.id)
    XCTAssertEqual(starts, [target.id])
  }

  func testStoppingAfterFailedProfileChangeKeepsNextSelectionStopped() async throws {
    let paths = try Self.makeRuntimePaths()
    let source = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Local", to: source)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let first = try await store.importLocalConfig(from: source)
    let second = try await store.importLocalConfig(from: source, activate: false)
    let third = try await store.importLocalConfig(from: source, activate: false)
    let launcher = CountingProcessLauncher()
    let manager = RecordingTransparentProxyManager()
    let model = try makeProfileSelectionModel(
      paths: paths, store: store, launcher: launcher,
      networkExtensionController: NetworkExtensionController(
        systemExtensionRequester: StaticSystemExtensionRequester(activationState: .activated),
        transparentProxyManager: manager,
        launchServicesRegistrar: RecordingLaunchServicesRegistrar(),
        diagnosticsURL: paths.runtime.appendingPathComponent("ne-diagnostics.json")
      )
    )
    model.setProxyRoutingMode(.neProxy)
    model.start()
    await waitUntil { model.runtimeOwner == .networkExtension && !model.startInFlight }
    XCTAssertTrue(model.isRunning)
    manager.stopError = AppError.coreNotReady("transparent proxy stop refused")
    manager.onStop = { [weak model] in model?.stop() }

    let switched = await model.selectProfileAsync(second)
    XCTAssertFalse(switched)
    XCTAssertEqual(store.activeProfileID, first.id)
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertEqual(manager.stopIdentifiers.count, 1)

    manager.onStop = nil
    manager.stopError = nil
    model.stop()
    await waitUntil { model.intentLifecyclePhase == .stopped }
    XCTAssertEqual(model.runtimeOwner, .stopped)

    let selected = await model.selectProfileAsync(third)
    XCTAssertTrue(selected)
    XCTAssertEqual(store.activeProfileID, third.id)
    XCTAssertEqual(model.intentLifecyclePhase, .stopped)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(launcher.launchCount, 1)
  }

  func testProfileActivationRestoresPreviousRuntimeAndKeepsRejectedImportForRetry() async throws {
    let (coordinator, store, first, source) = try await makeProfileActivationFixture()
    var rejectsImport = true
    var starts: [Profile.ID] = []
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: { .running },
      startProfileRuntime: { _ in
        let id = try XCTUnwrap(store.activeProfileID)
        starts.append(id)
        if rejectsImport, id != first.id { throw AppError.coreNotReady("target rejected") }
      }
    )

    await XCTAssertThrowsErrorAsync { try await coordinator.importLocalProfile(from: source) }
    let saved = try XCTUnwrap(store.profiles.first { $0.id != first.id })
    XCTAssertEqual(starts, [saved.id, first.id])
    XCTAssertEqual(store.activeProfileID, first.id)

    rejectsImport = false
    let result = try await coordinator.selectProfile(saved)
    XCTAssertEqual(result, .restarted)
    XCTAssertEqual(starts, [saved.id, first.id, saved.id])
    XCTAssertEqual(store.activeProfileID, saved.id)
  }

  func testProfileActivationReportsBothTargetAndRecoveryFailures() async throws {
    let (coordinator, store, first, source) = try await makeProfileActivationFixture()
    let target = try await store.importLocalConfig(from: source, activate: false)
    var starts: [Profile.ID] = []
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: { .running },
      startProfileRuntime: { _ in
        let id = try XCTUnwrap(store.activeProfileID)
        starts.append(id)
        throw AppError.coreNotReady(id == first.id ? "previous failed" : "target failed")
      }
    )

    await XCTAssertThrowsErrorAsync { try await coordinator.selectProfile(target) } handler: { error in
      let message = UserFacingError.message(for: error)
      XCTAssertTrue(message.contains("target failed"), message)
      XCTAssertTrue(message.contains("previous failed"), message)
    }
    XCTAssertEqual(starts, [target.id, first.id])
    XCTAssertEqual(store.activeProfileID, first.id)
  }

  func testProfileActivationDoesNotLaunchRecoveryWhileTargetMayStillBeRunning() async throws {
    let (coordinator, store, _, source) = try await makeProfileActivationFixture()
    let target = try await store.importLocalConfig(from: source, activate: false)
    var stopped: [Profile.ID] = []
    var started: [Profile.ID] = []
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: {
        try stopped.append(XCTUnwrap(store.activeProfileID))
        return .running
      },
      startProfileRuntime: { _ in
        try started.append(XCTUnwrap(store.activeProfileID))
        if started.count == 1 { throw AppError.coreStopFailed("target cleanup unconfirmed") }
      }
    )

    await XCTAssertThrowsErrorAsync { try await coordinator.selectProfile(target) }
    XCTAssertEqual(started, [target.id])
    XCTAssertEqual(store.activeProfileID, target.id)

    let retry = try await coordinator.selectProfile(target)
    XCTAssertEqual(retry, .restarted)
    XCTAssertEqual(stopped.last, target.id)
    XCTAssertEqual(started, [target.id, target.id])
  }

  func testProfileActivationSerializesOverlappingSwitches() async throws {
    let (coordinator, store, first, source) = try await makeProfileActivationFixture()
    let second = try await store.importLocalConfig(from: source, activate: false)
    let third = try await store.importLocalConfig(from: source, activate: false)
    var stopped: [Profile.ID] = []
    var started: [Profile.ID] = []
    var resume: CheckedContinuation<Void, Never>?
    coordinator.configureRuntimeHooks(
      prepareProfileActivation: {
        try stopped.append(XCTUnwrap(store.activeProfileID))
        return .running
      },
      startProfileRuntime: { _ in
        let id = try XCTUnwrap(store.activeProfileID)
        if id == second.id {
          await withCheckedContinuation { resume = $0 }
        }
        started.append(id)
      }
    )

    let switchToSecond = Task { try await coordinator.selectProfile(second) }
    await waitUntil { resume != nil }
    guard let resume else { return XCTFail("Second profile never reached startup") }
    var requestedThird = false
    let switchToThird = Task {
      requestedThird = true
      return try await coordinator.selectProfile(third)
    }
    await waitUntil { requestedThird }
    XCTAssertEqual(stopped, [first.id])
    XCTAssertEqual(store.activeProfileID, second.id)
    resume.resume()

    let secondResult = try await switchToSecond.value
    let thirdResult = try await switchToThird.value
    XCTAssertEqual(secondResult, .restarted)
    XCTAssertEqual(thirdResult, .restarted)
    XCTAssertEqual(stopped, [first.id, second.id])
    XCTAssertEqual(started, [second.id, third.id])
    XCTAssertEqual(store.activeProfileID, third.id)
  }

  private func makeProfileSelectionModel(
    paths: RuntimePaths,
    store: ProfileStore,
    launcher: CountingProcessLauncher,
    networkExtensionController: NetworkExtensionController = NetworkExtensionController()
  ) throws -> AppModel {
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    return try AppModel(
      paths: paths,
      profileStore: store,
      coreController: CoreProcessController(
        launcher: launcher,
        validator: RecordingRuntimeConfigValidator(result: .success(())),
        readinessProbe: RecordingCoreReadinessProbe(),
        reaper: RecordingCoreProcessReaper(),
        portChecker: EmptyRuntimePortChecker()
      ),
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      networkExtensionController: networkExtensionController,
      proxyPortReadinessProbe: RecordingProxyPortReadinessProbe(),
      publicIPInfoClient: RecordingPublicIPInfoFetcher(infos: [Self.makePublicIPInfo(ip: "192.0.2.1", fetchedAt: Date())]),
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { paths.appSupport.appendingPathComponent("fake-mihomo") },
      runtimeClient: { _ in client }
    )
  }

  private func makeProfileActivationFixture() async throws -> (ProfileCoordinator, ProfileStore, Profile, URL) {
    let paths = try Self.makeRuntimePaths()
    let initialSource = paths.appSupport.appendingPathComponent("initial.yaml")
    let newSource = paths.appSupport.appendingPathComponent("next.yaml")
    try Self.writeProxyConfig(named: "Initial", to: initialSource)
    try Self.writeProxyConfig(named: "Next", to: newSource)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let first = try await store.importLocalConfig(from: initialSource)
    let coordinator = try ProfileCoordinator(profileStore: store, proxyPreview: ProxyPreviewStore(defaults: Self.makeIsolatedDefaults()))
    return (coordinator, store, first, newSource)
  }

  func testDeletingRunningActiveProfileRestartsRuntimeWithNextProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstConfigURL = paths.appSupport.appendingPathComponent("first.yaml")
    let secondConfigURL = paths.appSupport.appendingPathComponent("second.yaml")
    try Self.writeProxyConfig(named: "Japan", to: firstConfigURL)
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let firstProfile = try await store.importLocalConfig(from: firstConfigURL)
    let secondProfile = try await store.importLocalConfig(from: secondConfigURL)
    try await store.select(firstProfile)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()
    for _ in 0..<160 where launcher.launchCount < 1 || !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(model.isRunning)

    let didDelete = await model.deleteProfileAsync(firstProfile)

    for _ in 0..<6_000 where launcher.launchCount < 2 {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(didDelete)
    XCTAssertEqual(store.activeProfileID, secondProfile.id)
    XCTAssertEqual(launcher.launchCount, 2)
    XCTAssertTrue(launcher.launchedConfigPaths.first?.contains(firstProfile.id.uuidString) == true)
    XCTAssertTrue(launcher.launchedConfigPaths.last?.contains(secondProfile.id.uuidString) == true)
  }

  func testDeletingOnlyRunningActiveProfileStopsRuntime() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let launcher = CountingProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()
    for _ in 0..<160 where launcher.launchCount < 1 || !model.isRunning {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertTrue(model.isRunning)

    let didDelete = await model.deleteProfileAsync(profile)

    for _ in 0..<240 where model.isRunning || model.startInFlight {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertTrue(didDelete)
    XCTAssertNil(store.activeProfileID)
    XCTAssertEqual(launcher.launchCount, 1)
    XCTAssertFalse(model.isRunning)
    XCTAssertNil(model.lastError)
  }

  func testSettingCurrentModeDoesNotPublishChanges() throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )
    let counter = ObservationChangeCounter { _ = model.overrides }

    model.setMode(model.overrides.mode)

    XCTAssertEqual(counter.count, 0, "setting the current mode to its existing value must not invalidate `overrides`")
  }

  func testRequestingModeDefersPublishedChangesUntilNextActorTurn() async throws {
    let paths = try Self.makeRuntimePaths()
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      defaults: Self.makeIsolatedDefaults()
    )
    let counter = ObservationChangeCounter { _ = model.overrides }

    model.requestMode(.global)

    XCTAssertEqual(model.overrides.mode, .rule)
    XCTAssertEqual(counter.count, 0)

    await waitUntil { model.overrides.mode == .global }

    XCTAssertEqual(model.overrides.mode, .global)
    XCTAssertGreaterThan(counter.count, 0)
  }

  func testRequestingProxyRoutingModeDefersPublishedChangesUntilNextActorTurn() async throws {
    let paths = try Self.makeRuntimePaths()
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore())
    )
    let counter = ObservationChangeCounter { _ = model.proxyRoutingMode }

    model.requestProxyRoutingMode(.tun)

    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)
    XCTAssertEqual(counter.count, 0)

    await waitUntil { model.proxyRoutingMode == .tun }

    XCTAssertEqual(model.proxyRoutingMode, .tun)
    XCTAssertGreaterThan(counter.count, 0)
  }

  func testCoreControllerStatusChangesPublishAppModelChanges() async throws {
    let paths = try Self.makeRuntimePaths()
    let launcher = FakeProcessLauncher()
    let controller = CoreProcessController(
      launcher: launcher,
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      coreController: controller
    )
    let counter = ObservationChangeCounter { _ = model.statusSummary }

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: URL(fileURLWithPath: "/tmp/config.yaml"),
      workDirectory: URL(fileURLWithPath: "/tmp"),
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )
    let baseline = counter.count

    launcher.process.finish(exitCode: 2)

    await waitUntil { counter.count != baseline }

    XCTAssertEqual(model.statusSummary, "Crashed: mihomo exited with code 2")
    XCTAssertGreaterThan(counter.count, baseline)
  }

  func testSelectingTunPreparesHelperAndBlocksStartDuringApproval() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let helperTransport = ReadyTunnelHelperTransport()
    let service = StaticHelperService(status: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.requestProxyRoutingMode(.tun)

    await waitUntil { model.proxyRoutingMode == .tun && model.tunHelperPreparationState != .checking && model.tunHelperPreparationState != .idle }

    guard case .requiresApproval = model.tunHelperPreparationState else {
      XCTFail("Expected TUN helper approval state, got \(model.tunHelperPreparationState)")
      return
    }
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 1)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertEqual(model.appNotice?.message, TunnelHelperClient.statusMessage(for: .requiresApproval))
    XCTAssertNotNil(model.readinessIssue)

    model.start()

    let startCount = await helperTransport.startCount()
    XCTAssertEqual(startCount, 0)
    XCTAssertNil(model.lastError)
  }

  func testLaunchWarmupPreservesRegisteredTunHelperAcrossModeSwitches() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .enabled)
    let helper = TunnelHelperClient(
      transport: FailingStatusTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.warmTunHelperRegistrationOnLaunch()

    await waitUntil { model.tunHelperPreparationState.allowsStartAttempt }

    XCTAssertEqual(model.tunHelperPreparationState, .registered(TunnelHelperClient.registeredMessage))
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)

    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.proxyRoutingMode == .tun }

    XCTAssertEqual(model.proxyRoutingMode, .tun)
    XCTAssertEqual(model.tunHelperPreparationState, .registered(TunnelHelperClient.registeredMessage))

    model.requestProxyRoutingMode(.systemProxy)
    await waitUntil { model.proxyRoutingMode == .systemProxy }
    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.proxyRoutingMode == .tun }

    XCTAssertEqual(model.tunHelperPreparationState, .registered(TunnelHelperClient.registeredMessage))
  }

  func testLaunchWarmupShowsInitialHelperPromptWithoutRegistering() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()

    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .install)
    XCTAssertEqual(model.initialTunHelperPrompt?.statusMessage, TunnelHelperClient.statusMessage(for: .notRegistered))
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)
  }

  func testLaunchWarmupSkipsHelperPromptAndRegistrationOutsideTunMode() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    XCTAssertEqual(model.proxyRoutingMode, .systemProxy)

    model.warmTunHelperRegistrationOnLaunch()
    model.evaluateInitialTunHelperPromptOnLaunch()
    await settle()

    // A System Proxy user never needs the helper, so launch must neither nag
    // them nor quietly install a privileged daemon on their behalf.
    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
  }

  func testSilentStartDefersInitialHelperPromptWithoutRegistering() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: AppModel.silentStartDefaultsKey)
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: defaults
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()
    model.evaluateInitialTunHelperPromptOnLaunch()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)
  }

  func testOpeningMainWindowAfterSilentStartDeferralPresentsInitialHelperPrompt() throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: AppModel.silentStartDefaultsKey)
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: defaults
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()
    model.resumeDeferredInitialTunHelperPromptAfterUserOpen()

    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .install)
    XCTAssertEqual(model.initialTunHelperPrompt?.statusMessage, TunnelHelperClient.statusMessage(for: .notRegistered))
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)
  }

  func testSelectingTunDuringSilentStartDeferralUsesHelperPreparationPath() async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    defaults.set(true, forKey: AppModel.silentStartDefaultsKey)
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: defaults
    )

    model.warmTunHelperRegistrationOnLaunch()
    model.requestProxyRoutingMode(.tun)

    await waitUntil { model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(model.proxyRoutingMode, .tun)
    XCTAssertEqual(service.registerCount, 1)
    XCTAssertEqual(service.openSettingsCount, 1)
    XCTAssertEqual(
      model.tunHelperPreparationState,
      .requiresApproval(TunnelHelperClient.statusMessage(for: .requiresApproval))
    )
    // Asking for TUN is the moment the helper stops being optional, so the setup
    // sheet comes back and follows the preparation path onto the approval step.
    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .openSettings)
    XCTAssertEqual(model.initialTunHelperPrompt?.isWaitingOnSystemSettings, true)
  }

  func testInitialHelperInstallRegistersAndShowsApprovalPrompt() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()
    model.installInitialTunHelper()

    await waitUntil { !model.initialTunHelperPromptActionInFlight && model.initialTunHelperPrompt?.primaryAction == .openSettings }

    XCTAssertEqual(service.registerCount, 1)
    XCTAssertEqual(service.openSettingsCount, 1)
    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .openSettings)
    XCTAssertEqual(model.initialTunHelperPrompt?.statusMessage, TunnelHelperClient.statusMessage(for: .requiresApproval))
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
    XCTAssertNil(model.lastError)
  }

  func testDismissingInitialHelperPromptStillRegistersAndReopensOnTunSelection() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.warmTunHelperRegistrationOnLaunch()
    model.dismissInitialTunHelperPrompt()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertTrue(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)

    model.requestProxyRoutingMode(.tun)
    await waitUntil { model.proxyRoutingMode == .tun && model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(service.registerCount, 1)
    XCTAssertEqual(service.openSettingsCount, 1)
    XCTAssertEqual(
      model.tunHelperPreparationState,
      .requiresApproval(TunnelHelperClient.statusMessage(for: .requiresApproval))
    )
    // "Later" silences the launch nag, it does not disable the flow: the sheet
    // returns the moment the helper stops being optional.
    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .openSettings)
  }

  func testLaunchWarmupSkipsInitialPromptAndMarksHandledWhenHelperEnabled() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .enabled)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.warmTunHelperRegistrationOnLaunch()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertTrue(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
  }

  func testReturningFromSystemSettingsClearsHelperPromptWithoutAButtonPress() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()

    XCTAssertEqual(model.initialTunHelperPrompt?.isWaitingOnSystemSettings, true)

    // The user flips "Allow in the Background"; macOS tells the app nothing, so
    // coming back to ClashMax has to be enough on its own.
    service.status = .enabled
    model.refreshInitialTunHelperPromptOnActivation()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertTrue(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
  }

  func testHelperPromptClearsItselfWhileWaitingOnSystemSettings() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()
    XCTAssertEqual(model.initialTunHelperPrompt?.isWaitingOnSystemSettings, true)

    // Approval granted with ClashMax still in the background: the poll is the
    // only thing that can notice, and it must not need the user to come back
    // and press anything.
    service.status = .enabled
    for _ in 0..<60 where model.initialTunHelperPrompt != nil {
      try await Task.sleep(nanoseconds: 100_000_000)
    }

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertTrue(model.settings.initialTunHelperPromptHandled)
  }

  func testBadInstallLocationBlocksHelperInstallUntilAppIsMoved() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      installLocationInspector: StubInstallLocationInspector(issue: .outsideApplications(folderName: "Downloads")),
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()

    // Registering from here fails with an error macOS never explains, so the
    // sheet asks for the move first instead of letting the user hit that wall.
    XCTAssertEqual(model.initialTunHelperPrompt?.stage, .relocate(.outsideApplications(folderName: "Downloads")))
    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .relocate)
    XCTAssertEqual(service.registerCount, 0)
  }

  func testEnabledHelperIsNeverAskedToMoveOutOfADisallowedFolder() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .enabled)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      installLocationInspector: StubInstallLocationInspector(issue: .translocated),
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertTrue(model.settings.initialTunHelperPromptHandled)
  }

  func testHelperPromptLeavesTheErrorStepOnceRegistrationGetsThrough() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = FailingThenApprovingHelperService()
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.warmTunHelperRegistrationOnLaunch()
    model.installInitialTunHelper()
    await waitUntil { !model.initialTunHelperPromptActionInFlight }

    guard case .failed = model.initialTunHelperPrompt?.stage else {
      return XCTFail("expected the failed step, got \(String(describing: model.initialTunHelperPrompt?.stage))")
    }
    XCTAssertEqual(model.initialTunHelperPrompt?.primaryAction, .install)
    XCTAssertNotNil(model.initialTunHelperPromptFailure)

    model.installInitialTunHelper()
    await waitUntil { !model.initialTunHelperPromptActionInFlight }

    // The retry succeeded, so the sheet has to move on instead of staying on an
    // error the user already got past.
    XCTAssertEqual(model.initialTunHelperPrompt?.stage, .approve)
    XCTAssertEqual(model.initialTunHelperPrompt?.isWaitingOnSystemSettings, true)
    XCTAssertNil(model.initialTunHelperPromptFailure)
  }

  func testLaunchWarmupSkipsInitialPromptWhenHelperIsMissing() throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .notFound)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.warmTunHelperRegistrationOnLaunch()

    XCTAssertNil(model.initialTunHelperPrompt)
    XCTAssertFalse(model.settings.initialTunHelperPromptHandled)
    XCTAssertEqual(service.registerCount, 0)
  }

  func testRepairHelperRefreshesVisibleApprovalStateWithoutReregistering() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.repairHelperRegistration()

    await waitUntil { model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(
      model.tunHelperPreparationState,
      .requiresApproval(TunnelHelperClient.statusMessage(for: .requiresApproval))
    )
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.unregisterCount, 0)
    XCTAssertEqual(service.openSettingsCount, 1)
    XCTAssertNil(model.lastError)
  }

  func testRefreshingHelperStatusReflectsApprovalStateInTunStatusRow() async throws {
    let paths = try Self.makeRuntimePaths()
    let service = StaticHelperService(status: .requiresApproval)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.refreshHelperStatus()

    await waitUntil { model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(
      model.tunHelperPreparationState,
      .requiresApproval(TunnelHelperClient.statusMessage(for: .requiresApproval))
    )
    XCTAssertEqual(service.registerCount, 0)
    XCTAssertEqual(service.unregisterCount, 0)
    XCTAssertEqual(service.openSettingsCount, 0)
    XCTAssertNil(model.lastError)
  }

  func testRefreshingHelperStatusReflectsBootstrappingFailureInTunStatusRow() async throws {
    let paths = try Self.makeRuntimePaths()
    let helper = TunnelHelperClient(
      transport: FailingStatusTunnelHelperTransport(),
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )
    model.proxyRoutingMode = .tun

    model.refreshHelperStatus()

    await waitUntil { model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(
      model.tunHelperPreparationState,
      .notBootstrapped(TunnelHelperClient.notBootstrappedMessage)
    )
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertEqual(model.appNotice?.message, TunnelHelperClient.notBootstrappedMessage)
  }

  func testSelectingTunStopsCheckingWhenHelperBootstrapFails() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let service = StaticHelperService(status: .enabled)
    let helper = TunnelHelperClient(
      transport: FailingStatusTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.requestProxyRoutingMode(.tun)

    await waitUntil { model.tunHelperPreparationState != .idle && model.tunHelperPreparationState != .checking }

    XCTAssertEqual(model.proxyRoutingMode, .tun)
    XCTAssertEqual(
      model.tunHelperPreparationState,
      .notBootstrapped(TunnelHelperClient.notBootstrappedMessage)
    )
    XCTAssertEqual(model.readinessIssue, TunnelHelperClient.notBootstrappedMessage)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.appNotice?.tone, .warning)
    XCTAssertEqual(model.appNotice?.message, TunnelHelperClient.notBootstrappedMessage)
    XCTAssertEqual(service.unregisterCount, 1)
    XCTAssertEqual(service.registerCount, 1)
  }

  func testSelectingTunRegistersAndMarksReadyHelper() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let service = StaticHelperService(status: .notRegistered, statusAfterRegister: .enabled)
    let helper = TunnelHelperClient(
      transport: ReadyTunnelHelperTransport(),
      service: service,
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: nil)
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      helperClient: helper,
      defaults: Self.makeIsolatedDefaults()
    )

    model.requestProxyRoutingMode(.tun)

    await waitUntil { model.tunHelperPreparationState.isReady }

    XCTAssertEqual(model.proxyRoutingMode, .tun)
    XCTAssertEqual(service.registerCount, 1)
    XCTAssertTrue(model.tunHelperPreparationState.isReady)
    XCTAssertNil(model.readinessIssue)
    XCTAssertNil(model.lastError)
  }

  func testRunningCoversUserModeAndTunnelCore() {
    XCTAssertEqual(
      DashboardRuntimeState.resolve(
        startInFlight: false,
        tunnelCoreRunning: false,
        coreStatus: .running(version: "v-test"),
        readinessIssue: nil
      ),
      .running
    )
    XCTAssertEqual(
      DashboardRuntimeState.resolve(
        startInFlight: false,
        tunnelCoreRunning: true,
        coreStatus: .stopped,
        readinessIssue: nil
      ),
      .running
    )
  }

  func testCrashedStatePrecedesBlockedState() {
    XCTAssertEqual(
      DashboardRuntimeState.resolve(
        startInFlight: false,
        tunnelCoreRunning: false,
        coreStatus: .crashed(message: "boom"),
        readinessIssue: "No active profile selected."
      ),
      .crashed(message: "boom")
    )
  }

  func testLaunchVisualShrinksForShortWindows() {
    XCTAssertLessThanOrEqual(
      DashboardLayoutMetrics.launchVisualSideLength(
        availableWidth: 840,
        availableHeight: 520
      ),
      140
    )
  }

  func testLaunchVisualUsesMoreSpaceInLargeWindows() {
    let activeLength = DashboardLayoutMetrics.launchVisualSideLength(
      availableWidth: 1180,
      availableHeight: 760,
      isVisualActive: true
    )
    let restingLength = DashboardLayoutMetrics.launchVisualSideLength(
      availableWidth: 1180,
      availableHeight: 760
    )

    XCTAssertGreaterThanOrEqual(activeLength, 180)
    XCTAssertLessThanOrEqual(activeLength, 220)
    XCTAssertLessThan(restingLength, activeLength)
    XCTAssertGreaterThanOrEqual(restingLength, 68)
  }

  func testCoreVisualActiveOnlyForOperationalStates() {
    XCTAssertFalse(DashboardRuntimeState.blocked(reason: "No profile").isVisualActive)
    XCTAssertFalse(DashboardRuntimeState.stopped.isVisualActive)
    XCTAssertFalse(DashboardRuntimeState.crashed(message: "boom").isVisualActive)
    XCTAssertTrue(DashboardRuntimeState.starting.isVisualActive)
    XCTAssertTrue(DashboardRuntimeState.running.isVisualActive)
  }

  func testNetworkErrorsAreSummarizedForStatusSurfaces() {
    let error = NSError(
      domain: NSURLErrorDomain,
      code: NSURLErrorCannotConnectToHost,
      userInfo: [
        NSLocalizedDescriptionKey: "Could not connect to the server.",
        NSURLErrorFailingURLErrorKey: URL(string: "http://127.0.0.1:9097/version")!,
      ]
    )

    XCTAssertEqual(
      UserFacingError.message(for: error),
      "Could not connect to the Mihomo controller at 127.0.0.1:9097. The core may still be starting or failed to open its controller port."
    )
  }

  func testCoreOutputAttachedToAnErrorBecomesBannerDetailsNotBannerText() throws {
    // Issue #33: the banner used to show only the canned "could not connect"
    // sentence and truncate the core's own explanation away.
    let tail = (1...70).map { index in "time=\"t\(index)\" level=info msg=\"line \(index)\"" }.joined(separator: "\n")
    let raw = UserFacingError.attachDetails(["Do this first.", "Core output:\n\(tail)"], to: "Could not connect to the server.")

    XCTAssertEqual(
      UserFacingError.message(from: raw),
      "Could not connect to the Mihomo controller at 127.0.0.1:9097. The core may still be starting or failed to open its controller port."
    )
    let details = try XCTUnwrap(UserFacingError.details(from: raw))
    XCTAssertTrue(details.hasSuffix("line 70\""), details)
    XCTAssertFalse(details.contains("line 5\""), "only the last 60 lines are kept: \(details)")
    XCTAssertTrue(details.contains("line 20\""), details)
    XCTAssertFalse(details.contains("Do this first."), "the advice was pushed out by the line cap: \(details)")
    XCTAssertFalse(details.contains("---"), details)

    let short = UserFacingError.attachDetails(["Do this first."], to: "Summary.")
    XCTAssertEqual(UserFacingError.message(from: short), "Summary.")
    XCTAssertEqual(UserFacingError.details(from: short), "Do this first.")
    XCTAssertNil(UserFacingError.details(from: "Summary."))
    XCTAssertEqual(UserFacingError.attachDetails([" ", ""], to: "Summary."), "Summary.")
  }

  func testAppAuthoredErrorsAreNotTruncatedButForeignMessagesStillAre() {
    let advice = Array(repeating: "Switch back to TUN mode and stop.", count: 12).joined(separator: " ")
    XCTAssertGreaterThan(advice.count, 220)

    XCTAssertEqual(UserFacingError.message(for: AppError.portUnavailable(advice)), advice)
    XCTAssertNil(UserFacingError.details(for: AppError.portUnavailable(advice)))
    XCTAssertNil(UserFacingError.details(for: NSError(domain: "x", code: 1)))
    XCTAssertTrue(UserFacingError.message(from: advice).hasSuffix("..."))
    XCTAssertEqual(UserFacingError.message(from: advice).count, 220)
  }

  func testHomeKeepsStartupValidationFailureOnTheAffectedProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let source = paths.appSupport.appendingPathComponent("invalid.yaml")
    try Self.writeProxyConfig(named: "Example", to: source)
    _ = try await store.importLocalConfig(from: source)
    let model = try AppModel(
      paths: paths, profileStore: store,
      coreController: CoreProcessController(
        launcher: FakeProcessLauncher(),
        validator: RecordingRuntimeConfigValidator(result: .failure(AppError.configValidationFailed("invalid rule"))),
        reaper: RecordingCoreProcessReaper(), portChecker: EmptyRuntimePortChecker()
      ),
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )
    model.start()
    await waitUntil { !model.startInFlight && model.lastError != nil }
    model.acknowledgeErrorAlert()
    XCTAssertTrue(try XCTUnwrap(model.activeStartValidationFailure).contains("invalid rule"))
    let other = paths.appSupport.appendingPathComponent("other.yaml")
    try Self.writeProxyConfig(named: "Second", to: other)
    let profile = try await store.importLocalConfig(from: other)
    try await store.select(profile)
    XCTAssertNil(model.activeStartValidationFailure)
  }

  func testUserModeStartFailureExposesControllerBindAdviceInBannerDetails() async throws {
    // Issue #33 end to end: NE/system-proxy start, core alive, controller port
    // held by something lsof cannot see -> banner names the cause, Details carry
    // the recovery steps and the core output, and the Logs page keeps the tail.
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let launcher = FakeProcessLauncher()
    launcher.process.stubbedOutputTail = """
    time="2026-09-04T22:03:14.680271000+12:00" level=info msg="Start initial configuration in progress"
    time="2026-09-04T22:03:14.681025000+12:00" level=error msg="External controller listen error: listen tcp 127.0.0.1:9097: bind: address already in use"
    time="2026-09-04T22:03:14.682439000+12:00" level=info msg="Mixed(http+socks) proxy listening at: 127.0.0.1:7890"
    """
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      coreController: CoreProcessController(
        launcher: launcher,
        validator: RecordingRuntimeConfigValidator(result: .success(())),
        readinessProbe: FailingCoreReadinessProbe(
          message: "Could not connect to the Mihomo controller at 127.0.0.1:9097. The core may still be starting or failed to open its controller port."
        ),
        reaper: RecordingCoreProcessReaper(),
        portChecker: EmptyRuntimePortChecker(),
        // FakeProcessLauncher hands back one process object, so a bind-failure relaunch would see
        // it already terminated; the relaunch itself is covered in CoreProcessControllerTests.
        retryPolicy: RuntimeStartRetryPolicy(controllerBindRetryLimit: 0)
      ),
      systemProxyController: SystemProxyController(commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())),
      defaults: Self.makeIsolatedDefaults()
    )

    model.start()
    await waitUntil { !model.startInFlight && model.lastError != nil }

    let banner: String = try XCTUnwrap(model.lastError)
    XCTAssertTrue(banner.hasPrefix("Mihomo controller did not become ready. Mihomo started but could not open its controller port 127.0.0.1:9097: address already in use."), banner)
    XCTAssertFalse(banner.contains("sudo lsof"), "recovery steps belong in Details, not the three-line banner: \(banner)")
    let details: String = try XCTUnwrap(model.lastErrorDetails)
    XCTAssertTrue(details.contains("sudo lsof -nP -iTCP:9097 -sTCP:LISTEN"), details)
    XCTAssertTrue(details.contains("Mixed(http+socks) proxy listening at: 127.0.0.1:7890"), details)
    XCTAssertFalse(model.isRunning)
    XCTAssertTrue(launcher.process.didTerminate)
    let logMessages: [String] = model.logs.map(\.message)
    XCTAssertTrue(
      logMessages.contains { $0.contains("Readiness failed: Mihomo started but could not open its controller port") },
      logMessages.joined(separator: "\n")
    )
  }

  func testHelperCodesigningErrorsAreSummarizedForTunRecovery() {
    let error = NSError(
      domain: "SMAppServiceErrorDomain",
      code: 3,
      userInfo: [
        NSLocalizedDescriptionKey: "Codesigning failure loading plist: io.github.clashmax.ClashMax.Helper.plist code: -67056",
      ]
    )

    XCTAssertEqual(
      UserFacingError.message(for: error),
      "TUN helper could not be registered because ClashMax or its helper is not correctly signed, notarized, or approved by macOS. Verify signing, approve the helper in System Settings, then retry."
    )
  }

  func testHelperOperationNotPermittedExplainsApprovalAndBackgroundItemsRecovery() {
    let error = NSError(
      domain: "SMAppServiceErrorDomain",
      code: 1,
      userInfo: [
        NSLocalizedDescriptionKey: "Operation not permitted",
      ]
    )

    XCTAssertEqual(
      UserFacingError.message(for: error),
      "macOS did not permit TUN helper registration yet. Approve ClashMax in System Settings > General > Login Items & Extensions, then click Status. If this exported/notarized app is already approved and the helper still will not start, restart macOS or reset the Background Items approval state before retrying."
    )
  }

  func testNetworkExtensionAppNotInstalledErrorExplainsLaunchServicesRecovery() {
    XCTAssertEqual(
      UserFacingError.message(from: "VPN配置所使用的VPN App尚未安装"),
      "macOS has not registered /Applications/ClashMax.app for this Network Extension configuration yet. ClashMax refreshes LaunchServices before starting NE mode; retry once, and restart macOS if the stale system extension state still reports the VPN app is not installed."
    )
  }

  func testSavingActiveRuntimeSnippetPreflightsEvenWhenCoreStopped() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let rejectingCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "bad-preflight.example"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { rejectingCore }
    )
    let snippet = RuntimeSnippet(
      name: "Rejected",
      enabled: true,
      binding: .allProfiles,
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          prependRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "bad-preflight.example", policy: "DIRECT"),
          ]
        )
      )
    )

    let didSave = await model.saveRuntimeSnippet(snippet)

    XCTAssertFalse(didSave)
    XCTAssertTrue(model.runtimeSnippetLibrary.snippets.isEmpty)
    XCTAssertTrue(model.lastError?.contains("rejected by test core") == true)
  }

  func testEffectiveRuntimeConfigPreviewUsesDraftSnippetWithoutPersistingIt() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let passingCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { passingCore }
    )
    let draftSnippet = RuntimeSnippet(
      name: "Draft",
      enabled: true,
      binding: .allProfiles,
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          appendRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "draft-only.example", policy: "DIRECT"),
          ]
        )
      )
    )

    await model.refreshEffectiveRuntimeConfigPreview(draftSnippet: draftSnippet)

    guard case let .loaded(snapshot) = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    XCTAssertTrue(snapshot.redactedReportText.contains("DOMAIN-SUFFIX,draft-only.example,DIRECT"))
    XCTAssertTrue(model.runtimeSnippetLibrary.snippets.isEmpty)
  }

  func testEffectiveRuntimeConfigPreviewResetsWhenSelectingAnotherProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let firstConfigURL = paths.appSupport.appendingPathComponent("first.yaml")
    let secondConfigURL = paths.appSupport.appendingPathComponent("second.yaml")
    try Self.writeProxyConfig(named: "Japan", to: firstConfigURL)
    try Self.writeProxyConfig(named: "Singapore", to: secondConfigURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let firstProfile = try await store.importLocalConfig(from: firstConfigURL)
    let secondProfile = try await store.importLocalConfig(from: secondConfigURL)
    try await store.select(firstProfile)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { throw AppError.missingBundledCore }
    )

    await model.refreshEffectiveRuntimeConfigPreview()

    guard case let .loaded(snapshot) = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    XCTAssertEqual(snapshot.profileID, firstProfile.id)
    XCTAssertTrue(model.hasLoadedEffectiveRuntimeConfigForActiveProfile)

    let didSelect = await model.selectProfileAsync(secondProfile)

    XCTAssertTrue(didSelect)
    XCTAssertEqual(store.activeProfileID, secondProfile.id)
    XCTAssertEqual(model.effectiveRuntimeConfigState, .idle)
    XCTAssertFalse(model.hasLoadedEffectiveRuntimeConfigForActiveProfile)
  }

  func testEffectiveRuntimeConfigPreviewResetsWhenDeletingLoadedProfile() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.importLocalConfig(from: configURL)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { throw AppError.missingBundledCore }
    )

    await model.refreshEffectiveRuntimeConfigPreview()

    guard case let .loaded(snapshot) = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    XCTAssertEqual(snapshot.profileID, profile.id)

    let didDelete = await model.deleteProfileAsync(profile)

    XCTAssertTrue(didDelete)
    XCTAssertNil(store.activeProfileID)
    XCTAssertEqual(model.effectiveRuntimeConfigState, .unavailable(String(localized: "No active profile selected.")))
    XCTAssertFalse(model.hasLoadedEffectiveRuntimeConfigForActiveProfile)
  }

  func testEffectiveRuntimeConfigPreviewReportsMissingCoreWithoutDroppingSnapshot() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { throw AppError.missingBundledCore }
    )

    await model.refreshEffectiveRuntimeConfigPreview()

    guard case let .loaded(snapshot) = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    guard case .failed = snapshot.preflightStatus else {
      return XCTFail("Expected missing core to be reported as a preflight failure.")
    }
    XCTAssertEqual(model.lastError, snapshot.preflightStatus.message)
    XCTAssertTrue(snapshot.redactedFinalYAML.contains("mixed-port"))
  }

  func testEffectiveRuntimeConfigPreviewResetsWhenActiveSubscriptionUpdates() async throws {
    let paths = try Self.makeRuntimePaths()
    let oldSource = """
    proxies:
      - { name: Old Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [Old Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      name: "Remote",
      url: URL(string: "https://example.com/sub")!,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(oldSource))
    )
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    await model.refreshEffectiveRuntimeConfigPreview()
    guard case .loaded = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    let newSource = """
    proxies:
      - { name: New Node, type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [New Node, DIRECT] }
    rules:
      - MATCH,Proxy
    """

    let didUpdate = await model.updateSubscription(
      profile,
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(newSource))
    )

    XCTAssertTrue(didUpdate)
    XCTAssertEqual(model.effectiveRuntimeConfigState, .idle)
  }

  func testEffectiveRuntimeConfigPreviewResetsWhenActiveRuntimeSnippetChanges() async throws {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let preflightCore = try Self.makeRuleOverlayPreflightCore(in: paths.appSupport, rejectedToken: "never-matched")
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { preflightCore }
    )
    await model.refreshEffectiveRuntimeConfigPreview()
    guard case .loaded = model.effectiveRuntimeConfigState else {
      return XCTFail("Expected loaded effective runtime config snapshot.")
    }
    let snippet = RuntimeSnippet(
      name: "Active",
      binding: .allProfiles,
      payload: .rules(
        RuleOverlaySettings(
          enabled: true,
          appendRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "snippet.example", policy: "DIRECT"),
          ]
        )
      )
    )

    let didSave = await model.saveRuntimeSnippet(snippet)

    XCTAssertTrue(didSave)
    XCTAssertEqual(model.effectiveRuntimeConfigState, .idle)
  }

  func testProviderOptionPreflightIncludesActiveRuntimeSnippets() async throws {
    let paths = try Self.makeRuntimePaths()
    let providerContent = """
    trojan://password@example.com:443?sni=example.com#Node
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.com/sub")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(providerContent)),
      preflightValidator: NoopSubscriptionProfilePreflightValidator()
    )
    let rejectingCore = try Self.makeRuleOverlayPreflightCore(
      in: paths.appSupport,
      rejectedToken: "active-snippet.example"
    )
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { rejectingCore }
    )
    await model.runtimeSnippetLibrary.waitForLoad()
    try await model.runtimeSnippetLibrary.saveSnippet(
      RuntimeSnippet(
        name: "Active",
        enabled: true,
        binding: .allProfiles,
        payload: .rules(
          RuleOverlaySettings(
            enabled: true,
            appendRules: [
              ManagedRuleOverlayRule(kind: .domainSuffix, value: "active-snippet.example", policy: "DIRECT"),
            ]
          )
        )
      )
    )

    let didUpdate = await model.updateSubscriptionProviderOptions(
      profile,
      options: SubscriptionProviderOptions(intervalSeconds: 600)
    )

    XCTAssertFalse(didUpdate)
    XCTAssertTrue(
      model.lastError?.contains("rejected by test core") == true,
      "Unexpected preflight error: \(model.lastError ?? "<nil>")"
    )
  }

  func testProviderSideLoadPreflightRequiresDeveloperModeAndDoesNotReloadRuntime() async throws {
    let paths = try Self.makeRuntimePaths()
    let providerContent = """
    trojan://remote-password@example.com:443?sni=example.com#Remote
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.com/sub")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(providerContent)),
      preflightValidator: NoopSubscriptionProfilePreflightValidator()
    )
    let localProviderURL = paths.appSupport.appendingPathComponent("local-provider.txt")
    try "vless://00000000-0000-0000-0000-000000000000@local.example:443?security=tls#Local\n"
      .write(to: localProviderURL, atomically: true, encoding: .utf8)
    let validator = RecordingRuntimeConfigValidator(result: .success(()))
    let client = RecordingMihomoController(proxyGroupsResponse: [], testDelayResult: 0)
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      apiClient: client,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") },
      providerSideLoadPreflightRunner: MihomoProviderSideLoadPreflightRunner(runtimeConfigValidator: validator)
    )

    model.overrides.tunEnabled = true
    let succeeded = await model.preflightSideLoadedProviderContent(for: profile, providerFileURL: localProviderURL)

    XCTAssertTrue(succeeded)
    XCTAssertTrue(validator.didValidate)
    XCTAssertTrue(validator.validatedConfigContent?.contains("tun:\n  enable: false") == true)
    let reloadPaths = await client.reloadRequestPaths()
    let reloadForces = await client.reloadRequestForces()
    XCTAssertEqual(reloadPaths, [])
    XCTAssertEqual(reloadForces, [])
    XCTAssertNil(model.lastError)
    guard case let .succeeded(result) = model.providerSideLoadPreflightStatus else {
      return XCTFail("Expected side-load preflight success.")
    }
    XCTAssertEqual(result.profileID, profile.id)
    XCTAssertEqual(result.fileName, "local-provider.txt")
  }

  func testProviderSideLoadPreflightAppliesProfileUpstreamTransformation() async throws {
    let paths = try Self.makeRuntimePaths()
    let secrets = InMemorySecretStore()
    let providerContent = """
    trojan://remote-password@example.com:443?sni=example.com#Remote
    """
    let profileStore = ProfileStore(paths: paths, keychain: secrets)
    let imported = try await profileStore.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.com/sub")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(providerContent)),
      preflightValidator: NoopSubscriptionProfilePreflightValidator()
    )
    let endpointStore = OutboundProxyEndpointStore(
      manifestURL: paths.outboundProxyEndpointManifestURL,
      secretStore: secrets
    )
    let endpoint = OutboundProxyEndpoint(
      name: "Provider upstream",
      kind: .socks5,
      host: "127.0.0.1",
      port: 1080
    )
    try await endpointStore.add(endpoint, password: nil)
    try await profileStore.updateUpstreamEndpoint(for: imported, endpointID: endpoint.id)
    let profile = try XCTUnwrap(profileStore.profiles.first)
    let localProviderURL = paths.appSupport.appendingPathComponent("local-provider.txt")
    try "vless://00000000-0000-0000-0000-000000000000@local.example:443?security=tls#Local\n"
      .write(to: localProviderURL, atomically: true, encoding: .utf8)
    let validator = RecordingRuntimeConfigValidator(result: .success(()))
    let model = try AppModel(
      paths: paths,
      profileStore: profileStore,
      outboundProxyEndpointStore: endpointStore,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") },
      providerSideLoadPreflightRunner: MihomoProviderSideLoadPreflightRunner(runtimeConfigValidator: validator)
    )

    let didPreflight = await model.preflightSideLoadedProviderContent(
      for: profile,
      providerFileURL: localProviderURL
    )

    XCTAssertTrue(didPreflight, model.lastError ?? "provider side-load preflight returned false")
    let validatedConfig = try XCTUnwrap(validator.validatedConfigContent)
    XCTAssertTrue(validatedConfig.contains("__clashmax_outbound_"))
    XCTAssertTrue(validatedConfig.contains("dialer-proxy"))
  }

  func testProviderSideLoadPreflightRejectsNormalSubscriptionBeforeValidator() async throws {
    let paths = try Self.makeRuntimePaths()
    let configContent = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct]
    rules:
      - MATCH,Proxy
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.com/sub")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(configContent)),
      preflightValidator: NoopSubscriptionProfilePreflightValidator()
    )
    let localProviderURL = paths.appSupport.appendingPathComponent("local-provider.txt")
    try "trojan://password@local.example:443#Local\n".write(to: localProviderURL, atomically: true, encoding: .utf8)
    let validator = RecordingRuntimeConfigValidator(result: .success(()))
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") },
      providerSideLoadPreflightRunner: MihomoProviderSideLoadPreflightRunner(runtimeConfigValidator: validator)
    )

    let didPreflight = await model.preflightSideLoadedProviderContent(for: profile, providerFileURL: localProviderURL)

    let expectedMessage = String(localized: "Provider side-load preflight is only available for app-managed provider subscriptions.")
    XCTAssertFalse(didPreflight)
    XCTAssertFalse(validator.didValidate)
    XCTAssertEqual(model.lastError, expectedMessage)
    guard case let .failed(result) = model.providerSideLoadPreflightStatus else {
      return XCTFail("Expected side-load preflight failure.")
    }
    XCTAssertEqual(result.profileID, profile.id)
    XCTAssertEqual(result.message, expectedMessage)
  }

  func testProviderSideLoadPreflightFailureCleansTemporaryDirectory() async throws {
    let paths = try Self.makeRuntimePaths()
    let providerContent = """
    trojan://remote-password@example.com:443?sni=example.com#Remote
    """
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    let profile = try await store.addSubscription(
      url: XCTUnwrap(URL(string: "https://example.com/sub")),
      session: URLSession(configuration: URLProtocolRecorder.configurationReturning(providerContent)),
      preflightValidator: NoopSubscriptionProfilePreflightValidator()
    )
    let localProviderURL = paths.appSupport.appendingPathComponent("bad-local-provider.txt")
    try "trojan://bad-password@local.example:443#Bad\n".write(to: localProviderURL, atomically: true, encoding: .utf8)
    let validator = RecordingRuntimeConfigValidator(result: .failure(AppError.configValidationFailed("bad local provider")))
    let model = try AppModel(
      paths: paths,
      profileStore: store,
      defaults: Self.makeIsolatedDefaults(),
      bundledCoreURLProvider: { URL(fileURLWithPath: "/tmp/mihomo") },
      providerSideLoadPreflightRunner: MihomoProviderSideLoadPreflightRunner(runtimeConfigValidator: validator)
    )

    let didPreflight = await model.preflightSideLoadedProviderContent(for: profile, providerFileURL: localProviderURL)

    XCTAssertFalse(didPreflight)
    XCTAssertTrue(validator.didValidate)
    XCTAssertTrue(model.lastError?.contains("bad local provider") == true)
    let leftovers = try FileManager.default.contentsOfDirectory(at: paths.runtime, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("provider-side-load-preflight-") }
    XCTAssertTrue(leftovers.isEmpty)
  }

  private func waitForBatchProgress(
    _ model: AppModel,
    file: StaticString = #filePath,
    line: UInt = #line,
    predicate: (ProxyDelayBatchProgress) -> Bool
  ) async throws {
    for _ in 0..<160 {
      if let progress = model.proxyDelayBatchProgress, predicate(progress) {
        return
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("Timed out waiting for proxy delay batch progress.", file: file, line: line)
  }

  private static func writeProxyConfig(named proxyName: String, to url: URL) throws {
    try """
    proxies:
      - { name: \(proxyName), type: direct }
    proxy-groups:
      - { name: Proxy, type: select, proxies: [\(proxyName), DIRECT] }
    rules:
      - MATCH,Proxy
    """.write(to: url, atomically: true, encoding: .utf8)
  }

  private static func providerContentPath(in runtimeConfigURL: URL) throws -> String {
    let runtimeConfig = try String(contentsOf: runtimeConfigURL, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: runtimeConfig) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let provider = try XCTUnwrap(providers["clashmax-subscription-provider"] as? [String: Any])
    return try XCTUnwrap(provider["path"] as? String)
  }

  private static func defaultNetworkSetupOutputs() -> [String: String] {
    [
      "/usr/sbin/networksetup -listallnetworkservices": "Wi-Fi\n",
      "/usr/sbin/networksetup -getwebproxy Wi-Fi": "Enabled: No\nServer:\nPort: 0\n",
      "/usr/sbin/networksetup -getsecurewebproxy Wi-Fi": "Enabled: No\nServer:\nPort: 0\n",
      "/usr/sbin/networksetup -getsocksfirewallproxy Wi-Fi": "Enabled: No\nServer:\nPort: 0\n",
      "/usr/sbin/networksetup -getproxybypassdomains Wi-Fi": "There aren't any bypass domains set.\n",
      "/usr/sbin/networksetup -getdnsservers Wi-Fi": "There aren't any DNS Servers set on Wi-Fi.\n",
    ]
  }

  private func assertRoundTrip<T: Codable & Equatable>(
    _ value: T,
    file: StaticString = #filePath,
    line: UInt = #line
  ) throws {
    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(T.self, from: data)
    if decoded != value {
      XCTFail("Round-trip decoded value did not match.", file: file, line: line)
    }
  }

  private static func storeJSON(
    _ object: [String: Any],
    forKey key: String,
    defaults: UserDefaults
  ) throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    defaults.set(data, forKey: key)
  }

  private static func writeNetworkExtensionDiagnostics(
    _ snapshot: NetworkExtensionDiagnosticsSnapshot,
    to url: URL
  ) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(snapshot).write(to: url)
  }

  private static func tunDiagnosticsSnapshot(
    checks: [TunDiagnosticCheck],
    includeExternal: Bool,
    time: TimeInterval
  ) -> TunDiagnosticsSnapshot {
    TunDiagnosticsSnapshot(
      checks: checks,
      updatedAt: Date(timeIntervalSince1970: time),
      externalProbeIncluded: includeExternal
    )
  }

  private static func nonRoutingControllerFailureCheck() -> TunDiagnosticCheck {
    TunDiagnosticCheck(
      id: "controller",
      title: "Controller",
      status: .fail,
      message: "controller unavailable"
    )
  }

  private static func makeRuntimePaths() throws -> RuntimePaths {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxDashboardTests-\(UUID().uuidString)", isDirectory: true)
    let paths = RuntimePaths(
      appSupport: root,
      profiles: root.appendingPathComponent("Profiles", isDirectory: true),
      runtime: root.appendingPathComponent("Runtime", isDirectory: true),
      subscriptions: root.appendingPathComponent("Subscriptions", isDirectory: true),
      logs: root.appendingPathComponent("Logs", isDirectory: true)
    )
    for directory in [paths.appSupport, paths.profiles, paths.runtime, paths.subscriptions, paths.logs] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    return paths
  }

  private static func makeIsolatedDefaults() throws -> UserDefaults {
    let suiteName = "ClashMaxDashboardTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return defaults
  }

  private static func makeRuleOverlayPreflightCore(in directory: URL, rejectedToken: String) throws -> URL {
    let coreURL = directory.appendingPathComponent("mihomo-preflight-\(UUID().uuidString)")
    let escapedToken = rejectedToken.replacingOccurrences(of: "'", with: "'\\''")
    try """
    #!/bin/sh
    config=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -f)
          shift
          config="$1"
          ;;
      esac
      shift
    done
    if [ -n "$config" ] && grep -q '\(escapedToken)' "$config"; then
      echo "rejected by test core"
      exit 1
    fi
    exit 0
    """.write(to: coreURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: coreURL.path)
    return coreURL
  }

  private static func clearSharedRoutingDefaults() {
    UserDefaults.standard.removeObject(forKey: proxyRoutingModeDefaultsKey)
    UserDefaults.standard.removeObject(forKey: tunDNSDefaultsVersionKey)
  }

  private static func installFakeBundledCoreForAppModelTests() throws {
    let root = AppConstants.bundledCoreRoot
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let coreURL = root.appendingPathComponent("mihomo")
    guard !FileManager.default.isExecutableFile(atPath: coreURL.path) else { return }
    try """
    #!/bin/sh
    sleep 3600
    """.write(to: coreURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: coreURL.path)
  }

  private static func streamConnection(id: String) -> ConnectionSnapshot {
    ConnectionSnapshot(
      id: id,
      network: "tcp",
      host: "\(id).example",
      upload: 1,
      download: 2,
      chain: ["DIRECT"],
      rule: "MATCH"
    )
  }

  private func makeRunningRuntimeModel(
    client: any MihomoAPIControlling,
    initialProxyGroups: [ProxyGroup] = [],
    publicIPInfoClient: (any PublicIPInfoFetching)? = nil,
    delayStateCacheTTL: TimeInterval = 600,
    systemProxyController: SystemProxyController? = nil,
    proxyPortReadinessProbe: any ProxyPortReadinessProbing = SocksProxyReadinessProbe(),
    defaults: UserDefaults? = nil
  ) async throws -> AppModel {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let resolvedDefaults: UserDefaults
    if let defaults {
      resolvedDefaults = defaults
    } else {
      resolvedDefaults = try Self.makeIsolatedDefaults()
    }
    let controller = CoreProcessController(
      launcher: FakeProcessLauncher(),
      validator: RecordingRuntimeConfigValidator(result: .success(())),
      readinessProbe: RecordingCoreReadinessProbe(),
      reaper: RecordingCoreProcessReaper(),
      portChecker: EmptyRuntimePortChecker()
    )
    let model = AppModel(
      paths: paths,
      profileStore: store,
      coreController: controller,
      systemProxyController: systemProxyController ?? SystemProxyController(
        commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
      ),
      proxyPortReadinessProbe: proxyPortReadinessProbe,
      apiClient: client,
      publicIPInfoClient: publicIPInfoClient ?? RecordingPublicIPInfoFetcher(infos: [
        Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: Date()),
      ]),
      defaults: resolvedDefaults,
      delayStateCacheTTL: delayStateCacheTTL
    )
    model.proxyGroups = initialProxyGroups

    try await controller.startUserMode(
      coreURL: URL(fileURLWithPath: "/tmp/mihomo"),
      configURL: configURL,
      workDirectory: paths.runtime,
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "abc")
    )

    return model
  }

  private func makeRunningTunnelModel(
    client: any MihomoAPIControlling,
    helperTransport: any HelperXPCTransport,
    tunRuntimeInspector: any TunRuntimeInspecting = RecordingTunRuntimeInspector(snapshots: []),
    systemProxyController: SystemProxyController? = nil,
    tunnelReadinessProbe: CoreReadinessProbing = RecordingCoreReadinessProbe(),
    proxyPortReadinessProbe: (any ProxyPortReadinessProbing)? = nil,
    defaults: UserDefaults? = nil
  ) async throws -> AppModel {
    let paths = try Self.makeRuntimePaths()
    let configURL = paths.appSupport.appendingPathComponent("profile.yaml")
    try Self.writeProxyConfig(named: "Japan", to: configURL)
    let store = ProfileStore(paths: paths, keychain: InMemorySecretStore())
    _ = try await store.importLocalConfig(from: configURL)
    let effectiveDefaults: UserDefaults
    if let defaults {
      effectiveDefaults = defaults
    } else {
      effectiveDefaults = try Self.makeIsolatedDefaults()
    }
    let helper = TunnelHelperClient(
      transport: helperTransport,
      service: StaticHelperService(status: .enabled),
      fingerprintProvider: StaticFingerprintProvider(fingerprint: "test"),
      registrationRecordStore: InMemoryHelperRegistrationRecordStore(storedFingerprint: "test")
    )
    let model = AppModel(
      paths: paths,
      profileStore: store,
      systemProxyController: systemProxyController ?? SystemProxyController(
        commandRunner: RecordingCommandRunner(outputs: Self.defaultNetworkSetupOutputs())
      ),
      helperClient: helper,
      tunnelReadinessProbe: tunnelReadinessProbe,
      // A stop that hands ports to a queued start probes 7890/9097; a real probe here would make
      // 20+ tests depend on what happens to be listening on this Mac.
      proxyPortReadinessProbe: proxyPortReadinessProbe ?? RecordingProxyPortReadinessProbe(),
      tunRuntimeInspector: tunRuntimeInspector,
      apiClient: client,
      publicIPInfoClient: RecordingPublicIPInfoFetcher(infos: [Self.makePublicIPInfo(ip: "203.0.113.1", fetchedAt: Date())]),
      defaults: effectiveDefaults
    )
    model.proxyRoutingMode = .tun
    model.tunnelCoreRunning = true
    model.tunEnabled = true
    return model
  }

  private func recordAppliedTunnelSnapshot(
    on model: AppModel,
    tunSettings: TunSettings
  ) {
    var overrides = model.overrides
    overrides.tunEnabled = true
    overrides.tunSettings = tunSettings
    model.settings.recordAppliedRuntimeSettingsSnapshot(
      AppliedRuntimeSettingsSnapshot(
        overrides: overrides,
        proxyRoutingMode: .tun,
        systemProxySettings: model.systemProxySettings,
        networkExtensionRoutingSettings: model.networkExtensionRoutingSettings,
        runtimeOwner: .tunnel,
        appliedAt: Date()
      )
    )
  }

  /// Polls a condition in wall-clock time, which a `Task.yield()` spin cannot do.
  ///
  /// This replaced every `for _ in 0..<N where … { await Task.yield() }` gate in this file.
  /// Yielding only reparks the test's own task on the main actor; the work it waits on parks on
  /// the cooperative pool between hops, so a fixed step budget drains in microseconds whenever
  /// that pool is busy — the spin counts, it never waits. That is how a 40-yield gate passed here
  /// and went red on a contended CI runner: the System Proxy restore chain runs a dozen
  /// `networksetup` round trips before it clears `systemProxyEnabled`, and the spin ran out
  /// mid-chain (`testSystemProxyRestoreIgnoresUnspecifiedRawProxyHosts`, red run 2026-08-15).
  ///
  /// Yields before it sleeps, and only starts sleeping once yielding stops paying off. Several
  /// callers wait on a *transient* flag — `runtimeDataLoading`, `isAddingSubscription` — that is
  /// set and cleared inside a single main-actor turn, and a coarse sleep can step straight over
  /// it. So the first `yieldBudget` checks reproduce the old spin exactly, with a budget larger
  /// than any it replaced (the largest was 50); real time only starts passing after that.
  private func waitUntil(
    _ isSatisfied: () async -> Bool,
    timeout: TimeInterval = 5,
    yieldBudget: Int = 60
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    var yields = 0
    while true {
      if await isSatisfied() { return }
      guard Date() < deadline else { return }
      if yields < yieldBudget {
        yields += 1
        await Task.yield()
      } else {
        try? await Task.sleep(nanoseconds: 2_000_000)
      }
    }
  }

  /// Gives pending work real time to run, for the assertions that prove something
  /// *did not* happen.
  ///
  /// `Task.yield()` alone cannot do that. It hands off turns, and a fixed number of
  /// turns elapses in microseconds under load, so the negative assertion passes
  /// vacuously — checked before the work it is denying could have run at all.
  private func settle(_ duration: TimeInterval = 0.05) async {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
  }

  private func assertSystemProxyRestoreIgnoresUnspecifiedRawProxyHost(
    _ rawHost: String,
    residualServer: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let paths = try Self.makeRuntimePaths()
    let defaults = try Self.makeIsolatedDefaults()
    let commandRunner = SequencedRecordingCommandRunner(
      outputs: Self.networkSetupOutputsWithResidualServer(residualServer)
    )
    let controller = SystemProxyController(commandRunner: commandRunner)
    let model = AppModel(
      paths: paths,
      profileStore: ProfileStore(paths: paths, keychain: InMemorySecretStore()),
      systemProxyController: controller,
      defaults: defaults
    )
    var settings = SystemProxySettings.default
    settings.proxyHost = rawHost

    XCTAssertTrue(model.updateSystemProxySettings(settings), file: file, line: line)
    model.setSystemProxyEnabled(true)

    await waitUntil { model.systemProxyEnabled }
    XCTAssertTrue(model.systemProxyEnabled, file: file, line: line)

    model.setSystemProxyEnabled(false)

    await waitUntil { !model.systemProxyEnabled }

    let webProxyDisableCount = commandRunner.commands.filter {
      $0 == "/usr/sbin/networksetup -setwebproxystate Wi-Fi off"
    }.count
    XCTAssertEqual(webProxyDisableCount, 1, file: file, line: line)
    XCTAssertFalse(model.systemProxyEnabled, file: file, line: line)
    XCTAssertNil(model.lastError, file: file, line: line)
  }

  private static func networkSetupOutputsWithResidualServer(_ server: String) -> [String: [String]] {
    [
      "/usr/sbin/networksetup -listallnetworkservices": [
        "Wi-Fi\n",
        "Wi-Fi\n",
        "Wi-Fi\n",
        "Wi-Fi\n",
      ],
      "/usr/sbin/networksetup -getwebproxy Wi-Fi": [
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: Yes\nServer: \(server)\nPort: 7890\n",
        "Enabled: Yes\nServer: \(server)\nPort: 7890\n",
        "Enabled: No\nServer:\nPort: 0\n",
      ],
      "/usr/sbin/networksetup -getsecurewebproxy Wi-Fi": [
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
      ],
      "/usr/sbin/networksetup -getsocksfirewallproxy Wi-Fi": [
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
        "Enabled: No\nServer:\nPort: 0\n",
      ],
      "/usr/sbin/networksetup -getproxybypassdomains Wi-Fi": [
        "There aren't any bypass domains set.\n",
        "There aren't any bypass domains set.\n",
        "There aren't any bypass domains set.\n",
        "There aren't any bypass domains set.\n",
      ],
    ]
  }

  private static func makePublicIPInfo(
    ip: String,
    fetchedAt: Date,
    countryCode: String = "NZ",
    countryName: String = "New Zealand",
    sourceHost: String? = "api.ip.sb"
  ) -> PublicIPInfo {
    PublicIPInfo(
      ipAddress: ip,
      countryCode: countryCode,
      countryName: countryName,
      region: "Auckland",
      city: "Auckland",
      asn: "AS23655",
      isp: "2degrees",
      organization: "Two Degrees Networks Limited",
      timezone: "Pacific/Auckland",
      latitude: -36.85,
      longitude: 174.76,
      sourceName: "test",
      sourceHost: sourceHost,
      fetchedAt: fetchedAt
    )
  }

  private static func waitForPublicIPInfo(
    _ model: AppModel,
    expectedIP: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    for _ in 0..<120 {
      if let info = model.publicIPInfoState.info,
         !model.publicIPInfoState.isLoading,
         expectedIP == nil || info.ipAddress == expectedIP
      {
        return
      }
      await Task.yield()
      try? await Task.sleep(nanoseconds: 2_000_000)
    }
    XCTFail("Timed out waiting for public IP info.", file: file, line: line)
  }
}

private actor GatedSnippetDiskIO: RuntimeSnippetLibraryDiskIOProviding {
  private var stored: [RuntimeSnippet] = []
  private var holdNext = false
  private var heldSave: CheckedContinuation<Void, Never>?

  func load(from url: URL) async throws -> [RuntimeSnippet] { stored }

  func save(_ snippets: [RuntimeSnippet], to url: URL) async throws {
    if holdNext {
      holdNext = false
      await withCheckedContinuation { heldSave = $0 }
    }
    stored = snippets
  }

  func holdNextSave() { holdNext = true }
  func isHoldingSave() -> Bool { heldSave != nil }
  func releaseSave() {
    heldSave?.resume()
    heldSave = nil
  }

  func snapshot() -> [RuntimeSnippet] { stored }
}

private actor RecordingPublicIPInfoFetcher: PublicIPInfoFetching {
  private let infos: [PublicIPInfo]
  private let delayNanoseconds: UInt64
  private var requests = 0

  init(infos: [PublicIPInfo], delayNanoseconds: UInt64 = 0) {
    self.infos = infos
    self.delayNanoseconds = delayNanoseconds
  }

  func fetchPublicIPInfo() async throws -> PublicIPInfo {
    requests += 1
    if delayNanoseconds > 0 {
      try await Task.sleep(nanoseconds: delayNanoseconds)
    }
    let index = min(requests - 1, max(infos.count - 1, 0))
    return infos[index]
  }

  func requestCount() -> Int {
    requests
  }
}

private final class ScriptedRuntimeStreamController: MihomoAPIControlling, @unchecked Sendable {
  private typealias TrafficContinuation = AsyncThrowingStream<TrafficSample, Error>.Continuation
  private typealias MemoryContinuation = AsyncThrowingStream<CoreMemorySample, Error>.Continuation
  private typealias LogContinuation = AsyncThrowingStream<LogEntry, Error>.Continuation
  private typealias ConnectionContinuation = AsyncThrowingStream<ConnectionsReport, Error>.Continuation

  private let base = RecordingMihomoController(
    proxyGroupsResponse: [],
    connectionsResponse: [],
    testDelayResult: 0
  )
  private let lock = NSLock()
  private var trafficContinuations: [TrafficContinuation] = []
  private var memoryContinuations: [MemoryContinuation] = []
  private var logContinuations: [LogContinuation] = []
  private var connectionContinuations: [ConnectionContinuation] = []
  private var terminatedTrafficSubscriptions: Set<Int> = []
  private var terminatedMemorySubscriptions: Set<Int> = []
  private var terminatedLogSubscriptions: Set<Int> = []
  private var terminatedConnectionSubscriptions: Set<Int> = []
  private var logLevels: [String] = []
  private var connectionIntervals: [Int] = []
  private var completedConnectionRequests = 0
  private var shouldHoldNextConnectionRequest = false
  private var heldConnectionRequest: CheckedContinuation<Void, Never>?

  func holdNextConnectionRequest() {
    lock.withLock { shouldHoldNextConnectionRequest = true }
  }

  func hasHeldConnectionRequest() -> Bool {
    lock.withLock { heldConnectionRequest != nil }
  }

  func releaseConnectionRequest() {
    let continuation = lock.withLock {
      let held = heldConnectionRequest
      heldConnectionRequest = nil
      return held
    }
    continuation?.resume()
  }

  func updateMode(_ mode: RunMode) async throws {
    try await base.updateMode(mode)
  }

  func updateIPv6(_ enabled: Bool) async throws {
    try await base.updateIPv6(enabled)
  }

  func proxyGroups() async throws -> [ProxyGroup] {
    try await base.proxyGroups()
  }

  func structuredProxyProviders() async throws -> [ProxyProvider] {
    try await base.structuredProxyProviders()
  }

  func ruleProviders() async throws -> [RuleProvider] {
    try await base.ruleProviders()
  }

  func rules() async throws -> [RuntimeRule] {
    try await base.rules()
  }

  func connections() async throws -> ConnectionsReport {
    let report = try await base.connections()
    recordCompletedConnectionRequest()
    await withCheckedContinuation { continuation in
      let held = lock.withLock {
        guard shouldHoldNextConnectionRequest else { return false }
        shouldHoldNextConnectionRequest = false
        heldConnectionRequest = continuation
        return true
      }
      if !held { continuation.resume() }
    }
    return report
  }

  func selectProxy(group: String, proxy: String) async throws {
    try await base.selectProxy(group: group, proxy: proxy)
  }

  func testDelay(proxy: String, testURL: URL, timeout: Int) async throws -> Int {
    try await base.testDelay(proxy: proxy, testURL: testURL, timeout: timeout)
  }

  func testGroupDelay(group: String, testURL: URL, timeout: Int) async throws -> [String: Int] {
    try await base.testGroupDelay(group: group, testURL: testURL, timeout: timeout)
  }

  func flushFakeIPCache() async throws {
    try await base.flushFakeIPCache()
  }

  func dnsQuery(name: String, type: String) async throws -> DNSQueryResult {
    try await base.dnsQuery(name: name, type: type)
  }

  func updateGeoDatabases(timeout: TimeInterval) async throws {
    try await base.updateGeoDatabases(timeout: timeout)
  }

  func healthCheckProvider(named provider: String) async throws {
    try await base.healthCheckProvider(named: provider)
  }

  func updateProxyProvider(named provider: String) async throws {
    try await base.updateProxyProvider(named: provider)
  }

  func updateRuleProvider(named provider: String) async throws {
    try await base.updateRuleProvider(named: provider)
  }

  func closeConnection(id: String) async throws {
    try await base.closeConnection(id: id)
  }

  func closeAllConnections() async throws {
    try await base.closeAllConnections()
  }

  func setTunEnabled(_ enabled: Bool) async throws {
    try await base.setTunEnabled(enabled)
  }

  func tunDNSMode() async throws -> String? {
    try await base.tunDNSMode()
  }

  func reloadConfig(path: String, force: Bool) async throws {
    try await base.reloadConfig(path: path, force: force)
  }

  func restart(configPath: String?) async throws {
    try await base.restart(configPath: configPath)
  }

  func trafficStream() -> AsyncThrowingStream<TrafficSample, Error> {
    AsyncThrowingStream { [weak self] continuation in
      self?.installTrafficContinuation(continuation)
    }
  }

  func memoryStream() -> AsyncThrowingStream<CoreMemorySample, Error> {
    AsyncThrowingStream { [weak self] continuation in
      self?.installMemoryContinuation(continuation)
    }
  }

  func logStream(level: String) -> AsyncThrowingStream<LogEntry, Error> {
    AsyncThrowingStream { [weak self] continuation in
      self?.installLogContinuation(continuation, level: level)
    }
  }

  func connectionStream(interval: Int) -> AsyncThrowingStream<ConnectionsReport, Error> {
    AsyncThrowingStream { [weak self] continuation in
      self?.installConnectionContinuation(continuation, interval: interval)
    }
  }

  func subscriptionCounts() -> [Int] {
    lock.lock()
    defer { lock.unlock() }
    return [trafficContinuations.count, logContinuations.count, connectionContinuations.count]
  }

  func memorySubscriptionCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return memoryContinuations.count
  }

  func memoryWasTerminated(subscription: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return terminatedMemorySubscriptions.contains(subscription)
  }

  func requestedLogLevels() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return logLevels
  }

  func requestedConnectionIntervals() -> [Int] {
    lock.lock()
    defer { lock.unlock() }
    return connectionIntervals
  }

  func connectionRequestCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return completedConnectionRequests
  }

  func firstGenerationWasTerminated() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return terminatedTrafficSubscriptions.contains(0)
      && terminatedLogSubscriptions.contains(0)
      && terminatedConnectionSubscriptions.contains(0)
  }

  func logAndConnectionWereTerminated(subscription: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return terminatedLogSubscriptions.contains(subscription)
      && terminatedConnectionSubscriptions.contains(subscription)
  }

  @discardableResult
  func yieldTraffic(_ sample: TrafficSample, subscription: Int) -> Bool {
    guard let continuation = trafficContinuation(at: subscription) else { return false }
    return Self.wasEnqueued(continuation.yield(sample))
  }

  @discardableResult
  func yieldMemory(_ sample: CoreMemorySample, subscription: Int) -> Bool {
    guard let continuation = memoryContinuation(at: subscription) else { return false }
    return Self.wasEnqueued(continuation.yield(sample))
  }

  @discardableResult
  func yieldLog(_ entry: LogEntry, subscription: Int) -> Bool {
    guard let continuation = logContinuation(at: subscription) else { return false }
    return Self.wasEnqueued(continuation.yield(entry))
  }

  @discardableResult
  func yieldConnections(_ snapshot: [ConnectionSnapshot], totals: TrafficTotals = .zero, subscription: Int) -> Bool {
    guard let continuation = connectionContinuation(at: subscription) else { return false }
    return Self.wasEnqueued(continuation.yield(ConnectionsReport(connections: snapshot, totals: totals)))
  }

  func finishTraffic(subscription: Int) {
    trafficContinuation(at: subscription)?.finish()
  }

  func finishMemory(subscription: Int) {
    memoryContinuation(at: subscription)?.finish()
  }

  func failLog(subscription: Int) {
    logContinuation(at: subscription)?.finish(
      throwing: AppError.helperResponse("scripted log stream disconnect")
    )
  }

  func finishConnections(subscription: Int) {
    connectionContinuation(at: subscription)?.finish()
  }

  private func installTrafficContinuation(_ continuation: TrafficContinuation) {
    lock.lock()
    let index = trafficContinuations.count
    trafficContinuations.append(continuation)
    lock.unlock()
    continuation.onTermination = { [weak self] _ in
      self?.recordTrafficTermination(index)
    }
  }

  private func installMemoryContinuation(_ continuation: MemoryContinuation) {
    lock.lock()
    let index = memoryContinuations.count
    memoryContinuations.append(continuation)
    lock.unlock()
    continuation.onTermination = { [weak self] _ in
      self?.recordMemoryTermination(index)
    }
  }

  private func installLogContinuation(_ continuation: LogContinuation, level: String) {
    lock.lock()
    let index = logContinuations.count
    logContinuations.append(continuation)
    logLevels.append(level)
    lock.unlock()
    continuation.onTermination = { [weak self] _ in
      self?.recordLogTermination(index)
    }
  }

  private func installConnectionContinuation(_ continuation: ConnectionContinuation, interval: Int) {
    lock.lock()
    let index = connectionContinuations.count
    connectionContinuations.append(continuation)
    connectionIntervals.append(interval)
    lock.unlock()
    continuation.onTermination = { [weak self] _ in
      self?.recordConnectionTermination(index)
    }
  }

  private func trafficContinuation(at index: Int) -> TrafficContinuation? {
    lock.lock()
    defer { lock.unlock() }
    return trafficContinuations.indices.contains(index) ? trafficContinuations[index] : nil
  }

  private func memoryContinuation(at index: Int) -> MemoryContinuation? {
    lock.lock()
    defer { lock.unlock() }
    return memoryContinuations.indices.contains(index) ? memoryContinuations[index] : nil
  }

  private func logContinuation(at index: Int) -> LogContinuation? {
    lock.lock()
    defer { lock.unlock() }
    return logContinuations.indices.contains(index) ? logContinuations[index] : nil
  }

  private func connectionContinuation(at index: Int) -> ConnectionContinuation? {
    lock.lock()
    defer { lock.unlock() }
    return connectionContinuations.indices.contains(index) ? connectionContinuations[index] : nil
  }

  private func recordTrafficTermination(_ index: Int) {
    lock.lock()
    terminatedTrafficSubscriptions.insert(index)
    lock.unlock()
  }

  private func recordMemoryTermination(_ index: Int) {
    lock.lock()
    terminatedMemorySubscriptions.insert(index)
    lock.unlock()
  }

  private func recordLogTermination(_ index: Int) {
    lock.lock()
    terminatedLogSubscriptions.insert(index)
    lock.unlock()
  }

  private func recordConnectionTermination(_ index: Int) {
    lock.lock()
    terminatedConnectionSubscriptions.insert(index)
    lock.unlock()
  }

  private func recordCompletedConnectionRequest() {
    lock.lock()
    completedConnectionRequests += 1
    lock.unlock()
  }

  private static func wasEnqueued<Element>(
    _ result: AsyncThrowingStream<Element, Error>.Continuation.YieldResult
  ) -> Bool {
    if case .enqueued = result {
      return true
    }
    return false
  }
}

private actor RecordingMihomoController: MihomoAPIControlling {
  private var proxyGroupsResponses: [[ProxyGroup]]
  private let proxyProvidersResponse: [ProxyProvider]
  private let ruleProvidersResponse: [RuleProvider]
  private var connectionsResponse: [ConnectionSnapshot]
  private let testDelayResults: [Int]
  private let testDelayFailureMessages: [String?]
  private let modeUpdateDelayNanoseconds: UInt64
  private let proxyGroupsDelayNanoseconds: UInt64
  private let selectProxyDelaysNanoseconds: [UInt64]
  private let selectProxyFailureMessage: String?
  private let testDelayDelaysNanoseconds: [UInt64]
  private let healthCheckDelayNanoseconds: UInt64
  private let closeConnectionDelayNanoseconds: UInt64
  private let proxyProviderUpdateDelayNanoseconds: UInt64
  private let ruleProviderUpdateDelayNanoseconds: UInt64
  private let healthCheckFailureMessage: String?
  private let closeConnectionFailureMessage: String?
  private let proxyProviderUpdateFailures: [String: String]
  private let ruleProviderUpdateFailures: [String: String]
  private let reloadFailureMessage: String?
  private let reloadFailureMessages: [String?]
  private let restartFailureMessage: String?
  private let setTunEnabledFailureMessage: String?
  private let ignoreHealthCheckCancellation: Bool
  private let ignoreCloseConnectionCancellation: Bool
  private var modeUpdates: [RunMode] = []
  private var proxySelections: [String] = []
  private var proxySelectionAttempts = 0
  private var nextSelectionAction: (@MainActor @Sendable () async throws -> Void)?
  private var proxyGroupsRequests = 0
  private var delayRequests: [String] = []
  private var delayRequestURLValues: [URL] = []
  private var groupDelayRequests: [(group: String, testURL: URL)] = []
  private var groupDelayFailureMessage: String?
  private var groupDelayFailure: Error?
  private var groupDelayOmittedNodes: Set<String> = []
  private var groupMembers: [String: [String]] = [:]
  private var fakeIPFlushRequests = 0
  private var fakeIPFlushFailureMessage: String?
  private var dnsQueryRequests: [(name: String, type: String)] = []
  private var dnsQueryResults: [DNSQueryResult] = []
  private var dnsQueryFailureMessage: String?
  private var geoUpdateRequests: [TimeInterval] = []
  private var geoUpdateFailureMessage: String?
  private var healthCheckRequests: [String] = []
  private var proxyProviderUpdateRequests: [String] = []
  private var ruleProviderUpdateRequests: [String] = []
  private var closedConnections: [String] = []
  private var closedAllRequestCount = 0
  private var reloadRequests: [(path: String, force: Bool)] = []
  private var restartRequests: [String?] = []
  private var tunEnabledUpdates: [Bool] = []
  private var tunDNSModeResponse: String?
  private var ipv6Updates: [Bool] = []

  init(
    proxyGroupsResponse: [ProxyGroup],
    proxyProvidersResponse: [ProxyProvider] = [],
    ruleProvidersResponse: [RuleProvider] = [],
    connectionsResponse: [ConnectionSnapshot] = [],
    testDelayResult: Int,
    modeUpdateDelayNanoseconds: UInt64 = 0,
    proxyGroupsDelayNanoseconds: UInt64 = 0,
    selectProxyDelaysNanoseconds: [UInt64] = [],
    selectProxyFailureMessage: String? = nil,
    testDelayDelaysNanoseconds: [UInt64] = [],
    healthCheckDelayNanoseconds: UInt64 = 0,
    closeConnectionDelayNanoseconds: UInt64 = 0,
    proxyProviderUpdateDelayNanoseconds: UInt64 = 0,
    ruleProviderUpdateDelayNanoseconds: UInt64 = 0,
    healthCheckFailureMessage: String? = nil,
    closeConnectionFailureMessage: String? = nil,
    proxyProviderUpdateFailures: [String: String] = [:],
    ruleProviderUpdateFailures: [String: String] = [:],
    reloadFailureMessage: String? = nil,
    reloadFailureMessages: [String?] = [],
    restartFailureMessage: String? = nil,
    setTunEnabledFailureMessage: String? = nil,
    ignoreHealthCheckCancellation: Bool = false,
    ignoreCloseConnectionCancellation: Bool = false
  ) {
    self.init(
      proxyGroupsResponses: [proxyGroupsResponse],
      proxyProvidersResponse: proxyProvidersResponse,
      ruleProvidersResponse: ruleProvidersResponse,
      connectionsResponse: connectionsResponse,
      testDelayResults: [testDelayResult],
      modeUpdateDelayNanoseconds: modeUpdateDelayNanoseconds,
      proxyGroupsDelayNanoseconds: proxyGroupsDelayNanoseconds,
      selectProxyDelaysNanoseconds: selectProxyDelaysNanoseconds,
      selectProxyFailureMessage: selectProxyFailureMessage,
      testDelayDelaysNanoseconds: testDelayDelaysNanoseconds,
      healthCheckDelayNanoseconds: healthCheckDelayNanoseconds,
      closeConnectionDelayNanoseconds: closeConnectionDelayNanoseconds,
      proxyProviderUpdateDelayNanoseconds: proxyProviderUpdateDelayNanoseconds,
      ruleProviderUpdateDelayNanoseconds: ruleProviderUpdateDelayNanoseconds,
      healthCheckFailureMessage: healthCheckFailureMessage,
      closeConnectionFailureMessage: closeConnectionFailureMessage,
      proxyProviderUpdateFailures: proxyProviderUpdateFailures,
      ruleProviderUpdateFailures: ruleProviderUpdateFailures,
      reloadFailureMessage: reloadFailureMessage,
      reloadFailureMessages: reloadFailureMessages,
      restartFailureMessage: restartFailureMessage,
      setTunEnabledFailureMessage: setTunEnabledFailureMessage,
      ignoreHealthCheckCancellation: ignoreHealthCheckCancellation,
      ignoreCloseConnectionCancellation: ignoreCloseConnectionCancellation
    )
  }

  init(
    proxyGroupsResponse: [ProxyGroup],
    proxyProvidersResponse: [ProxyProvider] = [],
    ruleProvidersResponse: [RuleProvider] = [],
    connectionsResponse: [ConnectionSnapshot] = [],
    testDelayResults: [Int],
    modeUpdateDelayNanoseconds: UInt64 = 0,
    proxyGroupsDelayNanoseconds: UInt64 = 0,
    selectProxyDelaysNanoseconds: [UInt64] = [],
    selectProxyFailureMessage: String? = nil,
    testDelayDelaysNanoseconds: [UInt64] = [],
    healthCheckDelayNanoseconds: UInt64 = 0,
    closeConnectionDelayNanoseconds: UInt64 = 0,
    proxyProviderUpdateDelayNanoseconds: UInt64 = 0,
    ruleProviderUpdateDelayNanoseconds: UInt64 = 0,
    healthCheckFailureMessage: String? = nil,
    closeConnectionFailureMessage: String? = nil,
    proxyProviderUpdateFailures: [String: String] = [:],
    ruleProviderUpdateFailures: [String: String] = [:],
    reloadFailureMessage: String? = nil,
    reloadFailureMessages: [String?] = [],
    restartFailureMessage: String? = nil,
    setTunEnabledFailureMessage: String? = nil,
    ignoreHealthCheckCancellation: Bool = false,
    ignoreCloseConnectionCancellation: Bool = false
  ) {
    self.init(
      proxyGroupsResponses: [proxyGroupsResponse],
      proxyProvidersResponse: proxyProvidersResponse,
      ruleProvidersResponse: ruleProvidersResponse,
      connectionsResponse: connectionsResponse,
      testDelayResults: testDelayResults,
      modeUpdateDelayNanoseconds: modeUpdateDelayNanoseconds,
      proxyGroupsDelayNanoseconds: proxyGroupsDelayNanoseconds,
      selectProxyDelaysNanoseconds: selectProxyDelaysNanoseconds,
      selectProxyFailureMessage: selectProxyFailureMessage,
      testDelayDelaysNanoseconds: testDelayDelaysNanoseconds,
      healthCheckDelayNanoseconds: healthCheckDelayNanoseconds,
      closeConnectionDelayNanoseconds: closeConnectionDelayNanoseconds,
      proxyProviderUpdateDelayNanoseconds: proxyProviderUpdateDelayNanoseconds,
      ruleProviderUpdateDelayNanoseconds: ruleProviderUpdateDelayNanoseconds,
      healthCheckFailureMessage: healthCheckFailureMessage,
      closeConnectionFailureMessage: closeConnectionFailureMessage,
      proxyProviderUpdateFailures: proxyProviderUpdateFailures,
      ruleProviderUpdateFailures: ruleProviderUpdateFailures,
      reloadFailureMessage: reloadFailureMessage,
      reloadFailureMessages: reloadFailureMessages,
      restartFailureMessage: restartFailureMessage,
      setTunEnabledFailureMessage: setTunEnabledFailureMessage,
      ignoreHealthCheckCancellation: ignoreHealthCheckCancellation,
      ignoreCloseConnectionCancellation: ignoreCloseConnectionCancellation
    )
  }

  init(
    proxyGroupsResponses: [[ProxyGroup]],
    proxyProvidersResponse: [ProxyProvider] = [],
    ruleProvidersResponse: [RuleProvider] = [],
    connectionsResponse: [ConnectionSnapshot] = [],
    testDelayResults: [Int],
    testDelayFailureMessages: [String?] = [],
    modeUpdateDelayNanoseconds: UInt64 = 0,
    proxyGroupsDelayNanoseconds: UInt64 = 0,
    selectProxyDelaysNanoseconds: [UInt64] = [],
    selectProxyFailureMessage: String? = nil,
    testDelayDelaysNanoseconds: [UInt64] = [],
    healthCheckDelayNanoseconds: UInt64 = 0,
    closeConnectionDelayNanoseconds: UInt64 = 0,
    proxyProviderUpdateDelayNanoseconds: UInt64 = 0,
    ruleProviderUpdateDelayNanoseconds: UInt64 = 0,
    healthCheckFailureMessage: String? = nil,
    closeConnectionFailureMessage: String? = nil,
    proxyProviderUpdateFailures: [String: String] = [:],
    ruleProviderUpdateFailures: [String: String] = [:],
    reloadFailureMessage: String? = nil,
    reloadFailureMessages: [String?] = [],
    restartFailureMessage: String? = nil,
    setTunEnabledFailureMessage: String? = nil,
    ignoreHealthCheckCancellation: Bool = false,
    ignoreCloseConnectionCancellation: Bool = false
  ) {
    self.proxyGroupsResponses = proxyGroupsResponses
    self.proxyProvidersResponse = proxyProvidersResponse
    self.ruleProvidersResponse = ruleProvidersResponse
    self.connectionsResponse = connectionsResponse
    self.testDelayResults = testDelayResults
    self.testDelayFailureMessages = testDelayFailureMessages
    self.modeUpdateDelayNanoseconds = modeUpdateDelayNanoseconds
    self.proxyGroupsDelayNanoseconds = proxyGroupsDelayNanoseconds
    self.selectProxyDelaysNanoseconds = selectProxyDelaysNanoseconds
    self.selectProxyFailureMessage = selectProxyFailureMessage
    self.testDelayDelaysNanoseconds = testDelayDelaysNanoseconds
    self.healthCheckDelayNanoseconds = healthCheckDelayNanoseconds
    self.closeConnectionDelayNanoseconds = closeConnectionDelayNanoseconds
    self.proxyProviderUpdateDelayNanoseconds = proxyProviderUpdateDelayNanoseconds
    self.ruleProviderUpdateDelayNanoseconds = ruleProviderUpdateDelayNanoseconds
    self.healthCheckFailureMessage = healthCheckFailureMessage
    self.closeConnectionFailureMessage = closeConnectionFailureMessage
    self.proxyProviderUpdateFailures = proxyProviderUpdateFailures
    self.ruleProviderUpdateFailures = ruleProviderUpdateFailures
    self.reloadFailureMessage = reloadFailureMessage
    self.reloadFailureMessages = reloadFailureMessages
    self.restartFailureMessage = restartFailureMessage
    self.setTunEnabledFailureMessage = setTunEnabledFailureMessage
    self.ignoreHealthCheckCancellation = ignoreHealthCheckCancellation
    self.ignoreCloseConnectionCancellation = ignoreCloseConnectionCancellation
  }

  func updateMode(_ mode: RunMode) async throws {
    try await sleepIfNeeded(modeUpdateDelayNanoseconds)
    modeUpdates.append(mode)
  }

  func updateIPv6(_ enabled: Bool) async throws {
    ipv6Updates.append(enabled)
  }

  func proxyGroups() async throws -> [ProxyGroup] {
    let index = proxyGroupsRequests
    proxyGroupsRequests += 1
    try await sleepIfNeeded(proxyGroupsDelayNanoseconds)
    let responseIndex = min(index, max(proxyGroupsResponses.count - 1, 0))
    return proxyGroupsResponses[responseIndex]
  }

  func setProxyGroupsResponse(_ groups: [ProxyGroup]) {
    proxyGroupsResponses = [groups]
  }

  func structuredProxyProviders() async throws -> [ProxyProvider] {
    proxyProvidersResponse
  }

  func ruleProviders() async throws -> [RuleProvider] {
    ruleProvidersResponse
  }

  func rules() async throws -> [RuntimeRule] {
    []
  }

  func connections() async throws -> ConnectionsReport {
    ConnectionsReport(connections: connectionsResponse)
  }

  func selectProxy(group: String, proxy: String) async throws {
    let index = proxySelectionAttempts
    proxySelectionAttempts += 1
    try await sleepIfNeeded(delay(at: index, in: selectProxyDelaysNanoseconds))
    if let action = nextSelectionAction {
      nextSelectionAction = nil
      try await action()
    }
    if let selectProxyFailureMessage {
      throw AppError.helperResponse(selectProxyFailureMessage)
    }
    proxySelections.append("\(group):\(proxy)")
  }

  func onNextSelection(_ action: @escaping @MainActor @Sendable () async throws -> Void) {
    nextSelectionAction = action
  }

  func testDelay(proxy: String, testURL: URL, timeout: Int) async throws -> Int {
    let index = delayRequests.count
    delayRequests.append(proxy)
    delayRequestURLValues.append(testURL)
    try await sleepIfNeeded(delay(at: index, in: testDelayDelaysNanoseconds))
    if let failureMessage = failureMessage(at: index, in: testDelayFailureMessages) {
      throw AppError.helperResponse(failureMessage)
    }
    let resultIndex = min(index, max(testDelayResults.count - 1, 0))
    return testDelayResults[resultIndex]
  }

  /// Mirrors the real `/group/{name}/delay` contract: one call answers for the whole group, and a
  /// node that failed its probe is *omitted* from the response rather than reported as an error.
  ///
  /// By default the members are resolved from the scripted `proxyGroupsResponses` and measured
  /// through the same scripted per-node behaviour as `testDelay`, so a test that scripts delays or
  /// failures gets the same numbers whichever path the batch takes.
  func testGroupDelay(group: String, testURL: URL, timeout: Int) async throws -> [String: Int] {
    groupDelayRequests.append((group: group, testURL: testURL))
    if let groupDelayFailure {
      throw groupDelayFailure
    }
    if let groupDelayFailureMessage {
      throw AppError.helperResponse(groupDelayFailureMessage)
    }
    let members = try groupMemberNames(for: group)
    var delays: [String: Int] = [:]
    for member in members where !groupDelayOmittedNodes.contains(member) {
      do {
        delays[member] = try await testDelay(proxy: member, testURL: testURL, timeout: timeout)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // A failed probe simply does not appear in the response.
        continue
      }
    }
    return delays
  }

  private func groupMemberNames(for group: String) throws -> [String] {
    if let scripted = groupMembers[group] {
      return scripted
    }
    let index = min(max(proxyGroupsRequests - 1, 0), max(proxyGroupsResponses.count - 1, 0))
    guard let match = proxyGroupsResponses[index].first(where: { $0.name == group }) else {
      throw MihomoAPIClient.ClientError.unknownProxyGroup(group)
    }
    return match.nodes.filter { $0.isSelectable && $0.supportsDelayTesting }.map(\.name)
  }

  func setGroupDelayFailureMessage(_ message: String?) {
    groupDelayFailureMessage = message
  }

  /// Fails the whole-group request with a specific error, which is what separates "this core has
  /// no such group" (degrade to per-node) from every other failure (report and stop).
  func setGroupDelayFailure(_ error: Error?) {
    groupDelayFailure = error
  }

  func setGroupDelayOmittedNodes(_ names: Set<String>) {
    groupDelayOmittedNodes = names
  }

  func setGroupMembers(_ members: [String: [String]]) {
    groupMembers = members
  }

  func recordedGroupDelayRequests() -> [(group: String, testURL: URL)] {
    groupDelayRequests
  }

  func flushFakeIPCache() async throws {
    fakeIPFlushRequests += 1
    if let fakeIPFlushFailureMessage {
      throw AppError.helperResponse(fakeIPFlushFailureMessage)
    }
  }

  func setFakeIPFlushFailureMessage(_ message: String?) {
    fakeIPFlushFailureMessage = message
  }

  func recordedFakeIPFlushRequests() -> Int {
    fakeIPFlushRequests
  }

  func dnsQuery(name: String, type: String) async throws -> DNSQueryResult {
    dnsQueryRequests.append((name: name, type: type))
    if let dnsQueryFailureMessage {
      throw AppError.helperResponse(dnsQueryFailureMessage)
    }
    guard !dnsQueryResults.isEmpty else {
      return DNSQueryResult(name: name, queryType: type, status: 0, answers: [])
    }
    let index = min(dnsQueryRequests.count - 1, dnsQueryResults.count - 1)
    return dnsQueryResults[index]
  }

  func setDNSQueryResults(_ results: [DNSQueryResult]) {
    dnsQueryResults = results
  }

  func setDNSQueryFailureMessage(_ message: String?) {
    dnsQueryFailureMessage = message
  }

  func recordedDNSQueries() -> [(name: String, type: String)] {
    dnsQueryRequests
  }

  func updateGeoDatabases(timeout: TimeInterval) async throws {
    geoUpdateRequests.append(timeout)
    if let geoUpdateFailureMessage {
      throw AppError.helperResponse(geoUpdateFailureMessage)
    }
  }

  func setGeoUpdateFailureMessage(_ message: String?) {
    geoUpdateFailureMessage = message
  }

  func recordedGeoUpdateRequests() -> [TimeInterval] {
    geoUpdateRequests
  }

  func healthCheckProvider(named provider: String) async throws {
    healthCheckRequests.append(provider)
    try await sleepIfNeeded(healthCheckDelayNanoseconds, ignoringCancellation: ignoreHealthCheckCancellation)
    if let healthCheckFailureMessage {
      throw AppError.helperResponse(healthCheckFailureMessage)
    }
  }

  func updateProxyProvider(named provider: String) async throws {
    try await sleepIfNeeded(proxyProviderUpdateDelayNanoseconds)
    proxyProviderUpdateRequests.append(provider)
    if let failure = proxyProviderUpdateFailures[provider] {
      throw AppError.helperResponse(failure)
    }
  }

  func updateRuleProvider(named provider: String) async throws {
    try await sleepIfNeeded(ruleProviderUpdateDelayNanoseconds)
    ruleProviderUpdateRequests.append(provider)
    if let failure = ruleProviderUpdateFailures[provider] {
      throw AppError.helperResponse(failure)
    }
  }

  func closeConnection(id: String) async throws {
    closedConnections.append(id)
    try await sleepIfNeeded(closeConnectionDelayNanoseconds, ignoringCancellation: ignoreCloseConnectionCancellation)
    if let closeConnectionFailureMessage {
      throw AppError.helperResponse(closeConnectionFailureMessage)
    }
    connectionsResponse.removeAll { $0.id == id }
  }

  func closeAllConnections() async throws {
    closedAllRequestCount += 1
  }

  func setTunEnabled(_ enabled: Bool) async throws {
    if let setTunEnabledFailureMessage {
      throw AppError.helperResponse(setTunEnabledFailureMessage)
    }
    tunEnabledUpdates.append(enabled)
  }

  func tunDNSMode() async throws -> String? {
    tunDNSModeResponse
  }

  func setTunDNSModeResponse(_ value: String?) {
    tunDNSModeResponse = value
  }

  func reloadConfig(path: String, force: Bool) async throws {
    let reloadIndex = reloadRequests.count
    reloadRequests.append((path, force))
    if reloadIndex < reloadFailureMessages.count, let failureMessage = reloadFailureMessages[reloadIndex] {
      throw AppError.helperResponse(failureMessage)
    }
    if let reloadFailureMessage {
      throw AppError.helperResponse(reloadFailureMessage)
    }
  }

  func restart(configPath: String?) async throws {
    if let restartFailureMessage {
      throw AppError.helperResponse(restartFailureMessage)
    }
    restartRequests.append(configPath)
  }

  nonisolated func trafficStream() -> AsyncThrowingStream<TrafficSample, Error> {
    AsyncThrowingStream { _ in }
  }

  nonisolated func memoryStream() -> AsyncThrowingStream<CoreMemorySample, Error> {
    AsyncThrowingStream { _ in }
  }

  nonisolated func logStream(level: String) -> AsyncThrowingStream<LogEntry, Error> {
    AsyncThrowingStream { _ in }
  }

  nonisolated func connectionStream(interval: Int) -> AsyncThrowingStream<ConnectionsReport, Error> {
    AsyncThrowingStream { _ in }
  }

  func delayRequestCount() -> Int {
    delayRequests.count
  }

  func delayRequestURLs() -> [URL] {
    delayRequestURLValues
  }

  func delayRequestProxies() -> [String] {
    delayRequests
  }

  func updatedModes() -> [RunMode] {
    modeUpdates
  }

  func selectedProxyRequestCount() -> Int {
    proxySelections.count
  }

  func selectedProxyRequests() -> [String] {
    proxySelections
  }

  func proxyGroupsRequestCount() -> Int {
    proxyGroupsRequests
  }

  func healthCheckRequestCount() -> Int {
    healthCheckRequests.count
  }

  func healthCheckProviders() -> [String] {
    healthCheckRequests
  }

  func updatedProxyProviders() -> [String] {
    proxyProviderUpdateRequests
  }

  func updatedRuleProviders() -> [String] {
    ruleProviderUpdateRequests
  }

  func closedConnectionIDs() -> [String] {
    closedConnections
  }

  func closeAllRequestCount() -> Int {
    closedAllRequestCount
  }

  func reloadRequestPaths() -> [String] {
    reloadRequests.map(\.path)
  }

  func reloadRequestForces() -> [Bool] {
    reloadRequests.map(\.force)
  }

  func restartRequestCount() -> Int {
    restartRequests.count
  }

  func tunEnabledUpdateValues() -> [Bool] {
    tunEnabledUpdates
  }

  func ipv6UpdateValues() -> [Bool] {
    ipv6Updates
  }

  private func delay(at index: Int, in delays: [UInt64]) -> UInt64 {
    guard !delays.isEmpty else { return 0 }
    return delays[min(index, delays.count - 1)]
  }

  private func failureMessage(at index: Int, in failures: [String?]) -> String? {
    guard !failures.isEmpty else { return nil }
    return failures[min(index, failures.count - 1)]
  }

  private func sleepIfNeeded(_ nanoseconds: UInt64, ignoringCancellation: Bool = false) async throws {
    guard nanoseconds > 0 else { return }
    do {
      try await Task.sleep(nanoseconds: nanoseconds)
    } catch {
      if ignoringCancellation, error is CancellationError {
        return
      }
      throw error
    }
  }
}

private actor RecordingPingTester: PingTesting {
  private let results: [Int]
  private var requestedHosts: [String] = []

  init(results: [Int]) {
    self.results = results
  }

  func ping(host: String, timeoutMilliseconds: Int) async throws -> Int {
    requestedHosts.append(host)
    let index = min(requestedHosts.count - 1, max(results.count - 1, 0))
    return results[index]
  }

  func requestCount() -> Int {
    requestedHosts.count
  }

  func hosts() -> [String] {
    requestedHosts
  }
}

private struct EmptyRuntimePortChecker: RuntimePortChecking {
  func listeners(on ports: [Int]) async -> [PortListener] {
    []
  }
}

@MainActor
private final class RecordingProxyPortReadinessProbe: ProxyPortReadinessProbing {
  private(set) var requests: [ProxyPortReadinessRequest] = []
  var result: Result<Void, Error>
  var onProbe: (() -> Void)?
  /// Scripted answers for `isAcceptingConnections`, consumed in order; `false` once exhausted.
  var acceptingReplies: [Bool] = []
  var alwaysAccepting = false
  var alwaysBindable = true
  private(set) var acceptingRequests: [ProxyPortReadinessRequest] = []
  private(set) var bindableRequests: [ProxyPortReadinessRequest] = []

  init(result: Result<Void, Error> = .success(())) {
    self.result = result
  }

  func isAcceptingConnections(host: String, port: Int) async -> Bool {
    acceptingRequests.append(ProxyPortReadinessRequest(host: host, port: port, serviceName: "accepting"))
    if alwaysAccepting { return true }
    guard !acceptingReplies.isEmpty else { return false }
    return acceptingReplies.removeFirst()
  }

  func isPortBindable(host: String, port: Int) async -> Bool {
    bindableRequests.append(ProxyPortReadinessRequest(host: host, port: port, serviceName: "bindable"))
    return alwaysBindable
  }

  func waitUntilReady(host: String, port: Int) async throws {
    requests.append(ProxyPortReadinessRequest(host: host, port: port))
    onProbe?()
    try result.get()
  }

  func waitUntilOpen(host: String, port: Int, serviceName: String) async throws {
    requests.append(ProxyPortReadinessRequest(host: host, port: port, serviceName: serviceName))
    onProbe?()
    try result.get()
  }
}

private actor ControllableStartTunnelHelperTransport: HelperXPCTransport {
  private var requestedStarts = 0
  private var completedStarts = 0
  private var stops = 0
  private var pendingStarts: [CheckedContinuation<Void, Never>] = []

  func status() async throws -> HelperClientResponse {
    let running = completedStarts > stops
    return HelperClientResponse(
      payload: HelperXPCPayload.response(ok: true, running: running, pid: running ? 99 : 0)
    )
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    requestedStarts += 1
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      pendingStarts.append(continuation)
    }
    completedStarts += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    stops += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: false))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    _ = try await stopTunnel()
    return try await startTunnel(coreURL: coreURL, configURL: configURL, workDirectory: workDirectory, secret: secret)
  }

  func recentLogs() async throws -> [String] {
    []
  }

  func releaseNextStart() {
    guard !pendingStarts.isEmpty else { return }
    pendingStarts.removeFirst().resume()
  }

  func startCount() -> Int { requestedStarts }
  func stopCount() -> Int { stops }
}

private actor ReadyTunnelHelperTransport: HelperXPCTransport {
  private var holdStatus = false
  private var statusFailure: String?
  func failStatus(_ message: String) { statusFailure = message }
  private var statusGate: CheckedContinuation<Void, Never>?

  func holdNextStatus() { holdStatus = true }
  func releaseStatus() {
    holdStatus = false
    statusGate?.resume()
    statusGate = nil
  }

  private var starts = 0
  private var stops = 0
  private var restarts = 0
  private var statuses = 0

  func status() async throws -> HelperClientResponse {
    if let statusFailure { return .failure(statusFailure) }
    if holdStatus {
      holdStatus = false
      await withCheckedContinuation { statusGate = $0 }
    }
    statuses += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: starts > stops, pid: starts > stops ? 99 : 0))
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    starts += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    stops += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: false))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    restarts += 1
    _ = try await stopTunnel()
    return try await startTunnel(coreURL: coreURL, configURL: configURL, workDirectory: workDirectory, secret: secret)
  }

  func recentLogs() async throws -> [String] {
    []
  }

  func startCount() -> Int { starts }
  func stopCount() -> Int { stops }
  func restartCount() -> Int { restarts }
  func statusCount() -> Int { statuses }
}

private actor StopTimedOutTunnelHelperTransport: HelperXPCTransport {
  private var stops = 0
  private var starts = 0

  func status() async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    starts += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    stops += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(
      ok: false,
      running: true,
      pid: 99,
      code: HelperResponseCode.stopTimedOut,
      message: "Mihomo pid 99 is still running 5.0s after SIGTERM and SIGKILL"
    ))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    try await startTunnel(coreURL: coreURL, configURL: configURL, workDirectory: workDirectory, secret: secret)
  }

  func recentLogs() async throws -> [String] {
    []
  }

  func stopCount() -> Int { stops }
  func startCount() -> Int { starts }
}

private actor StopStillRunningTunnelHelperTransport: HelperXPCTransport {
  private var stops = 0

  func status() async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    stops += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    try await startTunnel(coreURL: coreURL, configURL: configURL, workDirectory: workDirectory, secret: secret)
  }

  func recentLogs() async throws -> [String] {
    []
  }

  func stopCount() -> Int { stops }
}

private actor FailingRestartTunnelHelperTransport: HelperXPCTransport {
  private var restarts = 0
  private var stops = 0

  func status() async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    stops += 1
    return HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: false))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    restarts += 1
    throw AppError.helperResponse("restart refused")
  }

  func recentLogs() async throws -> [String] {
    []
  }

  func restartCount() -> Int { restarts }
  func stopCount() -> Int { stops }
}

private actor StoppedStatusAfterStartTunnelHelperTransport: HelperXPCTransport {
  func status() async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: false))
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: true, pid: 99))
  }

  func stopTunnel() async throws -> HelperClientResponse {
    HelperClientResponse(payload: HelperXPCPayload.response(ok: true, running: false))
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    try await startTunnel(coreURL: coreURL, configURL: configURL, workDirectory: workDirectory, secret: secret)
  }

  func recentLogs() async throws -> [String] {
    []
  }
}

private actor FailingStatusTunnelHelperTransport: HelperXPCTransport {
  func status() async throws -> HelperClientResponse {
    throw AppError.helperResponse("lookup failed")
  }

  func startTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    .failure("unused")
  }

  func stopTunnel() async throws -> HelperClientResponse {
    .failure("unused")
  }

  func restartTunnel(coreURL: URL, configURL: URL, workDirectory: URL, secret: String) async throws -> HelperClientResponse {
    .failure("unused")
  }

  func recentLogs() async throws -> [String] {
    []
  }
}

private actor RecordingTunRuntimeInspector: TunRuntimeInspecting {
  private var snapshots: [TunDiagnosticsSnapshot]
  private var fallbackSnapshot: TunDiagnosticsSnapshot = .empty
  private var requests: [TunRuntimeInspectionConfiguration] = []

  init(snapshots: [TunDiagnosticsSnapshot]) {
    self.snapshots = snapshots
  }

  func inspect(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticsSnapshot {
    requests.append(configuration)
    guard !snapshots.isEmpty else {
      return fallbackSnapshot
    }
    let snapshot = snapshots.removeFirst()
    fallbackSnapshot = snapshot
    return snapshot
  }

  func configurations() -> [TunRuntimeInspectionConfiguration] {
    requests
  }
}

@MainActor
private final class RecordingAppGlobalShortcutRegistrar: GlobalShortcutRegistering {
  let failuresToReturn: [GlobalShortcutRegistrationFailure]
  private(set) var registrations: [GlobalShortcutRegistration] = []
  private(set) var unregisterCount = 0

  init(failuresToReturn: [GlobalShortcutRegistrationFailure] = []) {
    self.failuresToReturn = failuresToReturn
  }

  func register(
    _ registrations: [GlobalShortcutRegistration],
    handler: @escaping @MainActor (GlobalShortcutAction) -> Void
  ) -> [GlobalShortcutRegistrationFailure] {
    self.registrations = registrations
    return failuresToReturn
  }

  func unregisterAll() {
    unregisterCount += 1
    registrations = []
  }
}

@MainActor
private final class StaticHelperService: HelperServiceManaging {
  var status: SMAppService.Status
  let statusAfterRegister: SMAppService.Status
  private(set) var registerCount = 0
  private(set) var unregisterCount = 0
  private(set) var openSettingsCount = 0

  init(status: SMAppService.Status, statusAfterRegister: SMAppService.Status = .enabled) {
    self.status = status
    self.statusAfterRegister = statusAfterRegister
  }

  func register() throws {
    registerCount += 1
    status = statusAfterRegister
  }

  func unregister() async throws {
    unregisterCount += 1
    status = .notRegistered
  }

  func openSystemSettingsLoginItems() {
    openSettingsCount += 1
  }
}

/// Fails the first registration the way a stale BTM record does, then behaves
/// normally — the shape of the retry the setup sheet has to survive.
private final class FailingThenApprovingHelperService: HelperServiceManaging {
  static let message = "Operation not permitted"

  var status: SMAppService.Status = .notRegistered
  private(set) var registerCount = 0

  func register() throws {
    registerCount += 1
    guard registerCount > 1 else {
      throw NSError(
        domain: "TestHelperServiceErrorDomain",
        code: 42,
        userInfo: [NSLocalizedDescriptionKey: Self.message]
      )
    }
    status = .requiresApproval
  }

  func unregister() async throws {
    status = .notRegistered
  }

  func openSystemSettingsLoginItems() {}
}

private final class StubInstallLocationInspector: AppInstallLocationInspecting {
  var locationIssue: AppInstallLocationIssue?

  init(issue: AppInstallLocationIssue?) {
    locationIssue = issue
  }
}

private final class FakeLoginItemService: LoginItemManaging {
  var status: SMAppService.Status
  private let registerError: Error?
  private let unregisterError: Error?
  private let registerKeepsStatus: Bool
  private(set) var registerCount = 0
  private(set) var unregisterCount = 0
  private(set) var openSettingsCount = 0

  init(
    status: SMAppService.Status,
    registerError: Error? = nil,
    unregisterError: Error? = nil,
    registerKeepsStatus: Bool = false
  ) {
    self.status = status
    self.registerError = registerError
    self.unregisterError = unregisterError
    self.registerKeepsStatus = registerKeepsStatus
  }

  func register() throws {
    registerCount += 1
    if let registerError {
      throw registerError
    }
    if !registerKeepsStatus {
      status = .enabled
    }
  }

  func unregister() async throws {
    unregisterCount += 1
    if let unregisterError {
      throw unregisterError
    }
    status = .notRegistered
  }

  func openSystemSettingsLoginItems() {
    openSettingsCount += 1
  }
}

private struct StaticFingerprintProvider: HelperFingerprintProviding {
  let fingerprint: String

  func currentFingerprint() throws -> String {
    fingerprint
  }
}

private final class InMemoryHelperRegistrationRecordStore: HelperRegistrationRecordStoring, @unchecked Sendable {
  var storedFingerprint: String?

  init(storedFingerprint: String?) {
    self.storedFingerprint = storedFingerprint
  }

  func helperFingerprint() -> String? {
    storedFingerprint
  }

  func setHelperFingerprint(_ fingerprint: String?) {
    storedFingerprint = fingerprint
  }
}

private final class FailingDNSApplyCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.FailingDNSApplyCommandRunner")
  private var _commands: [String] = []

  init(outputs: [String: String]) {
    self.outputs = outputs
  }

  var commands: [String] {
    queue.sync { _commands }
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    queue.sync {
      _commands.append(command)
    }
    if command == "/usr/sbin/networksetup -setdnsservers Wi-Fi 114.114.114.114" {
      throw NSError(
        domain: "ClashMaxTests.FailingDNSApplyCommandRunner",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Injected DNS failure for \(command)"]
      )
    }
    return outputs[command] ?? ""
  }
}

private final class DNSRestoreEventCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let events: StopEventRecorder
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.DNSRestoreEventCommandRunner")
  private var _commands: [String] = []

  init(outputs: [String: String], events: StopEventRecorder) {
    self.outputs = outputs
    self.events = events
  }

  var commands: [String] {
    queue.sync { _commands }
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    queue.sync {
      _commands.append(command)
    }
    if command == "/usr/sbin/networksetup -setdnsservers Wi-Fi Empty" {
      await MainActor.run {
        events.append("dnsRestore")
      }
    }
    return outputs[command] ?? ""
  }
}

private struct FailingCoreReadinessProbe: CoreReadinessProbing {
  let message: String

  func waitUntilReady(api: CoreAPIEndpoint) async throws -> String {
    throw AppError.coreNotReady(message)
  }
}

private final class GuardWarningCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.GuardWarningCommandRunner")
  private var secureWebReads = 0

  init(outputs: [String: String]) {
    self.outputs = outputs
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    var shouldFail = false
    queue.sync {
      if command == "/usr/sbin/networksetup -getsecurewebproxy Wi-Fi" {
        secureWebReads += 1
        shouldFail = secureWebReads > 1
      }
    }
    if shouldFail {
      throw NSError(
        domain: "ClashMaxTests.GuardWarningCommandRunner",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Injected guard query failure for \(command)"]
      )
    }
    return outputs[command] ?? ""
  }
}

private final class SlowRecordingCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let delayNanoseconds: UInt64
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.SlowRecordingCommandRunner")
  private var _commands: [String] = []

  init(outputs: [String: String], delayNanoseconds: UInt64 = 10_000_000) {
    self.outputs = outputs
    self.delayNanoseconds = delayNanoseconds
  }

  var commands: [String] {
    queue.sync { _commands }
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    queue.sync {
      _commands.append(command)
    }
    try? await Task.sleep(nanoseconds: delayNanoseconds)
    return outputs[command] ?? ""
  }
}

/// Command runner that can suspend the next command issued after `arm()` until
/// the test calls `release()`. Used to stall the System Proxy restore mid-flight
/// so a test can observe whether the runtime transition is serialized behind it.
private final class GateableCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let lock = NSLock()
  private var _commands: [String] = []
  private var armed = false
  private var released = false
  private var _gateReached = false
  private var continuation: CheckedContinuation<Void, Never>?

  init(outputs: [String: String]) {
    self.outputs = outputs
  }

  var commands: [String] {
    lock.lock(); defer { lock.unlock() }
    return _commands
  }

  /// True once the gated command has actually suspended.
  var gateReached: Bool {
    lock.lock(); defer { lock.unlock() }
    return _gateReached
  }

  /// Suspend the next command this runner receives until `release()` is called.
  func arm() {
    lock.lock(); defer { lock.unlock() }
    armed = true
  }

  /// Let a gated command resume (and unblock any command armed but not yet run).
  func release() {
    lock.lock()
    released = true
    let pending = continuation
    continuation = nil
    lock.unlock()
    pending?.resume()
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    let shouldGate: Bool = {
      lock.lock(); defer { lock.unlock() }
      _commands.append(command)
      guard armed else { return false }
      armed = false
      _gateReached = true
      return true
    }()
    if shouldGate {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        lock.lock()
        if released {
          lock.unlock()
          continuation.resume()
        } else {
          self.continuation = continuation
          lock.unlock()
        }
      }
    }
    return outputs[command] ?? ""
  }
}

/// Command runner that returns canned output until `startFailing()` is called,
/// after which every command throws. Lets a test enable System Proxy normally and
/// then make the subsequent restore fail.
private final class FailableCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let lock = NSLock()
  private var _commands: [String] = []
  private var failing = false

  init(outputs: [String: String]) {
    self.outputs = outputs
  }

  var commands: [String] {
    lock.lock(); defer { lock.unlock() }
    return _commands
  }

  func startFailing() {
    lock.lock(); defer { lock.unlock() }
    failing = true
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    let shouldFail: Bool = {
      lock.lock(); defer { lock.unlock() }
      _commands.append(command)
      return failing
    }()
    if shouldFail {
      throw NSError(
        domain: "ClashMaxTests.FailableCommandRunner",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "simulated networksetup failure"]
      )
    }
    return outputs[command] ?? ""
  }
}

@MainActor
private final class CountingProcessLauncher: CoreProcessLaunching {
  private(set) var launchCount = 0
  private(set) var launchedConfigPaths: [String] = []

  func launch(executable: URL, arguments: [String], environment: [String: String], workDirectory: URL) throws -> RunningCoreProcess {
    launchCount += 1
    if let configFlagIndex = arguments.firstIndex(of: "-f"),
       arguments.indices.contains(configFlagIndex + 1)
    {
      launchedConfigPaths.append(arguments[configFlagIndex + 1])
    }
    return FakeRunningProcess(processIdentifier: Int32(1000 + launchCount))
  }
}

@MainActor
private final class StopEventRecorder {
  private(set) var values: [String] = []

  func append(_ value: String) {
    values.append(value)
  }
}

@MainActor
private final class OrderedProcessLauncher: CoreProcessLaunching {
  private let events: StopEventRecorder

  init(events: StopEventRecorder) {
    self.events = events
  }

  func launch(executable: URL, arguments: [String], environment: [String: String], workDirectory: URL) throws -> RunningCoreProcess {
    OrderedRunningProcess(events: events)
  }
}

@MainActor
private final class OrderedRunningProcess: RunningCoreProcess {
  let processIdentifier: Int32 = 4242
  var onTermination: ((Int32) -> Void)?
  private(set) var isRunning = true
  private let events: StopEventRecorder

  init(events: StopEventRecorder) {
    self.events = events
  }

  func terminate() {
    events.append("coreStop")
    isRunning = false
    onTermination?(0)
  }

  func kill() {
    isRunning = false
  }

  func recentOutputTail(maxBytes: Int) -> String {
    ""
  }
}

@MainActor
private final class UnstoppableProcessLauncher: CoreProcessLaunching {
  private let events: StopEventRecorder
  let process: UnstoppableRunningProcess

  init(events: StopEventRecorder) {
    self.events = events
    process = UnstoppableRunningProcess(events: events)
  }

  func launch(executable: URL, arguments: [String], environment: [String: String], workDirectory: URL) throws -> RunningCoreProcess {
    process
  }
}

@MainActor
private final class UnstoppableRunningProcess: RunningCoreProcess {
  let processIdentifier: Int32 = 4343
  var onTermination: ((Int32) -> Void)?
  let isRunning = true
  private let events: StopEventRecorder

  init(events: StopEventRecorder) {
    self.events = events
  }

  func terminate() {
    events.append("coreStop")
  }

  func kill() {
    events.append("coreKill")
  }

  func recentOutputTail(maxBytes: Int) -> String {
    ""
  }
}

private final class ManualNetworkEnvironmentMonitor: NetworkEnvironmentMonitoring, @unchecked Sendable {
  private let stream: AsyncStream<NetworkEnvironmentEvent>
  private let continuation: AsyncStream<NetworkEnvironmentEvent>.Continuation

  init() {
    var continuation: AsyncStream<NetworkEnvironmentEvent>.Continuation!
    stream = AsyncStream { continuation = $0 }
    self.continuation = continuation
  }

  var events: AsyncStream<NetworkEnvironmentEvent> {
    stream
  }

  func start() {}

  func stop() {
    continuation.finish()
  }

  func emit(_ event: NetworkEnvironmentEvent) {
    continuation.yield(event)
  }
}

private struct StaticCurrentNetworkProvider: CurrentNetworkProviding {
  let network: WiFiNetworkSnapshot

  init(ssid: String?) {
    network = ssid.map(WiFiNetworkSnapshot.joined) ?? .unavailable(.notAssociated)
  }

  init(unavailable reason: WiFiSSIDUnavailableReason) {
    network = .unavailable(reason)
  }

  func currentNetwork() -> WiFiNetworkSnapshot {
    network
  }
}

private final class MutableCurrentNetworkProvider: CurrentNetworkProviding, @unchecked Sendable {
  private let lock = NSLock()
  private var value: WiFiNetworkSnapshot

  var network: WiFiNetworkSnapshot {
    get {
      lock.lock()
      defer { lock.unlock() }
      return value
    }
    set {
      lock.lock()
      value = newValue
      lock.unlock()
    }
  }

  var ssid: String? {
    get { network.ssid }
    set { network = newValue.map(WiFiNetworkSnapshot.joined) ?? .unavailable(.notAssociated) }
  }

  init(ssid: String?) {
    value = ssid.map(WiFiNetworkSnapshot.joined) ?? .unavailable(.notAssociated)
  }

  init(unavailable reason: WiFiSSIDUnavailableReason) {
    value = .unavailable(reason)
  }

  func currentNetwork() -> WiFiNetworkSnapshot {
    network
  }
}
