import Darwin
import Foundation
import Yams

/// Reads the applied config, including inherited and raw-snippet values. This is a display fact;
/// it never turns a profile string into an app-owned setting or writes it back.
enum TunCongestionControllerConfigReader {
  static func value(at url: URL) async -> String? {
    await Task.detached(priority: .utility) {
      guard let text = try? String(contentsOf: url, encoding: .utf8),
            let root = (try? Yams.load(yaml: text)) as? [String: Any],
            let tun = root["tun"] as? [String: Any],
            (tun["stack"] as? String)?.lowercased() == "mips"
      else { return nil }
      let value = (tun["congestion-controller"] as? String)?.lowercased() ?? ""
      return value.isEmpty ? TunCongestionController.cubic.rawValue : value
    }.value
  }
}

enum TunDiagnosticStatus: String, Codable, Equatable, Sendable {
  case pass
  case warn
  case fail
  case skipped
  /// Checked, worth reporting, but not a fault: the observed shape is a legitimate one.
  /// Deliberately outside `primaryIssue` and the repairable-routing set so context never
  /// reads as a failure or triggers a helper restart (issue #19).
  case info

  /// Stable English label for the copyable diagnostics report.
  var displayName: String {
    switch self {
    case .pass: "Pass"
    case .warn: "Warn"
    case .fail: "Fail"
    case .skipped: "Skipped"
    case .info: "Info"
    }
  }

  /// The same verdict in the user's language, for the check rows on screen.
  var localizedDisplayName: String {
    switch self {
    case .pass: String(localized: "Pass")
    case .warn: String(localized: "Warn")
    case .fail: String(localized: "Fail")
    case .skipped: String(localized: "Skipped")
    case .info: String(localized: "Info")
    }
  }
}

enum TunDiagnosticRepair: Equatable {
  case systemDNS
  case routing
}

struct TunDiagnosticCheck: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var title: String
  var status: TunDiagnosticStatus
  var message: String
  var detail: String?

  /// A recovery must address the check that failed. In particular, restoring macOS DNS does not
  /// repair Mihomo's DNS hijack, and an external probe failure alone does not justify a restart.
  var suggestedRepair: TunDiagnosticRepair? {
    guard status == .warn || status == .fail else { return nil }
    switch id {
    case "system-dns": return .systemDNS
    case "interface", "default-route", "route-exclude", "dns-hijack": return .routing
    default: return nil
    }
  }

  init(
    id: String,
    title: String,
    status: TunDiagnosticStatus,
    message: String,
    detail: String? = nil
  ) {
    self.id = id
    self.title = title
    self.status = status
    self.message = message
    self.detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }
}

struct TunDiagnosticsSnapshot: Codable, Equatable, Sendable {
  var checks: [TunDiagnosticCheck]
  var updatedAt: Date
  var externalProbeIncluded: Bool

  static let empty = TunDiagnosticsSnapshot(
    checks: [],
    updatedAt: Date.distantPast,
    externalProbeIncluded: false
  )

  var passCount: Int { checks.filter { $0.status == .pass }.count }
  var warnCount: Int { checks.filter { $0.status == .warn }.count }
  var failCount: Int { checks.filter { $0.status == .fail }.count }
  var infoCount: Int { checks.filter { $0.status == .info }.count }

  var overallStatus: TunDiagnosticStatus {
    if failCount > 0 {
      return .fail
    }
    if warnCount > 0 {
      return .warn
    }
    return checks.isEmpty ? .skipped : .pass
  }

  var summaryLabel: String {
    if checks.isEmpty {
      return "Waiting"
    }
    let base = "\(passCount) pass / \(warnCount) warn / \(failCount) fail"
    return infoCount > 0 ? "\(base) / \(infoCount) info" : base
  }

  var primaryIssue: TunDiagnosticCheck? {
    checks.first { $0.status == .fail } ?? checks.first { $0.status == .warn }
  }

