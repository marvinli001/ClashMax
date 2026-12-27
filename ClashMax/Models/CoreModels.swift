import Darwin
import Foundation
import Yams

private extension KeyedDecodingContainer {
  func decodeDefault<T: Decodable>(
    _ type: T.Type,
    forKey key: Key,
    default defaultValue: @autoclosure () -> T
  ) -> T {
    (try? decodeIfPresent(type, forKey: key)) ?? defaultValue()
  }
}

private extension String {
  var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}

enum OutboundProxyEndpointKind: String, Codable, CaseIterable, Identifiable, Sendable {
  case socks5
  case http

  var id: String { rawValue }
}

struct OutboundProxyAuthentication: Codable, Equatable, Sendable {
  var username: String

  init(username: String) {
    self.username = username
  }
}

struct OutboundProxyHTTPOptions: Codable, Equatable, Sendable {
  var tlsEnabled: Bool
  var serverName: String?
  var skipCertificateVerification: Bool

  init(
    tlsEnabled: Bool = false,
    serverName: String? = nil,
    skipCertificateVerification: Bool = false
  ) {
    self.tlsEnabled = tlsEnabled
    self.serverName = serverName
    self.skipCertificateVerification = skipCertificateVerification
  }
}

struct OutboundProxySOCKS5Options: Codable, Equatable, Sendable {
  var udpEnabled: Bool

  init(udpEnabled: Bool = false) {
    self.udpEnabled = udpEnabled
  }
}

struct OutboundProxyEndpoint: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var kind: OutboundProxyEndpointKind
  var host: String
  var port: Int
  var authentication: OutboundProxyAuthentication?
  var httpOptions: OutboundProxyHTTPOptions
  var socks5Options: OutboundProxySOCKS5Options

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case kind
    case host
    case port
    case authentication
    case httpOptions
    case socks5Options
  }

  init(
    id: UUID = UUID(),
    name: String,
    kind: OutboundProxyEndpointKind,
    host: String,
    port: Int,
    authentication: OutboundProxyAuthentication? = nil,
    httpOptions: OutboundProxyHTTPOptions = OutboundProxyHTTPOptions(),
    socks5Options: OutboundProxySOCKS5Options = OutboundProxySOCKS5Options()
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    self.host = host
    self.port = port
    self.authentication = authentication
    self.httpOptions = httpOptions
    self.socks5Options = socks5Options
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    kind = try container.decode(OutboundProxyEndpointKind.self, forKey: .kind)
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(Int.self, forKey: .port)
    authentication = try container.decodeIfPresent(
      OutboundProxyAuthentication.self,
      forKey: .authentication
    )
    httpOptions = try container.decodeIfPresent(
      OutboundProxyHTTPOptions.self,
      forKey: .httpOptions
    ) ?? OutboundProxyHTTPOptions()
    socks5Options = try container.decodeIfPresent(
      OutboundProxySOCKS5Options.self,
      forKey: .socks5Options
    ) ?? OutboundProxySOCKS5Options()
  }
}

enum OutboundProxyEndpointSecretState: String, Equatable, Sendable {
  case notRequired
  case ready
  case missingSecret
}

struct ResolvedOutboundProxyEndpoint: Equatable, Sendable {
  var endpoint: OutboundProxyEndpoint
  var password: String?

  var secretState: OutboundProxyEndpointSecretState {
    guard endpoint.authentication != nil else { return .notRequired }
    guard
      let password,
      !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      return .missingSecret
    }
    return .ready
  }

  var isReady: Bool {
    secretState != .missingSecret
  }
}

enum OutboundProxyEndpointTestState: Equatable, Sendable {
  case untested
  case testing
  case ready
  case unreachable(String)

  var displayName: String {
    switch self {
    case .untested:
      return String(localized: "Untested")
    case .testing:
      return String(localized: "Testing")
    case .ready:
      return String(localized: "Ready")
    case .unreachable:
      return String(localized: "Unreachable")
    }
  }
}

extension OutboundProxyEndpoint {
  var isTCPOnly: Bool {
    kind == .http || !socks5Options.udpEnabled
  }
}

enum ProfileSource: Codable, Equatable, Sendable {
  case localFile(originalPath: String?)
  case subscription(id: UUID)
  case manualProxy(endpointID: UUID)

  private enum CodingKeys: String, CodingKey {
    case kind
    case originalPath
    case subscriptionID
    case endpointID
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let kind = try container.decode(String.self, forKey: .kind)
    switch kind {
    case "localFile":
      self = try .localFile(originalPath: container.decodeIfPresent(String.self, forKey: .originalPath))
    case "subscription":
      self = try .subscription(id: container.decode(UUID.self, forKey: .subscriptionID))
    case "manualProxy":
      self = try .manualProxy(endpointID: container.decode(UUID.self, forKey: .endpointID))
    default:
      throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown profile source")
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .localFile(originalPath):
      try container.encode("localFile", forKey: .kind)
      try container.encodeIfPresent(originalPath, forKey: .originalPath)
    case let .subscription(id):
      try container.encode("subscription", forKey: .kind)
      try container.encode(id, forKey: .subscriptionID)
    case let .manualProxy(endpointID):
      try container.encode("manualProxy", forKey: .kind)
      try container.encode(endpointID, forKey: .endpointID)
    }
  }
}

extension ProfileSource {
  var displayName: String {
    switch self {
    case .localFile: String(localized: "Local YAML")
    case .subscription: String(localized: "Subscription")
    case .manualProxy: String(localized: "Manual Proxy")
    }
  }
}

enum SubscriptionProviderFetchProxy: String, Codable, CaseIterable, Identifiable, Sendable {
  case defaultOrder
  case direct
  case localClashProxy
  case systemProxy

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .defaultOrder: String(localized: "Default")
    case .direct: String(localized: "Direct")
    case .localClashProxy: String(localized: "Local Clash Proxy")
    case .systemProxy: String(localized: "System Proxy")
    }
  }
}

enum SubscriptionContentKind: String, Codable, Equatable, Sendable {
  case clashConfig
  case proxyProviderContent
  case shareLinkList
  case base64ShareLinkList
}

enum SubscriptionTemplateKind: String, Codable, CaseIterable, Identifiable, Sendable {
  case minimal
  case global
  case rule
  case cnDirect

  static let legacyVersion = 1
  static let currentVersion = 2

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .minimal: String(localized: "Minimal")
    case .global: String(localized: "Global")
    case .rule: String(localized: "Rule")
    case .cnDirect: String(localized: "CN Direct")
    }
  }

  var description: String {
    switch self {
    case .minimal:
      return String(localized: "Only Proxy, Auto, DIRECT, DNS defaults, and MATCH.")
    case .global:
      return String(localized: "Send all traffic through the generated Proxy group with app-managed DNS defaults.")
    case .rule:
      return String(localized: "Use a practical rule-mode template with private network direct rules and app-managed DNS defaults.")
    case .cnDirect:
      return String(localized: "Route common China/private destinations direct before MATCH, with ClashX-style DNS defaults.")
    }
  }

  var presetSummary: String {
    switch self {
    case .minimal:
      return String(localized: "Smallest generated profile for provider subscriptions.")
    case .global:
      return String(localized: "All traffic goes through the generated select group.")
    case .rule:
      return String(localized: "Private and local traffic stays direct before fallback.")
    case .cnDirect:
      return String(localized: "Private and China geodata rules stay direct before fallback.")
    }
  }

  var ruleSummary: String {
    switch self {
    case .minimal:
      return String(localized: "Rules: MATCH to the final policy.")
    case .global:
      return String(localized: "Rules: MATCH to the generated proxy group.")
    case .rule:
      return String(localized: "Rules: local domain plus private IPv4 CIDRs direct, then MATCH.")
    case .cnDirect:
      return String(localized: "Rules: private and CN geodata direct, then MATCH.")
    }
  }

  var dnsSummary: String {
    String(localized: "DNS: v2 templates add fake-ip, system hosts, rule-respecting resolver defaults, and fallback filtering.")
  }

  func versionSummary(version: Int) -> String {
    Self.emitsDNSBase(version: version)
      ? String(localized: "Template v2: includes app-managed DNS base.")
      : String(localized: "Template v1: legacy generated provider rules without DNS base.")
  }

  /// Whether the generated provider template authors the whole `dns:` block. v1 profiles keep
  /// whatever DNS the subscription implied, so the DNS override panel must not credit the template.
  static func emitsDNSBase(version: Int) -> Bool {
    version >= currentVersion
  }
}

struct SubscriptionRequestHeader: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var value: String

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case value
  }

  init(id: UUID = UUID(), name: String = "", value: String = "") {
    self.id = id
    self.name = name
    self.value = value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
  }

  var normalizedName: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var normalizedValue: String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct SubscriptionProviderOptions: Codable, Equatable, Sendable {
  static let minimumIntervalSeconds = 60
  static let maximumIntervalSeconds = 86_400

  var intervalSeconds: Int
  var filter: String
  var excludeFilter: String
  var excludeType: String
  var overrideYAML: String
  var runtimeMergeYAML: String
  var requestHeaders: [SubscriptionRequestHeader]
  var fetchProxy: SubscriptionProviderFetchProxy
  var primaryGroupName: String
  var autoGroupName: String
  var finalRulePolicy: String
  var ruleOverlay: RuleOverlaySettings
  var generatedTemplate: SubscriptionTemplateKind
  var generatedTemplateVersion: Int
  /// Roadmap C3: the user's answer about the subscription's own network-reachable `listeners`.
  /// `nil` means never asked, which keeps them off.
  var exposedListenerPolicy: InheritedListenerPolicy?

  private enum CodingKeys: String, CodingKey {
    case intervalSeconds
    case filter
    case excludeFilter
    case excludeType
    case overrideYAML
    case runtimeMergeYAML
    case runtimeMergeYAMLEnabled
    case requestHeaders
    case fetchProxy
    case primaryGroupName
    case autoGroupName
    case finalRulePolicy
    case ruleOverlay
    case generatedTemplate
    case generatedTemplateVersion
    case exposedListenerPolicy
  }

  init(
    intervalSeconds: Int = 300,
    filter: String = "",
    excludeFilter: String = "",
    excludeType: String = "",
    overrideYAML: String = "",
    runtimeMergeYAML: String = "",
    requestHeaders: [SubscriptionRequestHeader] = [],
    fetchProxy: SubscriptionProviderFetchProxy = .defaultOrder,
    primaryGroupName: String = "Proxy",
    autoGroupName: String = "Auto",
    finalRulePolicy: String = "Proxy",
    ruleOverlay: RuleOverlaySettings = .disabled,
    generatedTemplate: SubscriptionTemplateKind = .minimal,
    generatedTemplateVersion: Int = SubscriptionTemplateKind.currentVersion,
    exposedListenerPolicy: InheritedListenerPolicy? = nil
  ) {
    self.intervalSeconds = min(max(intervalSeconds, Self.minimumIntervalSeconds), Self.maximumIntervalSeconds)
    self.filter = filter
    self.excludeFilter = excludeFilter
    self.excludeType = excludeType
    self.overrideYAML = overrideYAML
    self.runtimeMergeYAML = runtimeMergeYAML
    self.requestHeaders = requestHeaders
    self.fetchProxy = fetchProxy
    self.primaryGroupName = primaryGroupName
    self.autoGroupName = autoGroupName
    self.finalRulePolicy = finalRulePolicy
    self.ruleOverlay = ruleOverlay
    self.generatedTemplate = generatedTemplate
    self.generatedTemplateVersion = max(1, generatedTemplateVersion)
    self.exposedListenerPolicy = exposedListenerPolicy
  }

  static let `default` = SubscriptionProviderOptions()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      intervalSeconds: container.decodeDefault(Int.self, forKey: .intervalSeconds, default: defaults.intervalSeconds),
      filter: container.decodeDefault(String.self, forKey: .filter, default: defaults.filter),
      excludeFilter: container.decodeDefault(String.self, forKey: .excludeFilter, default: defaults.excludeFilter),
      excludeType: container.decodeDefault(String.self, forKey: .excludeType, default: defaults.excludeType),
      overrideYAML: container.decodeDefault(String.self, forKey: .overrideYAML, default: defaults.overrideYAML),
      runtimeMergeYAML: container.decodeDefault(String.self, forKey: .runtimeMergeYAML, default: defaults.runtimeMergeYAML),
      requestHeaders: container.decodeDefault(
        [SubscriptionRequestHeader].self,
        forKey: .requestHeaders,
        default: defaults.requestHeaders
      ),
      fetchProxy: container.decodeDefault(SubscriptionProviderFetchProxy.self, forKey: .fetchProxy, default: defaults.fetchProxy),
      primaryGroupName: container.decodeDefault(String.self, forKey: .primaryGroupName, default: defaults.primaryGroupName),
      autoGroupName: container.decodeDefault(String.self, forKey: .autoGroupName, default: defaults.autoGroupName),
      finalRulePolicy: container.decodeDefault(String.self, forKey: .finalRulePolicy, default: defaults.finalRulePolicy),
      ruleOverlay: container.decodeDefault(RuleOverlaySettings.self, forKey: .ruleOverlay, default: defaults.ruleOverlay),
      generatedTemplate: container.decodeDefault(
        SubscriptionTemplateKind.self,
        forKey: .generatedTemplate,
        default: defaults.generatedTemplate
      ),
      generatedTemplateVersion: container.decodeDefault(
        Int.self,
        forKey: .generatedTemplateVersion,
        default: SubscriptionTemplateKind.legacyVersion
      ),
      exposedListenerPolicy: try? container.decodeIfPresent(InheritedListenerPolicy.self, forKey: .exposedListenerPolicy)
    )
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(intervalSeconds, forKey: .intervalSeconds)
    try container.encode(filter, forKey: .filter)
    try container.encode(excludeFilter, forKey: .excludeFilter)
    try container.encode(excludeType, forKey: .excludeType)
    try container.encode(overrideYAML, forKey: .overrideYAML)
    if hasRuntimeMergeYAML {
      try container.encode(true, forKey: .runtimeMergeYAMLEnabled)
    }
    try container.encode(requestHeaders, forKey: .requestHeaders)
    try container.encode(fetchProxy, forKey: .fetchProxy)
    try container.encode(primaryGroupName, forKey: .primaryGroupName)
    try container.encode(autoGroupName, forKey: .autoGroupName)
    try container.encode(finalRulePolicy, forKey: .finalRulePolicy)
    try container.encode(ruleOverlay, forKey: .ruleOverlay)
    try container.encode(generatedTemplate, forKey: .generatedTemplate)
    try container.encode(generatedTemplateVersion, forKey: .generatedTemplateVersion)
    try container.encodeIfPresent(exposedListenerPolicy, forKey: .exposedListenerPolicy)
  }

  var normalizedHeaders: [String: String] {
    requestHeaders.reduce(into: [String: String]()) { result, header in
      let name = header.normalizedName
      guard !name.isEmpty else { return }
      result[name] = header.normalizedValue
    }
  }

  var hasRuntimeMergeYAML: Bool {
    !runtimeMergeYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var requiresRuntimeConfigPreflight: Bool {
    hasRuntimeMergeYAML || ruleOverlay.hasRuntimeOverlay
  }
}

struct ProviderOptionsRuntimeDiff: Identifiable, Codable, Equatable, Sendable {
  var category: String
  var title: String
  var before: String
  var after: String
  var isAdvanced: Bool

  var id: String { "\(category):\(title)" }

  init(
    category: String,
    title: String,
    before: String,
    after: String,
    isAdvanced: Bool = false
  ) {
    self.category = category
    self.title = title
    self.before = before
    self.after = after
    self.isAdvanced = isAdvanced
  }
}

struct ProviderOptionsRisk: Identifiable, Codable, Equatable, Sendable {
  enum Severity: String, Codable, Sendable {
    case info
    case warning
    case danger

    var displayName: String {
      switch self {
      case .info:
        return String(localized: "Info")
      case .warning:
        return String(localized: "Warning")
      case .danger:
        return String(localized: "Danger")
      }
    }
  }

  var source: String
  var keyPath: String
  var key: String
  var severity: Severity
  var message: String

  var id: String { "\(source):\(keyPath):\(severity.rawValue)" }
}

struct SubscriptionProviderOptionsGuardrailReport: Codable, Equatable, Sendable {
  var runtimeDiff: [ProviderOptionsRuntimeDiff]
  var risks: [ProviderOptionsRisk]
  var presetTitle: String
  var presetDescription: String
  var presetDetails: [String]
  var rollbackAvailable: Bool

  var hasDangerousRisks: Bool {
    risks.contains { $0.severity == .danger }
  }

  var hasWarnings: Bool {
    risks.contains { $0.severity == .warning || $0.severity == .danger }
  }

  var summary: String {
    if hasDangerousRisks {
      return String(localized: "Review high-risk provider options before saving.")
    }
    if hasWarnings {
      return String(localized: "Review provider option warnings before saving.")
    }
    return String(localized: "Provider options are within the guarded generated template.")
  }

  static func analyze(
    options: SubscriptionProviderOptions,
    baseline: SubscriptionProviderOptions = .default,
    rollbackOptions: SubscriptionProviderOptions? = nil
  ) -> SubscriptionProviderOptionsGuardrailReport {
    SubscriptionProviderOptionsGuardrailReport(
      runtimeDiff: runtimeDiff(options: options, baseline: baseline),
      risks: yamlRisks(options: options),
      presetTitle: options.generatedTemplate.displayName,
      presetDescription: options.generatedTemplate.description,
      presetDetails: [
        options.generatedTemplate.presetSummary,
        options.generatedTemplate.ruleSummary,
        options.generatedTemplate.versionSummary(version: options.generatedTemplateVersion),
        options.generatedTemplate.dnsSummary,
      ],
      rollbackAvailable: rollbackOptions.map { $0 != options } ?? false
    )
  }

  private static func runtimeDiff(
    options: SubscriptionProviderOptions,
    baseline: SubscriptionProviderOptions
  ) -> [ProviderOptionsRuntimeDiff] {
    var result: [ProviderOptionsRuntimeDiff] = []
    appendDiff(
      &result,
      category: String(localized: "Template"),
      title: String(localized: "Preset"),
      before: baseline.generatedTemplate.displayName,
      after: options.generatedTemplate.displayName
    )
    appendDiff(
      &result,
      category: String(localized: "Template"),
      title: String(localized: "Version"),
      before: "\(baseline.generatedTemplateVersion)",
      after: "\(options.generatedTemplateVersion)"
    )
    appendDiff(
      &result,
      category: String(localized: "Provider"),
      title: String(localized: "Refresh Interval"),
      before: "\(baseline.intervalSeconds)s",
      after: "\(options.intervalSeconds)s"
    )
    appendDiff(
      &result,
      category: String(localized: "Provider"),
      title: String(localized: "Fetch Proxy"),
      before: baseline.fetchProxy.displayName,
      after: options.fetchProxy.displayName
    )
    appendDiff(
      &result,
      category: String(localized: "Groups"),
      title: String(localized: "Select Group"),
      before: baseline.primaryGroupName,
      after: options.primaryGroupName
    )
    appendDiff(
      &result,
      category: String(localized: "Groups"),
      title: String(localized: "URL-Test Group"),
      before: baseline.autoGroupName,
      after: options.autoGroupName
    )
    appendDiff(
      &result,
      category: String(localized: "Rules"),
      title: String(localized: "Final MATCH Policy"),
      before: baseline.finalRulePolicy,
      after: options.finalRulePolicy
    )
    appendDiff(
      &result,
      category: String(localized: "Rules"),
      title: String(localized: "Rule Overlay"),
      before: baseline.ruleOverlay.summary,
      after: options.ruleOverlay.summary
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Provider Filter"),
      before: normalizedPresenceLabel(baseline.filter),
      after: normalizedPresenceLabel(options.filter),
      isAdvanced: true
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Exclude Filter"),
      before: normalizedPresenceLabel(baseline.excludeFilter),
      after: normalizedPresenceLabel(options.excludeFilter),
      isAdvanced: true
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Exclude Type"),
      before: normalizedPresenceLabel(baseline.excludeType),
      after: normalizedPresenceLabel(options.excludeType),
      isAdvanced: true
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Provider Override YAML"),
      before: normalizedPresenceLabel(baseline.overrideYAML),
      after: normalizedPresenceLabel(options.overrideYAML),
      isAdvanced: true
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Runtime Merge YAML"),
      before: normalizedPresenceLabel(baseline.runtimeMergeYAML),
      after: normalizedPresenceLabel(options.runtimeMergeYAML),
      isAdvanced: true
    )
    appendDiff(
      &result,
      category: String(localized: "Advanced"),
      title: String(localized: "Custom Headers"),
      before: "\(baseline.normalizedHeaders.count)",
      after: "\(options.normalizedHeaders.count)",
      isAdvanced: true
    )
    return result
  }

  private static func appendDiff(
    _ result: inout [ProviderOptionsRuntimeDiff],
    category: String,
    title: String,
    before: String,
    after: String,
    isAdvanced: Bool = false
  ) {
    guard before != after else { return }
    result.append(
      ProviderOptionsRuntimeDiff(
        category: category,
        title: title,
        before: before.isEmpty ? String(localized: "Empty") : before,
        after: after.isEmpty ? String(localized: "Empty") : after,
        isAdvanced: isAdvanced
      )
    )
  }

  private static func normalizedPresenceLabel(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? String(localized: "Empty")
      : String(localized: "Configured")
  }

  private static func yamlRisks(options: SubscriptionProviderOptions) -> [ProviderOptionsRisk] {
    risks(in: options.overrideYAML, source: String(localized: "Provider Override YAML"))
      + risks(in: options.runtimeMergeYAML, source: String(localized: "Runtime Merge YAML"))
  }

  private static func risks(in yaml: String, source: String) -> [ProviderOptionsRisk] {
    let trimmed = yaml.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    do {
      guard let root = try Yams.load(yaml: trimmed) as? [String: Any] else {
        return [
          ProviderOptionsRisk(
            source: source,
            keyPath: source,
            key: source,
            severity: .warning,
            message: String(localized: "YAML must be a mapping to be applied safely.")
          ),
        ]
      }
      var risks: [ProviderOptionsRisk] = []
      scan(root, path: [], source: source, risks: &risks)
      return risks
    } catch {
      return [
        ProviderOptionsRisk(
          source: source,
          keyPath: source,
          key: source,
          severity: .danger,
          message: String(format: String(localized: "YAML parse failed: %@"), String(describing: error))
        ),
      ]
    }
  }

  private static func scan(
    _ value: Any,
    path: [String],
    source: String,
    risks: inout [ProviderOptionsRisk]
  ) {
    if let map = value as? [String: Any] {
      for key in map.keys.sorted() {
        let nextPath = path + [key]
        if let risk = risk(for: key, path: nextPath, source: source) {
          risks.append(risk)
        }
        if let nested = map[key] {
          scan(nested, path: nextPath, source: source, risks: &risks)
        }
      }
    } else if let list = value as? [Any] {
      for (index, element) in list.enumerated() {
        scan(element, path: path + ["[\(index)]"], source: source, risks: &risks)
      }
    }
  }

  private static func risk(for key: String, path: [String], source: String) -> ProviderOptionsRisk? {
    let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let dangerKeys: Set = [
      "external-controller",
      "external-controller-cors",
      "secret",
      "allow-lan",
      "mixed-port",
      "port",
      "socks-port",
      "http-port",
      "redir-port",
      "tproxy-port",
      "tun",
      "dns",
      "sniffer",
      "script",
      "listeners",
    ]
    guard dangerKeys.contains(normalizedKey) || normalizedKey.hasSuffix("-port") else { return nil }
    let severity: ProviderOptionsRisk.Severity = ["secret", "external-controller", "listeners", "script"].contains(normalizedKey)
      ? .danger
      : .warning
    let message: String
    switch normalizedKey {
    case "external-controller", "external-controller-cors", "secret":
      message = String(localized: "ClashMax manages controller binding and authentication at runtime.")
    case "allow-lan":
      message = String(localized: "LAN exposure is controlled by ClashMax runtime settings.")
    case "tun":
      message = String(localized: "TUN settings are controlled by ClashMax and the privileged helper.")
    case "dns":
      message = String(localized: "DNS is app-managed in v2 templates and runtime routing modes.")
    case "sniffer":
      message = String(localized: "Sniffing is app-managed. A provider that turns it off leaves connections dialed straight to an IP with no domain, so DOMAIN and GEOSITE rules can never match them.")
    case "script", "listeners":
      message = String(localized: "Runtime script/listener hooks can change traffic handling outside the guarded template.")
    default:
      message = String(localized: "Ports are controlled by ClashMax launch settings.")
    }
    return ProviderOptionsRisk(
      source: source,
      keyPath: path.joined(separator: "."),
      key: key,
      severity: severity,
      message: message
    )
  }
}

enum SubscriptionUpdateFailureKind: String, Codable, CaseIterable, Equatable, Sendable {
  case network
  case httpStatus
  case decoding
  case panelResponse
  case invalidProfile
  case preflight
  case cancelled
  case skipped
  case unknown

  var displayName: String {
    switch self {
    case .network: String(localized: "Network")
    case .httpStatus: String(localized: "HTTP status")
    case .decoding: String(localized: "Decoding")
    case .panelResponse: String(localized: "Panel response")
    case .invalidProfile: String(localized: "Invalid profile")
    case .preflight: String(localized: "Preflight")
    case .cancelled: String(localized: "Cancelled")
    case .skipped: String(localized: "Skipped")
    case .unknown: String(localized: "Unknown")
    }
  }

  static func classify(_ error: Error) -> SubscriptionUpdateFailureKind {
    if let fetchError = error as? SubscriptionFetchError {
      return fetchError.kind
    }
    if error is SubscriptionPreflightValidationError {
      return .preflight
    }
    if error is CancellationError {
      return .cancelled
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      return .network
    }
    if let appError = error as? AppError {
      switch appError {
      case .invalidSubscriptionResponse:
        return .httpStatus
      case let .invalidProfileConfig(message):
        return message.localizedCaseInsensitiveContains("login or error page")
          ? .panelResponse
          : .invalidProfile
      case .configValidationFailed:
        return .preflight
      default:
        return .unknown
      }
    }
    return .unknown
  }
}

enum SubscriptionUpdateResult: String, Codable, Equatable, Sendable {
  case never
  case running
  case succeeded
  case failed
  case skipped

  var displayName: String {
    switch self {
    case .never: String(localized: "Never")
    case .running: String(localized: "Running")
    case .succeeded: String(localized: "Succeeded")
    case .failed: String(localized: "Failed")
    case .skipped: String(localized: "Skipped")
    }
  }
}

enum SubscriptionUpdateTrigger: String, Codable, Equatable, Sendable {
  case importProfile
  case manual
  case automatic
  case sourceEdit
  case providerOptionsEdit
  case sourceAndProviderOptionsEdit

  var displayName: String {
    switch self {
    case .importProfile: String(localized: "Import")
    case .manual: String(localized: "Manual")
    case .automatic: String(localized: "Automatic")
    case .sourceEdit: String(localized: "Source edit")
    case .providerOptionsEdit: String(localized: "Provider options")
    case .sourceAndProviderOptionsEdit: String(localized: "Source and provider options")
    }
  }
}

enum SubscriptionUpdateIntervalSource: String, Codable, Equatable, Sendable {
  case disabled
  case profileOverride
  case remoteProfileUpdateInterval
  case globalDefault