  func check(id: String) -> TunDiagnosticCheck? {
    checks.first { $0.id == id }
  }
}

struct TunRuntimeInspectionConfiguration: Equatable, Sendable {
  var api: CoreAPIEndpoint
  var tunSettings: TunSettings
  var helperPID: Int?
  var helperStatusMessage: String?
  var systemDNSState: SystemDNSOverrideState
  var systemProxyState: LocalSystemProxyObservation
  /// Loopback proxy ports the running runtime actually serves. Anything macOS points at
  /// outside this set is a leftover pointing at a port nothing listens on.
  var servedLocalProxyPorts: Set<Int>
  var includeExternal: Bool

  init(
    api: CoreAPIEndpoint,
    tunSettings: TunSettings,
    helperPID: Int?,
    helperStatusMessage: String? = nil,
    systemDNSState: SystemDNSOverrideState,
    systemProxyState: LocalSystemProxyObservation = .notSampled,
    servedLocalProxyPorts: Set<Int> = [],
    includeExternal: Bool = true
  ) {
    self.api = api
    self.tunSettings = tunSettings
    self.helperPID = helperPID
    self.helperStatusMessage = helperStatusMessage
    self.systemDNSState = systemDNSState
    self.systemProxyState = systemProxyState
    self.servedLocalProxyPorts = servedLocalProxyPorts
    self.includeExternal = includeExternal
  }
}

protocol TunRuntimeInspecting: Sendable {
  func inspect(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticsSnapshot
}

struct TunRuntimeInspector: TunRuntimeInspecting {
  private enum Command {
    static let ifconfig = "/sbin/ifconfig"
    static let route = "/sbin/route"
    static let netstat = "/usr/sbin/netstat"
    static let dig = "/usr/bin/dig"
    static let curl = "/usr/bin/curl"
  }

  /// The name the fake-IP probe resolves. Deliberately not the delay-test host: `www.gstatic.com`
  /// is in `geosite:connectivity-check`, which profiles routinely list under `fake-ip-filter`, so
  /// a perfectly hijacked query still came back with Google's real address and the check reported
  /// a broken hijack on a working TUN — and, because that check is on the repairable-routing list,
  /// a routing repair went on to restart the helper and then stop TUN over it. Fake-IP answers
  /// any name that is not filtered, so a name nobody filters is the honest probe; a real resolver
  /// answers it with NXDOMAIN, which is just as telling.
  static let dnsHijackProbeHost = "clashmax-dns-hijack-probe.invalid"

  private let commandRunner: any CommandRunning
  /// Pause before the fake-IP probe's second attempt. The first attempt runs the moment the helper
  /// reports the tunnel up, which can be before the route and the system DNS override are live.
  private let dnsProbeRetryDelay: TimeInterval

  init(
    commandRunner: any CommandRunning = ProcessCommandRunner(timeout: 6),
    dnsProbeRetryDelay: TimeInterval = 1.5
  ) {
    self.commandRunner = commandRunner
    self.dnsProbeRetryDelay = dnsProbeRetryDelay
  }