  var displayName: String {
    switch self {
    case .disabled: String(localized: "Disabled")
    case .profileOverride: String(localized: "Profile override")
    case .remoteProfileUpdateInterval: String(localized: "Remote profile-update-interval")
    case .globalDefault: String(localized: "Global default")
    }
  }
}

struct SubscriptionUpdateIntervalResolution: Equatable, Sendable {
  var source: SubscriptionUpdateIntervalSource
  var minutes: Int?
}

struct SubscriptionUpdatePolicy: Codable, Equatable, Sendable {
  static let minimumIntervalMinutes = 30
  static let maximumIntervalMinutes = 7 * 24 * 60

  var automaticUpdatesEnabled: Bool
  var intervalOverrideMinutes: Int?
  var prefersRemoteInterval: Bool

  private enum CodingKeys: String, CodingKey {
    case automaticUpdatesEnabled
    case intervalOverrideMinutes
    case prefersRemoteInterval
  }

  init(
    automaticUpdatesEnabled: Bool = true,
    intervalOverrideMinutes: Int? = nil,
    prefersRemoteInterval: Bool = true
  ) {
    self.automaticUpdatesEnabled = automaticUpdatesEnabled
    self.intervalOverrideMinutes = intervalOverrideMinutes.map(Self.normalizedInterval)
    self.prefersRemoteInterval = prefersRemoteInterval
  }

  static let `default` = SubscriptionUpdatePolicy()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    try self.init(
      automaticUpdatesEnabled: container.decodeDefault(
        Bool.self,
        forKey: .automaticUpdatesEnabled,
        default: defaults.automaticUpdatesEnabled
      ),
      intervalOverrideMinutes: container.decodeIfPresent(Int.self, forKey: .intervalOverrideMinutes),
      prefersRemoteInterval: container.decodeDefault(
        Bool.self,
        forKey: .prefersRemoteInterval,
        default: defaults.prefersRemoteInterval
      )
    )
  }

  func effectiveIntervalMinutes(remoteIntervalMinutes: Int?, globalDefaultMinutes: Int) -> Int? {
    intervalResolution(
      remoteIntervalMinutes: remoteIntervalMinutes,
      globalDefaultMinutes: globalDefaultMinutes
    ).minutes
  }

  func intervalResolution(
    remoteIntervalMinutes: Int?,
    globalDefaultMinutes: Int
  ) -> SubscriptionUpdateIntervalResolution {
    guard automaticUpdatesEnabled else {
      return SubscriptionUpdateIntervalResolution(source: .disabled, minutes: nil)
    }
    if let intervalOverrideMinutes {
      return SubscriptionUpdateIntervalResolution(
        source: .profileOverride,
        minutes: Self.normalizedInterval(intervalOverrideMinutes)
      )
    }
    if prefersRemoteInterval, let remoteIntervalMinutes, remoteIntervalMinutes > 0 {
      return SubscriptionUpdateIntervalResolution(
        source: .remoteProfileUpdateInterval,
        minutes: Self.normalizedInterval(remoteIntervalMinutes)
      )
    }
    return SubscriptionUpdateIntervalResolution(
      source: .globalDefault,
      minutes: Self.normalizedInterval(globalDefaultMinutes)
    )
  }

  static func normalizedInterval(_ minutes: Int) -> Int {
    min(max(minutes, minimumIntervalMinutes), maximumIntervalMinutes)
  }
}

struct SubscriptionUpdateStatus: Codable, Equatable, Sendable {
  var result: SubscriptionUpdateResult
  var lastStartedAt: Date?
  var lastFinishedAt: Date?
  var lastSucceededAt: Date?
  var lastError: String?
  var nextUpdateAt: Date?
  var backoffUntil: Date?
  var consecutiveFailures: Int

  private enum CodingKeys: String, CodingKey {
    case result
    case lastStartedAt
    case lastFinishedAt
    case lastSucceededAt
    case lastError
    case nextUpdateAt
    case backoffUntil
    case consecutiveFailures
  }

  init(
    result: SubscriptionUpdateResult = .never,
    lastStartedAt: Date? = nil,
    lastFinishedAt: Date? = nil,
    lastSucceededAt: Date? = nil,
    lastError: String? = nil,
    nextUpdateAt: Date? = nil,
    backoffUntil: Date? = nil,
    consecutiveFailures: Int = 0
  ) {
    self.result = result
    self.lastStartedAt = lastStartedAt
    self.lastFinishedAt = lastFinishedAt
    self.lastSucceededAt = lastSucceededAt
    self.lastError = lastError?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.nextUpdateAt = nextUpdateAt
    self.backoffUntil = backoffUntil
    self.consecutiveFailures = max(0, consecutiveFailures)
  }

  static let empty = SubscriptionUpdateStatus()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      result: container.decodeDefault(SubscriptionUpdateResult.self, forKey: .result, default: .never),
      lastStartedAt: container.decodeIfPresent(Date.self, forKey: .lastStartedAt),
      lastFinishedAt: container.decodeIfPresent(Date.self, forKey: .lastFinishedAt),
      lastSucceededAt: container.decodeIfPresent(Date.self, forKey: .lastSucceededAt),
      lastError: container.decodeIfPresent(String.self, forKey: .lastError),
      nextUpdateAt: container.decodeIfPresent(Date.self, forKey: .nextUpdateAt),
      backoffUntil: container.decodeIfPresent(Date.self, forKey: .backoffUntil),
      consecutiveFailures: container.decodeDefault(Int.self, forKey: .consecutiveFailures, default: 0)
    )
  }

  func started(at date: Date) -> SubscriptionUpdateStatus {
    SubscriptionUpdateStatus(
      result: .running,
      lastStartedAt: date,
      lastFinishedAt: lastFinishedAt,
      lastSucceededAt: lastSucceededAt,
      lastError: nil,
      nextUpdateAt: nextUpdateAt,
      backoffUntil: backoffUntil,
      consecutiveFailures: consecutiveFailures
    )
  }

  func succeeded(at date: Date, nextUpdateAt: Date?) -> SubscriptionUpdateStatus {
    SubscriptionUpdateStatus(
      result: .succeeded,
      lastStartedAt: lastStartedAt,
      lastFinishedAt: date,
      lastSucceededAt: date,
      lastError: nil,
      nextUpdateAt: nextUpdateAt,
      backoffUntil: nil,
      consecutiveFailures: 0
    )
  }

  func failed(message: String, at date: Date, backoffUntil: Date?, nextUpdateAt: Date?) -> SubscriptionUpdateStatus {
    SubscriptionUpdateStatus(
      result: .failed,
      lastStartedAt: lastStartedAt,
      lastFinishedAt: date,
      lastSucceededAt: lastSucceededAt,
      lastError: message,
      nextUpdateAt: nextUpdateAt,
      backoffUntil: backoffUntil,
      consecutiveFailures: consecutiveFailures + 1
    )
  }

  func scheduled(nextUpdateAt: Date?) -> SubscriptionUpdateStatus {
    SubscriptionUpdateStatus(
      result: result,
      lastStartedAt: lastStartedAt,
      lastFinishedAt: lastFinishedAt,
      lastSucceededAt: lastSucceededAt,
      lastError: lastError,
      nextUpdateAt: nextUpdateAt,
      backoffUntil: backoffUntil,
      consecutiveFailures: consecutiveFailures
    )
  }
}

struct SubscriptionHeaderDiagnostic: Codable, Equatable, Sendable, Identifiable {
  var id: String { name.lowercased() }
  var name: String
  var hasValue: Bool

  init(name: String, hasValue: Bool) {
    self.name = name
    self.hasValue = hasValue
  }
}

struct SubscriptionFetchDiagnostics: Codable, Equatable, Sendable {
  var fetchedAt: Date
  var sanitizedURL: String
  var userAgent: String
  var attemptedStrategies: [SubscriptionFetchStrategy]
  var successfulStrategy: SubscriptionFetchStrategy?
  var endpointName: String?
  var failureStage: String?
  var requestHeaders: [SubscriptionHeaderDiagnostic]
  var responseHeaderNames: [String]
  var httpStatusCode: Int?
  var contentType: String?
  var subscriptionUserInfo: String?
  var rawProfileUpdateInterval: String?
  var parsedProfileUpdateIntervalMinutes: Int?
  var declaredCharset: String?
  var decodedCharset: String?

  init(
    fetchedAt: Date = Date(),
    sanitizedURL: String,
    userAgent: String,
    attemptedStrategies: [SubscriptionFetchStrategy] = [],
    successfulStrategy: SubscriptionFetchStrategy? = nil,
    endpointName: String? = nil,
    failureStage: String? = nil,
    requestHeaders: [SubscriptionHeaderDiagnostic] = [],
    responseHeaderNames: [String] = [],
    httpStatusCode: Int? = nil,
    contentType: String? = nil,
    subscriptionUserInfo: String? = nil,
    rawProfileUpdateInterval: String? = nil,
    parsedProfileUpdateIntervalMinutes: Int? = nil,
    declaredCharset: String? = nil,
    decodedCharset: String? = nil
  ) {
    self.fetchedAt = fetchedAt
    self.sanitizedURL = sanitizedURL
    self.userAgent = userAgent
    self.attemptedStrategies = attemptedStrategies
    self.successfulStrategy = successfulStrategy
    self.endpointName = endpointName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.failureStage = failureStage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.requestHeaders = requestHeaders
    self.responseHeaderNames = responseHeaderNames
    self.httpStatusCode = httpStatusCode
    self.contentType = contentType?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.subscriptionUserInfo = subscriptionUserInfo?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.rawProfileUpdateInterval = rawProfileUpdateInterval?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.parsedProfileUpdateIntervalMinutes = parsedProfileUpdateIntervalMinutes
    self.declaredCharset = declaredCharset?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.decodedCharset = decodedCharset?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }
}

enum SubscriptionPreflightDiagnosticFormatter {
  static let summaryCharacterLimit = 220

  // Actionable summary for a preflight that timed out while Mihomo was still
  // fetching geodata. Kept as plain English (like the raw Mihomo lines this
  // formatter otherwise surfaces) so the type stays a pure, bundle-independent
  // utility; the full diagnostic is preserved separately for the details view.
  static let geodataTimeoutSummary =
    "Mihomo preflight timed out while preparing geodata. Retry after geodata downloads or check network access."

  // Distinctive markers Mihomo prints while downloading geodata (e.g.
  // `Can't find GeoSite.dat, start download`). These are the benign progress
  // lines a geodata-stall timeout leaves behind.
  private static let geodataDownloadMarkers = [
    "can't find mmdb",
    "can't find geosite",
    "can't find geoip",
    "start download",
  ]

  // logrus levels (logfmt `level=...`) that indicate the real failure cause.
  // Bundled Mihomo emits e.g. `time="..." level=error msg="proxy 0: ..."`.
  private static let failureLevels = ["panic", "fatal", "error"]
  // Legacy bracketed console prefixes (e.g. `FATA[0000] ...`) some cores emit.
  private static let legacyFailurePrefixes = ["panic", "fatal", "fata", "error", "erro"]

  /// Produces a short, single-line summary that points at the actual failure.
  ///
  /// Mihomo `-t` prints info/warn lines first, the real cause as a
  /// `level=error`/`level=fatal` line, then a generic
  /// `configuration file ... test failed` trailer last. Naively taking the last
  /// line surfaces the trailer (or a benign info line) and hides the cause, so
  /// we prefer the last failure-level line and extract its `msg=` value.
  static func summary(fromFullMessage fullMessage: String) -> String? {
    let trimmed = fullMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lines = trimmed.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if let synthesized = synthesizedSummary(from: lines) {
      return synthesized
    }
    guard let chosen = chooseSummaryLine(from: lines) else {
      return clampedSingleLine(trimmed)
    }
    return clampedSingleLine(displayText(for: chosen))
  }

  /// Picks the most informative line: the last failure-level logfmt line, else
  /// the last legacy bracketed failure line, else the last line that isn't the
  /// generic `configuration file ... test failed` trailer.
  private static func chooseSummaryLine(from lines: [String]) -> String? {
    guard !lines.isEmpty else { return nil }
    if let failureLine = lines.last(where: isLogfmtFailureLine) {
      return failureLine
    }
    if let legacyLine = lines.last(where: hasLegacyFailurePrefix) {
      return legacyLine
    }
    return lines.last(where: { !isGenericTrailer($0) }) ?? lines[lines.count - 1]
  }

  /// When a preflight *times out* with no failure-level line and clear evidence
  /// that Mihomo was downloading geodata, the trailing lines are benign progress
  /// markers ("Can't find GeoSite.dat, start download"). Surfacing one of those
  /// as the cause is misleading, so return an actionable hint instead. A genuine
  /// `level=error`/`fatal` line is checked first and always wins, so this never
  /// masks a real configuration failure.
  private static func synthesizedSummary(from lines: [String]) -> String? {
    guard !lines.contains(where: isLogfmtFailureLine),
          !lines.contains(where: hasLegacyFailurePrefix),
          indicatesTimeout(lines),
          hasGeodataDownloadMarkers(lines)
    else {
      return nil
    }
    return geodataTimeoutSummary
  }

  private static func indicatesTimeout(_ lines: [String]) -> Bool {
    lines.contains { line in
      let lowered = line.lowercased()
      return lowered.contains("timed out") || lowered.contains("timeout")
    }
  }

  private static func hasGeodataDownloadMarkers(_ lines: [String]) -> Bool {
    lines.contains { line in
      let lowered = line.lowercased()
      return geodataDownloadMarkers.contains { lowered.contains($0) }
    }
  }

  /// Renders a chosen line for the summary: a logfmt line collapses to its `msg=`
  /// value; other lines are shown verbatim.
  private static func displayText(for line: String) -> String {
    if logfmtLevel(from: line) != nil, let message = logfmtMessageValue(from: line) {
      return message
    }
    return line
  }

  static func fullDiagnostic(fromFullMessage fullMessage: String) -> String? {
    let trimmed = fullMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Returns the lowercased value of the logfmt `level=` field, if the line has
  /// one at a field boundary (start of line or after whitespace).
  private static func logfmtLevel(from line: String) -> String? {
    guard let range = line.range(of: "level=") else { return nil }
    if range.lowerBound != line.startIndex {
      let preceding = line[line.index(before: range.lowerBound)]
      guard preceding.isWhitespace else { return nil }
    }
    let value = line[range.upperBound...].prefix { !$0.isWhitespace }
    return value.isEmpty ? nil : value.lowercased()
  }

  private static func isLogfmtFailureLine(_ line: String) -> Bool {
    guard let level = logfmtLevel(from: line) else { return false }
    return failureLevels.contains(level)
  }

  /// Extracts the `msg=` value from a logfmt line, unescaping a quoted value.
  private static func logfmtMessageValue(from line: String) -> String? {
    guard let range = line.range(of: "msg=") else { return nil }
    let remainder = line[range.upperBound...]
    guard let first = remainder.first else { return nil }
    if first == "\"" {
      var result = ""
      var index = remainder.index(after: remainder.startIndex)
      var isEscaped = false
      while index < remainder.endIndex {
        let character = remainder[index]
        if isEscaped {
          result.append(character)
          isEscaped = false
        } else if character == "\\" {
          isEscaped = true
        } else if character == "\"" {
          break
        } else {
          result.append(character)
        }
        index = remainder.index(after: index)
      }
      return result.isEmpty ? nil : result
    }
    let unquoted = remainder.prefix { !$0.isWhitespace }
    return unquoted.isEmpty ? nil : String(unquoted)
  }

  private static func hasLegacyFailurePrefix(_ line: String) -> Bool {
    let lowered = line.lowercased()
    return legacyFailurePrefixes.contains { lowered.hasPrefix($0) }
  }

  private static func isGenericTrailer(_ line: String) -> Bool {
    let lowered = line.lowercased()
    return lowered.hasPrefix("configuration file") && lowered.contains("test failed")
  }

  private static func clampedSingleLine(_ raw: String) -> String {
    let collapsed = raw
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard collapsed.count > summaryCharacterLimit else { return collapsed }
    let cutoff = max(0, summaryCharacterLimit - 3)
    return "\(collapsed.prefix(cutoff))..."
  }
}

enum SubscriptionPreflightResult: String, Codable, Equatable, Sendable {
  case skipped
  case succeeded
  case failed

  var displayName: String {
    switch self {
    case .skipped: String(localized: "Skipped")
    case .succeeded: String(localized: "Runtime validated")
    case .failed: String(localized: "Failed")
    }
  }
}

enum SubscriptionPreflightDiagnosticMessage: String, Codable, Equatable, Sendable {
  case notRequired
  case mihomoAccepted

  var localizedMessage: String {
    switch self {
    case .notRequired:
      return String(localized: "No runtime preflight required for this profile.")
    case .mihomoAccepted:
      return String(localized: "Runtime config accepted by Mihomo preflight.")
    }
  }
}

struct SubscriptionPreflightDiagnostics: Codable, Equatable, Sendable {
  var checkedAt: Date
  var result: SubscriptionPreflightResult
  var message: String?
  var fullMessage: String?
  var messageKind: SubscriptionPreflightDiagnosticMessage?

  private enum CodingKeys: String, CodingKey {
    case checkedAt
    case result
    case message
    case fullMessage
    case messageKind
  }

  init(
    checkedAt: Date = Date(),
    result: SubscriptionPreflightResult,
    message: String? = nil,
    fullMessage: String? = nil,
    messageKind: SubscriptionPreflightDiagnosticMessage? = nil
  ) {
    self.checkedAt = checkedAt
    self.result = result
    self.message = message?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.fullMessage = fullMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.messageKind = messageKind
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      checkedAt: container.decodeIfPresent(Date.self, forKey: .checkedAt) ?? Date(),
      result: container.decode(SubscriptionPreflightResult.self, forKey: .result),
      message: container.decodeIfPresent(String.self, forKey: .message),
      fullMessage: container.decodeIfPresent(String.self, forKey: .fullMessage),
      messageKind: container.decodeIfPresent(SubscriptionPreflightDiagnosticMessage.self, forKey: .messageKind)
    )
  }

  var localizedMessage: String? {
    if let messageKind {
      return messageKind.localizedMessage
    }
    guard let message else { return nil }
    switch message {
    case "No runtime preflight required for this profile.":
      return SubscriptionPreflightDiagnosticMessage.notRequired.localizedMessage
    case "Runtime config accepted by Mihomo preflight.":
      return SubscriptionPreflightDiagnosticMessage.mihomoAccepted.localizedMessage
    default:
      return message
    }
  }
}

struct SubscriptionUpdateHistoryEntry: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var date: Date
  var trigger: SubscriptionUpdateTrigger
  var result: SubscriptionUpdateResult
  var failureKind: SubscriptionUpdateFailureKind?
  var message: String?
  var fetchStrategy: SubscriptionFetchStrategy?
  var httpStatusCode: Int?

  init(
    id: UUID = UUID(),
    date: Date = Date(),
    trigger: SubscriptionUpdateTrigger,
    result: SubscriptionUpdateResult,
    failureKind: SubscriptionUpdateFailureKind? = nil,
    message: String? = nil,
    fetchStrategy: SubscriptionFetchStrategy? = nil,
    httpStatusCode: Int? = nil
  ) {
    self.id = id
    self.date = date
    self.trigger = trigger
    self.result = result
    self.failureKind = failureKind
    self.message = message?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.fetchStrategy = fetchStrategy
    self.httpStatusCode = httpStatusCode
  }
}

struct SubscriptionDiagnostics: Codable, Equatable, Sendable {
  static let historyLimit = 10

  var latestFetch: SubscriptionFetchDiagnostics?
  var latestPreflight: SubscriptionPreflightDiagnostics?
  var updateHistory: [SubscriptionUpdateHistoryEntry]
  /// The newest import/update audit (roadmap C1). Only the latest is kept, already bounded and
  /// redacted by `SubscriptionAuditBuilder`.
  var latestAudit: SubscriptionAuditReport?

  private enum CodingKeys: String, CodingKey {
    case latestFetch
    case latestPreflight
    case updateHistory
    case latestAudit
  }

  init(
    latestFetch: SubscriptionFetchDiagnostics? = nil,
    latestPreflight: SubscriptionPreflightDiagnostics? = nil,
    updateHistory: [SubscriptionUpdateHistoryEntry] = [],
    latestAudit: SubscriptionAuditReport? = nil
  ) {
    self.latestFetch = latestFetch
    self.latestPreflight = latestPreflight
    self.updateHistory = Array(updateHistory.prefix(Self.historyLimit))
    self.latestAudit = latestAudit
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      latestFetch: container.decodeIfPresent(SubscriptionFetchDiagnostics.self, forKey: .latestFetch),
      latestPreflight: container.decodeIfPresent(SubscriptionPreflightDiagnostics.self, forKey: .latestPreflight),
      updateHistory: container.decodeDefault(
        [SubscriptionUpdateHistoryEntry].self,
        forKey: .updateHistory,
        default: []
      ),
      // A report written by a newer build that this one cannot read is dropped, not fatal.
      latestAudit: try? container.decodeIfPresent(SubscriptionAuditReport.self, forKey: .latestAudit)
    )
  }

  static let empty = SubscriptionDiagnostics()

  mutating func recordFetch(_ diagnostics: SubscriptionFetchDiagnostics) {
    latestFetch = diagnostics
  }

  mutating func recordPreflight(_ diagnostics: SubscriptionPreflightDiagnostics) {
    latestPreflight = diagnostics
  }

  mutating func appendHistory(_ entry: SubscriptionUpdateHistoryEntry) {
    updateHistory.insert(entry, at: 0)
    if updateHistory.count > Self.historyLimit {
      updateHistory = Array(updateHistory.prefix(Self.historyLimit))
    }
  }
}

struct Profile: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var nameIsUserCustomized: Bool
  var source: ProfileSource
  var originalConfigPath: String
  var upstreamEndpointID: UUID?
  var subscriptionMetadata: SubscriptionMetadata?
  var subscriptionProviderOptions: SubscriptionProviderOptions
  var subscriptionUpdatePolicy: SubscriptionUpdatePolicy
  var subscriptionUpdateStatus: SubscriptionUpdateStatus
  var subscriptionDiagnostics: SubscriptionDiagnostics
  var createdAt: Date
  var updatedAt: Date

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case nameIsUserCustomized
    case source
    case originalConfigPath
    case upstreamEndpointID
    case subscriptionMetadata
    case subscriptionProviderOptions
    case subscriptionUpdatePolicy
    case subscriptionUpdateStatus
    case subscriptionDiagnostics
    case createdAt
    case updatedAt
  }

  init(
    id: UUID = UUID(),
    name: String,
    nameIsUserCustomized: Bool = true,
    source: ProfileSource,
    originalConfigPath: String,
    upstreamEndpointID: UUID? = nil,
    subscriptionMetadata: SubscriptionMetadata? = nil,
    subscriptionProviderOptions: SubscriptionProviderOptions = .default,
    subscriptionUpdatePolicy: SubscriptionUpdatePolicy = .default,
    subscriptionUpdateStatus: SubscriptionUpdateStatus = .empty,
    subscriptionDiagnostics: SubscriptionDiagnostics = .empty,
    createdAt: Date = Date(),
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.nameIsUserCustomized = nameIsUserCustomized
    self.source = source
    self.originalConfigPath = originalConfigPath
    self.upstreamEndpointID = upstreamEndpointID
    self.subscriptionMetadata = subscriptionMetadata
    self.subscriptionProviderOptions = subscriptionProviderOptions
    self.subscriptionUpdatePolicy = subscriptionUpdatePolicy
    self.subscriptionUpdateStatus = subscriptionUpdateStatus
    self.subscriptionDiagnostics = subscriptionDiagnostics
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    source = try container.decode(ProfileSource.self, forKey: .source)
    originalConfigPath = try container.decode(String.self, forKey: .originalConfigPath)
    upstreamEndpointID = try container.decodeIfPresent(UUID.self, forKey: .upstreamEndpointID)
    subscriptionMetadata = try container.decodeIfPresent(SubscriptionMetadata.self, forKey: .subscriptionMetadata)
    subscriptionProviderOptions = container.decodeDefault(
      SubscriptionProviderOptions.self,
      forKey: .subscriptionProviderOptions,
      default: .default
    )
    subscriptionUpdatePolicy = container.decodeDefault(
      SubscriptionUpdatePolicy.self,
      forKey: .subscriptionUpdatePolicy,
      default: .default
    )
    subscriptionUpdateStatus = container.decodeDefault(
      SubscriptionUpdateStatus.self,
      forKey: .subscriptionUpdateStatus,
      default: .empty
    )
    subscriptionDiagnostics = container.decodeDefault(
      SubscriptionDiagnostics.self,
      forKey: .subscriptionDiagnostics,
      default: .empty
    )
    createdAt = try container.decode(Date.self, forKey: .createdAt)
    updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    nameIsUserCustomized = try container.decodeIfPresent(Bool.self, forKey: .nameIsUserCustomized) ?? !source.isSubscription
  }
}

extension Profile {
  var isSubscription: Bool {
    source.isSubscription
  }
}

extension ProfileSource {
  var isSubscription: Bool {
    if case .subscription = self { return true }
    return false
  }
}

enum OutboundProxyEndpointReferenceKind: String, Codable, Equatable, Sendable {
  case manualProfile
  case upstream

  var displayName: String {
    switch self {
    case .manualProfile:
      return String(localized: "Manual Profile")
    case .upstream:
      return String(localized: "Upstream")
    }
  }
}

struct OutboundProxyEndpointReference: Equatable, Sendable {
  var profileID: Profile.ID
  var profileName: String
  var kind: OutboundProxyEndpointReferenceKind
}

enum RunMode: String, Codable, CaseIterable, Identifiable, Sendable {
  case rule
  case global
  case direct

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .rule: String(localized: "Rule")
    case .global: String(localized: "Global")
    case .direct: String(localized: "Direct")
    }
  }
}

enum AppTheme: String, Codable, CaseIterable, Identifiable, Sendable {
  case system
  case light
  case dark

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .system: String(localized: "System")
    case .light: String(localized: "Light")
    case .dark: String(localized: "Dark")
    }
  }
}

enum ProxyRoutingMode: String, Codable, CaseIterable, Identifiable, Sendable {
  case systemProxy
  case tun
  case neProxy = "networkExtensionExperimental"

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .systemProxy: String(localized: "System Proxy")
    case .tun: String(localized: "TUN")
    case .neProxy: String(localized: "NE Proxy")
    }
  }

  var symbolName: String {
    switch self {
    case .systemProxy: "network.badge.shield.half.filled"
    case .tun: "point.topleft.down.curvedto.point.bottomright.up"
    case .neProxy: "network"
    }
  }
}

enum DelayTestMode: String, Codable, CaseIterable, Identifiable, Sendable {
  case mihomoURL
  case nativePing

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .mihomoURL: String(localized: "Mihomo URL Delay")
    case .nativePing: String(localized: "Native Ping")
    }
  }

  var description: String {
    switch self {
    case .mihomoURL:
      return String(localized: "Measure through Mihomo's proxy delay API.")
    case .nativePing:
      return String(localized: "Ping the node server host directly from macOS.")
    }
  }
}

struct DelayTestSettings: Codable, Equatable, Sendable {
  static let defaultTimeoutMilliseconds = 5_000

  var mode: DelayTestMode
  var unifiedDelay: Bool
  var timeoutMilliseconds: Int

  private enum CodingKeys: String, CodingKey {
    case mode
    case unifiedDelay
    case timeoutMilliseconds
  }

  init(
    mode: DelayTestMode = .mihomoURL,
    unifiedDelay: Bool = false,
    timeoutMilliseconds: Int = Self.defaultTimeoutMilliseconds
  ) {
    self.mode = mode
    self.unifiedDelay = unifiedDelay
    self.timeoutMilliseconds = timeoutMilliseconds
  }

  static let `default` = DelayTestSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    mode = container.decodeDefault(DelayTestMode.self, forKey: .mode, default: defaults.mode)
    unifiedDelay = container.decodeDefault(Bool.self, forKey: .unifiedDelay, default: defaults.unifiedDelay)
    timeoutMilliseconds = container.decodeDefault(
      Int.self,
      forKey: .timeoutMilliseconds,
      default: defaults.timeoutMilliseconds
    )
  }

  var normalizedTimeoutMilliseconds: Int {
    min(max(timeoutMilliseconds, 1_000), 30_000)
  }

  /// How many times ClashMax itself repeats a delay probe before reporting a figure.
  ///
  /// `unifiedDelay` asks for a measurement with the handshake excluded, but *who* provides the
  /// second sample depends on the mode:
  /// - `.mihomoURL` probes run inside the core, and `unified-delay` is generated into the runtime
  ///   config (`ConfigNormalizer`) so the core issues the second request and times that one.
  ///   ClashMax repeating the call would stack a second core-side pair on top of the first, and
  ///   it is what used to make a batch measure differently either side of the whole-group
  ///   promotion floor: the per-node path sampled twice, the single-call group path once.
  /// - `.nativePing` never reaches the core, so `unified-delay` in the config does nothing and the
  ///   second sample has to come from here.
  ///
  /// A single attempt also means a failing `.mihomoURL` node costs one timeout window instead of
  /// two, which is the same jank issues #10/#11 were about.
  var clientSideProbeAttempts: Int {
    unifiedDelay && mode == .nativePing ? 2 : 1
  }
}

enum ProxyNodeSort: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  /// Preserves the order declared by the active profile's `proxy-groups` and the
  /// member order inside each group, instead of imposing an alphabetical order.
  case profile
  case name
  case delay
  case type

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .profile:
      return String(localized: "Profile")
    case .name:
      return String(localized: "Name")
    case .delay:
      return String(localized: "Delay")
    case .type:
      return String(localized: "Type")
    }
  }
}

enum ProxyPageViewMode: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  case groupDetail
  case allGroups

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .groupDetail:
      return String(localized: "Split")
    case .allGroups:
      return String(localized: "All Groups")
    }
  }
}

enum ProxyNodePresentation: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  case grid
  case list

  var id: String { rawValue }

  var systemImage: String {
    switch self {
    case .grid:
      return "square.grid.2x2"
    case .list:
      return "list.bullet"
    }
  }
}

struct ProxyPageSettings: Codable, Equatable, Sendable {
  var viewMode: ProxyPageViewMode
  var sortOrder: ProxyNodeSort
  var nodePresentation: ProxyNodePresentation
  var showsNodeDetails: Bool
  var closesOldConnectionsAfterSwitch: Bool
  var customDelayTestURLsByGroupName: [String: String]

  private enum CodingKeys: String, CodingKey {
    case viewMode
    case sortOrder
    case nodePresentation
    case showsNodeDetails
    case closesOldConnectionsAfterSwitch
    case customDelayTestURLsByGroupName
  }

  init(
    viewMode: ProxyPageViewMode = .groupDetail,
    sortOrder: ProxyNodeSort = .profile,
    nodePresentation: ProxyNodePresentation = .grid,
    showsNodeDetails: Bool = true,
    closesOldConnectionsAfterSwitch: Bool = false,
    customDelayTestURLsByGroupName: [String: String] = [:]
  ) {
    self.viewMode = viewMode
    self.sortOrder = sortOrder
    self.nodePresentation = nodePresentation
    self.showsNodeDetails = showsNodeDetails
    self.closesOldConnectionsAfterSwitch = closesOldConnectionsAfterSwitch
    self.customDelayTestURLsByGroupName = Self.normalizedCustomDelayTestURLs(customDelayTestURLsByGroupName)
  }

  static let `default` = ProxyPageSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    viewMode = container.decodeDefault(ProxyPageViewMode.self, forKey: .viewMode, default: defaults.viewMode)
    sortOrder = container.decodeDefault(ProxyNodeSort.self, forKey: .sortOrder, default: defaults.sortOrder)
    nodePresentation = container.decodeDefault(
      ProxyNodePresentation.self,
      forKey: .nodePresentation,
      default: defaults.nodePresentation
    )
    showsNodeDetails = container.decodeDefault(Bool.self, forKey: .showsNodeDetails, default: defaults.showsNodeDetails)
    closesOldConnectionsAfterSwitch = container.decodeDefault(
      Bool.self,
      forKey: .closesOldConnectionsAfterSwitch,
      default: defaults.closesOldConnectionsAfterSwitch
    )
    customDelayTestURLsByGroupName = Self.normalizedCustomDelayTestURLs(
      container.decodeDefault(
        [String: String].self,
        forKey: .customDelayTestURLsByGroupName,
        default: defaults.customDelayTestURLsByGroupName
      )
    )
  }

  func customDelayTestURLText(forGroupName groupName: String) -> String {
    customDelayTestURLsByGroupName[Self.normalizedGroupName(groupName)] ?? ""
  }

  func customDelayTestURL(forGroupName groupName: String) -> URL? {
    let value = customDelayTestURLText(forGroupName: groupName)
    guard !value.isEmpty,
          let url = URL(string: value),
          let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme)
    else { return nil }
    return url
  }

  func hasInvalidCustomDelayTestURL(forGroupName groupName: String) -> Bool {
    let value = customDelayTestURLText(forGroupName: groupName)
    return !value.isEmpty && customDelayTestURL(forGroupName: groupName) == nil
  }

  mutating func setCustomDelayTestURLText(_ value: String, forGroupName groupName: String) {
    let key = Self.normalizedGroupName(groupName)
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if key.isEmpty || trimmed.isEmpty {
      customDelayTestURLsByGroupName.removeValue(forKey: key)
    } else {
      customDelayTestURLsByGroupName[key] = trimmed
    }
  }

  private static func normalizedCustomDelayTestURLs(_ values: [String: String]) -> [String: String] {
    values.reduce(into: [String: String]()) { result, element in
      let key = normalizedGroupName(element.key)
      let value = element.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty, !value.isEmpty else { return }
      result[key] = value
    }
  }

  private static func normalizedGroupName(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct ProxyNodeKey: Identifiable, Hashable, Codable, Sendable {
  var profileID: String?
  var groupName: String
  var nodeName: String
  var providerName: String?
  var testURL: String

  init(
    profileID: UUID?,
    groupName: String,
    nodeName: String,
    providerName: String? = nil,
    testURL: URL = AppConstants.defaultDelayTestURL
  ) {
    self.profileID = profileID?.uuidString
    self.groupName = groupName
    self.nodeName = nodeName
    self.providerName = providerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.testURL = testURL.absoluteString
  }

  var id: String {
    [
      profileID,
      groupName,
      providerName,
      nodeName,
      testURL,
    ]
    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
    .joined(separator: "::")
  }
}

enum ProxyDelayState: Codable, Equatable, Sendable {
  case unknown
  case testing
  case measured(Int)
  case timeout
  case error(String)

  var measuredDelay: Int? {
    if case let .measured(delay) = self {
      return delay
    }
    return nil
  }
}

enum ProxyDelayFailureKind: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  case timeout
  case missingEndpoint
  case controllerUnavailable
  case cancelled
  case other

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .timeout:
      return String(localized: "Timeout")
    case .missingEndpoint:
      return String(localized: "Missing endpoint")
    case .controllerUnavailable:
      return String(localized: "Controller unavailable")
    case .cancelled:
      return String(localized: "Cancelled")
    case .other:
      return String(localized: "Error")
    }
  }

  var systemImage: String {
    switch self {
    case .timeout:
      return "clock.badge.exclamationmark"
    case .missingEndpoint:
      return "network.slash"
    case .controllerUnavailable:
      return "server.rack"
    case .cancelled:
      return "xmark.circle"
    case .other:
      return "exclamationmark.triangle"
    }
  }
}

struct ProxyDelayBatchFailure: Identifiable, Equatable, Sendable {
  var nodeKey: ProxyNodeKey
  var groupName: String
  var nodeName: String
  var providerName: String?
  var kind: ProxyDelayFailureKind
  var message: String

  var id: String {
    "\(nodeKey.id)::\(kind.rawValue)"
  }

  var displayName: String {
    if let providerName, !providerName.isEmpty {
      return "\(groupName) / \(providerName) / \(nodeName)"
    }
    return "\(groupName) / \(nodeName)"
  }
}

enum ProxyDelayBatchStatus: Equatable, Sendable {
  case running
  case completed
  case partiallyCompleted
  case failed
  case cancelled

  /// Stable, non-localized label used in copyable diagnostics and bug reports.
  var diagnosticLabel: String {
    switch self {
    case .running:
      return "Running"
    case .completed:
      return "Completed"
    case .partiallyCompleted:
      return "Partially completed"
    case .failed:
      return "Failed"
    case .cancelled:
      return "Cancelled"
    }
  }
}

struct ProxyDelayBatchProgress: Equatable, Sendable {
  var id: UUID
  var startedAt: Date
  var finishedAt: Date?
  var total: Int
  var succeeded: Int
  var timedOut: Int
  var failed: Int
  var cancelled: Int
  var failures: [ProxyDelayBatchFailure]

  init(
    id: UUID = UUID(),
    startedAt: Date = Date(),
    finishedAt: Date? = nil,
    total: Int,
    succeeded: Int = 0,
    timedOut: Int = 0,
    failed: Int = 0,
    cancelled: Int = 0,
    failures: [ProxyDelayBatchFailure] = []
  ) {
    self.id = id
    self.startedAt = startedAt
    self.finishedAt = finishedAt
    self.total = total
    self.succeeded = succeeded
    self.timedOut = timedOut
    self.failed = failed
    self.cancelled = cancelled
    self.failures = failures
  }

  var isRunning: Bool {
    finishedAt == nil
  }

  var completed: Int {
    min(total, succeeded + timedOut + failed + cancelled)
  }

  /// Nodes that produced an actual delay result (success, timeout, or error). Cancelled/untested
  /// nodes are deliberately excluded so the "tested" metric never claims more than was measured
  /// (issue #18).
  var testedCount: Int {
    succeeded + timedOut + failed
  }

  /// Nodes that never produced a result — typically because the batch was cancelled before
  /// reaching them.
  var untestedCount: Int {
    max(0, total - testedCount)
  }

  var failureCount: Int {
    timedOut + failed
  }

  var progressFraction: Double {
    guard total > 0 else { return 0 }
    return min(1, Double(completed) / Double(total))
  }

  /// Derived, conflict-free state for the batch strip. Cancellation only "wins" when nodes were
  /// genuinely left untested; once every node has a result the real completed/partial/failed
  /// outcome is reported instead of a "cancelled" label that contradicts a full tested count.
  var status: ProxyDelayBatchStatus {
    if isRunning {
      return .running
    }
    if cancelled > 0, untestedCount > 0 {
      return .cancelled
    }
    if failureCount == 0 {
      return .completed
    }
    if succeeded == 0 {
      return .failed
    }
    return .partiallyCompleted
  }

  var wasCancelled: Bool {
    status == .cancelled
  }

  var hasFailures: Bool {
    !failures.isEmpty || cancelled > 0
  }

  /// Copyable, non-localized summary for bug reports: status, counts, timestamps, and every
  /// failure's group/provider/node/kind/message.
  var diagnosticText: String {
    let formatter = ISO8601DateFormatter()
    var lines: [String] = []
    lines.append("ClashMax batch delay diagnostics")
    lines.append("Status: \(status.diagnosticLabel)")
    lines.append("Started: \(formatter.string(from: startedAt))")
    if let finishedAt {
      lines.append("Finished: \(formatter.string(from: finishedAt))")
    }
    lines.append("Total: \(total)")
    lines.append("Tested: \(testedCount)")
    lines.append("Succeeded: \(succeeded)")
    lines.append("Timeouts: \(timedOut)")
    lines.append("Failed: \(failed)")
    lines.append("Cancelled/untested: \(cancelled)")
    if !failures.isEmpty {
      lines.append("Failures:")
      for failure in failures {
        lines.append("  - [\(failure.kind.rawValue)] \(failure.displayName): \(failure.message)")
      }
    }
    return lines.joined(separator: "\n")
  }

  static func started(total: Int, at date: Date = Date()) -> ProxyDelayBatchProgress {
    ProxyDelayBatchProgress(startedAt: date, total: total)
  }

  mutating func recordSuccess() {
    succeeded += 1
  }

  mutating func recordFailure(_ failure: ProxyDelayBatchFailure) {
    switch failure.kind {
    case .timeout:
      timedOut += 1
    case .cancelled:
      cancelled += 1
    case .missingEndpoint, .controllerUnavailable, .other:
      failed += 1
    }
    failures.append(failure)
  }

  mutating func finish(at date: Date = Date()) {
    finishedAt = date
  }
}

struct ExternalControllerCORSSettings: Codable, Equatable, Sendable {
  static let fixedLocalOrigins = [
    "tauri://localhost",
    "http://tauri.localhost",
    "http://localhost:3000",
  ]
  static let legacyDefaultPanelOrigins = [
    "https://yacd.metacubex.one",
    "https://metacubex.github.io",
    "https://board.zash.run.place",
  ]
  static let defaultPanelOrigins: [String] = []

  var enabled: Bool
  var allowPrivateNetwork: Bool
  var allowedOrigins: [String]

  private enum CodingKeys: String, CodingKey {
    case enabled
    case allowPrivateNetwork
    case allowedOrigins
  }

  init(
    enabled: Bool = true,
    allowPrivateNetwork: Bool = true,
    allowedOrigins: [String] = Self.defaultPanelOrigins
  ) {
    self.enabled = enabled
    self.allowPrivateNetwork = allowPrivateNetwork
    self.allowedOrigins = Self.normalizedOrigins(allowedOrigins)
  }

  static let `default` = ExternalControllerCORSSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      enabled: container.decodeDefault(Bool.self, forKey: .enabled, default: defaults.enabled),
      allowPrivateNetwork: container.decodeDefault(
        Bool.self,
        forKey: .allowPrivateNetwork,
        default: defaults.allowPrivateNetwork
      ),
      allowedOrigins: container.decodeDefault([String].self, forKey: .allowedOrigins, default: defaults.allowedOrigins)
    )
  }

  var effectiveAllowedOrigins: [String] {
    Self.normalizedOrigins(Self.fixedLocalOrigins + allowedOrigins)
  }

  var validationError: String? {
    if let invalid = allowedOrigins.first(where: { !Self.isValidOrigin($0) }) {
      return Self.invalidOriginMessage(invalid)
    }
    return nil
  }

  static func invalidOriginMessage(_ origin: String) -> String {
    String(format: String(localized: "Invalid origin: %@"), origin)
  }

  static func normalizedOrigins(_ origins: [String]) -> [String] {
    var seen = Set<String>()
    return origins.compactMap { origin in
      let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      let key = trimmed.lowercased()
      guard !seen.contains(key) else { return nil }
      seen.insert(key)
      return trimmed
    }
  }

  static func isValidOrigin(_ origin: String) -> Bool {
    let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.contains(where: \.isWhitespace),
          let components = URLComponents(string: trimmed),
          let scheme = components.scheme?.lowercased()
    else { return false }

    guard ["http", "https", "tauri"].contains(scheme),
          components.host != nil,
          components.path.isEmpty || components.path == "/",
          components.query == nil,
          components.fragment == nil
    else { return false }

    return true
  }

  static func origin(forDashboardURL url: URL) -> String? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          ["http", "https", "tauri"].contains(scheme),
          let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawHost.isEmpty
    else { return nil }

    let host = rawHost
      .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      .lowercased()
    let originHost = host.contains(":") ? "[\(host)]" : host
    var origin = "\(scheme)://\(originHost)"
    if let port = components.port {
      origin += ":\(port)"
    }
    return isValidOrigin(origin) ? origin : nil
  }

  static func removingLegacyDefaultPanelOrigins(_ settings: ExternalControllerCORSSettings) -> ExternalControllerCORSSettings {
    let legacyOrigins = Set(legacyDefaultPanelOrigins.map { $0.lowercased() })
    var migrated = settings
    migrated.allowedOrigins = normalizedOrigins(settings.allowedOrigins).filter { origin in
      !legacyOrigins.contains(origin.lowercased())
    }
    return migrated
  }
}

struct ExternalControllerSettings: Codable, Equatable, Sendable {
  static let defaultHost = "127.0.0.1"
  static let defaultPort = 9097
  static let portRange = 1024...65535

  var enabled: Bool
  var host: String
  var port: Int
  var secret: String
  var cors: ExternalControllerCORSSettings

  private enum CodingKeys: String, CodingKey {
    case enabled
    case host
    case port
    case secret
    case cors
  }

  init(
    enabled: Bool = true,
    host: String = Self.defaultHost,
    port: Int = Self.defaultPort,
    secret: String = Self.generateSecret(),
    cors: ExternalControllerCORSSettings = .default
  ) {
    self.enabled = enabled
    self.host = host
    self.port = port
    self.secret = secret
    self.cors = cors
  }

  static let `default` = ExternalControllerSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      enabled: container.decodeDefault(Bool.self, forKey: .enabled, default: defaults.enabled),
      host: container.decodeDefault(String.self, forKey: .host, default: defaults.host),
      port: container.decodeDefault(Int.self, forKey: .port, default: defaults.port),
      secret: container.decodeDefault(String.self, forKey: .secret, default: defaults.secret),
      cors: container.decodeDefault(ExternalControllerCORSSettings.self, forKey: .cors, default: defaults.cors)
    )
  }

  var address: String {
    "\(normalizedHost):\(normalizedPort)"
  }

  var normalizedHost: String {
    Self.normalizedRuntimeHost(host)
  }

  var normalizedPort: Int {
    Self.portRange.contains(port) ? port : Self.defaultPort
  }

  var normalizedSecret: String {
    let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? Self.generateSecret() : trimmed
  }

  var runtimeCORS: ExternalControllerCORSSettings {
    var runtime = cors
    runtime.enabled = enabled && cors.enabled
    runtime.allowedOrigins = ExternalControllerCORSSettings.normalizedOrigins(runtime.allowedOrigins)
    return runtime
  }

  var validationError: String? {
    guard Self.isAllowedControllerHost(host) else {
      return String(localized: "Controller host must stay on 127.0.0.1.")
    }
    guard Self.portRange.contains(port) else {
      return String(
        format: String(localized: "Controller port must be between %lld and %lld."),
        Int64(Self.portRange.lowerBound),
        Int64(Self.portRange.upperBound)
      )
    }
    guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return String(localized: "API secret cannot be empty.")
    }
    return cors.validationError
  }

  static func isAllowedControllerHost(_ host: String) -> Bool {
    let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == defaultHost
  }

  static func normalizedRuntimeHost(_ host: String) -> String {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    return isAllowedControllerHost(trimmed) ? trimmed : defaultHost
  }

  static func generateSecret() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "")
  }
}

struct ManagedRuleOverlayRule: Codable, Equatable, Identifiable, Sendable {
  enum Kind: String, CaseIterable, Codable, Identifiable, Sendable {
    case domain = "DOMAIN"
    case domainSuffix = "DOMAIN-SUFFIX"
    case domainKeyword = "DOMAIN-KEYWORD"
    case ipCIDR = "IP-CIDR"
    case ipCIDR6 = "IP-CIDR6"
    case geoIP = "GEOIP"
    case geoSite = "GEOSITE"
    case ruleSet = "RULE-SET"
    case subRule = "SUB-RULE"
    case srcGeoIP = "SRC-GEOIP"
    case srcIPASN = "SRC-IP-ASN"
    case srcIPCIDR = "SRC-IP-CIDR"
    case srcIPSuffix = "SRC-IP-SUFFIX"
    case dstPort = "DST-PORT"
    case srcPort = "SRC-PORT"
    case inPort = "IN-PORT"
    case processName = "PROCESS-NAME"
    case processPath = "PROCESS-PATH"
    /// What the app picker writes (roadmap B1): `^<bundle path>/`, which also covers the helper
    /// processes an app runs from inside its own bundle. Measured against core v1.19.31.
    case processPathRegex = "PROCESS-PATH-REGEX"
    case match = "MATCH"

    var id: String { rawValue }
    var displayName: String { rawValue }

    var requiresValue: Bool {
      self != .match
    }

    var allowsNoResolve: Bool {
      switch self {
      case .ipCIDR, .ipCIDR6, .geoIP:
        return true
      case .domain, .domainSuffix, .domainKeyword, .geoSite, .ruleSet, .subRule,
           .srcGeoIP, .srcIPASN, .srcIPCIDR, .srcIPSuffix, .dstPort, .srcPort,
           .inPort, .processName, .processPath, .processPathRegex, .match:
        return false
      }
    }

    var valuePlaceholder: String {
      switch self {
      case .ruleSet:
        return String(localized: "Provider name")
      case .subRule:
        return String(localized: "Condition, for example NETWORK,tcp")
      case .srcGeoIP, .geoIP:
        return String(localized: "Country code")
      case .srcIPASN:
        return String(localized: "ASN")
      case .srcIPCIDR, .ipCIDR, .ipCIDR6:
        return String(localized: "CIDR")
      case .srcIPSuffix:
        return String(localized: "IP suffix")
      case .dstPort, .srcPort, .inPort:
        return String(localized: "Port or range")
      case .processName:
        return String(localized: "Process name")
      case .processPath:
        return String(localized: "Process path")
      case .processPathRegex:
        return String(localized: "Process path pattern")
      case .domain, .domainSuffix, .domainKeyword, .geoSite:
        return String(localized: "Rule value")
      case .match:
        return String(localized: "Rule value")
      }
    }

    var policyPlaceholder: String {
      switch self {
      case .subRule:
        return String(localized: "Sub-rule name")
      case .ruleSet:
        return String(localized: "Policy")
      case .domain, .domainSuffix, .domainKeyword, .ipCIDR, .ipCIDR6, .geoIP,
           .geoSite, .srcGeoIP, .srcIPASN, .srcIPCIDR, .srcIPSuffix, .dstPort,
           .srcPort, .inPort, .processName, .processPath, .processPathRegex, .match:
        return String(localized: "Policy")
      }
    }
  }

  var id: UUID
  var kind: Kind
  var value: String
  var policy: String
  var noResolve: Bool

  private enum CodingKeys: String, CodingKey {
    case id
    case kind
    case value
    case policy
    case noResolve
  }

  init(
    id: UUID = UUID(),
    kind: Kind,
    value: String = "",
    policy: String,
    noResolve: Bool = false
  ) {
    self.id = id
    self.kind = kind
    self.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    self.policy = policy.trimmingCharacters(in: .whitespacesAndNewlines)
    self.noResolve = kind.allowsNoResolve && noResolve
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let kind = container.decodeDefault(Kind.self, forKey: .kind, default: .domainSuffix)
    self.init(
      id: container.decodeDefault(UUID.self, forKey: .id, default: UUID()),
      kind: kind,
      value: container.decodeDefault(String.self, forKey: .value, default: ""),
      policy: container.decodeDefault(String.self, forKey: .policy, default: "DIRECT"),
      noResolve: container.decodeDefault(Bool.self, forKey: .noResolve, default: false)
    )
  }

  var runtimeRule: String {
    var components = [kind.rawValue]
    if kind == .subRule {
      components.append("(\(normalizedSubRuleCondition))")
    } else if kind.requiresValue {
      components.append(normalizedValue)
    }
    components.append(normalizedPolicy)
    if kind.allowsNoResolve, noResolve {
      components.append("no-resolve")
    }
    return components.joined(separator: ",")
  }

  var normalizedValue: String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var normalizedPolicy: String {
    policy.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var normalizedSubRuleCondition: String {
    guard kind == .subRule else { return normalizedValue }
    let parts = normalizedValue
      .split(separator: ",", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard parts.count == 2,
          parts[0].caseInsensitiveCompare("NETWORK") == .orderedSame
    else {
      return normalizedValue
    }
    return "NETWORK,\(parts[1].lowercased())"
  }

  var validationError: String? {
    if kind.requiresValue, normalizedValue.isEmpty {
      return String(localized: "Rule value cannot be empty.")
    }
    if kind == .subRule, !Self.isValidSubRuleCondition(normalizedValue) {
      return String(localized: "Sub-rule condition must be NETWORK,tcp or NETWORK,udp.")
    }
    if kind != .subRule, kind.requiresValue, !Self.isValidField(normalizedValue) {
      return String(localized: "Rule value cannot contain commas or line breaks.")
    }
    if kind == .srcIPCIDR, !Self.isValidCIDR(normalizedValue) {
      return String(localized: "Source IP CIDR must be a valid CIDR range.")
    }
    // Mihomo rejects an IP rule whose payload is not a CIDR range, and the whole config with it.
    // Catching it here keeps a bad value from reaching a running core and being rolled back.
    if kind == .ipCIDR || kind == .ipCIDR6, !Self.isValidCIDR(normalizedValue) {
      return String(localized: "IP CIDR must be a valid CIDR range, for example 10.0.0.0/8.")
    }
    if kind.isPortRule, !Self.isValidPortRange(normalizedValue) {
      return String(localized: "Port rule value must be a port or range between 1 and 65535.")
    }
    // The core rejects the whole config over one pattern it cannot compile.
    if kind == .processPathRegex, (try? NSRegularExpression(pattern: normalizedValue)) == nil {
      return String(localized: "Process path pattern must be a valid regular expression.")
    }
    if normalizedPolicy.isEmpty {
      return String(localized: "Rule policy cannot be empty.")
    }
    if !Self.isValidField(normalizedPolicy) {
      return String(localized: "Rule policy cannot contain commas or line breaks.")
    }
    return nil
  }

  private static func isValidField(_ value: String) -> Bool {
    !value.contains(",") && !value.contains(where: \.isNewline)
  }

  private static func isValidSubRuleCondition(_ value: String) -> Bool {
    guard !value.contains(where: \.isNewline) else { return false }
    let parts = value
      .split(separator: ",", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard parts.count == 2,
          parts[0].caseInsensitiveCompare("NETWORK") == .orderedSame
    else {
      return false
    }
    let network = parts[1].lowercased()
    return network == "tcp" || network == "udp"
  }

  private static func isValidCIDR(_ value: String) -> Bool {
    (try? NetworkExtensionRouteCIDR(value)) != nil
  }

  private static func isValidPortRange(_ value: String) -> Bool {
    let parts = value
      .split(separator: "-", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard parts.count == 1 || parts.count == 2 else { return false }
    guard let first = Int(parts[0]), (1...65_535).contains(first) else { return false }
    if parts.count == 1 {
      return true
    }
    guard let last = Int(parts[1]), (1...65_535).contains(last) else { return false }
    return first <= last
  }
}

private extension ManagedRuleOverlayRule.Kind {
  var isPortRule: Bool {
    switch self {
    case .dstPort, .srcPort, .inPort:
      return true
    case .domain, .domainSuffix, .domainKeyword, .ipCIDR, .ipCIDR6, .geoIP,
         .geoSite, .ruleSet, .subRule, .srcGeoIP, .srcIPASN, .srcIPCIDR,
         .srcIPSuffix, .processName, .processPath, .processPathRegex, .match:
      return false
    }
  }
}

enum RuleDisableMatchMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case contains
  case exact
  case regex

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .contains:
      return String(localized: "Contains")
    case .exact:
      return String(localized: "Exact")
    case .regex:
      return String(localized: "Regex")
    }
  }
}

struct ManagedRuleDisableMatcher: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var mode: RuleDisableMatchMode
  var pattern: String