  func inspect(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticsSnapshot {
    var checks: [TunDiagnosticCheck] = await [
      controllerCheck(configuration),
      helperPIDCheck(configuration),
    ]

    await checks.append(interfaceCheck(configuration))
    await checks.append(defaultRouteCheck(configuration))
    await checks.append(routeExcludeCheck(configuration))
    checks.append(systemProxyCheck(configuration))
    checks.append(systemDNSCheck(configuration))
    await checks.append(dnsHijackCheck(configuration))

    if configuration.includeExternal {
      await checks.append(externalTCPCheck())
      await checks.append(externalUDPCheck())
    } else {
      checks.append(TunDiagnosticCheck(
        id: "external-tcp",
        title: "External TCP",
        status: .skipped,
        message: "External TCP probe skipped."
      ))
      checks.append(TunDiagnosticCheck(
        id: "external-udp",
        title: "External UDP",
        status: .skipped,
        message: "External UDP DNS probe skipped."
      ))
    }

    return TunDiagnosticsSnapshot(
      checks: Self.downgradingRouteWarningBackedByLiveTraffic(checks),
      updatedAt: Date(),
      externalProbeIncluded: configuration.includeExternal
    )
  }

  /// A route probe landing on a physical interface is not by itself proof that TUN is dead:
  /// macOS split routes and per-destination policy routing both produce it on a working TUN.
  /// When both live probes actually reached the network, the route warning is context rather
  /// than a fault, so it drops to `.info` — out of `primaryIssue`, and out of the set that
  /// makes the repair path restart the helper (issue #19).
  private static func downgradingRouteWarningBackedByLiveTraffic(
    _ checks: [TunDiagnosticCheck]
  ) -> [TunDiagnosticCheck] {
    guard let routeIndex = checks.firstIndex(where: { $0.id == "default-route" }),
          checks[routeIndex].status == .warn,
          checks.first(where: { $0.id == "external-tcp" })?.status == .pass,
          checks.first(where: { $0.id == "external-udp" })?.status == .pass
    else {
      return checks
    }

    var downgraded = checks
    let route = checks[routeIndex]
    downgraded[routeIndex] = TunDiagnosticCheck(
      id: route.id,
      title: route.title,
      status: .info,
      message: "\(route.message) Live TCP and UDP probes still reached the network, so traffic is flowing.",
      detail: [route.detail, "external TCP and UDP probes passed"]
        .compactMap(\.self)
        .joined(separator: " · ")
    )
    return downgraded
  }

  private func controllerCheck(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticCheck {
    let title = "Controller"
    let versionURL: URL
    do {
      versionURL = try configuration.api.baseURL.appendingPathComponent("version")
    } catch {
      return TunDiagnosticCheck(
        id: "controller",
        title: title,
        status: .fail,
        message: "Mihomo controller endpoint is invalid.",
        detail: UserFacingError.message(for: error)
      )
    }

    do {
      // The secret travels in `arguments` only. Everything a human can end up reading —
      // a timeout message, a diagnostics report, a copied bug report — sees the
      // description, which spells the header out with the placeholder already in it.
      let authorizationHeader = "Authorization: Bearer "
      let output = try await commandRunner.run(
        CommandInvocation(
          executable: Command.curl,
          arguments: [
            "-fsS",
            "--max-time",
            "2",
            "-H",
            authorizationHeader + configuration.api.secret,
            versionURL.absoluteString,
          ],
          displayDescription: [
            Command.curl,
            "-fsS",
            "--max-time",
            "2",
            "-H",
            authorizationHeader + StructuredLogRedactor.placeholder,
            versionURL.absoluteString,
          ].joined(separator: " ")
        )
      )
      guard let version = controllerVersion(from: output) else {
        return TunDiagnosticCheck(
          id: "controller",
          title: title,
          status: .fail,
          message: "Mihomo controller did not return a valid /version response.",
          detail: outputSnippet(output)
        )
      }
      return TunDiagnosticCheck(
        id: "controller",
        title: title,
        status: .pass,
        message: "Mihomo controller is responding at \(configuration.api.host):\(configuration.api.port).",
        detail: "version: \(version)"
      )
    } catch {
      return TunDiagnosticCheck(
        id: "controller",
        title: title,
        status: .fail,
        message: "Mihomo controller did not answer /version at \(configuration.api.host):\(configuration.api.port).",
        detail: UserFacingError.message(for: error)
      )
    }
  }

  private func helperPIDCheck(_ configuration: TunRuntimeInspectionConfiguration) -> TunDiagnosticCheck {
    guard let helperPID = configuration.helperPID, helperPID > 0 else {
      return TunDiagnosticCheck(
        id: "helper-pid",
        title: "Helper PID",
        status: .fail,
        message: configuration.helperStatusMessage ?? "Helper status probe did not report a running Mihomo PID."
      )
    }

    return TunDiagnosticCheck(
      id: "helper-pid",
      title: "Helper PID",
      status: .pass,
      message: "Helper is running Mihomo as PID \(helperPID)."
    )
  }

  private func interfaceCheck(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticCheck {
    do {
      let output = try await commandRunner.run(Command.ifconfig, [])
      let device = configuration.tunSettings.normalizedDevice
      if output.contains("\(device):") {
        return TunDiagnosticCheck(
          id: "interface",
          title: "TUN Interface",
          status: .pass,
          message: "\(device) is present.",
          detail: firstLine(containing: "\(device):", in: output)
        )
      }
      if let utunLine = firstMatchingLine(in: output, prefix: "utun", suffix: ":") {
        return TunDiagnosticCheck(
          id: "interface",
          title: "TUN Interface",
          status: .warn,
          message: "A utun interface is present, but not the configured \(device).",
          detail: utunLine
        )
      }
      return TunDiagnosticCheck(
        id: "interface",
        title: "TUN Interface",
        status: .fail,
        message: "No utun interface was found after TUN startup."
      )
    } catch {
      return commandFailureCheck(id: "interface", title: "TUN Interface", error: error)
    }
  }

  private func defaultRouteCheck(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticCheck {
    guard configuration.tunSettings.autoRoute else {
      return TunDiagnosticCheck(
        id: "default-route",
        title: "TUN Route",
        status: .skipped,
        message: "auto-route is disabled."
      )
    }

    do {
      // Mihomo's macOS auto-route uses split routes, so the system-wide default
      // route can legitimately remain on en0. Inspect a representative public
      // destination instead; this reflects the route the TUN data plane will
      // actually use and avoids unnecessary helper restarts on a healthy TUN.
      let probeCandidates = ["1.1.1.1", "8.8.8.8", "9.9.9.9"]
      let excludes = configuration.tunSettings.normalizedRouteExcludeAddresses
      guard let probeAddress = probeCandidates.first(where: { candidate in
        !excludes.contains(where: { ipv4(candidate, isInCIDR: $0) })
      }) else {
        return TunDiagnosticCheck(
          id: "default-route",
          title: "TUN Route",
          status: .skipped,
          message: "Representative public route probes are covered by configured route excludes."
        )
      }
      let output = try await commandRunner.run(Command.route, ["-n", "get", probeAddress])
      let routeInterface = routeInterface(from: output)
      let detail = routeInterface.map { "interface: \($0)" } ?? outputSnippet(output)
      let device = configuration.tunSettings.normalizedDevice
      if routeInterface == device {
        return TunDiagnosticCheck(
          id: "default-route",
          title: "TUN Route",
          status: .pass,
          message: "Route to \(probeAddress) points at \(device).",
          detail: detail
        )
      }
      return TunDiagnosticCheck(
        id: "default-route",
        title: "TUN Route",
        status: .warn,
        message: "Route to \(probeAddress) is not using the configured TUN device.",
        detail: detail
      )
    } catch {
      return commandFailureCheck(id: "default-route", title: "TUN Route", error: error)
    }
  }

  private func routeExcludeCheck(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticCheck {
    let excludes = configuration.tunSettings.normalizedRouteExcludeAddresses
    guard !excludes.isEmpty else {
      return TunDiagnosticCheck(
        id: "route-exclude",
        title: "Route Exclude",
        status: .skipped,
        message: "No route excludes are configured."
      )
    }

    do {
      let output = try await commandRunner.run(Command.netstat, ["-rn"])
      let missing = excludes.filter { !routeTable(output, containsCIDR: $0) }
      if missing.isEmpty {
        return TunDiagnosticCheck(
          id: "route-exclude",
          title: "Route Exclude",
          status: .pass,
          message: "\(excludes.count) route exclude rule(s) were found in the route table."
        )
      }
      return TunDiagnosticCheck(
        id: "route-exclude",
        title: "Route Exclude",
        status: .warn,
        message: "Route table does not show \(missing.count) configured exclude rule(s).",
        detail: missing.joined(separator: ", ")
      )
    } catch {
      return commandFailureCheck(id: "route-exclude", title: "Route Exclude", error: error)
    }
  }

  /// TUN carries traffic at the routing layer, so macOS's own proxy settings are supposed to be
  /// out of the picture. Issue #19: a proxy left enabled on a port ClashMax no longer serves
  /// still hijacks every app that honors the system proxy, and the app's own state flag cannot
  /// see it — this reads the live `networksetup` state instead.
  private func systemProxyCheck(_ configuration: TunRuntimeInspectionConfiguration) -> TunDiagnosticCheck {
    let title = "System Proxy"
    switch configuration.systemProxyState {
    case .notSampled:
      return TunDiagnosticCheck(
        id: "system-proxy",
        title: title,
        status: .skipped,
        message: "Live System Proxy state was not sampled."
      )
    case let .unavailable(message):
      // A read that never happened is not evidence of a problem, so this stays out of the
      // warn/fail counts instead of inventing a fault the diagnostics never observed.
      return TunDiagnosticCheck(
        id: "system-proxy",
        title: title,
        status: .skipped,
        message: "Could not read the live System Proxy state.",
        detail: message
      )
    case let .entries(entries):
      let residual = configuration.systemProxyState.residualEntries(
        servedPorts: configuration.servedLocalProxyPorts
      )
      guard residual.isEmpty else {
        var seenEndpoints: Set<String> = []
        let ports = residual
          .map { "\($0.host):\($0.port)" }
          .filter { seenEndpoints.insert($0).inserted }
          .joined(separator: ", ")
        return TunDiagnosticCheck(
          id: "system-proxy",
          title: title,
          status: .warn,
          message: "System Proxy still sends apps to \(ports), which no ClashMax runtime is listening on.",
          detail: residual.map(\.summary).joined(separator: ", ")
        )
      }
      guard entries.isEmpty else {
        return TunDiagnosticCheck(
          id: "system-proxy",
          title: title,
          status: .pass,
          message: "System Proxy points at the running mixed port.",
          detail: entries.map(\.summary).joined(separator: ", ")
        )
      }
      return TunDiagnosticCheck(
        id: "system-proxy",
        title: title,
        status: .pass,
        message: "No local System Proxy is set while TUN handles routing."
      )
    }
  }

  private func systemDNSCheck(_ configuration: TunRuntimeInspectionConfiguration) -> TunDiagnosticCheck {
    if configuration.tunSettings.systemDNSOverrideEnabled {
      switch configuration.systemDNSState {
      case let .applied(serviceCount):
        return TunDiagnosticCheck(
          id: "system-dns",
          title: "System DNS",
          status: .pass,
          message: "System DNS override is applied to \(serviceCount) service(s)."
        )
      case let .applyFailed(message), let .restoreFailed(message):
        return TunDiagnosticCheck(
          id: "system-dns",
          title: "System DNS",
          status: .fail,
          message: "System DNS override failed.",
          detail: message
        )
      case .applying:
        return TunDiagnosticCheck(
          id: "system-dns",
          title: "System DNS",
          status: .warn,
          message: "System DNS override is still applying."
        )
      case .restoring, .restored, .inactive:
        return TunDiagnosticCheck(
          id: "system-dns",
          title: "System DNS",
          status: .warn,
          message: "System DNS override is enabled but not currently applied."
        )
      }
    }

    switch configuration.systemDNSState {
    case .applied:
      return TunDiagnosticCheck(
        id: "system-dns",
        title: "System DNS",
        status: .warn,
        message: "System DNS override is off but ClashMax still owns DNS state."
      )
    case let .restoreFailed(message):
      return TunDiagnosticCheck(
        id: "system-dns",
        title: "System DNS",
        status: .fail,
        message: "System DNS restore failed.",
        detail: message
      )
    case .inactive, .restored, .restoring, .applying, .applyFailed:
      return TunDiagnosticCheck(
        id: "system-dns",
        title: "System DNS",
        status: .skipped,
        message: "System DNS override is off."
      )
    }
  }

  private func dnsHijackCheck(_ configuration: TunRuntimeInspectionConfiguration) async -> TunDiagnosticCheck {
    guard !configuration.tunSettings.normalizedDNSHijack.isEmpty else {
      return TunDiagnosticCheck(
        id: "dns-hijack",
        title: "DNS Hijack",
        status: .skipped,
        message: "No DNS hijack endpoint is configured."
      )
    }

    do {
      if configuration.tunSettings.dnsFakeIPEnabled {
        let range = configuration.tunSettings.normalizedFakeIPRange
        var ips = try await fakeIPProbe()
        if !ips.contains(where: { ipv4($0, isInCIDR: range) }), dnsProbeRetryDelay > 0 {
          // One more try after the tunnel has had a moment: a probe that ran before the route or
          // the DNS override settled is not evidence of anything.
          try await Task.sleep(nanoseconds: UInt64(dnsProbeRetryDelay * 1_000_000_000))
          ips = try await fakeIPProbe()
        }
        if ips.contains(where: { ipv4($0, isInCIDR: range) }) {
          return TunDiagnosticCheck(
            id: "dns-hijack",
            title: "DNS Hijack",
            status: .pass,
            message: "DNS hijack returned a fake IP in \(range).",
            detail: "\(Self.dnsHijackProbeHost) → \(ips.joined(separator: ", "))"
          )
        }
        // Either way the query was answered by a real resolver rather than Mihomo: with a real
        // address if that resolver invents one for unknown names, with nothing otherwise.
        return TunDiagnosticCheck(
          id: "dns-hijack",
          title: "DNS Hijack",
          status: .warn,
          message: "DNS queries are not being hijacked: the probe was answered by a real resolver instead of Mihomo.",
          detail: ips.isEmpty
            ? "\(Self.dnsHijackProbeHost) → no answer (expected a fake IP in \(range))"
            : "\(Self.dnsHijackProbeHost) → \(ips.joined(separator: ", ")) (expected a fake IP in \(range))"
        )
      }

      let output = try await commandRunner.run(
        Command.dig,
        ["+time=2", "+tries=1", "+short", "www.gstatic.com", "A"]
      )
      let ips = ipv4Addresses(in: output)
      return TunDiagnosticCheck(
        id: "dns-hijack",
        title: "DNS Hijack",
        status: ips.isEmpty ? .warn : .pass,
        message: ips.isEmpty ? "DNS query returned no A records." : "DNS query returned \(ips.count) A record(s).",
        detail: ips.joined(separator: ", ")
      )
    } catch {
      return commandFailureCheck(id: "dns-hijack", title: "DNS Hijack", error: error)
    }
  }

  private func fakeIPProbe() async throws -> [String] {
    let output = try await commandRunner.run(
      Command.dig,
      ["+time=2", "+tries=1", "+short", Self.dnsHijackProbeHost, "A"]
    )
    return ipv4Addresses(in: output)
  }

  private func externalTCPCheck() async -> TunDiagnosticCheck {
    let endpoints = [AppConstants.defaultDelayTestURL, URL(string: "https://cp.cloudflare.com/generate_204")!]
    var observations: [String] = []
    var status: TunDiagnosticStatus = .fail
    for endpoint in endpoints {
      if Task.isCancelled {
        return TunDiagnosticCheck(id: "external-tcp", title: "External TCP", status: .skipped, message: "External TCP probe skipped.")
      }
      let host = endpoint.host() ?? endpoint.absoluteString
      do {
        let output = try await commandRunner.run(
          Command.curl, ["-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "5", endpoint.absoluteString]
        )
        guard let httpStatus = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)), httpStatus > 0 else {
          observations.append("\(host) → no HTTP response")
          continue
        }
        observations.append("\(host) → HTTP \(httpStatus)")
        if (200..<400).contains(httpStatus) {
          status = .pass
          break
        }
      } catch {
        let reason = StructuredLogRedactor.redactCredentials(in: error.localizedDescription)
        observations.append("\(host) → \(outputSnippet(reason))")
      }
    }

    return TunDiagnosticCheck(
      id: "external-tcp", title: "External TCP", status: status,
      message: observations.joined(separator: "\n")
    )
  }

  private func externalUDPCheck() async -> TunDiagnosticCheck {
    do {
      let output = try await commandRunner.run(
        Command.dig,
        ["@1.1.1.1", "+time=2", "+tries=1", "+short", "example.com", "A"]
      )
      let ips = ipv4Addresses(in: output)
      return TunDiagnosticCheck(
        id: "external-udp",
        title: "External UDP",
        status: ips.isEmpty ? .fail : .pass,
        message: ips.isEmpty ? "External UDP DNS probe returned no A records." : "External UDP DNS probe returned \(ips.count) A record(s).",
        detail: ips.joined(separator: ", ")
      )
    } catch {
      return commandFailureCheck(id: "external-udp", title: "External UDP", error: error)
    }
  }

  private func commandFailureCheck(id: String, title: String, error: Error) -> TunDiagnosticCheck {
    TunDiagnosticCheck(
      id: id,
      title: title,
      status: .fail,
      message: "\(title) check failed.",
      detail: UserFacingError.message(for: error)
    )
  }

  private func routeInterface(from output: String) -> String? {
    for line in output.components(separatedBy: .newlines) {
      let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      guard pieces.count == 2,
            pieces[0].trimmingCharacters(in: .whitespaces) == "interface"
      else { continue }
      return pieces[1].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
    return nil
  }

  private struct RouteDestination: Equatable {
    var family: NetworkExtensionRouteCIDR.AddressFamily
    var prefix: Int
    var ipv4: UInt32?
    var ipv6: [UInt8]?
  }

  private func routeTable(_ output: String, containsCIDR cidr: String) -> Bool {
    guard let parsed = try? NetworkExtensionRouteCIDR(cidr) else {
      return false
    }
    guard let expected = routeDestination(for: parsed) else { return false }
    return routeDestinations(in: output).contains { routeDestination($0, matches: expected) }
  }

  private func routeDestinations(in output: String) -> [RouteDestination] {
    output.components(separatedBy: .newlines).compactMap { line in
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      guard let destination = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init) else {
        return nil
      }
      return routeDestination(fromNetstatDestination: destination)
    }
  }

  private func routeDestination(for cidr: NetworkExtensionRouteCIDR) -> RouteDestination? {
    switch cidr.family {
    case .ipv4:
      guard let value = ipv4Value(cidr.address) else { return nil }
      return RouteDestination(family: .ipv4, prefix: cidr.prefix, ipv4: value, ipv6: nil)
    case .ipv6:
      guard let bytes = ipv6Bytes(cidr.address) else { return nil }
      return RouteDestination(family: .ipv6, prefix: cidr.prefix, ipv4: nil, ipv6: bytes)
    }
  }

  private func routeDestination(fromNetstatDestination destination: String) -> RouteDestination? {
    let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed != "Destination",
          !trimmed.hasSuffix(":")
    else { return nil }

    if trimmed == "default" {
      return RouteDestination(family: .ipv4, prefix: 0, ipv4: 0, ipv6: nil)
    }

    if let ipv4 = ipv4RouteDestination(trimmed) {
      return ipv4
    }
    return ipv6RouteDestination(trimmed)
  }

  private func ipv4RouteDestination(_ destination: String) -> RouteDestination? {
    let pieces = destination.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    guard (1...2).contains(pieces.count) else { return nil }
    let addressPart = pieces[0]
    let octets = addressPart.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(octets.count) else { return nil }
    let values = octets.compactMap { octet -> UInt8? in
      guard let value = UInt8(octet) else { return nil }
      return value
    }
    guard values.count == octets.count else { return nil }

    let prefix: Int
    if pieces.count == 2 {
      guard let parsedPrefix = Int(pieces[1]), (0...32).contains(parsedPrefix) else { return nil }
      prefix = parsedPrefix
    } else {
      prefix = values.count < 4 ? values.count * 8 : 32
    }

    let padded = values + Array(repeating: UInt8(0), count: 4 - values.count)
    let value = padded.reduce(UInt32(0)) { result, octet in
      (result << 8) | UInt32(octet)
    }
    return RouteDestination(family: .ipv4, prefix: prefix, ipv4: value, ipv6: nil)
  }

  private func ipv6RouteDestination(_ destination: String) -> RouteDestination? {
    let pieces = destination.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    guard (1...2).contains(pieces.count) else { return nil }
    let address = pieces[0].split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? pieces[0]
    let prefix: Int
    if pieces.count == 2 {
      guard let parsedPrefix = Int(pieces[1]), (0...128).contains(parsedPrefix) else { return nil }
      prefix = parsedPrefix
    } else {
      prefix = 128
    }
    guard let bytes = ipv6Bytes(address) else { return nil }
    return RouteDestination(family: .ipv6, prefix: prefix, ipv4: nil, ipv6: bytes)
  }

  private func routeDestination(_ candidate: RouteDestination, matches expected: RouteDestination) -> Bool {
    guard candidate.family == expected.family, candidate.prefix == expected.prefix else {
      return false
    }
    switch expected.family {
    case .ipv4:
      guard let lhs = candidate.ipv4, let rhs = expected.ipv4 else { return false }
      return ipv4(lhs, matches: rhs, prefix: expected.prefix)
    case .ipv6:
      guard let lhs = candidate.ipv6, let rhs = expected.ipv6 else { return false }
      return ipv6(lhs, matches: rhs, prefix: expected.prefix)
    }
  }

  private func controllerVersion(from output: String) -> String? {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    return (object?["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }

  private func firstLine(containing needle: String, in output: String) -> String? {
    output.components(separatedBy: .newlines).first { $0.contains(needle) }?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func firstMatchingLine(in output: String, prefix: String, suffix: String) -> String? {
    output.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { $0.hasPrefix(prefix) && $0.contains(suffix) }
  }

  private func outputSnippet(_ output: String, limit: Int = 240) -> String {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > limit else { return trimmed }
    return "\(trimmed.prefix(limit - 3))..."
  }

  private func ipv4Addresses(in output: String) -> [String] {
    output
      .split { $0.isWhitespace || $0 == "," || $0 == ";" }
      .map(String.init)
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]()")) }
      .filter { ipv4Value($0) != nil }
  }

  private func ipv4(_ ip: String, isInCIDR cidr: String) -> Bool {
    guard let route = try? NetworkExtensionRouteCIDR(cidr),
          route.family == .ipv4,
          let addressValue = ipv4Value(ip),
          let baseValue = ipv4Value(route.address)
    else {
      return false
    }
    let mask: UInt32
    if route.prefix == 0 {
      mask = 0
    } else {
      mask = UInt32.max << UInt32(32 - route.prefix)
    }
    return addressValue & mask == baseValue & mask
  }

  private func ipv4(_ lhs: UInt32, matches rhs: UInt32, prefix: Int) -> Bool {
    let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
    return lhs & mask == rhs & mask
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

  private func ipv4Value(_ value: String) -> UInt32? {
    var address = in_addr()
    let result = value.withCString { inet_pton(AF_INET, $0, &address) }
    guard result == 1 else { return nil }
    return UInt32(bigEndian: address.s_addr)
  }

  private func ipv6Bytes(_ value: String) -> [UInt8]? {
    var address = in6_addr()
    let result = value.withCString { inet_pton(AF_INET6, $0, &address) }
    guard result == 1 else { return nil }
    return withUnsafeBytes(of: address) { Array($0) }
  }
}

private extension String {
  var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}