  private enum CodingKeys: String, CodingKey {
    case id
    case mode
    case pattern
  }

  init(id: UUID = UUID(), mode: RuleDisableMatchMode = .contains, pattern: String = "") {
    self.id = id
    self.mode = mode
    self.pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: container.decodeDefault(UUID.self, forKey: .id, default: UUID()),
      mode: container.decodeDefault(RuleDisableMatchMode.self, forKey: .mode, default: .contains),
      pattern: container.decodeDefault(String.self, forKey: .pattern, default: "")
    )
  }

  var normalizedPattern: String {
    pattern.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var validationError: String? {
    let pattern = normalizedPattern
    if pattern.isEmpty {
      return String(localized: "Disabled rule pattern cannot be empty.")
    }
    if pattern.contains(where: \.isNewline) {
      return String(localized: "Disabled rule pattern cannot contain line breaks.")
    }
    if mode == .regex, (try? NSRegularExpression(pattern: pattern)) == nil {
      return String(localized: "Disabled rule regex is invalid.")
    }
    return nil
  }
}

struct RuleDisableFilter {
  private enum Matcher {
    case contains(String)
    case exact(String)
    case regex(NSRegularExpression)
  }

  private let matchers: [Matcher]

  init(_ overlay: RuleOverlaySettings) {
    matchers = overlay.runtimeDisabledRuleMatchers.compactMap { matcher in
      let pattern = matcher.normalizedPattern
      switch matcher.mode {
      case .contains: return .contains(pattern)
      case .exact: return .exact(pattern)
      case .regex:
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return .regex(regex)
      }
    }
  }

  func matches(_ rule: String) -> Bool {
    guard !matchers.isEmpty else { return false }
    let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
    return matchers.contains { matcher in
      switch matcher {
      case let .contains(pattern):
        return rule.range(of: pattern, options: [.caseInsensitive, .diacriticInsensitive]) != nil
      case let .exact(pattern):
        return rule.compare(pattern, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
      case let .regex(regex):
        return regex.firstMatch(in: rule, range: NSRange(rule.startIndex..., in: rule)) != nil
      }
    }
  }
}

struct RuleOverlaySettings: Codable, Equatable, Sendable {
  var enabled: Bool
  var prependRules: [ManagedRuleOverlayRule]
  var appendRules: [ManagedRuleOverlayRule]
  var disabledRuleMatchers: [ManagedRuleDisableMatcher]

  private enum CodingKeys: String, CodingKey {
    case enabled
    case prependRules
    case appendRules
    case disabledRuleMatchers
  }

  init(
    enabled: Bool = false,
    prependRules: [ManagedRuleOverlayRule] = [],
    appendRules: [ManagedRuleOverlayRule] = [],
    disabledRuleMatchers: [ManagedRuleDisableMatcher] = []
  ) {
    self.enabled = enabled
    self.prependRules = prependRules
    self.appendRules = appendRules
    self.disabledRuleMatchers = disabledRuleMatchers
  }

  static let disabled = RuleOverlaySettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      enabled: container.decodeDefault(Bool.self, forKey: .enabled, default: false),
      prependRules: container.decodeDefault([ManagedRuleOverlayRule].self, forKey: .prependRules, default: []),
      appendRules: container.decodeDefault([ManagedRuleOverlayRule].self, forKey: .appendRules, default: []),
      disabledRuleMatchers: container.decodeDefault(
        [ManagedRuleDisableMatcher].self,
        forKey: .disabledRuleMatchers,
        default: []
      )
    )
  }

  var hasRuntimeOverlay: Bool {
    enabled && (!prependRules.isEmpty || !appendRules.isEmpty || !disabledRuleMatchers.isEmpty)
  }

  var validationError: String? {
    for rule in prependRules + appendRules {
      if let error = rule.validationError {
        return error
      }
    }
    for matcher in disabledRuleMatchers {
      if let error = matcher.validationError {
        return error
      }
    }
    return nil
  }

  var runtimePrependRules: [String] {
    guard enabled else { return [] }
    return prependRules.compactMap { rule in
      rule.validationError == nil ? rule.runtimeRule : nil
    }
  }

  var runtimeAppendRules: [String] {
    guard enabled else { return [] }
    return appendRules.compactMap { rule in
      rule.validationError == nil ? rule.runtimeRule : nil
    }
  }

  var runtimeDisabledRuleMatchers: [ManagedRuleDisableMatcher] {
    guard enabled else { return [] }
    return disabledRuleMatchers.filter { $0.validationError == nil }
  }

  /// How many discrete edits separate this overlay from `baseline`, for the draft editor's
  /// "N changes pending" line. Insertions and removals count separately, so replacing a rule reads
  /// as two edits rather than being rounded down to one.
  func pendingChangeCount(comparedTo baseline: RuleOverlaySettings) -> Int {
    var count = enabled == baseline.enabled ? 0 : 1
    count += Self.editCount(prependRules, baseline.prependRules)
    count += Self.editCount(appendRules, baseline.appendRules)
    count += Self.editCount(disabledRuleMatchers, baseline.disabledRuleMatchers)
    return count
  }

  private static func editCount<Element: Equatable>(_ lhs: [Element], _ rhs: [Element]) -> Int {
    let difference = lhs.difference(from: rhs)
    return difference.insertions.count + difference.removals.count
  }

  var summary: String {
    guard enabled else {
      return String(localized: "Disabled")
    }
    let count = prependRules.count + appendRules.count
    let disabledCount = disabledRuleMatchers.count
    if count == 0, disabledCount == 0 {
      return String(localized: "Enabled, no rules")
    }
    if disabledCount > 0 {
      return String(
        format: String(localized: "%lld added, %lld disabled"),
        Int64(count),
        Int64(disabledCount)
      )
    }
    return String(format: String(localized: "%lld managed rules"), Int64(count))
  }
}

extension RuleOverlaySettings {
  func combined(withProfileOverlay profileOverlay: RuleOverlaySettings) -> RuleOverlaySettings {
    let globalActive = enabled
    let profileActive = profileOverlay.enabled
    return RuleOverlaySettings(
      enabled: globalActive || profileActive,
      prependRules: (globalActive ? prependRules : []) + (profileActive ? profileOverlay.prependRules : []),
      appendRules: (profileActive ? profileOverlay.appendRules : []) + (globalActive ? appendRules : []),
      disabledRuleMatchers: (globalActive ? disabledRuleMatchers : [])
        + (profileActive ? profileOverlay.disabledRuleMatchers : [])
    )
  }
}

struct PersistedRuntimeSettings: Codable, Equatable, Sendable {
  var mixedPort: Int
  var allowLan: Bool
  var dnsEnabled: Bool?
  var mode: RunMode
  var logLevel: String

  private enum CodingKeys: String, CodingKey {
    case mixedPort
    case allowLan
    case dnsEnabled
    case mode
    case logLevel
  }

  init(
    mixedPort: Int,
    allowLan: Bool,
    dnsEnabled: Bool?,
    mode: RunMode,
    logLevel: String
  ) {
    self.mixedPort = mixedPort
    self.allowLan = allowLan
    self.dnsEnabled = dnsEnabled
    self.mode = mode
    self.logLevel = logLevel
  }

  init(overrides: RuntimeOverrides) {
    self.init(
      mixedPort: overrides.mixedPort,
      allowLan: overrides.allowLan,
      dnsEnabled: overrides.dnsEnabled,
      mode: overrides.mode,
      logLevel: overrides.logLevel
    )
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = RuntimeOverrides.defaultForLaunch()
    self.init(
      mixedPort: container.decodeDefault(Int.self, forKey: .mixedPort, default: defaults.mixedPort),
      allowLan: container.decodeDefault(Bool.self, forKey: .allowLan, default: defaults.allowLan),
      dnsEnabled: container.decodeDefault(Bool?.self, forKey: .dnsEnabled, default: defaults.dnsEnabled),
      mode: container.decodeDefault(RunMode.self, forKey: .mode, default: defaults.mode),
      logLevel: container.decodeDefault(String.self, forKey: .logLevel, default: defaults.logLevel)
    )
  }

  func apply(to overrides: inout RuntimeOverrides) {
    overrides.mixedPort = mixedPort
    overrides.allowLan = allowLan
    overrides.dnsEnabled = dnsEnabled
    overrides.mode = mode
    overrides.logLevel = logLevel
  }
}

struct AppliedRuntimeSettingsSnapshot: Codable, Equatable, Sendable {
  var overrides: RuntimeOverrides
  var proxyRoutingMode: ProxyRoutingMode
  var systemProxySettings: SystemProxySettings
  var networkExtensionRoutingSettings: NetworkExtensionRoutingSettings
  var runtimeOwner: RuntimeOwner
  var appliedAt: Date
}

enum RuntimeSettingsApplyState: Equatable {
  case idle
  case pending
  case applying
  case failed(String)
  case appliedWithFollowUpFailure(String)
}

/// The geo database keys ClashMax generates into the runtime YAML (roadmap B5).
///
/// Mihomo downloads `GeoSite.dat` and the GeoIP database into its working directory the first time
/// a `GEOSITE`/`GEOIP`/ASN rule needs them, and then never touches them again unless
/// `geo-auto-update` is on. ClashMax previously wrote none of these keys, so `GEOIP,CN` and
/// `GEOSITE` rules matched against whatever snapshot happened to land on first launch and drifted
/// silently from then on. The keys were recognized by the ClashX migration parser and dropped.
///
/// Defaults are the core's own (read back from `GET /configs` on the bundled core, v1.19.30), so
/// generating them changes nothing until the user changes a value.
struct GeoDatabaseSettings: Codable, Equatable, Sendable {
  static let defaultUpdateIntervalHours = 24
  static let minimumUpdateIntervalHours = 1
  static let maximumUpdateIntervalHours = 24 * 30

  /// Mihomo's own defaults, from the MetaCubeX `meta-rules-dat` release assets.
  static let defaultGeoIPURL = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat"
  static let defaultGeoSiteURL = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat"
  static let defaultMMDBURL = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb"
  static let defaultASNURL = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb"

  /// The file the core itself stats to decide how old the databases are, so ClashMax reports the
  /// same age the core acts on rather than a second opinion. Proven by the core's own startup line
  /// `[GEO] Get GEO database update time error: stat …/GeoSite.dat`.
  static let ageReferenceFileName = "GeoSite.dat"

  /// Written as `geo-auto-update`. The core then re-downloads on its own schedule; the manual
  /// `POST /configs/geo` refresh works either way.
  var autoUpdateEnabled: Bool
  /// Written as `geo-update-interval`, in hours.
  var updateIntervalHours: Int
  /// Written as `geodata-mode`. `false` (the core's default) uses the MMDB GeoIP database
  /// (`geoip.metadb`, fetched from `mmdb`); `true` uses the dat-format one (`GeoIP.dat`, fetched
  /// from `geoip`). The two are different files with different URLs, which is why the setting
  /// changes which URL matters.
  var geodataMode: Bool
  var geoIPURL: String
  var geoSiteURL: String
  var mmdbURL: String
  var asnURL: String

  private enum CodingKeys: String, CodingKey {
    case autoUpdateEnabled
    case updateIntervalHours
    case geodataMode
    case geoIPURL
    case geoSiteURL
    case mmdbURL
    case asnURL
  }

  init(
    autoUpdateEnabled: Bool = false,
    updateIntervalHours: Int = GeoDatabaseSettings.defaultUpdateIntervalHours,
    geodataMode: Bool = false,
    geoIPURL: String = GeoDatabaseSettings.defaultGeoIPURL,
    geoSiteURL: String = GeoDatabaseSettings.defaultGeoSiteURL,
    mmdbURL: String = GeoDatabaseSettings.defaultMMDBURL,
    asnURL: String = GeoDatabaseSettings.defaultASNURL
  ) {
    self.autoUpdateEnabled = autoUpdateEnabled
    self.updateIntervalHours = updateIntervalHours
    self.geodataMode = geodataMode
    self.geoIPURL = geoIPURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.geoSiteURL = geoSiteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.mmdbURL = mmdbURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.asnURL = asnURL.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static let `default` = GeoDatabaseSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      autoUpdateEnabled: container.decodeDefault(
        Bool.self,
        forKey: .autoUpdateEnabled,
        default: defaults.autoUpdateEnabled
      ),
      updateIntervalHours: container.decodeDefault(
        Int.self,
        forKey: .updateIntervalHours,
        default: defaults.updateIntervalHours
      ),
      geodataMode: container.decodeDefault(Bool.self, forKey: .geodataMode, default: defaults.geodataMode),
      geoIPURL: container.decodeDefault(String.self, forKey: .geoIPURL, default: defaults.geoIPURL),
      geoSiteURL: container.decodeDefault(String.self, forKey: .geoSiteURL, default: defaults.geoSiteURL),
      mmdbURL: container.decodeDefault(String.self, forKey: .mmdbURL, default: defaults.mmdbURL),
      asnURL: container.decodeDefault(String.self, forKey: .asnURL, default: defaults.asnURL)
    )
  }

  var normalizedUpdateIntervalHours: Int {
    min(max(updateIntervalHours, Self.minimumUpdateIntervalHours), Self.maximumUpdateIntervalHours)
  }

  /// The URL the core actually fetches the GeoIP database from, given `geodata-mode`. Which of the
  /// two is live is not obvious from the settings alone, so every surface that reports "where does
  /// GeoIP come from" reads this rather than picking a field.
  var effectiveGeoIPURL: String {
    geodataMode ? geoIPURL : mmdbURL
  }

  /// The GeoIP database file name the core writes into its working directory for the current mode.
  var effectiveGeoIPFileName: String {
    geodataMode ? "GeoIP.dat" : "geoip.metadb"
  }

  var isDefault: Bool {
    self == Self.default
  }

  var usesDefaultURLs: Bool {
    geoIPURL == Self.defaultGeoIPURL
      && geoSiteURL == Self.defaultGeoSiteURL
      && mmdbURL == Self.defaultMMDBURL
      && asnURL == Self.defaultASNURL
  }

  /// One line for the settings row: what will happen, and whether the sources are still the core's.
  var summary: String {
    var parts = [
      autoUpdateEnabled
        ? String(
          format: String(localized: "Auto-update every %lld h"),
          Int64(normalizedUpdateIntervalHours)
        )
        : String(localized: "Manual updates only"),
      geodataMode
        ? String(localized: "GeoIP: dat")
        : String(localized: "GeoIP: mmdb"),
    ]
    if !usesDefaultURLs {
      parts.append(String(localized: "custom sources"))
    }
    return parts.joined(separator: " · ")
  }

  /// `nil` when the settings would generate a config Mihomo accepts. Each URL is checked
  /// individually because a single bad one silently breaks only the database it feeds.
  var validationError: String? {
    if updateIntervalHours < Self.minimumUpdateIntervalHours
      || updateIntervalHours > Self.maximumUpdateIntervalHours
    {
      return String(
        format: String(localized: "Geo update interval must be between %lld and %lld hours."),
        Int64(Self.minimumUpdateIntervalHours),
        Int64(Self.maximumUpdateIntervalHours)
      )
    }
    let named: [(String, String)] = [
      (String(localized: "GeoIP (dat)"), geoIPURL),
      (String(localized: "GeoSite"), geoSiteURL),
      (String(localized: "GeoIP (mmdb)"), mmdbURL),
      (String(localized: "ASN"), asnURL),
    ]
    for (label, url) in named {
      guard let error = Self.urlValidationError(for: url, label: label) else { continue }
      return error
    }
    return nil
  }

  /// Whether a value would survive `validationError` as one of the four database URLs. Exposed so
  /// the ClashX migration parser can drop a single bad `geox-url` entry and keep the rest, rather
  /// than handing `updateGeoDatabaseSettings` a struct it refuses whole (roadmap B5).
  static func isValidDatabaseURL(_ value: String) -> Bool {
    urlValidationError(for: value, label: "") == nil
  }

  private static func urlValidationError(for value: String, label: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return String(format: String(localized: "The %@ database URL cannot be empty."), label)
    }
    guard let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = url.host,
          !host.isEmpty
    else {
      return String(format: String(localized: "The %@ database URL must be an http or https URL."), label)
    }
    return nil
  }

  /// The `geox-url` mapping as Mihomo reads it from a config **file**. The keys differ from the ones
  /// `GET /configs` reports back (`geo-ip`, `geo-site`), which is a trap worth naming: writing the
  /// hyphenated forms produces a config the core silently ignores. Verified against v1.19.30 by
  /// writing these keys and reading the values back out of `/configs`.
  var geoxURLMapping: [String: String] {
    [
      "geoip": geoIPURL,
      "geosite": geoSiteURL,
      "mmdb": mmdbURL,
      "asn": asnURL,
    ]
  }
}

struct RuntimeOverrides: Codable, Equatable, Sendable {
  var mixedPort: Int
  var externalControllerHost: String {
    didSet {
      externalControllerHost = Self.normalizedExternalControllerHost(externalControllerHost)
    }
  }

  var externalControllerPort: Int
  var secret: String
  var allowLan: Bool
  var ipv6Enabled: Bool
  var mode: RunMode
  var logLevel: String
  var unifiedDelay: Bool
  var dnsEnabled: Bool?
  var externalControllerCORS: ExternalControllerCORSSettings
  var ruleOverlay: RuleOverlaySettings
  var tunEnabled: Bool
  var tunSettings: TunSettings
  var geoDatabase: GeoDatabaseSettings

  private enum CodingKeys: String, CodingKey {
    case mixedPort
    case externalControllerHost
    case externalControllerPort
    case secret
    case allowLan
    case ipv6Enabled
    case mode
    case logLevel
    case unifiedDelay
    case dnsEnabled
    case externalControllerCORS
    case ruleOverlay
    case tunEnabled
    case tunSettings
    case geoDatabase
  }

  init(
    mixedPort: Int,
    externalControllerHost: String,
    externalControllerPort: Int,
    secret: String,
    allowLan: Bool,
    ipv6Enabled: Bool = false,
    mode: RunMode,
    logLevel: String,
    dnsEnabled: Bool?,
    ruleOverlay: RuleOverlaySettings = .disabled,
    tunEnabled: Bool,
    unifiedDelay: Bool = false,
    externalControllerCORS: ExternalControllerCORSSettings = .default,
    tunSettings: TunSettings = .default,
    geoDatabase: GeoDatabaseSettings = .default
  ) {
    self.mixedPort = mixedPort
    self.externalControllerHost = Self.normalizedExternalControllerHost(externalControllerHost)
    self.externalControllerPort = externalControllerPort
    self.secret = secret
    self.allowLan = allowLan
    self.ipv6Enabled = ipv6Enabled
    self.mode = mode
    self.logLevel = logLevel
    self.unifiedDelay = unifiedDelay
    self.dnsEnabled = dnsEnabled
    self.externalControllerCORS = externalControllerCORS
    self.ruleOverlay = ruleOverlay
    self.tunEnabled = tunEnabled
    self.tunSettings = tunSettings
    self.geoDatabase = geoDatabase
  }

  static func defaultForLaunch(secret: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) -> RuntimeOverrides {
    RuntimeOverrides(
      mixedPort: 7890,
      externalControllerHost: "127.0.0.1",
      externalControllerPort: 9097,
      secret: secret,
      allowLan: false,
      ipv6Enabled: false,
      mode: .rule,
      logLevel: "info",
      dnsEnabled: nil,
      ruleOverlay: .disabled,
      tunEnabled: false,
      unifiedDelay: false,
      externalControllerCORS: .default,
      tunSettings: .default,
      geoDatabase: .default
    )
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.defaultForLaunch()
    mixedPort = container.decodeDefault(Int.self, forKey: .mixedPort, default: defaults.mixedPort)
    externalControllerHost = Self.normalizedExternalControllerHost(
      container.decodeDefault(
        String.self,
        forKey: .externalControllerHost,
        default: defaults.externalControllerHost
      )
    )
    externalControllerPort = container.decodeDefault(
      Int.self,
      forKey: .externalControllerPort,
      default: defaults.externalControllerPort
    )
    secret = container.decodeDefault(String.self, forKey: .secret, default: defaults.secret)
    allowLan = container.decodeDefault(Bool.self, forKey: .allowLan, default: defaults.allowLan)
    ipv6Enabled = container.decodeDefault(Bool.self, forKey: .ipv6Enabled, default: defaults.ipv6Enabled)
    mode = container.decodeDefault(RunMode.self, forKey: .mode, default: defaults.mode)
    logLevel = container.decodeDefault(String.self, forKey: .logLevel, default: defaults.logLevel)
    unifiedDelay = container.decodeDefault(Bool.self, forKey: .unifiedDelay, default: defaults.unifiedDelay)
    dnsEnabled = container.decodeDefault(Bool?.self, forKey: .dnsEnabled, default: defaults.dnsEnabled)
    externalControllerCORS = container.decodeDefault(
      ExternalControllerCORSSettings.self,
      forKey: .externalControllerCORS,
      default: defaults.externalControllerCORS
    )
    ruleOverlay = container.decodeDefault(
      RuleOverlaySettings.self,
      forKey: .ruleOverlay,
      default: defaults.ruleOverlay
    )
    tunEnabled = container.decodeDefault(Bool.self, forKey: .tunEnabled, default: defaults.tunEnabled)
    tunSettings = container.decodeDefault(TunSettings.self, forKey: .tunSettings, default: defaults.tunSettings)
    geoDatabase = container.decodeDefault(
      GeoDatabaseSettings.self,
      forKey: .geoDatabase,
      default: defaults.geoDatabase
    )
  }

  var endpoint: CoreAPIEndpoint {
    CoreAPIEndpoint(
      host: Self.normalizedExternalControllerHost(externalControllerHost),
      port: externalControllerPort,
      secret: secret
    )
  }

  static func normalizedExternalControllerHost(_ host: String) -> String {
    ExternalControllerSettings.normalizedRuntimeHost(host)
  }
}

struct SystemProxySettings: Codable, Equatable, Sendable {
  static let defaultProxyHost = "127.0.0.1"
  static let defaultGuardIntervalSeconds = 30
  static let minimumGuardIntervalSeconds = 5
  static let maximumGuardIntervalSeconds = 600
  static let defaultBypassDomains = [
    "127.0.0.1",
    "localhost",
    "::1",
    "*.local",
    "*.crashlytics.com",
    "<local>",
    "169.254/16",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
  ]

  var proxyHost: String
  var customBypassDomains: [String]
  var useDefaultBypass: Bool
  var validateBypass: Bool
  var guardEnabled: Bool
  var guardIntervalSeconds: Int

  private enum CodingKeys: String, CodingKey {
    case proxyHost
    case customBypassDomains
    case useDefaultBypass
    case validateBypass
    case guardEnabled
    case guardIntervalSeconds
  }

  init(
    proxyHost: String,
    customBypassDomains: [String],
    useDefaultBypass: Bool,
    validateBypass: Bool,
    guardEnabled: Bool,
    guardIntervalSeconds: Int
  ) {
    self.proxyHost = proxyHost
    self.customBypassDomains = Self.normalizedBypassDomains(customBypassDomains)
    self.useDefaultBypass = useDefaultBypass
    self.validateBypass = validateBypass
    self.guardEnabled = guardEnabled
    self.guardIntervalSeconds = guardIntervalSeconds
  }

  static let `default` = SystemProxySettings(
    proxyHost: defaultProxyHost,
    customBypassDomains: [],
    useDefaultBypass: true,
    validateBypass: true,
    guardEnabled: false,
    guardIntervalSeconds: defaultGuardIntervalSeconds
  )

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      proxyHost: container.decodeDefault(String.self, forKey: .proxyHost, default: defaults.proxyHost),
      customBypassDomains: container.decodeDefault(
        [String].self,
        forKey: .customBypassDomains,
        default: defaults.customBypassDomains
      ),
      useDefaultBypass: container.decodeDefault(Bool.self, forKey: .useDefaultBypass, default: defaults.useDefaultBypass),
      validateBypass: container.decodeDefault(Bool.self, forKey: .validateBypass, default: defaults.validateBypass),
      guardEnabled: container.decodeDefault(Bool.self, forKey: .guardEnabled, default: defaults.guardEnabled),
      guardIntervalSeconds: container.decodeDefault(
        Int.self,
        forKey: .guardIntervalSeconds,
        default: defaults.guardIntervalSeconds
      )
    )
  }

  var normalizedProxyHost: String {
    let trimmed = proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || Self.isUnspecifiedBindHost(trimmed) {
      return Self.defaultProxyHost
    }
    return trimmed
  }

  var normalizedGuardIntervalSeconds: Int {
    min(max(guardIntervalSeconds, Self.minimumGuardIntervalSeconds), Self.maximumGuardIntervalSeconds)
  }

  var effectiveBypassDomains: [String] {
    var domains: [String] = []
    if useDefaultBypass {
      domains.append(contentsOf: Self.defaultBypassDomains)
    }
    domains.append(contentsOf: customBypassDomains)
    return Self.normalizedBypassDomains(domains)
  }

  var validationError: String? {
    guard validateBypass else { return nil }
    if normalizedProxyHost.contains(" ") {
      return "Proxy host cannot contain spaces."
    }
    if let invalid = customBypassDomains.first(where: { !Self.isValidBypassDomain($0) }) {
      return "Invalid bypass entry: \(invalid)"
    }
    return nil
  }

  static func normalizedBypassDomains(_ domains: [String]) -> [String] {
    var seen = Set<String>()
    return domains.compactMap { domain in
      let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      let key = trimmed.lowercased()
      guard !seen.contains(key) else { return nil }
      seen.insert(key)
      return trimmed
    }
  }

  static func isValidBypassDomain(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if trimmed == "<local>" { return true }
    if trimmed.contains(" ") { return false }
    if trimmed.contains("/") {
      let pieces = trimmed.split(separator: "/", maxSplits: 1).map(String.init)
      guard pieces.count == 2, let prefix = Int(pieces[1]), (0...128).contains(prefix) else { return false }
      return !pieces[0].isEmpty
    }
    return trimmed.range(of: #"^[A-Za-z0-9*_.:-]+$"#, options: .regularExpression) != nil
  }

  static func isUnspecifiedBindHost(_ host: String) -> Bool {
    let normalized = host
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      .lowercased()
    var ipv4 = in_addr()
    if normalized.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
      return ipv4.s_addr == 0
    }

    var ipv6 = in6_addr()
    guard normalized.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else {
      return false
    }

    let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
    if bytes.allSatisfy({ $0 == 0 }) {
      return true
    }

    let ipv4MappedPrefix: [UInt8] = Array(repeating: 0, count: 10) + [0xff, 0xff]
    return bytes.starts(with: ipv4MappedPrefix)
      && bytes[12...15].allSatisfy { $0 == 0 }
  }
}

enum TunStack: String, Codable, CaseIterable, Identifiable, Sendable {
  case system
  case gvisor
  case mixed
  /// Mihomo's own userspace stack (metacubex/mipstack), accepted since core v1.19.31. The name is
  /// the core's spelling, not the CPU architecture.
  case mips

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .system: "System"
    case .gvisor: "GVisor"
    case .mixed: "Mixed"
    case .mips: "Mips"
    }
  }
}

/// Mihomo v1.19.32 only uses this setting with Mips. `-t` does not validate it, so app-owned
/// choices must stay within this set; nil in `TunSettings` leaves the profile/core default alone.
enum TunCongestionController: String, Codable, CaseIterable, Identifiable, Sendable {
  case cubic
  case reno
  case bbr
  case bbr3

  var id: String { rawValue }
}

/// `tun.dns-mode`, added in Mihomo v1.19.33 (sing-tun 0.4.28). On macOS an unset value means
/// `disabled`; `native` registers the TUN address as a supplemental resolver for every domain
/// through a temporary SystemConfiguration key that lives only as long as the core process, and
/// `hijack` does exactly the same on macOS (its extra interception is Linux/Windows only). Both
/// were measured identical, and fully undone by a stop or a SIGKILL. It is a different layer from
/// ClashMax's own `networksetup -setdnsservers` override; ConfigNormalizer decides which one owns
/// the system resolver.
///
/// `-t` accepts any string here; the core rejects anything else only when the TUN listener
/// starts ("invalid dns-mode: …"), so a bad value passes preflight and then TUN never comes up.
/// The match is exact: case and surrounding whitespace are not forgiven.
enum TunDNSMode: String, CaseIterable, Sendable {
  case disabled
  case native
  case hijack

  static let configKey = "dns-mode"

  /// How the diagnostics name an unset value (`""`, null or no key): the core's default.
  static let unsetDisplayName = "default"

  /// The mode a config value selects, nil when it is unset. Throws the reason for any value the
  /// core would refuse when the TUN listener starts.
  static func validated(_ value: Any?) throws -> TunDNSMode? {
    switch value {
    case nil, is NSNull:
      return nil
    case let string as String:
      if string.isEmpty {
        return nil
      }
      if let mode = TunDNSMode(rawValue: string) {
        return mode
      }
      let folded = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let mode = TunDNSMode(rawValue: folded) {
        throw NormalizerError.invalidProfile(
          "Invalid TUN dns-mode \"\(string)\": Mihomo only accepts the exact lowercase value. Use \"\(mode.rawValue)\"."
        )
      }
      throw NormalizerError.invalidProfile(invalidValueMessage(string))
    default:
      throw NormalizerError.invalidProfile(invalidValueMessage(String(describing: value!)))
    }
  }

  /// The diagnostics label for what `GET /configs` reports (the key is omitted when unset).
  static func displayName(forCoreValue value: String?) -> String {
    guard let value, !value.isEmpty else { return unsetDisplayName }
    return value
  }

  private static func invalidValueMessage(_ value: String) -> String {
    "Invalid TUN dns-mode \"\(value)\": use disabled, native or hijack, or leave it unset. Mihomo's preflight accepts any value here, but TUN would fail to start with it."
  }

  private typealias NormalizerError = ConfigNormalizer.NormalizerError
}

struct TunDNSFallbackFilter: Codable, Equatable, Sendable {
  var geoIP: Bool?
  var geoIPCode: String?
  var geoSite: [String]
  var ipCIDR: [String]
  var domain: [String]

  private enum CodingKeys: String, CodingKey {
    case geoIP
    case geoIPCode
    case geoSite
    case ipCIDR
    case domain
  }

  init(
    geoIP: Bool? = nil,
    geoIPCode: String? = nil,
    geoSite: [String] = [],
    ipCIDR: [String] = [],
    domain: [String] = []
  ) {
    self.geoIP = geoIP
    self.geoIPCode = Self.normalizedOptionalString(geoIPCode)
    self.geoSite = TunDNSSettings.normalizedList(geoSite)
    self.ipCIDR = NetworkExtensionRoutingSettings.normalizedRouteExcludeCIDRs(ipCIDR)
    self.domain = TunDNSSettings.normalizedList(domain)
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      geoIP: try? container.decodeIfPresent(Bool.self, forKey: .geoIP),
      geoIPCode: try? container.decodeIfPresent(String.self, forKey: .geoIPCode),
      geoSite: container.decodeDefault([String].self, forKey: .geoSite, default: []),
      ipCIDR: container.decodeDefault([String].self, forKey: .ipCIDR, default: []),
      domain: container.decodeDefault([String].self, forKey: .domain, default: [])
    )
  }

  static let empty = TunDNSFallbackFilter()

  var isEmpty: Bool {
    geoIP == nil
      && geoIPCode == nil
      && geoSite.isEmpty
      && ipCIDR.isEmpty
      && domain.isEmpty
  }

  var validationError: String? {
    if let geoIPCode, !Self.isValidGeoIPCode(geoIPCode) {
      return "Invalid TUN DNS fallback geoip-code: \(geoIPCode)"
    }
    if let invalid = geoSite.first(where: { !TunDNSSettings.isValidPattern($0) }) {
      return "Invalid TUN DNS fallback geosite: \(invalid)"
    }
    if let invalid = ipCIDR.first(where: { !TunSettings.isValidRouteExcludeCIDR($0) }) {
      return "Invalid TUN DNS fallback ipcidr: \(invalid)"
    }
    if let invalid = domain.first(where: { !TunDNSSettings.isValidPattern($0) }) {
      return "Invalid TUN DNS fallback domain: \(invalid)"
    }
    return nil
  }

  private static func normalizedOptionalString(_ value: String?) -> String? {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func isValidGeoIPCode(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 32, !trimmed.contains(where: \.isWhitespace) else {
      return false
    }
    return trimmed.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
  }
}

struct TunDNSSettings: Codable, Equatable, Sendable {
  var preferH3: Bool?
  var useHosts: Bool?
  var useSystemHosts: Bool?
  var respectRules: Bool?
  var fakeIPFilter: [String]
  var defaultNameserver: [String]
  var nameserver: [String]
  var fallback: [String]
  var proxyServerNameserver: [String]
  var directNameserver: [String]
  var directNameserverFollowPolicy: Bool?
  var nameserverPolicy: [String: String]
  var proxyServerNameserverPolicy: [String: String]
  var hosts: [String: String]
  var fallbackFilter: TunDNSFallbackFilter

  private enum CodingKeys: String, CodingKey {
    case preferH3
    case useHosts
    case useSystemHosts
    case respectRules
    case fakeIPFilter
    case defaultNameserver
    case nameserver
    case fallback
    case proxyServerNameserver
    case directNameserver
    case directNameserverFollowPolicy
    case nameserverPolicy
    case proxyServerNameserverPolicy
    case hosts
    case fallbackFilter
  }

  init(
    preferH3: Bool? = nil,
    useHosts: Bool? = nil,
    useSystemHosts: Bool? = nil,
    respectRules: Bool? = nil,
    fakeIPFilter: [String] = [],
    defaultNameserver: [String] = [],
    nameserver: [String] = [],
    fallback: [String] = [],
    proxyServerNameserver: [String] = [],
    directNameserver: [String] = [],
    directNameserverFollowPolicy: Bool? = nil,
    nameserverPolicy: [String: String] = [:],
    proxyServerNameserverPolicy: [String: String] = [:],
    hosts: [String: String] = [:],
    fallbackFilter: TunDNSFallbackFilter = .empty
  ) {
    self.preferH3 = preferH3
    self.useHosts = useHosts
    self.useSystemHosts = useSystemHosts
    self.respectRules = respectRules
    self.fakeIPFilter = Self.normalizedList(fakeIPFilter)
    self.defaultNameserver = Self.normalizedList(defaultNameserver)
    self.nameserver = Self.normalizedList(nameserver)
    self.fallback = Self.normalizedList(fallback)
    self.proxyServerNameserver = Self.normalizedList(proxyServerNameserver)
    self.directNameserver = Self.normalizedList(directNameserver)
    self.directNameserverFollowPolicy = directNameserverFollowPolicy
    self.nameserverPolicy = Self.normalizedMap(nameserverPolicy)
    self.proxyServerNameserverPolicy = Self.normalizedMap(proxyServerNameserverPolicy)
    self.hosts = Self.normalizedMap(hosts)
    self.fallbackFilter = fallbackFilter
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      preferH3: try? container.decodeIfPresent(Bool.self, forKey: .preferH3),
      useHosts: try? container.decodeIfPresent(Bool.self, forKey: .useHosts),
      useSystemHosts: try? container.decodeIfPresent(Bool.self, forKey: .useSystemHosts),
      respectRules: try? container.decodeIfPresent(Bool.self, forKey: .respectRules),
      fakeIPFilter: container.decodeDefault([String].self, forKey: .fakeIPFilter, default: []),
      defaultNameserver: container.decodeDefault([String].self, forKey: .defaultNameserver, default: []),
      nameserver: container.decodeDefault([String].self, forKey: .nameserver, default: []),
      fallback: container.decodeDefault([String].self, forKey: .fallback, default: []),
      proxyServerNameserver: container.decodeDefault([String].self, forKey: .proxyServerNameserver, default: []),
      directNameserver: container.decodeDefault([String].self, forKey: .directNameserver, default: []),
      directNameserverFollowPolicy: try? container.decodeIfPresent(Bool.self, forKey: .directNameserverFollowPolicy),
      nameserverPolicy: container.decodeDefault([String: String].self, forKey: .nameserverPolicy, default: [:]),
      proxyServerNameserverPolicy: container.decodeDefault(
        [String: String].self,
        forKey: .proxyServerNameserverPolicy,
        default: [:]
      ),
      hosts: container.decodeDefault([String: String].self, forKey: .hosts, default: [:]),
      fallbackFilter: container.decodeDefault(TunDNSFallbackFilter.self, forKey: .fallbackFilter, default: .empty)
    )
  }

  static let legacyEmpty = TunDNSSettings()
  static let chinaNetworkDefault = TunDNSSettings(
    fakeIPFilter: [
      "*.lan",
      "*.local",
      "localhost.ptlogin2.qq.com",
      "captive.apple.com",
      "time.apple.com",
      "time-ios.apple.com",
      "time-macos.apple.com",
      "connectivitycheck.gstatic.com",
      "detectportal.firefox.com",
      "msftconnecttest.com",
      "msftncsi.com",
      "router.asus.com",
      "routerlogin.net",
      "tplogin.cn",
      "miwifi.com",
      "tendawifi.com",
    ],
    nameserver: [
      "https://dns.alidns.com/dns-query",
      "https://doh.pub/dns-query",
    ],
    fallback: [
      "tls://8.8.4.4",
      "tls://1.1.1.1",
    ]
  )
  static let `default` = chinaNetworkDefault
  static let profileDefault = TunDNSSettings()
  static let globalSecureDefault = TunDNSSettings(
    fakeIPFilter: chinaNetworkDefault.fakeIPFilter,
    defaultNameserver: ["1.1.1.1", "8.8.8.8"],
    nameserver: [
      "https://cloudflare-dns.com/dns-query",
      "https://dns.google/dns-query",
    ],
    fallback: [
      "tls://1.1.1.1",
      "tls://8.8.8.8",
    ]
  )
  static let presets = [
    TunDNSPreset(
      id: "china-default",
      title: String(localized: "China Optimized"),
      description: String(localized: "AliDNS and DNSPod with common LAN and captive-portal fake-ip exclusions."),
      settings: .chinaNetworkDefault
    ),
    TunDNSPreset(
      id: "profile",
      title: String(localized: "Profile DNS"),
      description: String(localized: "Do not add app-managed DNS resolvers; keep the profile DNS map."),
      settings: .profileDefault
    ),
    TunDNSPreset(
      id: "global-secure",
      title: String(localized: "Global Secure"),
      description: String(localized: "Cloudflare and Google DoH/TLS resolvers with the standard fake-ip exclusions."),
      settings: .globalSecureDefault
    ),
  ]

  var hasRuntimeOverlay: Bool {
    preferH3 != nil
      || useHosts != nil
      || useSystemHosts != nil
      || respectRules != nil
      || !fakeIPFilter.isEmpty
      || !defaultNameserver.isEmpty
      || !nameserver.isEmpty
      || !fallback.isEmpty
      || !proxyServerNameserver.isEmpty
      || !directNameserver.isEmpty
      || directNameserverFollowPolicy != nil
      || !nameserverPolicy.isEmpty
      || !proxyServerNameserverPolicy.isEmpty
      || !hosts.isEmpty
      || !fallbackFilter.isEmpty
  }

  var validationError: String? {
    if let invalid = fakeIPFilter.first(where: { !Self.isValidPattern($0) }) {
      return "Invalid TUN fake-ip filter: \(invalid)"
    }
    if let invalid = defaultNameserver.first(where: { !Self.isValidDefaultNameserverResolver($0) }) {
      return "Invalid TUN DNS default-nameserver: \(invalid)"
    }
    for (title, values) in [
      ("nameserver", nameserver),
      ("fallback", fallback),
      ("proxy-server-nameserver", proxyServerNameserver),
      ("direct-nameserver", directNameserver),
    ] {
      if let invalid = values.first(where: { !Self.isValidResolver($0) }) {
        return "Invalid TUN DNS \(title): \(invalid)"
      }
    }
    if let invalid = nameserverPolicy.first(where: { !Self.isValidPattern($0.key) || !Self.isValidResolver($0.value) }) {
      return "Invalid TUN nameserver policy: \(invalid.key)=\(invalid.value)"
    }
    if let invalid = proxyServerNameserverPolicy.first(where: { !Self.isValidPattern($0.key) || !Self.isValidResolver($0.value) }) {
      return "Invalid TUN proxy-server-nameserver policy: \(invalid.key)=\(invalid.value)"
    }
    if let invalid = hosts.first(where: { !Self.isValidPattern($0.key) || !Self.isValidHostValue($0.value) }) {
      return "Invalid TUN host entry: \(invalid.key)=\(invalid.value)"
    }
    if let fallbackFilterValidationError = fallbackFilter.validationError {
      return fallbackFilterValidationError
    }
    return nil
  }

  /// Advisory counterpart to `validationError`: this layer on its own would make Mihomo refuse to
  /// start, but another layer (the profile, TUN, or the outbound-proxy bootstrap) may still supply
  /// `proxy-server-nameserver`. Only the merged map can decide, so editors warn and
  /// `ConfigNormalizer` blocks (issue #16).
  var compatibilityWarning: String? {
    guard respectRules == true, proxyServerNameserver.isEmpty else { return nil }
    return DNSOverridePlanBuilder.respectRulesRequirement
  }

  static func normalizedList(_ values: [String]) -> [String] {
    var seen = Set<String>()
    return values.compactMap { value in
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      let key = trimmed.lowercased()
      guard !seen.contains(key) else { return nil }
      seen.insert(key)
      return trimmed
    }
  }

  static func normalizedMap(_ values: [String: String]) -> [String: String] {
    values.reduce(into: [:]) { result, entry in
      let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
      let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty, !value.isEmpty else { return }
      result[key] = value
    }
  }

  static func isValidDefaultNameserverResolver(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 512, !trimmed.contains(where: \.isWhitespace) else {
      return false
    }
    if NetworkExtensionRoutingSettings.isValidDNSServer(trimmed) {
      return true
    }

    let normalized = trimmed.lowercased()
    guard let schemeSeparator = normalized.range(of: "://") else {
      return false
    }
    let scheme = String(normalized[..<schemeSeparator.lowerBound])
    guard ["udp", "tcp", "tls", "https", "quic"].contains(scheme),
          hasValidResolverAuthorityPort(trimmed),
          let components = URLComponents(string: trimmed),
          components.scheme?.lowercased() == scheme,
          isValidResolverIPAddressHost(components.host)
    else {
      return false
    }

    switch scheme {
    case "udp", "tcp", "tls", "quic":
      return components.path.isEmpty && components.query == nil
    case "https":
      return !components.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    default:
      return false
    }
  }

  static func isValidResolver(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 512, !trimmed.contains(where: \.isWhitespace) else {
      return false
    }
    let normalized = trimmed.lowercased()
    if normalized == "system" || normalized == "system://" {
      return true
    }
    if NetworkExtensionRoutingSettings.isValidDNSServer(trimmed) {
      return true
    }
    if normalized.hasPrefix("rcode://") {
      return isValidRCodeResolver(trimmed)
    }

    guard let schemeSeparator = normalized.range(of: "://") else {
      return false
    }
    let scheme = String(normalized[..<schemeSeparator.lowerBound])
    guard ["udp", "tcp", "tls", "https", "quic", "dhcp"].contains(scheme),
          hasValidResolverAuthorityPort(trimmed),
          let components = URLComponents(string: trimmed),
          components.scheme?.lowercased() == scheme
    else {
      return false
    }

    switch scheme {
    case "udp", "tcp", "tls", "quic":
      return isValidResolverHost(components.host)
        && components.path.isEmpty
        && components.query == nil
    case "https":
      return isValidResolverHost(components.host)
        && !components.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case "dhcp":
      return isValidResolverToken(components.host)
        && components.path.isEmpty
        && components.query == nil
    default:
      return false
    }
  }

  static func isValidPattern(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 253, !trimmed.contains(where: \.isWhitespace) else {
      return false
    }
    return true
  }

  static func isValidHostValue(_ value: String) -> Bool {
    isValidResolver(value)
  }

  private static func isValidResolverIPAddressHost(_ value: String?) -> Bool {
    guard let value else { return false }
    return NetworkExtensionRoutingSettings.isValidDNSServer(value.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private static func isValidResolverHost(_ value: String?) -> Bool {
    guard let value else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 253 else { return false }
    if NetworkExtensionRoutingSettings.isValidDNSServer(trimmed) {
      return true
    }
    if isInvalidIPv4Literal(trimmed) {
      return false
    }
    if trimmed.range(of: #"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$"#, options: .regularExpression) != nil {
      return true
    }
    return false
  }

  private static func isInvalidIPv4Literal(_ value: String) -> Bool {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    return parts.allSatisfy { part in
      !part.isEmpty && part.allSatisfy(\.isNumber)
    }
  }

  private static func isValidResolverToken(_ value: String?) -> Bool {
    guard let value else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty
      && trimmed.count <= 64
      && trimmed.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
  }

  private static func isValidRCodeResolver(_ value: String) -> Bool {
    let code = value.dropFirst("rcode://".count).lowercased()
    return [
      "success",
      "format_error",
      "server_failure",
      "name_error",
      "not_implemented",
      "refused",
    ].contains(String(code))
  }

  private static func hasValidResolverAuthorityPort(_ value: String) -> Bool {
    guard let separator = value.range(of: "://") else { return false }
    let remainder = value[separator.upperBound...]
    let authorityEnd = remainder.firstIndex { character in
      character == "/" || character == "?" || character == "#"
    } ?? remainder.endIndex
    let authority = remainder[..<authorityEnd]
    guard !authority.isEmpty, !authority.contains("@") else { return false }

    if authority.first == "[" {
      guard let closingBracket = authority.firstIndex(of: "]") else { return false }
      let afterHost = authority[authority.index(after: closingBracket)...]
      guard afterHost.isEmpty || afterHost.first == ":" else { return false }
      if afterHost.isEmpty { return true }
      return isValidResolverPort(String(afterHost.dropFirst()))
    }

    let colonCount = authority.reduce(into: 0) { count, character in
      if character == ":" { count += 1 }
    }
    guard colonCount <= 1 else { return false }
    if colonCount == 1 {
      guard let colon = authority.lastIndex(of: ":") else { return false }
      return isValidResolverPort(String(authority[authority.index(after: colon)...]))
    }
    return true
  }

  private static func isValidResolverPort(_ value: String) -> Bool {
    guard let port = Int(value), (1...65_535).contains(port) else {
      return false
    }
    return true
  }
}

struct TunDNSPreset: Equatable, Identifiable, Sendable {
  var id: String
  var title: String
  var description: String
  var settings: TunDNSSettings
}

struct TunSettings: Codable, Equatable, Sendable {
  static let defaultDevice = "utun1024"
  static let defaultDNSHijack = ["any:53"]
  static let defaultMTU = 1500
  static let defaultFakeIPRange = NetworkExtensionRoutingSettings.defaultFakeIPRange
  static let defaultSystemDNSServers = NetworkExtensionRoutingSettings.defaultSystemDNSServers

  var stack: TunStack
  var congestionController: TunCongestionController?
  var device: String
  var autoRoute: Bool
  var strictRoute: Bool
  var autoDetectInterface: Bool
  var dnsHijack: [String]
  var mtu: Int
  var routeExcludeAddresses: [String]
  var dnsFakeIPEnabled: Bool
  var fakeIPRange: String
  var systemDNSOverrideEnabled: Bool
  var systemDNSServers: [String]
  var dns: TunDNSSettings

  private enum CodingKeys: String, CodingKey {
    case stack
    case congestionController
    case device
    case autoRoute
    case strictRoute
    case autoDetectInterface
    case dnsHijack
    case mtu
    case routeExcludeAddresses
    case dnsFakeIPEnabled
    case fakeIPRange
    case systemDNSOverrideEnabled
    case systemDNSServers
    case dns
  }

  init(
    stack: TunStack,
    device: String,
    autoRoute: Bool,
    strictRoute: Bool,
    autoDetectInterface: Bool,
    dnsHijack: [String],
    mtu: Int,
    routeExcludeAddresses: [String],
    dnsFakeIPEnabled: Bool = true,
    fakeIPRange: String = Self.defaultFakeIPRange,
    systemDNSOverrideEnabled: Bool = true,
    systemDNSServers: [String] = Self.defaultSystemDNSServers,
    dns: TunDNSSettings = .default,
    congestionController: TunCongestionController? = nil
  ) {
    self.stack = stack
    self.congestionController = congestionController
    self.device = device
    self.autoRoute = autoRoute
    self.strictRoute = strictRoute
    self.autoDetectInterface = autoDetectInterface
    self.dnsHijack = dnsHijack
    self.mtu = mtu
    self.routeExcludeAddresses = NetworkExtensionRoutingSettings.normalizedRouteExcludeCIDRs(routeExcludeAddresses)
    self.dnsFakeIPEnabled = dnsFakeIPEnabled
    self.fakeIPRange = fakeIPRange.trimmingCharacters(in: .whitespacesAndNewlines)
    self.systemDNSOverrideEnabled = systemDNSOverrideEnabled
    self.systemDNSServers = NetworkExtensionRoutingSettings.normalizedDNSServerInputs(systemDNSServers)
    self.dns = dns
  }

  static let `default` = TunSettings(
    stack: .mixed,
    device: defaultDevice,
    autoRoute: true,
    strictRoute: false,
    autoDetectInterface: true,
    dnsHijack: defaultDNSHijack,
    mtu: defaultMTU,
    routeExcludeAddresses: [],
    dnsFakeIPEnabled: true,
    fakeIPRange: defaultFakeIPRange,
    systemDNSOverrideEnabled: true,
    systemDNSServers: defaultSystemDNSServers,
    dns: .default
  )

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      stack: container.decodeDefault(TunStack.self, forKey: .stack, default: defaults.stack),
      device: container.decodeDefault(String.self, forKey: .device, default: defaults.device),
      autoRoute: container.decodeDefault(Bool.self, forKey: .autoRoute, default: defaults.autoRoute),
      strictRoute: container.decodeDefault(Bool.self, forKey: .strictRoute, default: defaults.strictRoute),
      autoDetectInterface: container.decodeDefault(
        Bool.self,
        forKey: .autoDetectInterface,
        default: defaults.autoDetectInterface
      ),
      dnsHijack: container.decodeDefault([String].self, forKey: .dnsHijack, default: defaults.dnsHijack),
      mtu: container.decodeDefault(Int.self, forKey: .mtu, default: defaults.mtu),
      routeExcludeAddresses: container.decodeDefault(
        [String].self,
        forKey: .routeExcludeAddresses,
        default: defaults.routeExcludeAddresses
      ),
      dnsFakeIPEnabled: container.decodeDefault(
        Bool.self,
        forKey: .dnsFakeIPEnabled,
        default: defaults.dnsFakeIPEnabled
      ),
      fakeIPRange: container.decodeDefault(String.self, forKey: .fakeIPRange, default: defaults.fakeIPRange),
      systemDNSOverrideEnabled: container.decodeDefault(
        Bool.self,
        forKey: .systemDNSOverrideEnabled,
        default: defaults.systemDNSOverrideEnabled
      ),
      systemDNSServers: container.decodeDefault(
        [String].self,
        forKey: .systemDNSServers,
        default: defaults.systemDNSServers
      ),
      dns: container.decodeDefault(
        TunDNSSettings.self,
        forKey: .dns,
        default: defaults.dns
      ),
      congestionController: container.decodeDefault(
        TunCongestionController?.self,
        forKey: .congestionController,
        default: nil
      )
    )
  }

  var normalizedDevice: String {
    let trimmed = device.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? Self.defaultDevice : trimmed
  }

  var normalizedDNSHijack: [String] {
    normalizedList(dnsHijack, fallback: Self.defaultDNSHijack)
  }

  var normalizedRouteExcludeAddresses: [String] {
    Self.normalizedRouteExcludeCIDRs(routeExcludeAddresses)
  }

  var normalizedMTU: Int {
    min(max(mtu, 576), 9_000)
  }

  var normalizedFakeIPRange: String {
    Self.isValidRouteExcludeCIDR(fakeIPRange)
      ? fakeIPRange.trimmingCharacters(in: .whitespacesAndNewlines)
      : Self.defaultFakeIPRange
  }

  var effectiveSystemDNSServers: [String] {
    let normalized = NetworkExtensionRoutingSettings.normalizedDNSServers(systemDNSServers)
    return normalized.isEmpty ? Self.defaultSystemDNSServers : normalized
  }

  var validationError: String? {
    if dnsFakeIPEnabled, !Self.isValidRouteExcludeCIDR(fakeIPRange) {
      return "Invalid TUN fake-ip range: \(fakeIPRange)"
    }
    if systemDNSOverrideEnabled, let invalid = systemDNSServers.first(where: { !NetworkExtensionRoutingSettings.isValidDNSServer($0) }) {
      return "Invalid TUN system DNS server: \(invalid)"
    }
    if let dnsValidationError = dns.validationError {
      return dnsValidationError
    }
    if let invalid = routeExcludeAddresses.first(where: { !Self.isValidRouteExcludeCIDR($0) }) {
      return "Invalid TUN route exclude CIDR: \(invalid)"
    }
    return nil
  }

  static func isValidRouteExcludeCIDR(_ value: String) -> Bool {
    (try? NetworkExtensionRouteCIDR(value)) != nil
  }

  static func normalizedRouteExcludeCIDRs(_ values: [String]) -> [String] {
    NetworkExtensionRoutingSettings.normalizedRouteExcludeCIDRs(values).filter(isValidRouteExcludeCIDR)
  }

  private func normalizedList(_ values: [String], fallback: [String]) -> [String] {
    let normalized = SystemProxySettings.normalizedBypassDomains(values)
    return normalized.isEmpty ? fallback : normalized
  }
}

enum TunHelperPreparationState: Equatable, Sendable {
  case idle
  case checking
  case registered(String)
  case ready
  case requiresApproval(String)
  case notBootstrapped(String)
  case failed(String)

  var isReady: Bool {
    if case .ready = self { return true }
    return false
  }

  var allowsStartAttempt: Bool {
    switch self {
    case .registered, .ready:
      return true
    case .idle, .checking, .requiresApproval, .notBootstrapped, .failed:
      return false
    }
  }

  var isFailure: Bool {
    switch self {
    case .notBootstrapped, .failed:
      return true
    default:
      return false
    }
  }

  var shouldPollForApproval: Bool {
    switch self {
    case .requiresApproval:
      return true
    default:
      return false
    }
  }

  var message: String {
    switch self {
    case .idle:
      return String(localized: "TUN helper needs preparation before Start is available.")
    case .checking:
      return String(localized: "Preparing the TUN helper with macOS.")
    case let .registered(message):
      return message
    case .ready:
      return String(localized: "TUN helper is ready.")
    case let .requiresApproval(message),
         let .notBootstrapped(message),
         let .failed(message):
      return message
    }
  }
}

struct LaunchSettings: Equatable {
  var launchAtLogin: Bool
  var silentStart: Bool
  var statusMessage: String

  static let `default` = LaunchSettings(
    launchAtLogin: false,
    silentStart: false,
    statusMessage: String(localized: "Launch at login is not registered.")
  )
}

enum GlobalShortcutAction: String, CaseIterable, Codable, Identifiable, Sendable {
  case startStop
  case start
  case stop
  case restart
  case ruleMode
  case globalMode
  case directMode
  case toggleSystemProxy
  case systemProxyRouting
  case tunRouting
  case neProxyRouting
  case updateAllSubscriptions
  case applyCurrentNetworkPolicy
  case openMainWindow

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .startStop:
      String(localized: "Start / Stop Core")
    case .start:
      String(localized: "Start Core")
    case .stop:
      String(localized: "Stop Core")
    case .restart:
      String(localized: "Restart Core")
    case .ruleMode:
      String(localized: "Rule Mode")
    case .globalMode:
      String(localized: "Global Mode")
    case .directMode:
      String(localized: "Direct Mode")
    case .toggleSystemProxy:
      String(localized: "Toggle System Proxy")
    case .systemProxyRouting:
      String(localized: "System Proxy Routing")
    case .tunRouting:
      String(localized: "TUN Routing")
    case .neProxyRouting:
      String(localized: "NE Proxy Routing")
    case .updateAllSubscriptions:
      String(localized: "Update All Subscriptions")
    case .applyCurrentNetworkPolicy:
      String(localized: "Apply Current Network Policy")
    case .openMainWindow:
      String(localized: "Open Main Window")
    }
  }

  var symbolName: String {
    switch self {
    case .startStop:
      "power"
    case .start:
      "play.fill"
    case .stop:
      "stop.fill"
    case .restart:
      "arrow.clockwise"
    case .ruleMode:
      "list.bullet.rectangle"
    case .globalMode:
      "globe"
    case .directMode:
      "arrow.right.circle"
    case .toggleSystemProxy:
      "network.badge.shield.half.filled"
    case .systemProxyRouting:
      ProxyRoutingMode.systemProxy.symbolName
    case .tunRouting:
      ProxyRoutingMode.tun.symbolName
    case .neProxyRouting:
      ProxyRoutingMode.neProxy.symbolName
    case .updateAllSubscriptions:
      "arrow.triangle.2.circlepath"
    case .applyCurrentNetworkPolicy:
      "wifi.router"
    case .openMainWindow:
      "macwindow"
    }
  }

  static func clashXAction(for key: String) -> GlobalShortcutAction? {
    let normalized = key
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: "_", with: "")
      .replacingOccurrences(of: " ", with: "")
      .lowercased()
    if normalized.contains("togglesystemproxy") || normalized.contains("systemproxy") {
      return .toggleSystemProxy
    }
    if normalized.contains("toggleproxy") || normalized.contains("startstop") {
      return .startStop
    }
    if normalized.contains("restart") || normalized.contains("reload") {
      return .restart
    }
    if normalized.contains("start") {
      return .start
    }
    if normalized.contains("stop") {
      return .stop
    }
    if normalized.contains("rule") {
      return .ruleMode
    }
    if normalized.contains("global") {
      return .globalMode
    }
    if normalized.contains("direct") {
      return .directMode
    }
    if normalized.contains("tun") {
      return .tunRouting
    }
    if normalized.contains("neproxy") || normalized.contains("networkextension") {
      return .neProxyRouting
    }
    if normalized.contains("update") || normalized.contains("subscription") || normalized.contains("refresh") {
      return .updateAllSubscriptions
    }
    return nil
  }
}

enum GlobalShortcutModifier: String, CaseIterable, Codable, Identifiable, Sendable {
  case command
  case option
  case control
  case shift

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .command: "Command"
    case .option: "Option"
    case .control: "Control"
    case .shift: "Shift"
    }
  }

  var glyph: String {
    switch self {
    case .command: "⌘"
    case .option: "⌥"
    case .control: "⌃"
    case .shift: "⇧"
    }
  }
}

struct GlobalShortcutBinding: Codable, Equatable, Identifiable, Sendable {
  var action: GlobalShortcutAction
  var shortcut: KeyboardShortcutDescriptor?
  var enabled: Bool

  var id: GlobalShortcutAction { action }

  init(
    action: GlobalShortcutAction,
    shortcut: KeyboardShortcutDescriptor? = nil,
    enabled: Bool = false
  ) {
    self.action = action
    self.shortcut = shortcut
    self.enabled = enabled
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    action = try container.decode(GlobalShortcutAction.self, forKey: .action)
    // A shortcut an older build stored but this one cannot map clears just this binding,
    // rather than failing the decode and taking every other shortcut down with it.
    shortcut = (try? container.decodeIfPresent(KeyboardShortcutDescriptor.self, forKey: .shortcut)) ?? nil
    enabled = container.decodeDefault(Bool.self, forKey: .enabled, default: false) && shortcut != nil
  }

  var validationError: String? {
    guard enabled else { return nil }
    guard let shortcut else {
      return String(localized: "Shortcut is enabled but not set.")
    }
    if shortcut.modifiers.count == 1, shortcut.modifiers.contains(.command) {
      return String(localized: "Use at least one modifier besides Command for global shortcuts.")
    }
    return nil
  }
}

struct GlobalShortcutSettings: Codable, Equatable, Sendable {
  var bindings: [GlobalShortcutBinding]

  init(bindings: [GlobalShortcutBinding] = []) {
    self.bindings = bindings
  }

  static let `default` = GlobalShortcutSettings()

  var mergedBindings: [GlobalShortcutBinding] {
    GlobalShortcutAction.allCases.map { action in
      bindings.first { $0.action == action } ?? GlobalShortcutBinding(action: action)
    }
  }

  var enabledBindings: [GlobalShortcutBinding] {
    mergedBindings.filter { $0.enabled && $0.shortcut != nil && $0.validationError == nil }
  }

  /// The actions sharing each over-subscribed shortcut. Deliberately names actions rather
  /// than the key combination: backup validation runs off the main actor, and rendering a
  /// key code as characters has to ask the current keyboard layout, which is main-actor work.
  var conflictDescriptions: [String] {
    let grouped = Dictionary(grouping: enabledBindings) { $0.shortcut?.identity ?? "" }
    return grouped.compactMap { _, bindings in
      guard bindings.count > 1 else { return nil }
      return bindings.map(\.action.displayName).joined(separator: ", ")
    }
    .sorted()
  }

  var validationError: String? {
    if let bindingError = mergedBindings.compactMap(\.validationError).first {
      return bindingError
    }
    if let conflict = conflictDescriptions.first {
      return String(format: String(localized: "Shortcut conflict: %@"), conflict)
    }
    return nil
  }

  mutating func set(_ shortcut: KeyboardShortcutDescriptor?, for action: GlobalShortcutAction, enabled: Bool? = nil) {
    var bindings = mergedBindings
    guard let index = bindings.firstIndex(where: { $0.action == action }) else { return }
    bindings[index].shortcut = shortcut
    if let enabled {
      bindings[index].enabled = enabled
    } else if shortcut == nil {
      bindings[index].enabled = false
    }
    self.bindings = bindings
  }
}

struct MigratedShortcutBinding: Codable, Equatable, Identifiable, Sendable {
  var id: String { "\(sourceKey):\(action.rawValue):\(shortcut.identity)" }
  var sourceKey: String
  var action: GlobalShortcutAction
  var shortcut: KeyboardShortcutDescriptor
}

struct CoreAPIEndpoint: Codable, Equatable, Sendable {
  var host: String
  var port: Int
  var secret: String

  var baseURL: URL {
    get throws {
      let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
      let authorityHost = Self.authorityHost(for: normalizedHost)
      let urlString = "http://\(authorityHost):\(port)"
      guard !normalizedHost.isEmpty,
            (1...65_535).contains(port),
            let url = URL(string: urlString),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme == "http",
            let componentHost = components.host,
            !componentHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        throw MihomoAPIClient.ClientError.invalidURL(urlString)
      }
      return url
    }
  }

  private static func authorityHost(for host: String) -> String {
    guard host.contains(":"),
          !host.hasPrefix("["),
          !host.hasSuffix("]")
    else {
      return host
    }
    return "[\(host)]"
  }
}

enum CoreStatus: Equatable, Sendable {
  case stopped
  case starting
  case running(version: String?)
  case crashed(message: String)
  case restarting

  var displayName: String {
    switch self {
    case .stopped: String(localized: "Stopped")
    case .starting: String(localized: "Starting")
    case .running: String(localized: "Running")
    case .crashed: String(localized: "Crashed")
    case .restarting: String(localized: "Restarting")
    }
  }
}

struct ProxyNode: Identifiable, Codable, Equatable, Sendable {
  var id: String {
    [
      providerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
      name,
    ]
    .compactMap(\.self)
    .joined(separator: "::")
  }

  var name: String
  var type: String
  var delay: Int?
  var isSelectable: Bool
  var serverHost: String?
  var serverPort: Int?
  var providerName: String?
  var udpSupported: Bool?
  var tfoSupported: Bool?
  var xudpSupported: Bool?
  var delayState: ProxyDelayState

  private enum CodingKeys: String, CodingKey {
    case name
    case type
    case delay
    case isSelectable
    case serverHost
    case serverPort
    case providerName
    case udpSupported
    case tfoSupported
    case xudpSupported
    case delayState
  }

  init(
    name: String,
    type: String,
    delay: Int?,
    isSelectable: Bool,
    serverHost: String? = nil,
    serverPort: Int? = nil,
    providerName: String? = nil,
    udpSupported: Bool? = nil,
    tfoSupported: Bool? = nil,
    xudpSupported: Bool? = nil,
    delayState: ProxyDelayState? = nil
  ) {
    self.name = name
    self.type = type
    self.delay = delay
    self.isSelectable = isSelectable
    self.serverHost = serverHost
    self.serverPort = serverPort
    self.providerName = providerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.udpSupported = udpSupported
    self.tfoSupported = tfoSupported
    self.xudpSupported = xudpSupported
    self.delayState = delayState ?? delay.map(ProxyDelayState.measured) ?? .unknown
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let delay = try container.decodeIfPresent(Int.self, forKey: .delay)
    try self.init(
      name: container.decode(String.self, forKey: .name),
      type: container.decode(String.self, forKey: .type),
      delay: delay,
      isSelectable: container.decode(Bool.self, forKey: .isSelectable),
      serverHost: container.decodeIfPresent(String.self, forKey: .serverHost),
      serverPort: container.decodeIfPresent(Int.self, forKey: .serverPort),
      providerName: container.decodeIfPresent(String.self, forKey: .providerName),
      udpSupported: container.decodeIfPresent(Bool.self, forKey: .udpSupported),
      tfoSupported: container.decodeIfPresent(Bool.self, forKey: .tfoSupported),
      xudpSupported: container.decodeIfPresent(Bool.self, forKey: .xudpSupported),
      delayState: container.decodeIfPresent(ProxyDelayState.self, forKey: .delayState)
    )
  }

  var resolvedDelayState: ProxyDelayState {
    if case .unknown = delayState, let delay {
      return .measured(delay)
    }
    return delayState
  }

  /// `false` for reserved outbounds whose delay probe always fails (REJECT / PASS and friends).
  /// They are still selectable — you can point a group at REJECT — they just cannot be measured,
  /// so delay testing skips them instead of recording a guaranteed 503 as a node failure.
  var supportsDelayTesting: Bool {
    MihomoBuiltInProxy.supportsDelayTesting(name: name, type: type)
  }

  var endpointSummary: String? {
    guard let host = serverHost?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
      return nil
    }
    if let serverPort {
      return "\(host):\(serverPort)"
    }
    return host
  }

  var capabilityLabels: [String] {
    var labels: [String] = []
    if udpSupported == true {
      labels.append("UDP")
    }
    if tfoSupported == true {
      labels.append("TFO")
    }
    if xudpSupported == true {
      labels.append("XUDP")
    }
    return labels
  }
}

enum MihomoBuiltInProxy {
  static func type(for name: String) -> String? {
    switch name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
    case "DIRECT":
      return "direct"
    case "REJECT", "REJECT-DROP":
      return "reject"
    case "PASS":
      return "pass"
    case "PASS-RULE":
      return "pass-rule"
    case "COMPATIBLE":
      return "compatible"
    default:
      return nil
    }
  }

  /// Reserved outbounds that can never answer `/proxies/<name>/delay`: they have no dialer to
  /// probe with, so mihomo always replies `503 {"message":"An error occurred in the delay test"}`
  /// — the same response a genuinely dead node gives, which is why they have to be excluded by
  /// identity rather than by inspecting the failure.
  ///
  /// Verified against the bundled core (v1.19.29): `REJECT`, `REJECT-DROP`, `PASS` and `PASS-RULE`
  /// return 503, while `DIRECT` and `COMPATIBLE` return a real measurement — so only the four
  /// below are excluded. `GLOBAL` (a selector) is probeable too and stays testable.
  private static let nonProbeableNames: Set<String> = ["REJECT", "REJECT-DROP", "PASS", "PASS-RULE"]

  /// The same outbounds keyed by the `type` mihomo reports (`Reject`, `RejectDrop`, `Pass`,
  /// `PassRule`) and by the lowercased types `type(for:)` synthesizes for profile-preview nodes.
  /// Separators are stripped before the lookup so both spellings collapse onto one entry.
  private static let nonProbeableTypes: Set<String> = ["REJECT", "REJECTDROP", "PASS", "PASSRULE"]

  /// Whether a delay probe against this proxy can produce a meaningful result.
  static func supportsDelayTesting(name: String, type: String) -> Bool {
    let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    if nonProbeableNames.contains(normalizedName) {
      return false
    }
    let normalizedType = type
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .uppercased()
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: "_", with: "")
    return !nonProbeableTypes.contains(normalizedType)
  }
}

struct ProxyGroup: Identifiable, Codable, Equatable, Sendable {
  var id: String { name }
  var name: String
  var type: String
  var selected: String?
  var nodes: [ProxyNode]

  func displayedSelectionName(isCoreRunning: Bool) -> String? {
    if let selected, !selected.isEmpty { return selected }
    guard !isCoreRunning else { return nil }
    return nodes.first(where: \.isSelectable)?.name
  }

  var allowsManualProxySelection: Bool {
    let normalizedType = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalizedType == "select" || normalizedType == "selector"
  }
}

struct MenuBarPinnedGroupSettings: Codable, Equatable, Sendable {
  static let maximumPinnedGroups = 3

  var groupNames: [String]

  init(groupNames: [String] = []) {
    self.groupNames = Self.normalized(groupNames)
  }

  static let `default` = MenuBarPinnedGroupSettings()

  mutating func toggle(_ groupName: String) {
    let normalizedName = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedName.isEmpty else { return }
    if groupNames.contains(where: { $0.caseInsensitiveCompare(normalizedName) == .orderedSame }) {
      groupNames.removeAll { $0.caseInsensitiveCompare(normalizedName) == .orderedSame }
    } else {
      groupNames = Self.normalized(groupNames + [normalizedName])
    }
  }

  func contains(_ groupName: String) -> Bool {
    groupNames.contains { $0.caseInsensitiveCompare(groupName) == .orderedSame }
  }

  static func normalized(_ groupNames: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for groupName in groupNames {
      let trimmed = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let key = trimmed.lowercased()
      guard seen.insert(key).inserted else { continue }
      result.append(trimmed)
      if result.count == maximumPinnedGroups { break }
    }
    return result
  }
}

/// Where a connection's domain came from — or the fact that it never had one.
///
/// Measured against the bundled core (v1.19.29) over the mixed inbound on 2026-08-15:
///
/// | case | `host` | `sniffHost` | `destinationIP` | `remoteDestination` |
/// | --- | --- | --- | --- | --- |
/// | the client named the destination | `example.com` | *(empty)* | *(empty)* | `172.66.147.243` |
/// | sniffed, `override-destination: true` | `example.com` | `example.com` | *(empty)* | `104.20.23.154` |
/// | sniffed, `override-destination: false` | *(empty)* | `example.com` | `172.66.147.243` | `172.66.147.243` |
/// | no domain, sniffer off | *(empty)* | *(empty)* | `104.20.23.154` | `104.20.23.154` |
///
/// So `sniffHost` is an unambiguous marker of a recovered name, and `remoteDestination` is the only
/// field carrying the raw address in every case.
enum ConnectionDomainOrigin: String, Codable, Equatable, Sendable, CaseIterable {
  /// The client named the destination: an HTTP `CONNECT`, a SOCKS5 hostname, or a fake-IP lookup
  /// the core mapped back to its domain.
  case reported
  /// No domain reached the core, and the sniffer recovered one out of the traffic itself.
  case sniffed
  /// No domain, and none was recovered — every `DOMAIN`, `DOMAIN-SUFFIX`, `DOMAIN-KEYWORD` and
  /// `GEOSITE` rule is structurally unreachable for this connection (roadmap A1).
  case none
}

struct ConnectionSnapshot: Identifiable, Codable, Equatable, Sendable {
  var id: String
  var network: String
  /// `metadata.host` — the domain the core was handed. Empty for a connection opened to a bare IP.
  var reportedHost: String?
  /// `metadata.sniffHost` — the domain the sniffer recovered from the traffic. The core fills it
  /// only when sniffing supplied the name, which is what makes `ConnectionDomainOrigin` decidable.
  var sniffHost: String?
  var sourceIP: String?
  var sourcePort: Int?
  var destinationIP: String?
  /// `metadata.remoteDestination` — the address the core actually dials. `destinationIP` goes empty
  /// whenever a domain is in play, so this is the field that survives in every case.
  var remoteDestinationIP: String?
  var destinationPort: Int?
  var inboundPort: Int?
  var inboundName: String?
  var inboundUser: String?
  var dnsObservation: ConnectionDNSObservation?
  var neAttributedApp: String?
  var neAttributedAt: Date?
  var processName: String?
  var processPath: String?
  /// `metadata.dnsMode` (`normal`, `fake-ip`, `redir-host`) — how the name in front of this
  /// connection was resolved.
  var dnsMode: String?
  /// `metadata.specialProxy` — an inbound-pinned outbound, which bypasses rule matching entirely.
  var specialProxy: String?
  var upload: Int
  var download: Int
  var chain: [String]
  var rule: String?
  var rulePayload: String?
  var startedAt: Date?
  var lastSeenAt: Date?
  var endedAt: Date?

  init(
    id: String,
    network: String,
    host: String,
    sniffHost: String? = nil,
    sourceIP: String? = nil,
    sourcePort: Int? = nil,
    destinationIP: String? = nil,
    remoteDestinationIP: String? = nil,
    destinationPort: Int? = nil,
    inboundPort: Int? = nil,
    inboundName: String? = nil,
    inboundUser: String? = nil,
    processName: String? = nil,
    processPath: String? = nil,
    dnsMode: String? = nil,
    specialProxy: String? = nil,
    upload: Int,
    download: Int,
    chain: [String],
    rule: String?,
    rulePayload: String? = nil,
    startedAt: Date? = nil,
    lastSeenAt: Date? = nil,
    endedAt: Date? = nil
  ) {
    self.id = id
    self.network = network
    reportedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.sniffHost = sniffHost?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.sourceIP = sourceIP?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.sourcePort = sourcePort
    self.destinationIP = destinationIP?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.remoteDestinationIP = remoteDestinationIP?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.destinationPort = destinationPort
    self.inboundPort = inboundPort
    self.inboundName = inboundName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.inboundUser = inboundUser?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.processName = processName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.processPath = processPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.dnsMode = dnsMode?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.specialProxy = specialProxy?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.upload = upload
    self.download = download
    self.chain = chain
    self.rule = rule?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.rulePayload = rulePayload?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.startedAt = startedAt
    self.lastSeenAt = lastSeenAt
    self.endedAt = endedAt
  }

  /// Where the domain came from. A recovered name wins over a reported one because the core fills
  /// `sniffHost` only when sniffing supplied it — including the `force-domain` case, where the
  /// sniffed name deliberately replaces one the client did send.
  var domainOrigin: ConnectionDomainOrigin {
    if sniffedDomain != nil { return .sniffed }
    return reportedDomain == nil ? .none : .reported
  }

  /// The domain the rules could match on, or `nil` when this connection never carried one.
  var domain: String? { sniffedDomain ?? reportedDomain }

  /// The raw destination address, wherever the core put it. A bare IP reported as the host is an
  /// address, not a domain, so it is read here rather than by `domain`.
  var destinationIPAddress: String? {
    if let destinationIP { return destinationIP }
    if let remoteDestinationIP { return remoteDestinationIP }
    return literalHostAddress
  }

  /// An IP literal in `metadata.host` is not a domain — `DOMAIN-SUFFIX` cannot match it either — so
  /// counting it as one would hide exactly the case `ConnectionDomainOrigin` exists to expose.
  private var reportedDomain: String? {
    guard let reportedHost, QuickRuleHostClassifier.classify(reportedHost) == .domain else { return nil }
    return reportedHost
  }

  private var sniffedDomain: String? {
    guard let sniffHost, QuickRuleHostClassifier.classify(sniffHost) == .domain else { return nil }
    return sniffHost
  }

  private var literalHostAddress: String? {
    guard let reportedHost, QuickRuleHostClassifier.classify(reportedHost) != .domain else { return nil }
    return reportedHost
  }

  var neAttributionSource: String? {
    guard neAttributedApp != nil else { return nil }
    return [DiagnosticFactSource.simulation.title, inboundName, neAttributedAt?.formatted(date: .abbreviated, time: .standard)].compactMap(\.self).joined(separator: " · ")
  }

  var appDisplayName: String {
    if let neAttributedApp { return String(format: String(localized: "Attributed via NE: %@"), neAttributedApp) }
    return processName ?? processPath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "-"
  }

  /// The Connections table has always shown the destination IP for a connection with no domain.
  /// That fallback is kept — but as a presentation choice made above the model, instead of a fact
  /// the decoder destroyed before anything downstream could see it (roadmap A1a).
  var host: String { domain ?? destinationIPAddress ?? "" }

  var sourceAddress: String {
    Self.endpointLabel(host: sourceIP, port: sourcePort)
  }

  /// Prefers the address over the domain: with a domain in play the core empties `destinationIP` and
  /// keeps the address in `remoteDestination`, so before A1a this column simply repeated the host.
  var destinationAddress: String {
    Self.endpointLabel(host: destinationIPAddress ?? domain, port: destinationPort)
  }

  var ruleSummary: String {
    [rule, rulePayload].compactMap(\.self).joined(separator: " ")
  }

  /// Mihomo reports `chains` outbound-first: the node that actually dials, then each group that
  /// picked it, ending with the group the rule named (`["JP 01", "Auto", "Proxy"]`). Read it through
  /// these three rather than `chain.first`, which is the node, not the policy.
  var exitNode: String? {
    chain.first?.nonEmptyTrimmed
  }

  /// What the rule named: the outermost group, or the node itself when the rule targets one directly.
  var rulePolicy: String? {
    chain.last?.nonEmptyTrimmed
  }

  /// The groups traffic passes through between the rule and the exit node, rule's group first.
  /// Empty when the rule targets a node or a built-in outbound (`DIRECT`, `REJECT`) directly.
  var policyGroups: [String] {
    chain.dropFirst().reversed().compactMap(\.nonEmptyTrimmed)
  }

  func usesDifferentProxy(than selected: String, in group: String) -> Bool {
    zip(chain, chain.dropFirst()).contains { $0 != selected && $1 == group }
  }

  /// "Proxy → Auto → JP 01", in the order the traffic takes.
  var routeSummary: String {
    (policyGroups + [exitNode].compactMap(\.self)).joined(separator: " → ")
  }

  private static func endpointLabel(host: String?, port: Int?) -> String {
    guard let host, !host.isEmpty else { return "-" }
    guard let port else { return host }
    return "\(host):\(port)"
  }
}

struct ConnectionRecord: Identifiable, Codable, Equatable, Sendable {
  var id: String { snapshot.id }
  var snapshot: ConnectionSnapshot
  var isActive: Bool
}

struct RuntimeRule: Identifiable, Codable, Equatable, Sendable {
  var index: Int
  var type: String
  var payload: String
  var policy: String
  var providerName: String?
  var raw: String

  var id: String {
    "\(index):\(type):\(payload):\(policy)"
  }

  init(
    index: Int,
    type: String,
    payload: String,
    policy: String,
    providerName: String? = nil,
    raw: String? = nil
  ) {
    self.index = index
    self.type = type
    self.payload = payload
    self.policy = policy
    self.providerName = providerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.raw = raw ?? [type, payload, policy].filter { !$0.isEmpty }.joined(separator: ",")
  }
}

enum RuntimeRuleSource: String, Codable, Equatable, Sendable {
  case globalPrepend
  case profilePrepend
  case runtimeSnippetPrepend
  case runtimeProfile
  case profileAppend
  case globalAppend
  case runtimeSnippetAppend

  var displayName: String {
    switch self {
    case .globalPrepend:
      return String(localized: "Global before profile")
    case .profilePrepend:
      return String(localized: "Profile before rules")
    case .runtimeSnippetPrepend:
      return String(localized: "Snippet before rules")
    case .runtimeProfile:
      return String(localized: "Runtime profile")
    case .profileAppend:
      return String(localized: "Profile after rules")
    case .globalAppend:
      return String(localized: "Global after profile")
    case .runtimeSnippetAppend:
      return String(localized: "Snippet after rules")
    }
  }
}

struct RuntimeRuleCandidate: Equatable, Sendable {
  var rule: RuntimeRule
  var source: RuntimeRuleSource
}

enum RuntimeRuleCandidateBuilder {
  static func runtimeCandidates(runtimeRules: [RuntimeRule]) -> [RuntimeRuleCandidate] {
    runtimeRules.enumerated().map { offset, rule in
      var runtimeRule = rule
      runtimeRule.index = offset + 1
      return RuntimeRuleCandidate(rule: runtimeRule, source: .runtimeProfile)
    }
  }

  static func candidates(
    globalOverlay: RuleOverlaySettings,
    profileOverlay: RuleOverlaySettings,
    snippetOverlay: RuleOverlaySettings,
    runtimeRules: [RuntimeRule]
  ) -> [RuntimeRuleCandidate] {
    let combinedOverlay = globalOverlay
      .combined(withProfileOverlay: profileOverlay)
      .combined(withRuntimeSnippetOverlay: snippetOverlay)
    var candidates: [RuntimeRuleCandidate] = []
    var index = 1

    appendRuntimeRules(globalOverlay.runtimePrependRules, source: .globalPrepend, to: &candidates, nextIndex: &index)
    appendRuntimeRules(profileOverlay.runtimePrependRules, source: .profilePrepend, to: &candidates, nextIndex: &index)
    appendRuntimeRules(snippetOverlay.runtimePrependRules, source: .runtimeSnippetPrepend, to: &candidates, nextIndex: &index)

    let disabled = RuleDisableFilter(combinedOverlay)
    for rule in runtimeRules where !disabled.matches(rule.raw) {
      var runtimeRule = rule
      runtimeRule.index = index
      candidates.append(RuntimeRuleCandidate(rule: runtimeRule, source: .runtimeProfile))
      index += 1
    }

    appendRuntimeRules(profileOverlay.runtimeAppendRules, source: .profileAppend, to: &candidates, nextIndex: &index)
    appendRuntimeRules(globalOverlay.runtimeAppendRules, source: .globalAppend, to: &candidates, nextIndex: &index)
    appendRuntimeRules(snippetOverlay.runtimeAppendRules, source: .runtimeSnippetAppend, to: &candidates, nextIndex: &index)
    return candidates
  }

  private static func appendRuntimeRules(
    _ rawRules: [String],
    source: RuntimeRuleSource,
    to candidates: inout [RuntimeRuleCandidate],
    nextIndex: inout Int
  ) {
    for rawRule in rawRules {
      let rule = RuntimeRuleParser.parse(raw: rawRule, index: nextIndex)
      candidates.append(RuntimeRuleCandidate(rule: rule, source: source))
      nextIndex += 1
    }
  }
}

enum RuntimeRuleParser {
  static func parse(raw: String, index: Int, providerName: String? = nil) -> RuntimeRule {
    let components = topLevelComponents(in: raw)
    let type = components.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let normalizedType = type.uppercased()
    let payload: String
    let policy: String

    if normalizedType == "MATCH" {
      payload = ""
      policy = components.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    } else {
      payload = normalizedPayload(
        components.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      )
      policy = components.dropFirst(2).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    return RuntimeRule(
      index: index,
      type: type,
      payload: payload,
      policy: policy,
      providerName: providerName,
      raw: raw
    )
  }

  private static func normalizedPayload(_ payload: String) -> String {
    var payload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
    if payload.hasPrefix("("), payload.hasSuffix(")") {
      payload.removeFirst()
      payload.removeLast()
      payload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return payload
  }

  private static func topLevelComponents(in raw: String) -> [String] {
    var components: [String] = []
    var current = ""
    var depth = 0
    for character in raw {
      switch character {
      case "," where depth == 0:
        components.append(current)
        current = ""
      case "(":
        depth += 1
        current.append(character)
      case ")":
        depth = max(0, depth - 1)
        current.append(character)
      default:
        current.append(character)
      }
    }
    components.append(current)
    return components
  }
}

struct RuleMatchSimulationInput: Equatable, Sendable {
  var destination: String
  var sourceIP: String
  var destinationPort: String
  var sourcePort: String
  var inboundPort: String
  var process: String

  init(
    destination: String = "",
    sourceIP: String = "",
    destinationPort: String = "",
    sourcePort: String = "",
    inboundPort: String = "",
    process: String = ""
  ) {
    self.destination = destination
    self.sourceIP = sourceIP
    self.destinationPort = destinationPort
    self.sourcePort = sourcePort
    self.inboundPort = inboundPort
    self.process = process
  }

  static func legacyTarget(_ target: String) -> RuleMatchSimulationInput {
    RuleMatchSimulationInput(destination: target, process: target)
  }

  var isEmpty: Bool {
    [destination, sourceIP, destinationPort, sourcePort, inboundPort, process]
      .allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }
}

enum RuleMatchSimulationOutcome: Equatable, Sendable {
  case matched(RuntimeRule)
  case mihomoOnly(String)
  case noMatch

  var title: String {
    switch self {
    case let .matched(rule):
      return String(format: String(localized: "Matched rule #%lld"), Int64(rule.index))
    case .mihomoOnly:
      return String(localized: "Reported by Mihomo")
    case .noMatch:
      return String(localized: "No local match")
    }
  }

  var detail: String {
    switch self {
    case let .matched(rule):
      return rule.raw
    case let .mihomoOnly(reason):
      return reason
    case .noMatch:
      return String(localized: "No supported local rule matched. Runtime provider and geodata rules may still match inside Mihomo.")
    }
  }
}

struct RuleMatchSimulationTrace: Equatable, Sendable {
  var outcome: RuleMatchSimulationOutcome
  var source: RuntimeRuleSource?
  var rule: RuntimeRule?
  var provider: String?
  var policy: String?
  var detail: String

  static let noMatch = RuleMatchSimulationTrace(
    outcome: .noMatch,
    source: nil,
    rule: nil,
    provider: nil,
    policy: nil,
    detail: String(localized: "No supported local rule matched. Runtime provider and geodata rules may still match inside Mihomo.")
  )

  var title: String {
    outcome.title
  }

  var sourceSummary: String {
    source?.displayName ?? String(localized: "None")
  }

  var ruleSummary: String {
    rule?.raw ?? "-"
  }

  var policySummary: String {
    policy?.nilIfEmpty ?? "-"
  }

  var providerSummary: String {
    provider?.nilIfEmpty ?? "-"
  }
}

/// Rule type names compared without their separators, because the same rule reaches this code under
/// two different spellings and only one of them is the config syntax.
///
/// A rule read back from a running core arrives as mihomo names it in `/rules` — `DomainSuffix`,
/// `IPCIDR`, `ProcessName` — while a rule composed from an overlay arrives as the config writes it,
/// `DOMAIN-SUFFIX`. Verified against the bundled core (v1.19.29): every multi-word type is reported
/// in camel case, and both `IP-CIDR` and `IP-CIDR6` collapse onto `IPCIDR`. Comparing the raw
/// uppercased strings therefore missed every hyphenated type whenever the core was up, which sent
/// address and process rules into a substring fallback that reported wrong matches.
enum RuntimeRuleTypeName {
  /// Both spellings of a type folded onto one token by dropping `-` and `_`.
  static func normalized(_ type: String) -> String {
    type
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .uppercased()
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: "_", with: "")
  }

  /// `normalized`, plus the collapse the core itself performs: an `IP-CIDR6` rule is reported as
  /// `IPCIDR`, so the two have to compare equal when identifying a rule across that boundary.
  static func canonical(_ type: String) -> String {
    let normalized = normalized(type)
    return normalized == "IPCIDR6" ? "IPCIDR" : normalized
  }
}

struct RuleMatchSimulator: Sendable {
  func simulate(target: String, rules: [RuntimeRule]) -> RuleMatchSimulationOutcome {
    simulate(
      input: .legacyTarget(target),
      candidateProvider: {
        rules.map { RuntimeRuleCandidate(rule: $0, source: .runtimeProfile) }
      }
    ).outcome
  }

  func simulate(input: RuleMatchSimulationInput, candidates: [RuntimeRuleCandidate]) -> RuleMatchSimulationTrace {
    simulate(input: input) {
      candidates
    }
  }

  func simulate(
    input: RuleMatchSimulationInput,
    candidateProvider: () -> [RuntimeRuleCandidate]
  ) -> RuleMatchSimulationTrace {
    guard !input.isEmpty else { return .noMatch }

    for candidate in candidatesInRuleOrder(candidateProvider()) {
      switch match(rule: candidate.rule, input: input) {
      case true:
        return RuleMatchSimulationTrace(
          outcome: .matched(candidate.rule),
          source: candidate.source,
          rule: candidate.rule,
          provider: provider(for: candidate.rule),
          policy: candidate.rule.policy,
          detail: candidate.rule.raw
        )
      case false:
        continue
      case nil:
        let reason = String(localized: "This rule type depends on provider, geodata, or runtime-only Mihomo matching.")
        return RuleMatchSimulationTrace(
          outcome: .mihomoOnly(reason),
          source: candidate.source,
          rule: candidate.rule,
          provider: provider(for: candidate.rule),
          policy: candidate.rule.policy,
          detail: reason
        )
      }
    }
    return .noMatch
  }

  private func candidatesInRuleOrder(_ candidates: [RuntimeRuleCandidate]) -> [RuntimeRuleCandidate] {
    for index in candidates.indices.dropFirst() {
      if candidates[candidates.index(before: index)].rule.index > candidates[index].rule.index {
        return candidates.sorted { $0.rule.index < $1.rule.index }
      }
    }
    return candidates
  }

  private func match(rule: RuntimeRule, input: RuleMatchSimulationInput) -> Bool? {
    let type = RuntimeRuleTypeName.normalized(rule.type)
    let payload = rule.payload.trimmingCharacters(in: .whitespacesAndNewlines)
    let destination = input.destination.trimmingCharacters(in: .whitespacesAndNewlines)
    let sourceIP = input.sourceIP.trimmingCharacters(in: .whitespacesAndNewlines)
    let process = input.process.trimmingCharacters(in: .whitespacesAndNewlines)
    switch type {
    case "DOMAIN":
      return destination.caseInsensitiveCompare(payload) == .orderedSame
    case "DOMAINSUFFIX":
      let lowerTarget = destination.lowercased()
      let lowerPayload = payload.lowercased()
      return lowerTarget == lowerPayload || lowerTarget.hasSuffix(".\(lowerPayload)")
    case "DOMAINKEYWORD":
      return destination.localizedCaseInsensitiveContains(payload)
    case "IPCIDR", "IPCIDR6":
      // The family is left open rather than pinned per case: the core reports a v6 rule as plain
      // `IPCIDR`, and the payload already carries its own family, which `matchCIDR` compares.
      return matchCIDR(payload: payload, target: destination, family: nil)
    case "SRCIPCIDR":
      return matchCIDR(payload: payload, target: sourceIP, family: nil)
    case "DSTPORT":
      return matchPort(payload: payload, input: input.destinationPort)
    case "SRCPORT":
      return matchPort(payload: payload, input: input.sourcePort)
    case "INPORT":
      return matchPort(payload: payload, input: input.inboundPort)
    case "PROCESSNAME":
      let processNameURL = URL(fileURLWithPath: process)
      let processName = processNameURL.lastPathComponent
      let processNameWithoutExtension = processNameURL.deletingPathExtension().lastPathComponent
      return process.caseInsensitiveCompare(payload) == .orderedSame
        || processName.caseInsensitiveCompare(payload) == .orderedSame
        || processNameWithoutExtension.caseInsensitiveCompare(payload) == .orderedSame
    case "PROCESSPATH":
      return process.caseInsensitiveCompare(payload) == .orderedSame
    case "PROCESSPATHREGEX":
      // Case-insensitive because the core matches this way: measured against v1.19.31, a pattern
      // spelled `probe app\.app` matched `/…/Probe App.app/…`. A pattern ICU cannot compile is
      // left to the core rather than reported as a miss.
      guard let regex = try? NSRegularExpression(pattern: payload, options: [.caseInsensitive]) else { return nil }
      return regex.firstMatch(in: process, range: NSRange(process.startIndex..., in: process)) != nil
    case "MATCH":
      return true
    case "GEOSITE", "GEOIP", "RULESET", "SUBRULE", "SRCGEOIP", "SRCIPASN",
         "SRCIPSUFFIX", "IPSUFFIX", "NETWORK", "PROCESSNAMEREGEX":
      // Decided inside Mihomo, or (NETWORK) keyed on a fact the simulation input does not carry.
      // Reported as such instead of being guessed at by the fallback below.
      return nil
    default:
      return destination.localizedCaseInsensitiveContains(payload)
    }
  }

  private func matchCIDR(
    payload: String,
    target: String,
    family: NetworkExtensionRouteCIDR.AddressFamily?
  ) -> Bool {
    guard let cidr = try? NetworkExtensionRouteCIDR(payload),
          family == nil || cidr.family == family
    else {
      return false
    }

    switch cidr.family {
    case .ipv4:
      guard let targetValue = ipv4Value(target),
            let cidrValue = ipv4Value(cidr.address)
      else {
        return false
      }
      let mask: UInt32 = cidr.prefix == 0 ? 0 : UInt32.max << UInt32(32 - cidr.prefix)
      return targetValue & mask == cidrValue & mask
    case .ipv6:
      guard let targetBytes = ipv6Bytes(target),
            let cidrBytes = ipv6Bytes(cidr.address)
      else {
        return false
      }
      return ipv6(targetBytes, matches: cidrBytes, prefix: cidr.prefix)
    }
  }

  private func matchPort(payload: String, input: String) -> Bool {
    guard let port = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)),
          (1...65_535).contains(port)
    else {
      return false
    }
    let parts = payload
      .split(separator: "-", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard parts.count == 1 || parts.count == 2,
          let first = Int(parts[0]),
          (1...65_535).contains(first)
    else {
      return false
    }
    if parts.count == 1 {
      return port == first
    }
    guard let last = Int(parts[1]),
          (1...65_535).contains(last)
    else {
      return false
    }
    return first <= port && port <= last
  }

  private func provider(for rule: RuntimeRule) -> String? {
    if let provider = rule.providerName?.nilIfEmpty {
      return provider
    }
    if rule.type.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("RULE-SET") == .orderedSame {
      return rule.payload.nilIfEmpty
    }
    return nil
  }

  private func ipv4Value(_ value: String) -> UInt32? {
    var address = in_addr()
    let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let result = normalized.withCString { inet_pton(AF_INET, $0, &address) }
    guard result == 1 else { return nil }
    return UInt32(bigEndian: address.s_addr)
  }

  private func ipv6Bytes(_ value: String) -> [UInt8]? {
    var address = in6_addr()
    let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let result = normalized.withCString { inet_pton(AF_INET6, $0, &address) }
    guard result == 1 else { return nil }
    return withUnsafeBytes(of: address) { Array($0) }
  }

  private func ipv6(_ lhs: [UInt8], matches rhs: [UInt8], prefix: Int) -> Bool {
    guard lhs.count == 16, rhs.count == 16 else { return false }
    var remainingBits = prefix
    for index in 0..<16 {
      if remainingBits >= 8 {
        guard lhs[index] == rhs[index] else { return false }
        remainingBits -= 8
      } else if remainingBits > 0 {
        let mask = UInt8.max << UInt8(8 - remainingBits)
        return lhs[index] & mask == rhs[index] & mask
      } else {
        return true
      }
    }
    return true
  }
}

struct RuleExplanation: Equatable, Sendable {
  var connectionID: ConnectionSnapshot.ID
  var target: String
  var simulationInput: RuleMatchSimulationInput
  var reportedRule: String?
  var reportedRulePayload: String?
  var chosenPolicy: String?
  var localOutcome: RuleMatchSimulationOutcome
  var ruleCount: Int

  var reportedRuleSummary: String {
    [reportedRule, reportedRulePayload].compactMap(\.self).joined(separator: " ")
  }

  var chosenPolicySummary: String {
    if let chosenPolicy, !chosenPolicy.isEmpty {
      return chosenPolicy
    }
    return String(localized: "Unknown")
  }

  var localSummary: String {
    "\(localOutcome.title): \(localOutcome.detail)"
  }
}

struct RoutingSimulationRequest: Identifiable, Equatable, Sendable {
  var id: UUID
  var connectionID: ConnectionSnapshot.ID
  var target: String
  var input: RuleMatchSimulationInput
  var explanation: RuleExplanation
  /// Whether domain rules could see the connection this request came from (roadmap A1c). Carried
  /// with the hand-off, like `explanation`: Routing is reasoning about the connection as it was when
  /// the user clicked through, and the connection itself may already have closed.
  var domainVerdict: SnifferDiagnosticsSnapshot?

  init(
    id: UUID = UUID(),
    connectionID: ConnectionSnapshot.ID,
    target: String,
    input: RuleMatchSimulationInput? = nil,
    explanation: RuleExplanation,
    domainVerdict: SnifferDiagnosticsSnapshot? = nil
  ) {
    self.id = id
    self.connectionID = connectionID
    self.target = target
    self.input = input ?? .legacyTarget(target)
    self.explanation = explanation
    self.domainVerdict = domainVerdict
  }
}

struct RuleExplanationBuilder: Sendable {
  private let simulator = RuleMatchSimulator()

  func explanation(for connection: ConnectionSnapshot, rules: [RuntimeRule]) -> RuleExplanation {
    let inputs = simulationInputs(for: connection)
    let fallbackInput = inputs.first ?? RuleMatchSimulationInput(destination: connection.host)
    let ruleCandidates = RuntimeRuleCandidateBuilder.runtimeCandidates(runtimeRules: rules)
    let evaluated = inputs.map { input in
      (input: input, outcome: simulator.simulate(input: input, candidates: ruleCandidates).outcome)
    }
    let selected = selectedEvaluation(from: evaluated)
      ?? (
        input: fallbackInput,
        outcome: simulator.simulate(input: fallbackInput, candidates: ruleCandidates).outcome
      )
    let matchedPolicy: String?
    switch selected.outcome {
    case let .matched(rule):
      matchedPolicy = rule.policy
    case .mihomoOnly, .noMatch:
      // The policy the core's own rule chose, i.e. the end of the outbound-first chain — not
      // `chain.first`, which is the exit node a group picked.
      matchedPolicy = connection.rulePolicy
    }
    return RuleExplanation(
      connectionID: connection.id,
      target: Self.targetSummary(for: selected.input),
      simulationInput: selected.input,
      reportedRule: connection.rule,
      reportedRulePayload: connection.rulePayload,
      chosenPolicy: matchedPolicy,
      localOutcome: selected.outcome,
      ruleCount: rules.count
    )
  }

  private func selectedEvaluation(
    from evaluations: [(input: RuleMatchSimulationInput, outcome: RuleMatchSimulationOutcome)]
  ) -> (input: RuleMatchSimulationInput, outcome: RuleMatchSimulationOutcome)? {
    if let specificMatch = evaluations.first(where: { evaluation in
      if case let .matched(rule) = evaluation.outcome {
        return rule.type.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != "MATCH"
      }
      return false
    }) {
      return specificMatch
    }
    if let mihomoOnly = evaluations.first(where: { evaluation in
      if case .mihomoOnly = evaluation.outcome {
        return true
      }
      return false
    }) {
      return mihomoOnly
    }
    if let matchFallback = evaluations.first(where: { evaluation in
      if case .matched = evaluation.outcome {
        return true
      }
      return false
    }) {
      return matchFallback
    }
    return evaluations.first
  }

  private func simulationInputs(for connection: ConnectionSnapshot) -> [RuleMatchSimulationInput] {
    let ruleType = connection.rule?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    let processTargets = [connection.processPath, connection.processName].compactMap(Self.normalized)
    // A domainless connection has no host target at all. Feeding it the destination IP (as this did
    // before roadmap A1a) simulated domain rules against an address and reported a "no match" whose
    // real cause — that the domain never existed — was invisible.
    let ipTargets = [connection.destinationIPAddress].compactMap(Self.normalized)
    let hostTargets = [connection.domain].compactMap(Self.normalized)
    let destinations: [String]
    if ruleType.hasPrefix("IP-CIDR") || ruleType == "GEOIP" {
      destinations = Self.unique(ipTargets + hostTargets)
    } else {
      destinations = Self.unique(hostTargets + ipTargets)
    }
    let destinationValues = destinations.isEmpty ? [""] : destinations
    let processValues = Self.unique(processTargets)
    let orderedProcesses = processValues.isEmpty ? [""] : processValues
    let sourceIP = Self.normalized(connection.sourceIP) ?? ""
    let sourcePort = connection.sourcePort.map(String.init) ?? ""
    let destinationPort = connection.destinationPort.map(String.init) ?? ""
    let inboundPort = connection.inboundPort.map(String.init) ?? ""

    var inputs: [RuleMatchSimulationInput] = []
    if ruleType.hasPrefix("PROCESS") {
      for process in orderedProcesses {
        for destination in destinationValues {
          inputs.append(
            RuleMatchSimulationInput(
              destination: destination,
              sourceIP: sourceIP,
              destinationPort: destinationPort,
              sourcePort: sourcePort,
              inboundPort: inboundPort,
              process: process
            )
          )
        }
      }
    } else {
      for destination in destinationValues {
        for process in orderedProcesses {
          inputs.append(
            RuleMatchSimulationInput(
              destination: destination,
              sourceIP: sourceIP,
              destinationPort: destinationPort,
              sourcePort: sourcePort,
              inboundPort: inboundPort,
              process: process
            )
          )
        }
      }
    }
    return Self.unique(inputs)
  }

  private static func normalized(_ value: String?) -> String? {
    value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }

  private static func unique(_ values: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for value in values {
      let key = value.lowercased()
      guard !seen.contains(key) else { continue }
      seen.insert(key)
      result.append(value)
    }
    return result
  }

  private static func unique(_ values: [RuleMatchSimulationInput]) -> [RuleMatchSimulationInput] {
    var seen = Set<String>()
    var result: [RuleMatchSimulationInput] = []
    for value in values {
      let key = [
        value.destination,
        value.sourceIP,
        value.destinationPort,
        value.sourcePort,
        value.inboundPort,
        value.process,
      ]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .joined(separator: "\u{1F}")
      guard seen.insert(key).inserted else { continue }
      result.append(value)
    }
    return result
  }

  private static func targetSummary(for input: RuleMatchSimulationInput) -> String {
    [
      input.destination,
      input.process,
      input.sourceIP,
      input.destinationPort,
      input.sourcePort,
      input.inboundPort,
    ]
    .compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
    .first ?? ""
  }
}

struct ExternalDashboardProfile: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var url: URL
  var readOnly: Bool
  var secretAccount: String?
  var trustedForSecretAutofill: Bool

  init(
    id: UUID = UUID(),
    name: String,
    url: URL = URL(string: "https://yacd.metacubex.one")!,
    readOnly: Bool = true,
    secretAccount: String? = nil,
    trustedForSecretAutofill: Bool = false
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(localized: "Dashboard")
    self.url = url
    self.readOnly = readOnly
    self.secretAccount = secretAccount?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.trustedForSecretAutofill = trustedForSecretAutofill
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case url
    case readOnly
    case secretAccount
    case trustedForSecretAutofill
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      id: container.decodeDefault(UUID.self, forKey: .id, default: UUID()),
      name: container.decodeDefault(String.self, forKey: .name, default: String(localized: "Dashboard")),
      url: container.decodeDefault(URL.self, forKey: .url, default: URL(string: "https://yacd.metacubex.one")!),
      readOnly: container.decodeDefault(Bool.self, forKey: .readOnly, default: true),
      secretAccount: container.decodeIfPresent(String.self, forKey: .secretAccount),
      trustedForSecretAutofill: container.decodeDefault(Bool.self, forKey: .trustedForSecretAutofill, default: false)
    )
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    try container.encode(url, forKey: .url)
    try container.encode(readOnly, forKey: .readOnly)
    try container.encodeIfPresent(secretAccount, forKey: .secretAccount)
    try container.encode(trustedForSecretAutofill, forKey: .trustedForSecretAutofill)
  }
}

struct ExternalDashboardOpenPlan: Equatable, Sendable {
  enum SecretDelivery: Equatable, Sendable {
    case none
    case fragment
    case manualCopy
  }

  var url: URL
  var secretDelivery: SecretDelivery
  var secretForManualCopy: String?
}

enum ExternalControlHealthStatus: String, Codable, Equatable, Sendable {
  case idle
  case checking
  case healthy
  case failed

  var displayName: String {
    switch self {
    case .idle:
      String(localized: "Not Checked")
    case .checking:
      String(localized: "Checking")
    case .healthy:
      String(localized: "Reachable")
    case .failed:
      String(localized: "Unavailable")
    }
  }
}

struct ExternalControlHealthResult: Codable, Equatable, Sendable {
  var status: ExternalControlHealthStatus
  var message: String
  var checkedAt: Date?
  var httpStatus: Int?

  init(
    status: ExternalControlHealthStatus = .idle,
    message: String = "",
    checkedAt: Date? = nil,
    httpStatus: Int? = nil
  ) {
    self.status = status
    self.message = message
    self.checkedAt = checkedAt
    self.httpStatus = httpStatus
  }

  static let idle = ExternalControlHealthResult(
    status: .idle,
    message: String(localized: "Health check has not run.")
  )

  static let checking = ExternalControlHealthResult(
    status: .checking,
    message: String(localized: "Checking reachability.")
  )

  var displayMessage: String {
    var components = [message]
    if let httpStatus {
      components.append("HTTP \(httpStatus).")
    }
    if let checkedAt {
      let time = DateFormatter.localizedString(from: checkedAt, dateStyle: .none, timeStyle: .short)
      components.append(String(format: String(localized: "Last checked %@."), time))
    }
    return components.joined(separator: " ")
  }
}

enum NetworkPolicyUnmatchedBehavior: String, CaseIterable, Codable, Identifiable, Sendable {
  case keepCurrent
  case restorePreviousState

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .keepCurrent:
      String(localized: "Keep Current State")
    case .restorePreviousState:
      String(localized: "Restore Previous State")
    }
  }

  var description: String {
    switch self {
    case .keepCurrent:
      String(localized: "Leave routing and system proxy unchanged when no saved SSID policy matches.")
    case .restorePreviousState:
      String(localized: "Restore the routing, system proxy, and policy-started runtime state from before the matched SSID policy.")
    }
  }
}

struct NetworkPolicyRestoreSnapshot: Codable, Equatable, Sendable {
  var policyID: NetworkPolicyRule.ID
  var ssid: String
  var proxyRoutingMode: ProxyRoutingMode
  var systemProxyEnabled: Bool
  var runtimeWasRunning: Bool
  var policyStartedRuntime: Bool
}

struct NetworkPolicyRule: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var ssid: String
  var proxyRoutingMode: ProxyRoutingMode
  var enableSystemProxy: Bool
  var autoStartRuntime: Bool

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case ssid
    case proxyRoutingMode
    case enableSystemProxy
    case autoStartRuntime
  }

  init(
    id: UUID = UUID(),
    name: String = "",
    ssid: String = "",
    proxyRoutingMode: ProxyRoutingMode = .systemProxy,
    enableSystemProxy: Bool = true,
    autoStartRuntime: Bool = false
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.ssid = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    self.proxyRoutingMode = proxyRoutingMode
    self.enableSystemProxy = enableSystemProxy
    self.autoStartRuntime = autoStartRuntime
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: container.decodeDefault(UUID.self, forKey: .id, default: UUID()),
      name: container.decodeDefault(String.self, forKey: .name, default: ""),
      ssid: container.decodeDefault(String.self, forKey: .ssid, default: ""),
      proxyRoutingMode: container.decodeDefault(ProxyRoutingMode.self, forKey: .proxyRoutingMode, default: .systemProxy),
      enableSystemProxy: container.decodeDefault(Bool.self, forKey: .enableSystemProxy, default: true),
      autoStartRuntime: container.decodeDefault(Bool.self, forKey: .autoStartRuntime, default: false)
    )
  }

  var validationError: String? {
    if name.isEmpty {
      return String(localized: "Network policy name cannot be empty.")
    }
    if ssid.isEmpty {
      return String(localized: "Network SSID cannot be empty.")
    }
    return nil
  }

  var description: String {
    let systemProxyText = proxyRoutingMode == .systemProxy && enableSystemProxy
      ? String(localized: "System Proxy on")
      : String(localized: "System Proxy unchanged")
    let startText = autoStartRuntime
      ? String(localized: "auto-start")
      : String(localized: "do not start")
    return String(
      format: String(localized: "SSID %@, %@, %@, %@"),
      ssid,
      proxyRoutingMode.displayName,
      systemProxyText,
      startText
    )
  }

  func matches(ssid candidate: String) -> Bool {
    ssid.caseInsensitiveCompare(candidate.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
  }
}

struct NetworkPolicySettings: Codable, Equatable, Sendable {
  var rules: [NetworkPolicyRule]
  var autoApplyEnabled: Bool
  var unmatchedBehavior: NetworkPolicyUnmatchedBehavior

  private enum CodingKeys: String, CodingKey {
    case rules
    case autoApplyEnabled
    case unmatchedBehavior
  }

  init(
    rules: [NetworkPolicyRule] = [],
    autoApplyEnabled: Bool = true,
    unmatchedBehavior: NetworkPolicyUnmatchedBehavior = .restorePreviousState
  ) {
    self.rules = rules
    self.autoApplyEnabled = autoApplyEnabled
    self.unmatchedBehavior = unmatchedBehavior
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      rules: container.decodeDefault([NetworkPolicyRule].self, forKey: .rules, default: []),
      autoApplyEnabled: container.decodeDefault(Bool.self, forKey: .autoApplyEnabled, default: true),
      unmatchedBehavior: container.decodeDefault(
        NetworkPolicyUnmatchedBehavior.self,
        forKey: .unmatchedBehavior,
        default: .keepCurrent
      )
    )
  }

  static let `default` = NetworkPolicySettings()

  var summary: String {
    if rules.isEmpty {
      return String(localized: "No saved network policies")
    }
    return String(format: String(localized: "%lld saved rules"), Int64(rules.count))
  }

  func matchingRule(ssid: String) -> NetworkPolicyRule? {
    rules.first { $0.matches(ssid: ssid) }
  }
}

enum MigrationClient: String, Codable, CaseIterable, Identifiable, Sendable {
  case clashX
  case flClash
  case clashVerge

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .clashX:
      return "ClashX"
    case .flClash:
      return "FlClash"
    case .clashVerge:
      return "Clash Verge"
    }
  }

  var reportTitle: String {
    "\(displayName) Migration Report"
  }
}

struct MigratedSubscriptionCandidate: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var name: String
  var urlString: String
  var source: String
  var providerOptions: SubscriptionProviderOptions
  var updatePolicy: SubscriptionUpdatePolicy
  var note: String

  init(
    id: String,
    name: String = "",
    urlString: String,
    source: String = "",
    providerOptions: SubscriptionProviderOptions = .default,
    updatePolicy: SubscriptionUpdatePolicy = .default,
    note: String = ""
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.urlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
    self.providerOptions = providerOptions
    self.updatePolicy = updatePolicy
    self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct MigratedProfileCandidate: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var name: String
  var filePath: String
  var source: String
  var note: String

  init(
    id: String,
    name: String = "",
    filePath: String,
    source: String = "",
    note: String = ""
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.filePath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
    self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
    self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct MigratedRuleSnippetCandidate: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var name: String
  var profileSourceID: String?
  var settings: RuleOverlaySettings
  var source: String
  var note: String

  init(
    id: String,
    name: String,
    profileSourceID: String? = nil,
    settings: RuleOverlaySettings,
    source: String = "",
    note: String = ""
  ) {
    self.id = id
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.profileSourceID = profileSourceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.settings = settings
    self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
    self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct MigrationUnsupportedMapping: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var source: String
  var field: String
  var handling: String
  var action: String

  init(
    id: String,
    source: String,
    field: String,
    handling: String,
    action: String
  ) {
    self.id = id
    self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
    self.field = field.trimmingCharacters(in: .whitespacesAndNewlines)
    self.handling = handling.trimmingCharacters(in: .whitespacesAndNewlines)
    self.action = action.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct ClientMigrationReport: Codable, Equatable, Sendable {
  var client: MigrationClient
  var configDirectory: String
  var localProfiles: [MigratedProfileCandidate]
  var subscriptions: [MigratedSubscriptionCandidate]
  var ruleSnippets: [MigratedRuleSnippetCandidate]
  var unsupportedMappings: [MigrationUnsupportedMapping]
  var subscriptionURLs: [String]
  var duplicateSubscriptionURLs: [String]
  var bypassDomains: [String]
  var ports: [String: Int]
  var allowLan: Bool?
  var mode: String?
  var logLevel: String?
  /// Geo database settings read from the source client's config, already validated (roadmap B5).
  /// `nil` means the config named none of the geo keys — not that they were dropped.
  var geoDatabase: GeoDatabaseSettings?
  var systemProxyEnabled: Bool?
  var conflicts: [String]
  var unsupportedSettings: [String]
  var unknownKeys: [String]
  var inspectedFiles: [String]
  var warnings: [String]
  var shortcutBindings: [MigratedShortcutBinding]
  var menuBarMigrationSuggested: Bool

  private enum CodingKeys: String, CodingKey {
    case client
    case configDirectory
    case localProfiles
    case subscriptions
    case ruleSnippets
    case unsupportedMappings
    case subscriptionURLs
    case duplicateSubscriptionURLs
    case bypassDomains
    case ports
    case allowLan
    case mode
    case logLevel
    case geoDatabase
    case systemProxyEnabled
    case conflicts
    case unsupportedSettings
    case unknownKeys
    case inspectedFiles
    case warnings
    case shortcutBindings
    case menuBarMigrationSuggested
  }

  init(
    client: MigrationClient = .clashX,
    configDirectory: String,
    localProfiles: [MigratedProfileCandidate] = [],
    subscriptions: [MigratedSubscriptionCandidate] = [],
    ruleSnippets: [MigratedRuleSnippetCandidate] = [],
    unsupportedMappings: [MigrationUnsupportedMapping] = [],
    subscriptionURLs: [String] = [],
    duplicateSubscriptionURLs: [String] = [],
    bypassDomains: [String] = [],
    ports: [String: Int] = [:],
    allowLan: Bool? = nil,
    mode: String? = nil,
    logLevel: String? = nil,
    geoDatabase: GeoDatabaseSettings? = nil,
    systemProxyEnabled: Bool? = nil,
    conflicts: [String] = [],
    unsupportedSettings: [String] = [],
    unknownKeys: [String] = [],
    inspectedFiles: [String] = [],
    warnings: [String] = [],
    shortcutBindings: [MigratedShortcutBinding] = [],
    menuBarMigrationSuggested: Bool = false
  ) {
    self.client = client
    self.configDirectory = configDirectory
    self.localProfiles = localProfiles
    self.subscriptions = subscriptions
    self.ruleSnippets = ruleSnippets
    self.unsupportedMappings = unsupportedMappings
    self.subscriptionURLs = subscriptionURLs
    self.duplicateSubscriptionURLs = duplicateSubscriptionURLs
    self.bypassDomains = bypassDomains
    self.ports = ports
    self.allowLan = allowLan
    self.mode = mode
    self.logLevel = logLevel
    self.geoDatabase = geoDatabase
    self.systemProxyEnabled = systemProxyEnabled
    self.conflicts = conflicts
    self.unsupportedSettings = unsupportedSettings
    self.unknownKeys = unknownKeys
    self.inspectedFiles = inspectedFiles
    self.warnings = warnings
    self.shortcutBindings = shortcutBindings
    self.menuBarMigrationSuggested = menuBarMigrationSuggested
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      client: container.decodeDefault(MigrationClient.self, forKey: .client, default: .clashX),
      configDirectory: container.decodeDefault(String.self, forKey: .configDirectory, default: ""),
      localProfiles: container.decodeDefault([MigratedProfileCandidate].self, forKey: .localProfiles, default: []),
      subscriptions: container.decodeDefault([MigratedSubscriptionCandidate].self, forKey: .subscriptions, default: []),
      ruleSnippets: container.decodeDefault([MigratedRuleSnippetCandidate].self, forKey: .ruleSnippets, default: []),
      unsupportedMappings: container.decodeDefault(
        [MigrationUnsupportedMapping].self,
        forKey: .unsupportedMappings,
        default: []
      ),
      subscriptionURLs: container.decodeDefault([String].self, forKey: .subscriptionURLs, default: []),
      duplicateSubscriptionURLs: container.decodeDefault([String].self, forKey: .duplicateSubscriptionURLs, default: []),
      bypassDomains: container.decodeDefault([String].self, forKey: .bypassDomains, default: []),
      ports: container.decodeDefault([String: Int].self, forKey: .ports, default: [:]),
      allowLan: container.decodeIfPresent(Bool.self, forKey: .allowLan),
      mode: container.decodeIfPresent(String.self, forKey: .mode),
      logLevel: container.decodeIfPresent(String.self, forKey: .logLevel),
      geoDatabase: container.decodeIfPresent(GeoDatabaseSettings.self, forKey: .geoDatabase),
      systemProxyEnabled: container.decodeIfPresent(Bool.self, forKey: .systemProxyEnabled),
      conflicts: container.decodeDefault([String].self, forKey: .conflicts, default: []),
      unsupportedSettings: container.decodeDefault([String].self, forKey: .unsupportedSettings, default: []),
      unknownKeys: container.decodeDefault([String].self, forKey: .unknownKeys, default: []),
      inspectedFiles: container.decodeDefault([String].self, forKey: .inspectedFiles, default: []),
      warnings: container.decodeDefault([String].self, forKey: .warnings, default: []),
      shortcutBindings: container.decodeDefault([MigratedShortcutBinding].self, forKey: .shortcutBindings, default: []),
      menuBarMigrationSuggested: container.decodeDefault(
        Bool.self,
        forKey: .menuBarMigrationSuggested,
        default: false
      )
    )
  }

  var summary: String {
    let subscriptionSummary = String.localizedStringWithFormat(
      NSLocalizedString("%lld subscriptions", comment: ""),
      Int64(max(subscriptionURLs.count, subscriptions.count))
    )
    let bypassSummary = String.localizedStringWithFormat(
      NSLocalizedString("%lld bypass entries", comment: ""),
      Int64(bypassDomains.count)
    )
    return "\(subscriptionSummary), \(bypassSummary)"
  }
}

typealias ClashXMigrationReport = ClientMigrationReport

struct TrafficSample: Codable, Equatable, Sendable {
  var upload: Int
  var download: Int

  static let zero = TrafficSample(upload: 0, download: 0)

  var shortLabel: String {
    "\(Self.format(download))/\(Self.format(upload))"
  }

  static func format(_ bytesPerSecond: Int) -> String {
    HomeRateParts.split(bytesPerSecond).formatted
  }

  static func formatBytes(_ bytes: Int) -> String {
    HomeRateParts.bytes(bytes).formatted
  }
}

struct HomeRateParts: Equatable {
  let number: String
  let unit: String
  var formatted: String { "\(number) \(unit)" }

  static func split(_ bytesPerSecond: Int) -> Self {
    parts(bytesPerSecond, isRate: true)
  }

  static func bytes(_ bytes: Int) -> Self {
    parts(bytes, isRate: false)
  }

  private static func parts(_ bytes: Int, isRate: Bool) -> Self {
    let value = Double(bytes)
    let suffix = isRate ? "/s" : ""
    if !isRate, value >= 1024 * 1024 * 1024 {
      return Self(number: String(format: "%.1f", value / 1024 / 1024 / 1024), unit: "GB")
    }
    if value >= 1024 * 1024 {
      return Self(number: String(format: "%.1f", value / 1024 / 1024), unit: "MB" + suffix)
    }
    if value >= 1024 {
      return Self(number: String(format: "%.0f", value / 1024), unit: "KB" + suffix)
    }
    return Self(number: String(bytes), unit: "B" + suffix)
  }
}

/// The core's running byte counters, `downloadTotal` / `uploadTotal` on every `/connections` answer.
///
/// Contract measured against the bundled core on 2026-09-23: both are plain integers counted from
/// the moment the core started, present even while `connections` is `null`. A core restart — which
/// includes every System Proxy ↔ TUN switch — starts them from zero again, so they are only ever
/// "this session", never a day's or a month's total.
struct TrafficTotals: Codable, Equatable, Sendable {
  var upload: Int
  var download: Int

  static let zero = TrafficTotals(upload: 0, download: 0)
}

/// One `/connections` answer: the open connections and the core's session byte totals.
struct ConnectionsReport: Equatable, Sendable {
  var connections: [ConnectionSnapshot]
  var totals: TrafficTotals

  init(connections: [ConnectionSnapshot], totals: TrafficTotals = .zero) {
    self.connections = connections
    self.totals = totals
  }
}

/// One frame of the core's `/memory` stream.
///
/// Contract measured against the bundled core (v1.19.30) on 2026-08-30:
/// - The socket behaves exactly like `/traffic` — a JSON object per second, over a plain HTTP
///   chunked response or a websocket, so it reuses the same stream plumbing.
/// - **The first frame is always `{"inuse":0,"oslimit":0}`.** It is the priming tick, not a reading:
///   the core has tens of megabytes resident before it accepts the connection. A zero frame is
///   therefore reported as "no reading yet" rather than as 0 bytes.
/// - `oslimit` is **0 on macOS**. It carries a cgroup memory ceiling, which this platform does not
///   have, so nothing here renders a percentage-of-limit gauge that would always read 0.
struct CoreMemorySample: Codable, Equatable, Sendable {
  /// Resident bytes as Go reports them for the core process.
  var inUse: Int
  /// The OS-imposed ceiling, or 0 where the platform has none — which is every macOS host.
  var osLimit: Int

  static let zero = CoreMemorySample(inUse: 0, osLimit: 0)

  /// Whether this frame carries a reading at all. The priming frame does not.
  var hasReading: Bool { inUse > 0 }

  var formattedInUse: String { TrafficSample.formatBytes(inUse) }

  /// `nil` wherever the platform reports no ceiling, so a caller cannot accidentally render "0 B"
  /// as a limit.
  var formattedOSLimit: String? {
    osLimit > 0 ? TrafficSample.formatBytes(osLimit) : nil
  }
}

struct LogEntry: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var date: Date
  var level: String
  var message: String

  init(id: UUID = UUID(), date: Date = Date(), level: String, message: String) {
    self.id = id
    self.date = date
    self.level = level
    self.message = message
  }
}

enum LogVisibility {
  /// Log levels at which the user has explicitly asked for verbose output, so
  /// nothing may be hidden from them.
  ///
  /// Debug entries used to be visible only under a developer switch, which silently
  /// defeated the Log Level setting: picking Debug reconfigured the core and
  /// resubscribed the `/logs` socket at `level=debug`, and then every arriving
  /// entry was filtered out again before it reached the Logs page (discussion
  /// #25 — "打开了 Debug 级的日志，但是这个等级完全没有输出"). The selected log
  /// level is the authority.
  static func isVerbose(logLevel: String?) -> Bool {
    guard let logLevel else { return false }
    let normalized = logLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "debug" || normalized == "trace"
  }

  static func visibleEntries(in entries: [LogEntry], logLevel: String? = nil) -> [LogEntry] {
    guard !isVerbose(logLevel: logLevel) else { return entries }
    return entries.filter { !isVerboseOnly($0) }
  }

  /// Entries that only belong on the page when the user asked for verbose output: debug/trace
  /// lines and the core's own delay-probe chatter.
  static func isVerboseOnly(_ entry: LogEntry) -> Bool {
    let level = entry.level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if level == "debug" || level == "trace" {
      return true
    }

    let message = entry.message.lowercased()
    return isDelayDiagnostic(message)
  }

  private static func isDelayDiagnostic(_ message: String) -> Bool {
    if message.contains("url-test") || message.contains("generate_204") {
      return true
    }

    guard let delayHost = AppConstants.defaultDelayTestURL.host?.lowercased() else {
      return false
    }
    return message.contains(delayHost) && (message.contains("delay") || message.contains("latency"))
  }
}

struct SubscriptionTrafficUsage: Codable, Equatable, Sendable {
  var upload: Int?
  var download: Int?
  var total: Int?
  var expireAt: Date?
}

struct SubscriptionMetadata: Codable, Equatable, Sendable {
  var traffic: SubscriptionTrafficUsage?
  var remoteFileName: String?
  var displayNameHint: String?
  var updateIntervalMinutes: Int?
  var webPageURL: URL?
  var lastFetchedAt: Date?

  init(
    traffic: SubscriptionTrafficUsage? = nil,
    remoteFileName: String? = nil,
    displayNameHint: String? = nil,
    updateIntervalMinutes: Int? = nil,
    webPageURL: URL? = nil,
    lastFetchedAt: Date? = nil
  ) {
    self.traffic = traffic
    self.remoteFileName = remoteFileName
    self.displayNameHint = displayNameHint
    self.updateIntervalMinutes = updateIntervalMinutes
    self.webPageURL = webPageURL
    self.lastFetchedAt = lastFetchedAt
  }

  var trafficSummary: String? {
    guard let traffic else { return nil }
    let used = (traffic.upload ?? 0) + (traffic.download ?? 0)
    if let total = traffic.total, total > 0 {
      return String(localized: "\(TrafficSample.formatBytes(used)) used of \(TrafficSample.formatBytes(total))")
    }
    guard used > 0 else { return nil }
    return String(localized: "\(TrafficSample.formatBytes(used)) used")
  }
}

enum SubscriptionFetchStrategy: String, Codable, CaseIterable, Equatable, Sendable {
  case direct
  case localClashProxy
  case systemProxy
  case profileUpstream

  static let defaultRetryOrder: [SubscriptionFetchStrategy] = [.direct, .localClashProxy, .systemProxy]

  var displayName: String {
    switch self {
    case .direct: String(localized: "Direct")
    case .localClashProxy: String(localized: "Local Clash Proxy")
    case .systemProxy: String(localized: "System Proxy")
    case .profileUpstream: String(localized: "Profile Upstream")
    }
  }
}

struct SubscriptionFetchOptions: Equatable, Sendable {
  var userAgent: String
  var timeout: TimeInterval
  var localProxyHost: String
  var localProxyPort: Int
  var allowsInsecureTLS: Bool
  var retryOrder: [SubscriptionFetchStrategy]
  var customHeaders: [String: String]
  /// Optional fallback User-Agent (e.g. `mihomo/1.2.3`) retried once per strategy when the
  /// primary `userAgent` yields a panel/invalid-profile response. Not part of user settings;
  /// injected from the bundled core. Ignored when nil, blank, or equal to `userAgent`.
  var compatibilityUserAgent: String?
  var profileUpstreamEndpoint: ResolvedOutboundProxyEndpoint?

  var effectiveRetryOrder: [SubscriptionFetchStrategy] {
    profileUpstreamEndpoint == nil ? retryOrder : [.profileUpstream]
  }

  init(
    userAgent: String = "clash.meta",
    timeout: TimeInterval = 20,
    localProxyHost: String = "127.0.0.1",
    localProxyPort: Int = 7890,
    allowsInsecureTLS: Bool = false,
    retryOrder: [SubscriptionFetchStrategy] = SubscriptionFetchStrategy.defaultRetryOrder,
    customHeaders: [String: String] = [:],
    compatibilityUserAgent: String? = nil,
    profileUpstreamEndpoint: ResolvedOutboundProxyEndpoint? = nil
  ) {
    self.userAgent = userAgent
    self.timeout = timeout
    self.localProxyHost = localProxyHost
    self.localProxyPort = localProxyPort
    self.allowsInsecureTLS = allowsInsecureTLS
    self.retryOrder = profileUpstreamEndpoint == nil ? retryOrder : [.profileUpstream]
    self.customHeaders = customHeaders
    self.compatibilityUserAgent = compatibilityUserAgent
    self.profileUpstreamEndpoint = profileUpstreamEndpoint
  }
}

struct SubscriptionFetchSettings: Codable, Equatable, Sendable {
  static let defaultUserAgent = "clash.meta"
  static let minimumTimeoutSeconds = 5
  static let maximumTimeoutSeconds = 120
  static let standardUpdateIntervalMinutes = 48 * 60
  static let standardBackgroundCheckIntervalMinutes = 2 * 60
  static let standardRetryCapMinutes = 6 * 60

  var userAgent: String
  var timeoutSeconds: Int
  var useLocalClashProxy: Bool
  var useSystemProxy: Bool
  var allowsInsecureTLS: Bool
  var automaticUpdatesEnabled: Bool
  var defaultUpdateIntervalMinutes: Int
  var backgroundCheckIntervalMinutes: Int
  var retryCapMinutes: Int
  var notifyOnUpdateFailure: Bool

  private enum CodingKeys: String, CodingKey {
    case userAgent
    case timeoutSeconds
    case useLocalClashProxy
    case useSystemProxy
    case allowsInsecureTLS
    case automaticUpdatesEnabled
    case defaultUpdateIntervalMinutes
    case backgroundCheckIntervalMinutes
    case retryCapMinutes
    case notifyOnUpdateFailure
  }

  init(
    userAgent: String = defaultUserAgent,
    timeoutSeconds: Int = 20,
    useLocalClashProxy: Bool = true,
    useSystemProxy: Bool = true,
    allowsInsecureTLS: Bool = false,
    automaticUpdatesEnabled: Bool = true,
    defaultUpdateIntervalMinutes: Int = Self.standardUpdateIntervalMinutes,
    backgroundCheckIntervalMinutes: Int = Self.standardBackgroundCheckIntervalMinutes,
    retryCapMinutes: Int = Self.standardRetryCapMinutes,
    notifyOnUpdateFailure: Bool = false
  ) {
    let trimmedUserAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
    self.userAgent = trimmedUserAgent.isEmpty ? Self.defaultUserAgent : trimmedUserAgent
    self.timeoutSeconds = min(max(timeoutSeconds, Self.minimumTimeoutSeconds), Self.maximumTimeoutSeconds)
    self.useLocalClashProxy = useLocalClashProxy
    self.useSystemProxy = useSystemProxy
    self.allowsInsecureTLS = allowsInsecureTLS
    self.automaticUpdatesEnabled = automaticUpdatesEnabled
    self.defaultUpdateIntervalMinutes = SubscriptionUpdatePolicy.normalizedInterval(defaultUpdateIntervalMinutes)
    self.backgroundCheckIntervalMinutes = SubscriptionUpdatePolicy.normalizedInterval(backgroundCheckIntervalMinutes)
    self.retryCapMinutes = SubscriptionUpdatePolicy.normalizedInterval(retryCapMinutes)
    self.notifyOnUpdateFailure = notifyOnUpdateFailure
  }

  static let `default` = SubscriptionFetchSettings()

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self.default
    self.init(
      userAgent: container.decodeDefault(String.self, forKey: .userAgent, default: defaults.userAgent),
      timeoutSeconds: container.decodeDefault(Int.self, forKey: .timeoutSeconds, default: defaults.timeoutSeconds),
      useLocalClashProxy: container.decodeDefault(
        Bool.self,
        forKey: .useLocalClashProxy,
        default: defaults.useLocalClashProxy
      ),
      useSystemProxy: container.decodeDefault(Bool.self, forKey: .useSystemProxy, default: defaults.useSystemProxy),
      allowsInsecureTLS: container.decodeDefault(
        Bool.self,
        forKey: .allowsInsecureTLS,
        default: defaults.allowsInsecureTLS
      ),
      automaticUpdatesEnabled: container.decodeDefault(
        Bool.self,
        forKey: .automaticUpdatesEnabled,
        default: defaults.automaticUpdatesEnabled
      ),
      defaultUpdateIntervalMinutes: container.decodeDefault(
        Int.self,
        forKey: .defaultUpdateIntervalMinutes,
        default: defaults.defaultUpdateIntervalMinutes
      ),
      backgroundCheckIntervalMinutes: container.decodeDefault(
        Int.self,
        forKey: .backgroundCheckIntervalMinutes,
        default: defaults.backgroundCheckIntervalMinutes
      ),
      retryCapMinutes: container.decodeDefault(Int.self, forKey: .retryCapMinutes, default: defaults.retryCapMinutes),
      notifyOnUpdateFailure: container.decodeDefault(
        Bool.self,
        forKey: .notifyOnUpdateFailure,
        default: defaults.notifyOnUpdateFailure
      )
    )
  }

  var timeoutDescription: String {
    "\(timeoutSeconds)s"
  }

  var defaultUpdateIntervalDescription: String {
    Self.intervalDescription(defaultUpdateIntervalMinutes)
  }

  var backgroundCheckIntervalDescription: String {
    Self.intervalDescription(backgroundCheckIntervalMinutes)
  }

  static func intervalDescription(_ minutes: Int) -> String {
    if minutes % 1_440 == 0 {
      return "\(minutes / 1_440)d"
    }
    if minutes % 60 == 0 {
      return "\(minutes / 60)h"
    }
    return "\(minutes)m"
  }

  func fetchOptions(currentMixedPort: Int) -> SubscriptionFetchOptions {
    var retryOrder: [SubscriptionFetchStrategy] = [.direct]
    if useLocalClashProxy {
      retryOrder.append(.localClashProxy)
    }
    if useSystemProxy {
      retryOrder.append(.systemProxy)
    }
    let trimmedUserAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedTimeoutSeconds = min(
      max(timeoutSeconds, Self.minimumTimeoutSeconds),
      Self.maximumTimeoutSeconds
    )
    return SubscriptionFetchOptions(
      userAgent: trimmedUserAgent.isEmpty ? Self.defaultUserAgent : trimmedUserAgent,
      timeout: TimeInterval(normalizedTimeoutSeconds),
      localProxyHost: "127.0.0.1",
      localProxyPort: currentMixedPort,
      allowsInsecureTLS: allowsInsecureTLS,
      retryOrder: retryOrder
    )
  }

  /// Builds fetch options from the user's settings, injecting a compatibility fallback
  /// User-Agent supplied by the caller (the bundled core). Keeps `fetchOptions(currentMixedPort:)`
  /// pure user configuration while letting the app wire in `mihomo/<version>` as a fallback.
  func fetchOptions(currentMixedPort: Int, compatibilityUserAgent: String?) -> SubscriptionFetchOptions {
    var options = fetchOptions(currentMixedPort: currentMixedPort)
    options.compatibilityUserAgent = compatibilityUserAgent
    return options
  }
}

extension SubscriptionProviderOptions {
  func fetchOptions(from base: SubscriptionFetchOptions) -> SubscriptionFetchOptions {
    var options = base
    switch fetchProxy {
    case .defaultOrder:
      break
    case .direct:
      options.retryOrder = [.direct]
    case .localClashProxy:
      options.retryOrder = [.localClashProxy]
    case .systemProxy:
      options.retryOrder = [.systemProxy]
    }
    if base.profileUpstreamEndpoint != nil || base.retryOrder.contains(.profileUpstream) {
      options.retryOrder = [.profileUpstream]
    }
    options.customHeaders = normalizedHeaders
    return options
  }
}

struct SubscriptionFetchResult: Equatable, Sendable {
  var source: String
  var metadata: SubscriptionMetadata
  var diagnostics: SubscriptionFetchDiagnostics
}

struct ProviderSubscriptionInfo: Codable, Equatable, Sendable {
  var upload: Int?
  var download: Int?
  var total: Int?
  var expireAt: Date?

  var usageSummary: String? {
    var parts: [String] = []
    if let upload {
      parts.append("\(String(localized: "Upload")) \(TrafficSample.formatBytes(upload))")
    }
    if let download {
      parts.append("\(String(localized: "Download")) \(TrafficSample.formatBytes(download))")
    }
    if let total {
      parts.append("\(String(localized: "Total")) \(TrafficSample.formatBytes(total))")
    }
    return parts.isEmpty ? nil : parts.joined(separator: " / ")
  }
}

struct ProxyProvider: Identifiable, Codable, Equatable, Sendable {
  var id: String { name }
  var name: String
  var type: String
  var vehicleType: String?
  var updatedAt: Date?
  var subscriptionInfo: ProviderSubscriptionInfo? = nil
  var proxies: [ProxyNode]
}

struct RuleProvider: Identifiable, Codable, Equatable, Sendable {
  var id: String { name }
  var name: String
  var type: String
  var vehicleType: String?
  var behavior: String?
  var format: String?
  var updatedAt: Date?
  var ruleCount: Int?
}

enum RuntimeOwner: String, Codable, Equatable, Sendable {
  case stopped
  case user
  case tunnel
  case networkExtension
  case preview
}

enum SystemProxyMode: String, Codable, Equatable {
  case global
}

enum SystemProxyGuardState: String, Codable, Equatable {
  case idle
  case active
}

private extension String {
  var nonEmptyTrimmed: String? {
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
